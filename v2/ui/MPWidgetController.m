#import "MPWidgetController.h"
#import <QuartzCore/QuartzCore.h>

/* ========================================================================== */
/* MPWidgetPanel                                                               */
/* ========================================================================== */

@interface MPWidgetPanel : NSPanel
@end

@implementation MPWidgetPanel
- (BOOL)canBecomeKeyWindow { return YES; }
- (BOOL)canBecomeMainWindow { return NO; }
@end

/* ========================================================================== */
/* MPWidgetController                                                          */
/* ========================================================================== */

static const CGFloat kMPInitialHeight = 390.0;
static const CGFloat kMPMinHeight = 110.0;
static const CGFloat kMPMaxHeight = 820.0;
static const CGFloat kMPDefaultMargin = 18.0;
static const CGFloat kMPEdgeInset = 6.0;

@interface MPWidgetController ()
@property (nonatomic, readwrite) MPDashboardView *dashboardView;
@property (nonatomic, readwrite) BOOL isActuallyVisible;
@end

@implementation MPWidgetController {
    MPWidgetPanel *_panel;
    MPSettings *_settings;
    CGFloat _currentHeight;
    BOOL _isRestoringOrResizing;
    NSUInteger _resizeGeneration;

    /* Last applied settings, so change notifications are idempotent. */
    MPPlacementMode _appliedPlacement;
    BOOL _hasAppliedPlacement;
    BOOL _appliedWidgetVisible;
}

- (instancetype)initWithSettings:(MPSettings *)settings
           onToggleDesktopWidget:(void (^)(void))onToggleDesktopWidget
                          onQuit:(void (^)(void))onQuit {
    if ((self = [super init])) {
        _settings = settings;
        _currentHeight = kMPInitialHeight;

        NSRect initialRect = NSMakeRect(0, 0, MPDashboardWidgetWidth, kMPInitialHeight);
        _panel = [[MPWidgetPanel alloc] initWithContentRect:initialRect
                                                  styleMask:NSWindowStyleMaskBorderless | NSWindowStyleMaskNonactivatingPanel
                                                    backing:NSBackingStoreBuffered
                                                      defer:NO];
        _panel.opaque = NO;
        _panel.backgroundColor = [NSColor clearColor];
        _panel.hasShadow = YES;
        _panel.movableByWindowBackground = YES;
        _panel.hidesOnDeactivate = NO;
        _panel.animationBehavior = NSWindowAnimationBehaviorUtilityWindow;
        _panel.releasedWhenClosed = NO;

        MPDashboardView *dashboard = [[MPDashboardView alloc] initWithHostMode:MPDashboardHostModeDesktopWidget
                                                                      settings:settings];
        CGFloat initH = ceil(MAX(kMPMinHeight, MIN(dashboard.idealHeight, kMPMaxHeight)));
        if (initH >= kMPMinHeight) {
            _currentHeight = initH;
            initialRect.size.height = initH;
            [_panel setContentSize:initialRect.size];
        }
        dashboard.translatesAutoresizingMaskIntoConstraints = YES;
        dashboard.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
        dashboard.frame = NSMakeRect(0, 0, initialRect.size.width, initialRect.size.height);

        __weak MPWidgetController *weakSelf = self;
        dashboard.onHeightChange = ^(CGFloat newHeight) {
            [weakSelf updateHeightTo:newHeight animated:YES];
        };
        dashboard.onResetPosition = ^{
            [weakSelf resetToDefaultPositionAnimated:YES];
        };
        dashboard.onToggleDesktopWidget = onToggleDesktopWidget;
        dashboard.onQuit = onQuit;
        _dashboardView = dashboard;

        _panel.contentView = dashboard;
        _panel.delegate = self;

        [self applyPlacementMode:settings.placementMode];
        [self restoreOrPlaceDefault];
        _appliedWidgetVisible = settings.widgetVisible;

        NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
        [nc addObserver:self
               selector:@selector(handleScreenParametersChanged:)
                   name:NSApplicationDidChangeScreenParametersNotification
                 object:nil];
        [nc addObserver:self
               selector:@selector(handleOcclusionChanged:)
                   name:NSWindowDidChangeOcclusionStateNotification
                 object:_panel];
        [nc addObserver:self
               selector:@selector(handleSettingsChanged:)
                   name:MPSettingsDidChangeNotification
                 object:settings];
    }
    return self;
}

- (void)dealloc {
    [[NSNotificationCenter defaultCenter] removeObserver:self];
    _panel.delegate = nil;
}

#pragma mark - Visibility

- (void)showIfEnabled {
    [self setVisible:_settings.widgetVisible];
}

- (void)setVisible:(BOOL)visible {
    _appliedWidgetVisible = visible;
    if (visible) {
        [self applyPlacementMode:_settings.placementMode];
        [self ensureOnScreen];
        [_panel orderFrontRegardless];
    } else {
        [_panel orderOut:nil];
    }
    [self recomputeVisibility];
}

- (void)bringToAttention {
    _settings.widgetVisible = YES; /* may re-enter via notification; idempotent */
    _appliedWidgetVisible = YES;
    [self applyPlacementMode:_settings.placementMode];
    [self ensureOnScreen];
    [_panel orderFrontRegardless];
    [self recomputeVisibility];
}

- (void)recomputeVisibility {
    BOOL visible = _panel.isVisible && (_panel.occlusionState & NSWindowOcclusionStateVisible) != 0;
    if (visible == _isActuallyVisible) return;
    self.isActuallyVisible = visible;
    if (self.onVisibilityChange) self.onVisibilityChange(visible);
}

- (void)handleOcclusionChanged:(NSNotification *)note {
    [self recomputeVisibility];
}

#pragma mark - Settings

- (void)handleSettingsChanged:(NSNotification *)note {
    if (_settings.placementMode != _appliedPlacement || !_hasAppliedPlacement) {
        [self applyPlacementMode:_settings.placementMode];
    }
    if (_settings.widgetVisible != _appliedWidgetVisible) {
        [self setVisible:_settings.widgetVisible];
    }
}

- (void)applyPlacementMode:(MPPlacementMode)mode {
    _appliedPlacement = mode;
    _hasAppliedPlacement = YES;

    if (mode == MPPlacementModeDesktop) {
        /* Just above desktop icons (like native desktop widgets), below every app window. */
        _panel.level = (NSWindowLevel)CGWindowLevelForKey(kCGDesktopIconWindowLevelKey) + 1;
        _panel.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces |
                                    NSWindowCollectionBehaviorStationary |
                                    NSWindowCollectionBehaviorIgnoresCycle;
    } else {
        /* Floats above normal windows without stealing keyboard focus. */
        _panel.level = NSFloatingWindowLevel;
        _panel.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces |
                                    NSWindowCollectionBehaviorFullScreenAuxiliary |
                                    NSWindowCollectionBehaviorIgnoresCycle;
    }
    if (_settings.widgetVisible) {
        [_panel orderFrontRegardless];
    }
    [self recomputeVisibility];
}

#pragma mark - Geometry

/* Screen whose visible frame overlaps the rect the most (falls back to main). */
- (NSScreen *)bestScreenForRect:(NSRect)rect {
    NSScreen *best = nil;
    CGFloat bestArea = 0;
    for (NSScreen *screen in [NSScreen screens]) {
        NSRect inter = NSIntersectionRect(screen.visibleFrame, rect);
        CGFloat area = inter.size.width * inter.size.height;
        if (area > bestArea) {
            bestArea = area;
            best = screen;
        }
    }
    return best ?: (_panel.screen ?: ([NSScreen mainScreen] ?: [NSScreen screens].firstObject));
}

/* visibleFrame already excludes the menu bar and a Dock on any edge (incl. right). */
- (NSRect)clampedFrame:(NSRect)frame toScreen:(NSScreen *)screen {
    if (!screen) return frame;
    NSRect v = screen.visibleFrame;
    CGFloat maxX = NSMaxX(v) - frame.size.width - kMPEdgeInset;
    CGFloat maxY = NSMaxY(v) - frame.size.height - kMPEdgeInset;
    CGFloat minX = NSMinX(v) + kMPEdgeInset;
    CGFloat minY = NSMinY(v) + kMPEdgeInset;
    frame.origin.x = maxX < minX ? minX : MIN(MAX(frame.origin.x, minX), maxX);
    /* Prefer keeping the top edge on-screen when the widget is taller than the screen. */
    frame.origin.y = maxY < minY ? maxY : MIN(MAX(frame.origin.y, minY), maxY);
    return frame;
}

- (void)updateHeightTo:(CGFloat)newHeight animated:(BOOL)animated {
    CGFloat clamped = ceil(MAX(kMPMinHeight, MIN(newHeight, kMPMaxHeight)));
    if (fabs(clamped - _currentHeight) <= 1.0) return;

    NSRect old = _panel.frame;
    CGFloat topY = NSMaxY(old); /* anchor: top edge stays put */
    CGFloat newY = topY - clamped;

    NSScreen *screen = [self bestScreenForRect:old];
    if (screen) {
        NSRect v = screen.visibleFrame;
        if (newY < NSMinY(v) + 8) newY = NSMinY(v) + 8;
    }

    NSRect target = NSMakeRect(old.origin.x, newY, MPDashboardWidgetWidth, clamped);
    _currentHeight = clamped;
    _isRestoringOrResizing = YES;
    NSUInteger generation = ++_resizeGeneration;

    BOOL shouldAnimate = animated && _isActuallyVisible;
    if (shouldAnimate) {
        __weak MPWidgetController *weakSelf = self;
        MPWidgetPanel *panel = _panel;
        [NSAnimationContext runAnimationGroup:^(NSAnimationContext *ctx) {
            ctx.duration = 0.16;
            ctx.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseOut];
            [panel.animator setFrame:target display:YES];
        } completionHandler:^{
            [weakSelf finishResizeGeneration:generation];
        }];
    } else {
        [_panel setFrame:target display:YES];
        [self finishResizeGeneration:generation];
    }
}

- (void)finishResizeGeneration:(NSUInteger)generation {
    if (generation != _resizeGeneration) return; /* a newer resize is in flight */
    _isRestoringOrResizing = NO;
    [self saveCurrentPosition];
}

- (void)resetToDefaultPositionAnimated:(BOOL)animate {
    NSScreen *screen = [NSScreen mainScreen] ?: [NSScreen screens].firstObject;
    if (!screen) return;
    NSRect v = screen.visibleFrame;
    CGFloat x = NSMaxX(v) - MPDashboardWidgetWidth - kMPDefaultMargin;
    CGFloat topY = NSMaxY(v) - kMPDefaultMargin;
    NSRect target = NSMakeRect(x, topY - _currentHeight, MPDashboardWidgetWidth, _currentHeight);
    target = [self clampedFrame:target toScreen:screen];

    _isRestoringOrResizing = YES;
    [_panel setFrame:target display:YES animate:(animate && _isActuallyVisible)];
    _isRestoringOrResizing = NO;
    [self saveCurrentPosition];
}

- (void)restoreOrPlaceDefault {
    if ([_settings hasSavedPosition]) {
        CGFloat x = [_settings savedPosX];
        CGFloat topY = [_settings savedPosTopY];
        _isRestoringOrResizing = YES;
        [_panel setFrame:NSMakeRect(x, topY - _currentHeight, MPDashboardWidgetWidth, _currentHeight) display:NO];
        _isRestoringOrResizing = NO;
        [self ensureOnScreen];
    } else {
        [self resetToDefaultPositionAnimated:NO];
    }
}

- (void)ensureOnScreen {
    NSArray<NSScreen *> *screens = [NSScreen screens];
    if (screens.count == 0) return;

    NSRect frame = _panel.frame;
    NSRect probe = NSInsetRect(frame, 24, 24);
    BOOL intersectsAny = NO;
    for (NSScreen *s in screens) {
        if (NSIntersectsRect(s.visibleFrame, probe)) { intersectsAny = YES; break; }
    }
    if (!intersectsAny) {
        [self resetToDefaultPositionAnimated:NO];
        return;
    }

    NSRect clamped = [self clampedFrame:frame toScreen:[self bestScreenForRect:frame]];
    if (fabs(clamped.origin.x - frame.origin.x) > 1 || fabs(clamped.origin.y - frame.origin.y) > 1) {
        _isRestoringOrResizing = YES;
        [_panel setFrameOrigin:clamped.origin];
        _isRestoringOrResizing = NO;
        [self saveCurrentPosition];
    }
}

- (void)saveCurrentPosition {
    NSRect f = _panel.frame;
    [_settings savePositionX:f.origin.x topY:NSMaxY(f)];
}

#pragma mark - NSWindowDelegate & notifications

- (void)windowDidMove:(NSNotification *)notification {
    if (_isRestoringOrResizing) return;
    [self saveCurrentPosition];
}

- (void)handleScreenParametersChanged:(NSNotification *)note {
    [self ensureOnScreen];
    [self recomputeVisibility];
}

@end
