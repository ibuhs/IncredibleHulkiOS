#pragma once

#import <UIKit/UIKit.h>

#include <string>
#include <vector>

void AppendGraphicsPreferences(std::vector<std::string>& arguments);
UIView* CreateGameSettingsPanel(BOOL showHUD, void (^setHUDVisible)(BOOL), void (^close)(void));
