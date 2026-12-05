#include "skcms.h"

__attribute__((export_name("convert"))) int convert(const uint8_t *profile, size_t size, uint8_t *pixels, size_t count, float *corners)
{
  skcms_ICCProfile source;

  return skcms_Parse(profile, size, &source) &&
         skcms_Transform(pixels, skcms_PixelFormat_RGBA_8888, skcms_AlphaFormat_PremulAsEncoded, &source, pixels, skcms_PixelFormat_RGBA_8888,
                         skcms_AlphaFormat_PremulAsEncoded, skcms_sRGB_profile(), count) &&
         skcms_Transform(pixels, skcms_PixelFormat_RGB_888, skcms_AlphaFormat_Opaque, &source, corners, skcms_PixelFormat_RGB_fff, skcms_AlphaFormat_Opaque,
                         skcms_sRGB_profile(), 6);
}
