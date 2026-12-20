// Installs the shader store shipped inside the app into the Metal driver's cache, before the
// driver opens it. The store (<TITLE>.xsh shaders, <TITLE>.metal.xpso pipelines) is what the driver
// records while a game is played; with it in place the driver rebuilds all of it before the first
// draw, so recorded areas have no first-use pauses. A file the cache lacks is copied. One it has
// gets the shipped entries it is missing appended, so what this device recorded itself is kept.
// Store files other players exported and this player imported in Settings wait in a staging folder
// and are added the same way at the next launch, before the driver opens the store, because the
// driver appends to the cache files while the game runs.
// Game-independent: it only knows the two file formats (see tools/merge_shader_store.py).

#pragma once

#import <Foundation/Foundation.h>

#include <algorithm>
#include <cstdint>
#include <cstring>
#include <filesystem>
#include <fstream>
#include <iterator>
#include <string>
#include <system_error>
#include <unordered_set>
#include <vector>

namespace shader_store {

inline constexpr size_t kShaderFileHeader = 8;     // 'XESH', version
inline constexpr size_t kShaderEntryHeader = 12;   // ucode hash, dword count (31 bits), type
inline constexpr size_t kPipelineFileHeader = 12;  // 'XEPS', API magic, version
inline constexpr size_t kPipelineRecord = 972;     // description hash, PipelineDescription

inline constexpr char kShaderMagic[4] = {'X', 'E', 'S', 'H'};
inline constexpr char kPipelineMagic[4] = {'X', 'E', 'P', 'S'};

struct Entry {
  uint64_t key;
  size_t offset;
  size_t size;
};

inline std::vector<uint8_t> ReadFile(const std::filesystem::path& path) {
  std::ifstream stream(path, std::ios::binary);
  return std::vector<uint8_t>(std::istreambuf_iterator<char>(stream), {});
}

// The whole entries of a store file, in order; a cut-short tail is left out.
inline std::vector<Entry> Entries(const std::vector<uint8_t>& data, bool shaders) {
  std::vector<Entry> entries;
  if (shaders) {
    size_t offset = kShaderFileHeader;
    while (offset + kShaderEntryHeader <= data.size()) {
      uint64_t key;
      uint32_t packed;
      std::memcpy(&key, data.data() + offset, sizeof(key));
      std::memcpy(&packed, data.data() + offset + 8, sizeof(packed));
      const size_t size = kShaderEntryHeader + size_t(packed & 0x7FFFFFFF) * 4;
      if (offset + size > data.size()) {
        break;
      }
      entries.push_back({key, offset, size});
      offset += size;
    }
  } else {
    for (size_t offset = kPipelineFileHeader; offset + kPipelineRecord <= data.size();
         offset += kPipelineRecord) {
      uint64_t key;
      std::memcpy(&key, data.data() + offset, sizeof(key));
      entries.push_back({key, offset, kPipelineRecord});
    }
  }
  return entries;
}

inline bool IsShaderStore(const std::vector<uint8_t>& data) {
  return data.size() >= kShaderFileHeader && std::memcmp(data.data(), kShaderMagic, 4) == 0;
}

inline bool IsPipelineStore(const std::vector<uint8_t>& data) {
  return data.size() >= kPipelineFileHeader && std::memcmp(data.data(), kPipelineMagic, 4) == 0;
}

// The header and the whole entries of a store file, without a cut-short tail (the driver may be
// appending while the file is read).
inline std::vector<uint8_t> WholeFile(const std::vector<uint8_t>& data, bool shaders) {
  const std::vector<Entry> entries = Entries(data, shaders);
  const size_t end = entries.empty() ? (shaders ? kShaderFileHeader : kPipelineFileHeader)
                                     : entries.back().offset + entries.back().size;
  return std::vector<uint8_t>(data.begin(), data.begin() + std::min(end, data.size()));
}

// <Caches>/rexgpu-xenos-metal, where the Metal driver keeps its cache; empty if there is none.
inline std::filesystem::path DriverCacheRoot() {
  NSArray<NSString*>* caches =
      NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES);
  if (caches.count == 0) {
    return {};
  }
  return std::filesystem::path(caches[0].fileSystemRepresentation) / "rexgpu-xenos-metal";
}

// The driver's store: <TITLE>.xsh and <TITLE>.metal.xpso.
inline std::filesystem::path StoreFolder() {
  return DriverCacheRoot() / "shaders" / "shareable";
}

// Imported store files waiting for the next launch, one subfolder per import, each file under the
// cache file name it is to be added to.
inline std::filesystem::path ImportFolder() {
  return DriverCacheRoot() / "shader-import";
}

// The store files shipped inside the app.
inline std::filesystem::path BundledStoreFolder() {
  NSString* bundled = [NSBundle.mainBundle.resourcePath stringByAppendingPathComponent:@"shader-store"];
  return bundled ? std::filesystem::path(bundled.fileSystemRepresentation) : std::filesystem::path();
}

// Brings one cache file up to the shipped one. Returns a line for the log.
inline std::string SeedFile(const std::filesystem::path& shipped, const std::filesystem::path& cached) {
  const bool shaders = shipped.extension() == ".xsh";
  const size_t header = shaders ? kShaderFileHeader : kPipelineFileHeader;
  const std::vector<uint8_t> from = ReadFile(shipped);
  if (from.size() < header) {
    return shipped.filename().string() + ": shipped file is empty";
  }
  std::error_code ec;
  std::vector<uint8_t> to = ReadFile(cached);
  if (to.size() < header) {
    std::filesystem::create_directories(cached.parent_path(), ec);
    std::filesystem::copy_file(shipped, cached, std::filesystem::copy_options::overwrite_existing,
                               ec);
    return shipped.filename().string() + (ec ? ": copy failed, " + ec.message()
                                             : ": installed " +
                                                   std::to_string(Entries(from, shaders).size()) +
                                                   " entries");
  }
  if (std::memcmp(from.data(), to.data(), header) != 0) {
    // Another format or driver version: the driver reads only one of them, so leave the cache.
    return shipped.filename().string() + ": cache has another version, left as it is";
  }
  const std::vector<Entry> have = Entries(to, shaders);
  std::unordered_set<uint64_t> keys;
  for (const Entry& entry : have) {
    keys.insert(entry.key);
  }
  // Whole entries only, then the missing shipped ones after them.
  to.resize(have.empty() ? header : have.back().offset + have.back().size);
  size_t added = 0;
  for (const Entry& entry : Entries(from, shaders)) {
    if (keys.insert(entry.key).second) {
      to.insert(to.end(), from.begin() + entry.offset, from.begin() + entry.offset + entry.size);
      ++added;
    }
  }
  if (!added) {
    return shipped.filename().string() + ": cache already has all " + std::to_string(keys.size());
  }
  const std::filesystem::path temporary = cached.string() + ".seeding";
  {
    std::ofstream stream(temporary, std::ios::binary | std::ios::trunc);
    stream.write(reinterpret_cast<const char*>(to.data()), std::streamsize(to.size()));
    if (!stream) {
      std::filesystem::remove(temporary, ec);
      return shipped.filename().string() + ": write failed";
    }
  }
  std::filesystem::rename(temporary, cached, ec);
  return shipped.filename().string() + (ec ? ": replace failed, " + ec.message()
                                           : ": added " + std::to_string(added) + " of " +
                                                 std::to_string(keys.size()) + " entries");
}

// Seeds every store file in <app bundle>/shader-store into the driver's shareable folder. Call
// before the app initializes (the driver opens the store when the title starts). Returns one line
// per file, for the log once logging is up.
inline std::vector<std::string> SeedFromBundle() {
  std::vector<std::string> lines;
  if (DriverCacheRoot().empty()) {
    return lines;
  }
  const std::filesystem::path to = StoreFolder();
  std::error_code ec;
  if (const std::filesystem::path from = BundledStoreFolder(); !from.empty()) {
    for (const auto& file : std::filesystem::directory_iterator(from, ec)) {
      const std::string name = file.path().filename().string();
      if (name.ends_with(".xsh") || name.ends_with(".xpso")) {
        lines.push_back(SeedFile(file.path(), to / name));
      }
    }
  }
  // Then what the player imported, oldest first; each import is removed once it was added.
  std::vector<std::filesystem::path> imports;
  for (const auto& folder : std::filesystem::directory_iterator(ImportFolder(), ec)) {
    if (folder.is_directory()) {
      imports.push_back(folder.path());
    }
  }
  std::sort(imports.begin(), imports.end());
  for (const std::filesystem::path& folder : imports) {
    for (const auto& file : std::filesystem::directory_iterator(folder, ec)) {
      const std::string name = file.path().filename().string();
      if (name.ends_with(".xsh") || name.ends_with(".xpso")) {
        lines.push_back("imported " + SeedFile(file.path(), to / name));
      }
    }
    std::filesystem::remove_all(folder, ec);
  }
  return lines;
}

}  // namespace shader_store
