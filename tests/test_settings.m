#import "MPSettings.h"
#include <sys/stat.h>
#include <unistd.h>

static NSURL *home;
static void require(BOOL passed, const char *what) {
    if (!passed) { fprintf(stderr, "FAIL %s\n", what); exit(1); }
}

/* Exercise the real file-writing code without registering a live job. */
@interface MPTestLoginSettings : MPSettings
@property (nonatomic, assign) BOOL selfHosted;
@property (nonatomic, assign) int enableStatus;
@property (nonatomic, assign) int bootstrapStatus;
@property (nonatomic, assign) int printStatus;
@property (nonatomic, strong) NSMutableArray<NSArray<NSString *> *> *commands;
@end

@implementation MPTestLoginSettings
- (instancetype)init {
    if ((self = [super init])) {
        _commands = [NSMutableArray array];
        _printStatus = 113;
    }
    return self;
}
+ (NSURL *)launchAgentURL {
    return [home URLByAppendingPathComponent:@"Library/LaunchAgents/com.giftedprofessor.macpulse.plist"];
}
+ (NSURL *)launchLogDirectory {
    return [home URLByAppendingPathComponent:@"Library/Logs/MacPulse" isDirectory:YES];
}
- (BOOL)isSelfHostedLaunchAgent {
    return self.selfHosted;
}
- (int)runLaunchctl:(NSArray<NSString *> *)arguments {
    NSString *op = arguments.firstObject;
    if ([op isEqualToString:@"enable"] || [op isEqualToString:@"bootstrap"]) {
        require(self.launchAtLogin, "plist must exist before enable/bootstrap");
    } else if ([op isEqualToString:@"bootout"] || [op isEqualToString:@"disable"]) {
        require(!self.launchAtLogin, "plist must be removed before bootout/disable");
    }
    [self.commands addObject:arguments];
    if ([op isEqualToString:@"enable"]) return self.enableStatus;
    if ([op isEqualToString:@"bootstrap"]) return self.bootstrapStatus;
    if ([op isEqualToString:@"print"]) return self.printStatus;
    return 0;
}
@end

/* Receives the write that would otherwise reach the real preferences. */
@interface MemoryDefaults : NSObject
@property (nonatomic, strong) NSMutableDictionary *written;
@end
@implementation MemoryDefaults
- (void)setBool:(BOOL)value forKey:(NSString *)key {
    if (!_written) _written = [NSMutableDictionary dictionary];
    _written[key] = @(value);
}
- (void)setObject:(id)value forKey:(NSString *)key {
    if (!_written) _written = [NSMutableDictionary dictionary];
    _written[key] = value;
}
- (void)setInteger:(NSInteger)value forKey:(NSString *)key {
    if (!_written) _written = [NSMutableDictionary dictionary];
    _written[key] = @(value);
}
@end

int main(void) {
    @autoreleasepool {
        home = [[NSURL fileURLWithPath:NSTemporaryDirectory() isDirectory:YES]
                URLByAppendingPathComponent:NSUUID.UUID.UUIDString isDirectory:YES];
        NSString *domain = [NSString stringWithFormat:@"gui/%u", getuid()];
        NSString *target = [domain stringByAppendingString:@"/com.giftedprofessor.macpulse"];
        NSURL *file = [MPTestLoginSettings launchAgentURL];
        NSURL *logs = [MPTestLoginSettings launchLogDirectory];
        MPTestLoginSettings *settings = [MPTestLoginSettings new];
        /* Non-self-hosted: enable + bootstrap on YES, bootout on NO. */
        settings.selfHosted = NO;
        settings.launchAtLogin = YES;
        NSArray *expectedEnableBootstrap = @[
            @[@"enable", target],
            @[@"bootstrap", domain, file.path],
        ];
        require([settings.commands isEqual:expectedEnableBootstrap], "non-self-hosted enable + bootstrap");
        NSDictionary *plist = [NSDictionary dictionaryWithContentsOfURL:file error:NULL];
        require([plist[@"KeepAlive"] isEqual:@{@"SuccessfulExit": @NO}], "KeepAlive");
        require([plist[@"StandardErrorPath"] isEqual:[logs URLByAppendingPathComponent:@"macpulse.err.log"].path] &&
                [plist[@"StandardOutPath"] isEqual:[logs URLByAppendingPathComponent:@"macpulse.out.log"].path],
                "absolute log paths");
        struct stat st;
        require(stat(logs.fileSystemRepresentation, &st) == 0 && (st.st_mode & 0777) == 0700, "0700 logs");
        [settings.commands removeAllObjects];
        settings.launchAtLogin = NO;
        require(!settings.launchAtLogin && [settings.commands isEqual:@[@[@"bootout", target]]], "non-self-hosted bootout");

        /* Non-self-hosted already-loaded bootstrap error must NOT wipe plist when `print` succeeds. */
        [settings.commands removeAllObjects];
        settings.bootstrapStatus = 5;
        settings.printStatus = 0;
        settings.launchAtLogin = YES;
        require(settings.launchAtLogin, "already-loaded bootstrap keeps plist");
        NSArray *expectedAlreadyLoaded = @[
            @[@"enable", target],
            @[@"bootstrap", domain, file.path],
            @[@"print", target],
        ];
        require([settings.commands isEqual:expectedAlreadyLoaded], "already-loaded checks print");

        /* Self-hosted: NO runs disable without bootout; YES writes plist + enable without duplicate bootstrap. */
        settings.selfHosted = YES;
        settings.bootstrapStatus = 0;
        settings.printStatus = 113;
        [settings.commands removeAllObjects];
        settings.launchAtLogin = NO;
        require(!settings.launchAtLogin, "self-hosted NO removes plist");
        require([settings.commands isEqual:@[@[@"disable", target]]], "self-hosted NO calls disable only (no bootout)");
        [settings.commands removeAllObjects];
        settings.launchAtLogin = YES;
        require(settings.launchAtLogin, "self-hosted YES writes plist");
        require([settings.commands isEqual:@[@[@"enable", target]]], "self-hosted YES calls enable only (no duplicate bootstrap)");
        plist = [NSDictionary dictionaryWithContentsOfURL:file error:NULL];
        require([plist[@"KeepAlive"] isEqual:@{@"SuccessfulExit": @NO}], "self-hosted KeepAlive");

        /* A refused enable leaves the job disabled, so the switch must not claim otherwise. */
        __block int announcements = 0;
        id login = [NSNotificationCenter.defaultCenter addObserverForName:MPSettingsDidChangeNotification object:settings queue:nil
            usingBlock:^(NSNotification *note) { announcements += note.object != nil; }];
        NSData *before = [@"<plist version=\"1.0\"><dict/></plist>" dataUsingEncoding:NSUTF8StringEncoding];
        require([before writeToURL:file atomically:YES], "older plist");
        settings.enableStatus = 1;
        settings.launchAtLogin = YES;
        require([[NSData dataWithContentsOfURL:file] isEqual:before], "failed self-hosted enable restores the older plist");
        settings.launchAtLogin = NO;
        require(!settings.launchAtLogin && announcements == 1, "self-hosted NO announces itself");
        settings.launchAtLogin = YES;
        require(!settings.launchAtLogin && announcements == 1, "failed self-hosted enable stays off");
        /* Elsewhere bootstrap decides: it fails by itself while the job is disabled. */
        settings.selfHosted = NO;
        settings.launchAtLogin = YES;
        require(settings.launchAtLogin && announcements == 2, "bootstrap succeeded");
        settings.enableStatus = 0;
        [NSNotificationCenter.defaultCenter removeObserver:login];

        /* Non-self-hosted cleanup back to NO */
        settings.selfHosted = NO;
        [settings.commands removeAllObjects];
        settings.launchAtLogin = NO;
        require(!settings.launchAtLogin && [settings.commands isEqual:@[@[@"bootout", target]]], "cleanup bootout");

        /* The argument domain stays in memory and is searched first. */
        NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
        [defaults setVolatileDomain:@{@"enableSystemAlerts": @NO} forName:NSArgumentDomain];
        require(![MPSettings new].enableSystemAlerts, "stored alert switch");
        [defaults setVolatileDomain:@{} forName:NSArgumentDomain];
        MPSettings *fresh = [MPSettings new];
        require(fresh.enableSystemAlerts, "alerts default on");
        require(!fresh.showAIQuota && !fresh.showVpsTraffic, "account and VPS access require opt-in");
        require(!fresh.enableLocalAPI && !fresh.enableTailscaleAPI, "HTTP listeners require opt-in");
        [defaults setVolatileDomain:@{@"showAIQuota": @YES, @"showVpsTraffic": @YES,
                                     @"enableLocalAPI": @YES, @"enableTailscaleAPI": @YES} forName:NSArgumentDomain];
        MPSettings *optedIn = [MPSettings new];
        require(optedIn.showAIQuota && optedIn.showVpsTraffic &&
                optedIn.enableLocalAPI && optedIn.enableTailscaleAPI, "keep explicit preferences");
        [defaults setVolatileDomain:@{} forName:NSArgumentDomain];
        MemoryDefaults *memory = [MemoryDefaults new];
        [fresh setValue:memory forKey:@"defaults"];
        __block NSString *changed = nil;
        id token = [NSNotificationCenter.defaultCenter addObserverForName:MPSettingsDidChangeNotification object:fresh queue:nil
            usingBlock:^(NSNotification *note) { changed = note.userInfo[@"key"]; }];
        fresh.enableSystemAlerts = NO;
        [NSNotificationCenter.defaultCenter removeObserver:token];
        require([memory.written isEqual:@{@"enableSystemAlerts": @NO}] && !fresh.enableSystemAlerts, "alert switch persists");
        require([changed isEqual:@"enableSystemAlerts"], "alert switch announces its key");
        /* High contrast: stored name, reload, and every older or unknown value. */
        require(MPGlassThemeHighContrast == 3, "theme value is part of the contract");
        NSDictionary *names = @{@"midnight": @0, @"obsidian": @1, @"frosted": @2, @"high_contrast": @3,
                                @"HIGH_CONTRAST": @0, @"3": @0, @"neon": @0, @"": @0};
        for (NSString *name in names) {
            [defaults setVolatileDomain:@{@"glassTheme": name} forName:NSArgumentDomain];
            require([MPSettings new].glassTheme == [names[name] integerValue], "stored theme");
        }
        [defaults setVolatileDomain:@{} forName:NSArgumentDomain];
        MPSettings *themed = [MPSettings new];
        MemoryDefaults *store = [MemoryDefaults new];
        [themed setValue:store forKey:@"defaults"];
        __block NSUInteger announced = 0;
        token = [NSNotificationCenter.defaultCenter addObserverForName:MPSettingsDidChangeNotification object:themed queue:nil
            usingBlock:^(NSNotification *note) { if ([note.userInfo[@"key"] isEqual:@"glassTheme"]) ++announced; }];
        themed.glassTheme = MPGlassThemeFrosted;
        themed.glassTheme = MPGlassThemeHighContrast;
        require([store.written isEqual:@{@"glassTheme": @"high_contrast"}] && themed.glassTheme == 3, "high contrast persists by name");
        themed.glassTheme = MPGlassThemeHighContrast;
        require(announced == 2, "theme announced once per change");
        themed.glassTheme = (MPGlassTheme)42;
        require(themed.glassTheme == MPGlassThemeMidnight && [store.written[@"glassTheme"] isEqual:@"midnight"], "unknown theme falls back");
        [NSNotificationCenter.defaultCenter removeObserver:token];

        /* Per-pool AI quota display bitmask: default all 4, persisted, clamped to 4 bits, notifies. */
        [defaults setVolatileDomain:@{} forName:NSArgumentDomain];
        MPSettings *poolDefault = [MPSettings new];
        require(poolDefault.aiQuotaPoolMask == MP_AI_POOL_MASK_ALL, "aiQuotaPoolMask defaults to all 4 pools");
        [defaults setVolatileDomain:@{@"aiQuotaPoolMask": @0xFF} forName:NSArgumentDomain];
        require([MPSettings new].aiQuotaPoolMask == MP_AI_POOL_MASK_ALL, "stored aiQuotaPoolMask clamps to 4 bits");
        [defaults setVolatileDomain:@{@"aiQuotaPoolMask": @0x05} forName:NSArgumentDomain];
        require([MPSettings new].aiQuotaPoolMask == 0x05, "stored aiQuotaPoolMask reloads");
        [defaults setVolatileDomain:@{} forName:NSArgumentDomain];
        MemoryDefaults *poolStore = [MemoryDefaults new];
        [poolDefault setValue:poolStore forKey:@"defaults"];
        __block NSUInteger poolAnnounced = 0;
        id poolToken = [NSNotificationCenter.defaultCenter addObserverForName:MPSettingsDidChangeNotification object:poolDefault queue:nil
            usingBlock:^(NSNotification *note) { if ([note.userInfo[@"key"] isEqual:@"aiQuotaPoolMask"]) ++poolAnnounced; }];
        poolDefault.aiQuotaPoolMask = 0x1A; /* clamped to 0x0A */
        require(poolDefault.aiQuotaPoolMask == 0x0A && [poolStore.written[@"aiQuotaPoolMask"] isEqual:@0x0A], "aiQuotaPoolMask clamps and persists");
        poolDefault.aiQuotaPoolMask = 0x0A; /* idempotent */
        poolDefault.aiQuotaPoolMask = 0x00;
        require(poolDefault.aiQuotaPoolMask == 0 && poolAnnounced == 2, "aiQuotaPoolMask notifies once per change");
        [NSNotificationCenter.defaultCenter removeObserver:poolToken];

        [NSFileManager.defaultManager removeItemAtURL:home error:NULL];
        puts("PASS MPSettings aiQuotaPoolMask default, clamp, round trip and notification");
        puts("PASS MPSettings high_contrast round trip, older names and unknown values");
        puts("PASS MPSettings alert switch defaults on, persists and notifies");
        puts("PASS MPSettings login plist, 0700 logs and mock launchctl enable/bootstrap/bootout incl. refusals");
    }
    return 0;
}
