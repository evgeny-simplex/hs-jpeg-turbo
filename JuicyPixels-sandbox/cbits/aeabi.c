#include <stdint.h>
#include <string.h>

#if defined(__ARM_EABI__)
#define HELPER __attribute__((weak, visibility("hidden"), pcs("aapcs")))

static uint32_t bit_length(uint64_t value)
{
  const uint32_t high = (uint32_t)(value >> 32), low = (uint32_t)value;

  return high ? 64 - (uint32_t)__builtin_clz(high) : low ? 32 - (uint32_t)__builtin_clz(low) : 0;
}

static uint64_t rounded_bits(uint64_t magnitude, uint32_t digits, uint32_t bias)
{
  const uint32_t length = bit_length(magnitude);
  uint64_t significand, rest, half, exponent;

  if (length == 0)
    return 0;
  exponent = length - 1 + bias;
  if (length <= digits) {
    significand = magnitude << (digits - length);
  } else {
    significand = magnitude >> (length - digits);
    rest = magnitude - (significand << (length - digits));
    half = (uint64_t)1 << (length - digits - 1);
    significand += rest > half || (rest == half && (significand & 1));
  }
  if (significand >> digits) {
    significand >>= 1;
    exponent++;
  }
  return exponent << (digits - 1) | (significand & (((uint64_t)1 << (digits - 1)) - 1));
}

static float float_of_bits(uint32_t bits)
{
  float value;

  memcpy(&value, &bits, sizeof(value));
  return value;
}

static double double_of_bits(uint64_t bits)
{
  double value;

  memcpy(&value, &bits, sizeof(value));
  return value;
}

static uint64_t magnitude_of(int64_t value)
{
  return value < 0 ? 0 - (uint64_t)value : (uint64_t)value;
}

HELPER float __aeabi_ul2f(uint64_t value)
{
  return float_of_bits((uint32_t)rounded_bits(value, 24, 127));
}

HELPER float __aeabi_l2f(int64_t value)
{
  return float_of_bits((uint32_t)rounded_bits(magnitude_of(value), 24, 127) | (value < 0 ? (uint32_t)1 << 31 : 0));
}

HELPER double __aeabi_ul2d(uint64_t value)
{
  return double_of_bits(rounded_bits(value, 53, 1023));
}

HELPER double __aeabi_l2d(int64_t value)
{
  return double_of_bits(rounded_bits(magnitude_of(value), 53, 1023) | (value < 0 ? (uint64_t)1 << 63 : 0));
}
#endif
