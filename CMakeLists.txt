cmake_minimum_required(VERSION 3.18)
project(VideoToolBoxApp LANGUAGES C CXX OBJC OBJCXX)
set(CMAKE_AUTOMOC ON)
set(CMAKE_AUTOUIC ON)
set(CMAKE_AUTORCC ON)

set(CMAKE_CXX_STANDARD 17)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
# Prefer host arch unless user overrides to avoid mismatched Homebrew libs
if(NOT DEFINED CMAKE_OSX_ARCHITECTURES)
  if(CMAKE_SYSTEM_PROCESSOR MATCHES "arm64|aarch64")
    set(CMAKE_OSX_ARCHITECTURES "arm64")
  else()
    set(CMAKE_OSX_ARCHITECTURES "x86_64")
  endif()
endif()
set(CMAKE_POSITION_INDEPENDENT_CODE ON)

# Prefer Release for performance
if(NOT CMAKE_BUILD_TYPE)
  set(CMAKE_BUILD_TYPE Release)
endif()

# Sources
set(SRC
  src/FFmpegDecoder.mm
  src/FFmpegDecoder.hpp
  src/VideoRenderer.mm
  src/App.mm
  src/Utils.hpp
)

add_executable(VideoToolBoxApp ${SRC})

# Enable ARC for Objective-C++ sources
foreach(src_file IN LISTS SRC)
  if(src_file MATCHES ".*\\.mm$")
    set_source_files_properties(${src_file} PROPERTIES COMPILE_FLAGS "-fobjc-arc")
  endif()
endforeach()

# No FFmpeg linkage required (demux via AVFoundation)

# macOS frameworks
find_library(COCOA_FRAMEWORK Cocoa REQUIRED)
find_library(QUARTZCORE_FRAMEWORK QuartzCore REQUIRED)
find_library(COREMEDIA_FRAMEWORK CoreMedia REQUIRED)
find_library(COREVIDEO_FRAMEWORK CoreVideo REQUIRED)
find_library(VIDEOTOOLBOX_FRAMEWORK VideoToolbox REQUIRED)
find_library(AVFOUNDATION_FRAMEWORK AVFoundation REQUIRED)

target_link_libraries(VideoToolBoxApp PRIVATE
  ${COCOA_FRAMEWORK}
  ${QUARTZCORE_FRAMEWORK}
  ${COREMEDIA_FRAMEWORK}
  ${COREVIDEO_FRAMEWORK}
  ${VIDEOTOOLBOX_FRAMEWORK}
  ${AVFOUNDATION_FRAMEWORK}
)

target_include_directories(VideoToolBoxApp PRIVATE src)

if(APPLE)
  # Allow calling Objective-C APIs from a console binary
  target_compile_definitions(VideoToolBoxApp PRIVATE MAC_OS_X_VERSION_MIN_REQUIRED=101300)
endif()
# Optionally enable FFmpeg-based demuxing
option(ENABLE_FFMPEG_DEMUX "Enable FFmpeg demuxing in addition to AVFoundation" ON)


# Link FFmpeg for demux if enabled and available
if(ENABLE_FFMPEG_DEMUX)
  find_package(PkgConfig QUIET)
  set(_ff_found FALSE)
  # Try to locate headers early (useful even if pkg-config is missing)
  # Honor Homebrew default prefix on Apple Silicon
  if(DEFINED ENV{HOMEBREW_PREFIX})
    set(_hb_prefix $ENV{HOMEBREW_PREFIX})
  else()
    set(_hb_prefix "/opt/homebrew")
  endif()
  find_path(FFMPEG_INCLUDE_DIR
            NAMES libavformat/avformat.h
            PATHS
              "${_hb_prefix}/include"
              "/usr/local/include"
              "/usr/include"
            NO_DEFAULT_PATH)
  if(FFMPEG_INCLUDE_DIR)
    target_include_directories(VideoToolBoxApp PRIVATE ${FFMPEG_INCLUDE_DIR})
  endif()
  if(PKG_CONFIG_FOUND)
    pkg_check_modules(PC_AVFORMAT QUIET IMPORTED_TARGET libavformat)
    pkg_check_modules(PC_AVUTIL   QUIET IMPORTED_TARGET libavutil)
    pkg_check_modules(PC_AVCODEC  QUIET IMPORTED_TARGET libavcodec)
    pkg_check_modules(PC_SWRESAMPLE QUIET IMPORTED_TARGET libswresample)
    if(TARGET PkgConfig::libavformat AND TARGET PkgConfig::libavutil AND TARGET PkgConfig::libavcodec)
      target_link_libraries(VideoToolBoxApp PRIVATE PkgConfig::libavformat PkgConfig::libavutil PkgConfig::libavcodec)
      if(TARGET PkgConfig::libswresample)
        target_link_libraries(VideoToolBoxApp PRIVATE PkgConfig::libswresample)
      endif()
      set(_ff_found TRUE)
    endif()
  endif()
  if(NOT _ff_found)
    # Fallback: find libraries in Homebrew/system paths
    find_library(AVFORMAT avformat HINTS "${_hb_prefix}/lib" "/usr/local/lib" "/usr/lib")
    find_library(AVUTIL   avutil   HINTS "${_hb_prefix}/lib" "/usr/local/lib" "/usr/lib")
    find_library(AVCODEC  avcodec  HINTS "${_hb_prefix}/lib" "/usr/local/lib" "/usr/lib")
    find_library(SWRESAMPLE swresample HINTS "${_hb_prefix}/lib" "/usr/local/lib" "/usr/lib")
    if(AVFORMAT AND AVUTIL AND AVCODEC)
      target_link_libraries(VideoToolBoxApp PRIVATE ${AVFORMAT} ${AVUTIL} ${AVCODEC})
      if(SWRESAMPLE)
        target_link_libraries(VideoToolBoxApp PRIVATE ${SWRESAMPLE})
      endif()
      set(_ff_found TRUE)
    endif()
  endif()
  if(_ff_found)
    target_compile_definitions(VideoToolBoxApp PRIVATE ENABLE_FFMPEG_DEMUX=1)
  else()
    message(WARNING "ENABLE_FFMPEG_DEMUX=ON but FFmpeg libs not found; building without FFmpeg demux")
  endif()
endif()

# Optional Qt Widgets UI target using the same FFmpeg + VideoToolbox decoder
option(BUILD_QT_PLAYER "Build Qt-based player UI" ON)
if(BUILD_QT_PLAYER)
  find_package(Qt6 QUIET COMPONENTS Widgets Multimedia)
  if(Qt6_FOUND)
    set(QT_SOURCES
      qt/main_qt.cpp
      qt/MainWindow.cpp
      qt/MainWindow.hpp
      qt/AVLayerVideoWidget.mm
      qt/AVLayerVideoWidget.hpp
      qt/GLVideoWidget.mm
      qt/GLVideoWidget.hpp
      qt/PlayerEngineQt.mm
      qt/PlayerEngineQt.hpp
      src/FFmpegDecoder.mm
      src/FFmpegDecoder.hpp
    )
    add_executable(VideoToolBoxQt ${QT_SOURCES})
    foreach(src_file IN LISTS QT_SOURCES)
      if(src_file MATCHES ".*\\.mm$")
        set_source_files_properties(${src_file} PROPERTIES COMPILE_FLAGS "-fobjc-arc")
      endif()
    endforeach()
    target_include_directories(VideoToolBoxQt PRIVATE src qt)
    # macOS frameworks needed by decoder
    find_package(Qt6 REQUIRED COMPONENTS OpenGLWidgets)
    find_library(AVFOUNDATION_FRAMEWORK_QT AVFoundation REQUIRED)
    target_link_libraries(VideoToolBoxQt PRIVATE
      Qt6::Widgets Qt6::Multimedia Qt6::OpenGLWidgets
      ${COREMEDIA_FRAMEWORK}
      ${COREVIDEO_FRAMEWORK}
      ${VIDEOTOOLBOX_FRAMEWORK}
      ${AVFOUNDATION_FRAMEWORK_QT}
    )
    # FFmpeg linkage same as main target if available
    if(ENABLE_FFMPEG_DEMUX)
      if(TARGET PkgConfig::libavformat)
        target_link_libraries(VideoToolBoxQt PRIVATE PkgConfig::libavformat PkgConfig::libavutil PkgConfig::libavcodec)
        if(TARGET PkgConfig::libswresample)
          target_link_libraries(VideoToolBoxQt PRIVATE PkgConfig::libswresample)
        endif()
      elseif(AVFORMAT AND AVUTIL AND AVCODEC)
        target_link_libraries(VideoToolBoxQt PRIVATE ${AVFORMAT} ${AVUTIL} ${AVCODEC})
        if(SWRESAMPLE)
          target_link_libraries(VideoToolBoxQt PRIVATE ${SWRESAMPLE})
        endif()
      endif()
    endif()
  else()
    message(STATUS "Qt6 not found; skipping VideoToolBoxQt target")
  endif()
endif()
