#include "QtVideoWidget.hpp"
#include <QPainter>

QtVideoWidget::QtVideoWidget(QWidget *parent) : QWidget(parent) {
  setAutoFillBackground(true);
}

void QtVideoWidget::setFrame(const QImage &img) {
  {
    QMutexLocker lock(&mtx_);
    frame_ = img.copy();
  }
  update();
}

void QtVideoWidget::paintEvent(QPaintEvent *) {
  QPainter p(this);
  p.fillRect(rect(), Qt::black);
  QImage img;
  {
    QMutexLocker lock(&mtx_);
    img = frame_;
  }
  if (!img.isNull()) {
    // Keep aspect ratio
    QSize target = img.size();
    target.scale(size(), Qt::KeepAspectRatio);
    QRect r(QPoint(0,0), target);
    r.moveCenter(rect().center());
    p.drawImage(r, img);
  }
}

