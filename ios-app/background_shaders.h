#pragma once

#import <UIKit/UIKit.h>

namespace background_shaders {
inline NSString* const kKey = @"Metal.BackgroundShaderCompilation";

inline bool Enabled(bool defaultValue) {
  NSUserDefaults* defaults = NSUserDefaults.standardUserDefaults;
  return [defaults objectForKey:kKey] ? [defaults boolForKey:kKey] : defaultValue;
}

inline UISwitch* Control(bool defaultValue) {
  UISwitch* toggle = [UISwitch new];
  toggle.on = Enabled(defaultValue);
  [toggle addAction:[UIAction actionWithHandler:^(UIAction* action) {
    [NSUserDefaults.standardUserDefaults setBool:((UISwitch*)action.sender).isOn forKey:kKey];
  }] forControlEvents:UIControlEventValueChanged];
  return toggle;
}

inline UILabel* Help() {
  UILabel* label = [UILabel new];
  label.text = @"Applies after you fully close and reopen the game. Can reduce pauses in new areas. Some effects may briefly appear late or look wrong.";
  label.font = [UIFont preferredFontForTextStyle:UIFontTextStyleFootnote];
  label.textColor = UIColor.secondaryLabelColor;
  label.numberOfLines = 0;
  return label;
}
}  // namespace background_shaders
