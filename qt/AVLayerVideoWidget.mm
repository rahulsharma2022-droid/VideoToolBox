#import <Cocoa/Cocoa.h>
#import <QuartzCore/QuartzCore.h>
#import <AVFoundation/AVFoundation.h>
#import <CoreVideo/CoreVideo.h>
#import <CoreMedia/CoreMedia.h>

#include "AVLayerVideoWidget.hpp"

#include <QWindow>
#include <QGuiApplication>
#include <QResizeEvent>
#include <limits>

static inline NSView* nsViewFromWidget(QWidget *w) {
  // On macOS, winId() yields an NSView* wrapped as WId
  WId wid = w->winId();
  return (__bridge NSView*)((void*)wid);
}

AVLayerVideoWidget::AVLayerVideoWidget(QWidget *parent)
  : QWidget(parent) {
  setAttribute(Qt::WA_NativeWindow, true);
  setAttribute(Qt::WA_PaintOnScreen, true);
  setUpdatesEnabled(false);
  // Create feeder queue
  feedQueue_ = (__bridge_retained void*)dispatch_queue_create("com.vtbapp.qtfeed", DISPATCH_QUEUE_SERIAL);
}

AVLayerVideoWidget::~AVLayerVideoWidget() {
  // Ensure release on main thread
  if (![NSThread isMainThread]) {
    __block AVLayerVideoWidget *self = this;
    dispatch_sync(dispatch_get_main_queue(), ^{ delete self; });
    return;
  }
  if (displayLayer_) {
    AVSampleBufferDisplayLayer *dl = (__bridge AVSampleBufferDisplayLayer*)displayLayer_;
    if ([dl respondsToSelector:@selector(sampleBufferRenderer)] && dl.sampleBufferRenderer) {
      [dl.sampleBufferRenderer flushWithRemovalOfDisplayedImage:YES completionHandler:^{}];
    } else {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
      [dl flushAndRemoveImage];
#pragma clang diagnostic pop
    }
    CFBridgingRelease(displayLayer_);
    displayLayer_ = nullptr;
  }
  if (cachedFmt_) { CFRelease((CMFormatDescriptionRef)cachedFmt_); cachedFmt_ = nullptr; }
  if (audioRenderer_) { [(__bridge AVSampleBufferAudioRenderer*)audioRenderer_ flush]; CFBridgingRelease(audioRenderer_); audioRenderer_ = nullptr; }
  if (sync_) { [(__bridge AVSampleBufferRenderSynchronizer*)sync_ setRate:0.0]; CFBridgingRelease(sync_); sync_ = nullptr; }
  if (feedQueue_) { CFBridgingRelease(feedQueue_); feedQueue_ = nullptr; }
  // Release any inflight samples
  for (auto &it : inFlight_) {
    if (it.wasGPU && gpuInQueue_ > 0) --gpuInQueue_;
    if (it.sbuf) CFRelease((CMSampleBufferRef)it.sbuf);
  }
  inFlight_.clear();
}

void AVLayerVideoWidget::ensureLayer() {
  if (!nsView_) nsView_ = (__bridge void*)nsViewFromWidget(this);
  if (displayLayer_) return;
  if (![NSThread isMainThread]) {
    dispatch_sync(dispatch_get_main_queue(), ^{ this->ensureLayer(); });
    return;
  }
  NSView *view = (__bridge NSView*)nsView_;
  [view setWantsLayer:YES];
  AVSampleBufferDisplayLayer *dl = [AVSampleBufferDisplayLayer layer];
  dl.videoGravity = AVLayerVideoGravityResizeAspect;
  dl.needsDisplayOnBoundsChange = YES;
  [view setLayer:dl];
  displayLayer_ = (__bridge_retained void*)dl;

  AVSampleBufferAudioRenderer *ar = [AVSampleBufferAudioRenderer new];
  audioRenderer_ = (__bridge_retained void*)ar;
  AVSampleBufferRenderSynchronizer *sync = [AVSampleBufferRenderSynchronizer new];
  [sync addRenderer:dl];
  [sync addRenderer:ar];
  sync_ = (__bridge_retained void*)sync;
  started_ = false;
}

void AVLayerVideoWidget::attachLayerToHost() {
  if (![NSThread isMainThread]) { dispatch_async(dispatch_get_main_queue(), ^{ this->attachLayerToHost(); }); return; }
  if (!nsView_) nsView_ = (__bridge void*)nsViewFromWidget(this);
  NSView *view = (__bridge NSView*)nsView_;
  if (!view) return;
  if (!displayLayer_) ensureLayer();
  [view setWantsLayer:YES];
  if (displayLayer_ && view.layer != (__bridge CALayer*)displayLayer_) {
    [view setLayer:(__bridge CALayer*)displayLayer_];
  }
  updateLayerFrame();
}

void AVLayerVideoWidget::updateLayerFrame() {
  if (![NSThread isMainThread]) { dispatch_async(dispatch_get_main_queue(), ^{ this->updateLayerFrame(); }); return; }
  NSView *view = (__bridge NSView*)nsView_;
  if (!view || !displayLayer_) return;
  CALayer *layer = [view layer];
  layer.frame = view.bounds;
}

void AVLayerVideoWidget::showEvent(QShowEvent *e) {
  QWidget::showEvent(e);
  attachLayerToHost();
}

void AVLayerVideoWidget::resizeEvent(QResizeEvent *e) {
  QWidget::resizeEvent(e);
  updateLayerFrame();
}

void AVLayerVideoWidget::presentPixelBuffer(void *cvpix, double ptsSeconds) {
  if (!cvpix) return;
  ensureLayer();
  CVPixelBufferRef pix = (CVPixelBufferRef)cvpix;
  CFRetain(pix);
  __block CMVideoFormatDescriptionRef fmt = (CMVideoFormatDescriptionRef)cachedFmt_;
  const int w = (int)CVPixelBufferGetWidth(pix);
  const int h = (int)CVPixelBufferGetHeight(pix);
  const OSType pf = CVPixelBufferGetPixelFormatType(pix);
  if (!fmt || cachedW_ != w || cachedH_ != h || cachedPF_ != pf) {
    if (![NSThread isMainThread]) {
      dispatch_sync(dispatch_get_main_queue(), ^{
        if (cachedFmt_) { CFRelease((CMFormatDescriptionRef)cachedFmt_); cachedFmt_ = nullptr; }
        CMVideoFormatDescriptionRef nf = nullptr;
        if (CMVideoFormatDescriptionCreateForImageBuffer(kCFAllocatorDefault, pix, &nf) == noErr) {
          cachedFmt_ = nf;
          cachedW_ = w; cachedH_ = h; cachedPF_ = pf;
        }
      });
      fmt = (CMVideoFormatDescriptionRef)cachedFmt_;
    } else {
      if (cachedFmt_) { CFRelease((CMFormatDescriptionRef)cachedFmt_); cachedFmt_ = nullptr; }
      CMVideoFormatDescriptionRef nf = nullptr;
      if (CMVideoFormatDescriptionCreateForImageBuffer(kCFAllocatorDefault, pix, &nf) == noErr) {
        cachedFmt_ = nf;
        cachedW_ = w; cachedH_ = h; cachedPF_ = pf;
      }
      fmt = (CMVideoFormatDescriptionRef)cachedFmt_;
    }
  }
  if (!fmt) { CFRelease(pix); return; }

  // Build timing
  CMSampleTimingInfo timing{};
  if (ptsSeconds == ptsSeconds) timing.presentationTimeStamp = CMTimeMakeWithSeconds(ptsSeconds, 1000000);
  else timing.presentationTimeStamp = kCMTimeInvalid;
  timing.decodeTimeStamp = kCMTimeInvalid;
  timing.duration = kCMTimeInvalid;

  // Zero-copy path: do not make a CPU copy. If too many GPU frames are in-flight, we will drop this frame instead of copying.
  CVPixelBufferRef chosenPix = pix;

  CMSampleBufferRef sbuf = nullptr;
  if (CMSampleBufferCreateForImageBuffer(kCFAllocatorDefault, chosenPix, true, nullptr, nullptr, fmt, &timing, &sbuf) != noErr) {
    CFRelease(pix);
    return;
  }
  CFRelease(pix);

  // On first valid-PTS frame, align synchronizer time so absolute PTS render correctly
  if (!started_ && CMTIME_IS_VALID(timing.presentationTimeStamp)) {
    CMTime pts = timing.presentationTimeStamp;
    dispatch_async(dispatch_get_main_queue(), ^{
      AVSampleBufferRenderSynchronizer *sync = (__bridge AVSampleBufferRenderSynchronizer*)this->sync_;
      if (sync && !this->started_) { [sync setRate:1.0 time:pts]; this->started_ = true; }
    });
  }
  // Additionally, when we don't yet have a valid clock, prefer immediate display for a few startup frames
  if (!started_) {
    startupImmediate_ = 8;
  }

  // Determine if this is GPU-backed (for later accounting at enqueue time)
  bool isGPUForThis = (CVPixelBufferGetIOSurface((CVPixelBufferRef)CMSampleBufferGetImageBuffer(sbuf)) != nullptr);
  // Bounded enqueue; drop if full to avoid blocking UI thread
  {
    std::lock_guard<std::mutex> lock(this->layerMutex_);
    if (this->videoQueue_.size() >= this->maxQueue_) {
      if (isGPUForThis && this->gpuInQueue_ > 0) --this->gpuInQueue_;
      CFRelease(sbuf);
      return;
    }
    this->videoQueue_.push_back((void*)sbuf);
    this->videoIsGPU_.push_back(isGPUForThis);
  }
  // Start draining on main
  dispatch_async(dispatch_get_main_queue(), ^{ this->startFeedingIfNeededOnMain(); });
}

void AVLayerVideoWidget::enqueueAudioSample(void *sbuf) {
  if (!sbuf) return;
  ensureLayer();
  dispatch_async(dispatch_get_main_queue(), ^{
    AVSampleBufferAudioRenderer *ar = (__bridge AVSampleBufferAudioRenderer*)this->audioRenderer_;
    if (!ar) { CFRelease((CMSampleBufferRef)sbuf); return; }
    [ar enqueueSampleBuffer:(CMSampleBufferRef)sbuf];
    CFRelease((CMSampleBufferRef)sbuf);
  });
}

void AVLayerVideoWidget::setPlaybackRate(double rate) {
  dispatch_async(dispatch_get_main_queue(), ^{
    AVSampleBufferRenderSynchronizer *sync = (__bridge AVSampleBufferRenderSynchronizer*)this->sync_;
    if (!sync) return;
    [sync setRate:rate];
  });
}

void AVLayerVideoWidget::flushAndSeek(double seconds) {
  dispatch_async(dispatch_get_main_queue(), ^{
    AVSampleBufferDisplayLayer *dl = (__bridge AVSampleBufferDisplayLayer*)this->displayLayer_;
    AVSampleBufferAudioRenderer *ar = (__bridge AVSampleBufferAudioRenderer*)this->audioRenderer_;
    AVSampleBufferRenderSynchronizer *sync = (__bridge AVSampleBufferRenderSynchronizer*)this->sync_;
    if (dl) {
      if ([dl respondsToSelector:@selector(sampleBufferRenderer)] && dl.sampleBufferRenderer) {
        [dl.sampleBufferRenderer flushWithRemovalOfDisplayedImage:YES completionHandler:^{}];
      } else {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
        [dl flushAndRemoveImage];
#pragma clang diagnostic pop
      }
    }
    if (ar) { [ar flush]; }
    if (sync) {
      CMTime t = CMTimeMakeWithSeconds(seconds, 1000000);
      [sync setRate:0.0 time:t];
      [sync setRate:1.0];
    }
    this->started_ = true;
    // Clear queued samples
    {
      std::lock_guard<std::mutex> lock(this->layerMutex_);
      while (!this->videoQueue_.empty()) { CFRelease((CMSampleBufferRef)this->videoQueue_.front()); this->videoQueue_.pop_front(); }
      this->videoIsGPU_.clear();
      // Also release in-flight samples and reset GPU accounting
      for (auto &it : this->inFlight_) {
        if (it.wasGPU && this->gpuInQueue_ > 0) --this->gpuInQueue_;
        if (it.sbuf) CFRelease((CMSampleBufferRef)it.sbuf);
      }
      this->inFlight_.clear();
      this->gpuInQueue_ = 0;
    }
  });
}

void AVLayerVideoWidget::startFeedingIfNeededOnMain() {
  if (![NSThread isMainThread]) { dispatch_async(dispatch_get_main_queue(), ^{ this->startFeedingIfNeededOnMain(); }); return; }
  if (feeding_) return;
  id renderer = nil;
  AVSampleBufferDisplayLayer *dl = (__bridge AVSampleBufferDisplayLayer*)this->displayLayer_;
  if ([dl respondsToSelector:@selector(sampleBufferRenderer)] && dl.sampleBufferRenderer) renderer = dl.sampleBufferRenderer; else renderer = dl;
  if (![renderer respondsToSelector:@selector(requestMediaDataWhenReadyOnQueue:usingBlock:)]) {
    while (true) {
      if ([renderer respondsToSelector:@selector(isReadyForMoreMediaData)] && ![renderer isReadyForMoreMediaData]) break;
      CMSampleBufferRef sb = nullptr;
      bool wasGPU = false;
      {
        std::lock_guard<std::mutex> lock(this->layerMutex_);
        if (videoQueue_.empty()) break;
        // Enforce GPU in-flight cap here: if next frame is GPU and cap reached, wait for drain
        // Only enforce cap after playback has actually started and the sync clock is valid
        bool enforceCap = started_;
        if (enforceCap) {
          AVSampleBufferRenderSynchronizer *sync = (__bridge AVSampleBufferRenderSynchronizer*)this->sync_;
          CMTime ct = sync ? [sync currentTime] : kCMTimeInvalid;
          if (!CMTIME_IS_VALID(ct)) enforceCap = false;
        }
        if (enforceCap && !videoIsGPU_.empty() && videoIsGPU_.front() && gpuInQueue_ >= 4) {
          break;
        }
        sb = (CMSampleBufferRef)videoQueue_.front();
        videoQueue_.pop_front();
        if (!videoIsGPU_.empty()) { wasGPU = videoIsGPU_.front(); videoIsGPU_.pop_front(); }
      }
      if (!sb) break;
      if (!started_) { AVSampleBufferRenderSynchronizer *sync = (__bridge AVSampleBufferRenderSynchronizer*)this->sync_; [sync setRate:1.0]; started_ = true; }
      // If this frame is already late, or during startup, hint immediate display to keep motion
      {
        AVSampleBufferRenderSynchronizer *sync = (__bridge AVSampleBufferRenderSynchronizer*)this->sync_;
        if (sync) {
          CMTime ct = [sync currentTime];
          CMTime pt = CMSampleBufferGetPresentationTimeStamp(sb);
          if (CMTIME_IS_VALID(ct) && CMTIME_IS_VALID(pt)) {
            double ahead = CMTimeGetSeconds(pt) - CMTimeGetSeconds(ct);
            if (ahead < -0.03 || startupImmediate_ > 0) { // late or during startup
              CFArrayRef arr = CMSampleBufferGetSampleAttachmentsArray(sb, true);
              if (arr && CFArrayGetCount(arr) > 0) {
                CFMutableDictionaryRef md = (CFMutableDictionaryRef)CFArrayGetValueAtIndex(arr, 0);
                CFDictionarySetValue(md, kCMSampleAttachmentKey_DisplayImmediately, kCFBooleanTrue);
              }
            }
          }
          else if (startupImmediate_ > 0) {
            CFArrayRef arr = CMSampleBufferGetSampleAttachmentsArray(sb, true);
            if (arr && CFArrayGetCount(arr) > 0) {
              CFMutableDictionaryRef md = (CFMutableDictionaryRef)CFArrayGetValueAtIndex(arr, 0);
              CFDictionarySetValue(md, kCMSampleAttachmentKey_DisplayImmediately, kCFBooleanTrue);
            }
          }
        }
      }
      [renderer enqueueSampleBuffer:sb];
      // Track in-flight until displayed (based on sync time)
      CMTime t = CMSampleBufferGetPresentationTimeStamp(sb);
      double pts = CMTIME_IS_VALID(t) ? CMTimeGetSeconds(t) : std::numeric_limits<double>::quiet_NaN();
      {
        std::lock_guard<std::mutex> lock(this->layerMutex_);
        if (wasGPU) ++gpuInQueue_;
        inFlight_.push_back({ (void*)sb, pts, (char)wasGPU });
      }
      if (startupImmediate_ > 0) --startupImmediate_;
      drainInflightByTimeOnMain();
      qcv_.notify_one();
    }
    return;
  }
  if (videoQueue_.empty()) return;
  feeding_ = true;
  dispatch_queue_t q = (__bridge dispatch_queue_t)feedQueue_;
  __block AVLayerVideoWidget *weakSelf = this;
  [renderer requestMediaDataWhenReadyOnQueue:q usingBlock:^{
    if (!weakSelf) return;
    while ([renderer respondsToSelector:@selector(isReadyForMoreMediaData)] ? [renderer isReadyForMoreMediaData] : YES) {
      CMSampleBufferRef sb = nullptr;
      bool wasGPU = false;
      {
        std::lock_guard<std::mutex> lock(weakSelf->layerMutex_);
        if (weakSelf->videoQueue_.empty()) break;
        bool enforceCap = weakSelf->started_;
        if (enforceCap) {
          AVSampleBufferRenderSynchronizer *sync = (__bridge AVSampleBufferRenderSynchronizer*)weakSelf->sync_;
          CMTime ct = sync ? [sync currentTime] : kCMTimeInvalid;
          if (!CMTIME_IS_VALID(ct)) enforceCap = false;
        }
        if (enforceCap && !weakSelf->videoIsGPU_.empty() && weakSelf->videoIsGPU_.front() && weakSelf->gpuInQueue_ >= 4) {
          break; // wait for inflight drain to restart feeding
        }
        sb = (CMSampleBufferRef)weakSelf->videoQueue_.front();
        weakSelf->videoQueue_.pop_front();
        if (!weakSelf->videoIsGPU_.empty()) { wasGPU = weakSelf->videoIsGPU_.front(); weakSelf->videoIsGPU_.pop_front(); }
      }
      if (!sb) break;
      if (!weakSelf->started_) { AVSampleBufferRenderSynchronizer *sync = (__bridge AVSampleBufferRenderSynchronizer*)weakSelf->sync_; [sync setRate:1.0]; weakSelf->started_ = true; }
      // Mark late frames or startup frames for immediate display
      {
        AVSampleBufferRenderSynchronizer *sync = (__bridge AVSampleBufferRenderSynchronizer*)weakSelf->sync_;
        if (sync) {
          CMTime ct = [sync currentTime];
          CMTime pt = CMSampleBufferGetPresentationTimeStamp(sb);
          if (CMTIME_IS_VALID(ct) && CMTIME_IS_VALID(pt)) {
            double ahead = CMTimeGetSeconds(pt) - CMTimeGetSeconds(ct);
            if (ahead < -0.03 || weakSelf->startupImmediate_ > 0) {
              CFArrayRef arr = CMSampleBufferGetSampleAttachmentsArray(sb, true);
              if (arr && CFArrayGetCount(arr) > 0) {
                CFMutableDictionaryRef md = (CFMutableDictionaryRef)CFArrayGetValueAtIndex(arr, 0);
                CFDictionarySetValue(md, kCMSampleAttachmentKey_DisplayImmediately, kCFBooleanTrue);
              }
            }
          }
          else if (weakSelf->startupImmediate_ > 0) {
            CFArrayRef arr = CMSampleBufferGetSampleAttachmentsArray(sb, true);
            if (arr && CFArrayGetCount(arr) > 0) {
              CFMutableDictionaryRef md = (CFMutableDictionaryRef)CFArrayGetValueAtIndex(arr, 0);
              CFDictionarySetValue(md, kCMSampleAttachmentKey_DisplayImmediately, kCFBooleanTrue);
            }
          }
        }
      }
      [renderer enqueueSampleBuffer:sb];
      CMTime t = CMSampleBufferGetPresentationTimeStamp(sb);
      double pts = CMTIME_IS_VALID(t) ? CMTimeGetSeconds(t) : std::numeric_limits<double>::quiet_NaN();
      {
        std::lock_guard<std::mutex> lock(weakSelf->layerMutex_);
        if (wasGPU) ++weakSelf->gpuInQueue_;
        weakSelf->inFlight_.push_back({ (void*)sb, pts, (char)wasGPU });
      }
      if (weakSelf->startupImmediate_ > 0) --weakSelf->startupImmediate_;
      weakSelf->drainInflightByTimeOnMain();
      weakSelf->qcv_.notify_one();
    }
    if (weakSelf->videoQueue_.empty()) {
      weakSelf->feeding_ = false;
      if ([renderer respondsToSelector:@selector(stopRequestingMediaData)]) [renderer stopRequestingMediaData];
    }
  }];
}

void AVLayerVideoWidget::drainInflightByTimeOnMain() {
  if (![NSThread isMainThread]) { dispatch_async(dispatch_get_main_queue(), ^{ this->drainInflightByTimeOnMain(); }); return; }
  AVSampleBufferRenderSynchronizer *sync = (__bridge AVSampleBufferRenderSynchronizer*)this->sync_;
  if (!sync) return;
  CMTime ct = [sync currentTime];
  if (!CMTIME_IS_VALID(ct)) return;
  double now = CMTimeGetSeconds(ct);
  const double epsilon = 0.005; // 5ms tolerance
  {
    std::lock_guard<std::mutex> lock(this->layerMutex_);
    while (!inFlight_.empty()) {
      auto &it = inFlight_.front();
      double pts = it.pts;
      if (pts == pts) { // not NaN
        if (now + epsilon < pts) break; // not yet shown
      } else if (inFlight_.size() <= maxInFlight_) {
        break; // keep a few no-PTS samples
      }
      if (it.wasGPU && gpuInQueue_ > 0) --gpuInQueue_;
      CFRelease((CMSampleBufferRef)it.sbuf);
      inFlight_.pop_front();
    }
    // Safety cap
    while (inFlight_.size() > maxInFlight_) {
      auto &it = inFlight_.front();
      if (it.wasGPU && gpuInQueue_ > 0) --gpuInQueue_;
      CFRelease((CMSampleBufferRef)it.sbuf);
      inFlight_.pop_front();
    }
  }
  bool hasQueued = false;
  {
    std::lock_guard<std::mutex> lock(this->layerMutex_);
    hasQueued = !videoQueue_.empty();
  }
  if (hasQueued) startFeedingIfNeededOnMain();
}
