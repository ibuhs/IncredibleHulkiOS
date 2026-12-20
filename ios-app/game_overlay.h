#pragma once

#import <UIKit/UIKit.h>

namespace rex::gpu {
class IGraphicsSystem;
}

@interface GameOverlay : UIView
- (instancetype)initWithGraphics:(rex::gpu::IGraphicsSystem&)graphics;
- (void)refresh;
- (void)disconnect;
@end
