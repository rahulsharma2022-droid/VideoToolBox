#include "MainWindow.hpp"
#include "GLVideoWidget.hpp"
#include "AVLayerVideoWidget.hpp"
#include "PlayerEngineQt.hpp"

#include <QToolBar>
#include <QAction>
#include <QFileDialog>
#include <QStatusBar>
#include <QSlider>
#include <QLabel>
#include <QVBoxLayout>
#include <QWidget>
#include <QStyle>

MainWindow::MainWindow(QWidget *parent) : QMainWindow(parent) {
  // Prefer AVSampleBufferDisplayLayer-based widget for smooth playback and sync
  auto *avw = new AVLayerVideoWidget(this);
  video_ = avw;
  setCentralWidget(avw);

  auto *tb = addToolBar("Controls");
  openAct_ = tb->addAction(style()->standardIcon(QStyle::SP_DialogOpenButton), "Open", this, &MainWindow::openFile);
  playAct_ = tb->addAction(style()->standardIcon(QStyle::SP_MediaPlay), "Play/Pause", this, &MainWindow::togglePlay);

  QWidget *ctrl = new QWidget(this);
  QHBoxLayout *h = new QHBoxLayout(ctrl);
  slider_ = new QSlider(Qt::Horizontal, ctrl);
  slider_->setRange(0, 1000);
  slider_->setTracking(true);
  h->addWidget(new QLabel("0:00", ctrl));
  h->addWidget(slider_, 1);
  timeLabel_ = new QLabel("0:00", ctrl);
  h->addWidget(timeLabel_);
  ctrl->setLayout(h);
  addToolBarBreak();
  QToolBar *seekBar = addToolBar("Seek");
  seekBar->addWidget(ctrl);

  engine_ = new PlayerEngineQt(this);
  engine_->setUseAVRenderer(true);
  // Feed CVPixelBuffer + CMSampleBuffer directly to AV layer
  connect(engine_, &PlayerEngineQt::videoCVPixelBufferReady, avw, &AVLayerVideoWidget::presentPixelBuffer);
  connect(engine_, &PlayerEngineQt::audioSampleBufferReady, avw, &AVLayerVideoWidget::enqueueAudioSample);
  connect(engine_, &PlayerEngineQt::durationKnown, this, &MainWindow::onDuration);
  connect(engine_, &PlayerEngineQt::positionChanged, this, &MainWindow::onPosition);
  connect(engine_, &PlayerEngineQt::stateChanged, this, &MainWindow::onStateChanged);

  connect(slider_, &QSlider::sliderPressed, this, [this]{ dragging_ = true; });
  connect(slider_, &QSlider::sliderReleased, this, [this]{ dragging_ = false; onSeek(slider_->value()); });
  connect(slider_, &QSlider::valueChanged, this, &MainWindow::onSeek);

  setWindowTitle("VideoToolBox Qt");
  resize(1280, 800);
}

MainWindow::~MainWindow() { }

static QString fmtTime(double s) {
  if (s < 0) s = 0; int si = (int)(s + 0.5);
  int h = si/3600; int m = (si%3600)/60; int ss = si%60;
  return (h>0) ? QString::asprintf("%d:%02d:%02d", h, m, ss)
               : QString::asprintf("%d:%02d", m, ss);
}

void MainWindow::openFile() {
  QString file = QFileDialog::getOpenFileName(this, "Open Video");
  if (file.isEmpty()) return;
  QString err;
  if (!engine_->open(file, /*requireHW*/false, err)) {
    statusBar()->showMessage("Open failed: " + err, 5000);
    return;
  }
  engine_->start();
}

void MainWindow::togglePlay() {
  static bool playing = true;
  if (playing) engine_->pause(); else engine_->play();
  playing = !playing;
}

void MainWindow::onSeek(int value) {
  if (!dragging_) return; // only seek on release to avoid storms
  if (duration_ <= 0) return;
  double target = (value / 1000.0) * duration_;
  engine_->seekSeconds(target);
}

void MainWindow::onDuration(double seconds) {
  duration_ = seconds;
}

void MainWindow::onPosition(double seconds) {
  if (!dragging_ && duration_ > 0) {
    int v = (int)(seconds / duration_ * 1000.0);
    slider_->blockSignals(true);
    slider_->setValue(v);
    slider_->blockSignals(false);
  }
  timeLabel_->setText(fmtTime(seconds));
}

void MainWindow::onStateChanged(bool playing) {
  playAct_->setIcon(style()->standardIcon(playing ? QStyle::SP_MediaPause : QStyle::SP_MediaPlay));
}
