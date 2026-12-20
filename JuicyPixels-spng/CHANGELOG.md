# Changelog for `JuicyPixels-spng`

## Unreleased

- PNG decoding and encoding of JuicyPixels images with libspng master 8dc9b966 and miniz master 347653fb.
- decodePng returns the ICC profile of the PNG, and encodePng embeds the ICC profile given in EncodeOptions.
- decodePng refuses a PNG with an iCCP chunk that decompresses to more than 1 MiB, or a zTXt or iTXt chunk that decompresses to more than 512 KiB.

## 0.1.0.0 - YYYY-MM-DD
