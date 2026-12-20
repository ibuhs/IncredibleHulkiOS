#pragma once

#import <UIKit/UIKit.h>

#include <string>
#include <utility>
#include <vector>

// Some settings are read only when the game starts. When the settings panel closes with one of
// them changed, the player is told which, and how to apply it.
namespace restart_notice {

// Name and value of every setting that needs a restart, in the panel's order.
using Settings = std::vector<std::pair<std::string, std::string>>;

// What the running game was started with: nothing changes these settings but the panel, so it is
// what the panel found when it opened for the first time.
inline const Settings& Running(const Settings& current) {
  static const Settings running = current;
  return running;
}

// Call when the panel opens.
inline void Opened(const Settings& current) { Running(current); }

// Call once the panel has closed. The same changes are announced once; a setting that was put back
// is not announced at all.
inline void Closed(UIWindow* window, const Settings& current) {
  static Settings announced;
  const Settings& running = Running(current);
  Settings changed;
  NSMutableString* names = [NSMutableString string];
  for (size_t i = 0; i < current.size() && i < running.size(); ++i) {
    if (current[i] != running[i]) {
      changed.push_back(current[i]);
      [names appendFormat:@"\n%s", current[i].first.c_str()];
    }
  }
  const bool news = changed != announced;
  announced = changed;
  UIViewController* presenter = window.rootViewController;
  while (presenter.presentedViewController) {
    presenter = presenter.presentedViewController;
  }
  if (changed.empty() || !news || !presenter) {
    return;
  }
  NSString* message = [NSString stringWithFormat:
      @"These changes apply the next time the game starts:\n%@\n\nSave your game, swipe it away in the "
      @"app switcher, then open it again. Only minimizing it is not enough.", names];
  UIAlertController* alert = [UIAlertController alertControllerWithTitle:@"Restart the Game to Apply"
                                                                 message:message
                                                          preferredStyle:UIAlertControllerStyleAlert];
  alert.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;  // as the panel
  [alert addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
  [presenter presentViewController:alert animated:YES completion:nil];
}

}  // namespace restart_notice
