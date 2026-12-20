#import "game_overlay.h"
#import "game_settings.h"

#include <algorithm>
#include <chrono>
#include <cmath>
#include <mach/mach.h>
#include <sys/resource.h>

#include <SDL3/SDL.h>
#include <rex/gpu/graphics_system.h>
#include <rex/settings_registry.h>

#include <dlfcn.h>

extern "C" uint64_t ReXGpuBusyNanoseconds();

namespace {
using Clock = std::chrono::steady_clock;
using namespace std::chrono_literals;

constexpr NSInteger kLeftTrigger = SDL_GAMEPAD_BUTTON_COUNT;
constexpr NSInteger kRightTrigger = SDL_GAMEPAD_BUTTON_COUNT + 1;
constexpr NSInteger kMoveStick = SDL_GAMEPAD_BUTTON_COUNT + 2;
constexpr NSInteger kLookStick = SDL_GAMEPAD_BUTTON_COUNT + 3;
constexpr auto kLetterboxSetting = "gpu.xenos.present_letterbox";

// A function of the direct Metal driver, or null when the app runs on Vulkan. The driver is a
// module the runtime loads, so its functions are found by name.
template <typename Function>
Function MetalFunction(const char* name) {
  static void* const driver = [] {
    NSString* path = [NSBundle.mainBundle.privateFrameworksPath
        stringByAppendingPathComponent:@"librexgpu-xenos-metal.dylib"];
    // Only a handle to the copy the runtime already loaded.
    return dlopen(path.fileSystemRepresentation, RTLD_NOLOAD | RTLD_LAZY);
  }();
  return driver ? reinterpret_cast<Function>(dlsym(driver, name)) : nullptr;
}
NSString* const kFillDisplayPreference = @"FillDisplay";
NSString* const kTouchLayoutPreference = @"TouchLayout";
NSString* const kHideStatsPreference = @"HidePerformanceHUD";

CGPoint KeepControlInside(CGPoint center, CGSize size, CGRect area) {
  const CGFloat halfWidth = std::min(size.width, CGRectGetWidth(area)) / 2;
  const CGFloat halfHeight = std::min(size.height, CGRectGetHeight(area)) / 2;
  return CGPointMake(
      std::clamp(center.x, CGRectGetMinX(area) + halfWidth, CGRectGetMaxX(area) - halfWidth),
      std::clamp(center.y, CGRectGetMinY(area) + halfHeight, CGRectGetMaxY(area) - halfHeight));
}

double CpuSeconds() {
  rusage usage{};
  if (getrusage(RUSAGE_SELF, &usage) != 0) {
    return -1.0;
  }
  return usage.ru_utime.tv_sec + usage.ru_stime.tv_sec +
         (usage.ru_utime.tv_usec + usage.ru_stime.tv_usec) / 1'000'000.0;
}

double MemoryMiB() {
  task_vm_info_data_t info{};
  mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
  if (task_info(mach_task_self(), TASK_VM_INFO, reinterpret_cast<task_info_t>(&info), &count) !=
          KERN_SUCCESS || count < TASK_VM_INFO_REV1_COUNT) {
    return -1.0;
  }
  return static_cast<double>(info.phys_footprint) / (1024 * 1024);
}

NSString* Percentage(double value) {
  return value < 0 ? @"—" : [NSString stringWithFormat:@"%.0f%%", std::clamp(value, 0.0, 100.0)];
}

NSString* ThermalLabel(NSProcessInfoThermalState state) {
  switch (state) {
    case NSProcessInfoThermalStateNominal:
      return @"Normal";
    case NSProcessInfoThermalStateFair:
      return @"Warm";
    case NSProcessInfoThermalStateSerious:
      return @"Hot";
    case NSProcessInfoThermalStateCritical:
      return @"Critical";
  }
  return @"—";
}
}  // namespace

@interface GameStick : UIView
@property(nonatomic, copy) void (^movement)(CGPoint);
@property(nonatomic) BOOL editingLayout;
- (void)reset;
@end

@implementation GameStick {
  __weak UITouch* _finger;
  UIView* _knob;
  CGPoint _vector;
}

- (instancetype)initWithFrame:(CGRect)frame {
  if ((self = [super initWithFrame:frame])) {
    self.backgroundColor = [UIColor colorWithWhite:0.06 alpha:0.34];
    self.layer.borderColor = [UIColor colorWithWhite:1 alpha:0.20].CGColor;
    self.layer.borderWidth = 1;
    self.clipsToBounds = YES;
    _knob = [UIView new];
    _knob.backgroundColor = [UIColor colorWithWhite:1 alpha:0.27];
    _knob.userInteractionEnabled = NO;
    [self addSubview:_knob];
    self.isAccessibilityElement = YES;
  }
  return self;
}

- (void)layoutSubviews {
  [super layoutSubviews];
  CGFloat diameter = CGRectGetWidth(self.bounds);
  self.layer.cornerRadius = diameter * 0.5;
  _knob.bounds = CGRectMake(0, 0, diameter * 0.38, diameter * 0.38);
  _knob.layer.cornerRadius = diameter * 0.19;
  _knob.center = CGPointMake(CGRectGetMidX(self.bounds) + _vector.x * diameter * 0.30,
                            CGRectGetMidY(self.bounds) + _vector.y * diameter * 0.30);
}

- (void)moveFinger:(UITouch*)touch {
  CGPoint point = [touch locationInView:self];
  const CGFloat radius = std::max<CGFloat>(1, CGRectGetWidth(self.bounds) * 0.35);
  _vector = CGPointMake((point.x - CGRectGetMidX(self.bounds)) / radius,
                       (point.y - CGRectGetMidY(self.bounds)) / radius);
  const CGFloat length = std::hypot(_vector.x, _vector.y);
  if (length > 1) {
    _vector.x /= length;
    _vector.y /= length;
  }
  self.movement(_vector);
  [self setNeedsLayout];
}

- (void)touchesBegan:(NSSet<UITouch*>*)touches withEvent:(UIEvent*)event {
  if (!self.editingLayout && !_finger) {
    _finger = touches.anyObject;
    [self moveFinger:_finger];
  }
}

- (void)touchesMoved:(NSSet<UITouch*>*)touches withEvent:(UIEvent*)event {
  if (_finger && [touches containsObject:_finger]) {
    [self moveFinger:_finger];
  }
}

- (void)touchesEnded:(NSSet<UITouch*>*)touches withEvent:(UIEvent*)event {
  if (_finger && [touches containsObject:_finger]) {
    [self reset];
  }
}

- (void)touchesCancelled:(NSSet<UITouch*>*)touches withEvent:(UIEvent*)event {
  [self touchesEnded:touches withEvent:event];
}

- (void)reset {
  _finger = nil;
  _vector = CGPointZero;
  self.movement(_vector);
  [self setNeedsLayout];
}
@end

@implementation GameOverlay {
  rex::gpu::IGraphicsSystem* _graphics;
  SDL_Joystick* _stick;
  SDL_JoystickID _virtualID;
  UIView* _controls;
  UILabel* _stats;
  UISegmentedControl* _displayMode;
  UILabel* _shaderBanner;
  Clock::time_point _lastShaderWork;
  UIView* _prebuildScreen;
  UILabel* _prebuildTitle;
  UILabel* _prebuildDetail;
  UIProgressView* _prebuildBar;
  Clock::time_point _prebuildStart;
  UIButton* _layoutButton;
  UIButton* _resetButton;
  UIButton* _settingsButton;
  UIView* _settingsPanel;
  UIPanGestureRecognizer* _layoutDrag;
  UIView* _draggedControl;
  BOOL _editingLayout;
  NSMutableDictionary<NSString*, NSArray<NSNumber*>*>* _savedPositions;
  GameStick* _move;
  GameStick* _aim;
  NSMutableDictionary<NSNumber*, UIButton*>* _buttons;
  Clock::time_point _lastGamepadCheck;
  Clock::time_point _lastSample;
  double _lastCpu;
  uint64_t _lastGpu;
}

- (instancetype)initWithGraphics:(rex::gpu::IGraphicsSystem&)graphics {
  if ((self = [super initWithFrame:CGRectZero])) {
    _graphics = &graphics;
    __weak GameOverlay* weakOverlay = self;
    self.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    self.backgroundColor = UIColor.clearColor;

    _stats = [UILabel new];
    _stats.backgroundColor = [UIColor colorWithWhite:0.045 alpha:0.60];
    _stats.textColor = [UIColor colorWithWhite:0.98 alpha:0.96];
    _stats.textAlignment = NSTextAlignmentCenter;
    _stats.numberOfLines = 5;
    _stats.font = [UIFont monospacedSystemFontOfSize:12 weight:UIFontWeightMedium];
    _stats.layer.cornerRadius = 9;
    _stats.clipsToBounds = YES;
    _stats.hidden = [NSUserDefaults.standardUserDefaults boolForKey:kHideStatsPreference];
    _shaderBanner = [UILabel new];
    _shaderBanner.backgroundColor = [UIColor colorWithWhite:0.045 alpha:0.60];
    _shaderBanner.textColor = [UIColor colorWithWhite:0.98 alpha:0.96];
    _shaderBanner.textAlignment = NSTextAlignmentCenter;
    _shaderBanner.font = [UIFont monospacedSystemFontOfSize:12 weight:UIFontWeightMedium];
    _shaderBanner.layer.cornerRadius = 9;
    _shaderBanner.clipsToBounds = YES;
    _shaderBanner.userInteractionEnabled = NO;
    _shaderBanner.hidden = YES;
    [self addSubview:_shaderBanner];
    [self addSubview:_stats];

    // Covers the game while the recorded shaders and pipelines are rebuilt before its first draw.
    _prebuildScreen = [UIView new];
    _prebuildScreen.backgroundColor = UIColor.blackColor;
    _prebuildScreen.userInteractionEnabled = NO;
    _prebuildScreen.hidden = YES;
    _prebuildTitle = [UILabel new];
    _prebuildTitle.text = @"Preparing shaders";
    _prebuildTitle.textColor = [UIColor colorWithWhite:0.98 alpha:0.96];
    _prebuildTitle.textAlignment = NSTextAlignmentCenter;
    _prebuildTitle.font = [UIFont systemFontOfSize:20 weight:UIFontWeightSemibold];
    _prebuildDetail = [UILabel new];
    _prebuildDetail.textColor = [UIColor colorWithWhite:0.75 alpha:0.96];
    _prebuildDetail.textAlignment = NSTextAlignmentCenter;
    _prebuildDetail.numberOfLines = 2;
    _prebuildDetail.font = [UIFont monospacedDigitSystemFontOfSize:13 weight:UIFontWeightRegular];
    _prebuildBar = [[UIProgressView alloc] initWithProgressViewStyle:UIProgressViewStyleDefault];
    _prebuildBar.progressTintColor = [UIColor colorWithWhite:0.92 alpha:1];
    _prebuildBar.trackTintColor = [UIColor colorWithWhite:0.25 alpha:1];
    [_prebuildScreen addSubview:_prebuildTitle];
    [_prebuildScreen addSubview:_prebuildBar];
    [_prebuildScreen addSubview:_prebuildDetail];
    [self addSubview:_prebuildScreen];

    _controls = [UIView new];
    [self addSubview:_controls];

    _displayMode = [[UISegmentedControl alloc] initWithItems:@[@"Fit", @"Fill"]];
    _displayMode.accessibilityLabel = @"Display mode";
    _displayMode.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    _displayMode.backgroundColor = [UIColor colorWithWhite:0.045 alpha:0.60];
    _displayMode.selectedSegmentTintColor = [UIColor colorWithWhite:0.38 alpha:0.75];
    [_displayMode addTarget:self action:@selector(changeDisplayMode:)
           forControlEvents:UIControlEventValueChanged];
    [self addSubview:_displayMode];

    NSUserDefaults* preferences = NSUserDefaults.standardUserDefaults;
    _savedPositions = [[preferences dictionaryForKey:kTouchLayoutPreference] mutableCopy]
        ?: [NSMutableDictionary new];
    if ([preferences objectForKey:kFillDisplayPreference]) {
      [self setFillDisplay:[preferences boolForKey:kFillDisplayPreference]];
    }
    [self updateDisplayMode];

    _buttons = [NSMutableDictionary new];
    [self addButton:@"A" action:SDL_GAMEPAD_BUTTON_SOUTH color:UIColor.systemGreenColor];
    [self addButton:@"B" action:SDL_GAMEPAD_BUTTON_EAST color:UIColor.systemRedColor];
    [self addButton:@"X" action:SDL_GAMEPAD_BUTTON_WEST color:UIColor.systemBlueColor];
    [self addButton:@"Y" action:SDL_GAMEPAD_BUTTON_NORTH color:UIColor.systemYellowColor];
    [self addButton:@"↑" action:SDL_GAMEPAD_BUTTON_DPAD_UP color:nil];
    [self addButton:@"↓" action:SDL_GAMEPAD_BUTTON_DPAD_DOWN color:nil];
    [self addButton:@"←" action:SDL_GAMEPAD_BUTTON_DPAD_LEFT color:nil];
    [self addButton:@"→" action:SDL_GAMEPAD_BUTTON_DPAD_RIGHT color:nil];
    [self addButton:@"LB" action:SDL_GAMEPAD_BUTTON_LEFT_SHOULDER color:nil];
    [self addButton:@"RB" action:SDL_GAMEPAD_BUTTON_RIGHT_SHOULDER color:nil];
    [self addButton:@"LT" action:kLeftTrigger color:nil];
    [self addButton:@"RT" action:kRightTrigger color:nil];
    [self addButton:@"L3" action:SDL_GAMEPAD_BUTTON_LEFT_STICK color:nil];
    [self addButton:@"R3" action:SDL_GAMEPAD_BUTTON_RIGHT_STICK color:nil];
    [self addButton:@"View" action:SDL_GAMEPAD_BUTTON_BACK color:nil];
    [self addButton:@"Menu" action:SDL_GAMEPAD_BUTTON_START color:nil];

    _move = [GameStick new];
    _aim = [GameStick new];
    _move.tag = kMoveStick;
    _aim.tag = kLookStick;
    _move.accessibilityLabel = @"Move";
    _aim.accessibilityLabel = @"Look";
    [_controls addSubview:_move];
    [_controls addSubview:_aim];
    _layoutDrag = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(dragControl:)];
    _layoutDrag.maximumNumberOfTouches = 1;
    _layoutDrag.enabled = NO;
    [_controls addGestureRecognizer:_layoutDrag];

    _layoutButton = [self toolbarButton:@"Layout" action:@selector(toggleLayoutEditor)];
    _resetButton = [self toolbarButton:@"Reset" action:@selector(resetLayout)];
    _resetButton.hidden = YES;
    _settingsButton = [self toolbarButton:nil action:@selector(openSettings)];
    _settingsButton.accessibilityLabel = @"Settings";
    _settingsButton.tintColor = UIColor.whiteColor;
    [_settingsButton setImage:[UIImage systemImageNamed:@"gearshape"] forState:UIControlStateNormal];
    _move.movement = ^(CGPoint value) { [weakOverlay moveStick:SDL_GAMEPAD_AXIS_LEFTX to:value]; };
    _aim.movement = ^(CGPoint value) { [weakOverlay moveStick:SDL_GAMEPAD_AXIS_RIGHTX to:value]; };
    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(clearControls)
                                                name:UIApplicationWillResignActiveNotification object:nil];
    _lastCpu = -1.0;
    [self refresh];
  }
  return self;
}

- (void)addButton:(NSString*)title action:(NSInteger)action color:(UIColor*)color {
  UIButton* button = [UIButton buttonWithType:UIButtonTypeCustom];
  button.tag = action;
  button.accessibilityLabel = title;
  [button setTitle:title forState:UIControlStateNormal];
  [button setTitleColor:color ?: UIColor.whiteColor forState:UIControlStateNormal];
  button.titleLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightSemibold];
  button.backgroundColor = [UIColor colorWithWhite:0.06 alpha:0.42];
  button.layer.borderColor = [UIColor colorWithWhite:1 alpha:0.20].CGColor;
  button.layer.borderWidth = 1;
  button.clipsToBounds = YES;
  [button addTarget:self action:@selector(pressed:) forControlEvents:UIControlEventTouchDown];
  [button addTarget:self action:@selector(released:)
      forControlEvents:UIControlEventTouchUpInside | UIControlEventTouchUpOutside | UIControlEventTouchCancel];
  _buttons[@(action)] = button;
  [_controls addSubview:button];
}

- (UIButton*)toolbarButton:(NSString*)title action:(SEL)action {
  UIButton* button = [UIButton buttonWithType:UIButtonTypeCustom];
  [button setTitle:title forState:UIControlStateNormal];
  [button setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
  button.titleLabel.font = [UIFont systemFontOfSize:14 weight:UIFontWeightSemibold];
  button.backgroundColor = [UIColor colorWithWhite:0.045 alpha:0.60];
  button.layer.cornerRadius = 9;
  if (action) {
    [button addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
  }
  [self addSubview:button];
  return button;
}

- (void)openSettings {
  if (_settingsPanel) {
    return;
  }
  [self clearControls];
  SDL_UpdateJoysticks();
  _controls.hidden = YES;
  __weak GameOverlay* weakOverlay = self;
  _settingsPanel = CreateGameSettingsPanel(!_stats.hidden, ^(BOOL visible) {
    GameOverlay* overlay = weakOverlay;
    if (overlay) {
      overlay->_stats.hidden = !visible;
      [NSUserDefaults.standardUserDefaults setBool:!visible forKey:kHideStatsPreference];
    }
  }, ^{ [weakOverlay closeSettings]; });
  _settingsPanel.frame = self.bounds;
  _settingsPanel.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
  [self addSubview:_settingsPanel];
}

- (void)closeSettings {
  [_settingsPanel removeFromSuperview];
  _settingsPanel = nil;
  [self updateTouchGamepad];
}

- (UIView*)hitTest:(CGPoint)point withEvent:(UIEvent*)event {
  UIView* result = [super hitTest:point withEvent:event];
  if (_editingLayout && [result isDescendantOfView:_controls]) {
    return _controls;
  }
  return result == self || result == _controls ? nil : result;
}

- (void)layoutSubviews {
  [super layoutSubviews];
  _controls.frame = self.bounds;
  const CGRect safe = UIEdgeInsetsInsetRect(self.bounds, self.safeAreaInsets);
  const CGFloat edge = std::clamp(CGRectGetWidth(safe) * 0.045, 20.0, 42.0);
  const CGFloat bottomInset = std::clamp(CGRectGetHeight(safe) * 0.05, 17.0, 35.0);
  const CGFloat left = CGRectGetMinX(safe) + edge;
  const CGFloat right = CGRectGetMaxX(safe) - edge;
  const CGFloat top = CGRectGetMinY(safe) + 8;
  const CGFloat bottom = CGRectGetMaxY(safe) - bottomInset;
  const CGFloat center = CGRectGetMidX(safe);
  const CGFloat scale = std::clamp(CGRectGetHeight(safe) / 380.0, 0.82, 1.13);
  const CGFloat stickSize = 106 * scale;
  const CGFloat key = std::max(44.0, 46 * scale);
  const CGFloat step = key + 5;
  const CGFloat gap = 12 * scale;
  const CGFloat toolbarRight = CGRectGetMaxX(safe) - 8;
  const CGFloat displayX = toolbarRight - 112;
  _stats.frame = CGRectMake(CGRectGetMinX(safe) + 8, top, 114, 88);
  _shaderBanner.frame = CGRectMake(CGRectGetMidX(safe) - 100, top, 200, 26);
  _prebuildScreen.frame = self.bounds;
  const CGFloat middle = CGRectGetMidY(self.bounds);
  const CGFloat barWidth = std::min<CGFloat>(360, CGRectGetWidth(safe) - 80);
  _prebuildTitle.frame = CGRectMake(CGRectGetMidX(safe) - 200, middle - 52, 400, 28);
  _prebuildBar.frame = CGRectMake(CGRectGetMidX(safe) - barWidth / 2, middle - 6, barWidth, 4);
  _prebuildDetail.frame = CGRectMake(CGRectGetMidX(safe) - 200, middle + 10, 400, 40);
  _displayMode.frame = CGRectMake(displayX, top, 112, 44);
  _settingsButton.frame = CGRectMake(displayX - 52, top, 44, 44);
  _layoutButton.frame = CGRectMake(_editingLayout ? toolbarRight - 72 : displayX - 132, top, 72, 44);
  _resetButton.frame = CGRectMake(CGRectGetMinX(_layoutButton.frame) - 80, top, 72, 44);
  _move.frame = CGRectMake(left, bottom - stickSize, stickSize, stickSize);
  _aim.frame = CGRectMake(right - stickSize, bottom - stickSize, stickSize, stickSize);

  void (^place)(NSInteger, CGFloat, CGFloat, CGFloat, CGFloat) =
      ^(NSInteger action, CGFloat x, CGFloat y, CGFloat width, CGFloat height) {
        UIButton* b = self->_buttons[@(action)];
        b.frame = CGRectMake(x - width / 2, y - height / 2, width, height);
        b.layer.cornerRadius = height * 0.5;
      };
  const CGFloat buttonY = bottom - stickSize - step - key / 2 - gap;
  const CGFloat dpadX = left + step + key / 2;
  place(SDL_GAMEPAD_BUTTON_DPAD_UP, dpadX, buttonY - step, key, key);
  place(SDL_GAMEPAD_BUTTON_DPAD_DOWN, dpadX, buttonY + step, key, key);
  place(SDL_GAMEPAD_BUTTON_DPAD_LEFT, dpadX - step, buttonY, key, key);
  place(SDL_GAMEPAD_BUTTON_DPAD_RIGHT, dpadX + step, buttonY, key, key);

  const CGFloat actionX = right - step - key / 2;
  place(SDL_GAMEPAD_BUTTON_NORTH, actionX, buttonY - step, key, key);
  place(SDL_GAMEPAD_BUTTON_SOUTH, actionX, buttonY + step, key, key);
  place(SDL_GAMEPAD_BUTTON_WEST, actionX - step, buttonY, key, key);
  place(SDL_GAMEPAD_BUTTON_EAST, actionX + step, buttonY, key, key);
  place(SDL_GAMEPAD_BUTTON_LEFT_STICK, left + stickSize + gap + key / 2, bottom - key / 2, key, key);
  place(SDL_GAMEPAD_BUTTON_RIGHT_STICK, right - stickSize - gap - key / 2, bottom - key / 2, key, key);

  const CGFloat shoulderWidth = 54 * scale;
  const CGFloat shoulderOffset = step + key / 2 + gap + shoulderWidth / 2;
  const CGFloat shoulderRow = (key + 5) / 2;
  place(kLeftTrigger, dpadX + shoulderOffset, buttonY - shoulderRow, shoulderWidth, key);
  place(SDL_GAMEPAD_BUTTON_LEFT_SHOULDER, dpadX + shoulderOffset, buttonY + shoulderRow, shoulderWidth, key);
  place(kRightTrigger, actionX - shoulderOffset, buttonY - shoulderRow, shoulderWidth, key);
  place(SDL_GAMEPAD_BUTTON_RIGHT_SHOULDER, actionX - shoulderOffset, buttonY + shoulderRow, shoulderWidth, key);
  place(SDL_GAMEPAD_BUTTON_BACK, center - 35, bottom - 22, 62, 44);
  place(SDL_GAMEPAD_BUTTON_START, center + 35, bottom - 22, 62, 44);

  const CGRect area = [self controlLayoutArea];
  if (CGRectIsEmpty(area)) {
    return;
  }
  for (UIView* control in _controls.subviews) {
    NSArray<NSNumber*>* position = _savedPositions[[self layoutKey:control]];
    if (position.count != 2) {
      continue;
    }
    const auto x = position[0].doubleValue;
    const auto y = position[1].doubleValue;
    if (std::isfinite(x) && std::isfinite(y)) {
      const CGPoint center = CGPointMake(CGRectGetMinX(area) + x * CGRectGetWidth(area),
                                         CGRectGetMinY(area) + y * CGRectGetHeight(area));
      control.center = KeepControlInside(center, control.bounds.size, area);
    }
  }
}

- (CGRect)controlLayoutArea {
  return UIEdgeInsetsInsetRect(self.bounds,
      UIEdgeInsets{self.safeAreaInsets.top + 56, self.safeAreaInsets.left + 8,
                   self.safeAreaInsets.bottom + 8, self.safeAreaInsets.right + 8});
}

- (NSString*)layoutKey:(UIView*)control {
  return [NSString stringWithFormat:@"%ld", static_cast<long>(control.tag)];
}

- (void)setEditingLayout:(BOOL)editing {
  [self clearControls];
  SDL_UpdateJoysticks();
  _editingLayout = editing;
  _move.editingLayout = editing;
  _aim.editingLayout = editing;
  _layoutDrag.enabled = editing;
  _draggedControl = nil;
  for (UIView* control in _controls.subviews) {
    control.layer.borderWidth = editing ? 2 : 1;
  }
  [_layoutButton setTitle:editing ? @"Done" : @"Layout" forState:UIControlStateNormal];
  _resetButton.hidden = !editing;
  _displayMode.hidden = editing;
  _settingsButton.hidden = editing;
  [self setNeedsLayout];
}

- (void)toggleLayoutEditor {
  [self setEditingLayout:!_editingLayout];
}

- (void)resetLayout {
  [_savedPositions removeAllObjects];
  [NSUserDefaults.standardUserDefaults removeObjectForKey:kTouchLayoutPreference];
  [self setNeedsLayout];
}

- (void)dragControl:(UIPanGestureRecognizer*)drag {
  if (!_editingLayout) {
    return;
  }
  const CGRect area = [self controlLayoutArea];
  if (CGRectIsEmpty(area)) {
    return;
  }
  const auto state = drag.state;
  if (state == UIGestureRecognizerStateCancelled) {
    _draggedControl = nil;
    [self setNeedsLayout];
    return;
  }
  const CGPoint movement = [drag translationInView:_controls];
  if (state == UIGestureRecognizerStateBegan) {
    const CGPoint current = [drag locationInView:_controls];
    const CGPoint start = CGPointMake(current.x - movement.x, current.y - movement.y);
    for (UIView* control in _controls.subviews.reverseObjectEnumerator) {
      if (CGRectContainsPoint(control.frame, start)) {
        _draggedControl = control;
        [_controls bringSubviewToFront:control];
        break;
      }
    }
  }
  UIView* control = _draggedControl;
  if (!control) {
    return;
  }
  const CGPoint position = CGPointMake(control.center.x + movement.x, control.center.y + movement.y);
  control.center = KeepControlInside(position, control.bounds.size, area);
  [drag setTranslation:CGPointZero inView:_controls];
  if (state == UIGestureRecognizerStateEnded) {
    const double x = (control.center.x - CGRectGetMinX(area)) / CGRectGetWidth(area);
    const double y = (control.center.y - CGRectGetMinY(area)) / CGRectGetHeight(area);
    _savedPositions[[self layoutKey:control]] = @[@(x), @(y)];
    [NSUserDefaults.standardUserDefaults setObject:_savedPositions forKey:kTouchLayoutPreference];
    _draggedControl = nil;
  }
}

- (BOOL)setFillDisplay:(BOOL)fill {
  if (const auto setFill = MetalFunction<bool (*)(bool)>("RexMetalSetFillDisplay")) {
    return setFill(fill);
  }
  auto& settings = rex::GetSettingsRegistry();
  if (!settings.SetText(kLetterboxSetting, fill ? "false" : "true")) {
    return NO;
  }
  const auto setting = settings.Find(kLetterboxSetting);
  return setting && (*setting)->GetText() == (fill ? "false" : "true");
}

// Shown while the renderer rebuilds the recorded shaders and pipelines before the game's first
// draw (the first launch compiles them all; later launches load most from the device's archive).
- (BOOL)updatePrebuildScreen:(Clock::time_point)now {
  const auto progress = MetalFunction<bool (*)(uint64_t*, uint64_t*)>("RexMetalShaderPrebuildProgress");
  uint64_t done = 0, total = 0;
  if (!progress || !progress(&done, &total)) {
    _prebuildScreen.hidden = YES;
    return NO;
  }
  if (_prebuildScreen.hidden) {
    _prebuildStart = now;
    _prebuildScreen.hidden = NO;
    [self bringSubviewToFront:_prebuildScreen];
  }
  const double seconds = std::chrono::duration<double>(now - _prebuildStart).count();
  _prebuildBar.progress = total ? float(double(done) / double(total)) : 0;
  _prebuildDetail.text =
      total ? [NSString stringWithFormat:@"%llu of %llu · %.0f s\nOnly the first launch takes long",
                                         done, total, seconds]
            : [NSString stringWithFormat:@"Reading the shader store · %.0f s", seconds];
  return YES;
}

// Shown while the renderer compiles shaders, and a moment longer so that it does not flicker
// between bursts.
- (void)updateShaderBanner:(Clock::time_point)now {
  const auto backlog = MetalFunction<uint64_t (*)()>("RexMetalShaderBacklog");
  const uint64_t waiting = backlog ? backlog() : 0;
  if (waiting) {
    _lastShaderWork = now;
    _shaderBanner.text = [NSString stringWithFormat:@"Building shaders · %llu", waiting];
    _shaderBanner.hidden = NO;
  } else if (!_shaderBanner.hidden && now - _lastShaderWork > 700ms) {
    _shaderBanner.hidden = YES;
  }
}

- (void)updateDisplayMode {
  if (const auto getFill = MetalFunction<bool (*)()>("RexMetalGetFillDisplay")) {
    _displayMode.enabled = YES;
    _displayMode.selectedSegmentIndex = getFill() ? 1 : 0;
    return;
  }
  const auto setting = rex::GetSettingsRegistry().Find(kLetterboxSetting);
  _displayMode.enabled = setting.has_value();
  _displayMode.selectedSegmentIndex = setting && (*setting)->GetText() == "false" ? 1 : 0;
}

- (void)changeDisplayMode:(UISegmentedControl*)control {
  const BOOL fill = control.selectedSegmentIndex == 1;
  if ([self setFillDisplay:fill]) {
    [NSUserDefaults.standardUserDefaults setBool:fill forKey:kFillDisplayPreference];
  }
  [self updateDisplayMode];
}

- (void)moveStick:(int)axis to:(CGPoint)value {
  if (!_stick) {
    return;
  }
  SDL_SetJoystickVirtualAxis(_stick, axis, static_cast<Sint16>(value.x * SDL_JOYSTICK_AXIS_MAX));
  SDL_SetJoystickVirtualAxis(_stick, axis + 1, static_cast<Sint16>(value.y * SDL_JOYSTICK_AXIS_MAX));
}

- (void)setAction:(NSInteger)action pressed:(BOOL)pressed {
  if (!_stick) {
    return;
  }
  if (action == kLeftTrigger || action == kRightTrigger) {
    const auto axis = action == kLeftTrigger ? SDL_GAMEPAD_AXIS_LEFT_TRIGGER : SDL_GAMEPAD_AXIS_RIGHT_TRIGGER;
    SDL_SetJoystickVirtualAxis(_stick, axis, pressed ? SDL_JOYSTICK_AXIS_MAX : SDL_JOYSTICK_AXIS_MIN);
  } else {
    SDL_SetJoystickVirtualButton(_stick, static_cast<int>(action), pressed);
  }
}

- (void)pressed:(UIButton*)button {
  if (_editingLayout) {
    return;
  }
  button.backgroundColor = [UIColor colorWithWhite:0.44 alpha:0.72];
  [self setAction:button.tag pressed:YES];
}

- (void)released:(UIButton*)button {
  button.backgroundColor = [UIColor colorWithWhite:0.06 alpha:0.42];
  [self setAction:button.tag pressed:NO];
}

- (void)clearControls {
  [_move reset];
  [_aim reset];
  for (UIButton* button in _buttons.allValues) {
    [self released:button];
  }
}

- (void)connectTouchGamepad {
  SDL_VirtualJoystickDesc description;
  SDL_INIT_INTERFACE(&description);
  description.type = SDL_JOYSTICK_TYPE_GAMEPAD;
  description.naxes = SDL_GAMEPAD_AXIS_COUNT;
  description.nbuttons = SDL_GAMEPAD_BUTTON_COUNT;
  description.name = "The Incredible Hulk Touch Gamepad";
  _virtualID = SDL_AttachVirtualJoystick(&description);
  if (_virtualID) {
    _stick = SDL_OpenJoystick(_virtualID);
  }
  if (!_stick) {
    NSLog(@"Could not open the touch gamepad: %s", SDL_GetError());
    [self disconnectTouchGamepad];
    return;
  }
  [self clearControls];
  SDL_UpdateJoysticks();
  NSLog(@"The Incredible Hulk touch gamepad connected");
}

- (void)disconnectTouchGamepad {
  [self clearControls];
  if (_stick) {
    SDL_CloseJoystick(_stick);
    _stick = nullptr;
  }
  if (_virtualID) {
    SDL_DetachVirtualJoystick(_virtualID);
    _virtualID = 0;
  }
}

- (void)updateTouchGamepad {
  int count = 0;
  SDL_JoystickID* gamepads = SDL_GetGamepads(&count);
  if (!gamepads) {
    _controls.hidden = !_stick || _settingsPanel != nil;
    _layoutButton.hidden = !_stick;
    return;
  }
  bool physical = false;
  for (int i = 0; i < count; ++i) {
    if (!SDL_IsJoystickVirtual(gamepads[i])) {
      physical = true;
      break;
    }
  }
  SDL_free(gamepads);
  if (physical && _stick) {
    if (_editingLayout) {
      [self setEditingLayout:NO];
    }
    [self disconnectTouchGamepad];
  } else if (!physical && !_stick) {
    [self connectTouchGamepad];
  }
  _layoutButton.hidden = physical || !_stick;
  _controls.hidden = _layoutButton.hidden || _settingsPanel != nil;
}

- (void)refresh {
  const auto now = Clock::now();
  if (now - _lastGamepadCheck >= 100ms) {
    [self updateTouchGamepad];
    if ([self updatePrebuildScreen:now]) {
      _shaderBanner.hidden = YES;
    } else {
      [self updateShaderBanner:now];
    }
    _lastGamepadCheck = now;
  }
  if (now - _lastSample < 500ms) {
    return;
  }
  const double cpu = CpuSeconds();
  const auto metalBusy = MetalFunction<uint64_t (*)()>("RexMetalGpuBusyNanoseconds");
  const uint64_t gpu = metalBusy ? metalBusy() : ReXGpuBusyNanoseconds();
  const double seconds = std::chrono::duration<double>(now - _lastSample).count();
  NSProcessInfo* process = NSProcessInfo.processInfo;
  const auto cores = std::max<NSUInteger>(1, process.activeProcessorCount);
  const double cpuPercent = _lastCpu < 0 || cpu < _lastCpu ? -1 : (cpu - _lastCpu) * 100 / (seconds * cores);
  const double gpuPercent = _lastGpu == 0 || gpu < _lastGpu ? -1 : (gpu - _lastGpu) / (seconds * 1e7);
  const double memory = MemoryMiB();
  const auto frame = _graphics->GetFrameStats();
  NSString* ram = memory < 0 ? @"—" : [NSString stringWithFormat:@"%.2f GB", memory / 1024];
  _stats.text = [NSString stringWithFormat:@"FPS %5.1f\nCPU %@\nGPU %@\nRAM %@\nHEAT %@", frame.fps,
                  Percentage(cpuPercent), Percentage(gpuPercent), ram, ThermalLabel(process.thermalState)];
  _lastSample = now;
  _lastCpu = cpu;
  _lastGpu = gpu;
}

- (void)disconnect {
  [[NSNotificationCenter defaultCenter] removeObserver:self];
  [self disconnectTouchGamepad];
  [self removeFromSuperview];
}
@end
