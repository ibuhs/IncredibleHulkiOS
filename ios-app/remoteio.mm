#import <AVFoundation/AVFoundation.h>
#import <AudioToolbox/AudioToolbox.h>

#include <algorithm>
#include <array>
#include <atomic>
#include <chrono>
#include <cmath>
#include <cstring>
#include <format>
#include <pthread.h>
#include <thread>

#include <rex/apu/audio_driver.h>
#include <rex/driver_module.h>
#include <rex/driver_registration.h>
#include <rex/logging/log_category.h>

namespace {

using namespace rex;
using namespace rex::apu;

constexpr u32 kChannels = 2;
constexpr u32 kRingFrames = 8192;
constexpr u32 kTargetFrames = 1536;
constexpr AudioUnitElement kOutputBus = 0;
using Clock = std::chrono::steady_clock;
constexpr auto kPeriod = std::chrono::nanoseconds(1'000'000'000LL * kAudioChannelSamples /
                                                  kAudioSampleRate);

class RemoteIODriver final : public IAudioDriver {
 public:
  std::string_view GetName() const override { return "remoteio"; }
  Result<void> Initialize(IDriverContext&) override { return Ok(); }
  void Shutdown() override { CloseDevice(); }

  Result<u32> OpenDevice(u32, AudioFill fill) override {
    CloseDevice();
    @autoreleasepool {
      AVAudioSession* session = AVAudioSession.sharedInstance;
      NSError* error = nil;
      if (![session setCategory:AVAudioSessionCategoryPlayback error:&error]) {
        return SessionError(error);
      }
      [session setPreferredSampleRate:kAudioSampleRate error:nullptr];
      if (![session setActive:YES error:&error]) {
        return SessionError(error);
      }
    }

    const AudioComponentDescription description{
        .componentType = kAudioUnitType_Output,
        .componentSubType = kAudioUnitSubType_RemoteIO,
        .componentManufacturer = kAudioUnitManufacturer_Apple,
    };
    const AudioComponent component = AudioComponentFindNext(nullptr, &description);
    if (!component) {
      return Err<u32>(ErrorCategory::kPlatform, "Could not find the RemoteIO audio unit");
    }
    if (const OSStatus result = AudioComponentInstanceNew(component, &unit_)) {
      return Fail("create", result);
    }

    const AudioStreamBasicDescription format{
        .mSampleRate = kAudioSampleRate,
        .mFormatID = kAudioFormatLinearPCM,
        .mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
        .mBytesPerPacket = kChannels * sizeof(f32),
        .mFramesPerPacket = 1,
        .mBytesPerFrame = kChannels * sizeof(f32),
        .mChannelsPerFrame = kChannels,
        .mBitsPerChannel = 8 * sizeof(f32),
    };
    if (const OSStatus result = AudioUnitSetProperty(unit_, kAudioUnitProperty_StreamFormat,
                                                     kAudioUnitScope_Input, kOutputBus, &format,
                                                     sizeof(format))) {
      return Fail("set the stream format", result);
    }
    const AURenderCallbackStruct callback{&RemoteIODriver::Render, this};
    if (const OSStatus result = AudioUnitSetProperty(unit_, kAudioUnitProperty_SetRenderCallback,
                                                     kAudioUnitScope_Input, kOutputBus, &callback,
                                                     sizeof(callback))) {
      return Fail("set the render callback", result);
    }
    if (const OSStatus result = AudioUnitInitialize(unit_)) {
      return Fail("initialize", result);
    }

    underruns_ = 0;
    largest_request_ = 0;
    output_gaps_ = 0;
    next_sample_ = -1;
    previous_active_ = false;
    periods_ = silent_ = repeats_ = 0;
    reader_ = 0;
    writer_ = 0;
    fill_ = std::move(fill);
    for (u32 i = 0; i < kTargetFrames / kAudioChannelSamples; ++i) {
      FillPeriod();
    }
    mixer_ = std::jthread([this](std::stop_token stop) {
      // The mixer is the game's audio clock: a late wake-up drains the ring. Ask for the
      // scheduling class iOS gives to time-critical work, so wake-ups stay punctual when the
      // phone is nearly idle (menus), where they otherwise slipped and the output crackled.
      pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);
      auto next = Clock::now();
      auto report = next;
      u32 reported = 0;
      bool logged_request = false;
      while (!stop.stop_requested()) {
        // Every 5 s, log output callbacks that found the ring short, so crackle can be told apart
        // from the game submitting late (the runtime counts that separately).
        const auto now = Clock::now();
        if (now - report >= std::chrono::seconds(5)) {
          // Queue depths cannot tell us whether a full queue contains
          // repeated music or silence. Report only counts from the mixer.
          REXAPU_INFO("RemoteIO: {} periods, {} quiet, {} exact repeats, {} output clock gaps",
                      periods_, silent_, repeats_, output_gaps_.exchange(0));
          periods_ = silent_ = repeats_ = 0;
          const u32 underruns = underruns_.load(std::memory_order_relaxed);
          if (underruns != reported) {
            REXAPU_INFO("RemoteIO: {} short output callbacks in the last 5 s", underruns - reported);
            reported = underruns;
          }
          if (!logged_request && largest_request_.load(std::memory_order_relaxed) != 0) {
            REXAPU_INFO("RemoteIO: output asks for up to {} frames per callback, ring target {}",
                        largest_request_.load(std::memory_order_relaxed), kTargetFrames);
            logged_request = true;
          }
          report = now;
        }
        // One 256-sample period per scheduled tick. Mixing several periods inside one host
        // callback once made a title repeat audio blocks, so periods stay on their own ticks; a
        // late wake-up makes up the ticks it missed (FillPeriod stops at the ring target) instead
        // of dropping them, which had left the ring short. Only a long stall resets the schedule.
        if (now - next > kPeriod * 8) {
          next = now;
        }
        do {
          FillPeriod();
          next += kPeriod;
        } while (next <= now && !stop.stop_requested());
        std::this_thread::sleep_until(next);
      }
    });
    if (const OSStatus result = AudioOutputUnitStart(unit_)) {
      return Fail("start", result);
    }
    REXAPU_INFO("RemoteIO audio opened at {} Hz, {} channels", kAudioSampleRate, kChannels);
    return kChannels;
  }

  void CloseDevice() override {
    if (unit_) {
      AudioOutputUnitStop(unit_);
      AudioUnitUninitialize(unit_);
      AudioComponentInstanceDispose(unit_);
      unit_ = nullptr;
    }
    if (mixer_.joinable()) {
      mixer_.request_stop();
      mixer_.join();
      const u32 underruns = underruns_.load(std::memory_order_relaxed);
      if (underruns != 0) {
        REXAPU_INFO("RemoteIO had {} short output callbacks", underruns);
      }
    }
    fill_ = nullptr;
  }

  bool IsDeviceLost() const override {
    UInt32 running = false;
    UInt32 size = sizeof(running);
    return unit_ && (AudioUnitGetProperty(unit_, kAudioOutputUnitProperty_IsRunning,
                                         kAudioUnitScope_Global, 0, &running, &size) != noErr ||
                     !running);
  }

 private:
  static Result<u32> SessionError(NSError* error) {
    NSString* description = error.localizedDescription;
    const char* message = description.UTF8String;
    return Err<u32>(ErrorCategory::kPlatform, message ? message : "Audio session failed");
  }

  Result<u32> Fail(std::string_view operation, OSStatus result) {
    CloseDevice();
    return Err<u32>(ErrorCategory::kPlatform,
                    std::format("Could not {} RemoteIO, error {}", operation, result));
  }

  void FillPeriod() {
    const u64 writer = writer_.load(std::memory_order_relaxed);
    const u64 reader = reader_.load(std::memory_order_acquire);
    if (writer - reader + kAudioChannelSamples > kTargetFrames) {
      return;
    }
    const auto offset = static_cast<size_t>(writer % kRingFrames) * kChannels;
    auto samples = std::span(ring_).subspan(offset, kAudioChannelSamples * kChannels);
    fill_(samples, kChannels);
    const bool active = std::any_of(samples.begin(), samples.end(),
                                    [](float s) { return std::abs(s) > 0.00001f; });
    ++periods_;
    if (!active) {
      ++silent_;
    } else if (previous_active_ &&
               std::equal(samples.begin(), samples.end(), previous_.begin())) {
      ++repeats_;
    }
    if (active) std::copy(samples.begin(), samples.end(), previous_.begin());
    previous_active_ = active;
    writer_.store(writer + kAudioChannelSamples, std::memory_order_release);
  }

  static OSStatus Render(void* user, AudioUnitRenderActionFlags*, const AudioTimeStamp* time,
                         UInt32, UInt32 requested, AudioBufferList* data) {
    auto& self = *static_cast<RemoteIODriver*>(user);
    if (time && (time->mFlags & kAudioTimeStampSampleTimeValid)) {
      if (self.next_sample_ >= 0 && std::abs(time->mSampleTime - self.next_sample_) > 0.5) {
        self.output_gaps_.fetch_add(1, std::memory_order_relaxed);
      }
      self.next_sample_ = time->mSampleTime + requested;
    }
    if (!data || data->mNumberBuffers != 1 || !data->mBuffers[0].mData) {
      return kAudio_ParamError;
    }
    auto& buffer = data->mBuffers[0];
    if (buffer.mDataByteSize < requested * kChannels * sizeof(f32)) {
      return kAudio_ParamError;
    }
    auto* output = static_cast<f32*>(buffer.mData);
    const u64 reader = self.reader_.load(std::memory_order_relaxed);
    const u64 writer = self.writer_.load(std::memory_order_acquire);
    if (requested > self.largest_request_.load(std::memory_order_relaxed)) {
      self.largest_request_.store(requested, std::memory_order_relaxed);
    }
    const auto frames = static_cast<u32>(std::min<u64>(requested, writer - reader));
    const auto offset = static_cast<u32>(reader % kRingFrames);
    const auto first = std::min(frames, kRingFrames - offset);
    std::memcpy(output, self.ring_.data() + offset * kChannels, first * kChannels * sizeof(f32));
    std::memcpy(output + first * kChannels, self.ring_.data(),
                (frames - first) * kChannels * sizeof(f32));
    self.reader_.store(reader + frames, std::memory_order_release);
    if (frames != requested) {
      std::fill_n(output + frames * kChannels, (requested - frames) * kChannels, 0.0f);
      self.underruns_.fetch_add(1, std::memory_order_relaxed);
    }
    return noErr;
  }

  AudioUnit unit_ = nullptr;
  AudioFill fill_;
  std::array<f32, kRingFrames * kChannels> ring_{};
  std::atomic<u64> writer_{0};
  std::atomic<u64> reader_{0};
  std::atomic<u32> underruns_{0};
  std::atomic<u32> largest_request_{0};
  std::atomic<u32> output_gaps_{0};
  double next_sample_ = -1;  // Render thread only.
  std::array<f32, kAudioChannelSamples * kChannels> previous_{};
  bool previous_active_ = false;
  u32 periods_ = 0, silent_ = 0, repeats_ = 0;
  std::jthread mixer_;
};

std::unique_ptr<IDriver> CreateRemoteIODriver() {
  return std::make_unique<RemoteIODriver>();
}

class RemoteIOProvider final : public IModule, public IDriverModule {
 public:
  REX_MODULE_SERVES(::rex::IDriverModule)
  std::string_view GetName() const override { return "rexapu-remoteio"; }
  Result<void> Connect(IInterfaceFactory&) override { return Ok(); }
  Result<void> Init() override { return Ok(); }
  void Shutdown() override {}
  void Disconnect() override {}
  std::span<const DriverRegistration> GetDrivers() const override {
    static constexpr std::array drivers{
        DriverRegistration{DriverType::kAudio, "remoteio", {}, &CreateRemoteIODriver}};
    return drivers;
  }
  IInterface* QueryInterface(std::string_view name, u32 version) override {
    return FindModuleInterface<IDriverModule>(*this, name, version);
  }
};

}  // namespace

REX_DECLARE_MODULE(RemoteIOProvider)
