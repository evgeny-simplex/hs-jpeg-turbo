#include <stdio.h>
#include <stdlib.h>

enum { SIDE = 64 };

typedef struct {
  const char *name;
  int (*white)(int x, int y);
} Pattern;

static int vertical_edge(int x, int y)
{
  (void)y;
  return x % 8 >= 4;
}

static int columns_0167(int x, int y)
{
  (void)y;
  x %= 8;
  return x < 2 || x > 5;
}

static int columns_0347(int x, int y)
{
  (void)y;
  x %= 8;
  return x == 0 || x == 3 || x == 4 || x == 7;
}

static int rows_0167(int x, int y)
{
  (void)x;
  y %= 8;
  return y < 2 || y > 5;
}

static int rows_0347(int x, int y)
{
  (void)x;
  y %= 8;
  return y == 0 || y == 3 || y == 4 || y == 7;
}

static int horizontal_edge(int x, int y)
{
  (void)x;
  return y % 8 >= 4;
}

static const Pattern patterns[] = {
  {"vertical-edge", vertical_edge}, {"columns-0167", columns_0167}, {"columns-0347", columns_0347},
  {"rows-0167", rows_0167},         {"rows-0347", rows_0347},       {"horizontal-edge", horizontal_edge},
};

int main(int argc, char **argv)
{
  char path[4096];
  size_t p;
  int x, y;
  FILE *out;

  if (argc != 2) {
    fprintf(stderr, "usage: %s DIR\n", argv[0]);
    return 2;
  }
  for (p = 0; p < sizeof(patterns) / sizeof(patterns[0]); p++) {
    snprintf(path, sizeof(path), "%s/%s.pgm", argv[1], patterns[p].name);
    if (!(out = fopen(path, "wb"))) {
      perror(path);
      return 1;
    }
    fprintf(out, "P5\n%d %d\n255\n", SIDE, SIDE);
    for (y = 0; y < SIDE; y++)
      for (x = 0; x < SIDE; x++)
        fputc(patterns[p].white(x, y) ? 255 : 0, out);
    if (fclose(out) != 0) {
      perror(path);
      return 1;
    }
  }
  return 0;
}
