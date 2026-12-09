#include <stdint.h>
#include <stdio.h>
#include <string.h>

int jsimd_can_fdct_islow(void);
void jsimd_fdct_islow(short *data);
void jpeg_fdct_islow(short *data);

typedef struct {
  const char *name;
  int (*white)(int x, int y);
} Pattern;

static int vertical_edge(int x, int y)
{
  (void)y;
  return x >= 4;
}

static int columns_0167(int x, int y)
{
  (void)y;
  return x < 2 || x > 5;
}

static int columns_0347(int x, int y)
{
  (void)y;
  return x == 0 || x == 3 || x == 4 || x == 7;
}

static int rows_0167(int x, int y)
{
  (void)x;
  return y < 2 || y > 5;
}

static int rows_0347(int x, int y)
{
  (void)x;
  return y == 0 || y == 3 || y == 4 || y == 7;
}

static int horizontal_edge(int x, int y)
{
  (void)x;
  return y >= 4;
}

static const Pattern patterns[] = {
  {"vertical-edge", vertical_edge}, {"columns-0167", columns_0167}, {"columns-0347", columns_0347},
  {"rows-0167", rows_0167},         {"rows-0347", rows_0347},       {"horizontal-edge", horizontal_edge},
};

static uint64_t state = 0x2545f4914f6cdd1dull;

static uint32_t below(uint32_t n)
{
  state ^= state << 13;
  state ^= state >> 7;
  state ^= state << 17;
  return (uint32_t)(((state >> 32) * n) >> 32);
}

static int differences(const short *block, short *simd, short *c)
{
  int i, count = 0;

  memcpy(simd, block, 64 * sizeof(short));
  memcpy(c, block, 64 * sizeof(short));
  jsimd_fdct_islow(simd);
  jpeg_fdct_islow(c);
  for (i = 0; i < 64; i++)
    count += simd[i] != c[i];
  return count;
}

int main(void)
{
  short block[64], simd[64] __attribute__((aligned(32))), c[64] __attribute__((aligned(32)));
  size_t p;
  int white, i, first, shown, high, failed = 0;
  long blocks, differing;

  if (!jsimd_can_fdct_islow()) {
    printf("this build has no SIMD forward DCT\n");
    return 2;
  }
  for (p = 0; p < sizeof(patterns) / sizeof(patterns[0]); p++) {
    first = 0;
    for (white = 127; white <= 158 && !first; white++) {
      for (i = 0; i < 64; i++)
        block[i] = (short)(patterns[p].white(i % 8, i / 8) ? white : -128);
      if (differences(block, simd, c))
        first = white;
    }
    printf("%-16s", patterns[p].name);
    if (!first) {
      printf(" SIMD equals C for white levels 127 to 158\n");
      continue;
    }
    failed = 1;
    printf(" SIMD differs from C from white level %d (sample %d); at that level, coefficient (row, column) C -> SIMD:", first, first + 128);
    for (i = 0, shown = 0; i < 64 && shown < 6; i++)
      if (simd[i] != c[i]) {
        printf(" (%d,%d) %d -> %d", i / 8, i % 8, c[i], simd[i]);
        shown++;
      }
    printf("\n");
  }
  for (high = 127; high <= 158; high += 31) {
    blocks = differing = 0;
    for (blocks = 0; blocks < 4000000; blocks++) {
      for (i = 0; i < 64; i++)
        block[i] = (short)(below(4) ? 127 + (int)below((uint32_t)(high - 126)) : -128 + (int)below((uint32_t)(high + 129)));
      differing += differences(block, simd, c) != 0;
    }
    failed |= differing != 0;
    printf("random blocks with samples in [-128, %d], most at or above 127: %ld of %ld differ\n", high, differing, blocks);
  }
  differing = 0;
  for (blocks = 0; blocks < 4000000; blocks++) {
    for (i = 0; i < 64; i++)
      block[i] = (short)(-128 + (int)below(256));
    differing += differences(block, simd, c) != 0;
  }
  failed |= differing != 0;
  printf("random blocks with samples uniform in [-128, 127]: %ld of %ld differ\n", differing, blocks);
  return failed;
}
