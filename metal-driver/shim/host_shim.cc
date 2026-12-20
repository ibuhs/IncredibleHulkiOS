// Out-of-line parts of the stand-in emulator headers.
#include <set>
#include <string>

#include "xenia/emulator.h"
#include "xenia/gpu_host.h"
#include "xenia/kernel/xthread.h"
#include "xenia/memory.h"

namespace xe {

namespace {
GpuHost* g_gpu_host = nullptr;
}  // namespace

GpuHost* gpu_host() { return g_gpu_host; }
void set_gpu_host(GpuHost* host) { g_gpu_host = host; }

bool BaseHeap::QueryRegionInfo(uint32_t base_address, HeapAllocationInfo* out_info,
                               uint32_t max_region_size) {
  uint32_t region_base = 0;
  uint32_t region_size = 0;
  if (!gpu_host()->QueryPhysicalRegion(base_address, &region_base, &region_size)) {
    return false;
  }
  *out_info = {};
  out_info->base_address = region_base;
  out_info->allocation_base = region_base;
  out_info->allocation_protect = kMemoryProtectRead | kMemoryProtectWrite;
  out_info->allocation_size = region_size;
  out_info->region_size = region_size < max_region_size ? region_size : max_region_size;
  out_info->state = kMemoryAllocationReserve | kMemoryAllocationCommit;
  out_info->protect = kMemoryProtectRead | kMemoryProtectWrite;
  return true;
}

namespace kernel {

namespace {
thread_local XThread* t_current_thread = nullptr;
}  // namespace

XThread::~XThread() { Wait(0, 0, 0, nullptr); }

bool XThread::IsInThread(XThread* other) { return other && t_current_thread == other; }

X_STATUS XThread::Wait(uint32_t wait_reason, uint32_t processor_mode, uint32_t alertable,
                       uint64_t* opt_timeout) {
  if (host_thread_) {
    gpu_host()->JoinThread(host_thread_);
    host_thread_ = nullptr;
  }
  return X_STATUS_SUCCESS;
}

X_STATUS XHostThread::Create() {
  host_thread_ = gpu_host()->StartThread(name_, [this]() {
    t_current_thread = this;
    host_fn_();
  });
  return host_thread_ ? X_STATUS_SUCCESS : X_STATUS_NO_MEMORY;
}

}  // namespace kernel
}  // namespace xe

// Per-title config files belong to the emulator's front end, which is not here.
namespace config {
void SaveConfigValues(const std::set<std::string>& names) {}
void SaveGameConfigSetting(xe::Emulator* emulator, const char* category, const char* cvar_name,
                           const std::string& value) {}
}  // namespace config
