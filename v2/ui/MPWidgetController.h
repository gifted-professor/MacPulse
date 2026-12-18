#import <AppKit/AppKit.h>
#import "MPDashboardView.h"
#import "MPSettings.h"

NS_ASSUME_NONNULL_BEGIN

@interface MPWidgetController : NSObject <NSWindowDelegate>

/* Access never creates an AppKit object. Bind the hook before showIfEnabled. */
@property (nonatomic, readonly, nullable) MPDashboardView *dashboardView;
@property (nonatomic, copy, nullable) void (^onDashboardCreated)(MPDashboardView *dashboard);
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
- (void)flushPendingPosition;

@end

NS_ASSUME_NONNULL_END
