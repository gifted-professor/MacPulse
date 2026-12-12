#import "MPSettings.h"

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
        case MPGlassThemeMidnight:
        default:                   return @"midnight";
    }
}
static MPGlassTheme MPThemeFromRaw(NSString *raw) {
    if ([raw isEqualToString:@"obsidian"]) return MPGlassThemeObsidian;
    if ([raw isEqualToString:@"frosted"])  return MPGlassThemeFrosted;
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
    return [[NSFileManager defaultManager] fileExistsAtPath:[MPSettings launchAgentURL].path];
}

- (void)setLaunchAtLogin:(BOOL)launchAtLogin {
    BOOL current = self.launchAtLogin;
    NSFileManager *fm = [NSFileManager defaultManager];
    NSURL *url = [MPSettings launchAgentURL];

    if (launchAtLogin) {
        [fm createDirectoryAtURL:[url URLByDeletingLastPathComponent]
     withIntermediateDirectories:YES
                      attributes:nil
                           error:NULL];
        NSDictionary *plist = @{
            @"Label": kLaunchAgentLabel,
            @"ProgramArguments": @[ [MPSettings launchExecutablePath] ],
            @"RunAtLoad": @YES,
            @"KeepAlive": @NO,
            @"ProcessType": @"Interactive",
            @"StandardOutPath": @"/tmp/macpulse.out.log",
            @"StandardErrorPath": @"/tmp/macpulse.err.log",
        };
        NSData *data = [NSPropertyListSerialization dataWithPropertyList:plist
                                                                  format:NSPropertyListXMLFormat_v1_0
                                                                 options:0
                                                                   error:NULL];
        if (data) [data writeToURL:url options:NSDataWritingAtomic error:NULL];
    } else if (current) {
        /* Runtime user toggle: removing our own LaunchAgent plist is the standard
         * macOS launch-at-login disable path (identical to v1 behaviour). */
        [fm removeItemAtURL:url error:NULL];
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
