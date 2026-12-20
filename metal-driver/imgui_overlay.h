// Draws the host's ImGui overlays with Metal. Kept apart from the driver because the host and the
// XeniOS renderer each carry their own ImGui version, and this side uses the host's.
#pragma once

#include <cstdint>

struct ImDrawData;

namespace hosted::metal {

class ImGuiOverlay {
 public:
  ImGuiOverlay();
  ~ImGuiOverlay();
  ImGuiOverlay(const ImGuiOverlay&) = delete;
  ImGuiOverlay& operator=(const ImGuiOverlay&) = delete;

  // encoder is an id<MTLRenderCommandEncoder> for a BGRA8 target of the given size, in pixels.
  void Render(ImDrawData& draw_data, void* encoder, uint32_t target_width, uint32_t target_height);

 private:
  struct State;
  State* state_;
};

}  // namespace hosted::metal
