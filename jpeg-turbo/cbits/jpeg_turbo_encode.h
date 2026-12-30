#ifndef JPEG_TURBO_ENCODE_H
#define JPEG_TURBO_ENCODE_H

#include <stddef.h>

#define JPEG_TURBO_ENCODE_ERROR_LENGTH 200

int jpeg_turbo_encode(const unsigned char *pixels, int width, int height,
                      int pixelFormat, int quality, const unsigned char *icc,
                      unsigned int iccSize, unsigned char **jpeg,
                      size_t *jpegSize, char *error);

#endif
