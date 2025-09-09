#import <Cocoa/Cocoa.h>
#import <QuartzCore/QuartzCore.h>
#import <CoreMedia/CoreMedia.h>
#import <CoreVideo/CoreVideo.h>
#import <CoreVideo/CVPixelBufferIOSurface.h>
#import <AVFoundation/AVFoundation.h>

#include <string>
#include <mutex>
#include <deque>
#include <condition_variable>

class VideoRenderer {
public:
  VideoRenderer() = default;
  ~VideoRenderer();

  bool createWindow(int width, int height, const std::string &title);
  void present(CVPixelBufferRef pix, double pts_seconds);
  void enqueueAudio(CMSampleBufferRef sbuf);
  void shutdown();
  void setDropWhenNotReady(bool v) { dropWhenNotReady_ = v; }

private:
  NSWindow *window_ = nil;
  NSView *contentView_ = nil;
  AVSampleBufferDisplayLayer *displayLayer_ = nil;
  AVSampleBufferAudioRenderer *audioRenderer_ = nil;
  AVSampleBufferRenderSynchronizer *sync_ = nil;
  bool started_ = false;
  std::mutex layer_mutex_;
  void ensureStartedOnMain();
  // Cache to avoid creating a CMVideoFormatDescription for every frame
  CMVideoFormatDescriptionRef cachedFmt_ = nil;
  int cachedWidth_ = 0;
  int cachedHeight_ = 0;
  OSType cachedPixFmt_ = 0;
  // Bounded video queue and feeder
  std::deque<CMSampleBufferRef> videoQueue_;
  std::deque<char> videoIsGPU_;
  size_t gpuInQueue_ = 0;
  size_t maxQueue_ = 80; // cap to ~80 frames ahead
  dispatch_queue_t feedQueue_ = nil;
  bool feeding_ = false;
  void startFeedingIfNeededOnMain();
  std::condition_variable_any qcv_;
public:
  void setRate(double rate);
  void flushAndSetTime(double sec);
  double currentTimeSeconds() const;
  NSRect windowFrameOnMain() const {
    if (!contentView_) return NSMakeRect(0,0,0,0);
    return [[contentView_ window] frame];
  }
  bool dropWhenNotReady_ = false;
  
};

VideoRenderer::~VideoRenderer() {
  shutdown();
}

bool VideoRenderer::createWindow(int width, int height, const std::string &title) {
  if (![NSThread isMainThread]) {
    __block bool result = false;
    dispatch_sync(dispatch_get_main_queue(), ^{ result = this->createWindow(width, height, title); });
    return result;
  }
  [NSApplication sharedApplication];
  [NSApp setActivationPolicy:NSApplicationActivationPolicyRegular];

    NSRect rect = NSMakeRect(0, 0, width, height);
    window_ = [[NSWindow alloc] initWithContentRect:rect
                                         styleMask:(NSWindowStyleMaskTitled | NSWindowStyleMaskClosable | NSWindowStyleMaskResizable)
                                           backing:NSBackingStoreBuffered defer:NO];
    [window_ setTitle:[NSString stringWithUTF8String:title.c_str()]];
    [window_ center];
    [window_ makeKeyAndOrderFront:nil];
    [NSApp activateIgnoringOtherApps:YES];

    contentView_ = [window_ contentView];
    [contentView_ setWantsLayer:YES];

    displayLayer_ = [AVSampleBufferDisplayLayer layer];
    displayLayer_.videoGravity = AVLayerVideoGravityResizeAspect; // keep aspect in fullscreen
    displayLayer_.needsDisplayOnBoundsChange = YES;
    // Use displayLayer_ as the view's backing layer so it automatically resizes
    [contentView_ setLayer:displayLayer_];

    // Create audio renderer + synchronizer for A/V sync
    audioRenderer_ = [AVSampleBufferAudioRenderer new];
    sync_ = [AVSampleBufferRenderSynchronizer new];
    [sync_ addRenderer:displayLayer_];
    [sync_ addRenderer:audioRenderer_];
    feedQueue_ = dispatch_queue_create("com.vtbapp.feed", DISPATCH_QUEUE_SERIAL);
  return true;
}

void VideoRenderer::ensureStartedOnMain() {
  if (!started_) {
    // Do not reset synchronizer time here; present() will align to first PTS
    started_ = true;
    [sync_ setRate:1.0];
  }
}

void VideoRenderer::present(CVPixelBufferRef pix, double pts_seconds) {
  if (!pix) return;
  CFRetain(pix);
  // Build CMSampleBuffer off-main to avoid blocking UI
  if (!this->displayLayer_) { CFRelease(pix); return; }

  // Build or reuse a video format description for this image buffer
    const int w = (int)CVPixelBufferGetWidth(pix);
    const int h = (int)CVPixelBufferGetHeight(pix);
    const OSType pf = CVPixelBufferGetPixelFormatType(pix);
    if (!this->cachedFmt_ || this->cachedWidth_ != w || this->cachedHeight_ != h || this->cachedPixFmt_ != pf) {
      // Create on main to align with CoreMedia expectations
      __block OSStatus sdesc = noErr;
      __block CMVideoFormatDescriptionRef newFmt = NULL;
      dispatch_sync(dispatch_get_main_queue(), ^{
        if (this->cachedFmt_) { CFRelease(this->cachedFmt_); this->cachedFmt_ = nil; }
        sdesc = CMVideoFormatDescriptionCreateForImageBuffer(kCFAllocatorDefault, pix, &newFmt);
      });
      if (sdesc != noErr) { CFRelease(pix); return; }
      this->cachedFmt_ = newFmt;
      this->cachedWidth_ = w;
      this->cachedHeight_ = h;
      this->cachedPixFmt_ = pf;
    }

    CMSampleTimingInfo timing = {0};
    // If pts_seconds is NaN, enqueue with invalid time for immediate display
    if (pts_seconds == pts_seconds) { // check not NaN
      CMTime pts = CMTimeMakeWithSeconds(pts_seconds, 1000000);
      timing.presentationTimeStamp = pts;
      timing.duration = kCMTimeInvalid;
      timing.decodeTimeStamp = kCMTimeInvalid;
      if (!this->started_) {
        // Align synchronizer to first sample's PTS so absolute PTS render correctly
        dispatch_async(dispatch_get_main_queue(), ^{
          if (!this->started_) {
            [this->sync_ setRate:1.0 time:pts];
            this->started_ = true;
          }
        });
      }
    } else {
      timing.presentationTimeStamp = kCMTimeInvalid;
      timing.duration = kCMTimeInvalid;
      timing.decodeTimeStamp = kCMTimeInvalid;
    }

    CMSampleBufferRef sbuf = NULL;
    CVPixelBufferRef chosenPix =
                                                     // Decide whether to keep GPU pix or copy to CPU
                                                     ([](CVPixelBufferRef src, size_t &gpuCount)->CVPixelBufferRef{
                                                        CVPixelBufferRef chosen = src;
                                                        bool isGPU = false;
                                                        IOSurfaceRef srf = CVPixelBufferGetIOSurface(src);
                                                        isGPU = (srf != nullptr);
                                                        if (isGPU && gpuCount >= 4) {
                                                          // Make a CPU copy
                                                          const size_t w = CVPixelBufferGetWidth(src);
                                                          const size_t h = CVPixelBufferGetHeight(src);
                                                          const OSType pf = CVPixelBufferGetPixelFormatType(src);
                                                          CVPixelBufferRef cpu = nullptr;
                                                          if (CVPixelBufferCreate(kCFAllocatorDefault, (int)w, (int)h, pf, nullptr, &cpu) == kCVReturnSuccess && cpu) {
                                                            CVPixelBufferLockBaseAddress(src, kCVPixelBufferLock_ReadOnly);
                                                            CVPixelBufferLockBaseAddress(cpu, 0);
                                                            size_t planes = CVPixelBufferGetPlaneCount(src);
                                                            if (planes > 0) {
                                                              for (size_t p = 0; p < planes; ++p) {
                                                                void *s = CVPixelBufferGetBaseAddressOfPlane(src, p);
                                                                void *d = CVPixelBufferGetBaseAddressOfPlane(cpu, p);
                                                                size_t ss = CVPixelBufferGetBytesPerRowOfPlane(src, p);
                                                                size_t ds = CVPixelBufferGetBytesPerRowOfPlane(cpu, p);
                                                                size_t ph = CVPixelBufferGetHeightOfPlane(src, p);
                                                                size_t rb = std::min(ss, ds);
                                                                for (size_t r = 0; r < ph; ++r) memcpy((uint8_t*)d + r*ds, (uint8_t*)s + r*ss, rb);
                                                              }
                                                            } else {
                                                              void *s = CVPixelBufferGetBaseAddress(src);
                                                              void *d = CVPixelBufferGetBaseAddress(cpu);
                                                              size_t ss = CVPixelBufferGetBytesPerRow(src);
                                                              size_t ds = CVPixelBufferGetBytesPerRow(cpu);
                                                              size_t rb = std::min(ss, ds);
                                                              for (size_t r = 0; r < h; ++r) memcpy((uint8_t*)d + r*ds, (uint8_t*)s + r*ss, rb);
                                                            }
                                                            CVPixelBufferUnlockBaseAddress(cpu, 0);
                                                            CVPixelBufferUnlockBaseAddress(src, kCVPixelBufferLock_ReadOnly);
                                                            chosen = cpu; // return CPU buffer; caller will transfer ownership to CMSampleBuffer
                                                          }
                                                        }
                                                        return chosen;
                                                     })(pix, this->gpuInQueue_);
    OSStatus s2 = CMSampleBufferCreateForImageBuffer(kCFAllocatorDefault,
                                                     chosenPix,
                                                     true,
                                                     NULL,
                                                     NULL,
                                                     this->cachedFmt_,
                                                     &timing,
                                                     &sbuf);
    // Release our reference to chosenPix; CMSampleBuffer retains it
    if (chosenPix && chosenPix != pix) { CFRelease(chosenPix); }
    if (s2 != noErr) { CFRelease(pix); return; }
    // Track whether this sample uses a GPU-backed pixel buffer
    bool isGPUForThis = false;
    if (CFArrayRef attachments = CMSampleBufferGetSampleAttachmentsArray(sbuf, false)) {
      // We cannot directly know; approximate via original pix IOSurface
      extern IOSurfaceRef CVPixelBufferGetIOSurface(CVPixelBufferRef) __attribute__((weak_import));
      if (&CVPixelBufferGetIOSurface != nullptr) {
        CVImageBufferRef ib = CMSampleBufferGetImageBuffer(sbuf);
        if (ib) {
          isGPUForThis = (CVPixelBufferGetIOSurface((CVPixelBufferRef)ib) != nullptr);
        }
      }
    }
    if (isGPUForThis) ++this->gpuInQueue_;
    // Block producer when full; only purge on display
    {
      std::unique_lock<std::mutex> lock(this->layer_mutex_);
      qcv_.wait(lock, [&]{ return this->videoQueue_.size() < this->maxQueue_; });
      this->videoQueue_.push_back(sbuf); // ownership transferred to queue
      this->videoIsGPU_.push_back(isGPUForThis);
    }
    dispatch_async(dispatch_get_main_queue(), ^{
      this->ensureStartedOnMain();
      this->startFeedingIfNeededOnMain();
    });
    CFRelease(pix);
}


void VideoRenderer::startFeedingIfNeededOnMain() {
  if (![NSThread isMainThread]) {
    dispatch_async(dispatch_get_main_queue(), ^{ this->startFeedingIfNeededOnMain(); });
    return;
  }
  if (feeding_) return;
  id renderer = nil;
  if ([displayLayer_ respondsToSelector:@selector(sampleBufferRenderer)] && displayLayer_.sampleBufferRenderer) {
    renderer = displayLayer_.sampleBufferRenderer;
  } else {
    renderer = displayLayer_;
  }
  if (![renderer respondsToSelector:@selector(requestMediaDataWhenReadyOnQueue:usingBlock:)]) {
    // Immediate best-effort drain
    while (true) {
      if ([renderer respondsToSelector:@selector(isReadyForMoreMediaData)] && ![renderer isReadyForMoreMediaData]) break;
      CMSampleBufferRef sb = nullptr;
      {
        std::lock_guard<std::mutex> lock(this->layer_mutex_);
        if (videoQueue_.empty()) break;
        sb = videoQueue_.front();
        videoQueue_.pop_front();
        if (!videoIsGPU_.empty()) {
          bool wasGPU = videoIsGPU_.front();
          videoIsGPU_.pop_front();
          if (wasGPU && gpuInQueue_ > 0) --gpuInQueue_;
        }
      }
      if (!sb) break;
      [renderer enqueueSampleBuffer:sb];
      CFRelease(sb);
      qcv_.notify_one();
    }
    return;
  }
  if (videoQueue_.empty()) return;
  feeding_ = true;
  __block VideoRenderer *weakSelf = this;
  [renderer requestMediaDataWhenReadyOnQueue:feedQueue_ usingBlock:^{
    if (!weakSelf) return;
    while ([renderer respondsToSelector:@selector(isReadyForMoreMediaData)] ? [renderer isReadyForMoreMediaData] : YES) {
      CMSampleBufferRef sb = nullptr;
      {
        std::lock_guard<std::mutex> lock(weakSelf->layer_mutex_);
        if (weakSelf->videoQueue_.empty()) break;
        sb = weakSelf->videoQueue_.front();
        weakSelf->videoQueue_.pop_front();
        if (!weakSelf->videoIsGPU_.empty()) {
          bool wasGPU = weakSelf->videoIsGPU_.front();
          weakSelf->videoIsGPU_.pop_front();
          if (wasGPU && weakSelf->gpuInQueue_ > 0) --weakSelf->gpuInQueue_;
        }
      }
      if (!sb) break;
      [renderer enqueueSampleBuffer:sb];
      CFRelease(sb);
      weakSelf->qcv_.notify_one();
    }
    // No proactive purge; only pop when displayed
    if (weakSelf->videoQueue_.empty()) {
      weakSelf->feeding_ = false;
      if ([renderer respondsToSelector:@selector(stopRequestingMediaData)]) {
        [renderer stopRequestingMediaData];
      }
    }
  }];
}

void VideoRenderer::enqueueAudio(CMSampleBufferRef sbuf) {
  if (!sbuf) return;
  CFRetain(sbuf);
  dispatch_async(dispatch_get_main_queue(), ^{
    if (!this->audioRenderer_) { CFRelease(sbuf); return; }
    this->ensureStartedOnMain();
    [this->audioRenderer_ enqueueSampleBuffer:sbuf];
    CFRelease(sbuf);
  });
}

void VideoRenderer::shutdown() {
  if (![NSThread isMainThread]) {
    dispatch_sync(dispatch_get_main_queue(), ^{ this->shutdown(); });
    return;
  }
    if (this->displayLayer_) {
      if ([this->displayLayer_ respondsToSelector:@selector(sampleBufferRenderer)] && this->displayLayer_.sampleBufferRenderer) {
        [this->displayLayer_.sampleBufferRenderer flushWithRemovalOfDisplayedImage:YES completionHandler:^{}];
      } else {
        #pragma clang diagnostic push
        #pragma clang diagnostic ignored "-Wdeprecated-declarations"
        [this->displayLayer_ flushAndRemoveImage];
        #pragma clang diagnostic pop
      }
      this->displayLayer_ = nil;
    }
    // Clear queued samples
    {
      std::lock_guard<std::mutex> lock(this->layer_mutex_);
      while (!this->videoQueue_.empty()) {
        CFRelease(this->videoQueue_.front());
        this->videoQueue_.pop_front();
      }
    }
    if (this->cachedFmt_) { CFRelease(this->cachedFmt_); this->cachedFmt_ = nil; }
    if (this->audioRenderer_) {
      [this->audioRenderer_ flush];
      this->audioRenderer_ = nil;
    }
    if (this->sync_) {
      [this->sync_ setRate:0.0];
      this->sync_ = nil;
    }
    if (this->window_) {
      [this->window_ orderOut:nil];
      this->window_ = nil;
    }
    this->contentView_ = nil;
}

// Expose C++ interface to the rest of the app
extern "C" {
  VideoRenderer* VideoRendererCreate(int width, int height, const char* title) {
    auto *vr = new VideoRenderer();
    if (!vr->createWindow(width, height, title ? std::string(title) : std::string("VideoToolBoxApp"))) {
      delete vr;
      return nullptr;
    }
    return vr;
  }

  void VideoRendererSetRate(VideoRenderer* vr, double rate) { if (vr) vr->setRate(rate); }
  void VideoRendererFlushAndSetTime(VideoRenderer* vr, double sec) { if (vr) vr->flushAndSetTime(sec); }
  double VideoRendererGetCurrentTime(VideoRenderer* vr) { return vr ? vr->currentTimeSeconds() : 0.0; }
  NSRect VideoRendererGetWindowFrame(VideoRenderer* vr) {
    if (!vr) return NSMakeRect(0,0,0,0);
    __block NSRect r = NSMakeRect(0,0,0,0);
    if (![NSThread isMainThread]) {
      dispatch_sync(dispatch_get_main_queue(), ^{ r = vr->windowFrameOnMain(); });
    } else {
      r = vr->windowFrameOnMain();
    }
    return r;
  }

  void VideoRendererSetDropPolicy(VideoRenderer* vr, bool dropWhenNotReady) {
    if (!vr) return;
    vr->setDropWhenNotReady(dropWhenNotReady);
  }

  void VideoRendererPresent(VideoRenderer* vr, CVPixelBufferRef pix, double pts_seconds) {
    if (vr) vr->present(pix, pts_seconds);
  }

}

void VideoRenderer::setRate(double rate) {
  if (![NSThread isMainThread]) { dispatch_async(dispatch_get_main_queue(), ^{ this->setRate(rate); }); return; }
  [sync_ setRate:rate];
}

void VideoRenderer::flushAndSetTime(double sec) {
  if (![NSThread isMainThread]) { dispatch_async(dispatch_get_main_queue(), ^{ this->flushAndSetTime(sec); }); return; }
  // Clear queued samples
  {
    std::lock_guard<std::mutex> lock(this->layer_mutex_);
    while (!this->videoQueue_.empty()) { CFRelease(this->videoQueue_.front()); this->videoQueue_.pop_front(); }
    this->videoIsGPU_.clear();
    this->gpuInQueue_ = 0;
  }
  if (this->displayLayer_) {
    if ([this->displayLayer_ respondsToSelector:@selector(sampleBufferRenderer)] && this->displayLayer_.sampleBufferRenderer) {
      [this->displayLayer_.sampleBufferRenderer flushWithRemovalOfDisplayedImage:YES completionHandler:^{}];
    } else {
      #pragma clang diagnostic push
      #pragma clang diagnostic ignored "-Wdeprecated-declarations"
      [this->displayLayer_ flushAndRemoveImage];
      #pragma clang diagnostic pop
    }
  }
  if (this->audioRenderer_) {
    [this->audioRenderer_ flush];
  }
  CMTime t = CMTimeMakeWithSeconds(sec, 1000000);
  [sync_ setRate:0.0 time:t];
  // Let the next present() align the synchronizer to incoming PTS
  this->started_ = false;
}

double VideoRenderer::currentTimeSeconds() const {
  __block double s = 0.0;
  if (![NSThread isMainThread]) {
    dispatch_sync(dispatch_get_main_queue(), ^{ s = CMTIME_IS_VALID([sync_ currentTime]) ? CMTimeGetSeconds([sync_ currentTime]) : 0.0; });
  } else {
    s = CMTIME_IS_VALID([sync_ currentTime]) ? CMTimeGetSeconds([sync_ currentTime]) : 0.0;
  }
  return s;
}

extern "C" {

  void VideoRendererEnqueueAudio(VideoRenderer* vr, CMSampleBufferRef sbuf) {
    if (vr) vr->enqueueAudio(sbuf);
  }

  void VideoRendererDestroy(VideoRenderer* vr) {
    if (!vr) return;
    vr->shutdown();
    delete vr;
  }
}
