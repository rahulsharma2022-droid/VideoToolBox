#import <CoreVideo/CoreVideo.h>

#include "GLVideoWidget.hpp"
#include <QMatrix4x4>

GLVideoWidget::GLVideoWidget(QWidget *parent) : QOpenGLWidget(parent) {
  setUpdateBehavior(QOpenGLWidget::PartialUpdate);
}

void GLVideoWidget::initializeGL() {
  initializeOpenGLFunctions();
  glGenTextures(1, &texY_);
  glGenTextures(1, &texUV_);

  // Choose shaders based on context profile/version
  auto *ctx = context();
  QSurfaceFormat fmt = ctx ? ctx->format() : QSurfaceFormat::defaultFormat();
  bool canUse150 = (fmt.majorVersion() >= 3) && (fmt.profile() == QSurfaceFormat::CoreProfile || fmt.majorVersion() >= 4);
  legacyGL_ = !canUse150;

  QString vsrc150 = R"GLSL(
    #version 150 core
    in vec2 aPos;
    in vec2 aTex;
    out vec2 vTex;
    void main(){
      vTex = aTex;
      gl_Position = vec4(aPos, 0.0, 1.0);
    }
  )GLSL";
  QString fsrc150 = R"GLSL(
    #version 150 core
    uniform sampler2D texY;
    uniform sampler2D texUV;
    uniform int isP010;
    in vec2 vTex;
    out vec4 fragColor;
    void main(){
      float Y, U, V;
      if (isP010 == 1) {
        Y = texture(texY, vTex).r;
        vec2 uv = texture(texUV, vTex).rg;
        U = uv.r; V = uv.g;
        Y = max((Y - (16.0/1023.0)) * (1.0/(219.0/1023.0)), 0.0);
        U = (U - 0.5);
        V = (V - 0.5);
      } else {
       Y = texture(texY, vTex).r;
       // Using LUMINANCE_ALPHA for UV on legacy; in core we use RG
       vec2 uv = texture(texUV, vTex).rg;
       U = uv.r - 0.5;
       V = uv.g - 0.5;
       Y = max((Y - (16.0/255.0)) * (1.0/(219.0/255.0)), 0.0);
      }
      float R = Y + 1.5748*V;
      float G = Y - 0.1873*U - 0.4681*V;
      float B = Y + 1.8556*U;
      fragColor = vec4(clamp(R,0.0,1.0), clamp(G,0.0,1.0), clamp(B,0.0,1.0), 1.0);
    }
  )GLSL";

  QString vsrc120 = R"GLSL(
    attribute vec2 aPos;
    attribute vec2 aTex;
    varying vec2 vTex;
    void main(){
      vTex = aTex;
      gl_Position = vec4(aPos, 0.0, 1.0);
    }
  )GLSL";
  QString fsrc120 = R"GLSL(
    uniform sampler2D texY;
    uniform sampler2D texUV;
    uniform int isP010;
    varying vec2 vTex;
    void main(){
      float Y, U, V;
      if (isP010 == 1) {
        Y = texture2D(texY, vTex).r;
        vec4 uv4 = texture2D(texUV, vTex);
        // GL_LUMINANCE_ALPHA stores U in .r (luminance) replicated to rgb, V in .a
        U = uv4.r - 0.5;
        V = uv4.a - 0.5;
        Y = max((Y - (16.0/1023.0)) * (1.0/(219.0/1023.0)), 0.0);
      } else {
        Y = texture2D(texY, vTex).r;
        vec4 uv4 = texture2D(texUV, vTex);
        U = uv4.r - 0.5;
        V = uv4.a - 0.5;
        Y = max((Y - (16.0/255.0)) * (1.0/(219.0/255.0)), 0.0);
      }
      float R = Y + 1.5748*V;
      float G = Y - 0.1873*U - 0.4681*V;
      float B = Y + 1.8556*U;
      gl_FragColor = vec4(clamp(R,0.0,1.0), clamp(G,0.0,1.0), clamp(B,0.0,1.0), 1.0);
    }
  )GLSL";

  // Compile appropriate shaders without triggering avoidable compile errors
  if (canUse150) {
    prog_.addShaderFromSourceCode(QOpenGLShader::Vertex, vsrc150);
    prog_.addShaderFromSourceCode(QOpenGLShader::Fragment, fsrc150);
  } else {
    prog_.addShaderFromSourceCode(QOpenGLShader::Vertex, vsrc120);
    prog_.addShaderFromSourceCode(QOpenGLShader::Fragment, fsrc120);
  }
  prog_.bindAttributeLocation("aPos", 0);
  prog_.bindAttributeLocation("aTex", 1);
  prog_.link();
}

void GLVideoWidget::resizeGL(int w, int h) {
  Q_UNUSED(w); Q_UNUSED(h);
}

void GLVideoWidget::uploadTextures() {
  if (planeY_.isEmpty() || planeUV_.isEmpty() || texW_<=0 || texH_<=0) return;
  glActiveTexture(GL_TEXTURE0);
  glBindTexture(GL_TEXTURE_2D, texY_);
  glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_LINEAR);
  glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_LINEAR);
  glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE);
  glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE);
  // Use formats according to shader/profile
  GLenum fmtY = GL_LUMINANCE;
  GLenum extY = GL_LUMINANCE;
  GLenum typeY = isP010_ ? GL_UNSIGNED_SHORT : GL_UNSIGNED_BYTE;
  if (!legacyGL_) { fmtY = isP010_ ? GL_R16 : GL_RED; extY = GL_RED; }
  glPixelStorei(GL_UNPACK_ALIGNMENT, 1);
  glTexImage2D(GL_TEXTURE_2D, 0, fmtY, texW_, texH_, 0, extY, typeY, planeY_.constData());

  glActiveTexture(GL_TEXTURE1);
  glBindTexture(GL_TEXTURE_2D, texUV_);
  glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_LINEAR);
  glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_LINEAR);
  glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE);
  glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE);
  GLenum fmtUV = GL_LUMINANCE_ALPHA;
  GLenum extUV = GL_LUMINANCE_ALPHA;
  GLenum typeUV = isP010_ ? GL_UNSIGNED_SHORT : GL_UNSIGNED_BYTE;
  if (!legacyGL_) { fmtUV = isP010_ ? GL_RG16 : GL_RG; extUV = GL_RG; }
  glTexImage2D(GL_TEXTURE_2D, 0, fmtUV, texW_/2, texH_/2, 0, extUV, typeUV, planeUV_.constData());
}

void GLVideoWidget::paintGL() {
  glClearColor(0,0,0,1);
  glClear(GL_COLOR_BUFFER_BIT);
  QByteArray y, uv; int w=0,h=0; bool p010=false;
  {
    QMutexLocker lock(&mtx_);
    y = planeY_; uv = planeUV_; w = texW_; h = texH_; p010 = isP010_;
  }
  if (y.isEmpty() || uv.isEmpty() || w==0 || h==0) return;

  uploadTextures();

  prog_.bind();
  prog_.setUniformValue("texY", 0);
  prog_.setUniformValue("texUV", 1);
  prog_.setUniformValue("isP010", p010 ? 1 : 0);

  // Letterbox viewport preserving aspect (account for device pixel ratio)
  float dpr = devicePixelRatioF();
  int fbW = int(width() * dpr);
  int fbH = int(height() * dpr);
  float arVid = (float)w / (float)h;
  float arWin = (float)fbW / (float)fbH;
  int vpW, vpH, vpX, vpY;
  if (arWin > arVid) { vpH = fbH; vpW = (int)(vpH * arVid); vpX = (fbW - vpW)/2; vpY = 0; }
  else { vpW = fbW; vpH = (int)(vpW / arVid); vpX = 0; vpY = (fbH - vpH)/2; }
  glViewport(vpX, vpY, vpW, vpH);

  const float verts[] = {
    -1.f, -1.f,  0.f, 1.f,
     1.f, -1.f,  1.f, 1.f,
    -1.f,  1.f,  0.f, 0.f,
     1.f,  1.f,  1.f, 0.f,
  };
  glEnableVertexAttribArray(0);
  glEnableVertexAttribArray(1);
  glVertexAttribPointer(0, 2, GL_FLOAT, GL_FALSE, 4*sizeof(float), verts);
  glVertexAttribPointer(1, 2, GL_FLOAT, GL_FALSE, 4*sizeof(float), verts+2);
  glDrawArrays(GL_TRIANGLE_STRIP, 0, 4);
  glDisableVertexAttribArray(0);
  glDisableVertexAttribArray(1);
  prog_.release();
}

void GLVideoWidget::setPixelBuffer(void *p, double /*ptsSeconds*/) {
  CVPixelBufferRef pix = (CVPixelBufferRef)p;
  if (!pix) return;
  const OSType pf = CVPixelBufferGetPixelFormatType(pix);
  bool nv12 = (pf == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange) || (pf == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange);
  bool p010 = (pf == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange);
  if (!nv12 && !p010) return;
  CVPixelBufferLockBaseAddress(pix, kCVPixelBufferLock_ReadOnly);
  const size_t w = CVPixelBufferGetWidth(pix);
  const size_t h = CVPixelBufferGetHeight(pix);
  const size_t ys = CVPixelBufferGetBytesPerRowOfPlane(pix, 0);
  const size_t uvs = CVPixelBufferGetBytesPerRowOfPlane(pix, 1);
  const uint8_t *y = (const uint8_t*)CVPixelBufferGetBaseAddressOfPlane(pix, 0);
  const uint8_t *uv = (const uint8_t*)CVPixelBufferGetBaseAddressOfPlane(pix, 1);

  QByteArray ydst; ydst.resize((int)(h * w * (p010?2:1)));
  QByteArray uvdst; uvdst.resize((int)((h/2) * (w/2) * 2 * (p010?2:1)));
  // Copy rows tightly
  for (size_t j = 0; j < h; ++j) {
    memcpy(ydst.data() + j * w * (p010?2:1), y + j * ys, w * (p010?2:1));
  }
  for (size_t j = 0; j < h/2; ++j) {
    memcpy(uvdst.data() + j * (w) * (p010?2:1), uv + j * uvs, w * (p010?2:1));
  }
  CVPixelBufferUnlockBaseAddress(pix, kCVPixelBufferLock_ReadOnly);

  {
    QMutexLocker lock(&mtx_);
    planeY_.swap(ydst);
    planeUV_.swap(uvdst);
    texW_ = (int)w;
    texH_ = (int)h;
    isP010_ = p010;
  }
  update();
}
