#pragma once

#include <QObject>
#include <QImage>
#include <QPointer>
#include <QElapsedTimer>
#include <QTimer>
#include <QByteArray>
#include <limits>
#include <QAudioSink>
#include <QIODevice>
#include <atomic>
#include <thread>

// Forward from existing decoder
class FFmpegDecoder;

class PlayerEngineQt : public QObject {
  Q_OBJECT
public:
  explicit PlayerEngineQt(QObject *parent = nullptr);
  ~PlayerEngineQt();

  bool open(const QString &path, bool requireHW, QString &err);
  void start();
  void stop();

public slots:
  void play();
  void pause();
  void seekSeconds(double sec);
  void setRate(double rate);

signals:
  void videoFrameReady(const QImage &img, double ptsSec);
  void videoCVPixelBufferReady(void *cvpix, double ptsSec);
  void audioSampleBufferReady(void *sbuf);
  void durationKnown(double seconds);
  void positionChanged(double seconds);
  void stateChanged(bool playing);

private:
  static QImage cvpixToQImage(void *cvPixelBufferRef);
  static bool extractPCM(void *cmSampleBufferRef, QByteArray &out, int &sr, int &ch);

  FFmpegDecoder *dec_ = nullptr;
  std::thread worker_;
  std::atomic<bool> running_{false};
  std::atomic<bool> playing_{false};
  QElapsedTimer clock_;
  double clockBaseSec_ = 0.0; // PTS corresponding to clock_ = 0
  double audioBaseSec_ = std::numeric_limits<double>::quiet_NaN(); // anchor for audio clock

  // Audio path pending: using engine-provided audio directly in future

  // Backpressure: limit outstanding video frames queued to the UI thread
  std::atomic<int> queuedFrames_{0};
  int maxQueuedFrames_ = 6;

  // Simple audio output (Qt)
  QAudioSink *audioOut_ = nullptr;
  QIODevice *audioIO_ = nullptr;
  int audioSR_ = 0;
  int audioCH_ = 0;
  std::atomic<int> queuedAudio_{0};
  int maxQueuedAudio_ = 16; // cap pending audio chunks
  // Renderer selection: when true, emit CMSampleBuffer to AV layer and skip QAudioSink
  bool useAvRenderer_ = true;
public:
  void setUseAVRenderer(bool v) { useAvRenderer_ = v; }
};
