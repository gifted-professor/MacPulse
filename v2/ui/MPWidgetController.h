#import <AppKit/AppKit.h>
#import "MPDashboardView.h"
#import "MPSettings.h"

NS_ASSUME_NONNULL_BEGIN

@interface MPWidgetController : NSObject <NSWindowDelegate>

@property (nonatomic, readonly) MPDashboardView *dashboardView;
@property (nonatomic, readonly) BOOL isActuallyVisible;
@property (nonatomic, copy, nullable) void (^onVisibilityChange)(BOOL actuallyVisible);

- (instancetype)initWithSettings:(MPSettings *)settings
           onToggleDesktopWidget:(void (^)(void))onToggleDesktopWidget
                          onQuit:(void (^)(void))onQuit;

- (void)showIfEnabled;
- (void)setVisible:(BOOL)visible;
- (void)bringToAttention;
- (void)applyPlacementMode:(MPPlacementMode)mode;
- (void)resetToDefaultPositionAnimated:(BOOL)animate;
- (void)updateHeightTo:(CGFloat)newHeight animated:(BOOL)animated;

@end

NS_ASSUME_NONNULL_END
