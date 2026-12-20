// Engine commands for the macOS build only; the iOS app does not contain them.
//
// "cmd <text>" in the input script (input_script.cpp) queues a command here, which the game's main
// thread runs at the start of its next frame:
//
//   peek <hex> [words]     print guest memory; a leading * follows a pointer first
//   poke <hex> <hex>       store a word
//   hold <hex> <hex>       store a word every frame ("hold off" ends it)
//   levels                 print the level list: index, ID, name
//   level <n> [mission]    load a level, and begin a mission in it
//   missions               print the mission table: index, ID, flags
//   mission <n or ID>      accept a mission as if its marker had been used
//   end                    end the mission under way
//   state                  print the mission under way, health and rage
//   god 1 | god 0          keep health and rage full
//
// Addresses belong to default.xex 0.0.0.1 (title 534507F1, media 347A80F6).

#include "hulk_pch.h"

#include <mach/mach.h>
#include <mach/mach_vm.h>

#include <cstdio>
#include <mutex>
#include <sstream>
#include <string>
#include <utility>
#include <vector>

namespace {
std::mutex g_lock;
std::vector<std::string> g_commands;
std::vector<std::pair<std::string, uint32_t>> g_held;
int g_god = 0;
uint32_t g_levels = 0;    // the level list's object, noted when the game sets it up
uint32_t g_missions = 0;  // the mission control's object, likewise

constexpr uint32_t kMissionControl = 0x82E525EC;    // pointer, 0 outside a level; +200 is the mission under way
constexpr uint32_t kPlayer = 0x82E4DE9C;            // pointer; +1512 health, +1516 its maximum, then rage
constexpr uint32_t kMissionTable = 0x82E53B88;      // pointer to 12-byte entries, then their count

bool Readable(uint8_t* base, uint32_t address) {
  if (address < 0x40000000 || address % 4) return false;
  uint32_t word;
  mach_vm_size_t got = 0;
  return mach_vm_read_overwrite(mach_task_self(), reinterpret_cast<mach_vm_address_t>(REX_RAW_ADDR(address)), 4,
                                reinterpret_cast<mach_vm_address_t>(&word), &got) == KERN_SUCCESS;
}

// "82770000", "*82770000+e0" or "**82770000+18+40": each * follows one pointer, after which the
// next offset is added. Returns 0 when a pointer on the way is not one.
uint32_t Resolve(uint8_t* base, const std::string& text) {
  size_t stars = text.find_first_not_of('*');
  if (stars == std::string::npos) return 0;
  std::istringstream parts(text.substr(stars));
  std::string part;
  uint32_t at = 0;
  for (size_t i = 0; std::getline(parts, part, '+'); ++i) {
    if (i > 0 && i <= stars) {
      if (!Readable(base, at)) return 0;
      at = REX_LOAD_U32(at);
    }
    at += static_cast<uint32_t>(std::strtoul(part.c_str(), nullptr, 16));
  }
  return Readable(base, at) ? at : 0;
}

std::string Text(uint8_t* base, uint32_t at) {
  std::string text;
  if (!Readable(base, at & ~3u)) return text;
  for (; text.size() < 120; ++at) {
    const char c = static_cast<char>(REX_LOAD_U8(at));
    if (c < 32 || c > 126) break;
    text += c;
  }
  return text;
}

uint32_t LevelId(uint8_t* base, uint32_t index) {
  if (!g_levels || index >= REX_LOAD_U32(g_levels + 84)) return 0;
  return REX_LOAD_U32(REX_LOAD_U32(g_levels + 80) + index * 68);
}

uint32_t MissionId(uint8_t* base, const std::string& value) {
  if (value.empty()) return 0;
  const uint32_t number = static_cast<uint32_t>(std::strtoul(value.c_str(), nullptr, value.size() > 5 ? 16 : 10));
  if (value.size() > 5 || number >= REX_LOAD_U32(kMissionTable + 4)) return number;
  return REX_LOAD_U32(REX_LOAD_U32(kMissionTable) + number * 12);
}

void EndMission(uint8_t* base) {
  REX_STORE_U8(g_missions + 204, 1);
  REX_STORE_U8(g_missions + 208, 1);
  REX_STORE_U8(g_missions + 205, 0);
}

void Run(PPCContext& ctx, uint8_t* base, const std::string& text) {
  std::istringstream words(text);
  std::string name, where, value;
  words >> name;
  if (name == "peek") {
    uint32_t count = 16;
    words >> where >> count;
    const uint32_t at = Resolve(base, where);
    if (!at) {
      std::fprintf(stderr, "peek %s: not readable\n", where.c_str());
      return;
    }
    for (uint32_t i = 0; i < count && Readable(base, at + 4 * i); ++i) {
      if (i % 8 == 0) std::fprintf(stderr, "%speek %08X:", i ? "\n" : "", at + 4 * i);
      const uint32_t word = REX_LOAD_U32(at + 4 * i);
      const std::string there = Text(base, word);
      std::fprintf(stderr, there.size() > 3 ? " %08X\"%s\"" : " %08X", word, there.c_str());
    }
    std::fprintf(stderr, "\n");
  } else if (name == "poke" || name == "hold") {
    words >> where >> value;
    if (where == "off") {
      g_held.clear();
      return;
    }
    const uint32_t word = static_cast<uint32_t>(std::strtoul(value.c_str(), nullptr, 16));
    if (name == "hold") {
      g_held.emplace_back(where, word);
    } else if (const uint32_t at = Resolve(base, where)) {
      REX_STORE_U32(at, word);
    }
  } else if (name == "levels") {
    if (!g_levels) {
      std::fprintf(stderr, "levels: none\n");
      return;
    }
    std::fprintf(stderr, "levels: at %08X, now %08X\n", g_levels, REX_LOAD_U32(g_levels));
    const uint32_t entries = REX_LOAD_U32(g_levels + 80), count = REX_LOAD_U32(g_levels + 84);
    for (uint32_t i = 0; i < count; ++i) {
      std::fprintf(stderr, "level %u %08X", i, REX_LOAD_U32(entries + i * 68));
      for (uint32_t at = 4; at < 68; at += 4) {
        const std::string there = Text(base, REX_LOAD_U32(entries + i * 68 + at));
        if (there.size() > 2) std::fprintf(stderr, " +%u \"%s\"", at, there.c_str());
      }
      std::fprintf(stderr, "\n");
    }
  } else if (name == "missions") {
    const uint32_t entries = REX_LOAD_U32(kMissionTable), count = REX_LOAD_U32(kMissionTable + 4);
    std::fprintf(stderr, "missions: %u\n", count);
    for (uint32_t i = 0; i < count && Readable(base, entries + i * 12); ++i) {
      std::fprintf(stderr, "mission %u %08X %08X %08X\n", i, REX_LOAD_U32(entries + i * 12),
                   REX_LOAD_U32(entries + i * 12 + 4), REX_LOAD_U32(entries + i * 12 + 8));
    }
  } else if (name == "level" || name == "start") {
    // As the scripts' LoadLevel and LoadLevelStartMission do, then EndCurrentMission.
    uint32_t index = 0;
    words >> index >> value;
    const uint32_t id = LevelId(base, index), mission = MissionId(base, value);
    std::fprintf(stderr, "level %u: %08X, mission %08X\n", index, id, mission);
    if (!id || !g_missions) return;
    REX_STORE_U32(g_levels, id);
    if (mission) {
      REX_STORE_U32(g_levels + 372, mission);
      REX_STORE_U32(g_missions + 212, mission);
    }
    EndMission(base);
  } else if (name == "mission") {
    words >> value;
    const uint32_t mission = MissionId(base, value);
    std::fprintf(stderr, "mission %08X, control %08X\n", mission, g_missions);
    if (g_missions) REX_STORE_U32(g_missions + 212, mission);
  } else if (name == "state") {
    const uint32_t control = REX_LOAD_U32(kMissionControl), player = REX_LOAD_U32(kPlayer);
    std::fprintf(stderr, "state: mission %08X health %u of %u rage %u of %u\n",
                 control ? REX_LOAD_U32(control + 200) : 0, player ? REX_LOAD_U32(player + 1512) : 0,
                 player ? REX_LOAD_U32(player + 1516) : 0, player ? REX_LOAD_U32(player + 1520) : 0,
                 player ? REX_LOAD_U32(player + 1524) : 0);
  } else if (name == "god") {
    words >> g_god;
  } else if (name == "end") {
    if (g_missions) EndMission(base);
  } else {
    std::fprintf(stderr, "no command: %s\n", text.c_str());
  }
}
}  // namespace

void RunEngineCommand(const std::string& text) {
  std::lock_guard lock(g_lock);
  g_commands.push_back(text);
}

// The level list's set-up.
REX_EXTERN(__imp__sub_822D6260);
REX_HOOK_RAW(sub_822D6260) {
  g_levels = ctx.r3.u32;
  __imp__sub_822D6260(ctx, base);
}

// The mission list's set-up.
REX_EXTERN(__imp__sub_822CD718);
REX_HOOK_RAW(sub_822CD718) {
  g_missions = ctx.r3.u32;
  __imp__sub_822CD718(ctx, base);
}

// One pass of the game's main loop.
REX_EXTERN(__imp__sub_825DBBA8);
REX_HOOK_RAW(sub_825DBBA8) {
  std::vector<std::string> commands;
  {
    std::lock_guard lock(g_lock);
    commands.swap(g_commands);
  }
  for (const std::string& command : commands) Run(ctx, base, command);
  for (const auto& [where, word] : g_held) {
    if (const uint32_t at = Resolve(base, where)) REX_STORE_U32(at, word);
  }
  if (const uint32_t player = g_god ? REX_LOAD_U32(kPlayer) : 0) {
    REX_STORE_U32(player + 1512, REX_LOAD_U32(player + 1516));
    REX_STORE_U32(player + 1520, REX_LOAD_U32(player + 1524));
  }
  __imp__sub_825DBBA8(ctx, base);
}
