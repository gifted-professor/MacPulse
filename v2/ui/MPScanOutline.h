#import <AppKit/AppKit.h>

// The model owns item identities until the volume or index generation changes.
// Data source and delegate only consult memory on the main thread.
@interface MPDirNode : NSObject
@property(nonatomic,copy) NSDictionary *item;
@property(nonatomic,copy) NSArray<MPDirNode *> *children;
@property(nonatomic,weak) MPDirNode *parent;
@property(nonatomic) BOOL locked, loaded, loading, more;
@property(nonatomic) NSInteger offset;
@end

typedef void (^MPTreeReply)(NSDictionary *page, NSString *error);
@interface MPScanOutline : NSOutlineView <NSOutlineViewDataSource, NSOutlineViewDelegate>
@property(nonatomic,copy) void (^fetch)(NSString *path, NSInteger offset, NSInteger generation, MPTreeReply reply);
@property(nonatomic,copy) void (^act)(NSString *action, NSDictionary *item);
@property(nonatomic,copy) NSDictionary *(^state)(NSDictionary *item);
@property(nonatomic,copy) void (^notice)(NSString *message);
@property(nonatomic,readonly) NSUInteger allocatedCells;
- (void)showSnapshot:(NSArray<NSDictionary *> *)rows filter:(NSString *)tier;
- (void)showIndex:(NSString *)path;
// Explicit feedback only. Returns nil for packages and invalid paths.
- (NSMenu *)memoryMenuForItem:(NSDictionary *)item;
- (void)syncVisible;
@end
