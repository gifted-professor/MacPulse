#import <AppKit/AppKit.h>
#import "MPSettings.h"
#import "MPQuotaMonitor.h"
#include "../core/mp_core.h"

NS_ASSUME_NONNULL_BEGIN

typedef NS_ENUM(NSInteger, MPDashboardHostMode) {
    MPDashboardHostModeDesktopWidget = 0,
    MPDashboardHostModeMenuBarPopover = 1,
};

typedef NS_ENUM(NSInteger, MPExpandSection) {
    MPExpandSectionNone = 0,
    MPExpandSectionCPU = 1,
    MPExpandSectionMemory = 2,
    MPExpandSectionSettings = 3,
};

extern const CGFloat MPDashboardWidgetWidth;

@interface MPDashboardView : NSView

@property (nonatomic, readonly) MPDashboardHostMode hostMode;
@property (nonatomic, readonly) MPExpandSection expandedSection;
@property (nonatomic, readonly) CGFloat idealHeight;

@property (nonatomic, copy, nullable) void (^onHeightChange)(CGFloat newHeight);
@property (nonatomic, copy, nullable) void (^onExpandedSectionChange)(MPExpandSection section);
@property (nonatomic, copy, nullable) void (^onResetPosition)(void);
@property (nonatomic, copy, nullable) void (^onToggleDesktopWidget)(void);
@property (nonatomic, copy, nullable) void (^onQuit)(void);
/* v2.1: AI quota card refresh button. */
@property (nonatomic, copy, nullable) void (^onRefreshAIQuota)(void);
/* v2.2: Storage card "AI 扫盘" trigger. */
@property (nonatomic, copy, nullable) void (^onOpenDiskScanner)(NSString * _Nullable volumePath);

- (instancetype)initWithHostMode:(MPDashboardHostMode)hostMode settings:(MPSettings *)settings;

/* Refreshes visible visual elements from C telemetry snapshot using C-string strcmp dirty checks. */
- (void)updateWithEngine:(const mp_engine_t *)engine animated:(BOOL)animated;

/* Updates top process lists when background libproc sampler delivers fresh winners. */
- (void)updateProcessesTopCPU:(const mp_proc_t *)topCPU
                     cpuCount:(uint32_t)cpuCount
                       topMem:(const mp_proc_t *)topMem
                     memCount:(uint32_t)memCount;

/* v2.1: copies the Claude / Codex quota snapshot and refreshes the AI 额度
 * card / compact strip (C-string strcmp dirty checks, zero truncation). */
- (void)updateAIQuota:(const mp_ai_quota_t *)quota animated:(BOOL)animated;

/* Reapplies theme, placement badge, compact mode, or settings chip highlight. */
- (void)applySettingsAnimated:(BOOL)animated;

@end

NS_ASSUME_NONNULL_END
