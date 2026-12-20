// Scripted gamepad for the macOS test build.
//
// Key presses posted to the window need it focused, and other programs (or other test sessions)
// can take the focus between a check and a press. When the environment variable HULK_INPUT
// names a file, this attaches a virtual SDL gamepad instead and plays the file: every 50 ms it
// takes the file's lines and deletes it. One command per line:
//
//   <control> <seconds>     hold a control, then release it (seconds default to 0.08)
//   hold <control>          press a control and keep it pressed while later lines run
//   release <control>       let go of a held control
//   wait <seconds>          do nothing
//   circle <turns> <seconds per turn> [cw|ccw]  turn the right stick smoothly, from the top
//   gesture <x,y,seconds> ...  move the right stick through these positions (-1 to 1, y up) with
//                           no return to the centre in between, e.g. down then up: 0,-1,0.2 0,1,0.1
//   counter <seconds>       hold lb (dodge) and keep tapping x (counter)
//   pause <seconds>         stop the renderer, as the iOS app does in the background
//   shot <file>             write the game's current picture as a PNG
//   cmd <text>              run an engine command (test_commands.cpp)
//
// Controls: a b x y lb rb lt rt back start up down left right (D-pad), l3 r3,
// stick-up stick-down stick-left stick-right (left stick), look-up look-down look-left look-right
// (right stick). Join controls with '+' to hold them together, e.g. "stick-left+rt 2".
// "hold rt" keeps the throttle down while later lines steer. A stick or trigger takes a deflection
// from 0 to 1 after '*', e.g. "look-right*0.4 0.1", for aiming more finely than one full-speed frame.

#include <SDL3/SDL.h>
#include <dlfcn.h>

#include <chrono>
#include <cstdio>
#include <cmath>
#include <cstdlib>
#include <fstream>
#include <sstream>
#include <string>
#include <thread>
#include <utility>
#include <vector>

void RunEngineCommand(const std::string& text);  // test_commands.cpp

namespace {

struct Control {
  const char* name;
  int button;  // SDL_GamepadButton, or -1
  int axis;    // SDL_GamepadAxis, or -1
  int value;   // axis value while held
};

constexpr Control kControls[] = {
    {"a", SDL_GAMEPAD_BUTTON_SOUTH, -1, 0},
    {"b", SDL_GAMEPAD_BUTTON_EAST, -1, 0},
    {"x", SDL_GAMEPAD_BUTTON_WEST, -1, 0},
    {"y", SDL_GAMEPAD_BUTTON_NORTH, -1, 0},
    {"lb", SDL_GAMEPAD_BUTTON_LEFT_SHOULDER, -1, 0},
    {"rb", SDL_GAMEPAD_BUTTON_RIGHT_SHOULDER, -1, 0},
    {"l3", SDL_GAMEPAD_BUTTON_LEFT_STICK, -1, 0},
    {"r3", SDL_GAMEPAD_BUTTON_RIGHT_STICK, -1, 0},
    {"back", SDL_GAMEPAD_BUTTON_BACK, -1, 0},
    {"start", SDL_GAMEPAD_BUTTON_START, -1, 0},
    {"up", SDL_GAMEPAD_BUTTON_DPAD_UP, -1, 0},
    {"down", SDL_GAMEPAD_BUTTON_DPAD_DOWN, -1, 0},
    {"left", SDL_GAMEPAD_BUTTON_DPAD_LEFT, -1, 0},
    {"right", SDL_GAMEPAD_BUTTON_DPAD_RIGHT, -1, 0},
    {"lt", -1, SDL_GAMEPAD_AXIS_LEFT_TRIGGER, SDL_JOYSTICK_AXIS_MAX},
    {"rt", -1, SDL_GAMEPAD_AXIS_RIGHT_TRIGGER, SDL_JOYSTICK_AXIS_MAX},
    {"stick-up", -1, SDL_GAMEPAD_AXIS_LEFTY, SDL_JOYSTICK_AXIS_MIN},
    {"stick-down", -1, SDL_GAMEPAD_AXIS_LEFTY, SDL_JOYSTICK_AXIS_MAX},
    {"stick-left", -1, SDL_GAMEPAD_AXIS_LEFTX, SDL_JOYSTICK_AXIS_MIN},
    {"stick-right", -1, SDL_GAMEPAD_AXIS_LEFTX, SDL_JOYSTICK_AXIS_MAX},
    {"look-up", -1, SDL_GAMEPAD_AXIS_RIGHTY, SDL_JOYSTICK_AXIS_MIN},
    {"look-down", -1, SDL_GAMEPAD_AXIS_RIGHTY, SDL_JOYSTICK_AXIS_MAX},
    {"look-left", -1, SDL_GAMEPAD_AXIS_RIGHTX, SDL_JOYSTICK_AXIS_MIN},
    {"look-right", -1, SDL_GAMEPAD_AXIS_RIGHTX, SDL_JOYSTICK_AXIS_MAX},
};

const Control* FindControl(const std::string& name) {
  for (const Control& candidate : kControls) {
    if (name == candidate.name) {
      return &candidate;
    }
  }
  std::fprintf(stderr, "input script: unknown control '%s'\n", name.c_str());
  return nullptr;
}

void Set(SDL_Joystick* pad, const Control& control, bool down, double scale = 1.0) {
  if (control.button >= 0) {
    SDL_SetJoystickVirtualButton(pad, control.button, down);
  } else {
    // Sticks rest at 0, triggers at the axis minimum: 0 is a trigger held half way.
    const bool trigger = control.axis == SDL_GAMEPAD_AXIS_LEFT_TRIGGER ||
                         control.axis == SDL_GAMEPAD_AXIS_RIGHT_TRIGGER;
    const double rest = trigger ? SDL_JOYSTICK_AXIS_MIN : 0;
    const double value = down ? rest + (control.value - rest) * scale : rest;
    SDL_SetJoystickVirtualAxis(pad, control.axis, static_cast<Sint16>(value));
  }
}

void Sleep(double seconds) {
  std::this_thread::sleep_for(std::chrono::duration<double>(seconds));
}

// Asks the Metal driver, which the runtime loads by name, for the picture. It appears under its
// final name once it is complete.
void SavePicture(const std::string& path) {
  static const auto save = reinterpret_cast<bool (*)(const char*)>([] {
    void* driver = dlopen("@rpath/librexgpu-xenos-metal.dylib", RTLD_NOLOAD | RTLD_LAZY);
    return driver ? dlsym(driver, "RexMetalSaveGuestPicture") : nullptr;
  }());
  const std::string partial = path + ".part";
  if (!save || !save(partial.c_str()) || std::rename(partial.c_str(), path.c_str()) != 0) {
    std::fprintf(stderr, "input script: no picture for %s\n", path.c_str());
  }
}

// Turns the right stick from the top without letting it return to the centre between steps.
void Circle(SDL_Joystick* pad, double turns, double period, bool counterclockwise) {
  constexpr double kStep = 0.015;
  const int steps = static_cast<int>(turns * period / kStep);
  const Control* right = FindControl("look-right");
  const Control* left = FindControl("look-left");
  const Control* up = FindControl("look-up");
  const Control* down = FindControl("look-down");
  for (int i = 0; i <= steps; ++i) {
    const double angle = 2 * 3.14159265358979 * i * kStep / period * (counterclockwise ? -1 : 1);
    const double x = std::sin(angle), y = std::cos(angle);
    Set(pad, x >= 0 ? *right : *left, true, std::fabs(x));
    Set(pad, y >= 0 ? *up : *down, true, std::fabs(y));
    Sleep(kStep);
  }
  Set(pad, *right, false);
  Set(pad, *up, false);
  Sleep(0.05);
}

void Gesture(SDL_Joystick* pad, std::istringstream& points) {
  std::string point;
  while (points >> point) {
    double x = 0, y = 0, seconds = 0.1;
    if (std::sscanf(point.c_str(), "%lf,%lf,%lf", &x, &y, &seconds) < 2) {
      std::fprintf(stderr, "input script: bad gesture point '%s'\n", point.c_str());
      break;
    }
    Set(pad, *FindControl(x >= 0 ? "look-right" : "look-left"), true, std::fabs(x));
    Set(pad, *FindControl(y >= 0 ? "look-up" : "look-down"), true, std::fabs(y));
    Sleep(seconds);
  }
  Set(pad, *FindControl("look-right"), false);
  Set(pad, *FindControl("look-up"), false);
  Sleep(0.05);
}

void Counter(SDL_Joystick* pad, double seconds) {
  const auto end = std::chrono::steady_clock::now() + std::chrono::duration<double>(seconds);
  Set(pad, *FindControl("lb"), true);
  while (std::chrono::steady_clock::now() < end) {
    Sleep(0.25);
    Set(pad, *FindControl("x"), true);
    Sleep(0.1);
    Set(pad, *FindControl("x"), false);
  }
  Set(pad, *FindControl("lb"), false);
  Sleep(0.05);
}

// Stops all GPU work for a while, as the iOS app does when it leaves the foreground.
void PauseRenderer(double seconds) {
  static const auto set_paused = reinterpret_cast<bool (*)(bool, uint32_t)>([] {
    void* driver = dlopen("@rpath/librexgpu-xenos-metal.dylib", RTLD_NOLOAD | RTLD_LAZY);
    return driver ? dlsym(driver, "RexMetalSetPaused") : nullptr;
  }());
  if (!set_paused) {
    std::fprintf(stderr, "input script: the driver cannot pause\n");
    return;
  }
  const bool idle = set_paused(true, 3000);
  std::fprintf(stderr, "input script: paused, GPU %s\n", idle ? "idle" : "NOT idle");
  Sleep(seconds);
  set_paused(false, 0);
}

void Play(SDL_Joystick* pad, const std::string& script) {
  std::istringstream lines(script);
  std::string line;
  while (std::getline(lines, line)) {
    std::istringstream words(line);
    std::string name;
    if (!(words >> name)) {
      continue;
    }
    if (name == "hold" || name == "release") {
      std::string which;
      words >> which;
      if (const Control* control = FindControl(which)) {
        Set(pad, *control, name == "hold");
      }
      continue;
    }
    if (name == "shot") {
      std::string path;
      std::getline(words >> std::ws, path);
      SavePicture(path);
      continue;
    }
    if (name == "cmd") {
      std::string text;
      std::getline(words >> std::ws, text);
      RunEngineCommand(text);
      continue;
    }
    if (name == "gesture") {
      Gesture(pad, words);
      continue;
    }
    if (name == "circle") {
      double turns = 1, period = 0.8;
      std::string direction;
      words >> turns >> period >> direction;
      Circle(pad, turns, period, direction == "ccw");
      continue;
    }
    if (name == "pause") {
      double seconds = 5;
      words >> seconds;
      PauseRenderer(seconds);
      continue;
    }
    double seconds = 0.08;
    words >> seconds;
    if (name == "counter") {
      Counter(pad, seconds);
      continue;
    }
    if (name == "wait") {
      Sleep(seconds);
      continue;
    }
    std::vector<std::pair<const Control*, double>> held;
    std::istringstream parts(name);
    std::string part;
    while (std::getline(parts, part, '+')) {
      const size_t star = part.find('*');
      const double scale = star == std::string::npos ? 1.0 : std::atof(part.c_str() + star + 1);
      if (const Control* control = FindControl(part.substr(0, star))) {
        held.emplace_back(control, scale);
      }
    }
    for (const auto& [control, scale] : held) {
      Set(pad, *control, true, scale);
    }
    Sleep(seconds);
    for (const auto& [control, scale] : held) {
      Set(pad, *control, false);
    }
    Sleep(0.05);
  }
}

}  // namespace

void StartInputScript() {
  const char* file = std::getenv("HULK_INPUT");
  if (!file || !*file) {
    return;
  }
  SDL_SetHint(SDL_HINT_JOYSTICK_ALLOW_BACKGROUND_EVENTS, "1");
  SDL_VirtualJoystickDesc description;
  SDL_INIT_INTERFACE(&description);
  description.type = SDL_JOYSTICK_TYPE_GAMEPAD;
  description.naxes = SDL_GAMEPAD_AXIS_COUNT;
  description.nbuttons = SDL_GAMEPAD_BUTTON_COUNT;
  description.name = "The Incredible Hulk Script Gamepad";
  const SDL_JoystickID id = SDL_AttachVirtualJoystick(&description);
  SDL_Joystick* pad = id ? SDL_OpenJoystick(id) : nullptr;
  if (!pad) {
    std::fprintf(stderr, "input script: no virtual gamepad: %s\n", SDL_GetError());
    return;
  }
  std::fprintf(stderr, "input script: reading %s\n", file);
  std::thread([pad, path = std::string(file)] {
    for (;;) {
      std::ifstream in(path);
      if (in) {
        std::stringstream text;
        text << in.rdbuf();
        in.close();
        std::remove(path.c_str());
        Play(pad, text.str());
      }
      Sleep(0.05);
    }
  }).detach();
}
