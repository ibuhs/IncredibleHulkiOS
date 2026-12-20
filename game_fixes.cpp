// The Incredible Hulk: game-specific host code.
//
// Every address belongs to the default.xex pinned in disc-manifest.json
// (title 534507F1, media 347A80F6, version 0.0.0.1).

#include "hulk_pch.h"

#include <sched.h>
#include <time.h>

#include <algorithm>
#include <array>
#include <atomic>
#include <bit>
#include <chrono>
#include <cstdint>
#include <cstdlib>
#include <mutex>
#include <thread>
#include <unordered_map>
#include <unordered_set>

namespace hulk {
void ResetGameFixes();
}

namespace {
using Clock = std::chrono::steady_clock;

int64_t NowMs() { return Clock::now().time_since_epoch() / std::chrono::milliseconds(1); }

// The runtime stops a thread at its next kernel wait, so a thread asked to stop must not linger here.
bool Stopping(const PPCContext& ctx) {
  return ctx.stop_requested && ctx.stop_requested->load(std::memory_order_acquire);
}
}  // namespace

// The XDK Direct3D library waits for the GPU (ring buffer space, fences, the swap) in loops that call
// sub_8287B230 with a wait record (+0 device, +8 last fence seen, +12 tick count at that time). It
// pauses with 32 db16cyc instructions, checks for a GPU hang, and returns 1 to keep waiting. The pause
// translates to nothing, so a waiting thread would spin a whole core. A check that says "keep waiting"
// yields during the first millisecond of a wait, so short waits end as soon as the GPU catches up, and
// sleeps 0.1 ms at a time after that. Checks of one wait follow each other at once, so a pause of more
// than 2 ms since the last one starts a new wait.
REX_EXTERN(__imp__sub_8287B230);
REX_HOOK_RAW(sub_8287B230) {
  thread_local uint32_t wait_record = 0;
  thread_local Clock::time_point wait_started, last_check;
  const uint32_t record = ctx.r3.u32;
  __imp__sub_8287B230(ctx, base);
  if (ctx.r3.u32 == 0) {
    return;
  }
  // On the way out the GPU work being waited for never finishes, and the runtime stops a guest thread
  // only where it calls the kernel: the render thread stayed here and the game never closed.
  if (Stopping(ctx)) {
    throw rex::ThreadStop{};
  }
  const auto now = Clock::now();
  if (record != wait_record || now - last_check > std::chrono::milliseconds(2)) {
    wait_record = record;
    wait_started = now;
  }
  if (now - wait_started < std::chrono::milliseconds(1)) {
    sched_yield();
  } else {
    const timespec pause = {0, 100000};
    nanosleep(&pause, nullptr);
  }
  last_check = Clock::now();
}

// XInputGetState(user, state). Every read asks the app's UI thread for news of the controllers and
// waits for it. A player without a controller is asked again only twice a second.
namespace {
std::array<std::atomic<int64_t>, 4> g_ask_again{};
}  // namespace

REX_EXTERN(__imp__sub_828AA818);
REX_HOOK_RAW(sub_828AA818) {
  constexpr uint32_t kNotConnected = 1167;
  const uint32_t user = ctx.r3.u32;
  const int64_t now = NowMs();
  if (user < 4 && now < g_ask_again[user].load(std::memory_order_relaxed)) {
    ctx.r3.u64 = kNotConnected;
    return;
  }
  __imp__sub_828AA818(ctx, base);
  if (user < 4) {
    g_ask_again[user].store(ctx.r3.u32 == kNotConnected ? now + 500 : 0, std::memory_order_relaxed);
  }
}

// FMOD mixes into a short ring of 256-sample blocks that an XAudio voice plays in a loop, and its mixer
// thread polls the play position to see which blocks have been played. XAudio moves that position by
// one block per request for sound, which the console makes every 5.33 ms. A host device that takes 1024
// samples at a time makes four requests at once: the position goes once around the ring between two
// looks, the mixer sees no movement, and every sound runs too slowly. Requests (sub_828BC518, the
// render client's callback) are therefore spaced 5 ms apart, at most one of them early, which is still
// faster than the host takes them. HULK_AUDIO_PACING=0 in the environment turns it off, to compare.
namespace {
std::mutex g_sound_lock;
std::unordered_map<uint32_t, Clock::time_point> g_sound_due;  // FMOD's client and a movie's
}  // namespace

REX_EXTERN(__imp__sub_828BC518);
REX_HOOK_RAW(sub_828BC518) {
  static const bool enabled = [] {
    const char* given = std::getenv("HULK_AUDIO_PACING");
    return !given || *given != '0';
  }();
  if (enabled) {
    constexpr auto kSpacing = std::chrono::microseconds(5000);
    Clock::time_point due;
    const auto now = Clock::now();
    {
      std::lock_guard guard(g_sound_lock);
      Clock::time_point& next = g_sound_due[ctx.r3.u32];
      next = std::max(next + kSpacing, now - kSpacing);
      due = next;
    }
    if (due > now && !Stopping(ctx)) {
      std::this_thread::sleep_until(due);
    }
  }
  __imp__sub_828BC518(ctx, base);
}

// FMOD keeps a streamed file's state in one word (file + 388): 0x10 busy, 0x40 stop reading, 0x80 half
// of the buffer wanted, 0x100 and 0x200 a half filled, and more. Threads that read a stream and the
// file thread change different bits of it, each with a load, a change and a store and no lock. When a
// reader loads the word just before the file thread's store and stores it just after, "busy" comes back
// with no read pending, and the next thread that moves the stream waits for ever (seen in Green
// Lantern). midasm_hook entries in the manifest replace those stores with atomic changes.
namespace {
std::atomic<uint8_t*> g_memory{nullptr};

void ChangeFileFlags(uint32_t file, uint32_t set, uint32_t clear) {
  uint8_t* base = g_memory.load(std::memory_order_relaxed);
  auto* word = reinterpret_cast<uint32_t*>(REX_RAW_ADDR(file + 388));
  std::atomic_ref<uint32_t> flags(*word);
  uint32_t old = flags.load(std::memory_order_relaxed);
  while (!flags.compare_exchange_weak(old, std::byteswap((std::byteswap(old) & ~clear) | set),
                                      std::memory_order_seq_cst)) {
  }
}
}  // namespace

// The constructors of FMOD's file objects: one of them runs before any of the hooks below.
REX_EXTERN(__imp__sub_8278EF38);
REX_HOOK_RAW(sub_8278EF38) {
  g_memory.store(base, std::memory_order_relaxed);
  __imp__sub_8278EF38(ctx, base);
}

REX_EXTERN(__imp__sub_8278DA48);
REX_HOOK_RAW(sub_8278DA48) {
  g_memory.store(base, std::memory_order_relaxed);
  __imp__sub_8278DA48(ctx, base);
}

void HulkFileCancel(PPCRegister& file) { ChangeFileFlags(file.u32, 0x40, 0); }
void HulkFileBusy(PPCRegister& file) { ChangeFileFlags(file.u32, 0x10, 0); }
void HulkFileHalfFilled(PPCRegister& file, PPCRegister& offset) {
  ChangeFileFlags(file.u32, offset.u32 != 0 ? 0x200 : 0x100, 0);
}
void HulkFileReadDone(PPCRegister& file) { ChangeFileFlags(file.u32, 0, 0x90); }
void HulkFileEmptied(PPCRegister& file) { ChangeFileFlags(file.u32, 0, 0x300); }
void HulkFileWaiting(PPCRegister& file) { ChangeFileFlags(file.u32, 0x20, 0); }
void HulkFileWaited(PPCRegister& file) { ChangeFileFlags(file.u32, 0, 0x20); }
void HulkFileWantHalf(PPCRegister& file) { ChangeFileFlags(file.u32, 0x90, 0); }
void HulkFileNotBusy(PPCRegister& file) { ChangeFileFlags(file.u32, 0, 0x10); }
void HulkFileClear2(PPCRegister& file) { ChangeFileFlags(file.u32, 0, 0x2); }
void HulkFileSet8(PPCRegister& file) { ChangeFileFlags(file.u32, 0x8, 0); }
void HulkFileClear8(PPCRegister& file) { ChangeFileFlags(file.u32, 0, 0x8); }

// Thread names. The game names threads from outside (the SetThreadName exception through
// RaiseException, sub_828AA9A8). In the runtime a new thread stores its own first name before it enters
// guest code; when both happen at the same moment, the same string is freed twice and the app aborts
// (seen in other ports). Names only serve debuggers, so one that arrives before the thread has reached
// its XAPI entry (sub_828AD018) is dropped. Thread numbers are not used twice in one start.
namespace {
std::mutex g_thread_lock;
std::unordered_set<uint32_t> g_started_threads;
}  // namespace

REX_EXTERN(__imp__sub_828AD018);
REX_HOOK_RAW(sub_828AD018) {
  const uint32_t thread = REX_LOAD_U32(ctx.r13.u32 + 256);
  {
    std::lock_guard guard(g_thread_lock);
    g_started_threads.insert(REX_LOAD_U32(thread + 332));
  }
  __imp__sub_828AD018(ctx, base);
}

REX_EXTERN(__imp__sub_828AA9A8);
REX_HOOK_RAW(sub_828AA9A8) {
  constexpr uint32_t kSetThreadName = 0x406D1388;
  if (ctx.r3.u32 == kSetThreadName && ctx.r5.u32 == 4 && ctx.r6.u32 != 0 &&
      REX_LOAD_U32(ctx.r6.u32) == 0x1000) {
    const uint32_t target = REX_LOAD_U32(ctx.r6.u32 + 8);
    if (target != ~uint32_t{0}) {
      std::lock_guard guard(g_thread_lock);
      if (!g_started_threads.contains(target)) {
        return;
      }
    }
  }
  __imp__sub_828AA9A8(ctx, base);
}

// The game can be started several times in one process (Xenith).
void hulk::ResetGameFixes() {
  {
    std::lock_guard guard(g_thread_lock);
    g_started_threads.clear();
  }
  {
    std::lock_guard guard(g_sound_lock);
    g_sound_due.clear();
  }
  for (auto& time : g_ask_again) {
    time.store(0, std::memory_order_relaxed);
  }
}

// Havok's worker threads hand the broad-phase structure over with a plain byte store and a plain loop
// on that byte. Without a fence a worker on an ARM core can see the byte before the data it stands for.
void HulkPhysicsFence() { std::atomic_thread_fence(std::memory_order_seq_cst); }

// The narrow phase's first look at a pair of shapes (+8 and +12 of the query). Once, 100 seconds into a
// mission on the Mac, a worker met a shape whose function table was empty, as if it had just been
// freed, and the call through it ended the app. Such a pair is answered with 1, "too far apart".
REX_EXTERN(__imp__sub_8293E170);
REX_HOOK_RAW(sub_8293E170) {
  for (uint32_t offset : {8u, 12u}) {
    const uint32_t shape = REX_LOAD_U32(ctx.r3.u32 + offset);
    const uint32_t table = shape ? REX_LOAD_U32(shape) : 0;
    if (table < 0x82000000 || table >= 0x83000000 || REX_LOAD_U32(table + 52) == 0) {
      REXLOG_WARN("Physics: shape {:08X} without a function table skipped (table {:08X})", shape, table);
      ctx.r3.s64 = 1;
      return;
    }
  }
  __imp__sub_8293E170(ctx, base);
}
