#pragma once

#include <QWidget>
#include <deque>
#include <mutex>
#include <condition_variable>

class AVLayerVideoWidget : public QWidget {
  Q_OBJECT
public:
  explicit AVLayerVideoWidget(QWidget *parent = nullptr);
  ~AVLayerVideoWidget() override;
  QSize sizeHint() const override { return QSize(1280, 720); }

public slots:
  void presentPixelBuffer(void *cvpix, double ptsSeconds);
  void enqueueAudioSample(void *sbuf);
  void setPlaybackRate(double rate);
  void flushAndSeek(double seconds);

protected:
  void showEvent(QShowEvent *e) override;
  void resizeEvent(QResizeEvent *e) override;

private:
  void ensureLayer();
  void attachLayerToHost();
  void updateLayerFrame();
  void startFeedingIfNeededOnMain();

  void *nsView_ = nullptr; // NSView*
  void *displayLayer_ = nullptr; // AVSampleBufferDisplayLayer* (retained)
  void *audioRenderer_ = nullptr; // AVSampleBufferAudioRenderer* (retained)
  void *sync_ = nullptr; // AVSampleBufferRenderSynchronizer* (retained)
  const void *cachedFmt_ = nullptr; // CMVideoFormatDescriptionRef
  int cachedW_ = 0;
  int cachedH_ = 0;
  unsigned int cachedPF_ = 0; // OSType
  bool started_ = false;
  int startupImmediate_ = 8; // force immediate display for first N frames to kickstart motion

  // Bounded video queue and feeder (mirror original strategy)
  std::deque<void*> videoQueue_; // holds CMSampleBufferRef
  std::deque<char> videoIsGPU_;
  struct InFlightItem { void* sbuf; double pts; char wasGPU; };
  std::deque<InFlightItem> inFlight_;
  size_t gpuInQueue_ = 0;
  size_t maxQueue_ = 80; // keep ~80 CPU samples
  size_t maxInFlight_ = 8; // allow a few outstanding in renderer
  void *feedQueue_ = nullptr; // dispatch_queue_t
  bool feeding_ = false;
  std::mutex layerMutex_;
  std::condition_variable_any qcv_;

  void drainInflightByTimeOnMain();
};
