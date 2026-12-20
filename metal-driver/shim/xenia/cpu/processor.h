// Stand-in for the emulator's CPU, which the graphics module only asks for guest memory.
#ifndef XENIA_CPU_PROCESSOR_H_
#define XENIA_CPU_PROCESSOR_H_

#include "xenia/memory.h"

namespace xe {
namespace cpu {

namespace backend {
constexpr uint32_t MAX_GUEST_PSEUDO_STACKTRACE_ENTRIES = 32;
struct GuestPseudoStackTrace {
  uint32_t count = 0;
  uint32_t truncated_flag = 0;
  uint32_t return_addrs[MAX_GUEST_PSEUDO_STACKTRACE_ENTRIES] = {};
};
class Backend {
 public:
  // Recompiled code keeps no guest return address chain to walk.
  bool PopulatePseudoStacktrace(GuestPseudoStackTrace* trace) { return false; }
};
}  // namespace backend

class Processor {
 public:
  explicit Processor(Memory* memory) : memory_(memory) {}
  Memory* memory() const { return memory_; }
  backend::Backend* backend() { return &backend_; }

 private:
  backend::Backend backend_;
  Memory* memory_;
};

}  // namespace cpu
}  // namespace xe

#endif  // XENIA_CPU_PROCESSOR_H_
