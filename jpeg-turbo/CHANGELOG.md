# Changelog for `jpeg-turbo`

## Unreleased

- cbits/jconfig.h, cbits/jconfigint.h, cbits/jversion.h and cbits/neon-compat.h are modified from mozjpeg 08265790 jconfig.h.in, jconfigint.h.in, jversion.h.in and simd/arm/neon-compat.h.in: the CMake substitutions are replaced by the values CMake computes, with compiler-macro tests for the target-dependent ones. THREAD_LOCAL is empty on 32-bit Android Arm, as in CMake builds without thread-local storage.
- The pkgconfig, static and static-gcc flags are removed; the compressor of mozjpeg is compiled from the bundled source, with every Neon SIMD file on Arm, those of the decompressor included. The other sources of the decompressor and the TurboJPEG API (turbojpeg.c) are not compiled.
- The MozJPEG module is added: jpegTurboEncode, the JPEG encoder of JuicyPixels-jpeg-turbo, and jmsgLengthMax. TurboJPEG2 contains the pixel formats TJPF with tjpfNames and tjPixelSize; the TurboJPEG functions and the other enumerations are removed with the TurboJPEG API.
- The public library reference, for tests only, compiles the decompressor and the TurboJPEG API with -ffp-contract=off and the flags of version 0.1.0.0, and cbits/reference/decode.c, which decodes a JPEG as JuicyPixels-jpeg-turbo's decodeJpeg did: reference_jpeg_header and reference_jpeg_decode, by tj3DecompressHeader with TJPARAM_STOPONWARNING and tjDecompress2 with TJFLAG_STOPONWARNING and TJFLAG_LIMITSCANS, into grey, CMYK (YCCK inverted) or RGB. The cabal version is 3.0, for the public library.
- WebAssembly SIMD in cbits/simd/wasm, for builds of the compressor with -msimd128, such as the module of JuicyPixels-sandbox, which compiles these files; the package's own libraries do not: jsimd.c, the dispatch of the jsimd interface, in which only the data preparation of the progressive Huffman encoder is available, and jcphuff-wasm.c, that preparation for AC first and refinement scans with 128-bit vectors, with the outputs of jcphuff.c's encode_mcu_AC_first_prepare and encode_mcu_AC_refine_prepare for every coefficient that the encoder reads. jconfigint.h defines WITH_SIMD with __wasm_simd128__, as on Arm.

## 0.1.0.0 - YYYY-MM-DD
