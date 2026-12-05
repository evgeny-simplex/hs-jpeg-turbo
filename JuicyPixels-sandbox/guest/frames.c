#include <stdlib.h>
#include <string.h>
#include "guest.h"
#include "src/utils/rescaler_utils.h"

static struct {
  Animation animation;
  uint32_t width;
  uint32_t height;
  uint32_t length;
  uint32_t shown;
  int converted;
  uint8_t *pixels;
} frames;

static const char *scale_pixels(const uint8_t *source, uint32_t source_width, uint32_t source_height, uint8_t *destination, uint32_t width,
                                uint32_t height)
{
  const int stride = (int)source_width * 4;
  rescaler_t *work = malloc((size_t)WebPRescalerWorkSize((int)source_width, (int)source_height, (int)width, (int)height, 4));
  WebPRescaler rescaler;
  int y = 0;

  if (!work || !WebPRescalerInit(&rescaler, (int)source_width, (int)source_height, destination, (int)width, (int)height, (int)width * 4, 4, work)) {
    free(work);
    return "image is too large";
  }
  while (y < (int)source_height) {
    y += WebPRescalerImport(&rescaler, (int)source_height - y, source + (size_t)y * stride, stride);
    WebPRescalerExport(&rescaler);
  }
  free(work);
  return NULL;
}

static void unpremultiply(uint8_t *pixels, size_t count)
{
  size_t i;
  int c;

  for (i = 0; i < count; i++, pixels += 4)
    for (c = 0; c < 3; c++)
      pixels[c] = pixels[3] ? (uint8_t)(pixels[c] >= pixels[3] ? 255 : (pixels[c] * 255u + pixels[3] / 2u) / pixels[3]) : 0;
}

static const char *scale_canvas(Image *image, uint32_t canvas_width, uint32_t canvas_height, uint32_t width, uint32_t height, int four_channels)
{
  const char *error = NULL;

  if (width != canvas_width || height != canvas_height)
    error = scale_pixels(image->pixels, canvas_width, canvas_height, image->pixels, width, height);
  if (!error && four_channels) {
    image->layout = LAYOUT_RGBA8_PREMULTIPLIED;
  } else if (!error) {
    unpremultiply(image->pixels, (size_t)width * height);
    image->layout = LAYOUT_RGBA8;
  }
  return error;
}

static const char *check_size(uint32_t width, uint32_t height, uint32_t canvas_width, uint32_t canvas_height)
{
  return width < 1 || width > canvas_width || height < 1 || height > canvas_height ? "invalid decode options" : NULL;
}

const char *gif_decode(const uint8_t *data, size_t size, uint32_t width, uint32_t height, int four_channels, Image *image)
{
  uint32_t canvas_width, canvas_height;
  const char *error = gif_first_frame(data, size, &image->pixels, &canvas_width, &canvas_height);

  if (!error)
    error = check_size(width, height, canvas_width, canvas_height);
  return error ? error : scale_canvas(image, canvas_width, canvas_height, width, height, four_channels);
}

static uint8_t multiply(uint32_t value, uint32_t alpha)
{
  return (uint8_t)((value * alpha + 127) / 255);
}

static uint8_t cmyk_channel(uint32_t ink, uint32_t key)
{
  return (uint8_t)((255 - ink) * (255 - key) / 255);
}

static void premultiply(const Image *image, size_t count)
{
  uint8_t *p = image->pixels;
  size_t i;

  switch (image->layout) {
  case LAYOUT_RGBA8:
    for (i = 0; i < count; i++, p += 4) {
      p[0] = multiply(p[0], p[3]);
      p[1] = multiply(p[1], p[3]);
      p[2] = multiply(p[2], p[3]);
    }
    break;
  case LAYOUT_CMYK8:
    for (i = 0; i < count; i++, p += 4) {
      p[0] = cmyk_channel(p[0], p[3]);
      p[1] = cmyk_channel(p[1], p[3]);
      p[2] = cmyk_channel(p[2], p[3]);
      p[3] = 255;
    }
    break;
  }
}

const char *bmp_decode(const uint8_t *data, size_t size, uint32_t width, uint32_t height, int four_channels, Image *image)
{
  uint32_t canvas_width, canvas_height;
  const char *error = bmp_pixels(data, size, &image->pixels, &canvas_width, &canvas_height);

  image->layout = LAYOUT_RGBA8;
  if (!error)
    error = check_size(width, height, canvas_width, canvas_height);
  if (error || (width == canvas_width && height == canvas_height))
    return error;
  premultiply(image, (size_t)canvas_width * canvas_height);
  return scale_canvas(image, canvas_width, canvas_height, width, height, four_channels);
}

const char *tiff_decode(const uint8_t *data, size_t size, uint32_t width, uint32_t height, int four_channels, Image *image)
{
  uint32_t canvas_width, canvas_height;
  const char *error = tiff_pixels(data, size, image, &canvas_width, &canvas_height);

  if (!error)
    error = check_size(width, height, canvas_width, canvas_height);
  if (error)
    return error;
  premultiply(image, (size_t)canvas_width * canvas_height);
  return scale_canvas(image, canvas_width, canvas_height, width, height, four_channels);
}

void frames_close(void)
{
  if (frames.animation.close)
    frames.animation.close(frames.animation.state);
  free(frames.pixels);
  memset(&frames, 0, sizeof(frames));
}

void frames_still(Image *image, uint32_t width, uint32_t height)
{
  memset(&frames, 0, sizeof(frames));
  frames.width = width;
  frames.height = height;
  frames.pixels = image->pixels;
  premultiply(image, (size_t)width * height);
  image->pixels = NULL;
}

const char *frames_animate(const uint8_t *data, size_t size, uint32_t format, uint32_t width, uint32_t height, uint32_t length, Image *metadata)
{
  const char *error;

  memset(&frames, 0, sizeof(frames));
  error = format == FORMAT_WEBP  ? webp_animation(data, size, &frames.animation, metadata)
          : format == FORMAT_GIF ? gif_animation(data, size, &frames.animation)
                                 : "invalid decode options";
  frames.width = width;
  frames.height = height;
  frames.length = length;
  frames.converted = !error && colour_prepare(metadata, LAYOUT_RGBA8_PREMULTIPLIED);
  if (!error && (frames.converted || width != frames.animation.width || height != frames.animation.height) && !(frames.pixels = malloc((size_t)width * height * 4))) {
    frames_close();
    error = "image is too large";
  }
  return error;
}

static void restart_frames(void)
{
  frames.animation.rewind(frames.animation.state);
  frames.shown = 0;
}

const char *frames_next(uint32_t restart, const uint8_t **pixels, uint32_t *duration)
{
  const uint8_t *canvas;
  const char *error;

  *pixels = frames.pixels;
  *duration = 0;
  if (!frames.animation.next)
    return NULL;
  if (restart || frames.shown == frames.length)
    restart_frames();
  if ((error = frames.animation.next(frames.animation.state, &canvas, duration)) && frames.shown > 0) {
    frames.length = frames.shown;
    restart_frames();
    error = frames.animation.next(frames.animation.state, &canvas, duration);
  }
  if (error)
    return error;
  frames.shown++;
  if (!frames.pixels) {
    *pixels = canvas;
    return NULL;
  }
  if (frames.width == frames.animation.width && frames.height == frames.animation.height)
    memcpy(frames.pixels, canvas, (size_t)frames.width * frames.height * 4);
  else if ((error = scale_pixels(canvas, frames.animation.width, frames.animation.height, frames.pixels, frames.width, frames.height)))
    return error;
  if (frames.converted)
    colour_apply(frames.pixels, (size_t)frames.width * frames.height);
  return NULL;
}
