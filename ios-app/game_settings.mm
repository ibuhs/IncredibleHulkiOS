#import "background_shaders.h"
#include "../renderer_options.h"
#import "game_settings.h"
#import "restart_notice.h"
#import "shader_store_sharing.h"

#include <algorithm>
#include <span>
#include <string_view>

#include <rex/chrono.h>
#include <rex/settings_registry.h>

namespace {
struct Choice {
  const char* title;
  const char* value;
};

struct GraphicsOption {
  const char* title;
  const char* setting;
  const char* pairedSetting;
  std::span<const Choice> choices;
  bool restart;
};

constexpr Choice kResolution[] = {{"1×", "1"}, {"2×", "2"}};
constexpr Choice kAntialiasing[] = {{"Off", "none"}, {"FXAA", "fxaa"}};
constexpr Choice kFrameRate[] = {{"Unlimited", "0"}, {"30 FPS", "30"}, {"60 FPS", "60"}};
constexpr Choice kReadback[] = {{"Off", "none"}, {"Fast", "fast"}, {"Full", "full"}};
constexpr Choice kTextureCompatibility[] = {{"Off", "false"}, {"On", "true"}};
constexpr Choice kTextureFiltering[] = {{"Game", "-1"}, {"Off", "0"}, {"2×", "2"}, {"4×", "3"}};
constexpr Choice kCommandBatching[] = {{"Off", "true"}, {"On", "false"}};
constexpr Choice kDisplayDensity[] = {{"Reduced", "false"}, {"Native", "true"}};
constexpr Choice kGammaTarget[] = {{"sRGB", "false"}, {"16-bit", "true"}};
constexpr GraphicsOption kGraphicsOptions[] = {
    {"Frame Rate Limit", "gpu.frame_limit", nullptr, kFrameRate, false},
    {"GPU Readback", "gpu.xenos.readback_resolve", nullptr, kReadback, false},
    {"Texture Fetch Compatibility", "gpu.xenos.allow_invalid_fetch_constants", nullptr,
     kTextureCompatibility, false},
    {"Anisotropic Filtering", "gpu.anisotropic_override", nullptr, kTextureFiltering, false},
    {"GPU Command Batching", "gpu.vulkan.submit_on_primary_buffer_end", nullptr, kCommandBatching, false},
    {"Display Output (Next Launch)", "ui.sdl.high_pixel_density", nullptr, kDisplayDensity, true},
    {"Gamma Target (Next Launch)", "gpu.xenos.gamma_render_target_as_unorm16", nullptr, kGammaTarget, true},
    {"Render Resolution (Next Launch)", "gpu.resolution_scale_x", "gpu.resolution_scale_y",
     kResolution, true},
    {"Antialiasing (Next Launch)", "gpu.xenos.swap_post_effect", nullptr, kAntialiasing, true},
};

NSString* SettingKey(const GraphicsOption& option) {
  return [@"ReXGlue." stringByAppendingString:[NSString stringWithUTF8String:option.setting]];
}

const Choice* SavedChoice(const GraphicsOption& option) {
  NSString* stored = [NSUserDefaults.standardUserDefaults stringForKey:SettingKey(option)];
  if (!stored) {
    return nullptr;
  }
  const std::string_view value(stored.UTF8String);
  const auto match = std::ranges::find_if(option.choices,
      [value](const Choice& choice) { return choice.value == value; });
  return match == option.choices.end() ? nullptr : &*match;
}
}  // namespace

void AppendGraphicsPreferences(std::vector<std::string>& arguments) {
  for (const GraphicsOption& option : kGraphicsOptions) {
    if (const Choice* choice = SavedChoice(option)) {
      arguments.emplace_back(std::string("--") + option.setting + "=" + choice->value);
      if (option.pairedSetting) {
        arguments.emplace_back(std::string("--") + option.pairedSetting + "=" + choice->value);
      }
    }
  }
}

namespace {
void AddSettingRow(UIStackView* rows, NSString* title, UIControl* control) {
  UILabel* label = [UILabel new];
  label.text = title;
  label.font = [UIFont preferredFontForTextStyle:UIFontTextStyleSubheadline];
  label.textColor = UIColor.labelColor;
  label.numberOfLines = 0;
  [control setContentCompressionResistancePriority:UILayoutPriorityRequired
                                            forAxis:UILayoutConstraintAxisHorizontal];
  UIStackView* row = [[UIStackView alloc] initWithArrangedSubviews:@[label, control]];
  row.spacing = 12;
  row.alignment = UIStackViewAlignmentCenter;
  [row.heightAnchor constraintGreaterThanOrEqualToConstant:44].active = YES;
  [rows addArrangedSubview:row];
  control.accessibilityLabel = title;
}

UISegmentedControl* GraphicsControl(const GraphicsOption& option, std::string_view selected) {
  NSMutableArray<NSString*>* labels = [NSMutableArray array];
  NSInteger selection = UISegmentedControlNoSegment;
  for (const Choice& choice : option.choices) {
    if (selected == choice.value) {
      selection = labels.count;
    }
    [labels addObject:[NSString stringWithUTF8String:choice.title]];
  }
  UISegmentedControl* segments = [[UISegmentedControl alloc] initWithItems:labels];
  segments.selectedSegmentIndex = selection;
  [segments addAction:[UIAction actionWithHandler:^(UIAction* action) {
    auto* control = (UISegmentedControl*)action.sender;
    const auto index = control.selectedSegmentIndex;
    if (index == UISegmentedControlNoSegment || static_cast<size_t>(index) >= option.choices.size()) {
      return;
    }
    const Choice& choice = option.choices[index];
    auto& registry = rex::GetSettingsRegistry();
    if (option.restart || registry.SetText(option.setting, choice.value)) {
      [NSUserDefaults.standardUserDefaults setObject:[NSString stringWithUTF8String:choice.value]
                                             forKey:SettingKey(option)];
      return;
    }
    const auto setting = registry.Find(option.setting);
    const std::string active = setting ? (*setting)->GetText() : "";
    const auto match = std::ranges::find_if(option.choices,
        [&active](const Choice& item) { return active == item.value; });
    control.selectedSegmentIndex = match == option.choices.end()
        ? UISegmentedControlNoSegment : std::distance(option.choices.begin(), match);
  }] forControlEvents:UIControlEventValueChanged];
  return segments;
}
}  // namespace

namespace {
// The settings read only at launch, as they are saved now.
restart_notice::Settings RestartSettings() {
  restart_notice::Settings settings;
  for (const GraphicsOption& option : kGraphicsOptions) {
    const auto setting = rex::GetSettingsRegistry().Find(option.setting);
    if (option.restart && setting) {
      const Choice* saved = SavedChoice(option);
      const std::string title(option.title);
      settings.emplace_back(title.substr(0, title.find(" (Next Launch)")),
                            saved ? saved->value : (*setting)->GetText());
    }
  }
  settings.emplace_back("Background shader compilation",
                        background_shaders::Enabled(hulk::kBackgroundByDefault) ? "on" : "off");
  return settings;
}
}  // namespace

UIView* CreateGameSettingsPanel(BOOL showHUD, void (^setHUDVisible)(BOOL), void (^close)(void)) {
  restart_notice::Opened(RestartSettings());
  UIView* backdrop = [UIView new];
  backdrop.backgroundColor = [UIColor colorWithWhite:0 alpha:0.55];
  backdrop.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
  backdrop.accessibilityViewIsModal = YES;

  UIView* card = [UIView new];
  card.translatesAutoresizingMaskIntoConstraints = NO;
  card.backgroundColor = [UIColor colorWithWhite:0.085 alpha:0.98];
  card.layer.cornerRadius = 18;
  [backdrop addSubview:card];

  UILabel* title = [UILabel new];
  title.text = @"Settings";
  title.font = [UIFont preferredFontForTextStyle:UIFontTextStyleTitle2];
  title.accessibilityTraits |= UIAccessibilityTraitHeader;
  UIButton* done = [UIButton systemButtonWithImage:[UIImage systemImageNamed:@"xmark"]
                                  target:nil action:nullptr];
  done.accessibilityLabel = @"Close Settings";
  [done addAction:[UIAction actionWithHandler:^(UIAction* action) {
    UIWindow* window = ((UIView*)action.sender).window;
    close();
    restart_notice::Closed(window, RestartSettings());
  }]
      forControlEvents:UIControlEventTouchUpInside];
  UIStackView* header = [[UIStackView alloc] initWithArrangedSubviews:@[title, done]];
  header.translatesAutoresizingMaskIntoConstraints = NO;
  header.alignment = UIStackViewAlignmentCenter;
  [card addSubview:header];

  UIScrollView* scroll = [UIScrollView new];
  scroll.translatesAutoresizingMaskIntoConstraints = NO;
  [card addSubview:scroll];
  UIStackView* rows = [UIStackView new];
  rows.translatesAutoresizingMaskIntoConstraints = NO;
  rows.axis = UILayoutConstraintAxisVertical;
  rows.spacing = 5;
  [scroll addSubview:rows];

  const auto safe = backdrop.safeAreaLayoutGuide;
  NSLayoutConstraint* fitWidth = [card.widthAnchor constraintEqualToAnchor:safe.widthAnchor constant:-28];
  NSLayoutConstraint* fitHeight = [card.heightAnchor constraintEqualToAnchor:safe.heightAnchor constant:-28];
  fitWidth.priority = UILayoutPriorityDefaultHigh;
  fitHeight.priority = UILayoutPriorityDefaultHigh;
  [NSLayoutConstraint activateConstraints:@[
    [card.centerXAnchor constraintEqualToAnchor:safe.centerXAnchor],
    [card.centerYAnchor constraintEqualToAnchor:safe.centerYAnchor],
    [card.widthAnchor constraintLessThanOrEqualToConstant:520],
    [card.heightAnchor constraintLessThanOrEqualToConstant:472],
    [card.widthAnchor constraintLessThanOrEqualToAnchor:safe.widthAnchor constant:-28],
    [card.heightAnchor constraintLessThanOrEqualToAnchor:safe.heightAnchor constant:-28],
    fitWidth, fitHeight,
    [header.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:18],
    [header.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-12],
    [header.topAnchor constraintEqualToAnchor:card.topAnchor constant:8],
    [done.widthAnchor constraintEqualToConstant:44],
    [done.heightAnchor constraintEqualToConstant:44],
    [scroll.leadingAnchor constraintEqualToAnchor:header.leadingAnchor],
    [scroll.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-18],
    [scroll.topAnchor constraintEqualToAnchor:header.bottomAnchor],
    [scroll.bottomAnchor constraintEqualToAnchor:card.bottomAnchor constant:-12],
    [rows.leadingAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.leadingAnchor],
    [rows.trailingAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.trailingAnchor],
    [rows.topAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.topAnchor],
    [rows.bottomAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.bottomAnchor],
    [rows.widthAnchor constraintEqualToAnchor:scroll.frameLayoutGuide.widthAnchor],
  ]];

  auto& registry = rex::GetSettingsRegistry();
  for (const GraphicsOption& option : kGraphicsOptions) {
    const auto setting = registry.Find(option.setting);
    if (!setting) {
      continue;
    }
    const Choice* saved = option.restart ? SavedChoice(option) : nullptr;
    const std::string selected = saved ? saved->value : (*setting)->GetText();
    AddSettingRow(rows, [NSString stringWithUTF8String:option.title], GraphicsControl(option, selected));
  }

  AddSettingRow(rows, @"Background shader compilation",
                background_shaders::Control(hulk::kBackgroundByDefault));
  [rows addArrangedSubview:background_shaders::Help()];

  UISwitch* hud = [UISwitch new];
  hud.on = showHUD;
  [hud addAction:[UIAction actionWithHandler:^(UIAction* action) {
    setHUDVisible(((UISwitch*)action.sender).isOn);
  }] forControlEvents:UIControlEventValueChanged];
  AddSettingRow(rows, @"Performance HUD", hud);

  static constexpr double speeds[] = {0.5, 1.0, 2.0};
  UISegmentedControl* speed = [[UISegmentedControl alloc] initWithItems:@[@"½×", @"1×", @"2×"]];
  const auto scaling = registry.Find("clock.no_scaling");
  speed.enabled = scaling && (*scaling)->GetText() == "false";
  const auto current = rex::Clock::GetGuestTimeScalar();
  const auto index = std::ranges::find(speeds, current);
  speed.selectedSegmentIndex = index == std::end(speeds) ? UISegmentedControlNoSegment : index - speeds;
  [speed addAction:[UIAction actionWithHandler:^(UIAction* action) {
    const auto index = ((UISegmentedControl*)action.sender).selectedSegmentIndex;
    if (index >= 0 && static_cast<size_t>(index) < std::size(speeds)) {
      rex::Clock::SetGuestTimeScalar(speeds[index]);
    }
  }] forControlEvents:UIControlEventValueChanged];
  AddSettingRow(rows, @"Game Speed (Cheat)", speed);
  [rows addArrangedSubview:CreateShaderStoreRow()];
  return backdrop;
}
