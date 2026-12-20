// What the XeniOS graphics module needs from whatever runs the title. The ReXGlue driver
// implements it; the stand-in emulator headers beside this file forward to it.
#ifndef XENIA_GPU_HOST_H_
#define XENIA_GPU_HOST_H_

#include <cstdint>
#include <functional>
#include <string>
#include <utility>

namespace xe {

class GpuHost {
 public:
  virtual ~GpuHost() = default;

  virtual uint8_t* PhysicalMembase() = 0;
  virtual uint8_t* TranslateVirtual(uint32_t guest_address) = 0;
  virtual uint32_t TitleId() = 0;
  virtual bool IsTitleOpen() = 0;
  // Only from a thread that StartThread made.
  virtual void RaiseGraphicsInterrupt(uint32_t source, uint32_t cpu) = 0;
  // Runs fn on a new thread that may raise guest interrupts. JoinThread waits for fn to return.
  virtual void* StartThread(const std::string& name, std::function<void()> fn) = 0;
  virtual void JoinThread(void* thread) = 0;

  typedef std::pair<uint32_t, uint32_t> (*InvalidationCallback)(void* context,
                                                               uint32_t physical_address_start,
                                                               uint32_t length, bool exact_range);
  virtual void* RegisterInvalidationCallback(InvalidationCallback callback, void* context) = 0;
  virtual void UnregisterInvalidationCallback(void* handle) = 0;
  virtual void WatchPhysicalWrites(uint32_t physical_address, uint32_t length) = 0;
  // Committed and writable, for the page range holding the address. False when it is not.
  virtual bool QueryPhysicalRegion(uint32_t physical_address, uint32_t* region_base,
                                   uint32_t* region_size) = 0;
};

GpuHost* gpu_host();
void set_gpu_host(GpuHost* host);

}  // namespace xe

#endif  // XENIA_GPU_HOST_H_
