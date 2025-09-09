#pragma once

#include <string>
#include <functional>
#include <atomic>

#include <CoreVideo/CoreVideo.h>
#include <CoreMedia/CoreMedia.h>
#include <VideoToolbox/VideoToolbox.h>

extern "C" {
#include <libavformat/avformat.h>
#include <libavcodec/avcodec.h>
#include <libavutil/avutil.h>
#include <libavutil/opt.h>
#include <libavutil/channel_layout.h>
#include <libswresample/swresample.h>
}

class FFmpegDecoder {
public:
  using FrameCallback = std::function<void(CVPixelBufferRef, double)>; // pts in seconds
  using AudioCallback = std::function<void(CMSampleBufferRef)>; // raw CMSampleBuffer (audio)

  FFmpegDecoder();
  ~FFmpegDecoder();

  bool open(const std::string &path, std::string &err);
  void set_frame_callback(FrameCallback cb) { frame_cb_ = std::move(cb); }
  void set_audio_callback(AudioCallback cb) { audio_cb_ = std::move(cb); }
  void decode_loop();
  void stop();
  void set_copy_to_cpu(bool v) { copy_to_cpu_ = v; }
  // Request output audio format (resampler will convert)
  void set_audio_output_format(int sample_rate, int channels) {
    requested_sample_rate_ = sample_rate;
    requested_channels_ = channels;
    // Force re-init on next audio frame if swr_ already existed
    if (swr_) { swr_free(&swr_); }
  }

private:
  bool setup_ffmpeg(const std::string &path, std::string &err);
  bool make_video_format_description(std::string &err);
  bool make_decode_session(CMFormatDescriptionRef fmt, std::string &err);
  bool make_audio_format_description(int sample_rate, int channels);
  static void vt_decode_cb(void *decompressionOutputRefCon,
                           void *sourceFrameRefCon,
                           OSStatus status,
                           VTDecodeInfoFlags infoFlags,
                           CVImageBufferRef imageBuffer,
                           CMTime presentationTimeStamp,
                           CMTime presentationDuration);

  // VideoToolbox
  CMFormatDescriptionRef cm_fmt_ = nullptr;
  VTDecompressionSessionRef vt_sess_ = nullptr;
  CMVideoCodecType codec_type_ = 0;
  CFDictionaryRef decoder_config_ = nullptr; // atoms avcC/hvcC/av1C
  // Color info to attach to decoded pixel buffers
  CFStringRef cf_primaries_ = nullptr;
  CFStringRef cf_trc_ = nullptr;
  CFStringRef cf_matrix_ = nullptr;

  // FFmpeg demux
  AVFormatContext *fmt_ctx_ = nullptr;
  AVStream *video_stream_ = nullptr;
  AVStream *audio_stream_ = nullptr;
  int video_stream_index_ = -1;
  int audio_stream_index_ = -1;
  AVCodecParserContext *vparser_ = nullptr; // assemble full access units
  AVCodecContext *vparser_ctx_ = nullptr;   // stub context for parser
  double frame_duration_sec_ = 0.0;
  int64_t last_video_pts_ = AV_NOPTS_VALUE;
  // Normalize PTS to start at 0 for smooth start
  double timeline_origin_sec_ = NAN;
  // Playback control
  std::atomic<bool> paused_{false};
  std::atomic<bool> seek_pending_{false};
  std::atomic<double> seek_target_sec_{0.0};
  double duration_sec_ = 0.0;

  // FFmpeg audio decode
  AVCodecContext *aud_dec_ctx_ = nullptr;
  SwrContext *swr_ = nullptr;
  int out_sample_rate_ = 0;
  int out_channels_ = 0;
  AVSampleFormat out_sample_fmt_ = AV_SAMPLE_FMT_FLT;
  CMAudioFormatDescriptionRef audio_fmt_ = nullptr;
  int requested_sample_rate_ = 0;
  int requested_channels_ = 0;
  bool prefer10bit_ = false;
  bool copy_to_cpu_ = false; // hybrid: keep GPU buffers unless renderer caps them
  // NALU packaging expectations for VT (length-prefixed vs AnnexB)
  int nalu_length_size_ = 4;
  bool expect_length_prefixed_ = true;
  bool require_hw_ = false;

public:
  void set_require_hw(bool v) { require_hw_ = v; }
  void set_paused(bool p) { paused_ = p; }
  void request_seek(double sec) { seek_target_sec_ = sec; seek_pending_ = true; }
  void reset_timeline_after_seek() { last_video_pts_ = AV_NOPTS_VALUE; timeline_origin_sec_ = NAN; }
  double duration_seconds() const { return duration_sec_; }

  FrameCallback frame_cb_{};
  AudioCallback audio_cb_{};
  std::atomic<bool> stop_{false};
};
