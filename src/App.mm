#import <Cocoa/Cocoa.h>
#import <CoreMedia/CoreMedia.h>
#include <thread>
#include <atomic>
#include <iostream>

#include "FFmpegDecoder.hpp"

@interface AppDelegate : NSObject <NSApplicationDelegate>
@end

@implementation AppDelegate
- (BOOL)applicationShouldTerminateAfterLastWindowClosed:(NSApplication *)sender { return YES; }
@end

// Controller to handle UI actions and keep strong refs
// Minimal forwards so this section can call C API
struct VideoRenderer;
extern "C" {
  void VideoRendererSetRate(struct VideoRenderer *vr, double rate);
  void VideoRendererFlushAndSetTime(struct VideoRenderer *vr, double sec);
}

@interface ControlsController : NSObject
@property(nonatomic, assign) FFmpegDecoder *decoder;
@property(nonatomic, assign) struct VideoRenderer *renderer;
@property(nonatomic, strong) NSSlider *slider;
@property(nonatomic, strong) NSButton *playPauseButton;
@property(nonatomic, assign) BOOL isPlaying;
- (IBAction)onPlayPause:(id)sender;
- (IBAction)onStop:(id)sender;
- (IBAction)onSliderChanged:(id)sender;
@end

@implementation ControlsController
- (IBAction)onPlayPause:(id)sender {
  self.isPlaying = (self.playPauseButton.state == NSControlStateValueOn);
  [self.playPauseButton setTitle:(self.isPlaying ? @"Pause" : @"Play")];
  if (self.decoder) self.decoder->set_paused(!self.isPlaying);
  if (self.renderer) VideoRendererSetRate(self.renderer, self.isPlaying ? 1.0 : 0.0);
}

- (IBAction)onStop:(id)sender {
  if (self.decoder) self.decoder->stop();
  if (self.renderer) VideoRendererSetRate(self.renderer, 0.0);
}

- (IBAction)onSliderChanged:(id)sender {
  double sec = [self.slider doubleValue];
  if (self.decoder) {
    self.decoder->set_paused(true);
    self.decoder->request_seek(sec);
    self.decoder->reset_timeline_after_seek();
  }
  if (self.renderer) VideoRendererFlushAndSetTime(self.renderer, sec);
  if (self.isPlaying && self.decoder) {
    self.decoder->set_paused(false);
    if (self.renderer) VideoRendererSetRate(self.renderer, 1.0);
  }
}
@end

// Forward declarations for the renderer C API
extern "C" {
  struct VideoRenderer;
  VideoRenderer* VideoRendererCreate(int width, int height, const char* title);
  void VideoRendererPresent(VideoRenderer* vr, CVPixelBufferRef pix, double pts_seconds);
  void VideoRendererEnqueueAudio(VideoRenderer* vr, CMSampleBufferRef sbuf);
  void VideoRendererDestroy(VideoRenderer* vr);
  void VideoRendererSetDropPolicy(VideoRenderer* vr, bool dropWhenNotReady);
  void VideoRendererSetRate(VideoRenderer* vr, double rate);
  void VideoRendererFlushAndSetTime(VideoRenderer* vr, double sec);
  double VideoRendererGetCurrentTime(VideoRenderer* vr);
  NSRect VideoRendererGetWindowFrame(VideoRenderer* vr);
}

int main(int argc, const char * argv[]) {
  if (argc < 2) {
    std::cerr << "Usage: VideoToolBoxApp [--require-hw] <video_file>" << std::endl;
    return 1;
  }
  bool require_hw = false;
  
  std::string path;
  for (int i = 1; i < argc; ++i) {
    std::string a = argv[i];
    if (a == "--require-hw") {
      require_hw = true;
    } else if (a.rfind("--", 0) == 0) {
      std::cerr << "Unknown option: " << a << std::endl;
      return 1;
    } else {
      path = a;
    }
  }
  if (path.empty()) {
    std::cerr << "Missing <video_file>" << std::endl;
    return 1;
  }

  // No FFmpeg needed; AVFoundation handles file IO

  // Initialize NSApplication on the main thread (we are already on main)
  VideoRenderer* renderer = nullptr;
  [NSApplication sharedApplication];
  static AppDelegate *appDelegate;
  appDelegate = [AppDelegate new];
  [NSApp setDelegate:appDelegate];
  renderer = VideoRendererCreate(1280, 720, "VideoToolBoxApp");
  if (!renderer) {
    std::cerr << "Failed to create renderer window" << std::endl;
    return 1;
  }
  

  // Set up decoder
  FFmpegDecoder decoder;
  decoder.set_require_hw(require_hw);
  std::string err;
  if (!decoder.open(path, err)) {
    std::cerr << "Decoder open failed: " << err << std::endl;
    VideoRendererDestroy(renderer);
    return 1;
  }

  std::atomic<bool> finished{false};
  decoder.set_frame_callback([&](CVPixelBufferRef pix, double pts){
    VideoRendererPresent(renderer, pix, pts);
  });
  decoder.set_audio_callback([&](CMSampleBufferRef sbuf){
    VideoRendererEnqueueAudio(renderer, sbuf);
  });

  // Controls UI (floating, positioned near bottom of video window)
  NSRect vframe = VideoRendererGetWindowFrame(renderer);
  CGFloat ctrlW = 600, ctrlH = 60;
  NSRect ctrlRect = NSMakeRect(NSMinX(vframe) + (NSWidth(vframe)-ctrlW)/2, NSMinY(vframe) + 20, ctrlW, ctrlH);
  NSWindow *ctrlWin = [[NSWindow alloc] initWithContentRect:ctrlRect styleMask:(NSWindowStyleMaskTitled | NSWindowStyleMaskClosable | NSWindowStyleMaskUtilityWindow) backing:NSBackingStoreBuffered defer:NO];
  [ctrlWin setLevel:NSFloatingWindowLevel];
  [ctrlWin setTitle:@"Controls"];
  NSView *cv = [ctrlWin contentView];

  NSButton *playPause = [NSButton buttonWithTitle:@"Pause" target:nil action:nil];
  [playPause setButtonType:NSButtonTypeToggle];
  [playPause setState:NSControlStateValueOn];
  [playPause setFrame:NSMakeRect(10, 20, 80, 30)];
  [cv addSubview:playPause];

  NSButton *stopBtn = [NSButton buttonWithTitle:@"Stop" target:nil action:nil];
  [stopBtn setFrame:NSMakeRect(100, 20, 80, 30)];
  [cv addSubview:stopBtn];

  double duration = decoder.duration_seconds();
  NSSlider *slider = [NSSlider sliderWithValue:0 minValue:0 maxValue:(duration > 0 ? duration : 0) target:nil action:nil];
  [slider setFrame:NSMakeRect(190, 20, 380, 30)];
  [slider setContinuous:YES];
  [cv addSubview:slider];

  // Controller instance retained for the app lifetime
  static ControlsController *controller;
  controller = [ControlsController new];
  controller.decoder = &decoder;
  controller.renderer = renderer;
  controller.slider = slider;
  controller.playPauseButton = playPause;
  controller.isPlaying = YES;
  VideoRendererSetRate(renderer, 1.0);

  [playPause setTarget:controller];
  [playPause setAction:@selector(onPlayPause:)];

  [stopBtn setTarget:controller];
  [stopBtn setAction:@selector(onStop:)];

  [slider setTarget:controller];
  [slider setAction:@selector(onSliderChanged:)];

  [ctrlWin makeKeyAndOrderFront:nil];

  // Timer to update slider with current time
  __block NSTimer *timer = [NSTimer scheduledTimerWithTimeInterval:0.25 repeats:YES block:^(NSTimer * _Nonnull t){
    double cur = VideoRendererGetCurrentTime(renderer);
    if (![slider isHighlighted]) {
      [slider setDoubleValue:cur];
    }
  }];

  // Decode on background thread
  std::thread worker([&]{
    @autoreleasepool {
      decoder.decode_loop();
      finished = true;
      dispatch_async(dispatch_get_main_queue(), ^{
        // Keep last frame displayed, but we could also close the window
      });
    }
  });

  // Run the app event loop
  [NSApp run];

  // On window close or app quit, stop decoding
  decoder.stop();
  if (worker.joinable()) worker.join();
  VideoRendererDestroy(renderer);
  return 0;
}
