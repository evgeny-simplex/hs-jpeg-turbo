#include <stdint.h>
#include <stdio.h>
#include <string.h>

#define HELPER __attribute__((pcs("aapcs")))

HELPER float tested_l2f(int64_t value);
HELPER float tested_ul2f(uint64_t value);
HELPER double tested_l2d(int64_t value);
HELPER double tested_ul2d(uint64_t value);

static uint64_t state, checks, failures;

static uint64_t random_value(void)
{
  uint64_t z = state += 0x9E3779B97F4A7C15u;

  z = (z ^ (z >> 30)) * 0xBF58476D1CE4E5B9u;
  z = (z ^ (z >> 27)) * 0x94D049BB133111EBu;
  return z ^ (z >> 31);
}

static void compare(const char *helper, uint64_t value, const void *expected, const void *actual, size_t size)
{
  checks++;
  if (!memcmp(expected, actual, size))
    return;
  if (failures++ < 20)
    printf("%s(0x%016llx) differs from the compiler's conversion\n", helper, (unsigned long long)value);
}

static void check(uint64_t value)
{
  const int64_t signed_value = (int64_t)value;
  const float unsigned_float = (float)value, signed_float = (float)signed_value, tested_unsigned_float = tested_ul2f(value),
              tested_signed_float = tested_l2f(signed_value);
  const double unsigned_double = (double)value, signed_double = (double)signed_value, tested_unsigned_double = tested_ul2d(value),
               tested_signed_double = tested_l2d(signed_value);

  compare("__aeabi_ul2f", value, &unsigned_float, &tested_unsigned_float, sizeof(float));
  compare("__aeabi_l2f", value, &signed_float, &tested_signed_float, sizeof(float));
  compare("__aeabi_ul2d", value, &unsigned_double, &tested_unsigned_double, sizeof(double));
  compare("__aeabi_l2d", value, &signed_double, &tested_signed_double, sizeof(double));
}

static void check_both_signs(uint64_t value)
{
  check(value);
  check(0 - value);
}

static void check_rounding(uint32_t digits)
{
  const uint64_t kept[] = {(uint64_t)1 << (digits - 1), ((uint64_t)1 << (digits - 1)) + 1, ((uint64_t)1 << digits) - 2, ((uint64_t)1 << digits) - 1};
  uint32_t length, shift, k;
  uint64_t half;

  for (length = digits + 1; length <= 64; length++) {
    shift = length - digits;
    half = (uint64_t)1 << (shift - 1);
    for (k = 0; k < sizeof(kept) / sizeof(kept[0]); k++) {
      const uint64_t rests[] = {0, 1, half - 1, half, half + 1, 2 * half - 1};
      uint32_t r;

      for (r = 0; r < sizeof(rests) / sizeof(rests[0]); r++)
        check_both_signs((kept[k] << shift) + rests[r]);
    }
  }
}

int main(void)
{
  uint32_t bit;
  uint64_t i;

  for (bit = 0; bit < 64; bit++) {
    check_both_signs(((uint64_t)1 << bit) - 1);
    check_both_signs((uint64_t)1 << bit);
    check_both_signs(((uint64_t)1 << bit) + 1);
  }
  check_rounding(24);
  check_rounding(53);
  check(0);
  check(UINT64_MAX);
  for (i = 0; i < ((uint64_t)1 << 22); i++)
    check_both_signs(random_value() >> (random_value() & 63));
  printf("%llu conversions compared with the compiler's, %llu differ\n", (unsigned long long)checks, (unsigned long long)failures);
  return failures != 0;
}
