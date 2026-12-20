// Stand-in for the emulator's guest memory, exposing what its graphics module uses.
#ifndef XENIA_MEMORY_H_
#define XENIA_MEMORY_H_

#include <cstdint>
#include <utility>

#include "xenia/base/memory.h"
#include "xenia/base/mutex.h"
#include "xenia/gpu_host.h"

namespace xe {

class ByteStream;

namespace cpu {
class Processor;
typedef uint32_t (*MMIOReadCallback)(void* ppc_context, void* callback_context, uint32_t addr);
typedef void (*MMIOWriteCallback)(void* ppc_context, void* callback_context, uint32_t addr,
                                  uint32_t value);
}  // namespace cpu

enum class HeapType : uint8_t {
  kGuestVirtual,
  kGuestXex,
  kGuestPhysical,
  kHostPhysical,
};

enum MemoryAllocationFlag : uint32_t {
  kMemoryAllocationReserve = 1 << 0,
  kMemoryAllocationCommit = 1 << 1,
};

enum MemoryProtectFlag : uint32_t {
  kMemoryProtectRead = 1 << 0,
  kMemoryProtectWrite = 1 << 1,
  kMemoryProtectNoCache = 1 << 2,
  kMemoryProtectWriteCombine = 1 << 3,
  kMemoryProtectNoAccess = 0,
};

inline bool IsWritableProtect(uint32_t protect) {
  return (protect & kMemoryProtectWrite) || (protect & kMemoryProtectWriteCombine);
}

struct HeapAllocationInfo {
  uint32_t base_address;
  uint32_t allocation_base;
  uint32_t allocation_protect;
  uint32_t allocation_size;
  uint32_t region_size;
  uint32_t state;
  uint32_t protect;
};

class BaseHeap {
 public:
  uint32_t page_size() const { return 4096; }
  HeapType heap_type() const { return HeapType::kGuestPhysical; }
  bool QueryRegionInfo(uint32_t base_address, HeapAllocationInfo* out_info,
                       uint32_t max_region_size = UINT32_MAX);
};

class VirtualHeap : public BaseHeap {};

class Memory {
 public:
  uint8_t* physical_membase() const { return gpu_host()->PhysicalMembase(); }

  template <typename T = uint8_t*>
  T TranslatePhysical(uint32_t guest_address) const {
    return reinterpret_cast<T>(physical_membase() + (guest_address & 0x1FFFFFFF));
  }

  template <typename T = uint8_t*>
  T TranslateVirtual(uint32_t guest_address) const {
    return reinterpret_cast<T>(gpu_host()->TranslateVirtual(guest_address));
  }

  bool AddVirtualMappedRange(uint32_t virtual_address, uint32_t mask, uint32_t size,
                             void* context, cpu::MMIOReadCallback read_callback,
                             cpu::MMIOWriteCallback write_callback) {
    // The host runtime routes register access to the driver itself.
    return true;
  }

  typedef GpuHost::InvalidationCallback PhysicalMemoryInvalidationCallback;
  void* RegisterPhysicalMemoryInvalidationCallback(PhysicalMemoryInvalidationCallback callback,
                                                   void* callback_context) {
    return gpu_host()->RegisterInvalidationCallback(callback, callback_context);
  }
  void UnregisterPhysicalMemoryInvalidationCallback(void* callback_handle) {
    gpu_host()->UnregisterInvalidationCallback(callback_handle);
  }

  enum class PhysicalAccess {
    kRead,
    kWrite,
    kDiscard,
  };
  typedef void (*PhysicalMemoryReadCallback)(void* context_ptr, uint32_t physical_address_start,
                                             uint32_t length, PhysicalAccess access);
  // The host has no read watches, so these never fire. The graphics module is configured not to
  // rely on them.
  void* RegisterPhysicalMemoryReadCallback(PhysicalMemoryReadCallback callback,
                                           void* callback_context) {
    return nullptr;
  }
  void UnregisterPhysicalMemoryReadCallback(void* callback_handle) {}

  void EnablePhysicalMemoryAccessCallbacks(uint32_t physical_address, uint32_t length,
                                           bool enable_invalidation_notifications,
                                           bool enable_data_providers) {
    if (enable_invalidation_notifications) {
      gpu_host()->WatchPhysicalWrites(physical_address, length);
    }
  }

  void SetPhysicalAliasSkipHostProtect(bool skip) {}

  BaseHeap* LookupHeap(uint32_t address) { return &physical_heap_; }
  BaseHeap* LookupHeapByType(bool physical, uint32_t page_size) { return &physical_heap_; }
  VirtualHeap* GetPhysicalHeap() { return &physical_heap_; }

 private:
  VirtualHeap physical_heap_;
};

}  // namespace xe

#endif  // XENIA_MEMORY_H_
