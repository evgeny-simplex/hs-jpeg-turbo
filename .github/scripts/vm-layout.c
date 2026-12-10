#include <TargetConditionals.h>
#include <mach/mach.h>
#include <mach/mach_vm.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/mman.h>
#include <unistd.h>

#define GIB ((mach_vm_address_t)1 << 30)

static void regions(const char *title, mach_vm_address_t end)
{
  mach_vm_address_t address = 0, previous = 0;
  mach_vm_size_t size;
  natural_t depth;
  vm_region_submap_info_data_64_t info;
  mach_msg_type_number_t count;

  printf("%s\n", title);
  while (address < end) {
    depth = 0;
    count = VM_REGION_SUBMAP_INFO_COUNT_64;
    if (mach_vm_region_recurse(mach_task_self(), &address, &size, &depth, (vm_region_recurse_info_t)&info, &count) != KERN_SUCCESS)
      break;
    if (address > previous && address - previous >= GIB / 4)
      printf("  free %#llx-%#llx %.2f GiB\n", (unsigned long long)previous, (unsigned long long)address, (double)(address - previous) / GIB);
    if (size >= GIB / 4)
      printf("  used %#llx-%#llx %.2f GiB prot %d/%d tag %u share %u submap %u\n", (unsigned long long)address, (unsigned long long)(address + size),
             (double)size / GIB, info.protection, info.max_protection, info.user_tag, (unsigned)info.share_mode, (unsigned)info.is_submap);
    previous = address + size;
    address += size;
  }
}

int main(int argc, char **argv)
{
  const mach_vm_address_t end = (mach_vm_address_t)atoi(argv[1]) * GIB;
  const size_t reservation = ((size_t)1 << 32) + ((size_t)2 << 20);
  task_vm_info_data_t info;
  mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
  mach_vm_address_t address = end, region;
  mach_vm_size_t size;
  vm_region_basic_info_data_64_t basic;
  mach_port_t object;
  int fits = 0;
  void *p;

  char command[64];

  task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&info, &count);
  printf("min address %#llx, max address %#llx\n", (unsigned long long)info.min_address, (unsigned long long)info.max_address);
  regions("regions of at least 256 MiB below the end, before", end + 64 * GIB);
#if !TARGET_OS_IPHONE
  fflush(stdout);
  snprintf(command, sizeof(command), "vmmap -wide %d", (int)getpid());
  system(command);
  fflush(stdout);
#else
  (void)command;
#endif
  while (address < info.max_address) {
    region = address;
    count = VM_REGION_BASIC_INFO_COUNT_64;
    if (mach_vm_region(mach_task_self(), &region, &size, VM_REGION_BASIC_INFO_64, (vm_region_info_t)&basic, &count, &object) != KERN_SUCCESS) {
      region = info.max_address;
      size = 0;
    }
    if (region > address && mmap((void *)address, region - address, PROT_NONE, MAP_PRIVATE | MAP_ANON | MAP_FIXED, -1, 0) != (void *)address)
      printf("not reserved: %#llx-%#llx\n", (unsigned long long)address, (unsigned long long)region);
    address = region + size;
  }
  while ((p = mmap(NULL, reservation, PROT_NONE, MAP_PRIVATE | MAP_ANON, -1, 0)) != MAP_FAILED) {
    printf("reservation %d at %p\n", ++fits, p);
    if (fits == 64)
      break;
  }
  printf("%d reservations of 4 GiB and 2 MiB below %llu GiB\n", fits, (unsigned long long)(end / GIB));
  regions("regions of at least 256 MiB below the end, after", end);
  return 0;
}
