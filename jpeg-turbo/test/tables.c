#include "turbojpeg.h"

int pixel_size(int pixelFormat)
{
  return tjPixelSize[pixelFormat];
}
