#import <AppKit/AppKit.h>

@interface MPReviewPane : NSView <NSTableViewDelegate, NSTableViewDataSource>
@property(nonatomic,copy) void (^request)(NSString *mode, NSDictionary *row);
@property(nonatomic,readonly) NSString *mode;
@property(nonatomic,readonly) NSDictionary *current;
- (void)showApplications:(BOOL)apps;
- (void)presentRows:(NSArray *)rows;
// False when the row is gone or hidden by the filter.
- (BOOL)selectPath:(NSString *)path;
// Applications that alone keep a targeted row from being cleaned.
+ (NSArray<NSString *> *)quittableHosts:(NSDictionary *)row mode:(NSString *)mode;
- (void)presentNotice:(NSString *)notice;
// Modes whose rows may go through safe_executor.py trash-targeted.
+ (BOOL)isTargetedMode:(NSString *)mode;
- (void)presentDetail:(NSString *)detail;
- (void)setBusy:(BOOL)busy;
- (void)reload;
// Like reload. For applications the graph is built again as well.
- (void)refresh;
@end
