#include <stdint.h>

uint32_t guest_prepare(uint32_t size, uint32_t max_side, uint32_t options, uint32_t memory_mb, uint32_t count, uint32_t request0, uint32_t max_size0,
                       uint32_t request1, uint32_t max_size1);

void (*lfi_reader)(uint64_t offset, uint8_t *bytes, uint32_t size);

uint32_t lfi_arguments[9];

void host_read(uint64_t offset, uint8_t *bytes, uint32_t size)
{
  lfi_reader(offset, bytes, size);
}

uint32_t lfi_prepare(void)
{
  const uint32_t *a = lfi_arguments;

  return guest_prepare(a[0], a[1], a[2], a[3], a[4], a[5], a[6], a[7], a[8]);
}
