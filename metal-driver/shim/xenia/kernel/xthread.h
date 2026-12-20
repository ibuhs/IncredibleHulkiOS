// Stand-in for the emulator's kernel threads. The graphics module runs its command and vblank
// workers on them, which here are threads the host starts.
#ifndef XENIA_KERNEL_XTHREAD_H_
#define XENIA_KERNEL_XTHREAD_H_

#include <cstdint>
#include <functional>
#include <memory>
#include <string>
#include <string_view>

#include "xenia/base/threading.h"
#include "xenia/xbox.h"

namespace xe {
namespace kernel {

class KernelState;

template <typename T>
class object_ref {
 public:
  object_ref() = default;
  explicit object_ref(T* value) : value_(value) {}
  T* get() const { return value_.get(); }
  T* operator->() const { return value_.get(); }
  explicit operator bool() const { return value_ != nullptr; }
  void reset() { value_.reset(); }

 private:
  std::shared_ptr<T> value_;
};

// What the graphics module asks of a worker's host thread. The host schedules its own threads.
class HostThreadControls {
 public:
  void Resume() {}
  void set_priority(int32_t priority) {}
};

class XThread {
 public:
  virtual ~XThread();
  static bool IsInThread(XThread* other);
  HostThreadControls* thread() { return &controls_; }
  void set_name(const std::string_view name) { name_ = std::string(name); }
  void set_can_debugger_suspend(bool value) {}
  // Waits for the thread to end.
  X_STATUS Wait(uint32_t wait_reason, uint32_t processor_mode, uint32_t alertable,
                uint64_t* opt_timeout);

 protected:
  void* host_thread_ = nullptr;
  std::string name_;
  HostThreadControls controls_;
};

class XHostThread : public XThread {
 public:
  XHostThread(KernelState* kernel_state, uint32_t stack_size, uint32_t creation_flags,
              std::function<int()> host_fn, uint32_t guest_process = 0)
      : host_fn_(std::move(host_fn)) {}
  X_STATUS Create();

 private:
  std::function<int()> host_fn_;
};

}  // namespace kernel
}  // namespace xe

#endif  // XENIA_KERNEL_XTHREAD_H_
