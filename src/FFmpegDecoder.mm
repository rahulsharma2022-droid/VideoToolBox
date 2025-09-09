// FFmpeg demux + VideoToolbox decode

#include "FFmpegDecoder.hpp"
#import <VideoToolbox/VTDecompressionSession.h>
#include <iostream>
#include <AudioToolbox/AudioFormat.h>
#include <thread>

using std::cerr;
using std::endl;

FFmpegDecoder::FFmpegDecoder() {}

FFmpegDecoder::~FFmpegDecoder() {
  if (vt_sess_) {
    VTDecompressionSessionInvalidate(vt_sess_);
    CFRelease(vt_sess_);
    vt_sess_ = nullptr;
  }
  if (cm_fmt_) {
    CFRelease(cm_fmt_);
    cm_fmt_ = nullptr;
  }
  if (decoder_config_) {
    CFRelease(decoder_config_);
    decoder_config_ = nullptr;
  }
  if (cf_primaries_) { CFRelease(cf_primaries_); cf_primaries_ = nullptr; }
  if (cf_trc_) { CFRelease(cf_trc_); cf_trc_ = nullptr; }
  if (cf_matrix_) { CFRelease(cf_matrix_); cf_matrix_ = nullptr; }
  if (aud_dec_ctx_) {
    avcodec_free_context(&aud_dec_ctx_);
  }
  if (swr_) {
    swr_free(&swr_);
  }
  if (fmt_ctx_) {
    avformat_close_input(&fmt_ctx_);
  }
  if (vparser_) {
    av_parser_close(vparser_);
    vparser_ = nullptr;
  }
  if (vparser_ctx_) {
    avcodec_free_context(&vparser_ctx_);
  }
  if (audio_fmt_) {
    CFRelease(audio_fmt_);
    audio_fmt_ = nullptr;
  }
  video_stream_ = nullptr;
  audio_stream_ = nullptr;
}

static bool is_video_supported(enum AVCodecID id) {
  return id == AV_CODEC_ID_H264 || id == AV_CODEC_ID_HEVC || id == AV_CODEC_ID_AV1;
}

static CFStringRef map_color_primaries(enum AVColorPrimaries p) {
  switch (p) {
    case AVCOL_PRI_BT709: return (CFStringRef)CFRetain(kCVImageBufferColorPrimaries_ITU_R_709_2);
    case AVCOL_PRI_BT2020: return (CFStringRef)CFRetain(kCVImageBufferColorPrimaries_ITU_R_2020);
    case AVCOL_PRI_SMPTE170M: return (CFStringRef)CFRetain(kCVImageBufferColorPrimaries_SMPTE_C);
    default: return nullptr;
  }
}

static CFStringRef map_color_trc(enum AVColorTransferCharacteristic t) {
  switch (t) {
    case AVCOL_TRC_SMPTE2084: return (CFStringRef)CFRetain(kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ);
    case AVCOL_TRC_ARIB_STD_B67: return (CFStringRef)CFRetain(kCVImageBufferTransferFunction_ITU_R_2100_HLG);
    case AVCOL_TRC_BT709: return (CFStringRef)CFRetain(kCVImageBufferTransferFunction_ITU_R_709_2);
    default: return nullptr;
  }
}

static CFStringRef map_color_matrix(enum AVColorSpace m) {
  switch (m) {
    case AVCOL_SPC_BT709: return (CFStringRef)CFRetain(kCVImageBufferYCbCrMatrix_ITU_R_709_2);
    case AVCOL_SPC_BT2020_NCL: return (CFStringRef)CFRetain(kCVImageBufferYCbCrMatrix_ITU_R_2020);
    case AVCOL_SPC_SMPTE170M: return (CFStringRef)CFRetain(kCVImageBufferYCbCrMatrix_ITU_R_601_4);
    default: return nullptr;
  }
}

bool FFmpegDecoder::setup_ffmpeg(const std::string &path, std::string &err) {
  int ret = 0;
  if ((ret = avformat_open_input(&fmt_ctx_, path.c_str(), nullptr, nullptr)) < 0) {
    char buf[256]; av_strerror(ret, buf, sizeof(buf));
    err = std::string("avformat_open_input failed: ") + buf;
    return false;
  }
  if ((ret = avformat_find_stream_info(fmt_ctx_, nullptr)) < 0) {
    char buf[256]; av_strerror(ret, buf, sizeof(buf));
    err = std::string("avformat_find_stream_info failed: ") + buf;
    return false;
  }
  if (fmt_ctx_->duration > 0) {
    duration_sec_ = (double)fmt_ctx_->duration / (double)AV_TIME_BASE;
  } else {
    duration_sec_ = 0.0;
  }
  // Find streams
  for (unsigned i = 0; i < fmt_ctx_->nb_streams; ++i) {
    AVStream *st = fmt_ctx_->streams[i];
    if (st->codecpar->codec_type == AVMEDIA_TYPE_VIDEO && video_stream_index_ < 0) {
      if (is_video_supported(st->codecpar->codec_id)) {
        video_stream_index_ = (int)i;
        video_stream_ = st;
      }
    } else if (st->codecpar->codec_type == AVMEDIA_TYPE_AUDIO && audio_stream_index_ < 0) {
      audio_stream_index_ = (int)i;
      audio_stream_ = st;
    }
  }
  if (!video_stream_) { err = "No supported video stream"; return false; }
  // Init parser to assemble complete access units for VT
  vparser_ = av_parser_init(video_stream_->codecpar->codec_id);
  if (vparser_) {
    vparser_ctx_ = avcodec_alloc_context3(nullptr);
  }
  // Compute frame duration from avg_frame_rate when available
  AVRational fr = video_stream_->avg_frame_rate.num ? video_stream_->avg_frame_rate
                                                    : video_stream_->r_frame_rate;
  if (fr.num && fr.den) {
    frame_duration_sec_ = av_q2d(av_inv_q(fr));
  } else {
    frame_duration_sec_ = 0.0;
  }
  return true;
}

bool FFmpegDecoder::make_video_format_description(std::string &err) {
  const AVCodecParameters *par = video_stream_->codecpar;
  const uint8_t *extra = par->extradata;
  size_t extra_size = par->extradata_size;
  if (!extra || extra_size == 0) {
    err = "Missing codec extradata (expected avcC/hvcC/av1C)";
    return false;
  }
  // Debug: print size and a small hex snippet of extradata
  {
    size_t to_show = std::min<size_t>(extra_size, 64);
    std::cerr << "[VTB] Codec extradata size=" << extra_size << " bytes, head=";
    std::ios old_state(nullptr);
    old_state.copyfmt(std::cerr);
    std::cerr << std::hex;
    for (size_t i = 0; i < to_show; ++i) {
      std::cerr << (i ? " " : "");
      unsigned v = extra[i];
      if (v < 0x10) std::cerr << '0';
      std::cerr << v;
    }
    if (extra_size > to_show) std::cerr << " ...";
    std::cerr << std::dec << std::endl;
    std::cerr.copyfmt(old_state);
#ifdef __OBJC__
    // Also emit via NSLog for GUI apps where stderr isn't visible
    char hexbuf[64*3+4] = {0};
    size_t off = 0;
    for (size_t i = 0; i < to_show && off + 3 < sizeof(hexbuf); ++i) {
      int n = snprintf(hexbuf + off, sizeof(hexbuf) - off, (i?" %02X":"%02X"), extra[i]);
      if (n > 0) off += (size_t)n;
    }
    if (extra_size > to_show && off + 4 < sizeof(hexbuf)) { hexbuf[off++]=' '; hexbuf[off++]='.'; hexbuf[off++]='.'; hexbuf[off++]='.'; hexbuf[off]=0; }
    NSLog(@"[VTB] Codec extradata size=%zu head=%s", extra_size, hexbuf);
#endif
  }
  CFMutableDictionaryRef atoms = CFDictionaryCreateMutable(kCFAllocatorDefault, 1,
    &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
  CFStringRef atomKey = nullptr;
  switch (par->codec_id) {
    case AV_CODEC_ID_H264:
      codec_type_ = kCMVideoCodecType_H264; atomKey = CFSTR("avcC"); break;
    case AV_CODEC_ID_HEVC:
      codec_type_ = kCMVideoCodecType_HEVC; atomKey = CFSTR("hvcC"); break;
    case AV_CODEC_ID_AV1:
      codec_type_ = kCMVideoCodecType_AV1; atomKey = CFSTR("av1C"); break;
    default: err = "Unsupported codec"; CFRelease(atoms); return false;
  }
  CFDataRef atomData = CFDataCreate(kCFAllocatorDefault, extra, (CFIndex)extra_size);
  CFDictionarySetValue(atoms, atomKey, atomData);
  CFRelease(atomData);
  // Optionally include color info in the description so downstream honors HDR
  if (cf_primaries_) { CFRelease(cf_primaries_); cf_primaries_ = nullptr; }
  if (cf_trc_) { CFRelease(cf_trc_); cf_trc_ = nullptr; }
  if (cf_matrix_) { CFRelease(cf_matrix_); cf_matrix_ = nullptr; }
  cf_primaries_ = map_color_primaries(static_cast<AVColorPrimaries>(par->color_primaries));
  cf_trc_ = map_color_trc(static_cast<AVColorTransferCharacteristic>(par->color_trc));
  cf_matrix_ = map_color_matrix(static_cast<AVColorSpace>(par->color_space));

  CFStringRef colorPrimKey = kCMFormatDescriptionExtension_ColorPrimaries;
  CFStringRef trcKey = kCMFormatDescriptionExtension_TransferFunction;
  CFStringRef matrixKey = kCMFormatDescriptionExtension_YCbCrMatrix;
  CFStringRef rangeKey = kCMFormatDescriptionExtension_FullRangeVideo;

  const void *extKeys[5];
  const void *extVals[5];
  int extCount = 0;
  extKeys[extCount] = kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms;
  extVals[extCount] = atoms; extCount++;
  if (cf_primaries_) { extKeys[extCount] = colorPrimKey; extVals[extCount] = cf_primaries_; extCount++; }
  if (cf_trc_) { extKeys[extCount] = trcKey; extVals[extCount] = cf_trc_; extCount++; }
  if (cf_matrix_) { extKeys[extCount] = matrixKey; extVals[extCount] = cf_matrix_; extCount++; }
  if (par->color_range == AVCOL_RANGE_JPEG) {
    extKeys[extCount] = rangeKey; extVals[extCount] = kCFBooleanTrue; extCount++;
  }
  decoder_config_ = CFDictionaryCreate(kCFAllocatorDefault, extKeys, extVals, extCount,
                                        &kCFTypeDictionaryKeyCallBacks,
                                        &kCFTypeDictionaryValueCallBacks);
  CFRelease(atoms);
  // Assume length-prefixed access units when using avcC/hvcC/av1C atoms
  expect_length_prefixed_ = (codec_type_ == kCMVideoCodecType_H264 || codec_type_ == kCMVideoCodecType_HEVC || codec_type_ == kCMVideoCodecType_AV1);
  // Try to parse NALU length size from avcC/hvcC
  nalu_length_size_ = 4;
  if (codec_type_ == kCMVideoCodecType_H264 && extra_size >= 5) {
    // avcC[4] lower 2 bits = lengthSizeMinusOne
    nalu_length_size_ = (int)((extra[4] & 0x3) + 1);
  } else if (codec_type_ == kCMVideoCodecType_HEVC && extra_size >= 22) {
    // hvcC byte 21 lower 2 bits = lengthSizeMinusOne
    nalu_length_size_ = (int)((extra[21] & 0x3) + 1);
  }
  OSStatus st = CMVideoFormatDescriptionCreate(kCFAllocatorDefault,
                                               codec_type_,
                                               par->width,
                                               par->height,
                                               decoder_config_,
                                               &cm_fmt_);
  if (st != noErr) { err = "CMVideoFormatDescriptionCreate failed"; return false; }
  // Prefer 10-bit output for HDR or 10-bit sources
  prefer10bit_ = (par->bits_per_raw_sample >= 10) ||
                 (par->color_trc == AVCOL_TRC_SMPTE2084 || par->color_trc == AVCOL_TRC_ARIB_STD_B67);
  return true;
}

bool FFmpegDecoder::make_decode_session(CMFormatDescriptionRef fmt, std::string &err) {
  if (fmt == nullptr) {
    err = "Null CMFormatDescription passed to make_decode_session";
    return false;
  }
  // Safely replace cm_fmt_ without prematurely releasing the same object
  CMFormatDescriptionRef prev_fmt = cm_fmt_;
  cm_fmt_ = fmt;
  CFRetain(cm_fmt_);
  if (prev_fmt) CFRelease(prev_fmt);

  // Output pixel formats preference: favor 10-bit for HDR, else 8-bit
  OSType dstPix[2];
  if (prefer10bit_) {
    dstPix[0] = kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange; // P010
    dstPix[1] = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange;  // NV12
  } else {
    dstPix[0] = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange;  // NV12
    dstPix[1] = kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange; // P010
  }

  CFNumberRef cfPix0 = CFNumberCreate(kCFAllocatorDefault, kCFNumberSInt32Type, &dstPix[0]);
  CFNumberRef cfPix1 = CFNumberCreate(kCFAllocatorDefault, kCFNumberSInt32Type, &dstPix[1]);
  const void *pixVals[] = { cfPix0, cfPix1 };
  CFArrayRef pixArray = CFArrayCreate(kCFAllocatorDefault, pixVals, 2, &kCFTypeArrayCallBacks);
  CFRelease(cfPix0); CFRelease(cfPix1);

  CFDictionaryRef ioSurf = CFDictionaryCreate(kCFAllocatorDefault, nullptr, nullptr, 0,
                              &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
  const void *pbKeys[] = {
    kCVPixelBufferPixelFormatTypeKey,
    kCVPixelBufferIOSurfacePropertiesKey,
    kCVPixelBufferMetalCompatibilityKey
  };
  const void *pbVals[] = { pixArray, ioSurf, kCFBooleanTrue };
  CFDictionaryRef dstAttr = CFDictionaryCreate(kCFAllocatorDefault, pbKeys, pbVals, 3,
                                               &kCFTypeDictionaryKeyCallBacks,
                                               &kCFTypeDictionaryValueCallBacks);
  CFRelease(pixArray);
  CFRelease(ioSurf);

  // Decoder specification (allow hardware or software)
  // Build decoder specification dictionaries favoring hardware
  const void *specKeys[2];
  const void *specValsReq[2];
  const void *specValsSoft[2];
  int specCount = 0;
  specKeys[specCount] = kVTVideoDecoderSpecification_RequireHardwareAcceleratedVideoDecoder;
  specValsReq[specCount] = kCFBooleanTrue;
  specValsSoft[specCount] = kCFBooleanFalse;
  specCount++;
  // Prefer enabling HW as a hint as well
  specKeys[specCount] = kVTVideoDecoderSpecification_EnableHardwareAcceleratedVideoDecoder;
  specValsReq[specCount] = kCFBooleanTrue;
  specValsSoft[specCount] = kCFBooleanTrue;
  specCount++;

  CFDictionaryRef spec_req = CFDictionaryCreate(kCFAllocatorDefault, specKeys, specValsReq, specCount,
                                                &kCFTypeDictionaryKeyCallBacks,
                                                &kCFTypeDictionaryValueCallBacks);
  CFDictionaryRef spec_soft = CFDictionaryCreate(kCFAllocatorDefault, specKeys, specValsSoft, specCount,
                                                &kCFTypeDictionaryKeyCallBacks,
                                                &kCFTypeDictionaryValueCallBacks);

  if (vt_sess_) {
    VTDecompressionSessionInvalidate(vt_sess_);
    CFRelease(vt_sess_);
    vt_sess_ = nullptr;
  }

  VTDecompressionOutputCallbackRecord cb = { &FFmpegDecoder::vt_decode_cb, this };
  OSStatus st = VTDecompressionSessionCreate(kCFAllocatorDefault, cm_fmt_, spec_req, dstAttr, &cb, &vt_sess_);
  if (st != noErr) {
    // Fallback to allow software if hardware not available
    st = VTDecompressionSessionCreate(kCFAllocatorDefault, cm_fmt_, spec_soft, dstAttr, &cb, &vt_sess_);
  }
  CFRelease(dstAttr);
  CFRelease(spec_req);
  CFRelease(spec_soft);
  if (st != noErr) { err = "VTDecompressionSessionCreate failed"; return false; }
  // Hint real-time decoding
  VTSessionSetProperty(vt_sess_, kVTDecompressionPropertyKey_RealTime, kCFBooleanTrue);
  // Log whether hardware is in use and enforce requirement if requested
  CFTypeRef usingHW = nullptr;
  Boolean hw = false;
  if (VTSessionCopyProperty(vt_sess_, kVTDecompressionPropertyKey_UsingHardwareAcceleratedVideoDecoder, kCFAllocatorDefault, &usingHW) == noErr && usingHW) {
    hw = CFBooleanGetValue((CFBooleanRef)usingHW);
    CFRelease(usingHW);
  }
  std::cerr << "VideoToolbox Using HW decode: " << (hw ? "YES" : "NO") << std::endl;
  if (require_hw_ && !hw) {
    err = "Hardware decode required (--require-hw), but VT is using software";
    VTDecompressionSessionInvalidate(vt_sess_);
    CFRelease(vt_sess_);
    vt_sess_ = nullptr;
    return false;
  }
  return true;
}

bool FFmpegDecoder::make_audio_format_description(int sample_rate, int channels) {
  if (audio_fmt_) { CFRelease(audio_fmt_); audio_fmt_ = nullptr; }
  AudioStreamBasicDescription asbd{};
  asbd.mSampleRate = sample_rate;
  asbd.mFormatID = kAudioFormatLinearPCM;
  asbd.mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked;
  asbd.mChannelsPerFrame = channels;
  asbd.mFramesPerPacket = 1;
  asbd.mBitsPerChannel = 32;
  asbd.mBytesPerFrame = (asbd.mBitsPerChannel / 8) * asbd.mChannelsPerFrame;
  asbd.mBytesPerPacket = asbd.mBytesPerFrame * asbd.mFramesPerPacket;
  OSStatus st = CMAudioFormatDescriptionCreate(kCFAllocatorDefault, &asbd, 0, nullptr, 0, nullptr, nullptr, &audio_fmt_);
  return st == noErr;
}

bool FFmpegDecoder::open(const std::string &path, std::string &err) {
  std::cerr << "[VTB] FFmpegDecoder::open path=" << path << std::endl;
  if (!setup_ffmpeg(path, err)) return false;
  if (!make_video_format_description(err)) return false;
  if (!make_decode_session(cm_fmt_, err)) return false;

  // Prepare audio decoder if audio present and callback set later
  if (audio_stream_) {
    const AVCodec *acodec = avcodec_find_decoder(audio_stream_->codecpar->codec_id);
    if (acodec) {
      aud_dec_ctx_ = avcodec_alloc_context3(acodec);
      if (aud_dec_ctx_ && avcodec_parameters_to_context(aud_dec_ctx_, audio_stream_->codecpar) >= 0) {
        if (avcodec_open2(aud_dec_ctx_, acodec, nullptr) < 0) {
          avcodec_free_context(&aud_dec_ctx_);
          aud_dec_ctx_ = nullptr;
        }
      }
    }
  }
  return true;
}

void FFmpegDecoder::vt_decode_cb(void *decompressionOutputRefCon,
                                 void *sourceFrameRefCon,
                                 OSStatus status,
                                 VTDecodeInfoFlags infoFlags,
                                 CVImageBufferRef imageBuffer,
                                 CMTime presentationTimeStamp,
                                 CMTime presentationDuration) {
  auto *self = static_cast<FFmpegDecoder*>(decompressionOutputRefCon);
  if (status != noErr || !imageBuffer) return;
  if (!self->frame_cb_) return;
  // Ensure color metadata propagates on GPU buffers as well
  if (self->cf_primaries_) {
    CVBufferSetAttachment(imageBuffer, kCVImageBufferColorPrimariesKey, self->cf_primaries_, kCVAttachmentMode_ShouldPropagate);
  }
  if (self->cf_trc_) {
    CVBufferSetAttachment(imageBuffer, kCVImageBufferTransferFunctionKey, self->cf_trc_, kCVAttachmentMode_ShouldPropagate);
  }
  if (self->cf_matrix_) {
    CVBufferSetAttachment(imageBuffer, kCVImageBufferYCbCrMatrixKey, self->cf_matrix_, kCVAttachmentMode_ShouldPropagate);
  }
  double pts = CMTIME_IS_VALID(presentationTimeStamp) ? CMTimeGetSeconds(presentationTimeStamp) : NAN;
  CVPixelBufferRef srcPix = (CVPixelBufferRef)imageBuffer;
  CVPixelBufferRef outPix = nullptr;
  if (self->copy_to_cpu_) {
    const size_t w = CVPixelBufferGetWidth(srcPix);
    const size_t h = CVPixelBufferGetHeight(srcPix);
    const OSType pf = CVPixelBufferGetPixelFormatType(srcPix);
    // Create CPU-backed pixel buffer (no IOSurface key)
    if (CVPixelBufferCreate(kCFAllocatorDefault, (int)w, (int)h, pf, nullptr, &outPix) == kCVReturnSuccess && outPix) {
      CVPixelBufferLockBaseAddress(srcPix, kCVPixelBufferLock_ReadOnly);
      CVPixelBufferLockBaseAddress(outPix, 0);
      size_t planes = CVPixelBufferGetPlaneCount(srcPix);
      if (planes > 0) {
        for (size_t p = 0; p < planes; ++p) {
          void *src = CVPixelBufferGetBaseAddressOfPlane(srcPix, (size_t)p);
          void *dst = CVPixelBufferGetBaseAddressOfPlane(outPix, (size_t)p);
          size_t src_stride = CVPixelBufferGetBytesPerRowOfPlane(srcPix, (size_t)p);
          size_t dst_stride = CVPixelBufferGetBytesPerRowOfPlane(outPix, (size_t)p);
          size_t ph = CVPixelBufferGetHeightOfPlane(srcPix, (size_t)p);
          size_t row_bytes = std::min(src_stride, dst_stride);
          for (size_t r = 0; r < ph; ++r) {
            memcpy((uint8_t*)dst + r * dst_stride, (uint8_t*)src + r * src_stride, row_bytes);
          }
        }
      } else {
        void *src = CVPixelBufferGetBaseAddress(srcPix);
        void *dst = CVPixelBufferGetBaseAddress(outPix);
        size_t src_stride = CVPixelBufferGetBytesPerRow(srcPix);
        size_t dst_stride = CVPixelBufferGetBytesPerRow(outPix);
        size_t row_bytes = std::min(src_stride, dst_stride);
        for (size_t r = 0; r < h; ++r) {
          memcpy((uint8_t*)dst + r * dst_stride, (uint8_t*)src + r * src_stride, row_bytes);
        }
      }
      CVPixelBufferUnlockBaseAddress(outPix, 0);
      CVPixelBufferUnlockBaseAddress(srcPix, kCVPixelBufferLock_ReadOnly);
      // Attach color information to CPU buffer so renderer honors SDR/HDR
      if (self->cf_primaries_) {
        CVBufferSetAttachment(outPix, kCVImageBufferColorPrimariesKey, self->cf_primaries_, kCVAttachmentMode_ShouldPropagate);
      }
      if (self->cf_trc_) {
        CVBufferSetAttachment(outPix, kCVImageBufferTransferFunctionKey, self->cf_trc_, kCVAttachmentMode_ShouldPropagate);
      }
      if (self->cf_matrix_) {
        CVBufferSetAttachment(outPix, kCVImageBufferYCbCrMatrixKey, self->cf_matrix_, kCVAttachmentMode_ShouldPropagate);
      }
    }
  }
  CVPixelBufferRef deliver = outPix ? outPix : srcPix;
  CFRetain(deliver);
  self->frame_cb_(deliver, pts);
  CFRelease(deliver);
  if (outPix) CFRelease(outPix);
}

void FFmpegDecoder::stop() { stop_ = true; }

void FFmpegDecoder::decode_loop() {
  if (!fmt_ctx_ || !video_stream_) return;

  AVPacket *pkt = av_packet_alloc();
  if (!pkt) return;
  AVFrame *aframe = aud_dec_ctx_ ? av_frame_alloc() : nullptr;

  auto send_audio_frame = [&](AVFrame *f){
    if (!audio_cb_) return;
    if (!f) return;
    // Initialize swr for output format if needed
    AVChannelLayout in_layout = f->ch_layout;
    if (in_layout.order == AV_CHANNEL_ORDER_UNSPEC) {
      // Fallback to default layout if unspecified
      av_channel_layout_default(&in_layout, f->ch_layout.nb_channels);
    }
    if (!swr_) {
      // Choose requested output or fall back to input format
      out_sample_rate_ = (requested_sample_rate_ > 0) ? requested_sample_rate_ : f->sample_rate;
      out_channels_ = (requested_channels_ > 0) ? requested_channels_ : in_layout.nb_channels;
      AVChannelLayout out_layout;
      if (requested_channels_ > 0) {
        av_channel_layout_default(&out_layout, out_channels_);
      } else {
        av_channel_layout_copy(&out_layout, &in_layout);
      }
      swr_alloc_set_opts2(&swr_,
                          &out_layout, out_sample_fmt_, out_sample_rate_,
                          &in_layout, (AVSampleFormat)f->format, f->sample_rate,
                          0, nullptr);
      swr_init(swr_);
      make_audio_format_description(out_sample_rate_, out_channels_);
      av_channel_layout_uninit(&out_layout);
    }
    int nb_out = swr_get_out_samples(swr_, f->nb_samples);
    int dst_linesize = 0;
    uint8_t *dst_data = nullptr;
    int buf_size = av_samples_alloc(&dst_data, &dst_linesize, out_channels_, nb_out, out_sample_fmt_, 0);
    if (buf_size < 0) return;
    int out_count = swr_convert(swr_, &dst_data, nb_out, (const uint8_t**)f->extended_data, f->nb_samples);
    if (out_count <= 0) { av_freep(&dst_data); return; }
    size_t bytes = (size_t)out_count * out_channels_ * av_get_bytes_per_sample(out_sample_fmt_);

    // Wrap into CMSampleBuffer
    CMBlockBufferRef bb = nullptr;
    if (CMBlockBufferCreateWithMemoryBlock(kCFAllocatorDefault, nullptr, bytes, kCFAllocatorDefault, nullptr, 0, bytes, 0, &bb) != noErr) {
      av_freep(&dst_data); return;
    }
    if (CMBlockBufferReplaceDataBytes(dst_data, bb, 0, bytes) != noErr) {
      CFRelease(bb); av_freep(&dst_data); return;
    }
    av_freep(&dst_data);

    CMSampleTimingInfo tinfo{};
    if (f->pts != AV_NOPTS_VALUE) {
      double ptsSec = f->pts * av_q2d(audio_stream_->time_base);
      tinfo.presentationTimeStamp = CMTimeMakeWithSeconds(ptsSec, 1000000);
    } else {
      tinfo.presentationTimeStamp = kCMTimeInvalid;
    }
    tinfo.duration = CMTimeMake(out_count, out_sample_rate_);
    tinfo.decodeTimeStamp = kCMTimeInvalid;

    CMSampleBufferRef sbuf = nullptr;
    OSStatus s = CMSampleBufferCreate(kCFAllocatorDefault, bb, true, nullptr, nullptr, audio_fmt_, out_count, 1, &tinfo, 0, nullptr, &sbuf);
    CFRelease(bb);
    if (s == noErr) {
      audio_cb_(sbuf);
      CFRelease(sbuf);
    }
  };

  bool drop_until_key = false;
  while (!stop_) {
    // Handle pause
    if (paused_) { std::this_thread::sleep_for(std::chrono::milliseconds(10)); continue; }
    // Handle seek requests
    if (seek_pending_.exchange(false)) {
      double sec = seek_target_sec_.load();
      int64_t ts = (int64_t)(sec * AV_TIME_BASE);
      av_seek_frame(fmt_ctx_, -1, ts, AVSEEK_FLAG_BACKWARD);
      avformat_flush(fmt_ctx_);
      if (aud_dec_ctx_) avcodec_flush_buffers(aud_dec_ctx_);
      if (swr_) { swr_free(&swr_); }
      if (vparser_) { av_parser_close(vparser_); vparser_ = av_parser_init(video_stream_->codecpar->codec_id); }
      reset_timeline_after_seek();
      // drain any async frames
      if (vt_sess_) VTDecompressionSessionWaitForAsynchronousFrames(vt_sess_);
      drop_until_key = true;
    }
    int r = av_read_frame(fmt_ctx_, pkt);
    if (r == AVERROR_EOF) break;
    if (r < 0) break;
    if (pkt->stream_index == video_stream_index_) {
      if (drop_until_key && !(pkt->flags & AV_PKT_FLAG_KEY)) {
        av_packet_unref(pkt);
        continue;
      }
      if (pkt->flags & AV_PKT_FLAG_KEY) {
        drop_until_key = false;
      }
      auto enqueue_vt = [&](const uint8_t* data, size_t size, int64_t pts){
        // Convert AnnexB to length-prefixed when required
        const uint8_t *src = data;
        size_t src_size = size;
        std::vector<uint8_t> converted;
        auto looks_like_annexb = [](const uint8_t *p, size_t n) -> bool {
          if (n >= 4 && p[0]==0 && p[1]==0 && p[2]==0 && p[3]==1) return true;
          if (n >= 3 && p[0]==0 && p[1]==0 && p[2]==1) return true;
          return false;
        };
        if (expect_length_prefixed_ && looks_like_annexb(src, src_size) && (codec_type_ == kCMVideoCodecType_H264 || codec_type_ == kCMVideoCodecType_HEVC)) {
          size_t i = 0;
          auto find_start = [&](size_t from)->size_t{
            for (size_t j = from + 3; j + 3 <= src_size; ++j) {
              if (src[j-3]==0 && src[j-2]==0 && src[j-1]==0 && src[j]==1) return j-3;
              if (src[j-2]==0 && src[j-1]==0 && src[j]==1) return j-2;
            }
            return src_size;
          };
          if (src_size >= 4 && src[0]==0 && src[1]==0 && src[2]==0 && src[3]==1) i = 4; else if (src_size>=3 && src[0]==0 && src[1]==0 && src[2]==1) i=3; else i=0;
          while (i < src_size) {
            size_t next = find_start(i);
            size_t nal_size = (next > i) ? (next - i) : (src_size - i);
            size_t off = converted.size();
            converted.resize(off + nalu_length_size_);
            for (int k = 0; k < nalu_length_size_; ++k) converted[off + k] = (uint8_t)((nal_size >> (8*(nalu_length_size_-1-k))) & 0xFF);
            converted.insert(converted.end(), src + i, src + i + nal_size);
            i = (next < src_size) ? next : src_size;
            if (i + 3 <= src_size && src[i]==0 && src[i+1]==0 && src[i+2]==1) i += 3; else if (i + 4 <= src_size && src[i]==0 && src[i+1]==0 && src[i+2]==0 && src[i+3]==1) i += 4;
          }
          src = converted.data();
          src_size = converted.size();
        }

        // Create CMBlockBuffer
        CMBlockBufferRef blockBuf = nullptr;
        OSStatus st = CMBlockBufferCreateWithMemoryBlock(kCFAllocatorDefault,
                                                         nullptr, src_size,
                                                         kCFAllocatorDefault, nullptr,
                                                         0, src_size,
                                                         0, &blockBuf);
        if (st != noErr) return;
        st = CMBlockBufferReplaceDataBytes(src, blockBuf, 0, src_size);
        if (st != noErr) { CFRelease(blockBuf); return; }

        // Timing: prefer valid PTS; synthesize if missing
        CMSampleTimingInfo timing{};
        double ptsSec;
        if (pts != AV_NOPTS_VALUE) {
          ptsSec = pts * av_q2d(video_stream_->time_base);
        } else if (last_video_pts_ != AV_NOPTS_VALUE && frame_duration_sec_ > 0.0) {
          ptsSec = (last_video_pts_ * av_q2d(video_stream_->time_base)) + frame_duration_sec_;
        } else {
          ptsSec = NAN;
        }
        // Use absolute PTS in seconds; synchronizer time is set accordingly
        if (ptsSec == ptsSec) {
          timing.presentationTimeStamp = CMTimeMakeWithSeconds(ptsSec, 1000000);
          if (frame_duration_sec_ > 0.0) {
            timing.duration = CMTimeMakeWithSeconds(frame_duration_sec_, 1000000);
          } else {
            timing.duration = kCMTimeInvalid;
          }
        } else {
          timing.presentationTimeStamp = kCMTimeInvalid;
          timing.duration = kCMTimeInvalid;
        }
        timing.decodeTimeStamp = kCMTimeInvalid;

        CMSampleBufferRef sample = nullptr;
        st = CMSampleBufferCreate(kCFAllocatorDefault, blockBuf, true, nullptr, nullptr,
                                  cm_fmt_, 1, 1, &timing, 0, nullptr, &sample);
        CFRelease(blockBuf);
        if (st != noErr) return;
        VTDecodeFrameFlags flags = kVTDecodeFrame_EnableAsynchronousDecompression;
        VTDecodeInfoFlags outFlags = 0;
        OSStatus dst = VTDecompressionSessionDecodeFrame(vt_sess_, sample, flags, nullptr, &outFlags);
        CFRelease(sample);
        (void)dst;
      };

      if (vparser_) {
        uint8_t *data = pkt->data;
        int size = pkt->size;
        while (size > 0) {
          uint8_t *out = nullptr;
          int out_size = 0;
          int used = av_parser_parse2(vparser_, vparser_ctx_, &out, &out_size,
                                      data, size, pkt->pts, pkt->dts, pkt->pos);
          if (used < 0) break;
          data += used;
          size -= used;
          if (out_size > 0) {
            int64_t pts = (vparser_->pts != (int64_t)AV_NOPTS_VALUE) ? vparser_->pts : pkt->pts;
            enqueue_vt(out, (size_t)out_size, pts);
            last_video_pts_ = pts;
          }
        }
      } else {
        // Fallback: treat packet as one AU
        enqueue_vt(pkt->data, (size_t)pkt->size, pkt->pts);
        last_video_pts_ = pkt->pts;
      }
    } else if (aud_dec_ctx_ && audio_cb_ && pkt->stream_index == audio_stream_index_) {
      if (avcodec_send_packet(aud_dec_ctx_, pkt) == 0) {
        while (true) {
          int rr = avcodec_receive_frame(aud_dec_ctx_, aframe);
          if (rr == AVERROR(EAGAIN) || rr == AVERROR_EOF) break;
          if (rr < 0) break;
          send_audio_frame(aframe);
          av_frame_unref(aframe);
        }
      }
    }
    av_packet_unref(pkt);
  }

  // Flush audio
  if (aud_dec_ctx_ && audio_cb_) {
    avcodec_send_packet(aud_dec_ctx_, nullptr);
    while (aframe && avcodec_receive_frame(aud_dec_ctx_, aframe) == 0) {
      send_audio_frame(aframe);
      av_frame_unref(aframe);
    }
  }

  if (vt_sess_) {
    VTDecompressionSessionWaitForAsynchronousFrames(vt_sess_);
  }

  if (aframe) av_frame_free(&aframe);
  av_packet_free(&pkt);
}
