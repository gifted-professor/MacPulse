// Test the production data source, its real subprocess path and offscreen AppKit.
#import "MPDiskScanWindowController.h"
#import "MPScanOutline.h"
#import "MPReviewPane.h"
#include <sys/stat.h>

@interface MPDiskScanWindowController (TargetedFixture)
+ (NSMenu *)offloadMenuForVolume:(NSDictionary *)volume;
+ (NSArray<NSString *> *)targetedArgumentsForRow:(NSDictionary *)row mode:(NSString *)mode;
@end
@interface MPDiskScanWindowController (Testing)
- (void)applyScanResult:(NSDictionary *)result preliminary:(BOOL)prelim;
- (void)changeTab;
- (void)changeScope;
- (void)selectAllSafeItems;
- (void)clearSelection;
- (void)togglePath:(NSString *)path;
+ (NSURL *)settingsURLForFixId:(id)fixId;
- (void)handlePrescriptionAction:(NSDictionary *)pr;
- (void)protectPath:(NSString *)path mode:(NSString *)mode;
- (NSMenu *)exportMenu;
- (void)writeDiagnosticBundle:(NSURL *)url;
- (void)revealFile:(NSURL *)url;
- (void)openPrivacy;
- (void)setExecuting:(BOOL)busy;
- (BOOL)windowShouldClose:(NSWindow *)sender;
@end

static NSString *base;
static void require(BOOL ok, const char *msg) {
    if (!ok) { fprintf(stderr,"FAIL cockpit %s\n",msg); exit(1); }
}
static void spin(NSTimeInterval seconds) {
    [NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:seconds]];
}
@interface TestWorkspace : MPDiskScanWindowController
@property (nonatomic) NSMutableArray<NSURL *> *opened;
@property (nonatomic) NSInteger rejectOpenCount;
@end
@implementation TestWorkspace
- (BOOL)openSettingsURL:(NSURL *)url {
    [self.opened addObject:url];
    if (self.rejectOpenCount > 0) {
        --self.rejectOpenCount;
        return NO;
    }
    return YES;
}
- (void)revealFile:(NSURL *)url { [self.opened addObject:url]; }
- (NSString *)selectedVolumePath { return [base stringByAppendingPathComponent:@"input"]; }
- (NSString *)cachedScanPath { return [base stringByAppendingPathComponent:@"no-snapshot"]; }
- (void)populateVolumesSelecting:(NSString *)volume {}
- (NSString *)resolveScriptNamed:(NSString *)name {
    NSString *helpers = NSProcessInfo.processInfo.environment[@"MP_TEST_HELPERS"];
    return [[helpers.stringByDeletingLastPathComponent stringByAppendingPathComponent:@"Resources/scanner"]
        stringByAppendingPathComponent:name];
}
@end
static void settle(TestWorkspace *c) {
    NSDate *end=[NSDate dateWithTimeIntervalSinceNow:15];
    do {
        spin(.02);
        [c.window.contentView layoutSubtreeIfNeeded];
        if (![[c valueForKey:@"treeTasks"] count] && ![c valueForKey:@"reviewTask"]) return;
    } while (end.timeIntervalSinceNow>0);
    require(NO,"background query timeout");
}
static void testSettings(TestWorkspace *c) {
    c.opened=[NSMutableArray array];
    NSDictionary *panes=@{@"macos_software_update":@"x-apple.systempreferences:com.apple.Software-Update-Settings.extension",
                          @"accessibility_effects":@"x-apple.systempreferences:com.apple.Accessibility-Settings.extension",
                          @"spotlight_privacy":@"x-apple.systempreferences:com.apple.Spotlight-Settings.extension"};
    for (NSString *fix in panes) {
        [c handlePrescriptionAction:@{@"action_type":@"open_settings",@"fix_id":fix,@"target_volume":@"/"}];
        require([c.opened.lastObject.absoluteString isEqualToString:panes[fix]],"settings pane");
    }
    require(c.opened.count==3,"settings opened once each");
    for (id fix in @[@"",@"file:///Applications",@"ae_disk_cache",@7,NSNull.null]) {
        require(![MPDiskScanWindowController settingsURLForFixId:fix],"unknown settings key");
        [c handlePrescriptionAction:@{@"action_type":@"open_settings",@"fix_id":fix}];
    }
    [c handlePrescriptionAction:@{@"action_type":@"open_settings"}];
    require(c.opened.count==3,"unknown settings key must not open");
    require([[[c valueForKey:@"statusLbl"] stringValue] containsString:@"系统设置"],"settings fallback notice");
    [c setValue:@NO forKey:@"resultIsLive"];
    [c handlePrescriptionAction:@{@"action_type":@"open_settings",@"fix_id":@"spotlight_privacy"}];
    require(c.opened.count==3,"cached result stays read-only");
    [c setValue:@YES forKey:@"resultIsLive"];
    puts("PASS open_settings: three fixed panes, unknown keys refused, cached results inert");
}
static void exercise(TestWorkspace *c) {
    NSMutableArray *rows=[NSMutableArray array];
    for (int i=0; i<5000; i++) {
        NSString *path=[NSString stringWithFormat:@"/Volumes/Fixture/item%04d.zip",i];
        [rows addObject:@{@"path":path,@"physical_bytes":@4096,@"size_human":@"4 KiB",@"is_dir":@NO,
            @"tier":@"safe",@"can_trash":@YES,@"can_offload":@NO,@"partial":@NO,@"recommended_action":@"trash",
            @"identity":@{@"device":@1,@"inode":@(i+1),@"mode":@(S_IFREG|0600),@"mtime_ns":@1,@"ctime_ns":@1},
            @"safety":@{@"hard_protected":@NO,@"active_procs":@[],@"symlink_refs":@[],@"launchd_refs":@[]}}];
    }
    NSDictionary *data=@{@"items":rows,@"volume":@{@"name":@"测试卷",@"path":c.selectedVolumePath,@"fda_granted":@NO},
        @"headline":@"独立扫描",@"summary":@"本地测试",@"ledger":@{@"segments":@[@{@"label":@"照片|电影",@"pct":@80,@"human":@"20 MB"}]},
        @"prescriptions":@[@{@"title":@"核对设置",@"detail":@"样本",@"action_type":@"info"}]};
    [c setValue:@YES forKey:@"resultIsLive"];
    [c applyScanResult:data preliminary:NO];
    [c.window.contentView layoutSubtreeIfNeeded];
    MPScanOutline *tree = [c valueForKey:@"listDocView"];
    require(tree.numberOfRows==5000,"row count");
    MPDirNode *first=[tree itemAtRow:0];
    for (int i=0;i<5000;i+=97) {
        [tree scrollRowToVisible:i];
        [tree layoutSubtreeIfNeeded];
        NSView *v=[tree viewAtColumn:0 row:i makeIfNecessary:YES];
        require(v!=nil,"render row");
    }
    [tree scrollRowToVisible:0];
    [tree layoutSubtreeIfNeeded];
    require(tree.allocatedCells>0 && tree.allocatedCells<160,"cell explosion");
    CFAbsoluteTime start=CFAbsoluteTimeGetCurrent();
    [c selectAllSafeItems];
    double ms=(CFAbsoluteTimeGetCurrent()-start)*1000;
    require([[c valueForKey:@"selectionCount"] intValue]==5000 && ![[c valueForKey:@"selectedPaths"] count],"select all");
    [c togglePath:first.item[@"path"]];
    require([[c valueForKey:@"selectionCount"] intValue]==4999,"sparse exception");
    [c clearSelection];
    require(![[c valueForKey:@"selectionCount"] intValue],"deselect");
    for (int i=0;i<15;i++) {
        [c.window setContentSize:NSMakeSize(820+i*18,725)];
        [c.window.contentView layoutSubtreeIfNeeded];
    }
    require(first==[tree itemAtRow:0],"pointer changed during resize");
    printf("PASS NSOutlineView nodes=5000 reusable_cells=%lu select_all_ms=%.3f stable_resize=true\n",
           (unsigned long)tree.allocatedCells,ms);
    NSString *md=MPScanMarkdown(data);
    require([md containsString:@"item4999.zip"] && [md containsString:@"照片\\|电影"] && [md containsString:@"独立扫描"],"native report");
    require([md writeToFile:[base stringByAppendingPathComponent:@"report.md"] atomically:YES encoding:NSUTF8StringEncoding error:nil],"MD save");
    NSSegmentedControl *tabs=[c valueForKey:@"tabs"];
    require(tabs.segmentCount==4,"four tabs");
    tabs.selectedSegment=1;
    [c changeTab];
    settle(c);
    MPReviewPane *review=[c valueForKey:@"review"];
    require(!review.hidden && [review.mode isEqual:@"apps"],"application list");
    tabs.selectedSegment=2;
    [c changeTab];
    [c.window.contentView layoutSubtreeIfNeeded];
    NSView *rx=[c valueForKey:@"rxBox"];
    require(!rx.hidden && NSMaxY(rx.frame)<NSMinY(review.frame),"prescription layout");
    tabs.selectedSegment=3;
    [c changeTab];
    NSTextView *answer=[c valueForKey:@"qaAnswerText"];
    [c.window setContentSize:NSMakeSize(810,680)];
    [c.window.contentView layoutSubtreeIfNeeded];
    CGFloat narrow=answer.bounds.size.width;
    [c.window setContentSize:NSMakeSize(1130,740)];
    [c.window.contentView layoutSubtreeIfNeeded];
    require(answer.bounds.size.width>narrow+200 && [[c valueForKey:@"fda"] isHidden]==NO,"responsive QA");
    printf("PASS four tabs FDA, native Markdown chars=%lu, QA width %.0f -> %.0f, prescription layout\n",
           (unsigned long)md.length,narrow,answer.bounds.size.width);
    tabs.selectedSegment=0;
    [c changeTab];
    NSSegmentedControl *scope=[c valueForKey:@"scope"];
    scope.selectedSegment=1;
    [c changeScope];
    settle(c);
    require(tree.numberOfRows==2,"real database roots");
    MPDirNode *top=[tree itemAtRow:0], *pkg=[tree itemAtRow:1];
    if (top.locked) { MPDirNode *t=top; top=pkg; pkg=t; }
    require(pkg.locked && pkg.children.firstObject.locked && top.loaded && top.children.count==1,"prefetch or package guard");
    MPDirNode *level2=top.children.firstObject;
    [tree expandItem:top];
    [tree expandItem:level2];
    settle(c);
    require([tree rowForItem:level2]>=0 && level2.children.count==1,"asynchronous expansion");
    MPDirNode *level3=level2.children.firstObject;
    [tree expandItem:level3];
    [tree expandItem:level3.children.firstObject];
    settle(c);
    require([level3.children.firstObject.children.firstObject.item[@"path"] hasSuffix:@"film.mov"],"unbounded nested fetch");
    [tree collapseItem:top];
    [tree expandItem:top];
    require(top.children.firstObject==level2,"stable pool after collapse");
    puts("PASS background two-level prefetch, dir_id pointer stability, depth=5, package lock inherited");
}

static void testTargetedViews(TestWorkspace *c) {
    NSDictionary *volume=@{
        @"other_volumes":@[@{@"path":@"/Volumes/Disk",@"name":@"素材盘",@"fs_type":@"apfs",@"avail_human":@"1 TB"},
                           @{@"path":@"/Volumes/Disk/sub"},@7],
        @"smbfs_targets":@[@{@"path":@"/Volumes/Archive",@"fs_type":@"smbfs",@"archive_only":@YES,@"write_access_verified":@YES,
                             @"total_bytes":@(8ll<<40),@"avail_bytes":@(2ll<<40),@"used_pct":@75.0},
                           @{@"path":@"/Volumes/ReadOnly",@"fs_type":@"smbfs",@"archive_only":@YES,@"write_access_verified":@NO}]};
    NSMenu *menu=[MPDiskScanWindowController offloadMenuForVolume:volume];
    require(menu.numberOfItems==5 && [menu itemAtIndex:2].separatorItem,"two target groups");
    require([[menu itemAtIndex:0].title isEqual:@"本地外接盘"] && ![menu itemAtIndex:0].enabled && ![menu itemAtIndex:0].representedObject,"local header");
    require([[menu itemAtIndex:3].title isEqual:@"NAS 网络盘（仅校验归档副本，原件保留）"] && ![menu itemAtIndex:3].enabled,"NAS header");
    NSDictionary *local=[menu itemAtIndex:1].representedObject,*nas=[menu itemAtIndex:4].representedObject;
    require([local[@"archive"] isEqual:@NO] && [nas[@"archive"] isEqual:@YES] && [nas[@"path"] isEqual:@"/Volumes/Archive"],"archive flag");
    require([[menu itemAtIndex:4].title containsString:@"已用 75%"],"NAS capacity");
    require([MPDiskScanWindowController offloadMenuForVolume:nil].numberOfItems==0,"no targets");
    menu=[MPDiskScanWindowController offloadMenuForVolume:@{@"smbfs_targets":volume[@"smbfs_targets"]}];
    require(menu.numberOfItems==2,"NAS group alone");

    NSMutableDictionary *row=[@{@"kind":@"render_intermediates",@"path":@"/Volumes/W/tmp1/overlay_rgba.mov",@"eligible":@YES,
        @"can_trash":@YES,@"title":@"a",@"detail":@"b",@"identity":@{@"inode":@(LLONG_MAX)}} mutableCopy];
    NSArray *args=[MPDiskScanWindowController targetedArgumentsForRow:row mode:@"render_intermediates"];
    require(args.count==7 && [args[0] isEqual:@"trash-targeted"] && [args[2] isEqual:row[@"kind"]] &&
            [args[6] isEqual:@"{\"inode\":9223372036854775807}"],"targeted arguments");
    for (NSString *mode in @[@"model_duplicates",@"duplicates",@"app_deep_caches",@""])
        require(![MPDiskScanWindowController targetedArgumentsForRow:row mode:mode],"wrong view cannot act");
    for (NSString *key in @[@"eligible",@"can_trash",@"identity",@"path",@"kind"]) {
        id saved=row[key];
        row[key]=@NO;
        require(![MPDiskScanWindowController targetedArgumentsForRow:row mode:@"render_intermediates"],"incomplete row");
        row[key]=saved;
    }

    MPReviewPane *pane=[[MPReviewPane alloc] initWithFrame:NSMakeRect(0,0,728,400)];
    NSMutableArray *seen=[NSMutableArray array];
    pane.request=^(NSString *mode,NSDictionary *item) { [seen addObject:mode]; };
    [pane showApplications:NO];
    [pane layoutSubtreeIfNeeded];
    NSSegmentedControl *filters=[pane valueForKey:@"filters"];
    require(filters.segmentCount==9 && filters.fittingSize.width<=634,"nine views fit the narrowest window");
    NSButton *action=[pane valueForKey:@"action"];
    for (NSInteger i=5;i<9;i++) {
        filters.selectedSegment=i;
        [pane reload];
        [pane presentRows:@[row]];
        [pane presentNotice:@"提示"];
        require([[[pane valueForKey:@"notice"] stringValue] isEqual:@"提示"],"notice");
        require(!action.hidden==(i<9),"eligible row");
        if (i<8) require([action.title isEqual:@"移入废纸篓…"],"trash action");
        NSMutableDictionary *locked=[row mutableCopy];
        locked[@"eligible"]=@NO;
        [pane presentRows:@[locked]];
        require(action.hidden,"read-only row has no action");
    }
    require([[seen subarrayWithRange:NSMakeRange(1,4)] isEqual:@[@"render_intermediates",@"app_deep_caches",@"stale_installers",@"model_duplicates"]],"modes");
    (void)c;
    puts("PASS four review-only views, grouped disk/NAS targets, targeted arguments, locked rows inert");
}

static void testApplicationTags(void) {
    MPReviewPane *pane=[[MPReviewPane alloc] initWithFrame:NSMakeRect(0,0,900,400)];
    NSMutableArray *seen=[NSMutableArray array];
    pane.request=^(NSString *mode,NSDictionary *item) { if (item) [seen addObject:item[@"title"]]; };
    [pane showApplications:YES];
    NSDictionary *(^row)(NSString *,NSString *,NSString *,NSDictionary *)=^(NSString *title,NSString *usage,NSString *label,NSDictionary *more) {
        NSMutableDictionary *r=[@{@"title":title,@"detail":@"d",@"path":[@"/Applications/" stringByAppendingString:title],
                                  @"system":@NO,@"usage":usage,@"usage_label":label} mutableCopy];
        [r addEntriesFromDictionary:more];
        return (NSDictionary *)r;
    };
    [pane presentRows:@[row(@"Old",@"DORMANT",@"休眠 179 天",@{}),row(@"New",@"RECENT",@"5 天内用过",@{}),
        row(@"Odd",@"USAGE_UNKNOWN",@"使用情况未知",@{}),row(@"iMovie",@"USAGE_UNKNOWN",@"使用情况未知",@{@"managed":@YES}),
        row(@"Loops",@"LIBRARY",@"素材库",@{@"library":@YES,@"system":@YES}),
        @{@"title":@"Plain",@"detail":@"d",@"system":@NO,@"usage_label":@7}]];
    NSTableView *table=[pane valueForKey:@"table"];
    NSButton *action=[pane valueForKey:@"action"];
    NSArray *shown=@[@"Old   休眠 179 天",@"New   5 天内用过",@"Odd   使用情况未知",@"iMovie   使用情况未知",@"Loops   素材库",@"Plain"];
    NSMutableArray *colors=[NSMutableArray array];
    for (NSInteger i=0;i<table.numberOfRows;i++) {
        NSTableCellView *cell=[table viewAtColumn:0 row:i makeIfNecessary:YES];
        NSAttributedString *text=cell.textField.attributedStringValue;
        require([text.string isEqual:shown[(NSUInteger)i]],"usage tag");
        [colors addObject:[text attribute:NSForegroundColorAttributeName atIndex:text.length-1 effectiveRange:NULL]];
        [table selectRowIndexes:[NSIndexSet indexSetWithIndex:(NSUInteger)i] byExtendingSelection:NO];
        require(action.hidden==(i==3 || i==4),"system-installed applications and libraries cannot be uninstalled here");
    }
    require(table.numberOfRows==6 && ![colors[0] isEqual:colors[1]] && ![colors[0] isEqual:colors[2]] && [colors[2] isEqual:colors[4]],"unknown is not marked as idle");
    require([seen containsObject:@"iMovie"] && ![seen containsObject:@"Loops"],"a library has no footprint");

    // Search filter preserves current selection, deduplicates footprint requests, and debounces search typing.
    [table selectRowIndexes:[NSIndexSet indexSetWithIndex:1] byExtendingSelection:NO]; // "New"
    NSUInteger countAfterNew = seen.count;
    NSSearchField *search = [pane valueForKey:@"search"];
    search.stringValue = @"e"; // matches "New" (index 0 after filter)
    [search sendAction:search.action to:search.target];
    require([pane.current[@"title"] isEqual:@"New"] && seen.count == countAfterNew,
            "search filter kept selection and avoided duplicate footprint");
    search.stringValue = @"Old"; // forces selection change during live search typing -> debounced 150ms
    [search sendAction:search.action to:search.target];
    require([pane.current[@"title"] isEqual:@"Old"] && seen.count == countAfterNew,
            "live search typing should debounce footprint fetch");
    spin(0.22);
    require(seen.count == countAfterNew + 1 && [seen.lastObject isEqual:@"Old"],
            "debounced footprint fetch fired after 150ms");
    puts("PASS application tags: idle, recent, unknown, managed, sound library, search preserve+debounce");
}

static void waitForHelper(TestWorkspace *c) {
    NSDate *end=[NSDate dateWithTimeIntervalSinceNow:60];
    while ([[c valueForKey:@"isExecuting"] boolValue] && end.timeIntervalSinceNow>0) spin(.02);
    require(![[c valueForKey:@"isExecuting"] boolValue],"helper timeout");
}
static NSButton *guardButton(MPScanOutline *tree, NSString *path) {
    [tree layoutSubtreeIfNeeded];
    for (NSInteger i=0;i<tree.numberOfRows;i++) {
        MPDirNode *node=[tree itemAtRow:i];
        if (![node.item[@"path"] isEqual:path]) continue;
        NSView *cell=[tree viewAtColumn:0 row:i makeIfNecessary:YES];
        [cell layoutSubtreeIfNeeded];
        return [cell valueForKey:@"protect"];
    }
    require(NO,"row missing");
    return nil;
}
static void testProtection(TestWorkspace *c) {
    NSString *input=[base stringByAppendingPathComponent:@"input"], *folder=[input stringByAppendingPathComponent:@"a"];
    NSString *inner=[folder stringByAppendingPathComponent:@"b/pack.zip"], *other=[input stringByAppendingPathComponent:@"other.zip"];
    NSString *locked=[input stringByAppendingPathComponent:@"locked"], *package=[input stringByAppendingPathComponent:@"Test.app"];
    require([@"x" writeToFile:other atomically:YES encoding:NSUTF8StringEncoding error:NULL],"fixture");
    NSDictionary *(^row)(NSString *,BOOL,NSString *)=^(NSString *path,BOOL dir,NSString *tier) {
        return @{@"path":path,@"physical_bytes":@4096,@"size_human":@"4 KiB",@"is_dir":@(dir),@"tier":tier,@"partial":@NO,
            @"can_trash":@(!dir),@"can_offload":@NO,@"recommended_action":dir ? @"keep" : @"trash",
            @"identity":@{@"device":@1,@"inode":@2,@"mode":@(S_IFREG|0600),@"mtime_ns":@1,@"ctime_ns":@1},
            @"safety":@{@"hard_protected":@NO,@"active_procs":@[],@"symlink_refs":@[],@"launchd_refs":@[]}};
    };
    NSMutableDictionary *top=[row(folder,YES,@"review") mutableCopy];
    top[@"sub_items"]=@[row(inner,NO,@"safe")];
    NSMutableArray *advice=[NSMutableArray array];
    for (int i=0;i<4;i++) [advice addObject:@{@"title":[NSString stringWithFormat:@"修复%d",i],@"detail":@"d",@"severity":@"medium",
                                              @"action_type":@"open_trash",@"target_label":@"打开"}];
    [advice addObject:@{@"title":@"普通提示",@"detail":@"d",@"severity":@"low",@"action_type":@"info"}];
    [advice insertObject:@{@"title":@"空间不足，暂不要重启更新",@"detail":@"① ② ③",@"severity":@"high",@"action_type":@"info",
                           @"target_label":@""} atIndex:0];
    NSDictionary *data=@{@"schema_version":@4,@"items":@[top,row(other,NO,@"safe"),row(locked,YES,@"protected"),row(package,YES,@"review")],
        @"volume":@{@"name":@"测试卷",@"path":input,@"fda_granted":@NO},@"headline":@"h",@"summary":@"s",
        @"generated_at":@"2026-12-15T10:00:00+08:00",@"prescriptions":advice};
    NSSegmentedControl *scope=[c valueForKey:@"scope"];
    scope.selectedSegment=0;
    [c changeScope];
    [c setValue:@YES forKey:@"resultIsLive"];
    [c applyScanResult:data preliminary:NO];
    NSMutableArray *lines=[NSMutableArray array];
    for (NSView *v in [[c valueForKey:@"rxBox"] subviews]) if ([v isKindOfClass:NSTextField.class]) [lines addObject:[(NSTextField *)v stringValue]];
    require(lines.count==4 && [lines[0] containsString:@"暂不要重启更新"],"urgent advice without a button comes first");

    MPScanOutline *tree=[c valueForKey:@"listDocView"];
    [tree expandItem:[tree itemAtRow:0]];
    [c.window setContentSize:NSMakeSize(1200,740)];
    [c.window.contentView layoutSubtreeIfNeeded];
    NSButton *button=guardButton(tree,folder);
    require(!button.hidden && [button.title isEqual:@"🔒 保护此目录"],"folder button");
    require(button.intrinsicContentSize.width<=button.frame.size.width,"folder button caption fits");
    require([guardButton(tree,inner).title isEqual:@"🔒 保护此文件"],"file button");
    require(guardButton(tree,locked).hidden && guardButton(tree,package).hidden,"protected rows need no button");
    [c.window setContentSize:NSMakeSize(820,740)];
    [c.window.contentView layoutSubtreeIfNeeded];
    [tree reloadData];
    [tree expandItem:[tree itemAtRow:0]];
    button=guardButton(tree,folder);
    require([button.title isEqual:@"🔒"] && button.toolTip.length,"narrow button");
    require(button.intrinsicContentSize.width<=button.frame.size.width,"narrow button caption fits");
    NSView *cell=button.superview;
    NSTextField *name=[(NSTableCellView *)cell textField];
    require(NSMaxX(button.frame)<=cell.bounds.size.width && NSMaxX(name.frame)<=NSMinX([(NSView *)[cell valueForKey:@"size"] frame]),"narrow layout");

    [c selectAllSafeItems];
    require([[c valueForKey:@"selectionCount"] intValue]==2,"two selectable rows");
    [c protectPath:folder mode:@"sentinel"];
    waitForHelper(c);
    NSString *mark=[folder stringByAppendingPathComponent:@".macpulse-protect"];
    struct stat st;
    require(lstat(mark.fileSystemRepresentation,&st)==0 && S_ISREG(st.st_mode) && st.st_size==0,"marker written");
    require([[c valueForKey:@"selectionCount"] intValue]==1 && [[c valueForKey:@"eligibleCount"] intValue]==1,"inner row left the selection");
    require(guardButton(tree,folder).hidden && guardButton(tree,inner).hidden && !guardButton(tree,other).hidden,"rows updated");
    require([[[c valueForKey:@"statusLbl"] stringValue] containsString:@"已保护"],"protection notice");
    [c togglePath:inner];
    require([[c valueForKey:@"selectionCount"] intValue]==1,"protected row cannot be selected again");

    // A saved result stays read-only, yet protection may still be added.
    [c setValue:@NO forKey:@"resultIsLive"];
    [c protectPath:other mode:@"sentinel"];           // The helper refuses a marker for a file.
    waitForHelper(c);
    require(!guardButton(tree,other).hidden && [[[c valueForKey:@"statusLbl"] stringValue] containsString:@"pin"],"refusal shown");
    [c protectPath:other mode:@"pin"];
    waitForHelper(c);
    NSString *pins=[NSProcessInfo.processInfo.environment[@"HOME"] stringByAppendingPathComponent:@".config/macpulse/pinned_decisions.json"];
    require([pins hasPrefix:base] && lstat(pins.fileSystemRepresentation,&st)==0 && (st.st_mode&0777)==0600,"private pins in the fixture home");
    require(guardButton(tree,other).hidden,"pinned row");

    NSMenu *menu=[c exportMenu];
    require(menu.numberOfItems==2 && [[menu itemAtIndex:1].title isEqual:@"导出脱敏诊断包…"] && [menu itemAtIndex:1].target==c,"export menu");
    NSURL *out=[NSURL fileURLWithPath:[base stringByAppendingPathComponent:@"bundle.json"]];
    c.opened=[NSMutableArray array];
    [c writeDiagnosticBundle:out];
    require([[c valueForKey:@"isExecuting"] boolValue],"one helper at a time");
    waitForHelper(c);
    NSDictionary *bundle=[NSJSONSerialization JSONObjectWithData:[NSData dataWithContentsOfURL:out] ?: NSData.data options:0 error:NULL];
    require([bundle[@"schema"] isEqual:@"macpulse-diag/1"] && [bundle[@"top_items"] count]>0 && [c.opened isEqual:@[out]],"bundle written");
    require(lstat(out.fileSystemRepresentation,&st)==0 && (st.st_mode&0777)==0600,"bundle is private");

    // Ancestor protection propagates to descendants in Directory Index mode.
    scope.selectedSegment = 1;
    [c changeScope];
    settle(c);
    MPDirNode *idxRoot = [tree itemAtRow:0];
    if (idxRoot.locked) idxRoot = [tree itemAtRow:1];
    [tree expandItem:idxRoot];
    MPDirNode *idxB = idxRoot.children.firstObject;
    [tree expandItem:idxB];
    settle(c);
    require(guardButton(tree, idxB.item[@"path"]).hidden, "descendant in directory index inherits protection");

    // windowShouldClose refuses cleanly during execution with visible statusBar, and exportBtn disables.
    [c setExecuting:YES];
    require(c.isExecutingOperation && ![[[c valueForKey:@"exportBtn"] valueForKey:@"enabled"] boolValue], "executing disables exportBtn");
    [[c valueForKey:@"statusBar"] setHidden:YES];
    [[c valueForKey:@"progressBar"] setHidden:NO];
    require(![c windowShouldClose:c.window], "windowShouldClose refuses during execution");
    require(![[c valueForKey:@"statusBar"] isHidden] && [[c valueForKey:@"progressBar"] isHidden] &&
            [[[c valueForKey:@"statusLbl"] stringValue] containsString:@"文件操作进行中"],
            "close refusal unhides statusBar and hides progressBar");
    [c setExecuting:NO];
    require(!c.isExecutingOperation && [[[c valueForKey:@"exportBtn"] valueForKey:@"enabled"] boolValue], "exportBtn restored after executing");

    // openPrivacy tries macOS 13+ extension URL first, falls back to legacy URL, then shows notice.
    c.opened = [NSMutableArray array];
    c.rejectOpenCount = 1; // reject modern URL -> should fall back to legacy URL
    [c openPrivacy];
    require(c.opened.count == 2 &&
            [c.opened[0].absoluteString containsString:@"PrivacySecurity.extension?Privacy_AllFiles"] &&
            [c.opened[1].absoluteString containsString:@"preference.security?Privacy_AllFiles"],
            "openPrivacy fallback order");
    c.opened = [NSMutableArray array];
    c.rejectOpenCount = 2; // reject both -> should show transient notice
    [c openPrivacy];
    require(c.opened.count == 2 && [[[c valueForKey:@"statusLbl"] stringValue] containsString:@"完全磁盘访问权限"],
            "openPrivacy failure notice");

    puts("PASS protect row action, marker and pin, index descendant guard, close refusal, openPrivacy, redacted bundle export");
}

static void testCleanupSuggestionsAndActions(TestWorkspace *c) {
    NSString *input = [base stringByAppendingPathComponent:@"input"];
    NSString *eligiblePath = [input stringByAppendingPathComponent:@"Cache.noindex"];
    NSString *quitPath = [input stringByAppendingPathComponent:@"ChromeCache"];
    NSDictionary *ident = @{@"device":@1,@"inode":@77,@"mode":@(S_IFDIR|0700),@"mtime_ns":@10,@"ctime_ns":@10};
    NSDictionary *eligible = @{
        @"path":eligiblePath, @"display_name":@"Claude 应用缓存 (Cache.noindex)",
        @"kind":@"app_deep_caches", @"label":@"Claude 应用缓存",
        @"physical_bytes":@(1200000000LL), @"size_human":@"1.20 GB",
        @"eligible":@YES, @"targeted_eligible":@YES, @"can_trash":@YES, @"can_offload":@NO,
        @"blocked_apps":@[], @"is_dir":@YES, @"is_package":@NO, @"partial":@NO,
        @"tier":@"safe", @"recommended_action":@"trash", @"identity":ident,
        @"safety":@{@"hard_protected":@NO,@"active_procs":@[],@"symlink_refs":@[],@"launchd_refs":@[]},
    };
    NSDictionary *quitRow = @{
        @"path":quitPath, @"display_name":@"Google Chrome 网页缓存 (ChromeCache)",
        @"kind":@"app_deep_caches", @"label":@"Google Chrome 网页缓存",
        @"physical_bytes":@(500000000LL), @"size_human":@"500 MB",
        @"eligible":@NO, @"targeted_eligible":@NO, @"can_trash":@NO, @"can_offload":@NO,
        @"blocked_apps":@[@"/Applications/Google Chrome.app"], @"reason":@"Google Chrome 正在运行",
        @"is_dir":@YES, @"is_package":@NO, @"partial":@NO,
        @"tier":@"review", @"recommended_action":@"keep",
        @"safety":@{@"hard_protected":@NO,@"active_procs":@[],@"symlink_refs":@[],@"launchd_refs":@[]},
    };
    NSDictionary *data = @{
        @"schema_version":@4,
        @"items":@[],
        @"cleanup_candidates":@[eligible, quitRow],
        @"stats":@{@"safe_bytes":@0, @"surgical_sub_safe_bytes":@0, @"candidate_count":@0,
                   @"cleanup_eligible_bytes":@(1200000000LL), @"cleanup_eligible_count":@1,
                   @"reviewed_obsolete_bytes":@0, @"reviewed_obsolete_count":@0,
                   @"review_human":@"0 B", @"review_count":@0, @"protected_human":@"0 B", @"protected_count":@0},
        @"volume":@{@"name":@"测试卷",@"path":input,@"fda_granted":@NO},
        @"headline":@"发现 1 项可直接移入废纸篓（约 1.20 GB）",
        @"summary":@"规则摘要",
        @"summary_insight":@"建议先清理 Claude 缓存再退出 Chrome 清理网页缓存。",
        @"top_recommendations":@[@"直接移入废纸篓：Claude 应用缓存（1.20 GB）"],
    };
    NSSegmentedControl *tabs = [c valueForKey:@"tabs"];
    NSSegmentedControl *scope = [c valueForKey:@"scope"];
    tabs.selectedSegment = 0; [c changeTab];
    scope.selectedSegment = 0; [c changeScope];
    [c setValue:@YES forKey:@"resultIsLive"];
    [c applyScanResult:data preliminary:NO];
    [c.window.contentView layoutSubtreeIfNeeded];

    // Summary shows summary_insight and top_recommendations fallback.
    NSString *summaryText = [[c valueForKey:@"summaryLbl"] stringValue];
    require([summaryText containsString:@"AI 清理结论"] && [summaryText containsString:@"Claude 缓存"] &&
            [summaryText containsString:@"优先清理建议"], "summary renders summary_insight and top_recommendations");

    // Card safe includes cleanup_eligible totals, and Tab 0 outline shares pointer identity with _selectableByPath.
    NSTextField *safeSub = [[c valueForKey:@"cardSafe"] valueForKey:@"subLabel"];
    require([safeSub.stringValue isEqual:@"1 项"], "cardSafe counts cleanup_eligible");
    MPScanOutline *tree = [c valueForKey:@"listDocView"];
    require(tree.numberOfRows == 2, "cleanup candidates prepended to outline");
    MPDirNode *first = [tree itemAtRow:0], *second = [tree itemAtRow:1];
    NSDictionary *selectable = [c valueForKey:@"selectableByPath"];
    require(selectable[eligiblePath] == first.item, "eligible cleanup candidate shares exact pointer identity");
    NSDictionary *st0 = tree.state(first.item), *st1 = tree.state(second.item);
    require([st0[@"action"] isEqual:@"trash"] && [st1[@"action"] isEqual:@"quit_trash"],
            "eligible row gets trash action and blocked row gets quit_trash action");

    // Targeted MCP plan rows work in plans mode with plan_id, while rows without plan_id are refused.
    NSDictionary *planRow = @{@"plan_id":@"p1", @"kind":@"app_deep_caches", @"path":eligiblePath,
                              @"eligible":@YES, @"can_trash":@YES, @"title":@"Claude", @"detail":@"d", @"identity":ident};
    NSArray *planArgs = [MPDiskScanWindowController targetedArgumentsForRow:planRow mode:@"plans"];
    require(planArgs.count == 7 && [planArgs[0] isEqual:@"trash-targeted"] && [planArgs[2] isEqual:@"app_deep_caches"],
            "targeted MCP plan row produces trash-targeted args");
    NSMutableDictionary *noPlanId = [planRow mutableCopy];
    [noPlanId removeObjectForKey:@"plan_id"];
    require(![MPDiskScanWindowController targetedArgumentsForRow:noPlanId mode:@"plans"], "plan row without plan_id refused");

    // MPReviewPane reveals paths in Finder and renders targeted MCP plan rows as trashable while keeping legacy plans read-only.
    MPReviewPane *pane = [[MPReviewPane alloc] initWithFrame:NSMakeRect(0, 0, 820, 400)];
    [pane showApplications:NO];
    NSSegmentedControl *filters = [pane valueForKey:@"filters"];
    filters.selectedSegment = 4; // plans
    [pane reload];
    NSDictionary *legacyPlan = @{@"title":@"旧提案", @"detail":@"只读", @"path":eligiblePath};
    NSDictionary *noPathRow = @{@"title":@"无路径提案", @"detail":@"只读"};
    [pane presentRows:@[planRow, legacyPlan, noPathRow]];
    NSTableView *table = [pane valueForKey:@"table"];
    NSButton *action = [pane valueForKey:@"action"], *reveal = [pane valueForKey:@"reveal"];
    require(!action.hidden && [action.title isEqual:@"移入废纸篓…"] && !reveal.hidden,
            "targeted MCP plan shows trash and reveal buttons");
    [table selectRowIndexes:[NSIndexSet indexSetWithIndex:1] byExtendingSelection:NO];
    require(action.hidden && !reveal.hidden, "legacy plan stays read-only with reveal button");
    [table selectRowIndexes:[NSIndexSet indexSetWithIndex:2] byExtendingSelection:NO];
    require(action.hidden && reveal.hidden, "row without absolute path hides reveal button");
    puts("PASS cleanup candidates in Tab 0, summary_insight, targeted MCP plans and Finder reveal");
}

int main(int argc,const char *argv[]) {
    @autoreleasepool {
        require(argc==2,"arguments");
        base=@(argv[1]);
        [NSApplication sharedApplication];
        TestWorkspace *c=[[TestWorkspace alloc] initWithInitialVolume:@"/"];
        exercise(c);
        testSettings(c);
        testTargetedViews(c);
        testApplicationTags();
        testProtection(c);
        testCleanupSuggestionsAndActions(c);
        [c.window close];
    }
}
