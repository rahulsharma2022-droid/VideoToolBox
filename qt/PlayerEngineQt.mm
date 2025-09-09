#import <CoreVideo/CoreVideo.h>
#import <CoreMedia/CoreMedia.h>

#include "PlayerEngineQt.hpp"
#include "../src/FFmpegDecoder.hpp"

#include <QMetaObject>
#include <QDebug>
#include <QAudioSink>
#include <QAudioFormat>
#include <QMediaDevices>
#include <QAudioDevice>
#include <cmath>

namespace {
static inline uint8_t clamp8(int v){ return (uint8_t)(v < 0 ? 0 : (v > 255 ? 255 : v)); }
}

PlayerEngineQt::PlayerEngineQt(QObject *parent) : QObject(parent) {}

PlayerEngineQt::~PlayerEngineQt() {
  stop();
}

bool PlayerEngineQt::open(const QString &path, bool requireHW, QString &err) {
  if (dec_) { stop(); }
  dec_ = new FFmpegDecoder();
  dec_->set_require_hw(requireHW);
  std::string e;
  if (!dec_->open(path.toStdString(), e)) {
    err = QString::fromStdString(e);
    delete dec_; dec_ = nullptr;
    return false;
  }
  // Prefer GPU-backed CVPixelBuffers when using AV renderer, else CPU copy for GL path
  dec_->set_copy_to_cpu(!useAvRenderer_);
  // If using AV renderer, we will feed CMSampleBuffer directly to CoreAudio via AVSampleBufferAudioRenderer.
  // Otherwise, configure decoder audio output to match Qt's output device to avoid speed/pitch issues.
  if (!useAvRenderer_) {
    QAudioDevice dev = QMediaDevices::defaultAudioOutput();
    QAudioFormat pref = dev.preferredFormat();
    if (pref.sampleRate() > 0 && pref.channelCount() > 0) {
      dec_->set_audio_output_format(pref.sampleRate(), pref.channelCount());
    }
    qDebug() << "Audio device preferred:" << pref.sampleRate() << "Hz," << pref.channelCount() << "ch," << int(pref.sampleFormat());
  }
  // Emit duration
  emit durationKnown(dec_->duration_seconds());

  // Frame callback
  dec_->set_frame_callback([this](CVPixelBufferRef pix, double pts){
    if (!pix) return;
    if (useAvRenderer_) {
      // Fast-path to AV layer: avoid secondary pacing; let synchronizer handle timing
      CFRetain(pix);
      QMetaObject::invokeMethod(this, [this, pix, pts]{
        emit videoCVPixelBufferReady((void*)pix, pts);
        emit positionChanged(pts);
        CFRelease(pix);
      }, Qt::QueuedConnection);
      return;
    }
    // GL path: do simple backpressure + wallclock/audio pacing
    int q = queuedFrames_.load(std::memory_order_relaxed);
    if (q >= maxQueuedFrames_) return;
    queuedFrames_.fetch_add(1, std::memory_order_relaxed);
    CFRetain(pix);
    QMetaObject::invokeMethod(this, [this, pix, pts]{
      auto presentNow = [this, pix, pts]{
        emit videoCVPixelBufferReady((void*)pix, pts);
        emit positionChanged(pts);
        CFRelease(pix);
        queuedFrames_.fetch_sub(1, std::memory_order_relaxed);
      };
      if (!playing_) { presentNow(); return; }
      auto nowSec = [&]() -> double {
        if (audioOut_ && !std::isnan(audioBaseSec_)) {
          qint64 us = audioOut_->processedUSecs();
          if (us <= 0) us = audioOut_->elapsedUSecs();
          return audioBaseSec_ + (double(us) / 1e6);
        }
        if (!clock_.isValid()) { clock_.start(); clockBaseSec_ = pts; }
        return clockBaseSec_ + (clock_.elapsed() / 1000.0);
      };
      double ahead = pts - nowSec();
      if (ahead < -0.08) { CFRelease(pix); queuedFrames_.fetch_sub(1, std::memory_order_relaxed); return; }
      int delayMs = (ahead > 0) ? int(ahead * 1000.0) : 0;
      if (delayMs > 2) QTimer::singleShot(delayMs, this, presentNow); else presentNow();
    }, Qt::QueuedConnection);
  });

  // Audio callback
  dec_->set_audio_callback([this](CMSampleBufferRef sbuf){
    if (!sbuf) return;
    if (useAvRenderer_) {
      // Forward CMSampleBuffer directly to the UI (AV layer). Retain because the decoder releases after callback returns.
      CFRetain(sbuf);
      QMetaObject::invokeMethod(this, [this, sbuf]{
        emit audioSampleBufferReady((void*)sbuf);
      }, Qt::QueuedConnection);
      return;
    }
    // Qt audio path: convert to PCM and feed QAudioSink
    int qa = queuedAudio_.load(std::memory_order_relaxed);
    if (qa >= maxQueuedAudio_) return; // drop
    QByteArray pcm; int sr = 0, ch = 0;
    if (!extractPCM(sbuf, pcm, sr, ch)) return;
    CMTime t = CMSampleBufferGetPresentationTimeStamp(sbuf);
    const double apts = CMTIME_IS_VALID(t) ? CMTimeGetSeconds(t) : std::numeric_limits<double>::quiet_NaN();
    if (pcm.isEmpty() || sr <= 0 || ch <= 0) return;
    queuedAudio_.fetch_add(1, std::memory_order_relaxed);
    QMetaObject::invokeMethod(this, [this, pcm=std::move(pcm), sr, ch, apts]() mutable {
      QAudioDevice dev = QMediaDevices::defaultAudioOutput();
      QAudioFormat want; want.setSampleRate(sr); want.setChannelCount(ch); want.setSampleFormat(QAudioFormat::Float);
      QAudioFormat useFmt = dev.isFormatSupported(want) ? want : dev.preferredFormat();
      const bool needRecreate = (!audioOut_) || (audioOut_->format() != useFmt);
      if (needRecreate) {
        if (audioOut_) { if (audioIO_) { /* let Qt manage IO */ } delete audioOut_; audioOut_ = nullptr; audioIO_ = nullptr; }
        audioOut_ = new QAudioSink(dev, useFmt, this);
        audioIO_ = audioOut_->start();
        audioSR_ = useFmt.sampleRate(); audioCH_ = useFmt.channelCount();
        audioBaseSec_ = std::numeric_limits<double>::quiet_NaN();
      }
      if (audioOut_ && audioIO_) {
        if (std::isnan(audioBaseSec_) && !std::isnan(apts)) {
          qint64 us = audioOut_->processedUSecs(); if (us <= 0) us = audioOut_->elapsedUSecs();
          audioBaseSec_ = apts - (double(us) / 1e6);
        }
        const bool sinkWantsFloat = (audioOut_->format().sampleFormat() == QAudioFormat::Float);
        const char *data = nullptr; int remaining = 0; QByteArray converted;
        if (sinkWantsFloat) { data = pcm.constData(); remaining = pcm.size(); }
        else {
          const float *src = reinterpret_cast<const float*>(pcm.constData());
          const int samples = pcm.size() / int(sizeof(float));
          converted.resize(samples * int(sizeof(qint16)));
          qint16 *dst = reinterpret_cast<qint16*>(converted.data());
          for (int i = 0; i < samples; ++i) { float v = src[i]; if (v > 1.0f) v = 1.0f; else if (v < -1.0f) v = -1.0f; int iv = int(v * 32767.0f); dst[i] = qint16(iv); }
          data = converted.constData(); remaining = converted.size();
        }
        while (remaining > 0) { int freeBytes = audioOut_->bytesFree(); if (freeBytes <= 0) break; int chunk = qMin(freeBytes, remaining); int written = (int)audioIO_->write(data, chunk); if (written <= 0) break; data += written; remaining -= written; }
      }
      queuedAudio_.fetch_sub(1, std::memory_order_relaxed);
    }, Qt::QueuedConnection);
  });
  return true;
}

void PlayerEngineQt::start() {
  if (!dec_ || running_) return;
  running_ = true;
  playing_ = true;
  clock_.invalidate();
  audioBaseSec_ = std::numeric_limits<double>::quiet_NaN();
  dec_->set_paused(false);
  worker_ = std::thread([this]{ dec_->decode_loop(); running_ = false; });
  emit stateChanged(true);
}

void PlayerEngineQt::stop() {
  if (dec_) {
    dec_->stop();
  }
  if (worker_.joinable()) worker_.join();
  if (dec_) { delete dec_; dec_ = nullptr; }
  // Tear down audio on the GUI thread to release CoreAudio resources
  QMetaObject::invokeMethod(this, [this]{
    if (audioOut_) { audioOut_->stop(); delete audioOut_; audioOut_ = nullptr; audioIO_ = nullptr; }
    audioSR_ = 0; audioCH_ = 0;
  }, Qt::QueuedConnection);
  running_ = false; playing_ = false;
  queuedFrames_.store(0);
  queuedAudio_.store(0);
}

void PlayerEngineQt::play() {
  if (!dec_) return;
  dec_->set_paused(false);
  playing_ = true;
  if (!clock_.isValid()) clock_.start();
  emit stateChanged(true);
}

void PlayerEngineQt::pause() {
  if (!dec_) return;
  dec_->set_paused(true);
  playing_ = false;
  // Freeze the clock base so resume continues from same PTS
  double elapsed = clock_.isValid() ? (clock_.elapsed()/1000.0) : 0.0;
  clockBaseSec_ += elapsed;
  clock_.invalidate();
  emit stateChanged(false);
}

void PlayerEngineQt::seekSeconds(double sec) {
  if (!dec_) return;
  dec_->set_paused(true);
  dec_->request_seek(sec);
  dec_->reset_timeline_after_seek();
  // Reset pacing clock to new base
  clockBaseSec_ = sec;
  clock_.restart();
  audioBaseSec_ = std::numeric_limits<double>::quiet_NaN();
  if (playing_) dec_->set_paused(false);
}

void PlayerEngineQt::setRate(double rate) {
  Q_UNUSED(rate);
  // For now we pause/resume only; future: time-scale audio, adjust present cadence
}

// Convert NV12/P010 CVPixelBuffer to ARGB32 QImage (simple, CPU path)
QImage PlayerEngineQt::cvpixToQImage(void *p) {
  CVPixelBufferRef pix = (CVPixelBufferRef)p;
  if (!pix) return QImage();
  const OSType pf = CVPixelBufferGetPixelFormatType(pix);
  const bool isNV12 = (pf == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange) || (pf == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange);
  const bool isP010 = (pf == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange);
  if (!isNV12 && !isP010) return QImage();
  const size_t w = CVPixelBufferGetWidth(pix);
  const size_t h = CVPixelBufferGetHeight(pix);
  if (w == 0 || h == 0) return QImage();

  CVPixelBufferLockBaseAddress(pix, kCVPixelBufferLock_ReadOnly);
  uint8_t *y = (uint8_t*)CVPixelBufferGetBaseAddressOfPlane(pix, 0);
  uint8_t *uv = (uint8_t*)CVPixelBufferGetBaseAddressOfPlane(pix, 1);
  const size_t ys = CVPixelBufferGetBytesPerRowOfPlane(pix, 0);
  const size_t uvs = CVPixelBufferGetBytesPerRowOfPlane(pix, 1);

  QImage img((int)w, (int)h, QImage::Format_ARGB32);
  for (size_t j = 0; j < h; ++j) {
    uint8_t *dst = img.scanLine((int)j);
    const uint8_t *py = y + j * ys;
    const uint8_t *puv = uv + (j/2) * uvs;
    for (size_t i = 0; i < w; i += 2) {
      int Y0, Y1, U, V;
      if (isP010) {
        const uint16_t *py16 = (const uint16_t*)py;
        const uint16_t *puv16 = (const uint16_t*)puv;
        Y0 = py16[i+0] >> 2; // approx 10->8
        Y1 = py16[i+1] >> 2;
        U  = puv16[i+0] >> 2;
        V  = puv16[i+1] >> 2;
      } else {
        Y0 = py[i+0];
        Y1 = py[i+1];
        U  = puv[i+0];
        V  = puv[i+1];
      }
      // BT.709 limited range -> convert to full-range RGB roughly
      float fU = (U - 128);
      float fV = (V - 128);
      auto conv = [&](int Y)->void{
        float yv = (Y - 16) * (255.0f/219.0f);
        int r = (int)(yv + 1.5748f * fV);
        int g = (int)(yv - 0.1873f * fU - 0.4681f * fV);
        int b = (int)(yv + 1.8556f * fU);
        *dst++ = clamp8(b);
        *dst++ = clamp8(g);
        *dst++ = clamp8(r);
        *dst++ = 255;
      };
      conv(Y0);
      if (i + 1 < w) conv(Y1);
    }
  }
  CVPixelBufferUnlockBaseAddress(pix, kCVPixelBufferLock_ReadOnly);
  return img;
}

// Extract float32 PCM from CMSampleBuffer; returns interleaved planar
bool PlayerEngineQt::extractPCM(void *p, QByteArray &out, int &sr, int &ch) {
  CMSampleBufferRef sbuf = (CMSampleBufferRef)p;
  if (!sbuf) return false;
  CMFormatDescriptionRef fmt = CMSampleBufferGetFormatDescription(sbuf);
  if (!fmt) return false;
  const AudioStreamBasicDescription *asbd = (const AudioStreamBasicDescription*)CMAudioFormatDescriptionGetStreamBasicDescription(fmt);
  if (!asbd) return false;
  sr = (int)asbd->mSampleRate;
  ch = (int)asbd->mChannelsPerFrame;
  CMBlockBufferRef bb = CMSampleBufferGetDataBuffer(sbuf);
  if (!bb) return false;
  size_t len = CMBlockBufferGetDataLength(bb);
  out.resize((int)len);
  if (CMBlockBufferCopyDataBytes(bb, 0, len, out.data()) != noErr) return false;
  return true;
}
