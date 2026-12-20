// Stand-in for the emulator's kernel, exposing what its graphics module uses.
#ifndef XENIA_KERNEL_KERNEL_STATE_H_
#define XENIA_KERNEL_KERNEL_STATE_H_

#include <cstdint>

#include "xenia/cpu/processor.h"
#include "xenia/emulator.h"
#include "xenia/gpu_host.h"
#include "xenia/kernel/user_module.h"
#include "xenia/kernel/xthread.h"
#include "xenia/memory.h"

namespace xe {
namespace kernel {

class KernelState {
 public:
  explicit KernelState(Memory* memory) : memory_(memory), processor_(memory) {}
  Memory* memory() const { return memory_; }
  cpu::Processor* processor() { return &processor_; }
  Emulator* emulator() const { return nullptr; }
  bool is_title_open() const { return gpu_host()->IsTitleOpen(); }
  uint32_t GetIdleProcess() const { return 0; }
  UserModule* GetExecutableModule() { return &module_; }
  void EmulateCPInterruptDPC(uint32_t interrupt_callback, uint32_t interrupt_callback_data,
                             uint32_t source, uint32_t cpu) {
    gpu_host()->RaiseGraphicsInterrupt(source, cpu);
  }

 private:
  Memory* memory_;
  cpu::Processor processor_;
  UserModule module_;
};

}  // namespace kernel
}  // namespace xe

#endif  // XENIA_KERNEL_KERNEL_STATE_H_
