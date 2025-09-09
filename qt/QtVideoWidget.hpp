// Simple QWidget-based video surface that paints QImage frames
#pragma once

#include <QWidget>
#include <QImage>
#include <QMutex>

class QtVideoWidget : public QWidget {
  Q_OBJECT
public:
  explicit QtVideoWidget(QWidget *parent = nullptr);
  QSize sizeHint() const override { return QSize(1280, 720); }

public slots:
  void setFrame(const QImage &img);

protected:
  void paintEvent(QPaintEvent *event) override;

private:
  QImage frame_;
  QMutex mtx_;
};

