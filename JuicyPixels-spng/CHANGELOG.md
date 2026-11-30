# Changelog for `JuicyPixels-spng`

## Unreleased

- PNG encoding of JuicyPixels images with libspng 0.7.4 and miniz 3.1.2.
- encodePng embeds the ICC profile given in EncodeOptions.
- PNG decoding is removed: PNG images are decoded in the sandbox of JuicyPixels-sandbox, which compiles the decoder of libspng.

## 0.1.0.0 - YYYY-MM-DD
