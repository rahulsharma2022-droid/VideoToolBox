#pragma once

#include <QOpenGLWidget>
#include <QOpenGLFunctions>
#include <QOpenGLShaderProgram>
#include <QMutex>
#include <QByteArray>

class GLVideoWidget : public QOpenGLWidget, protected QOpenGLFunctions {
  Q_OBJECT
public:
  explicit GLVideoWidget(QWidget *parent = nullptr);
  QSize sizeHint() const override { return QSize(1280, 720); }

public slots:
  void setPixelBuffer(void *cvpix, double ptsSeconds);

protected:
  void initializeGL() override;
  void resizeGL(int w, int h) override;
  void paintGL() override;

private:
  void uploadTextures();

  QMutex mtx_;
  // Copied planes (so we can release CVPixelBuffer immediately)
  QByteArray planeY_;
  QByteArray planeUV_;
  int texW_ = 0;
  int texH_ = 0;
  bool isP010_ = false;
  bool legacyGL_ = true; // default assume legacy; detect in initializeGL

  GLuint texY_ = 0;
  GLuint texUV_ = 0;
  QOpenGLShaderProgram prog_;
};
