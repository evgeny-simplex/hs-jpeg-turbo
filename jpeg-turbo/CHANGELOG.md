# Changelog for `jpeg-turbo`

## Unreleased

- cbits/jconfig.h, cbits/jconfigint.h, cbits/jversion.h and cbits/neon-compat.h are modified from mozjpeg 08265790 jconfig.h.in, jconfigint.h.in, jversion.h.in and simd/arm/neon-compat.h.in: the CMake substitutions are replaced by the values CMake computes, with compiler-macro tests for the target-dependent ones. THREAD_LOCAL is empty on 32-bit Android Arm, as in CMake builds without thread-local storage.
- The pkgconfig, static and static-gcc flags are removed; the compressor of mozjpeg is compiled from the bundled source, with every Neon SIMD file on Arm, those of the decompressor included. The other sources of the decompressor and the TurboJPEG API (turbojpeg.c) are not compiled.
- The MozJPEG module is added: jpegTurboEncode, the JPEG encoder of JuicyPixels-jpeg-turbo, and jmsgLengthMax. TurboJPEG2 contains the pixel formats TJPF with tjpfNames and tjPixelSize; the TurboJPEG functions and the other enumerations are removed with the TurboJPEG API.

## 0.1.0.0 - YYYY-MM-DD
