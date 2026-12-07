#include <stdlib.h>
#include <string.h>
#include "guest.h"

#define WINDOW (64u << 10)
#define MAX_ELEMENT (32u << 20)
#define MAX_DURATION_MS (1ull << 40)
#define MAX_HEADER 16

#define FOURCC(a, b, c, d) ((uint32_t)(a) << 24 | (uint32_t)(b) << 16 | (uint32_t)(c) << 8 | (uint32_t)(d))

#define EBML 0x1A45DFA3u
#define DOC_TYPE 0x4282u
#define SEGMENT 0x18538067u
#define INFO 0x1549A966u
#define TIMECODE_SCALE 0x2AD7B1u
#define DURATION 0x4489u
#define TRACKS 0x1654AE6Bu
#define TRACK_ENTRY 0xAEu
#define TRACK_TYPE 0x83u
#define CODEC_ID 0x86u
#define VIDEO 0xE0u
#define PIXEL_WIDTH 0xB0u
#define PIXEL_HEIGHT 0xBAu
#define DISPLAY_WIDTH 0x54B0u
#define DISPLAY_HEIGHT 0x54BAu
#define DISPLAY_UNIT 0x54B2u
#define CLUSTER 0x1F43B675u

typedef struct {
  uint32_t message;
  uint32_t length;
  uint32_t offset_low;
  uint32_t offset_high;
  uint32_t container;
  uint32_t has_duration;
  uint32_t duration_low;
  uint32_t duration_high;
  uint32_t track_count;
  sandbox_track tracks[SANDBOX_MAX_TRACKS];
} Step;

typedef struct {
  int found;
  uint64_t duration_ms;
  uint32_t width;
  uint32_t height;
  uint32_t rotation;
  char codec[SANDBOX_CODEC_SIZE];
} Track;

typedef struct {
  const uint8_t *p;
  uint64_t left;
} Children;

static struct {
  uint64_t size;
  uint64_t at;
  uint8_t *buffer;
  uint32_t buffered;
  uint32_t capacity;
  uint64_t position;
  uint64_t end;
  uint64_t request_offset;
  uint32_t request_length;
  uint32_t container;
  uint32_t stage;
  int info;
  int tracks;
  uint64_t duration_ms;
  Track video;
  Track audio;
} media;

static Step step;

#define ADDRESS(p) ((uint32_t)(uintptr_t)(p))

static uint32_t be16(const uint8_t *p)
{
  return (uint32_t)p[0] << 8 | p[1];
}

static uint32_t be32(const uint8_t *p)
{
  return (uint32_t)p[0] << 24 | (uint32_t)p[1] << 16 | (uint32_t)p[2] << 8 | p[3];
}

static uint64_t be64(const uint8_t *p)
{
  return (uint64_t)be32(p) << 32 | be32(p + 4);
}

static uint64_t smaller(uint64_t a, uint64_t b)
{
  return a < b ? a : b;
}

static uint64_t larger(uint64_t a, uint64_t b)
{
  return a > b ? a : b;
}

static int need(uint64_t offset, uint64_t length, const uint8_t **bytes)
{
  const uint64_t buffer_end = media.at + media.buffered;

  if (offset >= media.at && offset + length <= buffer_end) {
    *bytes = media.buffer + (offset - media.at);
    return 1;
  }
  if (offset < buffer_end) {
    memmove(media.buffer, media.buffer + (offset - media.at), (size_t)(buffer_end - offset));
    media.buffered = (uint32_t)(buffer_end - offset);
    media.at = offset;
    media.request_offset = buffer_end;
  } else {
    media.buffered = 0;
    media.at = media.request_offset = offset;
  }
  media.request_length = (uint32_t)(smaller(media.size, larger(offset + length, media.request_offset + WINDOW)) - media.request_offset);
  return 0;
}

static void set_codec(char *codec, const uint8_t *name, uint64_t length)
{
  uint64_t i;

  length = smaller(length, SANDBOX_CODEC_SIZE - 1);
  for (i = 0; i < length && name[i]; i++)
    codec[i] = name[i] >= 0x20 && name[i] <= 0x7E ? (char)name[i] : '?';
  codec[i] = 0;
}

static void set_fourcc(char *codec, uint32_t fourcc)
{
  const uint8_t name[4] = {(uint8_t)(fourcc >> 24), (uint8_t)(fourcc >> 16), (uint8_t)(fourcc >> 8), (uint8_t)fourcc};

  set_codec(codec, name, 4);
  if (!codec[0])
    set_codec(codec, (const uint8_t *)"?", 1);
}

static uint64_t milliseconds(uint64_t duration, uint64_t timescale)
{
  if (timescale == 0 || duration / timescale >= MAX_DURATION_MS / 1000)
    return 0;
  return duration / timescale * 1000 + duration % timescale * 1000 / timescale;
}

static int box_header(const uint8_t *p, uint64_t available, uint64_t left, uint32_t *type, uint64_t *size, uint64_t *header)
{
  const uint32_t size32 = be32(p);

  *type = be32(p + 4);
  if (size32 == 1) {
    if (available < 16)
      return 0;
    *size = be64(p + 8);
    *header = 16;
  } else {
    *size = size32 == 0 ? left : size32;
    *header = 8;
  }
  return *size >= *header && *size <= left;
}

static int next_box(Children *children, uint32_t *type, const uint8_t **body, uint64_t *length)
{
  uint64_t size, header;

  if (children->left < 8)
    return 0;
  if (!box_header(children->p, children->left, children->left, type, &size, &header))
    return -1;
  *body = children->p + header;
  *length = size - header;
  children->p += size;
  children->left -= size;
  return 1;
}

static int find_box(const uint8_t *p, uint64_t length, uint32_t wanted, const uint8_t **body, uint64_t *size)
{
  Children children = {p, length};
  uint32_t type;
  int r;

  while ((r = next_box(&children, &type, body, size)) > 0)
    if (type == wanted)
      return 1;
  return r;
}

static int times(const uint8_t *p, uint64_t length, uint64_t *timescale, uint64_t *duration)
{
  if (length >= 32 && p[0] == 1) {
    *timescale = be32(p + 20);
    *duration = be64(p + 24);
    if (*duration == UINT64_MAX)
      *duration = 0;
    return 1;
  }
  if (length >= 20 && p[0] == 0) {
    *timescale = be32(p + 12);
    *duration = be32(p + 16);
    if (*duration == UINT32_MAX)
      *duration = 0;
    return 1;
  }
  return 0;
}

static uint32_t matrix_rotation(const uint8_t *matrix)
{
  const int32_t a = (int32_t)be32(matrix), b = (int32_t)be32(matrix + 4);

  if (a == 0 && b > 0)
    return 90;
  if (a == 0 && b < 0)
    return 270;
  if (a < 0 && b == 0)
    return 180;
  return 0;
}

static uint32_t fixed_side(uint32_t value)
{
  return (uint32_t)(((uint64_t)value + 0x8000) >> 16);
}

static uint32_t descriptor_length(const uint8_t **p, const uint8_t *end)
{
  uint32_t length = 0, i;

  for (i = 0; i < 4 && *p < end; i++) {
    const uint8_t byte = *(*p)++;

    length = length << 7 | (byte & 0x7F);
    if (!(byte & 0x80))
      return length;
  }
  return UINT32_MAX;
}

static int object_type(const uint8_t *esds, uint64_t length, uint32_t *type)
{
  const uint8_t *p = esds + 4, *end = esds + length;
  uint32_t size, skip;

  if (length < 5 || *p++ != 0x03 || (size = descriptor_length(&p, end)) > (uint64_t)(end - p) || size < 3)
    return 0;
  end = p + size;
  skip = p[2] & 0x80 ? 5 : 3;
  if ((p[2] & 0x40) && skip < size)
    skip += 1 + p[skip];
  if (p[2] & 0x20)
    skip += 2;
  if (skip >= size || p[skip] != 0x04)
    return 0;
  p += skip + 1;
  if ((size = descriptor_length(&p, end)) > (uint64_t)(end - p) || size < 1)
    return 0;
  *type = *p;
  return 1;
}

static const char *audio_entry(const uint8_t *p, uint64_t length, uint32_t format, Track *track)
{
  static const uint64_t children_at[] = {28, 44, 64};
  const uint8_t *esds, *wave;
  uint64_t version, esds_length, wave_length;
  uint32_t type;
  int found;
  char name[8];

  set_fourcc(track->codec, format);
  if (format != FOURCC('m', 'p', '4', 'a'))
    return NULL;
  if (length < 10 || (version = be16(p + 8)) > 2 || length < children_at[version])
    return "invalid MP4 audio sample entry";
  found = find_box(p + children_at[version], length - children_at[version], FOURCC('e', 's', 'd', 's'), &esds, &esds_length);
  if (found == 0 && find_box(p + children_at[version], length - children_at[version], FOURCC('w', 'a', 'v', 'e'), &wave, &wave_length) > 0)
    found = find_box(wave, wave_length, FOURCC('e', 's', 'd', 's'), &esds, &esds_length);
  if (found < 0)
    return "invalid MP4 box";
  if (found > 0 && object_type(esds, esds_length, &type)) {
    name[0] = 'm';
    name[1] = 'p';
    name[2] = '4';
    name[3] = 'a';
    name[4] = '.';
    name[5] = "0123456789ABCDEF"[type >> 4];
    name[6] = "0123456789ABCDEF"[type & 15];
    set_codec(track->codec, (const uint8_t *)name, 7);
  }
  return NULL;
}

static const char *sample_entry(const uint8_t *stsd, uint64_t length, uint32_t handler, Track *track)
{
  Children entries;
  const uint8_t *entry;
  uint64_t entry_length;
  uint32_t format;

  if (length < 8 || be32(stsd + 4) < 1)
    return "invalid MP4 sample description";
  entries.p = stsd + 8;
  entries.left = length - 8;
  if (next_box(&entries, &format, &entry, &entry_length) <= 0)
    return "invalid MP4 sample description";
  if (handler == FOURCC('s', 'o', 'u', 'n'))
    return audio_entry(entry, entry_length, format, track);
  if (entry_length < 28)
    return "invalid MP4 video sample entry";
  set_fourcc(track->codec, format);
  if (track->width == 0 || track->height == 0) {
    track->width = be16(entry + 24);
    track->height = be16(entry + 26);
  }
  return track->width && track->height ? NULL : "no video size";
}

static const char *read_trak(const uint8_t *p, uint64_t length)
{
  Children children = {p, length}, mdia, minf;
  const uint8_t *body, *mdia_body = NULL, *stbl, *stsd;
  const char *error;
  uint64_t size, mdia_size = 0, stbl_size, stsd_size, timescale, duration;
  uint32_t type, handler = 0;
  Track track = {0};
  int r;

  while ((r = next_box(&children, &type, &body, &size)) > 0) {
    if (type == FOURCC('t', 'k', 'h', 'd')) {
      const uint64_t matrix = size >= 1 && body[0] == 1 ? 52 : 40;

      if (size < matrix + 44)
        return "invalid MP4 track header";
      track.rotation = matrix_rotation(body + matrix);
      track.width = fixed_side(be32(body + matrix + 36));
      track.height = fixed_side(be32(body + matrix + 40));
    } else if (type == FOURCC('m', 'd', 'i', 'a')) {
      mdia_body = body;
      mdia_size = size;
    }
  }
  if (r < 0)
    return "invalid MP4 box";
  if (!mdia_body)
    return NULL;
  mdia.p = mdia_body;
  mdia.left = mdia_size;
  minf.p = NULL;
  minf.left = 0;
  while ((r = next_box(&mdia, &type, &body, &size)) > 0) {
    if (type == FOURCC('m', 'd', 'h', 'd')) {
      if (!times(body, size, &timescale, &duration))
        return "invalid MP4 media header";
      track.duration_ms = milliseconds(duration, timescale);
    } else if (type == FOURCC('h', 'd', 'l', 'r')) {
      if (size < 12)
        return "invalid MP4 handler";
      handler = be32(body + 8);
    } else if (type == FOURCC('m', 'i', 'n', 'f')) {
      minf.p = body;
      minf.left = size;
    }
  }
  if (r < 0)
    return "invalid MP4 box";
  if ((handler == FOURCC('v', 'i', 'd', 'e') && media.video.found) || (handler == FOURCC('s', 'o', 'u', 'n') && media.audio.found) ||
      (handler != FOURCC('v', 'i', 'd', 'e') && handler != FOURCC('s', 'o', 'u', 'n')) || !minf.p)
    return NULL;
  if ((r = find_box(minf.p, minf.left, FOURCC('s', 't', 'b', 'l'), &stbl, &stbl_size)) <= 0 ||
      (r = find_box(stbl, stbl_size, FOURCC('s', 't', 's', 'd'), &stsd, &stsd_size)) <= 0)
    return r < 0 ? "invalid MP4 box" : NULL;
  if (handler == FOURCC('s', 'o', 'u', 'n'))
    track.width = track.height = track.rotation = 0;
  if ((error = sample_entry(stsd, stsd_size, handler, &track)))
    return error;
  track.found = 1;
  if (handler == FOURCC('v', 'i', 'd', 'e'))
    media.video = track;
  else
    media.audio = track;
  return NULL;
}

static const char *read_moov(const uint8_t *p, uint64_t length)
{
  Children children = {p, length};
  const uint8_t *body, *mehd;
  uint64_t size, mehd_size, timescale = 0, duration = 0, fragments = 0;
  uint32_t type;
  int r;

  while ((r = next_box(&children, &type, &body, &size)) > 0) {
    if (type == FOURCC('m', 'v', 'h', 'd')) {
      if (!times(body, size, &timescale, &duration))
        return "invalid MP4 movie header";
    } else if (type == FOURCC('m', 'v', 'e', 'x')) {
      if ((r = find_box(body, size, FOURCC('m', 'e', 'h', 'd'), &mehd, &mehd_size)) < 0)
        return "invalid MP4 box";
      if (r > 0 && mehd_size >= 12 && mehd[0] == 1)
        fragments = be64(mehd + 4);
      else if (r > 0 && mehd_size >= 8 && mehd[0] == 0)
        fragments = be32(mehd + 4);
    } else if (type == FOURCC('t', 'r', 'a', 'k')) {
      const char *error = read_trak(body, size);

      if (error)
        return error;
    }
  }
  if (r < 0)
    return "invalid MP4 box";
  if (!media.video.found && !media.audio.found)
    return "no audio or video track";
  media.duration_ms = milliseconds(duration ? duration : fragments, timescale);
  if (!media.duration_ms)
    media.duration_ms = larger(media.video.duration_ms, media.audio.duration_ms);
  return NULL;
}

static int mp4_type(uint32_t type)
{
  switch (type) {
  case FOURCC('f', 't', 'y', 'p'):
  case FOURCC('m', 'o', 'o', 'v'):
  case FOURCC('m', 'd', 'a', 't'):
  case FOURCC('f', 'r', 'e', 'e'):
  case FOURCC('s', 'k', 'i', 'p'):
  case FOURCC('w', 'i', 'd', 'e'):
  case FOURCC('p', 'n', 'o', 't'):
    return 1;
  default:
    return 0;
  }
}

static const char *parse_mp4(int *more)
{
  while (media.position < media.size) {
    const uint64_t left = media.size - media.position;
    const uint8_t *p;
    uint64_t size, header;
    uint32_t type;

    if (left < 8)
      return "truncated MP4 box";
    if (!need(media.position, smaller(left, MAX_HEADER), &p)) {
      *more = 1;
      return NULL;
    }
    if (!box_header(p, smaller(left, MAX_HEADER), left, &type, &size, &header))
      return "invalid MP4 box";
    if (type == FOURCC('m', 'o', 'o', 'v')) {
      if (size > MAX_ELEMENT)
        return "MP4 header is too large";
      if (!need(media.position, size, &p)) {
        *more = 1;
        return NULL;
      }
      return read_moov(p + header, size - header);
    }
    media.position += size;
  }
  return "no MP4 header";
}

static int ebml_header(const uint8_t *p, uint64_t available, uint32_t *id, uint64_t *size, uint64_t *header, int *unknown)
{
  uint32_t id_length, size_length, i;
  uint64_t value, all;

  if (available < 2)
    return 0;
  id_length = p[0] & 0x80 ? 1 : p[0] & 0x40 ? 2 : p[0] & 0x20 ? 3 : p[0] & 0x10 ? 4 : 0;
  if (!id_length || available < id_length + 1 || !p[id_length])
    return 0;
  size_length = (uint32_t)__builtin_clz(p[id_length]) - 23;
  if (available < id_length + size_length)
    return 0;
  *id = 0;
  for (i = 0; i < id_length; i++)
    *id = *id << 8 | p[i];
  all = 0xFFu >> size_length;
  value = p[id_length] & all;
  for (i = 1; i < size_length; i++) {
    value = value << 8 | p[id_length + i];
    all = all << 8 | 0xFF;
  }
  *unknown = value == all;
  *size = value;
  *header = id_length + size_length;
  return 1;
}

static int next_element(Children *children, uint32_t *id, const uint8_t **body, uint64_t *size)
{
  uint64_t header;
  int unknown;

  if (children->left == 0)
    return 0;
  if (!ebml_header(children->p, children->left, id, size, &header, &unknown) || unknown || *size > children->left - header)
    return -1;
  *body = children->p + header;
  children->p += header + *size;
  children->left -= header + *size;
  return 1;
}

static int unsigned_value(const uint8_t *p, uint64_t length, uint64_t *value)
{
  uint64_t i;

  if (length > 8)
    return 0;
  *value = 0;
  for (i = 0; i < length; i++)
    *value = *value << 8 | p[i];
  return 1;
}

static int float_value(const uint8_t *p, uint64_t length, double *value)
{
  if (length == 4) {
    const uint32_t bits = be32(p);
    float f;

    memcpy(&f, &bits, sizeof(f));
    *value = f;
    return 1;
  }
  if (length == 8) {
    const uint64_t bits = be64(p);

    memcpy(value, &bits, sizeof(*value));
    return 1;
  }
  *value = 0;
  return length == 0;
}

static const char *read_doc_type(const uint8_t *p, uint64_t length)
{
  Children children = {p, length};
  const uint8_t *body;
  uint64_t size;
  uint32_t id;
  int r;

  while ((r = next_element(&children, &id, &body, &size)) > 0)
    if (id == DOC_TYPE)
      return (size == 8 && !memcmp(body, "matroska", 8)) || (size == 4 && !memcmp(body, "webm", 4)) ? NULL : "unsupported media format";
  return r < 0 ? "invalid Matroska element" : NULL;
}

static const char *read_info(const uint8_t *p, uint64_t length)
{
  Children children = {p, length};
  const uint8_t *body;
  uint64_t size, scale = 1000000;
  uint32_t id;
  double duration = -1, ms;
  int r;

  while ((r = next_element(&children, &id, &body, &size)) > 0) {
    if (id == TIMECODE_SCALE && !unsigned_value(body, size, &scale))
      return "invalid Matroska timecode scale";
    if (id == DURATION && !float_value(body, size, &duration))
      return "invalid Matroska duration";
  }
  if (r < 0)
    return "invalid Matroska element";
  ms = duration * (double)scale / 1000000;
  if (ms >= 0.5 && ms < (double)MAX_DURATION_MS)
    media.duration_ms = (uint64_t)(ms + 0.5);
  media.info = 1;
  return NULL;
}

static const char *read_video(const uint8_t *p, uint64_t length, Track *track)
{
  Children children = {p, length};
  const uint8_t *body;
  uint64_t size, value, pixel_width = 0, pixel_height = 0, display_width = 0, display_height = 0, unit = 0;
  uint32_t id;
  int r;

  while ((r = next_element(&children, &id, &body, &size)) > 0) {
    uint64_t *field = id == PIXEL_WIDTH      ? &pixel_width
                      : id == PIXEL_HEIGHT   ? &pixel_height
                      : id == DISPLAY_WIDTH  ? &display_width
                      : id == DISPLAY_HEIGHT ? &display_height
                      : id == DISPLAY_UNIT   ? &unit
                                             : NULL;

    if (field && !unsigned_value(body, size, &value))
      return "invalid Matroska video size";
    if (field)
      *field = value;
  }
  if (r < 0)
    return "invalid Matroska element";
  if (unit == 0 && display_width && display_height) {
    pixel_width = display_width;
    pixel_height = display_height;
  }
  if (pixel_width < 1 || pixel_width > 65535 || pixel_height < 1 || pixel_height > 65535)
    return "no video size";
  track->width = (uint32_t)pixel_width;
  track->height = (uint32_t)pixel_height;
  return NULL;
}

static const char *read_track(const uint8_t *p, uint64_t length)
{
  Children children = {p, length};
  const uint8_t *body, *video = NULL;
  const char *error;
  uint64_t size, kind = 0, video_size = 0;
  uint32_t id;
  Track track = {0};
  int r;

  while ((r = next_element(&children, &id, &body, &size)) > 0) {
    if (id == TRACK_TYPE && !unsigned_value(body, size, &kind))
      return "invalid Matroska track type";
    if (id == CODEC_ID)
      set_codec(track.codec, body, size);
    if (id == VIDEO) {
      video = body;
      video_size = size;
    }
  }
  if (r < 0)
    return "invalid Matroska element";
  if ((kind != 1 || media.video.found) && (kind != 2 || media.audio.found))
    return NULL;
  if (!track.codec[0])
    set_codec(track.codec, (const uint8_t *)"?", 1);
  track.found = 1;
  if (kind == 2) {
    media.audio = track;
    return NULL;
  }
  if (!video)
    return "no video size";
  if ((error = read_video(video, video_size, &track)))
    return error;
  media.video = track;
  return NULL;
}

static const char *read_tracks(const uint8_t *p, uint64_t length)
{
  Children children = {p, length};
  const uint8_t *body;
  uint64_t size;
  uint32_t id;
  int r;

  while ((r = next_element(&children, &id, &body, &size)) > 0) {
    if (id == TRACK_ENTRY) {
      const char *error = read_track(body, size);

      if (error)
        return error;
    }
  }
  if (r < 0)
    return "invalid Matroska element";
  media.tracks = 1;
  return NULL;
}

static const char *matroska_tracks(void)
{
  return media.video.found || media.audio.found ? NULL : "no audio or video track";
}

static const char *parse_matroska(int *more)
{
  for (;;) {
    const uint64_t left = media.end - media.position;
    const uint8_t *p;
    const char *error = NULL;
    uint64_t size, header;
    uint32_t id;
    int unknown;

    if (media.stage == 2 && (left == 0 || (media.info && media.tracks)))
      return matroska_tracks();
    if (left == 0)
      return "no Matroska segment";
    if (!need(media.position, smaller(left, 12), &p)) {
      *more = 1;
      return NULL;
    }
    if (!ebml_header(p, smaller(left, 12), &id, &size, &header, &unknown))
      return "invalid Matroska element";
    if (media.stage == 2 && id == CLUSTER)
      return matroska_tracks();
    if (media.stage == 1 && id == SEGMENT) {
      if (!unknown && size > left - header)
        return "truncated Matroska element";
      media.position += header;
      media.end = unknown ? media.size : media.position + size;
      media.stage = 2;
      continue;
    }
    if (unknown)
      return "invalid Matroska element";
    if (size > left - header)
      return "truncated Matroska element";
    if (media.stage == 0 || (media.stage == 2 && (id == INFO || id == TRACKS))) {
      if (media.stage == 0 && id != EBML)
        return "unsupported media format";
      if (header + size > MAX_ELEMENT)
        return "Matroska header is too large";
      if (!need(media.position, header + size, &p)) {
        *more = 1;
        return NULL;
      }
      error = media.stage == 0 ? read_doc_type(p + header, size) : id == INFO ? read_info(p + header, size) : read_tracks(p + header, size);
      if (error)
        return error;
      if (media.stage == 0)
        media.stage = 1;
    }
    media.position += header + size;
  }
}

static const char *parse(int *more)
{
  const uint8_t *p;

  if (media.container == CONTAINER_MP4)
    return parse_mp4(more);
  if (media.container == CONTAINER_MATROSKA)
    return parse_matroska(more);
  if (media.size < 8)
    return "unsupported media format";
  if (!need(0, 8, &p)) {
    *more = 1;
    return NULL;
  }
  if (be32(p) == EBML)
    media.container = CONTAINER_MATROSKA;
  else if (mp4_type(be32(p + 4)))
    media.container = CONTAINER_MP4;
  else
    return "unsupported media format";
  return parse(more);
}

static uint32_t step_record(void)
{
  int more = 0;
  const char *error = parse(&more);

  memset(&step, 0, sizeof(step));
  step.message = ADDRESS(error);
  if (error)
    return ADDRESS(&step);
  if (more) {
    step.length = media.request_length;
    step.offset_low = (uint32_t)media.request_offset;
    step.offset_high = (uint32_t)(media.request_offset >> 32);
    return ADDRESS(&step);
  }
  step.container = media.container;
  step.has_duration = media.duration_ms > 0;
  step.duration_low = (uint32_t)media.duration_ms;
  step.duration_high = (uint32_t)(media.duration_ms >> 32);
  if (media.video.found) {
    step.tracks[step.track_count].kind = TRACK_VIDEO;
    step.tracks[step.track_count].width = media.video.width;
    step.tracks[step.track_count].height = media.video.height;
    step.tracks[step.track_count].rotation = media.video.rotation;
    memcpy(step.tracks[step.track_count++].codec, media.video.codec, SANDBOX_CODEC_SIZE);
  }
  if (media.audio.found) {
    step.tracks[step.track_count].kind = TRACK_AUDIO;
    memcpy(step.tracks[step.track_count++].codec, media.audio.codec, SANDBOX_CODEC_SIZE);
  }
  return ADDRESS(&step);
}

__attribute__((export_name("media"))) uint32_t guest_media(uint64_t size)
{
  free(media.buffer);
  memset(&media, 0, sizeof(media));
  media.size = media.end = size;
  return step_record();
}

__attribute__((export_name("buffer"))) uint32_t guest_buffer(void)
{
  const uint32_t length = media.buffered + media.request_length;

  if (length > media.capacity) {
    uint8_t *buffer = realloc(media.buffer, length);

    if (!buffer)
      return 0;
    media.buffer = buffer;
    media.capacity = length;
  }
  return ADDRESS(media.buffer + media.buffered);
}

__attribute__((export_name("feed"))) uint32_t guest_feed(uint32_t written)
{
  if (written < media.request_length) {
    media.size = media.request_offset + written;
    media.end = smaller(media.end, media.size);
  }
  media.buffered += written;
  media.request_length = 0;
  return step_record();
}
