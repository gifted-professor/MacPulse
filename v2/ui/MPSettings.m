#import "MPSettings.h"
#include <fcntl.h>
#include <sys/stat.h>
#include <unistd.h>

NSNotificationName const MPSettingsDidChangeNotification = @"MPSettingsDidChangeNotification";

/* ---- NSUserDefaults keys: byte-for-byte identical to MacPulse v1 ---- */
static NSString *const kKeyPlacementMode   = @"placementMode";
static NSString *const kKeyCompactMode     = @"isCompactMode";
static NSString *const kKeyWidgetVisible   = @"isWidgetVisible";
static NSString *const kKeyRefreshInterval = @"refreshInterval";
static NSString *const kKeyMenuBarStyle    = @"menuBarStyle";
static NSString *const kKeyGlassTheme      = @"glassTheme";
static NSString *const kKeyWidgetPosX      = @"widgetPosX";
static NSString *const kKeyWidgetPosTopY   = @"widgetPosTopY";
static NSString *const kKeyLaunchAtLogin   = @"launchAtLogin"; /* notification payload only */
static NSString *const kKeyShowAIQuota     = @"showAIQuota";   /* v2.1 */
static NSString *const kKeyAIQuotaPoolMask = @"aiQuotaPoolMask";
static NSString *const kKeyShowVpsTraffic   = @"showVpsTraffic";   /* v3.2 */
static NSString *const kKeyEnableLocalAPI   = @"enableLocalAPI";   /* v3.3 */
static NSString *const kKeyEnableTailscaleAPI = @"enableTailscaleAPI"; /* v3.3 */
static NSString *const kKeyEnableSystemAlerts = @"enableSystemAlerts"; /* v4.1 */
static NSString *const kKeyAlertAuthorization = @"alertAuthorization"; /* notification payload only */

/* ---- LaunchAgent (same label / path / payload as v1 LaunchAtLoginManager) ---- */
static NSString *const kLaunchAgentLabel = @"com.giftedprofessor.macpulse";
static NSString *const kInstalledExecutable = @"/Applications/MacPulse.app/Contents/MacOS/MacPulse";

/* ---- raw value <-> enum mapping (v1 String raw values) ---- */
static NSString *MPPlacementRaw(MPPlacementMode m) {
    return m == MPPlacementModeDesktop ? @"desktop" : @"floating";
}
static MPPlacementMode MPPlacementFromRaw(NSString *raw) {
    return [raw isEqualToString:@"desktop"] ? MPPlacementModeDesktop : MPPlacementModeFloating;
}
static NSString *MPMenuBarRaw(MPMenuBarStyle s) {
    switch (s) {
        case MPMenuBarStyleCPUOnly:  return @"cpu_only";
        case MPMenuBarStyleIconOnly: return @"icon_only";
        case MPMenuBarStyleCPUAndRAM:
        default:                     return @"cpu_ram";
    }
}
static MPMenuBarStyle MPMenuBarFromRaw(NSString *raw) {
    if ([raw isEqualToString:@"cpu_only"])  return MPMenuBarStyleCPUOnly;
    if ([raw isEqualToString:@"icon_only"]) return MPMenuBarStyleIconOnly;
    return MPMenuBarStyleCPUAndRAM;
}
static NSString *MPThemeRaw(MPGlassTheme t) {
    switch (t) {
        case MPGlassThemeObsidian: return @"obsidian";
        case MPGlassThemeFrosted:  return @"frosted";
        case MPGlassThemeHighContrast: return @"high_contrast";
        case MPGlassThemeMidnight:
        default:                   return @"midnight";
    }
}
static MPGlassTheme MPThemeFromRaw(NSString *raw) {
    if ([raw isEqualToString:@"obsidian"]) return MPGlassThemeObsidian;
    if ([raw isEqualToString:@"frosted"])  return MPGlassThemeFrosted;
    if ([raw isEqualToString:@"high_contrast"]) return MPGlassThemeHighContrast;
    return MPGlassThemeMidnight;
}

@implementation MPSettings {
    NSUserDefaults *_defaults;
}

@synthesize placementMode = _placementMode;
@synthesize compactMode = _compactMode;
@synthesize widgetVisible = _widgetVisible;
@synthesize refreshInterval = _refreshInterval;
@synthesize menuBarStyle = _menuBarStyle;
@synthesize glassTheme = _glassTheme;
@synthesize showAIQuota = _showAIQuota;
@synthesize aiQuotaPoolMask = _aiQuotaPoolMask;
@synthesize showVpsTraffic = _showVpsTraffic;
@synthesize enableLocalAPI = _enableLocalAPI;
@synthesize enableTailscaleAPI = _enableTailscaleAPI;
@synthesize enableSystemAlerts = _enableSystemAlerts;

+ (instancetype)shared {
    static MPSettings *instance;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ instance = [[MPSettings alloc] init]; });
    return instance;
}

- (instancetype)init {
    if ((self = [super init])) {
        _defaults = [NSUserDefaults standardUserDefaults];

        NSString *modeRaw = [_defaults stringForKey:kKeyPlacementMode];
        _placementMode = modeRaw ? MPPlacementFromRaw(modeRaw) : MPPlacementModeFloating;

        _compactMode = [_defaults boolForKey:kKeyCompactMode];

        if ([_defaults objectForKey:kKeyWidgetVisible] == nil) {
            _widgetVisible = YES;
        } else {
            _widgetVisible = [_defaults boolForKey:kKeyWidgetVisible];
        }

        double interval = [_defaults doubleForKey:kKeyRefreshInterval];
        _refreshInterval = interval >= 1.0 ? MIN(interval, 60.0) : 2.0;

        NSString *barRaw = [_defaults stringForKey:kKeyMenuBarStyle];
        _menuBarStyle = barRaw ? MPMenuBarFromRaw(barRaw) : MPMenuBarStyleCPUAndRAM;

        NSString *themeRaw = [_defaults stringForKey:kKeyGlassTheme];
        _glassTheme = themeRaw ? MPThemeFromRaw(themeRaw) : MPGlassThemeMidnight;

        if ([_defaults objectForKey:kKeyShowAIQuota] == nil) {
            _showAIQuota = YES;
        } else {
            _showAIQuota = [_defaults boolForKey:kKeyShowAIQuota];
        }

        if ([_defaults objectForKey:kKeyAIQuotaPoolMask] == nil) {
            _aiQuotaPoolMask = MP_AI_POOL_MASK_ALL;
        } else {
            NSInteger raw = [_defaults integerForKey:kKeyAIQuotaPoolMask];
            _aiQuotaPoolMask = (NSUInteger)raw & MP_AI_POOL_MASK_ALL;
        }

        if ([_defaults objectForKey:kKeyShowVpsTraffic] == nil) {
            _showVpsTraffic = YES;
        } else {
            _showVpsTraffic = [_defaults boolForKey:kKeyShowVpsTraffic];
        }

        _enableLocalAPI = ([_defaults objectForKey:kKeyEnableLocalAPI] == nil) ? YES : [_defaults boolForKey:kKeyEnableLocalAPI];
        _enableTailscaleAPI = ([_defaults objectForKey:kKeyEnableTailscaleAPI] == nil) ? YES : [_defaults boolForKey:kKeyEnableTailscaleAPI];
        _enableSystemAlerts = ([_defaults objectForKey:kKeyEnableSystemAlerts] == nil) ? YES : [_defaults boolForKey:kKeyEnableSystemAlerts];
    }
    return self;
}

- (void)postChangeForKey:(NSString *)key {
    [[NSNotificationCenter defaultCenter] postNotificationName:MPSettingsDidChangeNotification
                                                        object:self
                                                      userInfo:@{ @"key": key }];
}

#pragma mark - Persisted preferences

- (void)setPlacementMode:(MPPlacementMode)placementMode {
    if (placementMode != MPPlacementModeDesktop) placementMode = MPPlacementModeFloating;
    if (_placementMode == placementMode) return;
    _placementMode = placementMode;
    [_defaults setObject:MPPlacementRaw(placementMode) forKey:kKeyPlacementMode];
    [self postChangeForKey:kKeyPlacementMode];
}

- (void)setCompactMode:(BOOL)compactMode {
    compactMode = compactMode ? YES : NO;
    if (_compactMode == compactMode) return;
    _compactMode = compactMode;
    [_defaults setBool:compactMode forKey:kKeyCompactMode];
    [self postChangeForKey:kKeyCompactMode];
}

- (void)setWidgetVisible:(BOOL)widgetVisible {
    widgetVisible = widgetVisible ? YES : NO;
    if (_widgetVisible == widgetVisible) return;
    _widgetVisible = widgetVisible;
    [_defaults setBool:widgetVisible forKey:kKeyWidgetVisible];
    [self postChangeForKey:kKeyWidgetVisible];
}

- (void)setRefreshInterval:(double)refreshInterval {
    if (!(refreshInterval >= 1.0)) refreshInterval = 1.0; /* also rejects NaN */
    if (refreshInterval > 60.0) refreshInterval = 60.0;
    if (_refreshInterval == refreshInterval) return;
    _refreshInterval = refreshInterval;
    [_defaults setDouble:refreshInterval forKey:kKeyRefreshInterval];
    [self postChangeForKey:kKeyRefreshInterval];
}

- (void)setMenuBarStyle:(MPMenuBarStyle)menuBarStyle {
    menuBarStyle = MPMenuBarFromRaw(MPMenuBarRaw(menuBarStyle));
    if (_menuBarStyle == menuBarStyle) return;
    _menuBarStyle = menuBarStyle;
    [_defaults setObject:MPMenuBarRaw(menuBarStyle) forKey:kKeyMenuBarStyle];
    [self postChangeForKey:kKeyMenuBarStyle];
}

- (void)setGlassTheme:(MPGlassTheme)glassTheme {
    glassTheme = MPThemeFromRaw(MPThemeRaw(glassTheme));
    if (_glassTheme == glassTheme) return;
    _glassTheme = glassTheme;
    [_defaults setObject:MPThemeRaw(glassTheme) forKey:kKeyGlassTheme];
    [self postChangeForKey:kKeyGlassTheme];
}

- (void)setShowAIQuota:(BOOL)showAIQuota {
    showAIQuota = showAIQuota ? YES : NO;
    if (_showAIQuota == showAIQuota) return;
    _showAIQuota = showAIQuota;
    [_defaults setBool:showAIQuota forKey:kKeyShowAIQuota];
    [self postChangeForKey:kKeyShowAIQuota];
}

- (void)setAiQuotaPoolMask:(NSUInteger)aiQuotaPoolMask {
    aiQuotaPoolMask &= MP_AI_POOL_MASK_ALL;
    if (_aiQuotaPoolMask == aiQuotaPoolMask) return;
    _aiQuotaPoolMask = aiQuotaPoolMask;
    [_defaults setInteger:(NSInteger)aiQuotaPoolMask forKey:kKeyAIQuotaPoolMask];
    [self postChangeForKey:kKeyAIQuotaPoolMask];
}

- (void)setShowVpsTraffic:(BOOL)showVpsTraffic {
    showVpsTraffic = showVpsTraffic ? YES : NO;
    if (_showVpsTraffic == showVpsTraffic) return;
    _showVpsTraffic = showVpsTraffic;
    [_defaults setBool:showVpsTraffic forKey:kKeyShowVpsTraffic];
    [self postChangeForKey:kKeyShowVpsTraffic];
}

- (void)setEnableLocalAPI:(BOOL)enableLocalAPI {
    enableLocalAPI = enableLocalAPI ? YES : NO;
    if (_enableLocalAPI == enableLocalAPI) return;
    _enableLocalAPI = enableLocalAPI;
    [_defaults setBool:enableLocalAPI forKey:kKeyEnableLocalAPI];
    [self postChangeForKey:kKeyEnableLocalAPI];
}

- (void)setEnableTailscaleAPI:(BOOL)enableTailscaleAPI {
    enableTailscaleAPI = enableTailscaleAPI ? YES : NO;
    if (_enableTailscaleAPI == enableTailscaleAPI) return;
    _enableTailscaleAPI = enableTailscaleAPI;
    [_defaults setBool:enableTailscaleAPI forKey:kKeyEnableTailscaleAPI];
    [self postChangeForKey:kKeyEnableTailscaleAPI];
}

- (void)setEnableSystemAlerts:(BOOL)enableSystemAlerts {
    enableSystemAlerts = enableSystemAlerts ? YES : NO;
    if (_enableSystemAlerts == enableSystemAlerts) return;
    _enableSystemAlerts = enableSystemAlerts;
    [_defaults setBool:enableSystemAlerts forKey:kKeyEnableSystemAlerts];
    [self postChangeForKey:kKeyEnableSystemAlerts];
}

#pragma mark - Notification permission (live, never stored)

static MPAlertAuthorization sAlertAuthorization = MPAlertAuthorizationUnavailable;
static void (^sResolveAlertAuthorization)(void);

+ (MPAlertAuthorization)alertAuthorization { return sAlertAuthorization; }
+ (void)setAlertAuthorization:(MPAlertAuthorization)state {
    if (sAlertAuthorization == state) return;
    sAlertAuthorization = state;
    [[NSNotificationCenter defaultCenter] postNotificationName:MPSettingsDidChangeNotification
                                                        object:nil
                                                      userInfo:@{ @"key": kKeyAlertAuthorization }];
}
+ (void (^)(void))resolveAlertAuthorization { return sResolveAlertAuthorization; }
+ (void)setResolveAlertAuthorization:(void (^)(void))block { sResolveAlertAuthorization = [block copy]; }

#pragma mark - Launch at login (LaunchAgent plist, v1-compatible)

+ (NSURL *)launchAgentURL {
    NSURL *home = [[NSFileManager defaultManager] homeDirectoryForCurrentUser];
    NSString *rel = [NSString stringWithFormat:@"Library/LaunchAgents/%@.plist", kLaunchAgentLabel];
    return [home URLByAppendingPathComponent:rel isDirectory:NO];
}

+ (NSString *)launchExecutablePath {
    NSFileManager *fm = [NSFileManager defaultManager];
    if ([fm isExecutableFileAtPath:kInstalledExecutable]) return kInstalledExecutable;
    NSString *own = [[NSBundle mainBundle] executablePath];
    return own.length ? own : kInstalledExecutable;
}

- (BOOL)launchAtLogin {
    return [[NSFileManager defaultManager] fileExistsAtPath:[self.class launchAgentURL].path];
}

+ (NSURL *)launchLogDirectory {
    return [NSFileManager.defaultManager.homeDirectoryForCurrentUser
            URLByAppendingPathComponent:@"Library/Logs/MacPulse" isDirectory:YES];
}

static BOOL MPPrepareLogDirectory(NSURL *url) {
    NSFileManager *fm = NSFileManager.defaultManager;
    if (![fm createDirectoryAtURL:url withIntermediateDirectories:YES
                       attributes:@{NSFilePosixPermissions: @0700} error:NULL]) return NO;
    int fd = open(url.fileSystemRepresentation, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    if (fd < 0) return NO;
    struct stat st;
    BOOL ok = fstat(fd, &st) == 0 && st.st_uid == getuid() && fchmod(fd, 0700) == 0;
    for (NSString *name in @[@"macpulse.out.log", @"macpulse.err.log"]) {
        if (fstatat(fd, name.fileSystemRepresentation, &st, AT_SYMLINK_NOFOLLOW) == 0) {
            if (!S_ISREG(st.st_mode) || st.st_uid != getuid() || st.st_nlink != 1) ok = NO;
        } else if (errno != ENOENT) ok = NO;
    }
    close(fd);
    return ok;
}

/* Never evaluate a shell command or pass a path through interpolation. */
- (int)runLaunchctl:(NSArray<NSString *> *)arguments {
    NSTask *task = [[NSTask alloc] init];
    task.executableURL = [NSURL fileURLWithPath:@"/bin/launchctl"];
    task.arguments = arguments;
    task.standardOutput = [NSFileHandle fileHandleWithNullDevice];
    task.standardError = [NSFileHandle fileHandleWithNullDevice];
    if (![task launchAndReturnError:NULL]) return -1;
    [task waitUntilExit];
    return task.terminationStatus;
}

- (BOOL)isSelfHostedLaunchAgent {
    const char *svc = getenv("XPC_SERVICE_NAME");
    return svc != NULL && strcmp(svc, kLaunchAgentLabel.UTF8String) == 0;
}

- (void)setLaunchAtLogin:(BOOL)launchAtLogin {
    BOOL current = self.launchAtLogin;
    BOOL selfHosted = [self isSelfHostedLaunchAgent];
    NSFileManager *fm = [NSFileManager defaultManager];
    NSURL *url = [self.class launchAgentURL];
    NSString *domain = [NSString stringWithFormat:@"gui/%u", getuid()];
    NSString *target = [domain stringByAppendingPathComponent:kLaunchAgentLabel];
    NSData *old = current ? [NSData dataWithContentsOfURL:url] : nil;
    if (current && !old) return;
    int status = 0;

    if (launchAtLogin) {
        NSURL *logs = [self.class launchLogDirectory];
        if (!MPPrepareLogDirectory(logs) ||
            ![fm createDirectoryAtURL:[url URLByDeletingLastPathComponent]
          withIntermediateDirectories:YES attributes:nil error:NULL]) {
            NSLog(@"MacPulse 无法创建安全的日志或 LaunchAgent 目录");
            return;
        }
        NSDictionary *plist = @{
            @"Label": kLaunchAgentLabel,
            @"ProgramArguments": @[ [self.class launchExecutablePath] ],
            @"RunAtLoad": @YES,
            @"KeepAlive": @{ @"SuccessfulExit": @NO },
            @"ProcessType": @"Interactive",
            @"StandardOutPath": [logs URLByAppendingPathComponent:@"macpulse.out.log"].path,
            @"StandardErrorPath": [logs URLByAppendingPathComponent:@"macpulse.err.log"].path,
        };
        NSData *data = [NSPropertyListSerialization dataWithPropertyList:plist
                                                                  format:NSPropertyListXMLFormat_v1_0
                                                                 options:0
                                                                   error:NULL];
        if (![data writeToURL:url options:NSDataWritingAtomic error:NULL]) return;
        /* Clear any prior launchd disable override before loading or continuing self-hosted. */
        int enabled = [self runLaunchctl:@[@"enable", target]];
        if (selfHosted) {
            /* Nothing else registers the job here. If the override stays, the next login skips it. */
            status = enabled;
        } else {
            status = [self runLaunchctl:@[@"bootstrap", domain, url.path]];
            if (status && [self runLaunchctl:@[@"print", target]] == 0) status = 0;
        }
    } else {
        if (current && ![fm removeItemAtURL:url error:NULL]) return;
        if (selfHosted) {
            /* Never bootout ourselves on the main thread (deadlocks / self-kills the running agent). */
            status = [self runLaunchctl:@[@"disable", target]];
        } else {
            status = [self runLaunchctl:@[@"bootout", target]];
            if (status && [self runLaunchctl:@[@"print", target]] == 113) status = 0;
        }
    }
    if (status) {
        /* Keep the toggle consistent with launchd if registration failed. */
        if (old) [old writeToURL:url options:NSDataWritingAtomic error:NULL];
        else if (launchAtLogin) [fm removeItemAtURL:url error:NULL];
        NSString *op = launchAtLogin ? (selfHosted ? @"enable" : @"bootstrap") : (selfHosted ? @"disable" : @"bootout");
        NSLog(@"MacPulse launchctl %@ failed (%d)", op, status);
    }

    if (self.launchAtLogin != current) [self postChangeForKey:kKeyLaunchAtLogin];
}

#pragma mark - Widget position

- (BOOL)hasSavedPosition {
    return [_defaults objectForKey:kKeyWidgetPosX] != nil &&
           [_defaults objectForKey:kKeyWidgetPosTopY] != nil;
}

- (CGFloat)savedPosX {
    return (CGFloat)[_defaults doubleForKey:kKeyWidgetPosX];
}

- (CGFloat)savedPosTopY {
    return (CGFloat)[_defaults doubleForKey:kKeyWidgetPosTopY];
}

- (void)savePositionX:(CGFloat)x topY:(CGFloat)topY {
    /* Position writes are high-frequency during drags: no notification. */
    [_defaults setDouble:(double)x forKey:kKeyWidgetPosX];
    [_defaults setDouble:(double)topY forKey:kKeyWidgetPosTopY];
}

@end
