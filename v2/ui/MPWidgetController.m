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
static const NSTimeInterval kMPHiddenLifetime = 5.0;
static const NSTimeInterval kMPPositionDelay = 0.250;
static const CGFloat kMPDefaultMargin = 18.0;
static const CGFloat kMPEdgeInset = 6.0;

@interface MPWidgetController ()
@property (nonatomic, readwrite, nullable) MPDashboardView *dashboardView;
@property (nonatomic, readwrite) BOOL isActuallyVisible;
@end

@implementation MPWidgetController {
    MPWidgetPanel *_panel;
    MPSettings *_settings;
    CGFloat _currentHeight;
    NSInteger _resizeGuardDepth;
    NSUInteger _resizeGeneration;
    NSUInteger _panelGeneration;
    void (^_toggleWidget)(void);
    void (^_quit)(void);
    NSTimer *_hiddenTimer;
    NSTimer *_positionTimer;
    BOOL _resetOnNextShow;
    CGFloat _anchorTopY;        /* where the user wants the top edge, saved as is */
    CGFloat _placedTopY;        /* where the last resize put it */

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
        _toggleWidget = [onToggleDesktopWidget copy];
        _quit = [onQuit copy];
        NSNotificationCenter *nc = NSNotificationCenter.defaultCenter;
        [nc addObserver:self selector:@selector(handleScreenParametersChanged:)
                   name:NSApplicationDidChangeScreenParametersNotification object:nil];
        [nc addObserver:self selector:@selector(handleSettingsChanged:)
                   name:MPSettingsDidChangeNotification object:settings];
    }
    return self;
}

- (void)dealloc {
    [self flushPendingPosition];
    [_hiddenTimer invalidate];
    [NSNotificationCenter.defaultCenter removeObserver:self];
    _panel.delegate = nil;
}

#pragma mark - Visibility

- (void)createPanel {
    ++_panelGeneration;
    _resizeGuardDepth = 0;
    NSRect frame = NSMakeRect(0, 0, MPDashboardWidgetWidth, kMPInitialHeight);
    _panel = [[MPWidgetPanel alloc] initWithContentRect:frame
                                              styleMask:NSWindowStyleMaskBorderless | NSWindowStyleMaskNonactivatingPanel
                                                backing:NSBackingStoreBuffered
                                                  defer:YES];
    _panel.opaque = NO;
    _panel.backgroundColor = NSColor.clearColor;
    _panel.hasShadow = YES;
    _panel.movableByWindowBackground = YES;
    _panel.hidesOnDeactivate = NO;
    _panel.animationBehavior = NSWindowAnimationBehaviorUtilityWindow;
    _panel.releasedWhenClosed = NO;

    MPDashboardView *dashboard = [[MPDashboardView alloc] initWithHostMode:MPDashboardHostModeDesktopWidget
                                                                  settings:_settings];
    _dashboardView = dashboard;
    __weak MPWidgetController *weakSelf = self;
    dashboard.onResetPosition = ^{ [weakSelf resetToDefaultPositionAnimated:YES]; };
    dashboard.onToggleDesktopWidget = _toggleWidget;
    dashboard.onQuit = _quit;
    /* Rehydrate while hidden. Compute the initial frame from the restored
       content before installing the delegate, so no saved position is lost. */
    if (_onDashboardCreated) _onDashboardCreated(dashboard);
    _currentHeight = dashboard.idealHeight;
    frame.size.height = _currentHeight;
    [_panel setContentSize:frame.size];
    dashboard.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    dashboard.frame = frame;
    _panel.contentView = dashboard;
    if (_resetOnNextShow) {
        _resetOnNextShow = NO;
        [self resetToDefaultPositionAnimated:NO];
    } else {
        [self restoreOrPlaceDefault];
    }
    dashboard.onHeightChange = ^(CGFloat newHeight) {
        [weakSelf updateHeightTo:newHeight animated:YES];
    };
    _panel.delegate = self;
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(handleOcclusionChanged:)
                                             name:NSWindowDidChangeOcclusionStateNotification object:_panel];
    [dashboard fitToScreen:[self bestScreenForRect:_panel.frame]];
    [self updateHeightTo:dashboard.idealHeight animated:NO];
}

- (void)discardHiddenPanel {
    if (!_panel || _settings.widgetVisible) return;
    [self flushPendingPosition];
    [NSNotificationCenter.defaultCenter removeObserver:self
        name:NSWindowDidChangeOcclusionStateNotification object:_panel];
    _panel.delegate = nil;
    ++_panelGeneration;
    ++_resizeGeneration;
    _resizeGuardDepth = 0;
    _hasAppliedPlacement = NO;
    _dashboardView.onHeightChange = nil;
    _panel.contentView = nil;
    _dashboardView = nil;
    [_panel close];
    _panel = nil;
}

- (void)showIfEnabled {
    [self setVisible:_settings.widgetVisible];
}

- (void)setVisible:(BOOL)visible {
    _appliedWidgetVisible = visible;
    if (visible) {
        [_hiddenTimer invalidate];
        _hiddenTimer = nil;
        if (!_panel) [self createPanel];
        [self ensureOnScreen];
        [self applyPlacementMode:_settings.placementMode];
    } else if (_panel) {
        [self flushPendingPosition];
        [_panel orderOut:nil];
        /* Occlusion never starts a timer. A quick reveal cancels it. */
        if (!_settings.widgetVisible && !_hiddenTimer) {
            __weak MPWidgetController *weakSelf = self;
            _hiddenTimer = [NSTimer timerWithTimeInterval:kMPHiddenLifetime repeats:NO block:^(NSTimer *timer) {
                MPWidgetController *s = weakSelf;
                if (!s || s->_hiddenTimer != timer) return;
                s->_hiddenTimer = nil;
                [s discardHiddenPanel];
            }];
            [NSRunLoop.mainRunLoop addTimer:_hiddenTimer forMode:NSRunLoopCommonModes];
        }
    }
    [self recomputeVisibility];
}

- (void)bringToAttention {
    if (!_settings.widgetVisible) _settings.widgetVisible = YES;
    else [self setVisible:YES];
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
    if (_panel && (_settings.placementMode != _appliedPlacement || !_hasAppliedPlacement)) {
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
    if (_settings.widgetVisible) [self orderPanelFront];
    [self recomputeVisibility];
}

- (void)orderPanelFront {
    [_panel orderFrontRegardless];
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
    if (!_panel) return;
    CGFloat clamped = ceil(MAX(kMPMinHeight, newHeight));
    if (clamped == _currentHeight) return;

    NSRect old = _panel.frame;
    /* The anchor stays put. A tall drawer near the bottom of the screen pushes the
     * window up, and it returns to the anchor once there is room again. */
    CGFloat newY = _anchorTopY - clamped;

    NSScreen *screen = [self bestScreenForRect:old];
    if (screen) {
        NSRect v = screen.visibleFrame;
        if (newY < NSMinY(v) + 8) newY = NSMinY(v) + 8;
    }

    NSRect target = NSMakeRect(old.origin.x, newY, MPDashboardWidgetWidth, clamped);
    target = [self clampedFrame:target toScreen:screen];
    _currentHeight = clamped;
    _placedTopY = NSMaxY(target);
    ++_resizeGuardDepth;
    NSUInteger generation = ++_resizeGeneration;
    NSUInteger panelGen = _panelGeneration;

    BOOL shouldAnimate = animated && _isActuallyVisible && !MPDashboardView.reduceMotion();
    if (shouldAnimate) {
        __weak MPWidgetController *weakSelf = self;
        MPWidgetPanel *panel = _panel;
        [NSAnimationContext runAnimationGroup:^(NSAnimationContext *ctx) {
            ctx.duration = 0.16;
            ctx.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseOut];
            [panel.animator setFrame:target display:YES];
        } completionHandler:^{
            [weakSelf finishResizeGeneration:generation panelGeneration:panelGen];
        }];
    } else {
        [_panel setFrame:target display:YES];
        [self finishResizeGeneration:generation panelGeneration:panelGen];
    }
}

- (void)finishResizeGeneration:(NSUInteger)generation panelGeneration:(NSUInteger)panelGen {
    if (panelGen != _panelGeneration) return; /* panel was discarded */
    if (_resizeGuardDepth > 0) --_resizeGuardDepth;
    if (generation != _resizeGeneration) return; /* a newer resize is in flight */
    /* Dragged during the animation, when windowDidMove: is not listened to. */
    if (fabs(NSMaxY(_panel.frame) - _placedTopY) > 1) _anchorTopY = NSMaxY(_panel.frame);
    [self saveCurrentPosition];
}

- (void)resetToDefaultPositionAnimated:(BOOL)animate {
    if (!_panel) { _resetOnNextShow = YES; return; }
    NSScreen *screen = [NSScreen mainScreen] ?: [NSScreen screens].firstObject;
    if (!screen) return;
    NSRect v = screen.visibleFrame;
    CGFloat x = NSMaxX(v) - MPDashboardWidgetWidth - kMPDefaultMargin;
    CGFloat topY = NSMaxY(v) - kMPDefaultMargin;
    NSRect target = NSMakeRect(x, topY - _currentHeight, MPDashboardWidgetWidth, _currentHeight);
    target = [self clampedFrame:target toScreen:screen];

    ++_resizeGuardDepth;
    [_panel setFrame:target display:YES animate:(animate && _isActuallyVisible && !MPDashboardView.reduceMotion())];
    if (_resizeGuardDepth > 0) --_resizeGuardDepth;
    _anchorTopY = _placedTopY = NSMaxY(target);
    [self saveCurrentPosition];
}

- (void)restoreOrPlaceDefault {
    if ([_settings hasSavedPosition]) {
        CGFloat x = [_settings savedPosX];
        CGFloat topY = [_settings savedPosTopY];
        _anchorTopY = topY;
        ++_resizeGuardDepth;
        [_panel setFrame:NSMakeRect(x, topY - _currentHeight, MPDashboardWidgetWidth, _currentHeight) display:NO];
        if (_resizeGuardDepth > 0) --_resizeGuardDepth;
        [self ensureOnScreen];
    } else {
        [self resetToDefaultPositionAnimated:NO];
    }
}

- (void)ensureOnScreen {
    NSArray<NSScreen *> *screens = [NSScreen screens];
    if (screens.count == 0) return;

    ++_resizeGuardDepth;
    NSRect frame = _panel.frame;
    NSRect probe = NSInsetRect(frame, 24, 24);
    BOOL intersectsAny = NO;
    for (NSScreen *s in screens) {
        if (NSIntersectsRect(s.visibleFrame, probe)) { intersectsAny = YES; break; }
    }
    if (!intersectsAny) {
        [self resetToDefaultPositionAnimated:NO];
        if (_resizeGuardDepth > 0) --_resizeGuardDepth;
        return;
    }

    NSScreen *screen = [self bestScreenForRect:frame];
    /* Only an anchor outside the screen is given up. One that merely leaves too
     * little room below it keeps its place in the settings. */
    NSRect visible = screen.visibleFrame;
    CGFloat anchor = MIN(MAX(_anchorTopY, NSMinY(visible) + kMPEdgeInset + kMPMinHeight), NSMaxY(visible) - kMPEdgeInset);
    if (fabs(anchor - _anchorTopY) <= 1) anchor = _anchorTopY;
    frame.origin.y = anchor - frame.size.height;
    NSRect clamped = [self clampedFrame:frame toScreen:screen];
    BOOL moved = fabs(clamped.origin.x - NSMinX(_panel.frame)) > 1 || anchor != _anchorTopY;
    if (moved || fabs(clamped.origin.y - NSMinY(_panel.frame)) > 1) [_panel setFrameOrigin:clamped.origin];
    _anchorTopY = anchor;
    _placedTopY = NSMaxY(_panel.frame);
    if (moved) [self saveCurrentPosition];
    if (_resizeGuardDepth > 0) --_resizeGuardDepth;
}

- (void)saveCurrentPosition {
    [_positionTimer invalidate];
    _positionTimer = nil;
    if (!_panel) return;
    [_settings savePositionX:NSMinX(_panel.frame) topY:_anchorTopY];
}

#pragma mark - NSWindowDelegate & notifications

- (void)windowDidMove:(NSNotification *)notification {
    if (_resizeGuardDepth > 0 || notification.object != _panel || !_settings.widgetVisible) return;
    _anchorTopY = NSMaxY(_panel.frame);
    if (_positionTimer) {
        _positionTimer.fireDate = [NSDate dateWithTimeIntervalSinceNow:kMPPositionDelay];
        return;
    }
    __weak MPWidgetController *weakSelf = self;
    _positionTimer = [NSTimer timerWithTimeInterval:kMPPositionDelay repeats:NO block:^(NSTimer *timer) {
        [weakSelf flushPendingPosition];
    }];
    [NSRunLoop.mainRunLoop addTimer:_positionTimer forMode:NSRunLoopCommonModes];
}

- (void)flushPendingPosition {
    if (_positionTimer) [self saveCurrentPosition];
}

- (void)handleScreenParametersChanged:(NSNotification *)note {
    if (!_panel) return;
    [_dashboardView fitToScreen:[self bestScreenForRect:_panel.frame]];
    [self ensureOnScreen];
    [self recomputeVisibility];
}

@end
