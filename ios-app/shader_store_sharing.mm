#import "shader_store_sharing.h"

#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import <objc/runtime.h>

#include <cctype>
#include <chrono>
#include <cstdio>
#include <filesystem>
#include <fstream>
#include <string>
#include <system_error>
#include <unordered_set>
#include <vector>

#include "shader_store_seed.h"

namespace {

namespace fs = std::filesystem;
using shader_store::Entries;
using shader_store::ReadFile;

bool IsStoreName(const std::string& name) {
  return name.ends_with(".xsh") || name.ends_with(".xpso");
}

bool IsShaderName(const std::string& name) {
  return name.ends_with(".xsh");
}

// The first store file of the kind in a folder, by name.
fs::path FindStoreFile(const fs::path& folder, bool shaders) {
  std::error_code ec;
  if (folder.empty()) {
    return {};
  }
  for (const auto& file : fs::directory_iterator(folder, ec)) {
    const std::string name = file.path().filename().string();
    if (IsStoreName(name) && IsShaderName(name) == shaders) {
      return file.path();
    }
  }
  return {};
}

size_t CountEntries(const fs::path& path, bool shaders) {
  return path.empty() ? 0 : Entries(ReadFile(path), shaders).size();
}

// Entries waiting in the import folder for the next launch.
size_t CountStaged(bool shaders) {
  size_t count = 0;
  std::error_code ec;
  for (const auto& folder : fs::directory_iterator(shader_store::ImportFolder(), ec)) {
    for (const auto& file : fs::directory_iterator(folder.path(), ec)) {
      const std::string name = file.path().filename().string();
      if (IsStoreName(name) && IsShaderName(name) == shaders) {
        count += CountEntries(file.path(), shaders);
      }
    }
  }
  return count;
}

NSString* Grouped(size_t value) {
  return [NSNumberFormatter localizedStringFromNumber:@(value)
                                          numberStyle:NSNumberFormatterDecimalStyle];
}

NSString* AppName() {
  NSString* name = [NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleDisplayName"];
  return name ?: NSProcessInfo.processInfo.processName;
}

NSString* StoreSummary() {
  const fs::path store = shader_store::StoreFolder();
  const size_t shaders = CountEntries(FindStoreFile(store, true), true);
  const size_t pipelines = CountEntries(FindStoreFile(store, false), false);
  NSString* text = [NSString stringWithFormat:@"%@ shaders · %@ pipelines", Grouped(shaders),
                                              Grouped(pipelines)];
  const size_t staged = CountStaged(true) + CountStaged(false);
  if (staged) {
    text = [text stringByAppendingFormat:@"\n%@ imported, added at next launch", Grouped(staged)];
  }
  return text;
}

UIViewController* Presenter(UIView* view) {
  UIViewController* controller = view.window.rootViewController;
  while (controller.presentedViewController) {
    controller = controller.presentedViewController;
  }
  return controller;
}

void ShowMessage(UIViewController* presenter, NSString* title, NSString* message) {
  UIAlertController* alert = [UIAlertController alertControllerWithTitle:title
                                                                 message:message
                                                          preferredStyle:UIAlertControllerStyleAlert];
  [alert addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
  [presenter presentViewController:alert animated:YES completion:nil];
}

bool WriteFile(const fs::path& path, const std::vector<uint8_t>& data) {
  std::ofstream stream(path, std::ios::binary | std::ios::trunc);
  stream.write(reinterpret_cast<const char*>(data.data()), std::streamsize(data.size()));
  return bool(stream);
}

// Copies the store's whole entries into a fresh temporary folder, under the cache's own names
// (<TITLE>.xsh, <TITLE>.metal.xpso), and returns the copies.
NSArray<NSURL*>* ExportCopies() {
  NSMutableArray<NSURL*>* copies = [NSMutableArray array];
  const fs::path folder = fs::path(NSTemporaryDirectory().fileSystemRepresentation) / "Shader Store";
  std::error_code ec;
  fs::remove_all(folder, ec);
  fs::create_directories(folder, ec);
  for (const auto& file : fs::directory_iterator(shader_store::StoreFolder(), ec)) {
    const std::string name = file.path().filename().string();
    if (!IsStoreName(name)) {
      continue;
    }
    const bool shaders = IsShaderName(name);
    const std::vector<uint8_t> data = ReadFile(file.path());
    if (shaders ? !shader_store::IsShaderStore(data) : !shader_store::IsPipelineStore(data)) {
      continue;
    }
    if (WriteFile(folder / name, shader_store::WholeFile(data, shaders))) {
      [copies addObject:[NSURL fileURLWithFileSystemRepresentation:(folder / name).c_str()
                                                       isDirectory:NO
                                                     relativeToURL:nil]];
    }
  }
  return copies;
}

std::string HexPrefix(const std::string& name) {
  if (name.size() < 8) {
    return {};
  }
  for (size_t i = 0; i < 8; ++i) {
    if (!std::isxdigit(static_cast<unsigned char>(name[i]))) {
      return {};
    }
  }
  std::string prefix = name.substr(0, 8);
  for (char& c : prefix) {
    c = char(std::toupper(static_cast<unsigned char>(c)));
  }
  return prefix;
}

struct ImportResult {
  size_t shaders = 0;
  size_t pipelines = 0;
  std::vector<std::string> notes;
};

// Stages the new entries of each picked file for the next launch. A file is recognised by its
// header, so a renamed copy still works. It is refused when it is recorded for another game (its
// name starts with another title ID) or by another driver version (another header).
ImportResult StageImports(NSArray<NSURL*>* urls) {
  ImportResult result;
  const fs::path store = shader_store::StoreFolder();
  const fs::path bundled = shader_store::BundledStoreFolder();
  char stamp[32];
  std::snprintf(stamp, sizeof(stamp), "%020lld",
                static_cast<long long>(std::chrono::system_clock::now().time_since_epoch() /
                                       std::chrono::milliseconds(1)));
  const fs::path staging = shader_store::ImportFolder() / stamp;
  std::error_code ec;
  for (NSURL* url in urls) {
    const std::string picked = url.lastPathComponent.UTF8String;
    const bool scoped = [url startAccessingSecurityScopedResource];
    const fs::path path(url.fileSystemRepresentation);
    const auto size = fs::file_size(path, ec);
    // Stores are a few MB; do not read a large unrelated file picked by mistake.
    const std::vector<uint8_t> data = ec || size > (256u << 20) ? std::vector<uint8_t>() : ReadFile(path);
    if (scoped) {
      [url stopAccessingSecurityScopedResource];
    }
    const bool shaders = shader_store::IsShaderStore(data);
    if (!shaders && !shader_store::IsPipelineStore(data)) {
      result.notes.push_back(picked + " is not a shader store file");
      continue;
    }
    // The cache file this one belongs to, or the shipped one when this device has none yet.
    fs::path reference = FindStoreFile(store, shaders);
    if (reference.empty()) {
      reference = FindStoreFile(bundled, shaders);
    }
    if (reference.empty()) {
      result.notes.push_back(picked + ": play the game once before importing");
      continue;
    }
    const std::string target = reference.filename().string();
    const std::string title = HexPrefix(picked);
    if (!title.empty() && title != HexPrefix(target)) {
      result.notes.push_back(picked + " was recorded for another game");
      continue;
    }
    const size_t header =
        shaders ? shader_store::kShaderFileHeader : shader_store::kPipelineFileHeader;
    const std::vector<uint8_t> existing = ReadFile(reference);
    if (existing.size() < header || std::memcmp(existing.data(), data.data(), header) != 0) {
      result.notes.push_back(picked + " was recorded by another version of the app");
      continue;
    }
    // Keys this device has, ships, or already has waiting, so only new entries are staged.
    std::unordered_set<uint64_t> keys;
    for (const fs::path& known : {FindStoreFile(store, shaders), FindStoreFile(bundled, shaders)}) {
      if (!known.empty()) {
        const std::vector<uint8_t> known_data = ReadFile(known);
        for (const auto& entry : Entries(known_data, shaders)) {
          keys.insert(entry.key);
        }
      }
    }
    for (const auto& folder : fs::directory_iterator(shader_store::ImportFolder(), ec)) {
      const fs::path waiting = folder.path() / target;
      if (fs::exists(waiting, ec)) {
        const std::vector<uint8_t> waiting_data = ReadFile(waiting);
        for (const auto& entry : Entries(waiting_data, shaders)) {
          keys.insert(entry.key);
        }
      }
    }
    std::vector<uint8_t> out(data.begin(), data.begin() + header);
    size_t added = 0;
    for (const auto& entry : Entries(data, shaders)) {
      if (keys.insert(entry.key).second) {
        out.insert(out.end(), data.begin() + entry.offset, data.begin() + entry.offset + entry.size);
        ++added;
      }
    }
    if (!added) {
      continue;
    }
    fs::create_directories(staging, ec);
    // Two picked files of one kind go into one staged file (the keys above already include the
    // first one's entries, so `out` holds only what the second adds).
    const fs::path staged = staging / target;
    if (fs::exists(staged, ec)) {
      std::vector<uint8_t> combined = ReadFile(staged);
      combined.insert(combined.end(), out.begin() + header, out.end());
      out = std::move(combined);
    }
    if (!WriteFile(staged, out)) {
      result.notes.push_back(picked + " could not be saved");
      continue;
    }
    (shaders ? result.shaders : result.pipelines) += added;
  }
  return result;
}

}  // namespace

@interface ShaderImportDelegate : NSObject <UIDocumentPickerDelegate>
@property(nonatomic, weak) UIViewController* presenter;
@property(nonatomic, weak) UILabel* summary;
@end

@implementation ShaderImportDelegate
- (void)documentPicker:(UIDocumentPickerViewController*)picker
    didPickDocumentsAtURLs:(NSArray<NSURL*>*)urls {
  const ImportResult result = StageImports(urls);
  NSMutableString* message = [NSMutableString string];
  if (result.shaders || result.pipelines) {
    [message appendFormat:@"%@ new shaders and %@ new pipelines are added the next time %@ starts, "
                          @"behind Preparing shaders.",
                          Grouped(result.shaders), Grouped(result.pipelines), AppName()];
  } else if (result.notes.empty()) {
    [message appendString:@"This device already has every shader in the files."];
  }
  for (const std::string& note : result.notes) {
    [message appendFormat:@"%@%s.", message.length ? @"\n" : @"", note.c_str()];
  }
  self.summary.text = StoreSummary();
  ShowMessage(self.presenter, @"Import Shaders", message);
}
@end

UIView* CreateShaderStoreRow(void) {
  UILabel* title = [UILabel new];
  title.text = @"Recorded Shaders";
  title.font = [UIFont preferredFontForTextStyle:UIFontTextStyleSubheadline];
  title.textColor = UIColor.labelColor;
  UILabel* summary = [UILabel new];
  summary.text = StoreSummary();
  summary.font = [UIFont preferredFontForTextStyle:UIFontTextStyleCaption1];
  summary.textColor = UIColor.secondaryLabelColor;
  summary.numberOfLines = 0;
  UIStackView* labels = [[UIStackView alloc] initWithArrangedSubviews:@[title, summary]];
  labels.axis = UILayoutConstraintAxisVertical;
  labels.spacing = 2;

  UIButton* share = [UIButton buttonWithType:UIButtonTypeSystem];
  [share setTitle:@"Share" forState:UIControlStateNormal];
  share.accessibilityLabel = @"Share Recorded Shaders";
  __weak UIButton* weakShare = share;
  [share addAction:[UIAction actionWithHandler:^(UIAction*) {
    UIButton* button = weakShare;
    UIViewController* presenter = Presenter(button);
    NSArray<NSURL*>* copies = ExportCopies();
    if (copies.count == 0) {
      ShowMessage(presenter, @"Share Shaders", @"No shaders are recorded yet. Play for a while first.");
      return;
    }
    UIActivityViewController* sheet =
        [[UIActivityViewController alloc] initWithActivityItems:copies applicationActivities:nil];
    sheet.popoverPresentationController.sourceView = button;
    sheet.popoverPresentationController.sourceRect = button.bounds;
    [presenter presentViewController:sheet animated:YES completion:nil];
  }] forControlEvents:UIControlEventTouchUpInside];

  UIButton* import = [UIButton buttonWithType:UIButtonTypeSystem];
  [import setTitle:@"Import" forState:UIControlStateNormal];
  import.accessibilityLabel = @"Import Shaders";
  __weak UIButton* weakImport = import;
  __weak UILabel* weakSummary = summary;
  [import addAction:[UIAction actionWithHandler:^(UIAction*) {
    UIViewController* presenter = Presenter(weakImport);
    UIDocumentPickerViewController* picker =
        [[UIDocumentPickerViewController alloc] initForOpeningContentTypes:@[UTTypeItem] asCopy:YES];
    picker.allowsMultipleSelection = YES;
    ShaderImportDelegate* delegate = [ShaderImportDelegate new];
    delegate.presenter = presenter;
    delegate.summary = weakSummary;
    picker.delegate = delegate;
    static char kDelegateKey;
    objc_setAssociatedObject(picker, &kDelegateKey, delegate, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    [presenter presentViewController:picker animated:YES completion:nil];
  }] forControlEvents:UIControlEventTouchUpInside];

  UIStackView* buttons = [[UIStackView alloc] initWithArrangedSubviews:@[share, import]];
  buttons.spacing = 14;
  [buttons setContentCompressionResistancePriority:UILayoutPriorityRequired
                                           forAxis:UILayoutConstraintAxisHorizontal];
  UIStackView* row = [[UIStackView alloc] initWithArrangedSubviews:@[labels, buttons]];
  row.spacing = 12;
  row.alignment = UIStackViewAlignmentCenter;
  [row.heightAnchor constraintGreaterThanOrEqualToConstant:52].active = YES;
  return row;
}
