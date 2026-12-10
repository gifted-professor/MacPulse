#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

typedef NS_ENUM(NSInteger, MPPlacementMode) {
    MPPlacementModeDesktop = 0,
    MPPlacementModeFloating = 1,
};

typedef NS_ENUM(NSInteger, MPMenuBarStyle) {
    MPMenuBarStyleCPUAndRAM = 0,
    MPMenuBarStyleCPUOnly = 1,
    MPMenuBarStyleIconOnly = 2,
};

typedef NS_ENUM(NSInteger, MPGlassTheme) {
    MPGlassThemeMidnight = 0,
    MPGlassThemeObsidian = 1,
    MPGlassThemeFrosted = 2,
};

extern NSNotificationName const MPSettingsDidChangeNotification;

@interface MPSettings : NSObject

+ (instancetype)shared;

@property (nonatomic, assign) MPPlacementMode placementMode;
@property (nonatomic, assign) BOOL compactMode;
@property (nonatomic, assign) BOOL widgetVisible;
@property (nonatomic, assign) double refreshInterval;
@property (nonatomic, assign) MPMenuBarStyle menuBarStyle;
@property (nonatomic, assign) MPGlassTheme glassTheme;
@property (nonatomic, assign) BOOL launchAtLogin;
/* v2.1: show the live Claude / Codex quota card (UserDefaults "showAIQuota", default YES). */
@property (nonatomic, assign) BOOL showAIQuota;

- (BOOL)hasSavedPosition;
- (CGFloat)savedPosX;
- (CGFloat)savedPosTopY;
- (void)savePositionX:(CGFloat)x topY:(CGFloat)topY;

@end

NS_ASSUME_NONNULL_END
