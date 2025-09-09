#pragma once

#include <QMainWindow>

class QSlider;
class QLabel;
class QAction;

class GLVideoWidget;
class AVLayerVideoWidget;
class PlayerEngineQt;

class MainWindow : public QMainWindow {
  Q_OBJECT
public:
  explicit MainWindow(QWidget *parent = nullptr);
  ~MainWindow();

private slots:
  void openFile();
  void togglePlay();
  void onSeek(int value);
  void onDuration(double seconds);
  void onPosition(double seconds);
  void onStateChanged(bool playing);

private:
  QWidget *video_ = nullptr; // can be AVLayerVideoWidget or GLVideoWidget
  PlayerEngineQt *engine_ = nullptr;
  QAction *openAct_ = nullptr;
  QAction *playAct_ = nullptr;
  QSlider *slider_ = nullptr;
  QLabel *timeLabel_ = nullptr;
  double duration_ = 0.0;
  bool dragging_ = false;
};
