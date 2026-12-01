# Changelog for `JuicyPixels-sandbox`

## Unreleased

- JPEG, PNG and WebP decoding of JuicyPixels images in a WebAssembly sandbox: the decoders of libjpeg-turbo (bundled mozjpeg 08265790, libjpeg-turbo 3.0.5), libspng 0.7.4 with miniz and the package's one-pass PNG scaler (guest/decode.c), and libwebp 68dd1c30, compiled by wasi-sdk 34 into one module and translated to C by wasm2c 1.0.42; the C is generated in CI and committed. The submodules of libwebp and Wuffs, the scaler and the lists of the sources the module compiles (guest/*.txt) are in this package.
- decodeImage returns the image's header (format, size, frame count and loop count), from which the output size was chosen, with the decoded image and its metadata.
- jpegExif returns the EXIF payload of a JPEG input without a decode, as decodeImage and openFrames read it on the host.
- bmpFromDib returns the BMP file of a Windows DIB, a BMP without its 14-byte file header: the DIB after a file header whose offset of the pixels is computed from the DIB's header, colour table and bit fields; decodeImage and openFrames refuse a DIB without it as an unsupported format.
- GIF is decoded by Wuffs 0.3.6 at commit 3bbda65f, the commit of Chrome 158: decodeImage returns the first frame as RGBA8, composited on a transparent canvas and scaled to any size up to the canvas.
- openFrames opens a session that stays open across frames: a still image, or the frames of an animated WebP (libwebp's animation decoder) or GIF, composited on a canvas kept in the module and scaled to the requested size; nextFrame writes each frame into the caller's buffer as premultiplied RGBA or BGRA rows with a row stride and returns its duration in milliseconds; after the last frame, the first follows; rewindFrames restarts the frames; each start and each frame has its own deadline and budget; a session that returned an error decodes no more; closeFrames frees it.
- framesPlayback and framesSize return the playback and the size with which a session was started; nextFrame writes each frame at that size.
- A still image of a session is decoded into 4 bytes per pixel and premultiplied in place, so that one copy of the frame, 74.6 MB at 4320x4320, is kept in the module; the first frame of a GIF, for a session and for decodeImage, is composited on its canvas and scaled down in place.
- Each decode runs in a new instance: every memory access is bounds-checked; the linear memory is limited by memoryLimitMB; on 32-bit targets, it is allocated at the module's initial size and grown as the decode needs it; on 64-bit targets, address space is reserved at the limit and pages are committed as the decode needs them, or, with the flag grow-memory, the memory is allocated and grown as on 32-bit targets; an iteration budget of 1 Mi, 16 per input byte and a rate per format per image and output pixel (JPEG 256, PNG, WebP and GIF 64) is checked at loop headers, function entries and bulk memory operations; the deadline of timeoutMs is read from the monotonic clock every checkInterval iterations.
- The pixels, the ICC profile and the EXIF payload are copied out of the instance once, into the GHC heap, only when the size of the pixels equals the requested one and their layout is valid for the format; the ICC profile and the EXIF payload of a session are copied in the same way when it opens, and the pixels of each frame once, into the caller's buffer, only when their size equals the requested one; a trap, the memory limit, the budget or the deadline returns an error.
- decodeImageCounted and openFramesWithBudget apply every Budget as a count of iterations, a zero one included; unlimitedBudget is maxBound iterations.
- The C of the module compiles only with WASM_RT_MEMCHECK_BOUNDS_CHECK=1 and WASM_RT_STACK_DEPTH_COUNT=1, the cc-options of the library.
- Outputs of 2^30 pixels or more are refused with "image is too large".
- Loop counts above 65536, the largest of GIF, and frame durations above 2^24 - 1 ms, the largest of WebP, are refused with "invalid sandbox output".
- A growth of the linear memory beyond memoryLimitMB returns "image is too large"; a failed allocation of the host, or of a growth below memoryLimitMB, returns "out of memory".
- Memory limits above PTRDIFF_MAX bytes, 2048 MiB or more on 32-bit targets, are refused with "invalid argument".
- The C is compiled at -O3 for Android and Apple aarch64 and at -O2 elsewhere: with the clang of the Android aarch64 build, WebP decodes at 4.2 times the native time at -O2 and 1.8 to 1.9 at -O3.

## 0.1.0.0 - YYYY-MM-DD
