// Stops the game's GPU work while the app is out of the foreground, and tells the runtime.

#import <UIKit/UIKit.h>

#include <dlfcn.h>

#include <atomic>
#include <chrono>
#include <cstdlib>
#include <string_view>

#include <rex/logging/log_category.h>

// The runtime's Vulkan code looks this flag up by name and stops submitting while it is set. The
// Metal driver has a call of its own, below.
extern "C" __attribute__((used, visibility("default"))) std::atomic<int> rex_host_gpu_paused{0};

namespace {

// iOS lets an app finish entering the background for about 5 s.
constexpr uint32_t kBackgroundWaitMs = 3000;

// Asks the Metal driver to stop or restart all GPU work. iOS refuses GPU work from an app that is
// not in the foreground, and the game then waits without end for results that were dropped.
bool SetMetalPaused(bool paused, uint32_t timeout_ms) {
  // HULK_BACKGROUND_PAUSE=0 leaves the driver running, to compare.
  static const bool enabled = [] {
    const char* choice = std::getenv("HULK_BACKGROUND_PAUSE");
    return !choice || std::string_view(choice) != "0";
  }();
  if (!enabled) {
    return false;
  }
  using SetPaused = bool (*)(bool, uint32_t);
  static SetPaused set_paused = nullptr;
  if (!set_paused) {
    NSString* path = [NSBundle.mainBundle.privateFrameworksPath
        stringByAppendingPathComponent:@"librexgpu-xenos-metal.dylib"];
    // Only a handle to the copy the runtime already loaded.
    void* driver = dlopen(path.fileSystemRepresentation, RTLD_NOLOAD | RTLD_LAZY);
    set_paused = driver ? reinterpret_cast<SetPaused>(dlsym(driver, "RexMetalSetPaused")) : nullptr;
  }
  return set_paused && set_paused(paused, timeout_ms);
}

}  // namespace

__attribute__((constructor)) static void ObserveAppActivity() {
  NSNotificationCenter* center = NSNotificationCenter.defaultCenter;
  [center addObserverForName:UIApplicationWillResignActiveNotification object:nil queue:nil
                  usingBlock:^(NSNotification*) {
                    rex_host_gpu_paused.store(1);
                    SetMetalPaused(true, 0);
                    REXLOG_INFO("App: left the foreground");
                  }];
  // The last moment at which iOS still accepts GPU work: it has to be finished on return.
  [center addObserverForName:UIApplicationDidEnterBackgroundNotification object:nil queue:nil
                  usingBlock:^(NSNotification*) {
                    const auto start = std::chrono::steady_clock::now();
                    const bool idle = SetMetalPaused(true, kBackgroundWaitMs);
                    REXLOG_INFO("App: in the background, GPU {} after {} ms",
                                idle ? "idle" : "not idle",
                                std::chrono::duration_cast<std::chrono::milliseconds>(
                                    std::chrono::steady_clock::now() - start)
                                    .count());
                  }];
  [center addObserverForName:UIApplicationDidBecomeActiveNotification object:nil queue:nil
                  usingBlock:^(NSNotification*) {
                    rex_host_gpu_paused.store(0);
                    SetMetalPaused(false, 0);
                    REXLOG_INFO("App: active");
                  }];
}
