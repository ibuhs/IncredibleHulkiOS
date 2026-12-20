#ifndef XENIA_KERNEL_USER_MODULE_H_
#define XENIA_KERNEL_USER_MODULE_H_

#include <cstdint>

#include "xenia/gpu_host.h"

namespace xe {
namespace kernel {

class UserModule {
 public:
  uint32_t title_id() const { return gpu_host()->TitleId(); }
};

}  // namespace kernel
}  // namespace xe

#endif  // XENIA_KERNEL_USER_MODULE_H_
