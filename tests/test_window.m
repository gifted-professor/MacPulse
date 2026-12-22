#import "MPDiskScanWindowController.h"
#import "MPScanSnapshot.h"
#import "MPSettings.h"
#include <assert.h>

@interface MPDiskScanWindowController (TestCalls)
- (void)handleScanButtonClick;
- (void)submitFollowUpQuestion;
- (void)volumeChanged:(id)sender;
- (void)setExecuting:(BOOL)busy;
- (NSString *)cachedScanPath;
- (NSString *)selectedModelId;
- (NSUserDefaults *)modelDefaults;
- (void)processTrashItems:(NSArray<NSDictionary *> *)items index:(NSUInteger)i
                     done:(NSMutableArray *)done problems:(NSMutableArray *)problems;
@end

/* Stands in for the preferences, so that nothing is written outside this process. */
@interface MemoryDefaults : NSObject
@property (nonatomic) id saved;
@property (nonatomic) NSUInteger writes;
@end
@implementation MemoryDefaults
- (NSString *)stringForKey:(NSString *)key {
    assert([key isEqual:@"diskScanModelId"]);
    return [_saved isKindOfClass:NSString.class] ? _saved : nil;
}
- (void)setObject:(id)value forKey:(NSString *)key {
    assert([key isEqual:@"diskScanModelId"]);
    _saved = value;
    ++_writes;
}
@end

static NSString *base;
static MemoryDefaults *defaults;
@interface FixtureController : MPDiskScanWindowController
@end
@implementation FixtureController
- (NSString *)selectedVolumePath { return [base stringByAppendingPathComponent:@"test-volume"]; }
- (NSString *)cachedScanPath { return [base stringByAppendingPathComponent:@"test-cache/last_scan_latest.json"]; }
- (NSString *)trashLogPath { return [base stringByAppendingPathComponent:@"test-cache/trash.jsonl"]; }
- (void)populateVolumesSelecting:(NSString *)volume { (void)volume; }
- (NSUserDefaults *)modelDefaults { return (NSUserDefaults *)defaults; }
- (NSString *)resolveScriptNamed:(NSString *)script {
    if ([script isEqual:@"safe_executor.py"])
        return [NSFileManager.defaultManager.currentDirectoryPath stringByAppendingPathComponent:@"scanner/safe_executor.py"];
    assert([script isEqual:@"smart_disk_scan.py"]);
    return [NSFileManager.defaultManager.currentDirectoryPath stringByAppendingPathComponent:@"tests/window_fixture.py"];
}
@end

static void spin(double seconds) {
    [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:seconds]];
}

/* Chooses an entry the way a click does, including its action. */
static void choose(NSPopUpButton *popup, NSString *title) {
    NSInteger i = [popup indexOfItemWithTitle:title];
    assert(i >= 0);
    [popup.menu performActionForItemAtIndex:i];
    assert([popup.titleOfSelectedItem isEqual:title]);
}

static void testModels(void) {
    NSArray *titles = @[@"Gemini 4 Hydrogen (在线)", @"Gemini 4 Neon (深度)", @"Gemini 4 Carbon (旗舰)",
                        @"离线规则模式", @"Codex · GPT-6.3-Astra", @"Claude Code · 无持久化"];
    NSArray *models = @[@"agy/gemini-4-hydrogen", @"agy/gemini-4-neon", @"agy/gemini-4-carbon",
                        @"rules-only", @"codex/gpt-6.3-astra", @"claude/claude-opus-5-5"];
    defaults = [MemoryDefaults new];
    FixtureController *c = [[FixtureController alloc] initWithInitialVolume:@"/"];
    NSPopUpButton *popup = [c valueForKey:@"modelPopup"];
    NSInteger offline = (NSInteger)[models indexOfObject:@"rules-only"];
    assert([popup.itemTitles isEqual:titles] && popup.indexOfSelectedItem == offline);
    assert([[c selectedModelId] isEqual:MP_DISK_SCAN_MODEL_DEFAULT] && !defaults.writes);
    for (NSUInteger i = 0; i < titles.count; ++i) {
        choose(popup, titles[i]);
        assert([[c selectedModelId] isEqual:models[i]] && [defaults.saved isEqual:models[i]]);
        FixtureController *next = [[FixtureController alloc] initWithInitialVolume:@"/"];
        assert([[next selectedModelId] isEqual:models[i]]);
        assert([[[next valueForKey:@"modelPopup"] titleOfSelectedItem] isEqual:titles[i]]);
        [next.window close];
    }
    for (id stale in @[@"gemini-3.5-flash-lite", @"", @7]) {
        defaults.saved = stale;
        FixtureController *next = [[FixtureController alloc] initWithInitialVolume:@"/"];
        assert([[next selectedModelId] isEqual:@"rules-only"] && [defaults.saved isEqual:stale]);
        assert([[next valueForKey:@"modelPopup"] indexOfSelectedItem] == offline);
        [next.window close];
    }
    assert(defaults.writes == titles.count);
    [c.window close];
    NSLog(@"PASS model list, last choice restored, retired model falls back to the default");
}

/* Hold completions until the test responds. No menu tracking, sheets or real context helpers. */
@interface ContextFixture : FixtureController
@property (nonatomic, copy) NSArray *arguments;
@property (nonatomic, copy) NSDictionary *input;
@property (nonatomic, copy) void (^reply)(NSDictionary *, NSString *);
@property (nonatomic) NSMenu *shownMenu;
@property (nonatomic) NSAlert *shownAlert;
@property (nonatomic, copy) void (^answer)(NSModalResponse);
@end

@implementation ContextFixture
- (void)runHelper:(NSString *)name args:(NSArray<NSString *> *)args input:(NSDictionary *)input
          busyMsg:(NSString *)busyMsg done:(void (^)(NSDictionary *, NSString *))done {
    assert([name isEqual:@"smart_disk_scan.py"] && busyMsg.length && done && !_reply);
    self.arguments = args;
    self.input = input;
    self.reply = done;
}
- (void)presentContextMenu:(NSMenu *)menu {
    assert(!_shownMenu && !_reply);
    self.shownMenu = menu;
}
- (void)presentContextAlert:(NSAlert *)alert completion:(void (^)(NSModalResponse))completion {
    assert(!_shownAlert && !_reply);
    self.shownAlert = alert;
    self.answer = completion;
}
- (void)respond:(NSModalResponse)response {
    assert(_shownAlert && !_reply);
    void (^answer)(NSModalResponse) = self.answer;
    self.shownAlert = nil;
    self.answer = nil;
    if (answer) answer(response);
}
- (void)finish:(NSDictionary *)result problem:(NSString *)problem {
    assert(_reply);
    void (^done)(NSDictionary *, NSString *) = self.reply;
    self.reply = nil;
    self.arguments = nil;
    self.input = nil;
    done(result, problem);
    assert(!_reply);
}
- (NSMenu *)openContext:(NSDictionary *)status problem:(NSString *)problem {
    assert(!_reply && !_shownAlert);
    self.shownMenu = nil;
    NSView *button = [self valueForKey:@"contextBtn"];
    assert(button.window == self.window && [button.accessibilityLabel containsString:@"调研"]);
    BOOL pressed = [button accessibilityPerformPress];
    assert(pressed && !_shownMenu && [_arguments isEqual:@[@"context-status"]] && !_input);
    [self finish:status problem:problem];
    return _shownMenu;
}
@end

static NSArray *menuTitles(NSMenu *menu) {
    NSMutableArray *titles = [NSMutableArray array];
    for (NSMenuItem *item in menu.itemArray) if (!item.isSeparatorItem) [titles addObject:item.title];
    return titles;
}

static void selectCommand(NSMenu *menu, NSString *title) {
    NSMenuItem *item = [menu itemWithTitle:title];
    assert(item.enabled && item.action);
    [menu performActionForItemAtIndex:[menu indexOfItem:item]];
}

// NSNumber equality alone treats integer 1 and JSON true as interchangeable.
static NSData *consentJSON(NSDictionary *consent) {
    return [NSJSONSerialization dataWithJSONObject:consent options:NSJSONWritingSortedKeys error:NULL];
}

static void testContext(void) {
    defaults = [MemoryDefaults new];
    ContextFixture *c = [[ContextFixture alloc] initWithInitialVolume:@"/"];
    NSDictionary *sources = @{@"antigravity":@NO, @"codex":@YES, @"claude":@NO, @"session_mesh":@YES};
    NSDictionary *consent = @{@"schema_version":@1, @"allow_project_discovery":@YES, @"allow_session_read":@YES,
                              @"allow_cloud_summary":@YES, @"allow_mcp_context":@NO, @"sources":sources,
                              @"include_archived":@YES, @"include_memories":@NO, @"retention_days":@37,
                              @"excluded_paths":@[@"/LOCAL_ONLY"]};
    NSArray *memories = @[
        @{@"id":@"mem_0000000000000001", @"status":@"active", @"display_path":@"~/A", @"intent":@"keep_long_term", @"note":@"LOCAL_ONLY"},
        @{@"id":@"mem_0000000000000002", @"status":@"active", @"display_path":@"~/B", @"intent":@"plan_archive", @"note":@"LOCAL_ONLY"}
    ];
    NSDictionary *profile = @{@"recent_sessions":@[@{@"title":@"PREVIEW_OK"}]};
    NSDictionary *status = @{@"ok":@YES, @"consent":consent, @"memories":memories,
                             @"outbound_preview":@{@"allowed":@YES, @"payload":@{@"work_profile":profile, @"items":@[]}}};
    NSArray *keys = @[@"allow_project_discovery", @"allow_session_read", @"allow_cloud_summary", @"allow_mcp_context",
                      @"antigravity", @"codex", @"claude", @"session_mesh"];
    NSString *sourceMenu = @"会话数据源", *previewTitle = @"预览发送给 AI 的脱敏画像…";
    NSString *manage = @"查看/管理个人记忆…", *purge = @"清除全部上下文索引缓存";
    NSArray *titles = @[@"允许发现本机项目与标题", @"允许按需读取会话片段", @"允许发送脱敏摘要给云模型", @"允许向外部 MCP 暴露关联计数",
                        sourceMenu, previewTitle, manage, purge];
    NSArray *sourceTitles = @[@"Antigravity", @"Codex", @"Claude Code", @"SessionMesh"];
    for (NSUInteger i = 0; i < keys.count; ++i) {
        NSMenu *menu = [c openContext:status problem:nil];
        NSMenu *submenu = [menu itemWithTitle:sourceMenu].submenu;
        assert([menuTitles(menu) isEqual:titles] && [menuTitles(submenu) isEqual:sourceTitles]);
        BOOL source = i >= 4;
        NSString *key = keys[i], *title = source ? sourceTitles[i-4] : titles[i];
        NSMenu *target = source ? submenu : menu;
        BOOL on = [(source ? sources : consent)[key] boolValue];
        assert([target itemWithTitle:title].state == (on ? NSControlStateValueOn : NSControlStateValueOff));
        selectCommand(target, title);
        NSMutableDictionary *expected = [consent mutableCopy];
        if (source) {
            NSMutableDictionary *changed = [sources mutableCopy];
            changed[key] = on ? @NO : @YES;
            expected[@"sources"] = changed;
        } else expected[key] = on ? @NO : @YES;
        assert(([c.arguments isEqual:@[@"context-consent", @"--json-stdin"]]));
        assert([consentJSON(c.input) isEqual:consentJSON(expected)]);
        [c finish:@{@"ok":@YES, @"consent":expected} problem:nil];
    }

    selectCommand([c openContext:status problem:nil], previewTitle);
    NSScrollView *scroll = (NSScrollView *)c.shownAlert.accessoryView;
    assert([scroll isKindOfClass:NSScrollView.class]);
    NSTextView *preview = (NSTextView *)scroll.documentView;
    assert([preview isKindOfClass:NSTextView.class] && !preview.editable);
    assert([preview.string containsString:@"PREVIEW_OK"] && ![preview.string containsString:@"LOCAL_ONLY"]);
    [c respond:NSAlertFirstButtonReturn];

    selectCommand([c openContext:status problem:nil], manage);
    [c respond:NSAlertFirstButtonReturn];
    assert(!c.reply && !c.shownAlert);
    selectCommand([c openContext:status problem:nil], manage);
    assert(([[c.shownAlert.buttons valueForKey:@"title"] isEqual:@[@"关闭", @"撤销所选", @"清空全部…"]]));
    NSPopUpButton *picker = nil;
    for (NSView *view in c.shownAlert.accessoryView.subviews)
        if ([view isKindOfClass:NSPopUpButton.class]) picker = (NSPopUpButton *)view;
    assert(picker.numberOfItems == 2);
    [picker selectItemAtIndex:1];
    [c respond:NSAlertSecondButtonReturn];
    assert(([c.arguments isEqual:@[@"memory", @"--action", @"revoke", @"--id", memories[1][@"id"], @"--confirmed"]] && !c.input));
    [c finish:@{@"ok":@YES, @"revoked":@[memories[1]]} problem:nil];

    // Neither kind of purge may start until its own confirmation is accepted.
    for (NSNumber *personal in @[@YES, @NO]) {
        for (NSNumber *confirm in @[@NO, @YES]) {
            selectCommand([c openContext:status problem:nil], personal.boolValue ? manage : purge);
            if (personal.boolValue) [c respond:NSAlertThirdButtonReturn];
            assert(c.shownAlert.buttons.count == 2 && !c.reply);
            [c respond:confirm.boolValue ? NSAlertSecondButtonReturn : NSAlertFirstButtonReturn];
            if (!confirm.boolValue) { assert(!c.reply); continue; }
            NSArray *args = personal.boolValue ? @[@"memory", @"--action", @"purge", @"--confirmed"] : @[@"context-purge"];
            assert([c.arguments isEqual:args] && !c.input);
            [c finish:@{@"ok":@YES} problem:nil];
        }
    }

    // A missing grant or failed save must not leave a switch on at the next open.
    NSDictionary *sparse = @{@"ok":@YES, @"consent":@{@"sources":@{}}};
    NSMenu *menu = [c openContext:sparse problem:nil];
    assert([menu itemWithTitle:titles[2]].state == NSControlStateValueOff);
    selectCommand(menu, titles[2]);
    [c finish:nil problem:@"fixture save failed"];
    menu = [c openContext:sparse problem:nil];
    assert(menu && [menu itemWithTitle:titles[2]].state == NSControlStateValueOff);
    NSMenu *failed = [c openContext:nil problem:@"fixture error"];
    assert(!failed && !c.shownAlert);
    for (id invalid in @[NSNull.null, @{@"allow_cloud_summary":@"true"}, @{@"sources":NSNull.null}, @{@"sources":@{@"codex":@1}}]) {
        failed = [c openContext:@{@"ok":@YES, @"consent":invalid} problem:nil];
        assert(!failed && !c.shownAlert);
    }
    [c.window close];
    NSLog(@"PASS eight independent consent switches, private preview, selected revocation, purge confirmations and invalid status");
}

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        assert(argc == 2);
        base = [NSString stringWithUTF8String:argv[1]];
        [NSApplication sharedApplication];
        testModels();
        testContext();
        defaults = [MemoryDefaults new];
        FixtureController *c = [[FixtureController alloc] initWithInitialVolume:@"/"];
        choose([c valueForKey:@"modelPopup"], @"离线规则模式");
        assert([[c selectedModelId] isEqual:@"rules-only"]);
        [c handleScanButtonClick];
        [c handleScanButtonClick]; // cancel before output
        [c handleScanButtonClick]; // new generation
        NSDate *end = [NSDate dateWithTimeIntervalSinceNow:8];
        while ([[c valueForKey:@"isScanning"] boolValue] && end.timeIntervalSinceNow > 0) spin(0.02);
        assert([[c valueForKey:@"resultIsLive"] boolValue]);
        NSDictionary *result = [c valueForKey:@"currentResult"];
        assert([result[@"items"] count] == 1);
        assert(MPScanItemUnchanged([result[@"items"] firstObject]));
        assert([result[@"ai"][@"mode"] isEqual:@"rules_only"]);
        assert(![[[c valueForKey:@"summaryLbl"] stringValue] containsString:@"AI 分析未完成"]);   // It was not asked for.
        [[c valueForKey:@"qaInput"] setStringValue:@"离线提问"];
        [c submitFollowUpQuestion];
        assert(![c valueForKey:@"askTask"]);
        [c setExecuting:YES];
        [c handleScanButtonClick];
        assert(![c valueForKey:@"scanTask"]);
        // An obsolete, overly permissive result must fail the fresh Python
        // check for every path. Use only the test volume and an isolated log.
        NSMutableDictionary *stale = [[result[@"items"] firstObject] mutableCopy];
        [stale addEntriesFromDictionary:@{@"tier":@"safe", @"can_trash":@YES, @"recommended_action":@"trash"}];
        NSMutableArray *done = [NSMutableArray array], *skipped = [NSMutableArray array];
        [c processTrashItems:@[stale, stale] index:0 done:done problems:skipped];
        end = [NSDate dateWithTimeIntervalSinceNow:15];
        while ([[c valueForKey:@"isExecuting"] boolValue] && end.timeIntervalSinceNow > 0) spin(0.02);
        assert(![[c valueForKey:@"isExecuting"] boolValue]);
        assert(skipped.count == 2 && !done.count && MPScanItemUnchanged(stale));
        NSString *log = [NSString stringWithContentsOfFile:c.trashLogPath encoding:NSUTF8StringEncoding error:NULL];
        assert([log componentsSeparatedByString:@"skipped"].count == 3 && ![log containsString:@"trashed"]);
        NSLog(@"PASS two stale batch permissions denied, file preserved and decisions recorded");
        for (NSValue *v in @[[NSValue valueWithSize:NSMakeSize(760, 600)], [NSValue valueWithSize:NSMakeSize(1180, 820)]]) {
            [c.window setContentSize:v.sizeValue];
            [c.window.contentView layoutSubtreeIfNeeded];
            assert([[[c valueForKey:@"listDocView"] subviews] count] > 0);
        }
        [c volumeChanged:nil];
        spin(0.2);
        assert(![[c valueForKey:@"resultIsLive"] boolValue]);
        assert([c valueForKey:@"currentResult"] != nil);
        assert([[c valueForKey:@"selectableByPath"] count] == 0);
        [c.window close];

        // Verify per-volume SHA-1 cache lookup (sha1("/")[:10] == "42099b4af0") and fallback.
        MPDiskScanWindowController *real = [[MPDiskScanWindowController alloc] initWithInitialVolume:@"/"];
        NSString *cacheDir = [NSHomeDirectory() stringByAppendingPathComponent:@".cache/macpulse"];
        [NSFileManager.defaultManager createDirectoryAtPath:cacheDir withIntermediateDirectories:YES attributes:nil error:NULL];
        NSString *perVol = [cacheDir stringByAppendingPathComponent:@"last_scan_42099b4af0.json"];
        NSString *latest = [cacheDir stringByAppendingPathComponent:@"last_scan_latest.json"];
        [NSFileManager.defaultManager removeItemAtPath:perVol error:NULL];
        assert([[real cachedScanPath] isEqualToString:latest]);
        assert([@"{}" writeToFile:perVol atomically:YES encoding:NSUTF8StringEncoding error:NULL]);
        assert([[real cachedScanPath] isEqualToString:perVol]);
        [NSFileManager.defaultManager removeItemAtPath:perVol error:NULL];
        [real.window close];

        NSLog(@"PASS offscreen AppKit, cancel/restart, identity, offline Q&A, busy state, resize, per-volume SHA-1 cache and cached preview");
    }
    return 0;
}
