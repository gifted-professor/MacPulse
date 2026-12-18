// Quitting the application that holds an item. Every process asked to exit here is a child of this test,
// and a stand-in host delivers the request. No application of the current session is ever contacted.
#import <AppKit/AppKit.h>
#import "MPDiskScanWindowController.h"
#import "MPGracefulQuit.h"
#import "MPReviewPane.h"
#import "MPScanOutline.h"
#import <QuartzCore/QuartzCore.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#include <fcntl.h>
#include <signal.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <unistd.h>

@interface MPDiskScanWindowController (QuitTesting)
- (void)runOffloadItem:(NSDictionary *)item targetVolume:(NSString *)volume archive:(BOOL)archive displayName:(NSString *)name;
- (void)processTrashItems:(NSArray *)items index:(NSUInteger)i done:(NSMutableArray *)done problems:(NSMutableArray *)problems;
- (void)setExecuting:(BOOL)busy;
- (void)reviewRequest:(NSString *)mode row:(NSDictionary *)row;
- (void)runReview:(NSArray *)args interpreter:(NSString *)py targeted:(NSDictionary *)row plan:(NSDictionary *)plan;
- (NSString *)resolvePythonPath;
- (void)applyScanResult:(NSDictionary *)res preliminary:(BOOL)prelim;
- (void)submitFollowUpQuestion;
- (NSString *)selectedModelId;
- (void)changeTab;
- (void)changeScope;
- (void)handleScanButtonClick;
- (void)volumeChanged:(id)sender;
- (void)handlePrescriptionAction:(NSDictionary *)pr;
- (void)runFix:(NSDictionary *)pr args:(NSArray *)args busyMsg:(NSString *)message;
- (NSBundle *)infoBundle;
- (BOOL)reducesTransparency;
- (NSSavePanel *)savePanelTitled:(NSString *)title name:(NSString *)name extension:(NSString *)extension;
- (void)exportMarkdownReport;
@end

/* The pills and cards of the window, which are private to it. */
@protocol ScanControl
@property (nonatomic, assign) BOOL enabled;
@property (nonatomic, copy) NSString *title;
@property (nonatomic, readonly) CGFloat fittingWidth;
@end

static NSString *base, *bundle;
static void require(BOOL ok, const char *msg) {
    if (!ok) { fprintf(stderr, "FAIL graceful quit: %s\n", msg); exit(1); }
}
static void spin(NSTimeInterval seconds) {
    [NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:seconds]];
}
static BOOL waitUntil(NSTimeInterval seconds, BOOL (^ready)(void)) {
    NSDate *end = [NSDate dateWithTimeIntervalSinceNow:seconds];
    while (!ready() && end.timeIntervalSinceNow > 0) spin(0.01);
    return ready();
}

/* ---- processes that hold a file until their pipe closes ---- */
typedef struct { pid_t pid; int keep; } holder_t;
static int hold(const char *file) {
    int fd = open(file, O_RDONLY);
    char byte;
    if (fd < 0 || write(STDOUT_FILENO, "r", 1) != 1) return 1;
    while (read(STDIN_FILENO, &byte, 1) > 0) {}
    return 0;
}
static holder_t startHolder(NSString *executable, NSString *file) {
    int in[2], out[2];
    require(!pipe(in) && !pipe(out), "pipe");
    fcntl(in[1], F_SETFD, FD_CLOEXEC);
    const char *exe = executable.fileSystemRepresentation, *path = file.fileSystemRepresentation;
    pid_t pid = fork();
    if (!pid) {
        dup2(in[0], 0);
        dup2(out[1], 1);
        close(in[0]); close(out[0]); close(out[1]);
        execl(exe, exe, "--hold", path, NULL);
        _exit(127);
    }
    close(in[0]); close(out[1]);
    char byte = 0;
    require(pid > 0 && read(out[0], &byte, 1) == 1 && byte == 'r', "holder started");
    close(out[0]);
    return (holder_t){pid, in[1]};
}
static void release(holder_t *h) {
    if (h->keep >= 0) close(h->keep);
    h->keep = -1;
    if (h->pid > 0) waitpid(h->pid, NULL, 0);
    h->pid = 0;
}
static BOOL alive(holder_t h) { return h.pid > 0 && kill(h.pid, 0) == 0; }
static NSString *installCopy(NSString *relative) {
    NSString *path = [bundle stringByAppendingPathComponent:relative];
    NSFileManager *fm = NSFileManager.defaultManager;
    [fm createDirectoryAtPath:path.stringByDeletingLastPathComponent withIntermediateDirectories:YES attributes:nil error:NULL];
    require([fm copyItemAtPath:NSProcessInfo.processInfo.arguments[0] toPath:path error:NULL], "fixture executable");
    return path;
}

/* ---- hosts ---- */
@interface ScriptedHost : MPQuitHost
@property (nonatomic) BOOL ordinary, accepts;
@property (nonatomic) NSMutableSet *live;
@property (nonatomic) NSMutableArray *asked;
@property (nonatomic, copy) void (^onQuit)(NSString *bundle);
@end
@implementation ScriptedHost
- (instancetype)init {
    if ((self = [super init])) { _ordinary = _accepts = YES; _live = [NSMutableSet set]; _asked = [NSMutableArray array]; }
    return self;
}
- (BOOL)canQuitBundle:(NSString *)b { return _ordinary; }
- (BOOL)requestQuit:(NSString *)b { [_asked addObject:b]; if (_onQuit) _onQuit(b); return _accepts; }
- (NSSet *)processesInBundle:(NSString *)b { return [_live copy]; }
- (BOOL)isAlive:(NSNumber *)pid { return [_live containsObject:pid]; }
@end

/* Real process listing, controlled quit request. */
@interface ChildHost : MPQuitHost
@property (nonatomic) NSMutableArray *asked;
@property (nonatomic, copy) void (^onQuit)(void);
@end
@implementation ChildHost
- (BOOL)canQuitBundle:(NSString *)b { return [b isEqual:bundle]; }
- (BOOL)requestQuit:(NSString *)b { [_asked addObject:b]; if (_onQuit) _onQuit(); return YES; }
@end

static void testStateMachine(void) {
    MPGracefulQuit *limits = [MPGracefulQuit new];
    require(limits.interval >= 0.25 && limits.interval <= 0.5 && limits.limit == 10, "defaults");
    limits.limit = 600; limits.interval = 30;
    require(limits.limit == 10 && limits.interval == 0.5, "limits cannot be raised");
    limits.interval = 0.01;
    require(limits.interval == 0.25, "no busy polling");

    MPQuitResult (^run)(ScriptedHost *, NSTimeInterval, void (^)(void (^)(BOOL)), NSTimeInterval *) =
        ^(ScriptedHost *host, NSTimeInterval limit, void (^verify)(void (^)(BOOL)), NSTimeInterval *took) {
        MPGracefulQuit *q = [[MPGracefulQuit alloc] initWithHost:host];
        q.interval = 0.25;
        q.limit = limit;
        __block NSInteger result = -1, calls = 0;
        __block CFAbsoluteTime last = CFAbsoluteTimeGetCurrent(), stall = 0;
        CFAbsoluteTime start = CFAbsoluteTimeGetCurrent();
        [q quit:@[@"/Applications/A.app"] verify:verify progress:nil done:^(MPQuitResult r) { result = r; ++calls; }];
        double entry = CFAbsoluteTimeGetCurrent() - start;
        require(waitUntil(12, ^BOOL{
            CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
            stall = MAX(stall, now - last);
            last = now;
            return result >= 0;
        }), "always finishes");
        double elapsed = CFAbsoluteTimeGetCurrent() - start;
        if (took) *took = elapsed;
        require(entry < 0.1 && stall < 0.25, "main thread stays responsive");
        spin(0.3);
        require(calls == 1 && !q.running, "finishes once");
        return (MPQuitResult)result;
    };
    __block int checks = 0;
    void (^idle)(void (^)(BOOL)) = ^(void (^reply)(BOOL)) { ++checks; reply(YES); };
    void (^held)(void (^)(BOOL)) = ^(void (^reply)(BOOL)) { ++checks; reply(NO); };

    ScriptedHost *host = [ScriptedHost new];
    [host.live addObjectsFromArray:@[@11, @12]];
    __weak ScriptedHost *weakHost = host;
    host.onQuit = ^(NSString *b) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.3 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            [weakHost.live removeAllObjects]; });
    };
    require(run(host, 5, idle, NULL) == MPQuitReady && checks == 1 && host.asked.count == 1, "clean exit");

    NSTimeInterval took = 0;
    host = [ScriptedHost new];
    [host.live addObjectsFromArray:@[@11, @12]];
    weakHost = host;
    host.onQuit = ^(NSString *b) { [weakHost.live removeObject:@11]; };
    checks = 0;
    require(run(host, 1, idle, &took) == MPQuitTimedOut && !checks && took >= 1 && took < 2, "a remaining helper blocks");
    require(host.asked.count == 1, "asked once, never again");

    host = [ScriptedHost new];
    checks = 0;
    require(run(host, 1, held, NULL) == MPQuitTimedOut && checks > 1, "open handles block");
    require(run(host, 1, ^(void (^reply)(BOOL)) {}, NULL) == MPQuitTimedOut, "a check without an answer");
    weakHost = host;
    require(run(host, 1, ^(void (^reply)(BOOL)) { [weakHost.live addObject:@99]; reply(YES); }, NULL) == MPQuitTimedOut, "relaunch during the check");
    require(run([ScriptedHost new], 0.6, ^(void (^reply)(BOOL)) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.8 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ reply(YES); });
    }, NULL) == MPQuitTimedOut, "a late answer changes nothing");

    checks = 0;
    host = [ScriptedHost new];
    host.ordinary = NO;
    require(run(host, 1, idle, &took) == MPQuitRefused && !host.asked.count && took < 0.3, "system processes receive nothing");
    host = [ScriptedHost new];
    host.accepts = NO;
    require(run(host, 1, idle, NULL) == MPQuitRefused && !checks, "request not delivered");

    MPGracefulQuit *q = [[MPGracefulQuit alloc] initWithHost:[ScriptedHost new]];
    for (id bad in @[@[], @[@7], @[@"a", @"b", @"c", @"d", @"e"]]) require(![q canQuit:bad], "invalid list");
    __block NSInteger result = -1;
    [q quit:@[@"/Applications/A.app"] verify:idle progress:nil done:^(MPQuitResult r) { result = r; }];
    require(q.running, "running");
    [q cancel];
    require(waitUntil(1, ^BOOL{ return result == MPQuitCancelled; }) && !checks, "cancel");
    puts("PASS graceful quit: clean exit, lingering helper, open handles, relaunch, late answer, refusal, cancel, 10 s cap, no blocking");
}

static void testRealHost(NSString *file) {
    MPQuitHost *host = [MPQuitHost new];
    for (NSString *path in @[@"/System/Library/CoreServices/Finder.app", @"/System/Library/CoreServices/Dock.app",
                             @"/Applications/MacPulse.app", @"/nonexistent/None.app", @"/bin/sh", @"relative.app",
                             @"/Applications/../Applications/None.app", bundle])
        require(![host canQuitBundle:path], "not an ordinary running application");
    require(![host processesInBundle:bundle].count, "nothing running yet");
    holder_t mainApp = startHolder([bundle stringByAppendingPathComponent:@"Contents/MacOS/Fixture"], file);
    holder_t helper = startHolder([bundle stringByAppendingPathComponent:@"Contents/Frameworks/Fixture Helper.app/Contents/MacOS/Helper"], file);
    NSSet *both = [NSSet setWithObjects:@(mainApp.pid), @(helper.pid), nil];
    require([[host processesInBundle:bundle] isEqual:both], "main process and helper");
    require(![host canQuitBundle:bundle], "background process is not a GUI application");
    release(&mainApp);
    require([[host processesInBundle:bundle] isEqual:[NSSet setWithObject:@(helper.pid)]], "helper is left");
    require(![host isAlive:[both.allObjects sortedArrayUsingSelector:@selector(compare:)].firstObject] && [host isAlive:@(helper.pid)], "identity by start time");
    release(&helper);
    puts("PASS quit host: system, unknown and background bundles refused, helpers found by path");
}

/* ---- the window ---- */
@interface QuitWindow : MPDiskScanWindowController
@property (nonatomic) NSMutableArray *offered, *hints, *confirmed;
@property (nonatomic) BOOL answer;
@property (nonatomic) ChildHost *host;
@property (nonatomic) NSString *askScript;
@end
@implementation QuitWindow
- (NSString *)selectedVolumePath { return base; }
- (NSString *)cachedScanPath { return [base stringByAppendingPathComponent:@"none"]; }
- (NSString *)trashLogPath { return [base stringByAppendingPathComponent:@"log/trash.jsonl"]; }
- (void)populateVolumesSelecting:(NSString *)volume {}
- (NSString *)selectedModelId { return @"agy/gemini-4-neon"; }
- (NSString *)resolveScriptNamed:(NSString *)name {
    if (self.askScript && [name isEqual:@"smart_disk_scan.py"]) return self.askScript;
    return [NSFileManager.defaultManager.currentDirectoryPath stringByAppendingPathComponent:@"tests/quit_fixture.py"];
}
- (MPGracefulQuit *)makeQuitter {
    MPGracefulQuit *q = [[MPGracefulQuit alloc] initWithHost:self.host];
    q.limit = 5;
    if (!self.host.onQuit) q.limit = 1;
    return q;
}
- (void)askToQuit:(NSArray *)bundles path:(NSString *)path reply:(void (^)(BOOL))reply {
    [self.offered addObject:bundles];
    BOOL yes = self.answer;
    dispatch_async(dispatch_get_main_queue(), ^{ reply(yes); });
}
- (void)showQuitHint:(NSString *)hint { [self.hints addObject:hint]; }
- (void)confirmReview:(NSDictionary *)row plan:(NSDictionary *)plan { [self.confirmed addObject:row]; }
- (void)reset:(BOOL)answer onQuit:(void (^)(void))quit {
    self.offered = [NSMutableArray array];
    self.hints = [NSMutableArray array];
    self.confirmed = [NSMutableArray array];
    self.answer = answer;
    self.host = [ChildHost new];
    self.host.asked = [NSMutableArray array];
    self.host.onQuit = quit;
    [[self valueForKey:@"quitAsked"] removeAllObjects];
    unlink(getenv("MP_QUIT_LOG"));
}
- (void)settle {
    require(waitUntil(90, ^BOOL{ return ![[self valueForKey:@"isExecuting"] boolValue] && ![self valueForKey:@"reviewTask"]; }), "window settles");
}
- (NSString *)status { return [[self valueForKey:@"statusLbl"] stringValue]; }
@end
static NSArray *calls(void) {
    NSString *log = [NSString stringWithContentsOfFile:@(getenv("MP_QUIT_LOG")) encoding:NSUTF8StringEncoding error:NULL];
    NSMutableArray *verbs = [NSMutableArray array];
    for (NSString *line in [log componentsSeparatedByString:@"\n"]) if (line.length) [verbs addObject:[line componentsSeparatedByString:@" "][0]];
    return verbs;
}
static NSDictionary *itemFor(NSString *path, NSString *action) {
    struct stat st;
    require(!lstat(path.fileSystemRepresentation, &st), "fixture file");
    long long (^ns)(struct timespec) = ^(struct timespec t) { return (long long)t.tv_sec * 1000000000 + t.tv_nsec; };
    BOOL trash = [action isEqual:@"trash"];
    return @{@"path":path, @"physical_bytes":@4096, @"size_human":@"4 KiB", @"is_dir":@NO, @"partial":@NO,
        @"tier":trash ? @"safe" : @"review", @"can_trash":@(trash), @"can_offload":@(!trash), @"recommended_action":action,
        @"identity":@{@"device":@((long long)st.st_dev), @"inode":@((long long)st.st_ino), @"mode":@(st.st_mode),
                      @"mtime_ns":@(ns(st.st_mtimespec)), @"ctime_ns":@(ns(st.st_ctimespec))},
        @"safety":@{@"hard_protected":@NO, @"active_procs":@[], @"symlink_refs":@[], @"launchd_refs":@[]}};
}
static NSString *newFile(NSString *name) {
    NSString *path = [base stringByAppendingPathComponent:name];
    require([@"fixture" writeToFile:path atomically:NO encoding:NSUTF8StringEncoding error:NULL], "write fixture");
    return path;
}

static void testWindow(NSString *exe, NSString *helperExe) {
    QuitWindow *w = [[QuitWindow alloc] initWithInitialVolume:@"/"];
    [w setValue:@YES forKey:@"resultIsLive"];
    NSString *film = newFile(@"film.mov");
    NSDictionary *item = itemFor(film, @"move_external");
    __block holder_t a = startHolder(exe, film), b = {0, -1};
    void (^offload)(NSDictionary *) = ^(NSDictionary *what) {
        [w runOffloadItem:what targetVolume:@"/Volumes/Fixture" archive:NO displayName:@"film"];
        require([[w valueForKey:@"isExecuting"] boolValue], "operation started");
        [w settle];
    };

    [w reset:NO onQuit:nil];
    offload(item);
    require([calls() isEqual:@[@"offload", @"blockers"]] && [w.offered isEqual:@[@[bundle]]], "held by one application");
    require(!w.host.asked.count && !w.hints.count && alive(a) && [w.status containsString:@"占用"], "skip leaves everything alone");

    [w reset:YES onQuit:^{ release(&a); }];
    offload(item);
    require([calls() isEqual:@[@"offload", @"blockers", @"blockers", @"offload"]] && w.host.asked.count == 1, "full check, quit, full check, retry");
    require([[w valueForKey:@"doneStatuses"][film] isEqual:@"已搬外接盘"] && !w.hints.count, "continued");
    [[w valueForKey:@"doneStatuses"] removeAllObjects];

    a = startHolder(exe, film);
    [w reset:YES onQuit:nil];
    offload(item);
    require([calls() isEqual:@[@"offload", @"blockers"]] && alive(a), "unsaved work keeps the application running");
    require(w.hints.count == 1 && [w.hints[0] containsString:@"请手动保存后退出该应用再试"], "hint after the time limit");
    require(![w valueForKey:@"doneStatuses"][film] && ![w valueForKey:@"quitter"], "aborted");
    require(![w.status containsString:@"还剩"] && [w.status containsString:@"搬移中断"], "the countdown gives way to the outcome");

    b = startHolder(helperExe, film);
    [w reset:YES onQuit:^{ release(&a); }];
    offload(item);
    require([calls() isEqual:@[@"offload", @"blockers"]] && alive(b) && w.hints.count == 1, "helper still running, item stays locked");
    release(&b);

    a = startHolder(NSProcessInfo.processInfo.arguments[0], film);     // Outside any bundle.
    [w reset:YES onQuit:^{ require(NO, "must not be asked"); }];
    offload(item);
    require(!w.offered.count && w.hints.count == 1 && alive(a), "a command line tool is never asked to quit");
    b = startHolder(exe, film);
    [w reset:YES onQuit:^{ require(NO, "must not be asked"); }];
    offload(item);
    require(!w.offered.count && w.hints.count == 1 && alive(b), "quitting one of two holders would be pointless");
    release(&a);

    NSString *late = newFile(@"late.mov");
    a = startHolder(exe, late);
    [w reset:YES onQuit:nil];
    offload(itemFor(late, @"move_external"));
    require([calls() isEqual:@[@"offload"]] && !w.offered.count, "no automatic retry once a destination exists");
    release(&a); release(&b);
    puts("PASS offload: skip, quit and continue, time limit, helper, foreign holder, no retry after copying began");

    NSString *one = newFile(@"one.zip"), *two = newFile(@"two.zip");
    void (^trash)(void) = ^{
        NSArray *items = @[itemFor(one, @"trash"), itemFor(two, @"trash")];
        [w setExecuting:YES];
        [w processTrashItems:items index:0 done:[NSMutableArray array] problems:[NSMutableArray array]];
        [w settle];
        require([w.status containsString:@"跳过 2 项"] && !access(one.fileSystemRepresentation, F_OK) &&
                !access(two.fileSystemRepresentation, F_OK), "files stay");
    };
    a = startHolder(exe, one); b = startHolder(exe, two);
    [w reset:NO onQuit:nil];
    trash();
    require(w.offered.count == 1 && [calls() isEqual:@[@"preflight-trash", @"blockers", @"preflight-trash", @"blockers"]], "one question per application");
    [w reset:YES onQuit:^{ release(&a); release(&b); }];
    trash();
    require(w.offered.count == 1 && w.host.asked.count == 1 && !w.hints.count &&
            [calls() isEqual:@[@"preflight-trash", @"blockers", @"blockers", @"preflight-trash", @"preflight-trash"]], "batch goes on");
    NSString *log = [NSString stringWithContentsOfFile:w.trashLogPath encoding:NSUTF8StringEncoding error:NULL];
    require([log containsString:@"文件已变化"] && ![log containsString:@"trashed"], "identity is compared again after the retry");
    puts("PASS batch trash: asked once per application, refused item checked again, changed file kept");

    a = startHolder(exe, one);
    setenv("MP_QUIT_ROW", one.fileSystemRepresentation, 1);
    setenv("MP_QUIT_APP", bundle.fileSystemRepresentation, 1);
    MPReviewPane *review = [w valueForKey:@"review"];
    [review showApplications:NO];
    [(NSSegmentedControl *)[review valueForKey:@"filters"] setSelectedSegment:5];
    [review reload];
    [w settle];
    NSButton *action = [review valueForKey:@"action"];
    require(action.hidden && [review selectPath:one] && !action.hidden && [action.title isEqual:@"优雅退出并继续…"], "blocked row offers to quit");
    require(![review selectPath:@"/missing"], "unknown row");
    [w reset:YES onQuit:^{ release(&a); }];
    [w reviewRequest:@"review" row:review.current];
    [w settle];
    require([calls() isEqual:@[@"blockers", @"blockers", @"render_intermediates"]] && w.confirmed.count == 1 &&
            [w.confirmed[0][@"path"] isEqual:one] && [w.confirmed[0][@"eligible"] isEqual:@YES], "fresh row goes to the usual confirmation");
    require([action.title isEqual:@"移入废纸篓…"], "row is free");

    a = startHolder(exe, one);                                          // The host was opened again meanwhile.
    NSArray *args = @[[w resolveScriptNamed:@""], @"trash-targeted", @"--kind", @"render_intermediates", @"--source", one];
    [w reset:YES onQuit:^{ release(&a); }];
    [w runReview:args interpreter:w.resolvePythonPath targeted:review.current plan:nil];
    [w settle];
    require([[calls() subarrayWithRange:NSMakeRange(0, 4)] isEqual:@[@"trash-targeted", @"blockers", @"blockers", @"trash-targeted"]], "targeted item continues");
    a = startHolder(exe, one);
    require([review selectPath:one], "row after the listing was read again");
    [w reset:YES onQuit:nil];
    [w runReview:args interpreter:w.resolvePythonPath targeted:review.current plan:nil];
    require(waitUntil(90, ^BOOL{ return [w.status containsString:@"还剩"]; }) && ![[w valueForKey:@"statusBar"] isHidden], "countdown");
    [w settle];
    require([[w valueForKey:@"statusBar"] isHidden] && ![w.status containsString:@"还剩"] && w.hints.count == 1, "the bar leaves with the time limit");
    release(&a);
    [w reset:YES onQuit:^{ require(NO, "must not be asked"); }];
    [w runReview:@[args[0], @"restore-unknown"] interpreter:w.resolvePythonPath targeted:nil plan:nil];
    [w settle];
    require(!w.offered.count, "other operations do not offer it");
    puts("PASS review pane: blocked row, fresh listing before confirmation, targeted retry");

    /* Whoever leaves the list before it is back must never find a Trash confirmation on returning. */
    NSSegmentedControl *tabs = [w valueForKey:@"tabs"];
    void (^open)(NSInteger) = ^(NSInteger segment) {
        [(NSSegmentedControl *)[review valueForKey:@"filters"] setSelectedSegment:segment];
        [review reload];
    };
    void (^go)(NSInteger) = ^(NSInteger tab) { tabs.selectedSegment = tab; [w changeTab]; };
    for (int way = 0; way < 4; ++way) {
        a = startHolder(exe, one);
        go(2);
        open(5);
        [w settle];
        require([review selectPath:one], "blocked row listed");
        [w reset:YES onQuit:^{ release(&a); }];
        [w reviewRequest:@"review" row:review.current];
        require(waitUntil(90, ^BOOL{ return [w valueForKey:@"resumeReview"] != nil; }) && [w valueForKey:@"reviewTask"] && !w.confirmed.count,
                "list is being read again");
        if (way == 0) { open(0); require(![w valueForKey:@"reviewTask"], "move has no task"); }
        if (way == 1) go(0);
        if (way == 2) go(1);
        if (way == 3) [review reload];                                  // Same list, but asked for by the user.
        require(![w valueForKey:@"resumeReview"] && ![w valueForKey:@"resumeTask"], "forgotten at once");
        [w settle];
        if (way == 1 || way == 2) go(2);
        open(5);
        [w settle];
        require([review selectPath:one] && [review.current[@"eligible"] isEqual:@YES] && !w.confirmed.count, "no confirmation without a click");
        [w reviewRequest:@"review" row:review.current];
        require(w.confirmed.count == 1, "a click still confirms");
    }
    puts("PASS review pane: changing the view, page or list drops a pending confirmation");

    NSSearchField *search = [review valueForKey:@"search"];
    NSTextField *notice = [review valueForKey:@"notice"];
    NSDictionary *app = @{@"title":@"Gone", @"detail":@"", @"path":@"/Applications/Gone.app", @"library":@YES};
    go(1);
    [w settle];
    void (^fill)(void) = ^{
        [review presentRows:@[app]];
        search.stringValue = @"Gone";
        [review presentNotice:@"旧提示"];
        require([review.current isEqual:app], "old row");
    };
    fill();
    [review refresh];
    require(!review.current && !search.stringValue.length && !notice.stringValue.length && !notice.toolTip.length, "refresh clears rows, filter and notice at once");
    [w settle];
    fill();
    [w reset:NO onQuit:nil];
    [w runReview:@[args[0], @"uninstall"] interpreter:w.resolvePythonPath targeted:nil plan:@{@"review_token":@"t"}];
    require(waitUntil(90, ^BOOL{ return ![[w valueForKey:@"isExecuting"] boolValue]; }), "uninstalled");
    require(!review.current && !search.stringValue.length && !notice.stringValue.length, "the uninstalled application is gone at once");
    [w settle];
    require([calls() isEqual:@[@"uninstall", @"refresh"]], "graph rebuilt once, not interrupted by the old row");
    [w.window close];
    puts("PASS review pane: uninstalling clears the old row, filter and notice before the graph is rebuilt");
}

static NSDictionary *scanWith(NSDictionary *ai, NSArray *trace) {
    return @{@"schema_version":@4, @"items":@[], @"volume":@{@"avail_human":@"1 GB"}, @"stats":@{}, @"headline":@"标题", @"summary":@"规则摘要",
             @"ai":ai, @"agent_trace":trace};
}

static void testAnalysisState(void) {
    QuitWindow *w = [[QuitWindow alloc] initWithInitialVolume:@"/"];
    NSString *(^shown)(NSString *) = ^(NSString *name) { return [[w valueForKey:name] stringValue]; };
    NSArray *trace = @[@{@"kind":@"thought", @"message":@"先看缓存"}, @{@"kind":@"tool", @"tool":@"query_tree", @"target":@"~/Library", @"finding":@"3 项"}];
    NSString *unfinished = @"本地扫描已完成 · AI 分析未完成（已保留本地探针与规则核定）", *model = @"agy/gemini-4-hydrogen";
    NSMutableString *longText = [NSMutableString string];
    for (int i = 0; i < 200; ++i) [longText appendString:@"😀"];
    NSArray *failed = @[   /* ai, text that must be shown */
        @[@{@"requested_model":model, @"mode":@"offline_rules", @"ok":@NO, @"error":@"模型响应超时", @"errors":@[@"turn2: x"], @"turns":@2, @"tools_called":@3}, @"模型响应超时"],
        @[@{@"requested_model":model, @"mode":@"gemini_agent_v4", @"ok":@NO, @"detail":@"空响应"}, @"空响应"],
        @[@{@"requested_model":model, @"mode":@"offline_rules", @"ok":@NO, @"error_kind":@"invalid_json", @"errors":@[@"turn2: invalid_json"]}, @"模型返回内容无法解析"],
        @[@{@"requested_model":model, @"mode":@"offline_rules", @"ok":@NO, @"error_kind":@"new_kind", @"errors":@[@"turn2: agy: agy_exit_3"]}, @"agy: agy_exit_3"],
        @[@{@"requested_model":model, @"mode":@"offline_rules", @"errors":@[@"turn1: a", @"turn2: gateway: refused;\n agy: agy_timeout"]}, @"gateway: refused; agy: agy_timeout"],
        @[@{@"mode":@"offline_rules", @"error":NSNull.null, @"error_kind":NSNull.null, @"errors":NSNull.null}, @"模型没有返回可用结果"],
        @[@{@"requested_model":model, @"mode":@"offline_rules", @"error":longText}, @"😀…"],
    ];
    for (NSArray *row in failed) for (NSArray *t in @[trace, @[]]) {
        [w applyScanResult:scanWith(row[0], t) preliminary:NO];
        NSString *header = shown(@"traceHeaderLbl"), *summary = shown(@"summaryLbl");
        require([header containsString:unfinished] && [header containsString:row[1]] && ![header containsString:@"侦察已完成"], "failed analysis is named in the trace");
        require([summary hasPrefix:unfinished] && [summary containsString:row[1]] && [summary hasSuffix:@"规则摘要"] && summary.length < 400, "and on the result page");
        require([summary componentsSeparatedByString:@"\n"].count == 2 && [[[w valueForKey:@"summaryLbl"] toolTip] isEqual:summary], "reason on one line");
        require([shown(@"subLbl") containsString:@"AI 分析未完成"], "no model is credited");
        NSTextField *field = [w valueForKey:@"summaryLbl"];
        NSSize need = [field.cell cellSizeForBounds:NSMakeRect(0, 0, NSWidth(field.frame), 2000)];
        require(NSHeight(field.frame) >= MIN(need.height, 42), "both lines fit without another resize");
        NSArray *lines = [w valueForKey:@"traceLines"];
        require(lines.count == t.count + 1 && [lines[0] containsString:row[1]], "probes stay listed below the reason");
        id errors = row[0][@"errors"];
        if ([errors isKindOfClass:NSArray.class])
            require([lines[0] containsString:[[[errors lastObject] componentsSeparatedByString:@": "] lastObject]], "technical detail in the trace");
        [[w valueForKey:@"tabs"] setSelectedSegment:3];
        [w changeTab];
        require(![[w valueForKey:@"traceBox"] isHidden], "visible even without a probe");
        [[w valueForKey:@"tabs"] setSelectedSegment:0];
        [w changeTab];
    }
    [w applyScanResult:scanWith(@{@"requested_model":model, @"mode":@"agy_cli_v4", @"ok":@YES, @"model_used":@"gemini-4-hydrogen", @"turns":@2, @"tools_called":@3}, trace) preliminary:NO];
    require([shown(@"traceHeaderLbl") containsString:@"Agent 自主侦察已完成（2 轮推理 · 3 次"] && [shown(@"summaryLbl") isEqual:@"规则摘要"] &&
            ![[w valueForKey:@"summaryLbl"] toolTip] && [shown(@"subLbl") containsString:@"gemini-4-hydrogen"], "finished analysis");
    for (id ok in @[@NO, @YES, NSNull.null]) {
        [w applyScanResult:scanWith(@{@"requested_model":@"rules-only", @"mode":@"rules_only", @"ok":ok, @"model_used":@"local-rules", @"tools_called":@3}, trace) preliminary:NO];
        require([shown(@"traceHeaderLbl") containsString:@"离线规则核定已完成（3 次"] && [shown(@"summaryLbl") isEqual:@"规则摘要"], "rules only is neither a failure nor an agent");
    }
    [w applyScanResult:scanWith(@{@"requested_model":model, @"mode":@"offline_rules", @"ok":@NO}, @[]) preliminary:YES];
    require([shown(@"summaryLbl") isEqual:@"规则摘要"], "a preview has no verdict yet");
    [w.window close];
    puts("PASS scan result: unfinished analysis is named with its reason, finished and rules-only runs keep their own wording");
}

static void testQuestion(void) {
    QuitWindow *w = [[QuitWindow alloc] initWithInitialVolume:@"/"];
    NSString *log = [base stringByAppendingPathComponent:@"ask.json"], *script = [base stringByAppendingPathComponent:@"ask.py"];
    NSString *source = @"import json, os, sys\n"
        "given = json.load(sys.stdin)\n"
        "q = given['question']\n"
        "json.dump(dict(args=sys.argv[1:], keys=sorted(given), question=q, schema=given['snapshot']['schema_version']),\n"
        "          open(os.path.join(os.path.dirname(__file__), 'ask.json'), 'w'))\n"
        "outs = {'完整': dict(ok=True, answer='全部核实', model_used='gemini-4-neon'),\n"
        "        '未具名': dict(ok=True, answer='全部核实', model_used=None),\n"
        "        '部分': dict(ok=False, partial=True, error='后续分析中断', answer='已核实 A 目录 3 GB'),\n"
        "        '空白': dict(ok=False, partial=True, error='后续分析中断', answer=' \\n'),\n"
        "        '空值': dict(ok=None, partial=None, error=None, answer='不应显示')}\n"
        "out = outs.get(q.split()[0], dict(ok=False, error='模型额度已用尽', answer='不应显示'))\n"
        "print(json.dumps(dict(event='result', data=out), ensure_ascii=False))\n"
        "raise SystemExit(0 if out['ok'] else 1)\n";
    require([source writeToFile:script atomically:YES encoding:NSUTF8StringEncoding error:NULL], "ask fixture");
    w.askScript = script;
    [w applyScanResult:scanWith(@{@"requested_model":@"agy/gemini-4-neon", @"mode":@"agy_cli_v4", @"ok":@YES}, @[]) preliminary:NO];
    [w setValue:@YES forKey:@"resultIsLive"];
    NSTextField *field = [w valueForKey:@"qaInput"];
    NSString *(^ask)(NSString *) = ^(NSString *q) {
        unlink(log.fileSystemRepresentation);
        field.stringValue = q;
        [w submitFollowUpQuestion];
        require(waitUntil(30, ^BOOL{ return ![[w valueForKey:@"isAsking"] boolValue]; }), "answered");
        NSDictionary *seen = [NSJSONSerialization JSONObjectWithData:[NSData dataWithContentsOfFile:log] options:0 error:NULL];
        NSArray *want = @[@"ask", @"--scan-file", @"-", @"--model", @"agy/gemini-4-neon", @"--stream-progress"];
        require([seen[@"args"] isEqual:want] && [seen[@"keys"] isEqual:@[@"question", @"snapshot"]], "structured stdin, nothing private in the arguments");
        require([seen[@"question"] isEqual:q] && [seen[@"schema"] isEqual:@4], "question and snapshot arrive");
        return [[w valueForKey:@"qaAnswerText"] string];
    };
    NSString *text = ask(@"完整 「引号」 --model x \"y\"");
    require([text containsString:@"探针取证 · gemini-4-neon"] && [text containsString:@"全部核实"] && !field.stringValue.length, "complete answer");
    require([ask(@"未具名") containsString:@"探针取证 · agy/gemini-4-neon"], "model not named");
    text = ask(@"部分");
    require([text containsString:@"分析中断"] && [text containsString:@"后续分析中断"] && [text containsString:@"已核实 A 目录 3 GB"], "verified part is kept");
    require([field.stringValue isEqual:@"部分"], "question can be sent again");
    for (NSString *q in @[@"空白", @"空值", @"其他"]) {
        text = ask(q);
        require([text hasPrefix:@"提问失败，"] && ![text containsString:@"不应显示"] && ![text containsString:@"部分结果"], "failure without a verified part");
    }
    require([text isEqual:@"提问失败，模型额度已用尽"], "reason of the failure");
    [w.window close];
    puts("PASS follow-up question: sent on stdin, verified part shown with the interruption, failures keep their reason");
}

/* Exercise the production task, argument and stdin paths using this binary as
 * the advisor. The child has no scan, permission or memory implementation. */
static int advisorFixture(void) {
    NSArray *argv = NSProcessInfo.processInfo.arguments;
    NSArray *args = [argv subarrayWithRange:NSMakeRange(2, argv.count-2)];
    NSString *log = [NSHomeDirectory() stringByAppendingPathComponent:@"advisor.plist"];
    NSMutableArray *requests = [[NSArray arrayWithContentsOfURL:[NSURL fileURLWithPath:log] error:NULL] mutableCopy] ?: [NSMutableArray array];
    NSDictionary *result = @{@"ok":@YES};
    if ([args.firstObject isEqual:@"context-status"]) {
        result = @{@"ok":@YES, @"consent":@{@"allow_project_discovery":@NO, @"sources":@{@"codex":@YES}}};
    } else if ([args.firstObject isEqual:@"context-consent"]) {
        NSData *input = [NSFileHandle.fileHandleWithStandardInput readDataToEndOfFile];
        NSDictionary *consent = [NSJSONSerialization JSONObjectWithData:input options:0 error:NULL];
        id yes = (__bridge id)kCFBooleanTrue;
        if (![args isEqual:@[@"context-consent", @"--json-stdin"]] || consent[@"allow_project_discovery"] != yes ||
            consent[@"sources"][@"codex"] != yes) return 1;
        result = @{@"ok":@YES, @"consent":consent};
    } else if ([args.firstObject isEqual:@"ask"]) {
        NSData *input = [NSFileHandle.fileHandleWithStandardInput readDataToEndOfFile];
        NSDictionary *given = [NSJSONSerialization JSONObjectWithData:input options:0 error:NULL];
        if (![given[@"snapshot"][@"schema_version"] isEqual:@4] || !given[@"question"]) return 1;
        [requests addObject:given[@"question"]];
        result = @{@"ok":@YES, @"answer":@"保留素材，先核对预览缓存。", @"verified_cards":@[
                       NSNull.null, @{}, @{@"title":@"预览缓存", @"summary":@"已核对 3 GB", @"path":@"/x/预览"}, @{@"fact":@"素材仍在使用"},
                       @{@"kind":@"item", @"item_id":@"item_01", @"physical_bytes":@4500000000, @"finding":@"缓存可重建"}],
                   @"pending_memory_suggestions":@[NSNull.null, @{@"path":@"/x", @"intent":@"trash"},
                       @{@"path":NSNull.null, @"intent":@"plan_archive"}, @{@"path":@"relative", @"intent":@"plan_archive"},
                       @{@"path":@"/x/素材", @"proposed_intent":@"keep_long_term", @"reason":@"长期保留"},
                       @{@"path":@"/x/旧工程", @"intent":@"plan_archive", @"note":@"交付完毕"}]};
        if ([given[@"question"] isEqual:@"无建议"])
            result = @{@"ok":@YES, @"answer":@"普通答复", @"verified_cards":NSNull.null, @"pending_memory_suggestions":@{}};
    } else if ([args.firstObject isEqual:@"memory"]) {
        [requests addObject:args];
        if ([args containsObject:@"交付完毕"] && requests.count == 2) result = @{@"ok":@NO, @"error":@"保存失败"};
    } else return 1;
    if (![requests writeToURL:[NSURL fileURLWithPath:log] error:NULL]) return 1;
    NSData *data = [NSJSONSerialization dataWithJSONObject:result options:0 error:NULL];
    [NSFileHandle.fileHandleWithStandardOutput writeData:data];
    return 0;
}

@interface AdvisorWindow : QuitWindow
@property(nonatomic) NSMenu *context;
@end
@implementation AdvisorWindow
- (void)presentContextMenu:(NSMenu *)menu { self.context = menu; }
- (NSString *)resolvePythonPath { return NSBundle.mainBundle.executablePath; }
- (NSString *)resolveScriptNamed:(NSString *)name {
    require([name isEqual:@"smart_disk_scan.py"], "advisor never executes file actions");
    return @"--advisor-fixture";
}
@end

static void testAdvisor(void) {
    __weak AdvisorWindow *released = nil;
    @autoreleasepool {
        AdvisorWindow *w = [[AdvisorWindow alloc] initWithInitialVolume:@"/"];
        released = w;
        NSString *log = [NSHomeDirectory() stringByAppendingPathComponent:@"advisor.plist"];
        unlink(log.fileSystemRepresentation);
        NSArray *(^requests)(void) = ^{ return [NSArray arrayWithContentsOfURL:[NSURL fileURLWithPath:log] error:NULL]; };
        NSView *(^view)(NSString *) = ^(NSString *key) { return (NSView *)[w valueForKey:key]; };
        [w.window setContentSize:NSMakeSize(760,600)];
        [w.window.contentView layoutSubtreeIfNeeded];
        NSView<ScanControl> *context = [w valueForKey:@"contextBtn"];
        require(NSMaxX(view(@"titleLbl").frame) < NSMinX(view(@"volumePopup").frame) &&
                NSMaxX(view(@"modelPopup").frame) < NSMinX(context.frame) &&
                NSMaxX(context.frame) < NSMinX(view(@"scanBtn").frame) &&
                context.fittingWidth <= NSWidth(context.frame), "title and research control fit beside both popups");
        require(context.accessibilityPerformPress && !context.accessibilityPerformPress && [w valueForKey:@"contextTask"] &&
                !w.isExecutingOperation && !w.context, "status read is asynchronous, cancellable and not a file operation");
        [w cancelActiveTasks];
        require(![w valueForKey:@"contextTask"] && context.enabled && !w.context, "cancelled status never opens a menu");
        require(context.accessibilityPerformPress && waitUntil(20, ^BOOL{ return w.context != nil; }), "fresh status reaches the menu");
        [w.context performActionForItemAtIndex:0];
        [w settle];
        require([w.status containsString:@"调研授权已更新"], "consent JSON with real booleans reached the child on stdin");
        view(@"statusBar").hidden = YES;
        NSMutableDictionary *result = [scanWith(@{}, @[]) mutableCopy];
        result[@"offline_profile"] = NSNull.null;
        result[@"context_profile"] = @{@"work_summary":@5, @"session_count":NSNull.null};
        result[@"action_roadmap"] = @[@{}, @" ", NSNull.null];
        [w applyScanResult:result preliminary:NO];
        NSTextField *summary = [w valueForKey:@"summaryLbl"];
        require([summary.stringValue isEqual:@"规则摘要"], "malformed optional profiles fall back to v4");
        NSArray<NSView<ScanControl> *> *chips = [w valueForKey:@"qaChips"];
        require(chips.count == 3, "three question shortcuts");
        NSString *initial = chips[0].title;
        result[@"offline_profile"] = @{@"summary":@"本地有剪辑工程"};
        result[@"context_profile"] = @{@"work_summary":@"最近在做配音", @"session_count":@7};
        result[@"action_roadmap"] = @[@"先核对占用", @42, @"再看重复预览", @"归档旧项目", @"第四项"];
        result[@"stats"] = @{@"protected_count":@2};
        result[@"items"] = @[@{@"path":@"/x/素材", @"tier":@"protected", @"sub_items":@[]}];
        [w setValue:@YES forKey:@"resultIsLive"];
        [w applyScanResult:result preliminary:NO];
        for (NSString *part in @[@"我眼中的你", @"本地有剪辑工程", @"最近在做配音", @"先核对占用", @"再看重复预览", @"归档旧项目"])
            require([summary.stringValue containsString:part], "work, offline context and three actions");
        require(![summary.stringValue containsString:@"第四项"] && ![chips[0].title isEqual:initial], "top three and adaptive questions");
        require(NSHeight(view(@"summaryScroll").frame) >= NSHeight(summary.frame), "short profile entirely visible at minimum height");
        result[@"offline_profile"] = @{@"summary":[@"长摘要" stringByPaddingToLength:2000 withString:@"工程和素材" startingAtIndex:0]};
        [w applyScanResult:result preliminary:NO];
        [w setValue:@2 forKey:@"selectionCount"];
        view(@"statusBar").hidden = NO;
        [w changeTab];
        NSScrollView *scroll = [w valueForKey:@"summaryScroll"];
        require(NSHeight(summary.frame) > NSHeight(scroll.frame) && scroll.hasVerticalScroller &&
                NSHeight(summary.frame) >= [summary.cell cellSizeForBounds:NSMakeRect(0,0,NSWidth(summary.frame),10000)].height &&
                NSContainsRect(view(@"summaryBox").bounds,scroll.frame) &&
                NSMaxY(view(@"summaryBox").frame) < NSMinY(view(@"scrollView").frame) &&
                NSHeight(view(@"scrollView").frame) >= 109 && NSMaxY(view(@"scrollView").frame) < NSMinY(view(@"batchBar").frame),
                "long profile scrolls above list and batch controls");
        [w setValue:@0 forKey:@"selectionCount"];
        NSSegmentedControl *tabs = [w valueForKey:@"tabs"];
        tabs.selectedSegment = 3;
        [w changeTab];
        require([[tabs labelForSegment:3] isEqual:@"AI 顾问与权限"], "advisor tab label");
        for (NSView<ScanControl> *chip in chips)
            require(chip.isAccessibilityEnabled && chip.fittingWidth <= NSWidth(chip.frame) &&
                    NSMaxY(chip.frame) < NSMinY(view(@"qaInput").frame), "accessible shortcuts fit above the question");
        require(chips[0].accessibilityPerformPress && !chips[1].accessibilityPerformPress &&
                [[[w valueForKey:@"qaInput"] stringValue] isEqual:chips[0].title], "shortcut submits once and fills the question");
        void (^answered)(void) = ^{
            require(waitUntil(20, ^BOOL{ return ![[w valueForKey:@"isAsking"] boolValue]; }), "advisor answered");
        };
        answered();
        NSString *answer = [[w valueForKey:@"qaAnswerText"] string];
        require([answer containsString:@"保留素材"] && [answer containsString:@"已核验事实"] && [answer containsString:@"已核对 3 GB"] &&
                [answer containsString:@"素材仍在使用"] && ![answer containsString:@"<null>"] &&
                [answer containsString:@"缓存可重建"] && [answer containsString:@"4.50 GB"] && ![answer containsString:@"item_01"],
                "answer plus verified facts with readable measurements");
        NSView *bar = view(@"memoryBar");
        NSView<ScanControl> *confirm = [w valueForKey:@"rememberBtn"];
        NSPopUpButton *choice = [w valueForKey:@"memoryChoice"];
        require(!bar.hidden && choice.numberOfItems == 2 && [requests() isEqual:@[chips[0].title]], "only valid suggestions, none auto-saved");
        require(NSMaxY(view(@"qaAnswerScroll").frame) < NSMinY(bar.frame) && NSContainsRect(view(@"qaAnswerBox").bounds,bar.frame) &&
                NSMaxY(view(@"qaAnswerBox").frame) < NSMinY(view(@"qaBar").frame) &&
                NSMaxX(view(@"memoryDetail").frame) < NSMinX(confirm.frame), "confirmation fits below the answer");
        [choice.menu performActionForItemAtIndex:1];
        NSTextView *detail = [(NSScrollView *)view(@"memoryDetail") documentView];
        require([detail.string containsString:@"/x/旧工程"] && [detail.string containsString:@"交付完毕"] &&
                [requests() count] == 1 && [confirm.title isEqual:@"记住这条偏好"], "selection shows target without writing");
        require(confirm.accessibilityPerformPress && !confirm.accessibilityPerformPress, "one request per confirmation");
        [w settle];
        require([w.status containsString:@"保存失败"] && choice.numberOfItems == 2, "failed save is retryable");
        require(confirm.accessibilityPerformPress, "explicit retry");
        [w settle];
        NSArray *expected = @[@"memory", @"--action", @"set", @"--path", @"/x/旧工程", @"--intent", @"plan_archive",
                              @"--note", @"交付完毕", @"--confirmed"];
        require([requests() isEqual:@[chips[0].title,expected,expected]] && [w.status containsString:@"已记住"] &&
                choice.numberOfItems == 1 && [detail.string containsString:@"/x/素材"] && [detail.string containsString:@"长期保留"],
                "only the confirmed suggestion is saved and removed, older intent and reason labels are understood");
        [[w valueForKey:@"qaInput"] setStringValue:@"无建议"];
        [w submitFollowUpQuestion];
        require(bar.hidden && !confirm.accessibilityPerformPress, "next request discards stale suggestions immediately");
        answered();
        require(bar.hidden && !choice.numberOfItems && ![[(NSTextView *)view(@"qaAnswerText") string] containsString:@"已核验事实"],
                "legacy answer clears verified facts and suggestions");
        tabs.selectedSegment = 0;
        [w changeTab];
        MPScanOutline *tree = [w valueForKey:@"listDocView"];
        NSMenu *menu = [tree memoryMenuForItem:[result[@"items"] firstObject]];
        for (NSInteger i=0; i<3; ++i) {
            [menu performActionForItemAtIndex:i];
            [w settle];
            NSArray *args = @[@"memory", @"--action", @"set", @"--path", @"/x/素材", @"--intent",
                              [menu itemAtIndex:i].identifier, @"--note", @"", @"--confirmed"];
            require([requests().lastObject isEqual:args] && [w.status containsString:@"已记住"] &&
                    ![[w valueForKey:@"selectableByPath"] count], "outline feedback is confirmed and never unlocks the item");
        }
        [w volumeChanged:nil];
        [menu performActionForItemAtIndex:0];
        require(!w.isExecutingOperation && [requests() count] == 7 && bar.hidden, "volume change invalidates outstanding feedback");
        [w.window close];
    }
    require(!released, "advisor and controls do not retain the closed window controller");
    puts("PASS advisor: profile fallback and scrolling, shortcuts, verified facts, explicit preferences, retry, stale menus and teardown");
}

/* ---- keyboard, VoiceOver, disabled state ---- */
static NSEvent *key(NSString *c, NSEventModifierFlags flags, BOOL repeat) {
    return [NSEvent keyEventWithType:NSEventTypeKeyDown location:NSZeroPoint modifierFlags:flags timestamp:0 windowNumber:0 context:nil
                          characters:c charactersIgnoringModifiers:c isARepeat:repeat keyCode:0];
}
static void testControls(void) {
    QuitWindow *w = [[QuitWindow alloc] initWithInitialVolume:@"/"];
    NSArray *cards = @[@"cardAll", @"cardSafe", @"cardReview", @"cardProtected"];
    NSArray *pills = @[@"scanBtn", @"exportBtn", @"contextBtn", @"rememberBtn", @"backToRootBtn", @"traceToggleBtn", @"selectAllSafeBtn", @"batchTrashBtn",
                       @"openTrashBtn", @"batchClearBtn", @"qaCloseBtn", @"qaSendBtn", @"indexRefreshBtn"];
    for (NSString *name in [pills arrayByAddingObjectsFromArray:cards]) {
        NSView<ScanControl> *v = [w valueForKey:name];
        require([v conformsToProtocol:@protocol(NSAccessibilityButton)] && v.isAccessibilityElement &&
                [v.accessibilityRole isEqual:NSAccessibilityButtonRole] && v.accessibilityLabel.length > 1 && !v.accessibilityChildren.count,
                "VoiceOver finds a named button");
        __block int pressed = 0;
        id saved = [v valueForKey:@"onClick"];
        [v setValue:^{ ++pressed; } forKey:@"onClick"];
        v.enabled = YES;
        require(v.acceptsFirstResponder && v.isAccessibilityEnabled && v.accessibilityPerformPress && pressed == 1, "press by VoiceOver");
        for (NSString *c in @[@" ", @"\r", @"\003"]) [v keyDown:key(c, 0, NO)];
        require(pressed == 4, "Space, Return and Enter");
        [v keyDown:key(@" ", 0, YES)];
        [v keyDown:key(@"\r", NSEventModifierFlagCommand, NO)];
        [v keyDown:key(@"a", 0, NO)];
        require(pressed == 4, "a held key, a shortcut and a letter do nothing");
        v.enabled = NO;
        [v keyDown:key(@" ", 0, NO)];
        require(!v.acceptsFirstResponder && !v.isAccessibilityEnabled && !v.accessibilityPerformPress && pressed == 4, "disabled");
        v.enabled = YES;
        [v setValue:saved forKey:@"onClick"];
    }
    require([[[w valueForKey:@"exportBtn"] accessibilityLabel] isEqual:@"导出"], "no decoration in the name");
    NSView *safe = [w valueForKey:@"cardSafe"], *all = [w valueForKey:@"cardAll"];
    [(NSTextField *)[safe valueForKey:@"valueLabel"] setStringValue:@"3 GB"];
    [(NSTextField *)[safe valueForKey:@"subLabel"] setStringValue:@"2 项"];
    require([safe.accessibilityLabel isEqual:@"更新包候选，3 GB，2 项"] && all.isAccessibilitySelected && all.accessibilityValue && !safe.accessibilityValue, "card");
    [safe keyDown:key(@" ", 0, NO)];
    require([[w valueForKey:@"activeFilter"] isEqual:@"safe"] && safe.isAccessibilitySelected && !all.isAccessibilitySelected, "filter from the keyboard");

    [w setExecuting:YES];
    for (NSString *name in [cards arrayByAddingObject:@"batchClearBtn"]) require(![[w valueForKey:name] enabled], "locked during an operation");
    [all keyDown:key(@" ", 0, NO)];
    require([[w valueForKey:@"activeFilter"] isEqual:@"safe"], "filter stays");
    [w setExecuting:NO];
    for (NSString *name in [cards arrayByAddingObject:@"batchClearBtn"]) require([[w valueForKey:name] enabled], "free again");
    [w.window close];
    puts("PASS controls: button role and name, Space and Return, disabled state, cards and selection locked during an operation");
}

/* ---- theme, transparency, version ---- */
@interface PlainWindow : QuitWindow
@end
static BOOL reduced;
@implementation PlainWindow
- (BOOL)reducesTransparency { return reduced; }
- (NSBundle *)infoBundle { return [NSBundle bundleWithPath:[base stringByAppendingPathComponent:@"Info.app"]]; }
@end
/* The argument domain belongs to this process. Nothing is stored. */
static void setTheme(NSString *theme) {
    [NSUserDefaults.standardUserDefaults setVolatileDomain:theme ? @{@"glassTheme":theme} : @{} forName:NSArgumentDomain];
    [NSNotificationCenter.defaultCenter postNotificationName:@"MPSettingsDidChangeNotification" object:nil];
}
static void testAppearance(void) {
    NSString *contents = [base stringByAppendingPathComponent:@"Info.app/Contents"];
    [NSFileManager.defaultManager createDirectoryAtPath:contents withIntermediateDirectories:YES attributes:nil error:NULL];
    require([@{@"CFBundleShortVersionString":@"9.8.7", @"CFBundleIdentifier":@"test.info"} writeToFile:[contents stringByAppendingPathComponent:@"Info.plist"]
                                                                                            atomically:YES], "Info.plist");
    setTheme(@"midnight");
    PlainWindow *w = [[PlainWindow alloc] initWithInitialVolume:@"/"];
    require([w.window.title isEqual:@"MacPulse 磁盘工作台 v9.8.7"] && [[[w valueForKey:@"titleLbl"] stringValue] isEqual:@"✦ 磁盘工作台 v9.8.7"], "version of the bundle");
    NSView *box = [w valueForKey:@"summaryBox"], *card = [w valueForKey:@"cardSafe"], *pill = [w valueForKey:@"batchClearBtn"];
    NSTextField *sub = [w valueForKey:@"subLbl"];
    CALayer *aura = [w valueForKey:@"aura"];
    CAGradientLayer *tint = [w valueForKey:@"bgTint"];
    MPScanOutline *tree = [w valueForKey:@"listDocView"];
    CGFloat (^edge)(NSView *) = ^(NSView *v) { return CGColorGetAlpha(v.layer.borderColor); };
    void (^check)(BOOL, const char *) = ^(BOOL solid, const char *what) {
        BOOL opaque = YES;
        for (id c in tint.colors) opaque = opaque && CGColorGetAlpha((CGColorRef)c) == 1;
        require(opaque == solid && w.window.opaque == solid && aura.hidden == solid && (w.window.backgroundColor.alphaComponent == 1) == solid, what);
        require((edge(box) > 0.85) == solid && (edge(card) >= 0.5) == solid && (edge(pill) > 0.9) == solid, what);
        require((sub.textColor.alphaComponent > 0.9) == solid, what);
    };
    check(NO, "glass");
    CGFloat before = sub.textColor.alphaComponent;
    setTheme(@"high_contrast");
    check(YES, "high contrast theme");
    require(tree.gridStyleMask == NSTableViewSolidHorizontalGridLineMask, "rows are separated by a line");
    sub.textColor = [NSColor colorWithWhite:1 alpha:0.3];
    require(sub.textColor.alphaComponent > 0.9, "a colour set later follows as well");
    sub.textColor = [NSColor colorWithWhite:1 alpha:before];
    PlainWindow *second = [[PlainWindow alloc] initWithInitialVolume:@"/"];
    require(second.window.opaque, "a new window starts in the current style");
    [second.window close];
    setTheme(@"midnight");
    check(NO, "back to glass");
    require(fabs(sub.textColor.alphaComponent - before) < 0.01 && tree.gridStyleMask == NSTableViewGridNone, "original colours");
    void (^changed)(BOOL) = ^(BOOL on) {
        reduced = on;
        [NSWorkspace.sharedWorkspace.notificationCenter postNotificationName:NSWorkspaceAccessibilityDisplayOptionsDidChangeNotification object:nil];
    };
    changed(YES);
    check(YES, "reduced transparency");
    changed(NO);
    check(NO, "transparency is back");
    setTheme(nil);

    for (NSArray *kind in @[@[@"md", @"扫盘报告"], @[@"json", @"诊断包"]]) {
        NSSavePanel *panel = [w savePanelTitled:@"t" name:kind[1] extension:kind[0]];
        UTType *type = panel.allowedContentTypes.firstObject;
        require(panel.allowedContentTypes.count == 1 && !panel.allowsOtherFileTypes && [type.preferredFilenameExtension isEqual:kind[0]], "panel is limited to one type");
        require([panel.nameFieldStringValue hasPrefix:[NSString stringWithFormat:@"MacPulse_%@_", kind[1]]], "file name");
    }
    [w.window close];
    puts("PASS appearance: high contrast theme and reduced transparency switch live and back, version from Info.plist, export types");
}

/* ---- disks that come and go ---- */
static NSArray<NSString *> *mounted;
static NSString *scanScript;
@interface VolumeWindow : QuitWindow
@property (nonatomic) NSInteger fills;
@end
@implementation VolumeWindow
- (void)populateVolumesSelecting:(NSString *)volume {
    ++self.fills;
    NSPopUpButton *popup = [self valueForKey:@"volumePopup"];
    [popup removeAllItems];
    [popup addItemsWithTitles:mounted];
    [self setValue:[mounted mutableCopy] forKey:@"volumePaths"];
    [popup selectItemAtIndex:(NSInteger)([mounted containsObject:volume] ? [mounted indexOfObject:volume] : 0)];
}
- (NSString *)selectedVolumePath {
    NSInteger i = [[self valueForKey:@"volumePopup"] indexOfSelectedItem];
    return i >= 0 && i < (NSInteger)mounted.count ? [[self valueForKey:@"volumePaths"] objectAtIndex:(NSUInteger)i] : @"/";
}
- (NSString *)resolveScriptNamed:(NSString *)name {
    return [name isEqual:@"smart_disk_scan.py"] ? scanScript : [super resolveScriptNamed:name];
}
@end
static void announce(NSNotificationName name) { [NSWorkspace.sharedWorkspace.notificationCenter postNotificationName:name object:nil]; }

static void testVolumes(void) {
    scanScript = [base stringByAppendingPathComponent:@"scan.py"];
    NSString *source = @"import json, sys, time\n"
        "volume = sys.argv[sys.argv.index('--volume') + 1]\n"
        "time.sleep(0.4)\n"
        "if volume.endswith('Broken'):\n"
        "    print(json.dumps(dict(event='result', data=dict(ok=False, error='磁盘读取失败')), ensure_ascii=False))\n"
        "    raise SystemExit(1)\n"
        "print(json.dumps(dict(event='result', data=dict(ok=True, schema_version=4, volume=dict(path=volume), stats={}, items=[],\n"
        "    headline='新结果', summary='s', ai={})), ensure_ascii=False))\n";
    require([source writeToFile:scanScript atomically:YES encoding:NSUTF8StringEncoding error:NULL], "scan fixture");
    mounted = @[@"/", @"/Volumes/A", @"/Volumes/Broken"];
    VolumeWindow *w = [[VolumeWindow alloc] initWithInitialVolume:@"/Volumes/A"];
    [w reset:NO onQuit:nil];
    NSPopUpButton *popup = [w valueForKey:@"volumePopup"];
    NSSegmentedControl *tabs = [w valueForKey:@"tabs"];
    MPReviewPane *review = [w valueForKey:@"review"];
    NSString *(^shown)(NSString *) = ^(NSString *name) { return [[w valueForKey:name] stringValue]; };
    void (^finish)(void) = ^{
        require([[w valueForKey:@"isScanning"] boolValue], "scan started");
        require(waitUntil(60, ^BOOL{ return ![[w valueForKey:@"isScanning"] boolValue]; }), "scan ends");
        [w settle];
    };

    /* While something runs, the chosen entry is what it refers to. */
    [w setExecuting:YES];
    NSInteger fills = w.fills;
    mounted = @[@"/", @"/Volumes/New", @"/Volumes/A", @"/Volumes/Broken"];
    announce(NSWorkspaceDidMountNotification);
    spin(0.05);
    require(w.fills == fills && popup.numberOfItems == 3 && popup.indexOfSelectedItem == 1, "list stays during an operation");
    [w setExecuting:NO];
    [w setExecuting:YES];                                               /* a retry that follows at once */
    spin(0.05);
    require(w.fills == fills, "still waiting");
    [w setExecuting:NO];
    require(waitUntil(5, ^BOOL{ return w.fills == fills + 1; }) && popup.numberOfItems == 4 && [w.selectedVolumePath isEqual:@"/Volumes/A"], "caught up, same disk");
    spin(0.05);
    require(w.fills == fills + 1, "once");

    [w handleScanButtonClick];
    mounted = @[@"/", @"/Volumes/A", @"/Volumes/Broken"];
    announce(NSWorkspaceDidUnmountNotification);
    require(w.fills == fills + 1 && popup.numberOfItems == 4, "list stays during a scan");
    finish();
    require(waitUntil(5, ^BOOL{ return popup.numberOfItems == 3; }) && [w.selectedVolumePath isEqual:@"/Volumes/A"] && [shown(@"headlineLbl") containsString:@"新结果"],
            "caught up after the scan, result kept");

    /* The disk of an operation is gone at its end. Its outcome must still be readable. */
    [w setExecuting:YES];
    mounted = @[@"/", @"/Volumes/Broken"];
    announce(NSWorkspaceDidUnmountNotification);
    [w setExecuting:NO];
    [[w valueForKey:@"statusBar"] setHidden:NO];
    [[w valueForKey:@"statusLbl"] setStringValue:@"搬移中断，原件保留"];
    require(waitUntil(5, ^BOOL{ return [w.selectedVolumePath isEqual:@"/"]; }), "falls back to the system disk");
    require([w.status hasPrefix:@"搬移中断，原件保留"] && [w.status containsString:@"已移除"] && ![[w valueForKey:@"statusBar"] isHidden] && ![w valueForKey:@"currentResult"],
            "outcome and removal are both named");

    /* First scan fails without even a preview. */
    [popup selectItemAtIndex:1];
    [w volumeChanged:nil];
    [w handleScanButtonClick];
    require([shown(@"headlineLbl") containsString:@"正在读取"], "reading");
    finish();
    require([shown(@"headlineLbl") isEqual:@"扫盘未完成"] && [shown(@"summaryLbl") containsString:@"磁盘读取失败"] && [w.status containsString:@"磁盘读取失败"], "failure replaces the progress text");

    /* The page stays. Its lists are read again for the new disk and after a scan. */
    for (NSInteger tab = 1; tab < 4; ++tab) {
        tabs.selectedSegment = tab;
        [w changeTab];
        if (tab == 2) { [(NSSegmentedControl *)[review valueForKey:@"filters"] setSelectedSegment:2]; [review reload]; }
        if (tab != 2) [w settle];
        [w reset:NO onQuit:nil];
        [popup selectItemAtIndex:0];
        BOOL reading = [w valueForKey:@"reviewTask"] != nil;
        [w volumeChanged:nil];
        require(tabs.selectedSegment == tab && reading == (tab == 2), "page stays when the disk changes");
        [w settle];
        NSInteger listed = [[calls() componentsJoinedByString:@" "] componentsSeparatedByString:@"growth"].count - 1;
        require(tab == 2 ? listed >= 1 : !listed, "governance list of the new disk");
        require(tab != 3 || [[[w valueForKey:@"qaAnswerText"] string] containsString:@"可追问"], "the question page is not left empty");
        unlink(getenv("MP_QUIT_LOG"));
        [w handleScanButtonClick];
        require(tabs.selectedSegment == tab, "and when a scan starts");
        if (tab == 2) require([[(NSTextView *)[review valueForKey:@"text"] string] containsString:@"正在扫盘"] && !calls().count, "no list from an index that is being written");
        finish();
        require(tabs.selectedSegment == tab && [review.mode isEqual:tab == 2 ? @"growth" : review.mode], "same page and view afterwards");
        require([calls() isEqual:tab == 2 ? @[@"growth"] : @[]], "only the governance page is read again");
    }
    tabs.selectedSegment = 2;
    [w changeTab];
    [(NSSegmentedControl *)[review valueForKey:@"filters"] setSelectedSegment:2];
    [review reload];
    [w settle];
    [w handleScanButtonClick];
    [w handleScanButtonClick];                                          /* stop */
    require([w valueForKey:@"reviewTask"] != nil, "stopping brings the list back");
    [w settle];
    tabs.selectedSegment = 1;
    [w changeTab];
    require([w valueForKey:@"reviewTask"] != nil, "applications are being listed");
    [w volumeChanged:nil];
    require([w valueForKey:@"reviewTask"] != nil, "an interrupted application list is asked for again");
    [w settle];
    [w.window close];
    puts("PASS volumes: list waits for a scan or operation, removed disk keeps the outcome, failed first scan, page stays and governance refreshes");
}

/* ---- layout, outline, prescriptions ---- */
static void testLayout(void) {
    QuitWindow *w = [[QuitWindow alloc] initWithInitialVolume:@"/"];
    NSMutableString *longText = [NSMutableString string];
    for (int i = 0; i < 60; ++i) [longText appendString:@"占用较高的目录需要逐项核对用途。"];
    NSMutableArray *lines = [NSMutableArray array];
    for (int i = 0; i < 20; ++i) [lines addObject:@"🔍 query_tree(~/Library) → 3 项"];
    NSRect (^frame)(NSString *) = ^(NSString *name) { return [(NSView *)[w valueForKey:name] frame]; };
    for (NSValue *size in @[[NSValue valueWithSize:NSMakeSize(760, 600)], [NSValue valueWithSize:NSMakeSize(1180, 820)]])
        for (int state = 0; state < 16; ++state) {
            [w.window setContentSize:size.sizeValue];
            [[w valueForKey:@"statusBar"] setHidden:!(state & 1)];
            [w setValue:@((state & 2) != 0) forKey:@"isScanning"];
            [w setValue:[lines mutableCopy] forKey:@"traceLines"];
            [w setValue:@YES forKey:@"traceExpanded"];
            [[w valueForKey:@"traceBodyLbl"] setStringValue:[lines componentsJoinedByString:@"\n"]];
            [[w valueForKey:@"summaryLbl"] setStringValue:state & 4 ? longText : @"短"];
            [w setValue:@((state & 8) ? 3 : 0) forKey:@"selectionCount"];
            [w changeTab];
            NSRect list = frame(@"scrollView"), bar = frame(@"batchBar"), summary = frame(@"summaryBox"), cards = frame(@"cardAll");
            CGFloat end = state & 8 ? NSMinY(bar) : size.sizeValue.height;
            require([[w valueForKey:@"batchBar"] isHidden] == !(state & 8), "selection bar");
            require(NSMaxY(list) <= end - 6 && NSMinY(list) >= NSMaxY(summary) + 6 && NSMinY(summary) >= NSMaxY(cards) + 6, "nothing overlaps");
            require(NSHeight(list) >= 109, "two rows stay visible");
            if (state & 2) require(NSMaxY(frame(@"traceBox")) + 6 <= NSMinY(cards) && NSMinY(frame(@"traceBox")) >= NSMaxY(frame(@"ledgerBar")) + 6, "trace fits between its neighbours");
        }
    [w setValue:@NO forKey:@"isScanning"];
    [w setValue:@0 forKey:@"selectionCount"];

    /* The original has changed while the sheet was open. */
    NSString *gone = newFile(@"gone.mov");
    NSDictionary *item = itemFor(gone, @"move_external");
    require([@"longer than before" writeToFile:gone atomically:NO encoding:NSUTF8StringEncoding error:NULL], "change");
    [w setValue:@YES forKey:@"resultIsLive"];
    [w runOffloadItem:item targetVolume:@"/Volumes/Fixture" archive:NO displayName:@"gone"];
    require([w.status containsString:@"发生变化"] && ![[w valueForKey:@"isExecuting"] boolValue] && [[w valueForKey:@"progressBar"] isHidden] &&
            NSMinX(frame(@"statusLbl")) == 10, "the text takes the place of the progress bar");
    [w.window close];
    puts("PASS layout: list, summary, trace and selection bar stay apart at 760x600, early return is laid out");
}

static NSDictionary *outlineRow(NSString *path, NSString *tier, NSArray *subs) {
    return @{@"path":path, @"display_name":path.lastPathComponent, @"tier":tier, @"is_dir":@(subs != nil), @"physical_bytes":@4096, @"sub_items":subs ?: @[]};
}

/* Rebind one detached cell deterministically, without relying on AppKit's reuse queue. */
@interface MPScanOutline (CellTesting)
- (void)configure:(NSTableCellView *)cell node:(MPDirNode *)node;
@end

static void checkOutlineLayout(NSTableCellView *cell) {
    for (NSNumber *width in @[@480, @760, @1100]) {
        [cell setFrameSize:NSMakeSize(width.doubleValue, NSHeight(cell.bounds))];
        [cell layoutSubtreeIfNeeded];
        NSMutableArray *visible = [NSMutableArray array];
        for (NSView *v in cell.subviews) {
            if (v.hidden || (![v isKindOfClass:NSTextField.class] && ![v isKindOfClass:NSButton.class])) continue;
            require(!NSIsEmptyRect(v.frame) && NSContainsRect(cell.bounds, v.frame), "outline content fits in the row");
            for (NSView *other in visible) require(!NSIntersectsRect(v.frame, other.frame), "outline controls do not overlap");
            [visible addObject:v];
        }
    }
}

static void testOutlineContext(void) {
    MPScanOutline *tree = [[MPScanOutline alloc] initWithFrame:NSMakeRect(0, 0, 900, 500)];
    tree.state = ^NSDictionary *(NSDictionary *row) {
        return [row[@"tier"] isEqual:@"safe"] ? @{@"tag":@"安全", @"action":@"trash"} : @{@"tag":@"待确认", @"action":@"move_external"};
    };
    NSMutableArray *events = [NSMutableArray array];
    tree.act = ^(NSString *action, NSDictionary *row) { [events addObject:@[action, row]]; };
    NSString *summary = @"占用 4 KB，独占空间尚未核实，可立即释放 0 B";
    NSDictionary *reviewed = @{@"path":@"/x/film", @"tier":@"review", @"is_dir":@YES, @"physical_bytes":@4096,
        @"offline_badge":@"离线徽章", @"offline_insight":@"离线说明",
        @"context_review":@{@"badge":@"仍在制作", @"prose":@"保留工程文件",
            @"evidence_summaries":@[NSNull.null, @{@"id":@"private-id", @"summary":@"昨日有提交"}],
            @"counter_evidence_summaries":@[@{@"summary":@17}, @"成片已交付"]},
        @"space_metrics":@{@"summary_text":summary, @"immediate_reclaim_bytes":@4096}};
    NSDictionary *offline = @{@"path":@"/x/cache.zip", @"tier":@"safe", @"physical_bytes":@4096,
        @"offline_badge":@"可再生", @"offline_insight":@"清理前核对源文件", @"space_metrics":@{@"immediate_reclaim_bytes":@0}};
    NSDictionary *partial = @{@"path":@"/x/mixed", @"offline_badge":@"有待核实", @"offline_insight":@"原说明",
        @"context_review":@{@"badge":@12, @"prose":@"核对备份", @"evidence_summaries":@{}, @"counter_evidence_summaries":NSNull.null},
        @"space_metrics":@{@"summary_text":@[], @"immediate_reclaim_bytes":@-1}};
    NSDictionary *legacy = @{@"path":@"/x/old", @"context_review":NSNull.null, @"offline_badge":@[], @"offline_insight":@{},
        @"why_safe_or_not":@"旧版依据", @"what_is_it":@"旧版用途", @"space_metrics":@"invalid"};
    NSDictionary *counterOnly = @{@"path":@"/x/recent", @"offline_insight":@"先核对引用", @"context_review":@{
        @"badge":@"近期活跃", @"prose":NSNull.null, @"counter_evidence_summaries":@[@{@"summary":@"仍有进程使用"}],
        @"space_metrics":@{@"immediate_reclaim_bytes":@2048, @"immediate_reclaim_note":@"按独占空间估计"}}};
    NSDictionary *package = outlineRow(@"/x/Safe.app", @"review", @[]);
    [tree showSnapshot:@[reviewed, offline, partial, legacy, counterOnly, package] filter:@"all"];
    setTheme(@"high_contrast");
    [tree syncVisible];
    NSTableCellView *cell = (NSTableCellView *)[tree outlineView:tree viewForTableColumn:tree.tableColumns.firstObject item:[tree itemAtRow:0]];
    NSTextField *detail = [cell valueForKey:@"detail"], *metrics = [cell valueForKey:@"metrics"];
    NSTextField *evidence = [cell valueForKey:@"evidence"], *counter = [cell valueForKey:@"counterEvidence"];
    NSButton *memory = [cell valueForKey:@"memory"], *check = [cell valueForKey:@"check"];
    void (^reuse)(NSInteger) = ^(NSInteger i) {
        [tree configure:cell node:[tree itemAtRow:i]];
        [cell setFrameSize:NSMakeSize(760, NSHeight([tree rectOfRow:i]))];
        [cell layoutSubtreeIfNeeded];
    };
    reuse(0);
    for (NSTextField *label in @[detail, metrics, evidence, counter])
        require(!label.hidden && [label.textColor isEqual:NSColor.labelColor], "high contrast applies to all context fields");
    require([detail.stringValue containsString:@"仍在制作"] && [detail.stringValue containsString:@"保留工程文件"] &&
            ![detail.stringValue containsString:@"离线"], "reviewed badge and prose take precedence");
    require([evidence.stringValue containsString:@"昨日有提交"] && [counter.stringValue containsString:@"成片已交付"] &&
            ![evidence.stringValue containsString:@"成片已交付"] && ![counter.stringValue containsString:@"昨日有提交"], "support and contrary evidence stay distinct");
    require([metrics.stringValue isEqual:summary], "space summary takes precedence over raw byte counts");
    for (NSString *part in @[reviewed[@"path"], @"保留工程文件", @"昨日有提交", @"成片已交付", summary])
        require([cell.toolTip containsString:part] && [cell.accessibilityHelp containsString:part], "full text available even when truncated");
    require(![cell.toolTip containsString:@"private-id"] && ![cell.toolTip containsString:@"<null>"], "only evidence summaries are displayed");
    require(!memory.hidden && memory.action && check.hidden, "feedback available independently of trash permission");
    checkOutlineLayout(cell);
    setTheme(nil);
    [tree syncVisible];

    NSMenu *menu = [tree memoryMenuForItem:reviewed];
    NSArray *titles = @[@"📌 记住：长期有用", @"📦 标记：已完结待归档", @"🗑 标记：确认已废弃"];
    NSArray *intents = @[@"keep_long_term", @"plan_archive", @"confirmed_obsolete"];
    require(menu.numberOfItems == 3 && !events.count, "rendering and building the menu perform no action");
    for (NSUInteger i = 0; i < intents.count; ++i) {
        NSMenuItem *choice = [menu itemAtIndex:(NSInteger)i];
        require(choice.enabled && choice.target == tree && [choice.title isEqual:titles[i]] && [choice.identifier isEqual:intents[i]] &&
                [choice.representedObject isEqual:reviewed], "each feedback choice targets the exact row");
        [menu performActionForItemAtIndex:(NSInteger)i];
        require(events.count == i + 1 && [events.lastObject isEqual:@[intents[i], reviewed]], "one feedback event per selection");
    }
    [menu itemAtIndex:0].identifier = @"trash";
    [menu performActionForItemAtIndex:0];
    [menu itemAtIndex:1].representedObject = package;
    [menu performActionForItemAtIndex:1];
    require(events.count == 3, "a preference menu cannot forward a disk action or act on a package");
    reuse(1);
    require([detail.stringValue containsString:@"可再生"] && [detail.stringValue containsString:@"清理前核对源文件"] &&
            !metrics.hidden && [metrics.stringValue containsString:@"0 B"] && !check.hidden, "offline message, known zero release and existing checkbox");
    require(evidence.hidden && counter.hidden && !evidence.stringValue.length && !counter.stringValue.length &&
            ![cell.toolTip containsString:@"昨日有提交"] && ![cell.accessibilityHelp containsString:@"成片已交付"], "no stale evidence on reuse");
    checkOutlineLayout(cell);
    reuse(2);
    require([detail.stringValue containsString:@"有待核实"] && [detail.stringValue containsString:@"核对备份"] &&
            ![detail.stringValue containsString:@"原说明"], "badge and prose fall back independently");
    require(metrics.hidden && !metrics.stringValue.length && evidence.hidden && counter.hidden, "invalid metrics and non-array evidence are absent");
    reuse(3);
    require([detail.stringValue containsString:@"旧版依据"] && ![detail.stringValue containsString:@"核对备份"] && metrics.hidden,
            "legacy reason survives malformed context");
    reuse(4);
    NSString *bytes = [NSByteCountFormatter stringFromByteCount:2048 countStyle:NSByteCountFormatterCountStyleFile];
    require([detail.stringValue containsString:@"近期活跃"] && [detail.stringValue containsString:@"先核对引用"] &&
            evidence.hidden && !counter.hidden && [counter.stringValue containsString:@"仍有进程使用"], "offline prose and counter-evidence alone");
    require(!metrics.hidden && [metrics.stringValue containsString:bytes] && [metrics.stringValue containsString:@"按独占空间估计"],
            "review metrics with a numeric estimate and a note");
    checkOutlineLayout(cell);
    reuse(5);
    require(memory.hidden && ![tree memoryMenuForItem:package] && ![tree memoryMenuForItem:@{@"path":NSNull.null}] &&
            ![tree memoryMenuForItem:@{}] && events.count == 3, "no feedback for package or missing paths");
    puts("PASS outline context: review and offline text, evidence, space, contrast, layout, reuse and feedback menu");
}

static void testOutline(void) {
    testOutlineContext();
    MPScanOutline *tree = [[MPScanOutline alloc] initWithFrame:NSMakeRect(0, 0, 900, 400)];
    NSArray *rows = @[outlineRow(@"/x/mixed", @"review", @[outlineRow(@"/x/mixed/a.zip", @"safe", nil), outlineRow(@"/x/mixed/b", @"protected", nil)]),
                      outlineRow(@"/x/both", @"safe", @[outlineRow(@"/x/both/c.zip", @"safe", nil)]),
                      outlineRow(@"/x/plain", @"safe", @[outlineRow(@"/x/plain/d", @"review", nil)]),
                      outlineRow(@"/x/other", @"review", @[outlineRow(@"/x/other/e", @"review", nil)])];
    NSArray *(^expanded)(NSString *) = ^(NSString *filter) {
        [tree showSnapshot:rows filter:filter];
        NSMutableArray *open = [NSMutableArray array];
        for (NSInteger i = 0; i < tree.numberOfRows; ++i) if ([tree isItemExpanded:[tree itemAtRow:i]]) [open addObject:[[(MPDirNode *)[tree itemAtRow:i] item][@"path"] lastPathComponent]];
        return open;
    };
    require([expanded(@"safe") isEqual:@[@"mixed", @"both"]] && tree.numberOfRows == 6, "parents of a match are open");
    require([expanded(@"all") isEqual:@[]] && tree.numberOfRows == 4, "everything starts closed");
    NSView *cell = [tree viewAtColumn:0 row:0 makeIfNecessary:YES];
    require([[[cell valueForKey:@"protect"] accessibilityLabel] isEqual:@"保护此目录 mixed"] && [[[cell valueForKey:@"check"] accessibilityLabel] isEqual:@"选择 mixed"], "the lock is named");

    __block int asked = 0;
    __block BOOL fail = YES;
    NSMutableArray *notices = [NSMutableArray array];
    tree.notice = ^(NSString *message) { [notices addObject:message]; };
    tree.act = ^(NSString *action, NSDictionary *any) { require(NO, "no action on a page row"); };
    tree.fetch = ^(NSString *path, NSInteger offset, NSInteger generation, MPTreeReply reply) {
        BOOL root = [path isEqual:@"/x"], bad = fail && !root;
        if (!root) ++asked;
        dispatch_async(dispatch_get_main_queue(), ^{
            if (bad) { reply(nil, @"目录已变化"); return; }
            NSDictionary *row = root ? @{@"path":@"/x/dir", @"dir_id":@2, @"is_dir":@YES} : @{@"path":offset ? @"/x/dir/g" : @"/x/dir/f", @"is_dir":@NO};
            reply(@{@"rows":@[row], @"generation":@1, @"parent_id":root ? @1 : @2, @"next":root || offset ? @0 : @1}, nil);
        });
    };
    [tree showIndex:@"/x"];
    spin(0.05);
    MPDirNode *dir = [tree itemAtRow:0];
    [tree expandItem:dir];
    require([tree isItemExpanded:dir] && dir.loading, "asking");
    spin(0.05);
    require(![tree isItemExpanded:dir] && [tree isExpandable:dir] && asked == 1 && [notices isEqual:@[@"目录已变化"]], "a failed folder closes again");
    fail = NO;
    [tree expandItem:dir];
    spin(0.05);
    require([tree isItemExpanded:dir] && asked == 2 && dir.children.count == 2 && dir.children.lastObject.more, "opening it asks once more");
    fail = YES;
    NSView *more = [tree viewAtColumn:0 row:[tree rowForItem:dir.children.lastObject] makeIfNecessary:YES];
    NSButton *button = [more valueForKey:@"action"];
    require([[more valueForKey:@"memory"] isHidden], "a pagination row offers no feedback");
    [button sendAction:button.action to:button.target];
    spin(0.05);
    require([tree isItemExpanded:dir] && asked == 3 && dir.children.count == 2 && notices.count == 2, "a failed further page leaves the first one open");

    QuitWindow *w = [[QuitWindow alloc] initWithInitialVolume:@"/"];
    [w.window setContentSize:NSMakeSize(760, 600)];
    NSView<ScanControl> *refresh = [w valueForKey:@"indexRefreshBtn"];
    NSTextField *title = [w valueForKey:@"indexLbl"];
    [w changeTab];
    require(refresh.hidden && title.hidden, "only for the index");
    [(NSSegmentedControl *)[w valueForKey:@"scope"] setSelectedSegment:1];
    [w reset:NO onQuit:nil];
    [w changeScope];
    require(!refresh.hidden && [title.stringValue containsString:base] && NSMaxY(refresh.frame) <= NSMinY([(NSView *)[w valueForKey:@"scrollView"] frame]), "refresh button above the list");
    void (^idle)(void) = ^{ require(waitUntil(60, ^BOOL{ return ![[w valueForKey:@"treeTasks"] count]; }), "index read"); };
    idle();
    require([refresh accessibilityPerformPress] && [[w valueForKey:@"treeTasks"] count] == 1, "reads the index again");
    idle();
    require([calls() isEqual:@[@"tree", @"tree"]], "twice in all");
    [w.window close];
    puts("PASS outline: matching parents open, failed folder closes and can be retried, refresh button, named lock");
}

static void testPrescriptions(void) {
    QuitWindow *w = [[QuitWindow alloc] initWithInitialVolume:@"/"];
    [w.window setContentSize:NSMakeSize(760, 600)];
    [w setValue:@YES forKey:@"resultIsLive"];
    NSString *wide = @"录屏改存 工作室素材归档盘 2026", *ds = @"ds_dont_write_network_stores";
    NSDictionary *fix = @{@"title":@"治本：录屏", @"detail":@"d", @"severity":@"high", @"action_type":@"apply_fix", @"fix_id":@"screencapture_location", @"target_volume":@"/Volumes/Fixture", @"target_label":wide};
    NSDictionary *tweak = @{@"title":@"访达会在 NAS 上写入 .DS_Store", @"detail":@"d", @"severity":@"low", @"action_type":@"apply_fix", @"fix_id":ds, @"target_label":@"停止写入"};
    NSDictionary *trash = @{@"title":@"废纸篓", @"detail":@"d", @"severity":@"medium", @"action_type":@"open_trash", @"target_label":@"打开"};
    NSMutableDictionary *data = [scanWith(@{@"requested_model":@"rules-only"}, @[]) mutableCopy];
    data[@"prescriptions"] = @[fix, tweak, trash];
    [[w valueForKey:@"tabs"] setSelectedSegment:2];
    [w changeTab];
    [w applyScanResult:data preliminary:NO];
    NSView *box = [w valueForKey:@"rxBox"];
    NSArray *(^views)(BOOL) = ^(BOOL buttons) {
        return [box.subviews filteredArrayUsingPredicate:[NSPredicate predicateWithBlock:^BOOL(NSView *v, id any) { return [v isKindOfClass:NSTextField.class] != buttons; }]];
    };
    NSMutableDictionary *width = [NSMutableDictionary dictionary];
    for (NSView<ScanControl> *b in views(YES)) {
        require(NSWidth(b.frame) >= b.fittingWidth && NSMaxX(b.frame) <= NSWidth(box.bounds), "whole caption inside the box");
        for (NSTextField *t in views(NO)) if (fabs(NSMidY(t.frame) - NSMidY(b.frame)) < 8) require(NSMaxX(t.frame) <= NSMinX(b.frame), "text ends before the button");
        width[b.title] = @(NSWidth(b.frame));
    }
    require(width.count == 3 && [width[wide] doubleValue] > 150 && [width[@"打开"] doubleValue] < 100, "width follows the caption");

    NSString *(^line)(NSString *) = ^NSString *(NSString *part) {
        for (NSTextField *t in views(NO)) if ([t.stringValue containsString:part]) return t.stringValue;
        return nil;
    };
    NSArray *(^titles)(void) = ^{ return [[views(YES) valueForKey:@"title"] sortedArrayUsingSelector:@selector(compare:)]; };
    [w runFix:fix args:@[@"apply-fix"] busyMsg:@"…"];
    [w settle];
    require([line(@"录屏") containsString:@"✓ 已应用"] && ![titles() containsObject:wide] && titles().count == 2 && !box.hidden, "a fix in place offers nothing more");
    [w runFix:tweak args:@[@"apply-fix"] busyMsg:@"…"];
    [w settle];
    require(line(@"已停止在 NAS") && [titles() containsObject:@"恢复原设置"] && ![titles() containsObject:@"停止写入"], "reversible, so the way back is offered");
    NSDictionary *back = nil;
    for (NSDictionary *pr in [w valueForKey:@"currentResult"][@"prescriptions"]) if ([pr[@"fix_id"] isEqual:ds]) back = pr;
    require([back[@"action_type"] isEqual:@"revert_fix"], "row");
    [w runFix:back args:@[@"revert-fix"] busyMsg:@"…"];
    [w settle];
    require(line(@"访达会在 NAS") && [titles() containsObject:@"停止写入"], "and back");
    [w.window close];
    puts("PASS prescriptions: button width follows the caption, rows updated after apply and revert");
}

/* Every code the uninstaller can answer with has wording of its own. */
static void testUninstallWording(void) {
    QuitWindow *w = [[QuitWindow alloc] initWithInitialVolume:@"/"];
    NSString *source = [NSString stringWithContentsOfFile:@"scanner/app_uninstaller.py" encoding:NSUTF8StringEncoding error:NULL];
    NSRegularExpression *literal = [NSRegularExpression regularExpressionWithPattern:@"(?:^\\s*|, |append\\()\"([a-z]+(?:_[a-z]+)+)\"\\)(?:  #.*)?$"
                                                                             options:NSRegularExpressionAnchorsMatchLines error:NULL];
    NSMutableOrderedSet *codes = [NSMutableOrderedSet orderedSet];
    for (NSTextCheckingResult *m in [literal matchesInString:source options:0 range:NSMakeRange(0, source.length)]) [codes addObject:[source substringWithRange:[m rangeAtIndex:1]]];
    require(codes.count > 35 && [codes containsObject:@"stale_review"] && [codes containsObject:@"user_protected"] && [codes containsObject:@"top_level_app_required"], "codes found");
    NSString *script = [base stringByAppendingPathComponent:@"refuse.py"];
    require([@"import json, sys\nprint(json.dumps(dict(ok=False, error=sys.argv[1])))\nraise SystemExit(1)\n" writeToFile:script atomically:YES encoding:NSUTF8StringEncoding error:NULL], "refuse fixture");
    MPReviewPane *review = [w valueForKey:@"review"];
    NSString *(^said)(NSString *) = ^(NSString *code) {
        [w runReview:@[script, code] interpreter:w.resolvePythonPath targeted:nil plan:nil];
        [w settle];
        return [(NSTextView *)[review valueForKey:@"text"] string];
    };
    /* One process answers for all of them: the codes are joined the way the uninstaller joins its blockers. */
    NSMutableSet *different = [NSMutableSet set];
    for (NSUInteger from = 0; from < codes.count; from += 8) {
        NSArray *some = [codes.array subarrayWithRange:NSMakeRange(from, MIN(8, codes.count - from))];
        NSString *text = said([@"blocked:" stringByAppendingString:[some componentsJoinedByString:@","]]);
        if ([text rangeOfString:@"[a-z]+_[a-z]+" options:NSRegularExpressionSearch].length) fprintf(stderr, "%s\n", text.UTF8String);
        require([text hasPrefix:@"暂不能卸载："] && ![text rangeOfString:@"[a-z]+_[a-z]+" options:NSRegularExpressionSearch].length, "no code without Chinese wording");
        NSArray *parts = [[text substringFromIndex:6] componentsSeparatedByString:@"；"];
        require(parts.count == some.count, "one reason each");
        [different addObjectsFromArray:parts];
    }
    require(different.count >= codes.count - 3, "reasons can be told apart");
    require([said(@"graph_check_failed:exit_6") isEqual:@"应用依赖检查未完成：助手异常退出（6）"] && [said(@"sqlite_step") containsString:@"数据库"] &&
            [said(@"brand_new_code") isEqual:@"检查未通过（brand_new_code）"] && [said(@"原件已变化，保留原处") isEqual:@"原件已变化，保留原处"], "helper, unknown code and plain text");
    [w.window close];
    puts("PASS uninstall wording: every code in app_uninstaller.py, helper codes, unknown codes and plain text");
}

int main(int argc, const char *argv[]) {
    if (argc == 3 && !strcmp(argv[1], "--hold")) return hold(argv[2]);
    @autoreleasepool {
        if (argc > 2 && !strcmp(argv[1], "--advisor-fixture")) return advisorFixture();
        require(argc == 2, "arguments");
        signal(SIGPIPE, SIG_IGN);
        char real[PATH_MAX];
        base = [@(argv[1]) stringByAppendingPathComponent:@"quit"];
        [NSFileManager.defaultManager removeItemAtPath:base error:NULL];
        [NSFileManager.defaultManager createDirectoryAtPath:[base stringByAppendingPathComponent:@"log"]
                                withIntermediateDirectories:YES attributes:@{NSFilePosixPermissions:@0700} error:NULL];
        require(realpath(base.fileSystemRepresentation, real) != NULL, "base");
        base = @(real);
        bundle = [base stringByAppendingPathComponent:@"Fixture.app"];
        setenv("MP_QUIT_LOG", [base stringByAppendingPathComponent:@"calls.txt"].fileSystemRepresentation, 1);
        [NSApplication sharedApplication];
        testAdvisor();
        NSString *exe = installCopy(@"Contents/MacOS/Fixture");
        NSString *helper = installCopy(@"Contents/Frameworks/Fixture Helper.app/Contents/MacOS/Helper");
        testStateMachine();
        testRealHost(newFile(@"held.bin"));
        testWindow(exe, helper);
        testAnalysisState();
        testQuestion();
        testControls();
        testAppearance();
        testVolumes();
        testLayout();
        testOutline();
        testPrescriptions();
        testUninstallWording();
    }
    return 0;
}
