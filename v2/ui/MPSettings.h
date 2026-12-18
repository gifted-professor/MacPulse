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
    MPGlassThemeHighContrast = 3,   /* opaque, no blur. Also used while the system reduces transparency */
};

/* v4.3: what macOS currently lets MacPulse post. */
typedef NS_ENUM(NSInteger, MPAlertAuthorization) {
    MPAlertAuthorizationNotDetermined = 0,
    MPAlertAuthorizationRequesting = 1,    /* the system prompt is waiting for an answer */
    MPAlertAuthorizationAuthorized = 2,
    MPAlertAuthorizationDenied = 3,
    MPAlertAuthorizationUnavailable = 4,   /* not running as an installed app */
};

/* v4.3: scan model last chosen in the disk workspace. The workspace links without
 * MPSettings.m in its tests, so it stores the value itself under this key. */
#define MP_DISK_SCAN_MODEL_KEY     @"diskScanModelId"
#define MP_DISK_SCAN_MODEL_DEFAULT @"agy/gemini-4-hydrogen"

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
/* Per-pool visibility bitmask (UserDefaults "aiQuotaPoolMask", default 0xF = all 4 pools):
 * bit 0 = Claude, bit 1 = Codex, bit 2 = AGY Gemini, bit 3 = AGY Claude/GPT. */
#define MP_AI_POOL_MASK_ALL 0x0Fu
@property (nonatomic, assign) NSUInteger aiQuotaPoolMask;
/* v3.2: show the live VPS traffic & remaining quota card (UserDefaults "showVpsTraffic", default YES). */
@property (nonatomic, assign) BOOL showVpsTraffic;
/* v3.3: embedded local & Tailscale HTTP telemetry hub (default YES). */
@property (nonatomic, assign) BOOL enableLocalAPI;
@property (nonatomic, assign) BOOL enableTailscaleAPI;
/* v4.1: system notifications for low space, paging, sustained load (default YES). */
@property (nonatomic, assign) BOOL enableSystemAlerts;

/* v4.3: live state of the process, never stored. Main queue only. The coordinator
 * keeps it current (announced as "alertAuthorization") and answers the drawer. */
@property (class, nonatomic, assign) MPAlertAuthorization alertAuthorization;
@property (class, nonatomic, copy, nullable) void (^resolveAlertAuthorization)(void);

- (BOOL)isSelfHostedLaunchAgent;

- (BOOL)hasSavedPosition;
- (CGFloat)savedPosX;
- (CGFloat)savedPosTopY;
- (void)savePositionX:(CGFloat)x topY:(CGFloat)topY;

@end

NS_ASSUME_NONNULL_END
