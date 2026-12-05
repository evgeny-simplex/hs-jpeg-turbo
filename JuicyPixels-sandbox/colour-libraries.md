# Colour libraries compared in the sandbox

The colour conversion of the module is skcms.

| Library | Version | Glue |
|---|---|---|
| skcms | f0bbebbe, the commit of Chrome 158 | [.github/scripts/colour-skcms.c](https://github.com/evgeny-simplex/hs-jpeg-turbo/blob/a4b05b8a42d4cb8f2068f4ef5f623464d516a793/.github/scripts/colour-skcms.c) |
| Little CMS | 2.20 | [.github/scripts/colour-lcms2.c](https://github.com/evgeny-simplex/hs-jpeg-turbo/blob/a4b05b8a42d4cb8f2068f4ef5f623464d516a793/.github/scripts/colour-lcms2.c) |

Each glue parses a profile, converts premultiplied RGBA8 pixels into sRGB and converts the 6 primary and secondary colours into sRGB in floating point, the operations of guest/colour.c.

Measured in run [47531615730](https://github.com/evgeny-simplex/hs-jpeg-turbo/actions/runs/47531615730), job "skcms and Little CMS compared in WebAssembly", at [a4b05b8](https://github.com/evgeny-simplex/hs-jpeg-turbo/commit/a4b05b8a42d4cb8f2068f4ef5f623464d516a793), on Linux x86-64 (ubuntu-24.04), by [.github/scripts/colour-compare.sh](https://github.com/evgeny-simplex/hs-jpeg-turbo/blob/a4b05b8a42d4cb8f2068f4ef5f623464d516a793/.github/scripts/colour-compare.sh): each library and its glue compiled by wasi-sdk 34 with the flags of the module into a WebAssembly reactor that exports the glue, translated to C by wasm2c 1.0.42, and that C compiled by gcc -O2 with the flags of the package.

## Code size

| Library | Glue lines | WebAssembly code, bytes | .wasm, bytes | C of wasm2c, bytes | Native text of that C, bytes |
|---|---|---|---|---|---|
| skcms | 12 | 56368 | 62246 | 906943 | 114148 |
| Little CMS | 26 | 226417 | 627138 | 4297318 | 622498 |

## In the module

With skcms, guest/colour.c and the reader of the ICC profiles of JPEG, the module grows from 211 to 214 objects, image.wasm from 1532436 to 1596522 bytes, checked.wasm from 1372745 to 1439170 bytes and image-wasm.c from 20282958 to 21204289 bytes, with budget checks at 2720 loop headers and 1680 function entries in place of 2677 and 1658: job "image decoders to WebAssembly and C, compared with the committed C" of run [47517902239](https://github.com/evgeny-simplex/hs-jpeg-turbo/actions/runs/47517902239) at [f2a6e4a](https://github.com/evgeny-simplex/hs-jpeg-turbo/commit/f2a6e4a099480963d6d2bf3a135b6851f3b8c22a) and of run [47531615730](https://github.com/evgeny-simplex/hs-jpeg-turbo/actions/runs/47531615730) at [a4b05b8](https://github.com/evgeny-simplex/hs-jpeg-turbo/commit/a4b05b8a42d4cb8f2068f4ef5f623464d516a793).

## Choice

skcms converts the colours as Chrome converts them, since Chrome converts colours with this skcms commit. Its WebAssembly code takes 0.25 of the bytes of the code of Little CMS, and the native text of its C 0.18.
