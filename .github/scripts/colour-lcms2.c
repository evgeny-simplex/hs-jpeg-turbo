#include <stddef.h>
#include <stdint.h>
#include "lcms2.h"

__attribute__((export_name("convert"))) int convert(const uint8_t *profile, size_t size, uint8_t *pixels, size_t count, float *corners)
{
  cmsHPROFILE source = cmsOpenProfileFromMem(profile, (cmsUInt32Number)size), srgb = cmsCreate_sRGBProfile();
  cmsHTRANSFORM eight = NULL, single = NULL;
  int done = 0;

  if (source && srgb && (eight = cmsCreateTransform(source, TYPE_RGBA_8_PREMUL, srgb, TYPE_RGBA_8_PREMUL, INTENT_PERCEPTUAL, cmsFLAGS_COPY_ALPHA)) &&
      (single = cmsCreateTransform(source, TYPE_RGB_8, srgb, TYPE_RGB_FLT, INTENT_PERCEPTUAL, 0))) {
    cmsDoTransform(eight, pixels, pixels, (cmsUInt32Number)count);
    cmsDoTransform(single, pixels, corners, 6);
    done = 1;
  }
  if (single)
    cmsDeleteTransform(single);
  if (eight)
    cmsDeleteTransform(eight);
  if (srgb)
    cmsCloseProfile(srgb);
  if (source)
    cmsCloseProfile(source);
  return done;
}
