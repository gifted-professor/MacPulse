#import <AppKit/AppKit.h>

NS_ASSUME_NONNULL_BEGIN

NSString *MPScanMarkdown(NSDictionary *result);

/*
 * MacPulse v5.0 — Native AppKit disk workspace.
 *
 * Lazily instantiated when the user clicks "AI 扫盘" from the Storage card or
 * menu bar context menu, and torn down completely on close (zero idle footprint).
 * Runs scanner/smart_disk_scan.py asynchronously with live NDJSON progress,
 * tier filtering, folder drill-down, reversible Trash action (strictly gated),
 * Markdown report export, context permissions and multi-engine follow-up Q&A.
 */
@interface MPDiskScanWindowController : NSObject <NSWindowDelegate, NSTextFieldDelegate>

@property (nonatomic, readonly) NSWindow *window;
@property (nonatomic, readonly) BOOL isExecutingOperation;
@property (nonatomic, copy, nullable) void (^onWindowClosed)(void);

- (instancetype)initWithInitialVolume:(nullable NSString *)volumePath;
- (void)showAndFocusWithVolume:(nullable NSString *)volumePath;
- (void)cancelActiveTasks;

@end

NS_ASSUME_NONNULL_END
