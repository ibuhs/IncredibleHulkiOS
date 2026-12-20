// A Settings row for the shaders this device has recorded: Share sends a copy of the store through
// the iOS share sheet, so the developer can merge it into the store shipped with the app (see
// tools/merge_shader_store.py); Import adds a store someone else exported, at the next launch.
// Game-independent.

#pragma once

#import <UIKit/UIKit.h>

UIView* CreateShaderStoreRow(void);
