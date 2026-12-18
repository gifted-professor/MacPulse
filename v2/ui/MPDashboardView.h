#import <AppKit/AppKit.h>
#import "MPSettings.h"
#import "MPQuotaMonitor.h"
#import "MPCodexAccountManager.h"
#import "MPVpsMonitor.h"
#import "MPTailscaleMonitor.h"
#include "../core/mp_core.h"
#include "MPNetVolumes.h"
#include "MPProcInspector.h"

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
    MPExpandSectionCodex = 4,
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
/* GPT / Codex OAuth account switcher callbacks (zero reverse proxy). */
@property (nonatomic, copy, nullable) void (^onSwitchCodexAccount)(NSString *email);
@property (nonatomic, copy, nullable) void (^onSwitchNextCodexAccount)(void);
@property (nonatomic, copy, nullable) void (^onAddCodexAccount)(void);
@property (nonatomic, copy, nullable) void (^onCancelAddCodexAccount)(void);
@property (nonatomic, copy, nullable) void (^onRefreshCodexAccounts)(void);
/* v3.2: VPS traffic card refresh button. */
@property (nonatomic, copy, nullable) void (^onRefreshVpsQuota)(void);
/* v2.2: Storage card "AI 扫盘" trigger. */
@property (nonatomic, copy, nullable) void (^onOpenDiskScanner)(NSString * _Nullable volumePath);
/* v4.2: the Preboot notice was clicked. Opens the Software Update pane. */
@property (nonatomic, copy, nullable) void (^onOpenSoftwareUpdate)(void);
/* v4.1: a process row was selected, or an action on it was requested. The
 * coordinator asks for confirmation and does the work off the main queue. */
@property (nonatomic, copy, nullable) void (^onInspectProcess)(mp_proc_item_t item);
@property (nonatomic, copy, nullable) void (^onProcessAction)(mp_proc_item_t item, mp_proc_action_t action);

/* The theme on screen: the saved one, or high contrast while the system reduces transparency. */
@property (nonatomic, readonly) MPGlassTheme effectiveTheme;

/* Where the two accessibility switches are read. Tests replace them, nil restores NSWorkspace. */
@property (class, nonatomic, copy, null_resettable) BOOL (^reduceTransparency)(void);
@property (class, nonatomic, copy, null_resettable) BOOL (^reduceMotion)(void);

- (instancetype)initWithHostMode:(MPDashboardHostMode)hostMode settings:(MPSettings *)settings;
/* Before a popover is attached, use the screen containing its anchor. */
- (void)fitToScreen:(nullable NSScreen *)screen;

/* Refreshes visible visual elements from C telemetry snapshot using C-string strcmp dirty checks. */
- (void)updateWithEngine:(const mp_engine_t *)engine animated:(BOOL)animated;

/* Process drawer: families or single processes, other users' marked [系统]. */
- (void)updateProcessBoard:(const mp_proc_board_t *)board;
/* Answer to onInspectProcess. Ignored when another row is selected by now. */
- (void)updateProcessDetail:(const mp_proc_detail_t *)detail;

/* SMB shares below the local volumes, from cached kernel records. */
- (void)updateNetVolumes:(const mp_net_volume_t *)volumes count:(uint32_t)count;

/* Refresh the four independent quota pools in both full and compact layouts. */
- (void)updateAIQuota:(const mp_ai_quota_t *)quota animated:(BOOL)animated;

/* Updates the GPT / Codex OAuth account list, active badge and switcher drawer. */
- (void)updateCodexAccounts:(const mp_codex_accounts_t *)accounts;

/* v3.2: copies the VPS traffic snapshot and refreshes the VPS 流量 card / compact strip. */
- (void)updateVpsQuota:(const mp_vps_quota_t *)quota animated:(BOOL)animated;

/* v3.3: updates the compact API / Tailscale status line inside the settings drawer. */
- (void)updateTailscaleStatus:(const mp_ts_state_t * _Nullable)ts
                      apiPort:(uint16_t)port
                     localAPI:(BOOL)localAPI
                 tailscaleAPI:(BOOL)tsAPI;

/* Reapplies theme, placement badge, compact mode, or settings chip highlight. */
- (void)applySettingsAnimated:(BOOL)animated;

@end

NS_ASSUME_NONNULL_END
