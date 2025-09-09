VideoToolBoxApp
================

A minimal C++ video player for macOS that uses native Apple frameworks end-to-end: AVFoundation for demuxing and VideoToolbox for decoding (H.264/H.265/AV1), rendering frames via AVSampleBufferDisplayLayer in a Cocoa window.

Note: This project uses only Apple frameworks; no FFmpeg required.

Requirements
------------

- macOS 11+ (Big Sur) recommended
- CMake 3.18+
- Clang/Xcode command line tools
- No FFmpeg dependency (demux via AVFoundation)
- Optional: `pkg-config` for easier linking

Build
-----

```
mkdir -p build && cd build
cmake ..
cmake --build . --config Release
```

 

Run
---

```
./VideoToolBoxApp /path/to/video.mp4
```

- Closes automatically when the window is closed.
- Basic playback using AVSampleBufferDisplayLayer timebase.

Implementation Notes
--------------------

- Demux: Uses AVAssetReader to read compressed CMSampleBuffers directly from the container.
- Decode: Creates a VTDecompressionSession from CMSampleBuffer’s CMFormatDescription and feeds compressed samples directly to VideoToolbox.
- Frame handling: Receives CVPixelBufferRef from VT callback and enqueues to the display layer.
- Timing: Uses CMTimebase attached to AVSampleBufferDisplayLayer to schedule frames by their PTS.
- Rendering: Simple Cocoa window created programmatically. No external GUI frameworks.

Limitations / Next Steps
------------------------

- Audio is not implemented.
- No sync against audio clock; uses video PTS timebase only.
- No controls (pause/seek). These can be added by buffering frames and controlling the layer timebase.
- Works best with MP4/ISOBMFF that provide configuration atoms (`avcC`/`hvcC`/`av1C`). MKV and raw Annex B streams are not supported by this demux path.

File Overview
-------------

- `src/FFmpegDecoder.hpp/.mm`: AVFoundation demux + VideoToolbox decode, emits CVPixelBufferRef + PTS.
- `src/VideoRenderer.mm`: Cocoa NSWindow + AVSampleBufferDisplayLayer renderer.
- `src/App.mm`: Entry point, wiring of decoder and renderer, app lifecycle.
- `CMakeLists.txt`: Build configuration and linkage for macOS frameworks.

Troubleshooting
---------------

- If reader errors occur: ensure the file is a supported container (MP4/MOV) and codecs are H.264/HEVC/AV1. Annex B streams and MKV are not supported by the current demux path.
- If playback is too fast/slow: some files may need additional timing logic; we can improve clocking as a follow-up.
