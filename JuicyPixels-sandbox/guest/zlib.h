#define MINIZ_NO_DEFLATE_APIS
#include "miniz.h"

#define Z_BINARY 0
#define deflateInit(stream, level) Z_STREAM_ERROR
#define deflateReset(stream) Z_STREAM_ERROR
#define deflate(stream, flush) Z_STREAM_ERROR
#define deflateParams(stream, level, strategy) Z_STREAM_ERROR
#define deflateEnd(stream) ((void)(stream))
