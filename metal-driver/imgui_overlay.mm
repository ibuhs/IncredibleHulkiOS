#include "imgui_overlay.h"

#import <Metal/Metal.h>

#include <algorithm>
#include <cstddef>
#include <cstring>

// The host builds ImGui with this config, which the draw data layout follows.
#define IMGUI_USER_CONFIG "rex/ui/imgui_config.h"
#include <imgui.h>

namespace hosted::metal {

namespace {

NSString* const kShaderSource = @R"(
#include <metal_stdlib>
using namespace metal;
struct Uniforms { float4x4 projection; };
struct VertexIn {
  float2 position [[attribute(0)]];
  float2 uv [[attribute(1)]];
  float4 color [[attribute(2)]];
};
struct VertexOut {
  float4 position [[position]];
  float2 uv;
  float4 color;
};
vertex VertexOut overlay_vertex(VertexIn in [[stage_in]], constant Uniforms& uniforms [[buffer(1)]]) {
  VertexOut out;
  out.position = uniforms.projection * float4(in.position, 0.0, 1.0);
  out.uv = in.uv;
  out.color = in.color;
  return out;
}
fragment float4 overlay_fragment(VertexOut in [[stage_in]], texture2d<float> image [[texture(0)]],
                                 sampler image_sampler [[sampler(0)]]) {
  return in.color * image.sample(image_sampler, in.uv);
}
)";

}  // namespace

struct ImGuiOverlay::State {
  id<MTLDevice> device = nil;
  id<MTLRenderPipelineState> pipeline = nil;
  id<MTLSamplerState> sampler = nil;
  // Buffers of the last frames, kept until the GPU can no longer be drawing from them.
  static constexpr size_t kKeptFrames = 4;
  id<MTLBuffer> kept_buffers[kKeptFrames][2] = {};
  size_t kept_next = 0;

  ~State() {
    for (auto& kept : kept_buffers) {
      [kept[0] release];
      [kept[1] release];
    }
    [pipeline release];
    [sampler release];
    [device release];
  }

  bool Prepare(id<MTLDevice> new_device) {
    if (device == new_device) {
      // A device whose pipeline failed is not tried again each frame.
      return pipeline != nil && sampler != nil;
    }
    [pipeline release];
    [sampler release];
    [device release];
    pipeline = nil;
    sampler = nil;
    device = [new_device retain];

    NSError* error = nil;
    id<MTLLibrary> library = [device newLibraryWithSource:kShaderSource options:nil error:&error];
    if (!library) {
      NSLog(@"Overlay shaders did not compile: %@", error);
      return false;
    }
    MTLVertexDescriptor* vertices = [MTLVertexDescriptor vertexDescriptor];
    vertices.attributes[0].offset = offsetof(ImDrawVert, pos);
    vertices.attributes[0].format = MTLVertexFormatFloat2;
    vertices.attributes[1].offset = offsetof(ImDrawVert, uv);
    vertices.attributes[1].format = MTLVertexFormatFloat2;
    vertices.attributes[2].offset = offsetof(ImDrawVert, col);
    vertices.attributes[2].format = MTLVertexFormatUChar4Normalized;
    vertices.layouts[0].stride = sizeof(ImDrawVert);
    vertices.layouts[0].stepFunction = MTLVertexStepFunctionPerVertex;

    MTLRenderPipelineDescriptor* descriptor = [[MTLRenderPipelineDescriptor alloc] init];
    descriptor.vertexFunction = [[library newFunctionWithName:@"overlay_vertex"] autorelease];
    descriptor.fragmentFunction = [[library newFunctionWithName:@"overlay_fragment"] autorelease];
    descriptor.vertexDescriptor = vertices;
    descriptor.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
    descriptor.colorAttachments[0].blendingEnabled = YES;
    descriptor.colorAttachments[0].sourceRGBBlendFactor = MTLBlendFactorSourceAlpha;
    descriptor.colorAttachments[0].destinationRGBBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
    descriptor.colorAttachments[0].sourceAlphaBlendFactor = MTLBlendFactorOne;
    descriptor.colorAttachments[0].destinationAlphaBlendFactor =
        MTLBlendFactorOneMinusSourceAlpha;
    pipeline = [device newRenderPipelineStateWithDescriptor:descriptor error:&error];
    [descriptor release];
    [library release];
    if (!pipeline) {
      NSLog(@"Overlay pipeline was not created: %@", error);
      return false;
    }

    MTLSamplerDescriptor* sampling = [[MTLSamplerDescriptor alloc] init];
    sampling.minFilter = MTLSamplerMinMagFilterLinear;
    sampling.magFilter = MTLSamplerMinMagFilterLinear;
    sampler = [device newSamplerStateWithDescriptor:sampling];
    [sampling release];
    return sampler != nil;
  }

  // The texture's ID holds a retained id<MTLTexture>.
  void UpdateTexture(ImTextureData& texture) {
    if (texture.Status == ImTextureStatus_WantCreate) {
      MTLTextureDescriptor* descriptor =
          [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                             width:NSUInteger(texture.Width)
                                                            height:NSUInteger(texture.Height)
                                                         mipmapped:NO];
      descriptor.usage = MTLTextureUsageShaderRead;
      id<MTLTexture> created = [device newTextureWithDescriptor:descriptor];
      if (!created) {
        return;
      }
      Upload(created, texture, 0, 0, texture.Width, texture.Height);
      texture.SetTexID(ImTextureID(reinterpret_cast<uintptr_t>(created)));
      texture.SetStatus(ImTextureStatus_OK);
    } else if (texture.Status == ImTextureStatus_WantUpdates) {
      id<MTLTexture> existing = reinterpret_cast<id<MTLTexture>>(uintptr_t(texture.GetTexID()));
      for (const ImTextureRect& rect : texture.Updates) {
        Upload(existing, texture, rect.x, rect.y, rect.w, rect.h);
      }
      texture.SetStatus(ImTextureStatus_OK);
    } else if (texture.Status == ImTextureStatus_WantDestroy && texture.UnusedFrames > 0) {
      [reinterpret_cast<id<MTLTexture>>(uintptr_t(texture.GetTexID())) release];
      texture.SetTexID(ImTextureID_Invalid);
      texture.SetStatus(ImTextureStatus_Destroyed);
    }
  }

  static void Upload(id<MTLTexture> target, ImTextureData& texture, int x, int y, int width,
                     int height) {
    if (texture.Format != ImTextureFormat_RGBA32 || width <= 0 || height <= 0) {
      return;
    }
    [target replaceRegion:MTLRegionMake2D(NSUInteger(x), NSUInteger(y), NSUInteger(width),
                                          NSUInteger(height))
              mipmapLevel:0
                withBytes:texture.GetPixelsAt(x, y)
              bytesPerRow:NSUInteger(texture.GetPitch())];
  }
};

ImGuiOverlay::ImGuiOverlay() : state_(new State()) {}

ImGuiOverlay::~ImGuiOverlay() { delete state_; }

void ImGuiOverlay::Render(ImDrawData& draw_data, void* encoder_pointer, uint32_t target_width,
                          uint32_t target_height) {
  id<MTLRenderCommandEncoder> encoder = reinterpret_cast<id<MTLRenderCommandEncoder>>(encoder_pointer);
  if (!encoder || !target_width || !target_height || !state_->Prepare(encoder.device)) {
    return;
  }
  if (draw_data.Textures) {
    for (ImTextureData* texture : *draw_data.Textures) {
      if (texture->Status != ImTextureStatus_OK) {
        state_->UpdateTexture(*texture);
      }
    }
  }
  if (draw_data.TotalVtxCount <= 0 || draw_data.TotalIdxCount <= 0 ||
      draw_data.DisplaySize.x <= 0.0f || draw_data.DisplaySize.y <= 0.0f) {
    return;
  }

  id<MTLBuffer> vertex_buffer =
      [state_->device newBufferWithLength:NSUInteger(draw_data.TotalVtxCount) * sizeof(ImDrawVert)
                                  options:MTLResourceStorageModeShared];
  id<MTLBuffer> index_buffer =
      [state_->device newBufferWithLength:NSUInteger(draw_data.TotalIdxCount) * sizeof(ImDrawIdx)
                                  options:MTLResourceStorageModeShared];
  auto& kept = state_->kept_buffers[state_->kept_next];
  state_->kept_next = (state_->kept_next + 1) % State::kKeptFrames;
  [kept[0] release];
  [kept[1] release];
  kept[0] = vertex_buffer;
  kept[1] = index_buffer;
  if (!vertex_buffer || !index_buffer) {
    return;
  }

  // The overlay covers the whole target whatever the host's logical display size is.
  const float scale_x = float(target_width) / draw_data.DisplaySize.x;
  const float scale_y = float(target_height) / draw_data.DisplaySize.y;
  const float left = draw_data.DisplayPos.x;
  const float right = left + draw_data.DisplaySize.x;
  const float top = draw_data.DisplayPos.y;
  const float bottom = top + draw_data.DisplaySize.y;
  const float projection[4][4] = {
      {2.0f / (right - left), 0.0f, 0.0f, 0.0f},
      {0.0f, 2.0f / (top - bottom), 0.0f, 0.0f},
      {0.0f, 0.0f, 1.0f, 0.0f},
      {(right + left) / (left - right), (top + bottom) / (bottom - top), 0.0f, 1.0f},
  };

  [encoder setRenderPipelineState:state_->pipeline];
  [encoder setCullMode:MTLCullModeNone];
  [encoder setViewport:MTLViewport{0.0, 0.0, double(target_width), double(target_height), 0.0,
                                   1.0}];
  [encoder setVertexBytes:projection length:sizeof(projection) atIndex:1];
  [encoder setVertexBuffer:vertex_buffer offset:0 atIndex:0];
  [encoder setFragmentSamplerState:state_->sampler atIndex:0];

  auto* vertices = static_cast<ImDrawVert*>(vertex_buffer.contents);
  auto* indices = static_cast<ImDrawIdx*>(index_buffer.contents);
  NSUInteger vertex_offset = 0;
  NSUInteger index_offset = 0;
  for (const ImDrawList* list : draw_data.CmdLists) {
    std::memcpy(vertices + vertex_offset, list->VtxBuffer.Data,
                size_t(list->VtxBuffer.Size) * sizeof(ImDrawVert));
    std::memcpy(indices + index_offset, list->IdxBuffer.Data,
                size_t(list->IdxBuffer.Size) * sizeof(ImDrawIdx));
    for (const ImDrawCmd& command : list->CmdBuffer) {
      if (command.UserCallback || !command.ElemCount) {
        continue;
      }
      const float clip_left = std::max((command.ClipRect.x - left) * scale_x, 0.0f);
      const float clip_top = std::max((command.ClipRect.y - top) * scale_y, 0.0f);
      const float clip_right = std::min((command.ClipRect.z - left) * scale_x, float(target_width));
      const float clip_bottom =
          std::min((command.ClipRect.w - top) * scale_y, float(target_height));
      if (clip_right <= clip_left || clip_bottom <= clip_top) {
        continue;
      }
      id<MTLTexture> texture = reinterpret_cast<id<MTLTexture>>(uintptr_t(command.GetTexID()));
      if (!texture) {
        continue;
      }
      [encoder setScissorRect:MTLScissorRect{NSUInteger(clip_left), NSUInteger(clip_top),
                                             NSUInteger(clip_right - clip_left),
                                             NSUInteger(clip_bottom - clip_top)}];
      [encoder setFragmentTexture:texture atIndex:0];
      [encoder drawIndexedPrimitives:MTLPrimitiveTypeTriangle
                          indexCount:command.ElemCount
                           indexType:sizeof(ImDrawIdx) == 2 ? MTLIndexTypeUInt16 : MTLIndexTypeUInt32
                         indexBuffer:index_buffer
                   indexBufferOffset:(index_offset + command.IdxOffset) * sizeof(ImDrawIdx)
                       instanceCount:1
                          baseVertex:NSInteger(vertex_offset + command.VtxOffset)
                        baseInstance:0];
    }
    vertex_offset += NSUInteger(list->VtxBuffer.Size);
    index_offset += NSUInteger(list->IdxBuffer.Size);
  }
  [encoder setScissorRect:MTLScissorRect{0, 0, target_width, target_height}];
}

}  // namespace hosted::metal
