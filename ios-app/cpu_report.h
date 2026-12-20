// How the system ran the app's threads: on which cores, at what clock, and how long threads that
// were ready to run waited for a core. The per-thread load in the renderer's log lines cannot show
// any of this: a thread on a slow core, or waiting for one, does not look busy.
#pragma once

#include <mach/mach_time.h>
#include <sys/resource.h>
#include <unistd.h>

#include <algorithm>
#include <chrono>
#include <cstdint>
#include <format>
#include <string>

extern "C" int proc_pid_rusage(int pid, int flavor, rusage_info_t* buffer);

class CpuReport {
 public:
  // Returns a line to log every 10 seconds, and an empty string in between.
  std::string Update() {
    const auto now = std::chrono::steady_clock::now();
    if (started_ && now - last_time_ < std::chrono::seconds(10)) {
      return {};
    }
    rusage_info_v6 usage{};
    if (proc_pid_rusage(getpid(), RUSAGE_INFO_V6, reinterpret_cast<rusage_info_t*>(&usage)) != 0) {
      return {};
    }
    const double wall = std::chrono::duration<double>(now - last_time_).count();
    const rusage_info_v6 before = last_;
    const bool first = !started_;
    last_ = usage;
    last_time_ = now;
    started_ = true;
    if (first) {
      return {};
    }
    const double total = Seconds(usage.ri_user_time + usage.ri_system_time - before.ri_user_time -
                                 before.ri_system_time);
    const double fast = Seconds(usage.ri_user_ptime + usage.ri_system_ptime -
                                before.ri_user_ptime - before.ri_system_ptime);
    // The system counts a running thread as runnable too.
    const double ready =
        std::max(0.0, Seconds(usage.ri_runnable_time - before.ri_runnable_time) - total);
    const double fast_cycles = double(usage.ri_pcycles - before.ri_pcycles);
    const double slow_cycles = double(usage.ri_cycles - before.ri_cycles) - fast_cycles;
    const double slow = total - fast;
    return std::format(
        "CPU: {:.2f} cores busy, {:.0f}% of it on fast cores; clock fast {:.2f} GHz, slow {:.2f} "
        "GHz; threads ready but waiting for a core {:.0f} ms per second",
        total / wall, total > 0 ? fast / total * 100 : 0, fast > 0 ? fast_cycles / fast * 1e-9 : 0,
        slow > 0 ? slow_cycles / slow * 1e-9 : 0, ready / wall * 1000);
  }

 private:
  static double Seconds(uint64_t ticks) {
    static const mach_timebase_info_data_t timebase = [] {
      mach_timebase_info_data_t info;
      mach_timebase_info(&info);
      return info;
    }();
    return double(ticks) * timebase.numer / timebase.denom * 1e-9;
  }

  bool started_ = false;
  std::chrono::steady_clock::time_point last_time_;
  rusage_info_v6 last_{};
};
