/* MacPulse · local disk workspace. */
#import "MPScanOutline.h"
#import "MPReviewPane.h"
#import "MPDiskScanWindowController.h"
#import "MPGracefulQuit.h"
#import "MPJSONTask.h"
#import "MPScanSnapshot.h"
#import "MPSettings.h"                    /* the key and the default model only */
#import <CommonCrypto/CommonDigest.h>
#import <QuartzCore/QuartzCore.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#include <fcntl.h>
#include <math.h>
#include <stdlib.h>
#include <sys/mount.h>
#include <sys/param.h>
#include <unistd.h>

/* ========================================================================== */
/* Helpers                                                                     */
/* ========================================================================== */

static inline NSColor *SC_RGB(CGFloat r, CGFloat g, CGFloat b, CGFloat a) {
    return [NSColor colorWithSRGBRed:r green:g blue:b alpha:a];
}
static inline NSColor *SC_W(CGFloat a) {
    return [NSColor colorWithWhite:1.0 alpha:a];
}
static inline NSFont *SC_Font(CGFloat sz, NSFontWeight w) {
    return [NSFont systemFontOfSize:sz weight:w];
}
static inline NSFont *SC_Mono(CGFloat sz, NSFontWeight w) {
    return [NSFont monospacedSystemFontOfSize:sz weight:w];
}
static inline NSFont *SC_Rounded(CGFloat sz, NSFontWeight w) {
    NSFont *base = [NSFont systemFontOfSize:sz weight:w];
    NSFontDescriptor *d = [base.fontDescriptor fontDescriptorWithDesign:NSFontDescriptorSystemDesignRounded];
    return d ? ([NSFont fontWithDescriptor:d size:sz] ?: base) : base;
}

/* Opaque and without blur: the high contrast theme, or a system that reduces transparency.
 * The same rule as on the dashboard. */
static BOOL gSolid;

/* Faint text has to carry on an opaque ground. */
static NSColor *SCInk(NSColor *color) {
    return gSolid && color.alphaComponent < 0.92 ? [color colorWithAlphaComponent:0.92] : color;
}

#define SC_AI_UNFINISHED @"本地扫描已完成 · AI 分析未完成（已保留本地探针与规则核定）"

/* text on one short line, without the "turn2: " of a log entry. nil when there is none. */
static NSString *SCOneLine(id text) {
    if (![text isKindOfClass:NSString.class]) return nil;
    NSString *line = [text stringByReplacingOccurrencesOfString:@"\\s+" withString:@" "
                                                        options:NSRegularExpressionSearch range:NSMakeRange(0, [text length])];
    line = [line stringByReplacingOccurrencesOfString:@"^ ?turn[0-9]+: ?" withString:@""
                                              options:NSRegularExpressionSearch range:NSMakeRange(0, line.length)];
    line = [line stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
    if (line.length > 120)
        line = [[line substringToIndex:[line rangeOfComposedCharacterSequenceAtIndex:120].location] stringByAppendingString:@"…"];
    return line.length ? line : nil;
}

static NSString *SCLastError(NSDictionary *ai) {
    return [ai[@"errors"] isKindOfClass:NSArray.class] ? SCOneLine([ai[@"errors"] lastObject]) : nil;
}

/* v5 enrichments are optional, including inside a v4 snapshot. Keep them
 * separate from the identity and permissions used for file operations. */
static NSDictionary *SCDictionary(id value) {
    return [value isKindOfClass:NSDictionary.class] ? value : nil;
}
static NSArray *SCArray(id value) {
    return [value isKindOfClass:NSArray.class] ? value : @[];
}
static NSString *SCText(id value) {
    if (![value isKindOfClass:NSString.class]) return nil;
    NSString *text = [value stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    return text.length ? text : nil;
}
static NSString *SCIntentTitle(id intent) {
    if ([intent isEqual:@"keep_long_term"]) return @"长期有用";
    if ([intent isEqual:@"plan_archive"]) return @"已完结待归档";
    if ([intent isEqual:@"confirmed_obsolete"]) return @"确认已废弃";
    return nil;
}
static NSString *SCProfileSummary(NSDictionary *result) {
    NSString *insight = SCText(result[@"summary_insight"]);
    NSString *offline = SCText(SCDictionary(result[@"offline_profile"])[@"summary"]);
    NSString *work = SCText(SCDictionary(result[@"context_profile"])[@"work_summary"]);
    NSMutableArray *lines = [NSMutableArray array];
    if (insight) [lines addObject:[@"AI 清理结论  ·  " stringByAppendingString:insight]];
    if (work || offline) [lines addObject:[@"我眼中的你  ·  " stringByAppendingString:work ?: offline]];
    if (work && offline && ![work isEqual:offline]) [lines addObject:[@"本机项目  ·  " stringByAppendingString:offline]];
    NSUInteger step = 0;
    for (id entry in SCArray(result[@"action_roadmap"])) {
        NSString *action = SCText(entry);
        if (!action) continue;
        if (!step) [lines addObject:@"优先行动"];
        [lines addObject:[NSString stringWithFormat:@"%lu.  %@", (unsigned long)++step, action]];
        if (step == 3) break;
    }
    if (!step) {
        NSUInteger recStep = 0;
        for (id entry in SCArray(result[@"top_recommendations"])) {
            NSString *rec = SCText(entry);
            if (!rec || [rec isEqual:@"本次没有符合操作条件的文件。"]) continue;
            if (!recStep) [lines addObject:@"优先清理建议"];
            [lines addObject:[NSString stringWithFormat:@"%lu.  %@", (unsigned long)++recStep, rec]];
            if (recStep == 3) break;
        }
    }
    return lines.count ? [lines componentsJoinedByString:@"\n"] : nil;
}

/* Keep the section names and step numbers legible when the text wraps. */
static NSAttributedString *SCStyledProfile(NSString *summary) {
    NSMutableAttributedString *body = [[NSMutableAttributedString alloc] initWithString:summary attributes:@{
        NSFontAttributeName:SC_Font(11, NSFontWeightRegular), NSForegroundColorAttributeName:SC_W(0.94)}];
    NSDictionary *accent = @{NSFontAttributeName:SC_Font(11, NSFontWeightSemibold),
                             NSForegroundColorAttributeName:SC_RGB(0.67, 0.91, 1, 1)};
    [summary enumerateSubstringsInRange:NSMakeRange(0,summary.length) options:NSStringEnumerationByLines
                            usingBlock:^(NSString *line, NSRange range, NSRange enclosing, BOOL *stop) {
        (void)enclosing; (void)stop;
        for (NSString *prefix in @[@"AI 清理结论", @"我眼中的你", @"本机项目", @"优先行动", @"优先清理建议", @"1. ", @"2. ", @"3. "]) {
            if (![line hasPrefix:prefix]) continue;
            [body addAttributes:accent range:NSMakeRange(range.location, prefix.length)];
            if ([prefix isEqual:@"优先行动"] || [prefix isEqual:@"优先清理建议"]) {
                NSMutableParagraphStyle *style = [NSMutableParagraphStyle new];
                style.paragraphSpacingBefore = 4;
                [body addAttribute:NSParagraphStyleAttributeName value:style range:range];
            }
            break;
        }
    }];
    return body;
}

static BOOL SCIsTargetedCandidate(NSDictionary *item) {
    return [item isKindOfClass:NSDictionary.class] && [MPReviewPane isTargetedMode:item[@"kind"]] &&
           [item[@"path"] isKindOfClass:NSString.class] && [item[@"path"] isAbsolutePath];
}

static BOOL SCIsReviewedObsoleteTrashable(NSDictionary *item) {
    if (![item isKindOfClass:NSDictionary.class] || ![item[@"user_reviewed_trashable"] isEqual:@YES]) return NO;
    NSString *path = item[@"path"];
    NSDictionary *safety = SCDictionary(item[@"safety"]);
    if (![path isKindOfClass:NSString.class] || !path.isAbsolutePath || ![item[@"identity"] isKindOfClass:NSDictionary.class] ||
        ![safety[@"hard_protected"] isEqual:@NO] || [item[@"tier"] isEqual:@"protected"] ||
        ![item[@"partial"] isEqual:@NO] || [item[@"is_package"] boolValue] || MPScanPackagePath(path)) return NO;
    return [safety[@"active_procs"] count] == 0 && [safety[@"launchd_refs"] count] == 0 && [safety[@"symlink_refs"] count] == 0;
}

static BOOL SCOutlineCanTrash(NSDictionary *item) {
    if (MPScanAllowsAction(item, @"trash")) return YES;
    if (SCIsTargetedCandidate(item) && [item[@"eligible"] isEqual:@YES] && [item[@"can_trash"] isEqual:@YES] &&
        [item[@"identity"] isKindOfClass:NSDictionary.class]) return YES;
    return SCIsReviewedObsoleteTrashable(item);
}

/* Why the model part of a scan is missing. nil when it finished or was not asked for. */
static NSString *SCAnalysisFailure(NSDictionary *ai) {
    if ([ai[@"requested_model"] isEqual:@"rules-only"] ||
        !([ai[@"mode"] isEqual:@"offline_rules"] || [ai[@"ok"] isEqual:@NO])) return nil;
    /* error_kind of smart_disk_scan.py. Older snapshots have only the log. */
    NSDictionary *kinds = @{@"empty_response":@"模型返回了空内容", @"invalid_json":@"模型返回内容无法解析", @"model_mismatch":@"返回结果的模型与所选不符",
                            @"timeout":@"模型响应超时", @"quota_exceeded":@"模型额度已用尽", @"unavailable":@"模型服务不可用"};
    return SCOneLine(ai[@"error"]) ?: kinds[ai[@"error_kind"] ?: @""] ?: SCOneLine(ai[@"detail"]) ?: SCLastError(ai) ?: @"模型没有返回可用结果";
}

/* The uninstaller and its graph helper answer with codes. Other text is shown as it is. */
static NSString *SCReviewProblem(NSString *problem) {
    static NSDictionary<NSString *, NSString *> *known;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        known = @{
            @"active_processes":@"应用仍在运行，请先退出", @"app_changed":@"应用在检查期间发生变化，请重新审阅",
            @"app_parent_changed":@"应用所在文件夹已变化，请重新审阅", @"bundle_identity_changed":@"应用内容与记录不符，已停止",
            @"cache_owner":@"MacPulse 缓存目录不属于当前用户", @"cache_unavailable":@"无法使用 MacPulse 缓存目录",
            @"confirmation_required":@"缺少确认信息，请重新审阅", @"confirmed_transaction_required":@"还原记录无效，请刷新台账",
            @"cross_volume_trash":@"应用与废纸篓不在同一磁盘", @"database_access":@"无法读取应用图谱数据库",
            @"destination_exists":@"原位置已有同名应用，未覆盖", @"developer_symlinks":@"有命令行软链指向应用内部",
            @"foreign_database":@"应用图谱数据库不是 MacPulse 创建的", @"graph_check_failed":@"应用依赖检查未完成",
            @"graph_identity_mismatch":@"应用在检查期间发生变化，请重新审阅", @"incomplete_graph":@"依赖信息不完整，已停止",
            @"invalid_app_path":@"应用路径无效", @"invalid_bundle":@"不是有效的应用包", @"invalid_executable":@"应用主程序缺失或异常",
            @"invalid_graph_field":@"依赖信息格式异常", @"invalid_info_plist":@"应用的 Info.plist 缺失或异常",
            @"invalid_ledger":@"卸载台账异常，已停止", @"invalid_lock":@"卸载锁文件异常，已停止", @"invalid_lock_evidence":@"进程占用信息异常",
            @"invalid_transaction":@"卸载记录编号无效", @"invalid_trash_path":@"废纸篓路径与台账不符", @"invalid_vendor_evidence":@"厂商签名信息异常",
            @"launch_agent_dependency":@"有登录启动服务依赖此应用", @"missing_mp_app_graph":@"找不到应用图谱助手，请重新安装 MacPulse",
            @"owned_by_root_use_system_settings_storage":@"应用由系统安装，请在 系统设置 → 通用 → 储存空间 中移除",
            @"parent_not_writable":@"应用所在文件夹不可写", @"private_directory_required":@"缓存或废纸篓目录的权限不安全",
            @"stale_review":@"审阅结果已过期，请重新审阅", @"system_app":@"系统应用不能卸载", @"system_or_invalid_bundle":@"系统应用或应用标识无效",
            @"top_level_app_required":@"只支持「应用程序」文件夹中的顶层应用", @"unknown_app":@"图谱中没有此应用，请刷新后再试",
            @"unknown_locks":@"有进程的占用情况无法核实", @"unknown_or_restored":@"找不到可还原的记录，可能已经还原",
            @"unsafe_database_directory":@"应用图谱目录的权限不安全", @"unsafe_database_file":@"应用图谱数据库的权限不安全",
            @"unsafe_receipt":@"安装收据标识异常，需人工核对", @"unsafe_root_component":@"系统组件路径异常，需人工核对",
            @"untrusted_app":@"应用属主异常或位于挂载点", @"user_protected":@"此应用已被设为保护",
        };
    });
    if (![problem isKindOfClass:NSString.class]) return nil;
    if (known[problem]) return known[problem];
    NSRange colon = [problem rangeOfString:@":"];
    NSString *head = colon.length ? [problem substringToIndex:colon.location] : @"";
    if ([head isEqual:@"blocked"] || [head isEqual:@"graph_check_failed"]) {
        NSMutableArray *parts = [NSMutableArray array];
        for (NSString *code in [[problem substringFromIndex:NSMaxRange(colon)] componentsSeparatedByString:@","])
            if (code.length) [parts addObject:SCReviewProblem(code)];
        return [NSString stringWithFormat:@"%@：%@", known[head] ?: @"暂不能卸载", [parts componentsJoinedByString:@"；"]];
    }
    if ([problem hasPrefix:@"sqlite_"]) return @"应用图谱数据库读写失败，请刷新后再试";
    if ([problem rangeOfString:@"^exit_-?[0-9]+$" options:NSRegularExpressionSearch].length)
        return [NSString stringWithFormat:@"助手异常退出（%@）", [problem substringFromIndex:5]];
    if ([problem rangeOfString:@"^[a-z0-9]+(_[a-z0-9]+)+$" options:NSRegularExpressionSearch].length)
        return [NSString stringWithFormat:@"检查未通过（%@）", problem];
    return problem;
}

static NSString *SCFmtBytes(int64_t bytes) {
    double v = bytes > 0 ? (double)bytes : 0.0;
    if (v >= 1e12) return [NSString stringWithFormat:@"%.2f TB", v / 1e12];
    if (v >= 10e9) return [NSString stringWithFormat:@"%.1f GB", v / 1e9];
    if (v >= 1e9)  return [NSString stringWithFormat:@"%.2f GB", v / 1e9];
    if (v >= 1e6)  return [NSString stringWithFormat:@"%.0f MB", v / 1e6];
    if (v >= 1e3)  return [NSString stringWithFormat:@"%.0f KB", v / 1e3];
    return [NSString stringWithFormat:@"%lld B", bytes];
}

static NSColor *SCTierColor(NSString *tier) {
    if ([tier isEqualToString:@"safe"])      return SC_RGB(0.22, 0.88, 0.58, 1.0);
    if ([tier isEqualToString:@"review"])    return SC_RGB(0.98, 0.72, 0.22, 1.0);
    return SC_RGB(0.99, 0.36, 0.42, 1.0);
}

static NSString *SCTierLabel(NSString *tier) {
    if ([tier isEqualToString:@"safe"])      return @"更新包候选";
    if ([tier isEqualToString:@"review"])    return @"待核实";
    return @"保护禁删";
}

static NSColor *SCLedgerColor(NSString *key) {
    if ([key isEqualToString:@"system_vm"])    return SC_RGB(0.56, 0.44, 0.98, 1.0);
    if ([key isEqualToString:@"safe"])         return SC_RGB(0.22, 0.88, 0.58, 1.0);
    if ([key isEqualToString:@"review"])       return SC_RGB(0.98, 0.72, 0.22, 1.0);
    if ([key isEqualToString:@"protected"])    return SC_RGB(0.99, 0.36, 0.42, 0.88);
    if ([key isEqualToString:@"long_tail"])    return SC_RGB(0.45, 0.52, 0.66, 0.90);
    if ([key isEqualToString:@"snapshot_tcc"]) return SC_RGB(0.26, 0.64, 0.98, 0.90);
    return SC_W(0.14); /* free */
}

/* Remembers the colour it was given, so that the solid style can come and go. */
@interface MPScanLabel : NSTextField
- (void)refreshStyle;
@end

@implementation MPScanLabel {
    NSColor *_given;
}
- (void)setTextColor:(NSColor *)color { _given = color; [super setTextColor:color ? SCInk(color) : nil]; }
- (void)refreshStyle { if (_given) [super setTextColor:SCInk(_given)]; }
@end

static void SCRefreshStyle(NSView *view) {
    if ([view respondsToSelector:@selector(refreshStyle)]) [(MPScanLabel *)view refreshStyle];
    for (NSView *child in view.subviews) SCRefreshStyle(child);
}

static NSTextField *SCMakeLabel(NSFont *font, NSColor *color, NSTextAlignment align, BOOL wraps) {
    NSTextField *tf = [[MPScanLabel alloc] initWithFrame:NSZeroRect];
    tf.editable = NO;
    tf.selectable = NO;
    tf.bezeled = NO;
    tf.drawsBackground = NO;
    tf.font = font;
    tf.textColor = color;
    tf.alignment = align;
    tf.lineBreakMode = wraps ? NSLineBreakByWordWrapping : NSLineBreakByTruncatingTail;
    tf.maximumNumberOfLines = wraps ? 0 : 1;
    tf.usesSingleLineMode = !wraps;
    tf.cell.wraps = wraps;
    tf.cell.scrollable = NO;
    return tf;
}

/* Plain, selectable text only, including when the helper returns rich-looking markup. */
static NSScrollView *SCReadingPane(NSSize size, NSString *label) {
    NSScrollView *scroll = [NSTextView scrollableTextView];
    scroll.hasVerticalScroller = YES;
    scroll.autohidesScrollers = YES;
    scroll.borderType = NSNoBorder;
    [scroll setFrameSize:size];
    NSTextView *text = scroll.documentView;
    text.richText = NO;
    text.editable = NO;
    text.selectable = YES;
    text.textContainerInset = NSMakeSize(5, 4);
    text.font = SC_Font(12, NSFontWeightRegular);
    text.accessibilityLabel = label;
    return scroll;
}

static CGFloat SCMeasureTextHeight(NSString *text, NSFont *font, CGFloat width) {
    if (!text.length || width <= 20) return 15.0;
    NSDictionary *attrs = @{ NSFontAttributeName: font };
    NSRect r = [text boundingRectWithSize:NSMakeSize(width, 2000)
                                  options:NSStringDrawingUsesLineFragmentOrigin | NSStringDrawingUsesFontLeading
                               attributes:attrs];
    return ceil(MAX(15.0, r.size.height));
}

/* ========================================================================== */
/* Basic UI Primitives                                                         */
/* ========================================================================== */

@interface MPScanFlippedView : NSView
@property (nonatomic, copy, nullable) void (^onLayout)(NSSize size);
- (void)setFill:(NSColor *)fill edge:(NSColor *)edge width:(CGFloat)width radius:(CGFloat)radius;
@end

@implementation MPScanFlippedView {
    NSColor *_edge;
    CGFloat _edgeWidth;
}
- (BOOL)isFlipped { return YES; }
- (void)setFill:(NSColor *)fill edge:(NSColor *)edge width:(CGFloat)width radius:(CGFloat)radius {
    self.wantsLayer = YES;
    self.layer.cornerRadius = radius;
    self.layer.backgroundColor = fill.CGColor;
    _edge = edge;
    _edgeWidth = width;
    [self refreshStyle];
}
/* The tinted fill reads well on an opaque ground. Only the outline has to become visible. */
- (void)refreshStyle {
    if (!_edge) return;
    self.layer.borderColor = (gSolid ? [_edge colorWithAlphaComponent:0.9] : _edge).CGColor;
    self.layer.borderWidth = gSolid ? 1.0 : _edgeWidth;
}
- (void)layout {
    [super layout];
    if (_onLayout) _onLayout(self.bounds.size);
}
@end

/* What a pill and a card have in common: pointer, keyboard, VoiceOver and the disabled state. */
@interface MPScanControl : NSView <NSAccessibilityButton>
@property (nonatomic, assign) BOOL enabled;
@property (nonatomic, readonly) BOOL hover, pressed;
- (void)refreshStyle;   /* for subclasses */
- (void)press;          /* for subclasses */
@end

@implementation MPScanControl {
    NSTrackingArea *_tracking;
}

- (instancetype)initWithFrame:(NSRect)frame {
    if ((self = [super initWithFrame:frame])) {
        self.wantsLayer = YES;
        self.layer.cornerCurve = kCACornerCurveContinuous;
        _enabled = YES;
    }
    return self;
}

- (BOOL)isFlipped { return YES; }
- (void)refreshStyle {}
- (void)press {}
- (void)setEnabled:(BOOL)enabled {
    _enabled = enabled;
    _pressed = NO;
    self.alphaValue = enabled ? 1.0 : 0.42;
    [self refreshStyle];
}

- (void)updateTrackingAreas {
    if (_tracking) { [self removeTrackingArea:_tracking]; _tracking = nil; }
    _tracking = [[NSTrackingArea alloc] initWithRect:NSZeroRect
                                             options:NSTrackingMouseEnteredAndExited | NSTrackingActiveAlways | NSTrackingInVisibleRect
                                               owner:self
                                            userInfo:nil];
    [self addTrackingArea:_tracking];
    [super updateTrackingAreas];
}
- (void)mouseEntered:(NSEvent *)event { _hover = YES; [self refreshStyle]; }
- (void)mouseExited:(NSEvent *)event { _hover = NO; _pressed = NO; [self refreshStyle]; }
- (void)mouseDown:(NSEvent *)event { if (!_enabled) return; _pressed = YES; [self refreshStyle]; }
- (void)mouseUp:(NSEvent *)event {
    if (!_enabled || !_pressed) return;
    _pressed = NO; [self refreshStyle];
    NSPoint p = [self convertPoint:event.locationInWindow fromView:nil];
    if (NSPointInRect(p, self.bounds)) [self press];
}

/* The keyboard may land here. A click leaves the focus where it was, for example in the question field. */
- (BOOL)acceptsFirstResponder { return _enabled && NSApp.currentEvent.type != NSEventTypeLeftMouseDown; }
- (void)keyDown:(NSEvent *)event {
    BOOL plain = !(event.modifierFlags & (NSEventModifierFlagCommand | NSEventModifierFlagControl | NSEventModifierFlagOption));
    if (!_enabled || !plain || ![@[@" ", @"\r", @"\003"] containsObject:event.charactersIgnoringModifiers ?: @""]) {
        [super keyDown:event];
        return;
    }
    if (!event.isARepeat) [self press];
}
- (NSRect)focusRingMaskBounds { return self.bounds; }
- (void)drawFocusRingMask {
    CGFloat r = self.layer.cornerRadius;
    [[NSBezierPath bezierPathWithRoundedRect:self.bounds xRadius:r yRadius:r] fill];
}

- (BOOL)isAccessibilityElement { return YES; }
- (NSAccessibilityRole)accessibilityRole { return NSAccessibilityButtonRole; }
- (NSString *)accessibilityLabel { return self.toolTip; }
- (NSArray *)accessibilityChildren { return @[]; }       /* the labels inside are part of the name */
- (BOOL)isAccessibilityEnabled { return _enabled; }
- (BOOL)accessibilityPerformPress {
    if (!_enabled) return NO;
    [self press];
    return YES;
}
@end

@interface MPScanPillButton : MPScanControl
@property (nonatomic, copy) NSString *title;
@property (nonatomic, strong) NSColor *tintColor;
@property (nonatomic, assign) BOOL filled;
@property (nonatomic, readonly) CGFloat fittingWidth;    /* shows the whole title */
@property (nonatomic, copy, nullable) void (^onClick)(void);
@end

@implementation MPScanPillButton {
    NSTextField *_label;
}

- (instancetype)initWithTitle:(NSString *)title tint:(NSColor *)tint filled:(BOOL)filled {
    if ((self = [super initWithFrame:NSZeroRect])) {
        self.layer.cornerRadius = 7.5;
        _title = [title copy];
        _tintColor = tint;
        _filled = filled;
        _label = SCMakeLabel(SC_Font(10.5, filled ? NSFontWeightSemibold : NSFontWeightMedium),
                             filled ? [NSColor whiteColor] : tint,
                             NSTextAlignmentCenter, NO);
        _label.stringValue = title;
        [self addSubview:_label];
        [self refreshStyle];
    }
    return self;
}

- (void)setTitle:(NSString *)title { _title = [title copy]; _label.stringValue = title ?: @""; }
- (void)setTintColor:(NSColor *)tintColor { _tintColor = tintColor; [self refreshStyle]; }
- (CGFloat)fittingWidth { return ceil(_label.intrinsicContentSize.width) + 14; }
- (void)press { if (_onClick) _onClick(); }
/* Without the arrows that only decorate the title. */
- (NSString *)accessibilityLabel {
    return [_title stringByTrimmingCharactersInSet:[NSCharacterSet characterSetWithCharactersInString:@"←▾ "]];
}

- (void)layout {
    [super layout];
    CGFloat h = self.bounds.size.height;
    _label.frame = NSMakeRect(5, floor((h - 14.0) * 0.5), MAX(0, self.bounds.size.width - 10), 14.0);
}

- (void)refreshStyle {
    BOOL down = self.pressed, over = self.hover;
    NSColor *bg, *bd, *fg;
    if (_filled) {
        bg = [_tintColor colorWithAlphaComponent:down ? 0.95 : gSolid ? 1.0 : over ? 0.88 : 0.78];
        bd = [_tintColor colorWithAlphaComponent:0.95];
        fg = gSolid ? NSColor.blackColor : NSColor.whiteColor;      /* white is too faint on a bright fill */
    } else {
        bg = [_tintColor colorWithAlphaComponent:down ? 0.28 : over ? 0.21 : 0.11];
        bd = [_tintColor colorWithAlphaComponent:gSolid ? 0.95 : over ? 0.58 : 0.30];
        fg = over ? NSColor.whiteColor : _tintColor;
    }
    if (gSolid && over && _filled) bd = NSColor.whiteColor;
    self.layer.backgroundColor = bg.CGColor;
    self.layer.borderColor = bd.CGColor;
    self.layer.borderWidth = gSolid ? 1.0 : 0.8;
    _label.textColor = fg;
}
@end

/* ========================================================================== */
/* Disk capacity and file block estimates                                   */
/* ========================================================================== */

@interface MPLedgerBarView : MPScanFlippedView
- (void)updateWithLedger:(nullable NSDictionary *)ledger;
@end

@implementation MPLedgerBarView {
    NSTextField *_headerLeft;
    NSTextField *_headerRight;
    NSView *_barTrack;
    NSMutableArray<CALayer *> *_segLayers;
    NSTextField *_legendLbl;
    NSDictionary *_ledger;
}

- (instancetype)initWithFrame:(NSRect)frame {
    if ((self = [super initWithFrame:frame])) {
        [self setFill:SC_W(0.055) edge:SC_W(0.10) width:0.7 radius:11.0];
        self.layer.cornerCurve = kCACornerCurveContinuous;

        _segLayers = [NSMutableArray array];
        _headerLeft = SCMakeLabel(SC_Font(11.0, NSFontWeightSemibold), SC_W(0.90), NSTextAlignmentLeft, NO);
        _headerLeft.stringValue = @"磁盘占用估算";
        [self addSubview:_headerLeft];

        _headerRight = SCMakeLabel(SC_Mono(10.0, NSFontWeightMedium), SC_RGB(0.42, 0.90, 0.72, 0.92), NSTextAlignmentRight, NO);
        _headerRight.stringValue = @"等待扫描…";
        [self addSubview:_headerRight];

        _barTrack = [[NSView alloc] initWithFrame:NSZeroRect];
        _barTrack.wantsLayer = YES;
        _barTrack.layer.cornerRadius = 5.5;
        _barTrack.layer.masksToBounds = YES;
        _barTrack.layer.backgroundColor = SC_W(0.08).CGColor;
        [self addSubview:_barTrack];

        _legendLbl = SCMakeLabel(SC_Font(10.0, NSFontWeightRegular), SC_W(0.68), NSTextAlignmentLeft, NO);
        _legendLbl.stringValue = @"扫描后显示系统、缓存、个人资料、未归因空间和可用容量";
        [self addSubview:_legendLbl];
    }
    return self;
}

- (void)updateWithLedger:(nullable NSDictionary *)ledger {
    _ledger = ledger;
    if (!ledger) {
        _headerLeft.stringValue = @"磁盘占用估算";
        _headerRight.stringValue = @"等待扫描…";
        _legendLbl.stringValue = @"";
        self.toolTip = nil;
        [self relayoutSegments];
        return;
    }

    NSString *totalH = ledger[@"total_human"] ?: @"";
    NSString *usedH = ledger[@"used_human"] ?: @"";
    NSString *freeH = ledger[@"free_human"] ?: @"";
    BOOL overlap = [ledger[@"overlap_bytes"] longLongValue] > 0;
    NSString *errH = overlap ? ledger[@"overlap_human"] : (ledger[@"unattributed_human"] ?: @"未知");
    _headerRight.textColor = overlap ? NSColor.systemOrangeColor : SC_W(0.75);
    _headerLeft.stringValue = [NSString stringWithFormat:@"磁盘容量（已用 %@ / %@ · 可用 %@）", usedH, totalH, freeH];
    _headerRight.stringValue = [NSString stringWithFormat:@"%@ %@", overlap ? @"超额估算" : @"未归因", errH];

    NSArray *segs = [ledger[@"segments"] isKindOfClass:[NSArray class]] ? ledger[@"segments"] : @[];
    NSMutableArray<NSString *> *parts = [NSMutableArray array];
    NSMutableString *tip = [NSMutableString string];
    for (NSDictionary *s in segs) {
        if ([s[@"bytes"] longLongValue] <= 0) continue;
        NSString *key = s[@"key"] ?: @"";
        NSString *dot = @"●";
        if ([key isEqualToString:@"system_vm"]) dot = @"🟣";
        else if ([key isEqualToString:@"safe"]) dot = @"🟢";
        else if ([key isEqualToString:@"review"]) dot = @"🟡";
        else if ([key isEqualToString:@"protected"]) dot = @"🔴";
        else if ([key isEqualToString:@"long_tail"]) dot = @"⚪";
        else if ([key isEqualToString:@"snapshot_tcc"]) dot = @"🔵";
        else if ([key isEqualToString:@"free"]) dot = @"⬛";
        [parts addObject:[NSString stringWithFormat:@"%@ %@ %@", dot, s[@"label"] ?: @"", s[@"human"] ?: @""]];
        [tip appendFormat:@"%@ %@ (%@%%)：%@\n", s[@"label"] ?: @"", s[@"human"] ?: @"", s[@"pct"] ?: @0, s[@"detail"] ?: @""];
    }
    _legendLbl.stringValue = [parts componentsJoinedByString:@"   "];
    self.toolTip = tip;
    [self relayoutSegments];
}

- (void)layout {
    [super layout];
    CGFloat w = self.bounds.size.width;
    _headerLeft.frame = NSMakeRect(12, 7, MAX(120, w - 130), 15);
    _headerRight.frame = NSMakeRect(w - 118, 8, 106, 14);
    _barTrack.frame = NSMakeRect(12, 26, MAX(40, w - 24), 11);
    _legendLbl.frame = NSMakeRect(12, 42, MAX(40, w - 24), 15);
    [self relayoutSegments];
}

- (void)relayoutSegments {
    for (CALayer *l in _segLayers) l.hidden = YES;
    if (!_ledger) return;

    NSArray *segs = [_ledger[@"segments"] isKindOfClass:[NSArray class]] ? _ledger[@"segments"] : @[];
    double total = [_ledger[@"total_bytes"] doubleValue];
    if (total <= 0) return;

    CGFloat barW = _barTrack.bounds.size.width;
    CGFloat barH = _barTrack.bounds.size.height;
    if (barW <= 0) return;

    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    CGFloat x = 0.0;
    double estimate = 0;
    for (NSDictionary *seg in segs) if (![seg[@"key"] isEqual:@"free"]) estimate += [seg[@"bytes"] doubleValue];
    double scale = estimate > 0 ? [_ledger[@"used_bytes"] doubleValue] / estimate : 0;
    for (NSUInteger i = 0; i < segs.count; i++) {
        NSDictionary *s = segs[i];
        double b = [s[@"bytes"] doubleValue];
        if (b <= 0) continue;
        CGFloat segW = [s[@"key"] isEqual:@"free"] ? MAX(0, barW - x) : (CGFloat)(b * scale / total) * barW;
        while (_segLayers.count <= i) {
            CALayer *layer = [CALayer layer];
            [_barTrack.layer addSublayer:layer];
            [_segLayers addObject:layer];
        }
        CALayer *l = _segLayers[i];
        l.hidden = NO;
        l.backgroundColor = SCLedgerColor(s[@"key"] ?: @"").CGColor;
        l.frame = CGRectMake(x, 0, segW, barH);
        x += segW;
    }
    [CATransaction commit];
}
@end

/* ========================================================================== */
/* Filter KPI Card                                                             */
/* ========================================================================== */

@interface MPScanFilterCard : MPScanControl
@property (nonatomic, copy) NSString *filterKey;
@property (nonatomic, strong) NSColor *accentColor;
@property (nonatomic, assign) BOOL selected;
@property (nonatomic, strong) NSTextField *titleLabel;
@property (nonatomic, strong) NSTextField *valueLabel;
@property (nonatomic, strong) NSTextField *subLabel;
@property (nonatomic, copy, nullable) void (^onClick)(NSString *filterKey);
@end

@implementation MPScanFilterCard {
    CALayer *_dot;
}

- (instancetype)initWithKey:(NSString *)key title:(NSString *)title accent:(NSColor *)accent {
    if ((self = [super initWithFrame:NSZeroRect])) {
        self.layer.cornerRadius = 10.0;
        _filterKey = [key copy];
        _accentColor = accent;
        _dot = [CALayer layer];
        _dot.cornerRadius = 3.5;
        _dot.backgroundColor = accent.CGColor;
        [self.layer addSublayer:_dot];
        _titleLabel = SCMakeLabel(SC_Font(10.0, NSFontWeightMedium), SC_W(0.76), NSTextAlignmentLeft, NO);
        _titleLabel.stringValue = title;
        [self addSubview:_titleLabel];
        _valueLabel = SCMakeLabel(SC_Rounded(15.0, NSFontWeightBold), [NSColor whiteColor], NSTextAlignmentLeft, NO);
        _valueLabel.stringValue = @"--";
        [self addSubview:_valueLabel];
        _subLabel = SCMakeLabel(SC_Font(9.5, NSFontWeightRegular), SC_W(0.50), NSTextAlignmentRight, NO);
        _subLabel.stringValue = @"0 项";
        [self addSubview:_subLabel];
        [self refreshStyle];
    }
    return self;
}
- (void)layout {
    [super layout];
    CGFloat w = self.bounds.size.width;
    _dot.frame = CGRectMake(10, 10.5, 7, 7);
    _titleLabel.frame = NSMakeRect(21, 7, w - 30, 14);
    _valueLabel.frame = NSMakeRect(10, 23, w - 56, 20);
    _subLabel.frame = NSMakeRect(w - 54, 28, 44, 13);
}
- (void)setSelected:(BOOL)selected { _selected = selected; [self refreshStyle]; }
- (void)refreshStyle {
    BOOL over = self.hover;
    NSColor *bg = _selected ? [_accentColor colorWithAlphaComponent:0.16] : SC_W(over ? 0.09 : 0.052);
    NSColor *bd = _selected ? [_accentColor colorWithAlphaComponent:gSolid ? 1.0 : 0.65] :
                  gSolid ? SC_W(over ? 0.9 : 0.5) : SC_W(over ? 0.18 : 0.09);
    self.layer.backgroundColor = bg.CGColor;
    self.layer.borderColor = bd.CGColor;
    self.layer.borderWidth = gSolid ? (_selected ? 2.0 : 1.0) : _selected ? 1.1 : 0.7;
}
- (void)press { if (_onClick) _onClick(_filterKey); }
- (NSString *)accessibilityLabel {
    NSMutableArray *parts = [NSMutableArray array];
    for (NSTextField *f in @[_titleLabel, _valueLabel, _subLabel])
        if ([f.stringValue rangeOfCharacterFromSet:NSCharacterSet.alphanumericCharacterSet].length) [parts addObject:f.stringValue];
    return [parts componentsJoinedByString:@"，"];
}
- (id)accessibilityValue { return _selected ? @"当前筛选" : nil; }
- (BOOL)isAccessibilitySelected { return _selected; }
@end

static NSString *MDText(id value) {
    if (![value isKindOfClass:NSString.class]) return @"";
    NSMutableString *text = [value mutableCopy];
    for (NSString *special in @[@"\\",@"`",@"|",@"[",@"]",@"<",@">",@"*", @"#", @"_"]) {
        [text replaceOccurrencesOfString:special withString:[@"\\" stringByAppendingString:special]
                                  options:0 range:NSMakeRange(0,text.length)];
    }
    return [[text componentsSeparatedByCharactersInSet:NSCharacterSet.newlineCharacterSet] componentsJoinedByString:@" "];
}

static NSString *SCVolumeHashPrefix(NSString *volumePath) {
    NSString *canonical = volumePath.length ? volumePath.stringByStandardizingPath : @"/";
    if (!canonical.length) canonical = @"/";
    NSData *utf8 = [canonical dataUsingEncoding:NSUTF8StringEncoding];
    unsigned char digest[CC_SHA1_DIGEST_LENGTH];
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    CC_SHA1(utf8.bytes, (CC_LONG)utf8.length, digest);
#pragma clang diagnostic pop
    return [NSString stringWithFormat:@"%02x%02x%02x%02x%02x",
            digest[0], digest[1], digest[2], digest[3], digest[4]];
}

NSString *MPScanMarkdown(NSDictionary *result) {
    NSDictionary *vol = result[@"volume"];
    NSMutableString *md = [NSMutableString stringWithCapacity:8192];
    [md appendFormat:@"# MacPulse 磁盘报告 · %@\n\n%@  ·  %@\n\n", MDText(vol[@"name"]), MDText(result[@"generated_at"]), MDText(vol[@"path"])];
    [md appendFormat:@"总容量 %@，已用 %@，剩余 %@\n\n",MDText(vol[@"total_human"]),MDText(vol[@"used_human"]),MDText(vol[@"avail_human"])];
    if ([result[@"coverage"][@"partial"] boolValue]) [md appendString:@"**统计不完整，未读部分未计入。**\n\n"];
    [md appendFormat:@"## %@\n\n%@\n\n", MDText(result[@"headline"]), MDText(result[@"summary"])];
    [md appendString:@"| 构成 | 占用 | 占比 | 说明 |\n| --- | ---: | ---: | --- |\n"];
    for (NSDictionary *seg in result[@"ledger"][@"segments"]) {
        if (![seg isKindOfClass:NSDictionary.class]) continue;
        [md appendFormat:@"| %@ | %@ | %@%% | %@ |\n", MDText(seg[@"label"]), MDText(seg[@"human"]), MDText([seg[@"pct"] description]), MDText(seg[@"detail"])];
    }
    [md appendString:@"\n## 扫描项目\n\n"];
    for (NSDictionary *item in result[@"items"]) {
        NSArray *subs = [item[@"sub_items"] isKindOfClass:NSArray.class] ? item[@"sub_items"] : @[];
        for (NSDictionary *r in [@[item] arrayByAddingObjectsFromArray:subs]) {
            NSString *path = r[@"path"];
            [md appendFormat:@"%@ %@ · %@\n\n%@\n\n%@\n\n%@\n\n",
                r == item ? @"###" : @"####", MDText(r[@"display_name"] ?: path.lastPathComponent),
                MDText(r[@"size_human"]),MDText(r[@"display_path"] ?: path),
                MDText(r[@"what_is_it"]),MDText(r[@"why_safe_or_not"] ?: r[@"safety"][@"hard_reason"])];
        }
    }
    [md appendString:@"历史快照仅供核对。操作前须重新扫描并确认依赖。\n"];
    return md;
}

@implementation MPDiskScanWindowController {
    NSWindow *_window;
    NSVisualEffectView *_effect;
    MPScanFlippedView *_root;
    CAGradientLayer *_bgTint;
    CAGradientLayer *_aura;
    BOOL _solid;

    /* Header */
    NSTextField *_titleLbl;
    NSTextField *_subLbl;
    NSPopUpButton *_volumePopup;
    NSMutableArray<NSString *> *_volumePaths;
    BOOL _volumesStale;                   /* a disk came or went while the list had to stay as it was */
    NSPopUpButton *_modelPopup;
    NSArray<NSString *> *_modelIds;
    MPScanPillButton *_contextBtn;
    MPScanPillButton *_scanBtn;
    MPScanPillButton *_exportBtn;

    /* Progress & drill bar */
    MPScanFlippedView *_statusBar;
    NSProgressIndicator *_progressBar;
    NSTextField *_statusLbl;
    MPScanPillButton *_backToRootBtn;

    /* Disk capacity */
    MPLedgerBarView *_ledgerBar;

    /* Agent Live Investigation Trace Strip */
    MPScanFlippedView *_traceBox;
    NSTextField *_traceHeaderLbl;
    MPScanPillButton *_traceToggleBtn;
    NSTextField *_traceBodyLbl;
    BOOL _traceExpanded;
    NSMutableArray<NSString *> *_traceLines;

    /* Root-Cause Prescriptions Strip */
    MPScanFlippedView *_rxBox;

    /* KPI Filter Cards */
    MPScanFilterCard *_cardAll;
    MPScanFilterCard *_cardSafe;
    MPScanFilterCard *_cardReview;
    MPScanFilterCard *_cardProtected;
    NSString *_activeFilter;

    /* Summary card */
    MPScanFlippedView *_summaryBox;
    NSScrollView *_summaryScroll;
    NSTextField *_headlineLbl;
    NSTextField *_summaryLbl;
    MPScanPillButton *_selectAllSafeBtn;

    /* Scrollable Items */
    NSScrollView *_scrollView;
    MPScanOutline *_listDocView;
    NSTextField *_outlineNotice, *_fda, *_indexLbl;
    MPScanPillButton *_indexRefreshBtn;
    NSButton *_privacy;
    NSSegmentedControl *_tabs, *_scope;
    MPReviewPane *_review;
    NSTask *_reviewTask;
    NSMutableSet<NSTask *> *_treeTasks;
    BOOL _allSelected;
    NSInteger _selectionCount, _eligibleCount;
    int64_t _selectionBytes, _eligibleBytes;

    /* Bottom Batch Simulator Bar */
    MPScanFlippedView *_batchBar;
    NSTextField *_batchInfoLbl;
    MPScanPillButton *_batchTrashBtn;
    MPScanPillButton *_openTrashBtn;
    MPScanPillButton *_batchClearBtn;

    /* AI advisor */
    MPScanFlippedView *_qaAnswerBox;
    NSScrollView *_qaAnswerScroll;
    NSTextView *_qaAnswerText;
    MPScanPillButton *_qaCloseBtn;
    BOOL _qaAnswerVisible;
    MPScanFlippedView *_qaBar;
    NSTextField *_qaInput;
    MPScanPillButton *_qaSendBtn;
    NSArray<MPScanPillButton *> *_qaChips;
    MPScanFlippedView *_memoryBar;
    NSPopUpButton *_memoryChoice;
    NSScrollView *_memoryDetail;
    MPScanPillButton *_rememberBtn;
    NSArray<NSDictionary *> *_pendingMemories;

    /* State & async subprocesses */
    NSDictionary *_currentResult;
    NSArray<NSDictionary *> *_cleanupRows;
    NSString *_currentDrillPath;
    NSMutableDictionary<NSString *, NSString *> *_doneStatuses; /* path -> @"已移废纸篓" / @"已搬外接盘" */
    NSMutableSet<NSString *> *_selectedPaths;
    NSMutableDictionary<NSString *, NSDictionary *> *_selectableByPath;
    BOOL _isScanning;
    BOOL _isExecuting;
    BOOL _isAsking;
    NSTask *_scanTask;
    NSTask *_execTask;
    NSTask *_askTask;
    NSTask *_contextTask;   /* read-only status, cancellable like the scan */
    NSMutableSet<NSString *> *_keptPaths; /* protected from this window */
    NSMutableSet<NSString *> *_quitAsked; /* items and applications already asked about in this operation */
    NSMutableOrderedSet<NSString *> *_quitHints;
    MPGracefulQuit *_quitter;
    NSTask *_blockersTask;
    NSDictionary *_resumeReview;          /* opened again once the list without its host is back */
    NSTask *_resumeTask;                  /* the one listing that may do so */
    BOOL _resultIsLive;
    BOOL _hasCompleteResult;
    BOOL _fdaGranted;
    NSUInteger _viewGeneration;
}

- (instancetype)initWithInitialVolume:(nullable NSString *)volumePath {
    if ((self = [super init])) {
        _doneStatuses = [NSMutableDictionary dictionary];
        _keptPaths = [NSMutableSet set];
        _quitAsked = [NSMutableSet set];
        _quitHints = [NSMutableOrderedSet orderedSet];
        _selectedPaths = [NSMutableSet set];
        _selectableByPath = [NSMutableDictionary dictionary];
        _traceLines = [NSMutableArray array];
        _activeFilter = @"all";
        _modelIds = @[
            @"agy/gemini-4-hydrogen",
            @"agy/gemini-4-neon",
            @"agy/gemini-4-carbon",
            @"rules-only",
            @"codex/gpt-6.3-astra",
            @"claude/claude-opus-5-5",
        ];
        [self buildWindow];
        [self refreshFDAStatus];
        [self populateVolumesSelecting:volumePath];
        [self volumeChanged:nil];
        NSNotificationCenter *nc = NSNotificationCenter.defaultCenter;
        [nc addObserver:self selector:@selector(handleApplicationDidBecomeActive:)
                   name:NSApplicationDidBecomeActiveNotification object:nil];
        NSNotificationCenter *wsc = NSWorkspace.sharedWorkspace.notificationCenter;
        [wsc addObserver:self selector:@selector(handleVolumeListChanged:)
                    name:NSWorkspaceDidMountNotification object:nil];
        [wsc addObserver:self selector:@selector(handleVolumeListChanged:)
                    name:NSWorkspaceDidUnmountNotification object:nil];
        [wsc addObserver:self selector:@selector(appearanceChanged:)
                    name:NSWorkspaceAccessibilityDisplayOptionsDidChangeNotification object:nil];
        /* By name, because MPSettings.m is not linked everywhere this window is. */
        [nc addObserver:self selector:@selector(appearanceChanged:) name:@"MPSettingsDidChangeNotification" object:nil];
    }
    return self;
}

- (void)dealloc {
    [NSNotificationCenter.defaultCenter removeObserver:self];
    [NSWorkspace.sharedWorkspace.notificationCenter removeObserver:self];
    [self cancelActiveTasks];
    _window.delegate = nil;
}

- (NSWindow *)window { return _window; }
- (BOOL)isExecutingOperation { return _isExecuting; }

#pragma mark - Appearance & Version

- (NSBundle *)infoBundle { return NSBundle.mainBundle; }

/* " v4.3.1", or nothing outside an application. */
- (NSString *)versionSuffix {
    id version = [self.infoBundle objectForInfoDictionaryKey:@"CFBundleShortVersionString"];
    return [version isKindOfClass:NSString.class] && [version length] ? [@" v" stringByAppendingString:version] : @"";
}

- (BOOL)reducesTransparency { return NSWorkspace.sharedWorkspace.accessibilityDisplayShouldReduceTransparency; }
- (BOOL)wantsSolid {
    return self.reducesTransparency || [[NSUserDefaults.standardUserDefaults stringForKey:@"glassTheme"] isEqual:@"high_contrast"];
}

/* The saved theme is never touched, so switching the system option off restores it. */
- (void)appearanceChanged:(NSNotification *)note {
    (void)note;
    if (self.wantsSolid != _solid) [self applyAppearance];
}

- (void)applyAppearance {
    gSolid = _solid = self.wantsSolid;
    NSColor *ground = SC_RGB(0.02, 0.025, 0.05, 1);
    _window.opaque = _solid;
    _window.backgroundColor = _solid ? ground : NSColor.clearColor;
    _effect.blendingMode = _solid ? NSVisualEffectBlendingModeWithinWindow : NSVisualEffectBlendingModeBehindWindow;
    _effect.state = _solid ? NSVisualEffectStateInactive : NSVisualEffectStateActive;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    _aura.hidden = _solid;
    _bgTint.colors = _solid ? @[(id)ground.CGColor, (id)ground.CGColor] :
        @[(id)SC_RGB(0.065, 0.075, 0.145, 0.86).CGColor, (id)SC_RGB(0.038, 0.045, 0.095, 0.94).CGColor];
    SCRefreshStyle(_root);
    [CATransaction commit];
    [_listDocView syncVisible];
}

#pragma mark - Build Window

- (void)buildWindow {
    NSRect frame = NSMakeRect(0, 0, 940, 740);
    _window = [[NSWindow alloc] initWithContentRect:frame
                                          styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable |
                                                    NSWindowStyleMaskMiniaturizable | NSWindowStyleMaskResizable |
                                                    NSWindowStyleMaskFullSizeContentView
                                            backing:NSBackingStoreBuffered
                                              defer:NO];
    _window.title = [@"MacPulse 磁盘工作台" stringByAppendingString:self.versionSuffix];
    _window.titleVisibility = NSWindowTitleHidden;
    _window.titlebarAppearsTransparent = YES;
    _window.appearance = [NSAppearance appearanceNamed:NSAppearanceNameDarkAqua];
    _window.minSize = NSMakeSize(760, 600);
    _window.releasedWhenClosed = NO;
    _window.delegate = self;
    [_window center];

    NSVisualEffectView *vev = [[NSVisualEffectView alloc] initWithFrame:frame];
    vev.material = NSVisualEffectMaterialHUDWindow;
    vev.appearance = [NSAppearance appearanceNamed:NSAppearanceNameDarkAqua];
    vev.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    vev.wantsLayer = YES;
    _effect = vev;

    _bgTint = [CAGradientLayer layer];
    _bgTint.startPoint = CGPointMake(0, 1);
    _bgTint.endPoint = CGPointMake(1, 0);
    [vev.layer addSublayer:_bgTint];

    _aura = [CAGradientLayer layer];
    _aura.type = kCAGradientLayerRadial;
    _aura.colors = @[
        (id)SC_RGB(0.16, 0.80, 0.92, 0.18).CGColor,
        (id)SC_RGB(0.16, 0.80, 0.92, 0.0).CGColor,
    ];
    _aura.startPoint = CGPointMake(0.12, 0.94);
    _aura.endPoint = CGPointMake(0.68, 0.25);
    [vev.layer addSublayer:_aura];

    __weak __typeof__(self) weakSelf = self;
    _root = [[MPScanFlippedView alloc] initWithFrame:frame];
    _root.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    _root.onLayout = ^(NSSize sz) { [weakSelf layoutAll:sz]; };
    [vev addSubview:_root];
    _window.contentView = vev;

    /* ---- Header ---- */
    _titleLbl = SCMakeLabel(SC_Font(15.5, NSFontWeightBold), [NSColor whiteColor], NSTextAlignmentLeft, NO);
    _titleLbl.stringValue = [@"✦ 磁盘工作台" stringByAppendingString:self.versionSuffix];
    [_root addSubview:_titleLbl];

    _subLbl = SCMakeLabel(SC_Font(10.5, NSFontWeightRegular), SC_W(0.58), NSTextAlignmentLeft, NO);
    _subLbl.stringValue = @"磁盘占用分析 · 离线规则或 AI 顾问";
    [_root addSubview:_subLbl];

    _volumePopup = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
    _volumePopup.controlSize = NSControlSizeSmall;
    _volumePopup.target = self;
    _volumePopup.action = @selector(volumeChanged:);
    _volumePopup.font = SC_Font(11.0, NSFontWeightMedium);
    [_root addSubview:_volumePopup];

    _modelPopup = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
    _modelPopup.controlSize = NSControlSizeSmall;
    _modelPopup.font = SC_Font(11.0, NSFontWeightMedium);
    [_modelPopup addItemsWithTitles:@[
        @"Gemini 4 Hydrogen (在线)",
        @"Gemini 4 Neon (深度)",
        @"Gemini 4 Carbon (旗舰)",
        @"离线规则模式",
        @"Codex · GPT-6.3-Astra",
        @"Claude Code · 无持久化",
    ]];
    _modelPopup.target = self;
    _modelPopup.action = @selector(modelChanged:);
    [self restoreModel];
    [_root addSubview:_modelPopup];

    _contextBtn = [[MPScanPillButton alloc] initWithTitle:@"🧠 调研 ▾" tint:SC_RGB(0.79, 0.76, 1, 1) filled:NO];
    _contextBtn.toolTip = @"管理调研授权、会话数据源和个人记忆";
    _contextBtn.accessibilityHelp = _contextBtn.toolTip;
    _contextBtn.onClick = ^{ [weakSelf showContextMenu]; };
    [_root addSubview:_contextBtn];

    _scanBtn = [[MPScanPillButton alloc] initWithTitle:@"开始扫盘" tint:SC_RGB(0.16, 0.78, 0.92, 1) filled:YES];
    _scanBtn.onClick = ^{ [weakSelf handleScanButtonClick]; };
    [_root addSubview:_scanBtn];

    _exportBtn = [[MPScanPillButton alloc] initWithTitle:@"导出 ▾" tint:SC_W(0.75) filled:NO];
    _exportBtn.enabled = NO;
    _exportBtn.onClick = ^{ [weakSelf showExportMenu]; };
    [_root addSubview:_exportBtn];

    /* ---- Progress / drill / action bar ---- */
    _statusBar = [[MPScanFlippedView alloc] initWithFrame:NSZeroRect];
    [_statusBar setFill:SC_W(0.055) edge:SC_W(0.30) width:0 radius:8.0];
    _statusBar.hidden = YES;
    [_root addSubview:_statusBar];

    _backToRootBtn = [[MPScanPillButton alloc] initWithTitle:@"← 返回全盘" tint:SC_RGB(0.68, 0.60, 1.0, 1) filled:NO];
    _backToRootBtn.hidden = YES;
    _backToRootBtn.onClick = ^{
        MPDiskScanWindowController *s = weakSelf; if (!s) return;
        [s startScanWithDrillPath:nil];
    };
    [_statusBar addSubview:_backToRootBtn];

    _progressBar = [[NSProgressIndicator alloc] initWithFrame:NSZeroRect];
    _progressBar.style = NSProgressIndicatorStyleBar;
    _progressBar.indeterminate = NO;
    _progressBar.minValue = 0;
    _progressBar.maxValue = 100;
    _progressBar.controlSize = NSControlSizeSmall;
    [_statusBar addSubview:_progressBar];

    _statusLbl = SCMakeLabel(SC_Font(11.0, NSFontWeightRegular), SC_W(0.84), NSTextAlignmentLeft, NO);
    [_statusBar addSubview:_statusLbl];

    /* ---- Disk capacity ---- */
    _ledgerBar = [[MPLedgerBarView alloc] initWithFrame:NSZeroRect];
    [_root addSubview:_ledgerBar];

    /* ---- Agent Live Investigation Trace Strip ---- */
    _traceBox = [[MPScanFlippedView alloc] initWithFrame:NSZeroRect];
    [_traceBox setFill:SC_RGB(0.14, 0.12, 0.28, 0.55) edge:SC_RGB(0.56, 0.48, 1.0, 0.28) width:0.7 radius:9.0];
    _traceBox.hidden = YES;
    [_root addSubview:_traceBox];

    _traceHeaderLbl = SCMakeLabel(SC_Font(10.5, NSFontWeightSemibold), SC_RGB(0.78, 0.74, 1.0, 0.96), NSTextAlignmentLeft, NO);
    [_traceBox addSubview:_traceHeaderLbl];

    _traceToggleBtn = [[MPScanPillButton alloc] initWithTitle:@"展开轨迹" tint:SC_RGB(0.70, 0.64, 1.0, 1) filled:NO];
    _traceToggleBtn.onClick = ^{
        MPDiskScanWindowController *s = weakSelf; if (!s) return;
        s->_traceExpanded = !s->_traceExpanded;
        s->_traceToggleBtn.title = s->_traceExpanded ? @"收起轨迹" : @"展开轨迹";
        [s layoutAll:s->_root.bounds.size];
    };
    [_traceBox addSubview:_traceToggleBtn];

    _traceBodyLbl = SCMakeLabel(SC_Mono(10.0, NSFontWeightRegular), SC_W(0.76), NSTextAlignmentLeft, YES);
    [_traceBox addSubview:_traceBodyLbl];

    /* ---- Root-Cause Prescriptions Strip ---- */
    _rxBox = [[MPScanFlippedView alloc] initWithFrame:NSZeroRect];
    [_rxBox setFill:SC_RGB(0.98, 0.70, 0.20, 0.09) edge:SC_RGB(0.98, 0.74, 0.26, 0.30) width:0.75 radius:10.0];
    _rxBox.hidden = YES;
    [_root addSubview:_rxBox];

    /* ---- KPI Filter Cards ---- */
    void (^onFilter)(NSString *) = ^(NSString *key) {
        MPDiskScanWindowController *s = weakSelf; if (!s || s->_isExecuting) return;
        s->_activeFilter = key;
        [s updateFilterSelection];
        [s rebuildItemList];
    };
    _cardAll = [[MPScanFilterCard alloc] initWithKey:@"all" title:@"核心高占用项" accent:SC_RGB(0.36, 0.78, 1.0, 1)];
    _cardSafe = [[MPScanFilterCard alloc] initWithKey:@"safe" title:@"更新包候选" accent:SCTierColor(@"safe")];
    _cardReview = [[MPScanFilterCard alloc] initWithKey:@"review" title:@"待核实用途" accent:SCTierColor(@"review")];
    _cardProtected = [[MPScanFilterCard alloc] initWithKey:@"protected" title:@"请保留原路径" accent:SCTierColor(@"protected")];
    for (MPScanFilterCard *c in @[ _cardAll, _cardSafe, _cardReview, _cardProtected ]) {
        c.onClick = onFilter;
        [_root addSubview:c];
    }
    [self updateFilterSelection];

    /* ---- Summary Card ---- */
    _summaryBox = [[MPScanFlippedView alloc] initWithFrame:NSZeroRect];
    [_summaryBox setFill:SC_RGB(0.14, 0.65, 0.85, 0.09) edge:SC_RGB(0.22, 0.80, 0.96, 0.26) width:0.75 radius:10.0];
    [_root addSubview:_summaryBox];

    _headlineLbl = SCMakeLabel(SC_Font(12.0, NSFontWeightSemibold), SC_RGB(0.62, 0.93, 1.0, 1), NSTextAlignmentLeft, NO);
    _headlineLbl.stringValue = @"开始扫盘以查看空间分布和依赖";
    [_summaryBox addSubview:_headlineLbl];

    _selectAllSafeBtn = [[MPScanPillButton alloc] initWithTitle:@"全选更新包候选" tint:SCTierColor(@"safe") filled:NO];
    _selectAllSafeBtn.hidden = YES;
    _selectAllSafeBtn.onClick = ^{ [weakSelf selectAllSafeItems]; };
    [_summaryBox addSubview:_selectAllSafeBtn];

    _summaryLbl = SCMakeLabel(SC_Font(11.0, NSFontWeightRegular), SC_W(0.84), NSTextAlignmentLeft, YES);
    _summaryLbl.stringValue = @"先按本机文件统计占用。离线规则模式不会调用在线模型。";
    _summaryLbl.selectable = YES;
    _summaryScroll = [[NSScrollView alloc] initWithFrame:NSZeroRect];
    _summaryScroll.drawsBackground = NO;
    _summaryScroll.hasVerticalScroller = YES;
    _summaryScroll.autohidesScrollers = YES;
    _summaryScroll.documentView = _summaryLbl;
    [_summaryBox addSubview:_summaryScroll];

    /* ---- Scrollable Item List ---- */
    _scrollView = [[NSScrollView alloc] initWithFrame:NSZeroRect];
    _scrollView.drawsBackground = NO;
    _scrollView.hasVerticalScroller = YES;
    _scrollView.autohidesScrollers = YES;
    _scrollView.borderType = NSNoBorder;
    _tabs = [NSSegmentedControl segmentedControlWithLabels:@[@"空间大纲",@"应用卸载台",@"治理与外移",@"AI 顾问与权限"]
        trackingMode:NSSegmentSwitchTrackingSelectOne target:self action:@selector(changeTab)];
    _tabs.selectedSegment = 0;
    _scope = [NSSegmentedControl segmentedControlWithLabels:@[@"扫描建议",@"目录索引"]
        trackingMode:NSSegmentSwitchTrackingSelectOne target:self action:@selector(changeScope)];
    _scope.selectedSegment = 0;
    _fda = SCMakeLabel(SC_Font(12,NSFontWeightMedium),SC_W(0.8),NSTextAlignmentLeft,NO);
    _privacy = [NSButton buttonWithTitle:@"完全磁盘访问权限…" target:self action:@selector(openPrivacy)];
    _review = [[MPReviewPane alloc] initWithFrame:NSZeroRect];
    _review.request = ^(NSString *mode, NSDictionary *row) { [weakSelf reviewRequest:mode row:row]; };
    for (NSView *v in @[_tabs,_scope,_review,_fda,_privacy]) [_root addSubview:v];
    _indexLbl = SCMakeLabel(SC_Font(11.0, NSFontWeightRegular), SC_W(0.68), NSTextAlignmentLeft, NO);
    _indexLbl.lineBreakMode = NSLineBreakByTruncatingMiddle;
    [_root addSubview:_indexLbl];
    _indexRefreshBtn = [[MPScanPillButton alloc] initWithTitle:@"刷新索引" tint:SC_RGB(0.36, 0.78, 1.0, 1) filled:NO];
    _indexRefreshBtn.toolTip = @"重新读取最近一次扫盘的索引。新的文件变化需要重新扫盘。";
    _indexRefreshBtn.onClick = ^{
        MPDiskScanWindowController *s = weakSelf; if (!s || s->_isExecuting || s->_isScanning) return;
        [s rebuildItemList];
        [s layoutAll:s->_root.bounds.size];
    };
    [_root addSubview:_indexRefreshBtn];
    _treeTasks = [NSMutableSet set];
    _listDocView = [[MPScanOutline alloc] initWithFrame:NSMakeRect(0,0,880,200)];
    _listDocView.autoresizingMask = NSViewWidthSizable;
    _listDocView.fetch = ^(NSString *path, NSInteger offset, NSInteger gen, MPTreeReply reply) {
        [weakSelf fetchTree:path offset:offset generation:gen reply:reply];
    };
    _listDocView.act = ^(NSString *action, NSDictionary *row) { [weakSelf handleOutlineAction:action item:row]; };
    _listDocView.notice = ^(NSString *message) {
        typeof(self) s = weakSelf; if (!s) return;
        if (s->_listDocView.numberOfRows) [s showTransientNotice:message];
        else s->_outlineNotice.stringValue = message;
    };
    _listDocView.state = ^NSDictionary *(NSDictionary *item) {
        typeof(self) s = weakSelf; if (!s) return nil;
        NSString *path = item[@"path"];
        BOOL kept = [s isPathKept:path];
        BOOL targeted = SCIsTargetedCandidate(item);
        BOOL reviewedObs = SCIsReviewedObsoleteTrashable(item);
        BOOL quitReady = targeted && ![item[@"eligible"] isEqual:@YES] && [SCArray(item[@"blocked_apps"]) count] > 0;
        NSString *defaultTag = kept ? @"已保护" :
            (targeted && [item[@"eligible"] isEqual:@YES]) ? @"可移废纸篓" :
            quitReady ? @"退出应用后可清" :
            reviewedObs ? @"已确认废弃" : SCTierLabel(item[@"tier"] ?: @"review");
        NSMutableDictionary *state = [@{@"tag":s->_doneStatuses[path] ?: defaultTag,
                                         @"protected":@(kept || [item[@"tier"] isEqual:@"protected"]),
                                         @"checked":@([s selectedPath:path])} mutableCopy];
        if (s->_resultIsLive && !s->_doneStatuses[path] && !kept) {
            if (s->_selectableByPath[path] == item) state[@"action"]=@"trash";
            else if (quitReady) state[@"action"]=@"quit_trash";
            else if (MPScanAllowsAction(item,@"move_external")) state[@"action"]=@"move_external";
        }
        return state;
    };
    _scrollView.documentView = _listDocView;
    [_root addSubview:_scrollView];
    _outlineNotice = SCMakeLabel(SC_Font(13,NSFontWeightMedium),SC_W(0.68),NSTextAlignmentCenter,YES);
    [_root addSubview:_outlineNotice];
    /* ---- Batch Cleanup Simulator Bar ---- */
    _batchBar = [[MPScanFlippedView alloc] initWithFrame:NSZeroRect];
    [_batchBar setFill:SC_RGB(0.12, 0.34, 0.24, 0.82) edge:SC_RGB(0.24, 0.88, 0.58, 0.52) width:0.9 radius:10.0];
    _batchBar.hidden = YES;
    [_root addSubview:_batchBar];

    _batchInfoLbl = SCMakeLabel(SC_Font(11.5, NSFontWeightSemibold), [NSColor whiteColor], NSTextAlignmentLeft, NO);
    [_batchBar addSubview:_batchInfoLbl];

    _batchTrashBtn = [[MPScanPillButton alloc] initWithTitle:@"批量移入废纸篓" tint:SC_RGB(0.20, 0.84, 0.54, 1) filled:YES];
    _batchTrashBtn.onClick = ^{ [weakSelf executeBatchTrash]; };
    [_batchBar addSubview:_batchTrashBtn];

    _openTrashBtn = [[MPScanPillButton alloc] initWithTitle:@"打开废纸篓" tint:SC_W(0.85) filled:NO];
    _openTrashBtn.onClick = ^{
        NSString *tp = [NSHomeDirectory() stringByAppendingPathComponent:@".Trash"];
        [[NSWorkspace sharedWorkspace] openURL:[NSURL fileURLWithPath:tp isDirectory:YES]];
    };
    [_batchBar addSubview:_openTrashBtn];

    _batchClearBtn = [[MPScanPillButton alloc] initWithTitle:@"取消勾选" tint:SC_W(0.75) filled:NO];
    _batchClearBtn.onClick = ^{
        MPDiskScanWindowController *s = weakSelf; if (!s) return;
        [s clearSelection];
    };
    [_batchBar addSubview:_batchClearBtn];

    /* ---- Advisor answer and pending preferences ---- */
    _qaAnswerBox = [[MPScanFlippedView alloc] initWithFrame:NSZeroRect];
    [_qaAnswerBox setFill:SC_RGB(0.16, 0.12, 0.30, 0.72) edge:SC_RGB(0.60, 0.50, 1.0, 0.40) width:0.8 radius:10.0];
    _qaAnswerBox.hidden = YES;
    [_root addSubview:_qaAnswerBox];

    _qaAnswerScroll = [[NSScrollView alloc] initWithFrame:NSZeroRect];
    _qaAnswerScroll.drawsBackground = NO;
    _qaAnswerScroll.hasVerticalScroller = YES;
    _qaAnswerScroll.autohidesScrollers = YES;
    _qaAnswerScroll.borderType = NSNoBorder;
    _qaAnswerText = [[NSTextView alloc] initWithFrame:NSZeroRect];
    _qaAnswerText.textContainer.widthTracksTextView = YES;
    _qaAnswerText.autoresizingMask = NSViewWidthSizable;
    _qaAnswerText.editable = NO;
    _qaAnswerText.selectable = YES;
    _qaAnswerText.drawsBackground = NO;
    _qaAnswerText.font = SC_Font(11.5, NSFontWeightRegular);
    _qaAnswerText.textColor = SC_W(0.92);
    _qaAnswerText.textContainerInset = NSMakeSize(6, 6);
    _qaAnswerScroll.documentView = _qaAnswerText;
    [_qaAnswerBox addSubview:_qaAnswerScroll];

    _qaCloseBtn = [[MPScanPillButton alloc] initWithTitle:@"收起" tint:SC_W(0.75) filled:NO];
    _qaCloseBtn.onClick = ^{
        MPDiskScanWindowController *s = weakSelf; if (!s) return;
        s->_qaAnswerVisible = NO;
        s->_qaAnswerBox.hidden = YES;
        [s layoutAll:s->_root.bounds.size];
    };
    [_qaAnswerBox addSubview:_qaCloseBtn];

    _memoryBar = [[MPScanFlippedView alloc] initWithFrame:NSZeroRect];
    [_memoryBar setFill:SC_W(0.065) edge:SC_W(0.25) width:0.7 radius:8];
    [_qaAnswerBox addSubview:_memoryBar];
    _memoryChoice = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
    _memoryChoice.controlSize = NSControlSizeSmall;
    _memoryChoice.accessibilityLabel = @"待确认的个人偏好";
    _memoryChoice.target = self;
    _memoryChoice.action = @selector(showMemorySuggestion);
    [_memoryBar addSubview:_memoryChoice];
    _memoryDetail = SCReadingPane(NSMakeSize(300, 50), @"待确认的路径和备注");
    _memoryDetail.drawsBackground = NO;
    [(NSTextView *)_memoryDetail.documentView setDrawsBackground:NO];
    [_memoryBar addSubview:_memoryDetail];
    _rememberBtn = [[MPScanPillButton alloc] initWithTitle:@"记住这条偏好" tint:SC_RGB(0.70, 0.84, 1, 1) filled:NO];
    _rememberBtn.toolTip = @"仅保存当前所选偏好，不会删除或搬移文件";
    _rememberBtn.onClick = ^{ [weakSelf confirmMemorySuggestion]; };
    [_memoryBar addSubview:_rememberBtn];
    [self setMemorySuggestions:nil];

    /* ---- Bottom Q&A Input Bar ---- */
    _qaBar = [[MPScanFlippedView alloc] initWithFrame:NSZeroRect];
    [_qaBar setFill:SC_W(0.065) edge:SC_W(0.12) width:0.7 radius:10.0];
    [_root addSubview:_qaBar];

    NSMutableArray *chips = [NSMutableArray array];
    for (NSUInteger i = 0; i < 3; ++i) {
        MPScanPillButton *chip = [[MPScanPillButton alloc] initWithTitle:@"" tint:SC_RGB(0.74, 0.85, 1, 1) filled:NO];
        chip.onClick = ^{ [weakSelf askShortcutAtIndex:i]; };
        [chips addObject:chip];
        [_qaBar addSubview:chip];
    }
    _qaChips = [chips copy];
    [self updateQuestions];

    _qaInput = [[NSTextField alloc] initWithFrame:NSZeroRect];
    _qaInput.bezeled = NO;
    _qaInput.drawsBackground = NO;
    _qaInput.focusRingType = NSFocusRingTypeNone;
    _qaInput.font = SC_Font(12.0, NSFontWeightRegular);
    _qaInput.textColor = [NSColor whiteColor];
    _qaInput.placeholderString = @"查询项目保护原因、占用或可核对项（回车发送）";
    _qaInput.accessibilityLabel = @"向 AI 顾问提问，回车发送";
    _qaInput.delegate = self;
    [_qaBar addSubview:_qaInput];

    _qaSendBtn = [[MPScanPillButton alloc] initWithTitle:@"问 AI" tint:SC_RGB(0.62, 0.52, 1.0, 1) filled:YES];
    _qaSendBtn.onClick = ^{ [weakSelf submitFollowUpQuestion]; };
    [_qaBar addSubview:_qaSendBtn];

    [self applyAppearance];
    [self layoutAll:frame.size];
    [_window recalculateKeyViewLoop];
}

#pragma mark - Layout

- (void)layoutAll:(NSSize)sz {
    const CGFloat pad = 16.0;
    const CGFloat innerW = MAX(480.0, sz.width - 2 * pad);
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    _bgTint.frame = CGRectMake(0, 0, sz.width, sz.height);
    _aura.frame = CGRectMake(0, 0, sz.width, sz.height);
    [CATransaction commit];

    /* Header */
    CGFloat y = 30.0;
    CGFloat rx = sz.width - pad;

    rx -= 62.0; _exportBtn.frame = NSMakeRect(rx, y + 3, 62, 24); rx -= 8.0;
    rx -= 76.0; _scanBtn.frame = NSMakeRect(rx, y + 3, 76, 24); rx -= 8.0;
    rx -= 72.0; _contextBtn.frame = NSMakeRect(rx, y + 3, 72, 24); rx -= 8.0;
    rx -= 176.0; _modelPopup.frame = NSMakeRect(rx, y + 4, 176, 22); rx -= 8.0;
    rx -= 118.0; _volumePopup.frame = NSMakeRect(rx, y + 4, 118, 22);

    CGFloat leftW = MAX(0, rx - pad - 10.0);
    _titleLbl.frame = NSMakeRect(pad, y - 2, leftW, 20);
    _subLbl.frame = NSMakeRect(pad, y + 18, leftW, 14);
    y += 37.0;

    /* Progress / status bar */
    if (!_statusBar.hidden) {
        _statusBar.frame = NSMakeRect(pad, y, innerW, 26);
        CGFloat sx = 10.0;
        if (!_backToRootBtn.hidden) { _backToRootBtn.frame = NSMakeRect(sx, 2, 82, 22); sx += 90.0; }
        if (!_progressBar.hidden) { _progressBar.frame = NSMakeRect(sx, 6, 150, 14); sx += 160.0; }
        _statusLbl.frame = NSMakeRect(sx, 5, MAX(80, innerW - sx - 10), 16);
        y += 32.0;
    }

    _tabs.frame = NSMakeRect(pad,y,MIN(innerW-192,548),30);
    _scope.frame = NSMakeRect(sz.width-pad-186,y,186,30);
    y += 38;
    NSInteger tab = _tabs.selectedSegment;
    BOOL outline = tab == 0, qa = tab == 3, analysis = tab == 2;
    BOOL summary = outline && _scope.selectedSegment == 0;
    BOOL index = outline && !summary;
    _scope.hidden = !outline;
    _indexLbl.hidden = _indexRefreshBtn.hidden = !index;
    _scrollView.hidden = !outline;
    _review.hidden = !(analysis || tab == 1);
    _qaBar.hidden = _fda.hidden = _privacy.hidden = !qa;
    _ledgerBar.hidden = !outline;
    _summaryBox.hidden = !summary;
    _batchBar.hidden = !summary || _selectionCount == 0;
    _rxBox.hidden = !analysis || !_rxBox.subviews.count;
    _traceBox.hidden = !(qa || (_isScanning && outline)) || !_traceLines.count;
    /* Reserve the list and a collapsed trace first. Long profiles scroll inside
     * their card, even with a status message and a batch selection at 600 pt. */
    CGFloat bottom = sz.height - pad - (_batchBar.hidden ? 0 : 46);
    CGFloat textW = innerW - 24 - (_summaryScroll.scrollerStyle == NSScrollerStyleLegacy ? 16 : 0);
    CGFloat fullH = !summary ? 0 : MAX(15,ceil([_summaryLbl.cell cellSizeForBounds:NSMakeRect(0,0,textW,CGFLOAT_MAX)].height));
    CGFloat limit = bottom - y - 110 - 70 - 100 - (_traceBox.hidden ? 0 : 34);
    CGFloat textH = MIN(fullH, MAX(15, MIN(112, limit)));
    CGFloat room = bottom - y - 110 - (outline ? 70 : 0) - (summary ? 100+textH : 0);
    if (outline) {
        _ledgerBar.frame = NSMakeRect(pad,y,innerW,63);
        y += 70;
    }
    if (!_traceBox.hidden) {
        _traceToggleBtn.frame=NSMakeRect(innerW-72,4,64,19);
        _traceHeaderLbl.frame=NSMakeRect(11,6,innerW-92,15);
        CGFloat h = _traceExpanded ? MIN(105,SCMeasureTextHeight(_traceBodyLbl.stringValue,_traceBodyLbl.font,innerW-22)) : 0;
        h = MIN(h,room-40);
        if (h < 14) h = 0;
        _traceBodyLbl.hidden = !h;
        _traceBodyLbl.frame=NSMakeRect(11,26,innerW-22,h);
        _traceBox.frame=NSMakeRect(pad,y,innerW,h ? h+33 : 27);
        y += NSHeight(_traceBox.frame)+7;
    }
    // Measure prescriptions before laying out the content below them.
    if (!_rxBox.hidden) {
        CGFloat height = NSHeight(_rxBox.frame);
        _rxBox.frame = NSMakeRect(pad,y,innerW,height);
        y += height+8;
    }
    NSArray *cards = @[_cardAll,_cardSafe,_cardReview,_cardProtected];
    CGFloat w = floor((innerW-24)/4);
    for (NSUInteger i=0;i<cards.count;i++) {
        NSView *card = cards[i];
        card.hidden = !summary;
        if (summary) card.frame=NSMakeRect(pad+i*(w+8),y,w,49);
    }
    if (summary) {
        y+=57;
        _summaryBox.frame=NSMakeRect(pad,y,innerW,35+textH);
        _selectAllSafeBtn.frame=NSMakeRect(innerW-125,6,114,20);
        _headlineLbl.frame=NSMakeRect(12,8,innerW-150,17);
        _summaryScroll.frame=NSMakeRect(12,28,innerW-24,textH);
        _summaryLbl.frame=NSMakeRect(0,0,textW,fullH);
        y+=43+textH;
    }
    if (index) {
        _indexLbl.frame=NSMakeRect(pad+2,y+4,innerW-96,16);
        _indexRefreshBtn.frame=NSMakeRect(sz.width-pad-82,y,82,24);
        y+=30;
    }
    if (!_batchBar.hidden) {
        _batchBar.frame=NSMakeRect(pad,sz.height-pad-38,innerW,38);
        _batchClearBtn.frame=NSMakeRect(innerW-78,7,68,24);
        _openTrashBtn.frame=NSMakeRect(innerW-162,7,78,24);
        _batchTrashBtn.frame=NSMakeRect(innerW-272,7,104,24);
        _batchInfoLbl.frame=NSMakeRect(12,10,innerW-294,18);
    }
    _scrollView.frame=NSMakeRect(pad,y,innerW,MAX(0,bottom-y));
    if (outline) [_listDocView sizeLastColumnToFit];
    _outlineNotice.frame = NSMakeRect(pad,y+24,innerW,36);
    _outlineNotice.hidden = !outline || _listDocView.numberOfRows > 0;
    _review.frame=NSMakeRect(pad,y,innerW,MAX(100,bottom-y));
    _qaAnswerBox.hidden = !qa || !_qaAnswerVisible;
    if (qa) {
        _fda.frame=NSMakeRect(pad,y+5,innerW-195,20);
        _privacy.frame=NSMakeRect(sz.width-pad-185,y,185,28);
        y+=36;
        _qaBar.frame=NSMakeRect(pad,bottom-66,innerW,66);
        CGFloat chipW = floor((innerW - 32) / 3);
        for (NSUInteger i = 0; i < _qaChips.count; ++i)
            _qaChips[i].frame = NSMakeRect(8 + i * (chipW + 8), 6, chipW, 23);
        _qaSendBtn.frame=NSMakeRect(innerW-86,36,78,24);
        _qaInput.frame=NSMakeRect(12,38,innerW-108,20);
        CGFloat h=MAX(70,bottom-76-y);
        _qaAnswerBox.frame=NSMakeRect(pad,y,innerW,h);
        _qaCloseBtn.frame=NSMakeRect(innerW-54,7,46,20);
        CGFloat barH = _memoryBar.hidden ? 0 : 70;
        if (barH) {
            CGFloat barW = innerW - 16;
            _memoryBar.frame = NSMakeRect(8,h-barH,barW,62);
            _memoryChoice.frame = NSMakeRect(6,19,162,24);
            _memoryDetail.frame = NSMakeRect(174,4,barW-288,54);
            _rememberBtn.frame = NSMakeRect(barW-108,18,100,26);
        }
        _qaAnswerScroll.frame=NSMakeRect(6,6,innerW-66,h-12-barH);
        CGFloat width = MAX(80,_qaAnswerScroll.contentSize.width);
        [_qaAnswerText setFrameSize:NSMakeSize(width, MAX(_qaAnswerScroll.contentSize.height,NSHeight(_qaAnswerText.frame)))];
        [_qaAnswerText sizeToFit];
    }
}

#pragma mark - Workspace tabs

- (BOOL)isPathKept:(nullable NSString *)path {
    if (![path isKindOfClass:NSString.class] || !path.length || !_keptPaths.count) return NO;
    if ([_keptPaths containsObject:path]) return YES;
    for (NSString *kept in _keptPaths) {
        if (!kept.length) continue;
        if ([kept isEqualToString:@"/"]) return YES;
        NSString *prefix = [kept hasSuffix:@"/"] ? kept : [kept stringByAppendingString:@"/"];
        if ([path hasPrefix:prefix]) return YES;
    }
    return NO;
}

- (void)refreshFDAStatus {
    int fd = open("/Library/Application Support/com.apple.TCC/TCC.db", O_RDONLY | O_NOFOLLOW | O_CLOEXEC);
    BOOL granted = NO;
    if (fd >= 0) {
        close(fd);
        granted = YES;
    }
    _fdaGranted = granted;
    _fda.stringValue = granted
        ? @"完全磁盘访问权限 · 已授权"
        : @"完全磁盘访问权限 · 未授权（系统设置授权后需重启 MacPulse 生效）";
    _fda.toolTip = _fda.stringValue;
}

- (void)handleApplicationDidBecomeActive:(NSNotification *)note {
    (void)note;
    [self refreshFDAStatus];
}

- (void)handleVolumeListChanged:(NSNotification *)note {
    (void)note;
    _volumesStale = YES;
    [self syncVolumes];
}

/* The running scan or operation refers to the chosen entry, so the list waits until it is over. */
- (void)syncVolumes {
    if (!_volumesStale || _isExecuting || _isScanning) return;
    _volumesStale = NO;
    NSString *active = [self selectedVolumePath];
    [self populateVolumesSelecting:active];
    if (!_volumePaths.count || [_volumePaths containsObject:active]) return;
    /* What has just been reported about the disk that is gone stays readable. */
    NSString *said = _statusBar.hidden ? @"" : _statusLbl.stringValue;
    [self volumeChanged:nil];
    if (!said.length) { [self showTransientNotice:@"所选磁盘已移除，已切换到本机磁盘"]; return; }
    _statusBar.hidden = NO;
    _progressBar.hidden = _backToRootBtn.hidden = YES;
    _statusLbl.stringValue = [said stringByAppendingString:@"  ·  所选磁盘已移除"];
    [self layoutAll:_root.bounds.size];
}

/* After the caller has reported its own outcome. A retry that starts at once keeps the list waiting. */
- (void)syncVolumesSoon {
    if (!_volumesStale) return;
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_main_queue(), ^{ [weakSelf syncVolumes]; });
}

- (void)windowDidBecomeKey:(NSNotification *)notification {
    (void)notification;
    [self refreshFDAStatus];
}

/* Any other listing, page or scan means the user has moved on. */
- (void)dropResume { _resumeReview = nil; _resumeTask = nil; }

- (void)changeTab {
    NSInteger i = _tabs.selectedSegment;
    [self dropResume];
    MPCancelJSONTask(_reviewTask);
    _reviewTask = nil;
    if (i == 1 || i == 2) [_review showApplications:i==1];
    if (i == 3) {
        [self refreshFDAStatus];
        [self introduceQuestions];
    }
    [self layoutAll:_root.bounds.size];
}

- (void)introduceQuestions {
    _qaAnswerVisible = YES;
    if (_qaAnswerText.string.length) return;
    _qaAnswerText.string = @"完成扫盘并选择在线模型后，可追问文件用途、占用和变化。\n\n点选下方问题即可发送。调研权限和个人记忆可在顶部「调研」中管理。";
}

- (void)changeScope {
    [self rebuildItemList];
    [self layoutAll:_root.bounds.size];
}

- (void)openPrivacy {
    NSURL *modern = [NSURL URLWithString:@"x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_AllFiles"];
    NSURL *legacy = [NSURL URLWithString:@"x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles"];
    BOOL opened = (modern && [self openSettingsURL:modern]) || (legacy && [self openSettingsURL:legacy]);
    if (!opened) {
        [self showTransientNotice:@"无法直接打开隐私与安全性设置，请手动前往系统设置 → 隐私与安全性 → 完全磁盘访问权限"];
    }
}

- (void)fetchTree:(NSString *)path offset:(NSInteger)offset generation:(NSInteger)gen reply:(MPTreeReply)reply {
    NSString *py = self.resolvePythonPath;
    NSString *script = [self resolveScriptNamed:@"cockpit.py"];
    if (!py || !script) { reply(nil,@"找不到本机查询模块"); return; }
    NSTask *task = [NSTask new];
    task.executableURL = [NSURL fileURLWithPath:py];
    task.arguments = @[script,@"tree",@"--root",self.selectedVolumePath,@"--path",path,
                       @"--generation",@(gen).stringValue,@"--offset",@(offset).stringValue];
    [_treeTasks addObject:task];
    __weak typeof(self) weakSelf = self;
    MPLaunchJSONTask(task,nil,nil,^(NSDictionary *result, NSString *problem) {
        typeof(self) s = weakSelf;
        if (!s || ![s->_treeTasks containsObject:task]) return;
        [s->_treeTasks removeObject:task];
        reply(result,problem);
        if (s->_listDocView.numberOfRows) s->_outlineNotice.hidden = YES;
    });
}

- (void)reviewRequest:(NSString *)mode row:(NSDictionary *)row {
    [self dropResume];
    if (_isExecuting) return;
    if ([mode isEqual:@"review"]) {
        if (_isScanning) { [self showTransientNotice:@"请先等待本次扫描结束"]; return; }
        if ([_review.mode isEqual:@"move"]) { [self confirmAndOffloadItem:row[@"item"]]; return; }
        if ([_review.mode isEqual:@"apps"]) {
            if ([row[@"system"] boolValue] || [row[@"managed"] boolValue]) return;
            mode = @"plan";
        } else {
            if ([row[@"eligible"] isEqual:@YES]) [self confirmReview:row plan:nil];
            else if ([MPReviewPane quittableHosts:row mode:_review.mode].count) [self freeReviewRow:row];
            return;
        }
    }
    MPCancelJSONTask(_reviewTask);
    _reviewTask = nil;
    if ([mode isEqual:@"move"]) {
        NSMutableArray *rows = [NSMutableArray array];
        for (NSDictionary *top in _currentResult[@"items"]) {
            if (!_resultIsLive) break;
            for (NSDictionary *it in [@[top] arrayByAddingObjectsFromArray:top[@"sub_items"] ?: @[]]) {
                if (!MPScanAllowsAction(it,@"move_external") || _doneStatuses[it[@"path"]]) continue;
                [rows addObject:@{@"title": [it[@"path"] lastPathComponent], @"item":it,
                    @"detail":[NSString stringWithFormat:@"%@\n%@\n%@",it[@"path"],it[@"size_human"] ?: @"",it[@"why_safe_or_not"] ?: @""]}];
            }
        }
        [_review presentRows:rows];
        return;
    }
    BOOL planning = [mode isEqual:@"plan"];
    NSString *py = self.resolvePythonPath;
    NSString *script = [self resolveScriptNamed:planning ? @"app_uninstaller.py" : @"cockpit.py"];
    if (!script || !py) { [_review presentDetail:@"找不到应用包内的审阅模块"]; return; }
    if (planning) [_review presentDetail:@"正在重建图谱，检查进程和软链依赖…"];
    NSTask *task = [NSTask new];
    task.executableURL = [NSURL fileURLWithPath:py];
    NSMutableArray *args = [@[script,mode] mutableCopy];
    if (planning) [args addObject:row[@"path"]];
    else {
        [args addObjectsFromArray:@[@"--root",self.selectedVolumePath]];
        if (row[@"path"]) [args addObjectsFromArray:@[@"--path",row[@"path"]]];
    }
    task.arguments = args;
    _reviewTask = task;
    __weak typeof(self) weakSelf = self;
    MPLaunchJSONTask(task,nil,nil,^(NSDictionary *result,NSString *problem) {
        typeof(self) s = weakSelf;
        if (!s || s->_reviewTask != task) return;
        s->_reviewTask = nil;
        NSDictionary *resume = s->_resumeTask == task ? s->_resumeReview : nil;
        [s dropResume];
        if (row && row != s->_review.current) return;
        if (problem) { [s->_review presentDetail:SCReviewProblem(problem)]; return; }
        if (planning) {
            NSDictionary *g = result[@"graph"];
            NSMutableArray *blockers = [NSMutableArray array];
            for (NSString *code in [result[@"blockers"] isKindOfClass:NSArray.class] ? result[@"blockers"] : @[])
                [blockers addObject:[@"🔒 " stringByAppendingString:SCReviewProblem(code) ?: @""]];
            NSString *details = [NSString stringWithFormat:@"%@\n\n活跃进程 %@    软链 %lu    同厂其他应用 %@\n%@\n%@\n%@",
                row[@"detail"],g[@"active_pids"],(unsigned long)[g[@"symlinks"] count],g[@"team_refcount"],
                [g[@"btm_available"] boolValue] ? @"已检查系统登录项" : @"登录项不可用，请检查完全磁盘访问权限或单独核查系统设置",
                [g[@"root_components"] componentsJoinedByString:@"\n"], [blockers componentsJoinedByString:@"\n"]];
            [s->_review presentDetail:details];
            if ([result[@"can_uninstall"] isEqual:@YES] && [result[@"review_token"] isKindOfClass:NSString.class])
                [s confirmReview:row plan:result];
        } else if (result[@"detail"]) {
            NSString *usage = [row[@"usage_note"] isKindOfClass:NSString.class] ? row[@"usage_note"] : nil;
            [s->_review presentDetail:usage ? [NSString stringWithFormat:@"%@\n\n%@",usage,result[@"detail"]] : result[@"detail"]];
        }
        else {
            [s->_review presentRows:result[@"rows"] ?: @[]];
            [s->_review presentNotice:result[@"notice"]];
            /* Only now are its size, age and identity known. The usual confirmation follows. */
            if ([resume[@"kind"] isEqual:mode] && [s->_review selectPath:resume[@"path"]] &&
                [s->_review.current[@"eligible"] isEqual:@YES]) [s confirmReview:s->_review.current plan:nil];
        }
    });
}

/* Only kind, path and identity are passed on. The executor derives the rule
   and checks every condition again, so a stale or altered row gains nothing. */
+ (nullable NSArray<NSString *> *)targetedArgumentsForRow:(NSDictionary *)row mode:(NSString *)mode {
    NSString *kind = [row[@"kind"] isKindOfClass:NSString.class] ? row[@"kind"] : @"";
    BOOL modeMatches = ([MPReviewPane isTargetedMode:mode] && [kind isEqual:mode]) ||
                       ([mode isEqual:@"plans"] && [MPReviewPane isTargetedMode:kind] && [row[@"plan_id"] isKindOfClass:NSString.class]);
    if (!modeMatches || ![row[@"eligible"] isEqual:@YES] ||
        ![row[@"can_trash"] isEqual:@YES] || ![row[@"path"] isKindOfClass:NSString.class] ||
        ![row[@"path"] isAbsolutePath] || ![row[@"identity"] isKindOfClass:NSDictionary.class]) return nil;
    NSData *data = [NSJSONSerialization dataWithJSONObject:row[@"identity"] options:0 error:NULL];
    NSString *identity = data ? [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] : nil;
    return identity ? @[@"trash-targeted",@"--kind",kind,@"--source",row[@"path"],@"--identity",identity] : nil;
}

- (void)confirmReview:(NSDictionary *)row plan:(NSDictionary *)plan {
    BOOL targeted = [MPReviewPane isTargetedMode:_review.mode] ||
                    ([_review.mode isEqual:@"plans"] && [MPReviewPane isTargetedMode:row[@"kind"]] && [row[@"plan_id"] isKindOfClass:NSString.class]);
    BOOL app = !targeted && ![_review.mode isEqual:@"offloads"];
    NSString *py = self.resolvePythonPath;
    NSString *script = [self resolveScriptNamed:app ? @"app_uninstaller.py" : @"safe_executor.py"];
    if (!py || !script || _isScanning || _isExecuting || _window.attachedSheet) return;
    NSArray *args;
    if (plan) args = @[script,@"uninstall",row[@"path"],@"--review-token",plan[@"review_token"],@"--confirm"];
    else if (targeted) {
        NSArray *tail = [self.class targetedArgumentsForRow:row mode:_review.mode];
        if (!tail) return;
        args = [@[script] arrayByAddingObjectsFromArray:tail];
    } else if (app) args = @[script,@"restore",row[@"txn"],@"--confirm"];
    else args = @[script,@"restore",@"--id",row[@"txn"]];
    NSAlert *alert=[NSAlert new];
    alert.messageText = plan ? @"将整个应用移入废纸篓？" : (app ? @"从废纸篓还原应用？" : @"核验归档并回迁到原路径？");
    alert.informativeText = plan ? [NSString stringWithFormat:@"%@\n只移动此应用。厂商资料与登录项留在原位，系统组件只提供脚本预览。%@",
        row[@"path"], [plan[@"graph"][@"btm_available"] boolValue] ? @"" : @"登录项读取不可用，请先核查。"] :
        [NSString stringWithFormat:@"%@\n若原路径已占用，操作将中止。",row[@"title"]];
    if (targeted) {
        NSString *warning = [row[@"warning"] isKindOfClass:NSString.class] ? row[@"warning"] : @"";
        alert.messageText = @"将此项移入废纸篓？";
        alert.informativeText = [NSString stringWithFormat:@"%@%@%@\n\n执行前会重新核对进程、文件句柄与修改时间，任一不符即中止。清空废纸篓后才会释放空间。",
            row[@"path"], warning.length ? @"\n\n⚠️ " : @"", warning];
    }
    [alert addButtonWithTitle:@"取消"];
    [alert addButtonWithTitle:plan || targeted ? @"移入废纸篓" : @"确认还原"];
    __weak typeof(self) weakSelf = self;
    NSUInteger ticket = _viewGeneration;
    [alert beginSheetModalForWindow:_window completionHandler:^(NSModalResponse resp) {
        typeof(self) s = weakSelf;
        if (!s || resp != NSAlertSecondButtonReturn || row != s->_review.current ||
            ticket != s->_viewGeneration || s->_isExecuting || s->_isScanning) return;
        [s->_quitAsked removeAllObjects];
        [s runReview:args interpreter:py targeted:targeted ? row : nil plan:plan];
    }];
}

- (void)runReview:(NSArray *)args interpreter:(NSString *)py targeted:(nullable NSDictionary *)row plan:(nullable NSDictionary *)plan {
    [self setExecuting:YES];
    [_review presentDetail:@"正在复核身份并处理，请稍候…"];
    NSTask *task = [NSTask new];
    task.executableURL = [NSURL fileURLWithPath:py];
    task.arguments = args;
    _execTask = task;
    __weak typeof(self) weakSelf = self;
    MPLaunchJSONTask(task,nil,nil,^(NSDictionary *result,NSString *problem) {
        typeof(self) c = weakSelf;
        if (!c || c->_execTask != task) return;
        c->_execTask = nil;
        if (problem || ![result[@"ok"] isEqual:@YES]) {
            void (^stop)(NSString *) = ^(NSString *hint) {
                [weakSelf setExecuting:NO];
                typeof(self) d = weakSelf;
                [d restStatusBar];
                if (d) [d->_review presentDetail:SCReviewProblem(problem) ?: @"未通过本地复核"];
                if (hint) [d showQuitHint:hint];
            };
            if (row) [c offerQuitForPath:row[@"path"] kind:row[@"kind"] otherwise:stop
                                   retry:^{ [weakSelf runReview:args interpreter:py targeted:row plan:plan]; }];
            else stop(nil);
            return;
        }
        [c setExecuting:NO];
        [c showTransientNotice:row ? result[@"warning"] ?: result[@"message"] ?: @"已移入废纸篓" : plan ? @"已移入废纸篓。可在卸载台账还原应用并预览系统组件脚本。" : @"已还原到原路径"];
        if (plan) [c->_review refresh];         /* also clears the row that is gone */
        else [c->_review reload];
    });
}

#pragma mark - Actions: Quit the application that holds an item

- (MPGracefulQuit *)makeQuitter { return [[MPGracefulQuit alloc] initWithHost:nil]; }

static NSString *SCAppNames(NSArray<NSString *> *bundles) {
    NSMutableArray *names = [NSMutableArray array];
    for (NSString *bundle in bundles) {
        NSString *name = [NSFileManager.defaultManager displayNameAtPath:bundle];
        [names addObject:[name.pathExtension isEqual:@"app"] ? name.stringByDeletingPathExtension : name];
    }
    return [names componentsJoinedByString:@"、"];
}

/* Shows nothing but the choice. Skipping is the default button. */
- (void)askToQuit:(NSArray<NSString *> *)bundles path:(NSString *)path reply:(void (^)(BOOL quit))reply {
    if (_window.attachedSheet) { reply(NO); return; }
    NSAlert *alert = [NSAlert new];
    alert.messageText = [NSString stringWithFormat:@"「%@」正在使用此项", SCAppNames(bundles)];
    alert.informativeText = [NSString stringWithFormat:@"%@\n\n可以请求它正常退出，等同于按 ⌘Q。有未保存的内容时，由应用自己询问是否保存。最多等待 10 秒，确认应用及其辅助进程全部退出、文件不再被占用后才会继续，否则中止。\n\nMacPulse 不会强制结束任何应用。", path];
    [alert addButtonWithTitle:@"跳过"];
    [alert addButtonWithTitle:@"优雅退出并继续"];
    [alert beginSheetModalForWindow:_window completionHandler:^(NSModalResponse resp) {
        reply(resp == NSAlertSecondButtonReturn);
    }];
}

- (void)showQuitHint:(NSString *)hint {
    if (_window.attachedSheet) {
        [self showTransientNotice:hint];
        return;
    }
    NSAlert *alert = [NSAlert new];
    alert.messageText = @"未能处理，原件保留在原处";
    alert.informativeText = hint;
    [alert addButtonWithTitle:@"好"];
    [alert beginSheetModalForWindow:_window completionHandler:nil];
}

- (void)queryBlockers:(NSString *)path kind:(nullable NSString *)kind reply:(void (^)(NSDictionary *report))reply {
    NSString *py = [self resolvePythonPath], *script = [self resolveScriptNamed:@"safe_executor.py"];
    if (!py || !script) { reply(nil); return; }
    MPCancelJSONTask(_blockersTask);
    _blockersTask = nil;
    NSTask *task = [NSTask new];
    task.executableURL = [NSURL fileURLWithPath:py];
    NSMutableArray *args = [@[script,@"blockers",@"--source",path] mutableCopy];
    if (kind) [args addObjectsFromArray:@[@"--kind",kind]];
    task.arguments = args;
    _blockersTask = task;
    __weak typeof(self) weakSelf = self;
    MPLaunchJSONTask(task,nil,nil,^(NSDictionary *report,NSString *problem) {
        typeof(self) s = weakSelf;
        if (!s || s->_blockersTask != task) return;
        s->_blockersTask = nil;
        BOOL sound = !problem && [report[@"ok"] isEqual:@YES] && [report[@"source"] isEqual:path] &&
            [report[@"apps"] isKindOfClass:NSArray.class] && [report[@"others"] isKindOfClass:NSArray.class];
        reply(sound ? report : nil);
    });
}

/* Called while an operation is under way, after its check refused the item. Exactly one of the
 * two blocks runs. retry repeats the whole operation with every check it has, and otherwise
 * receives a hint when somebody does hold the item. An item is offered once per operation. */
- (void)offerQuitForPath:(NSString *)path kind:(nullable NSString *)kind
               otherwise:(void (^)(NSString *hint))otherwise retry:(void (^)(void))retry {
    if (!path || [_quitAsked containsObject:path]) { otherwise(nil); return; }
    [_quitAsked addObject:path];
    __weak typeof(self) weakSelf = self;
    [self queryBlockers:path kind:kind reply:^(NSDictionary *report) {
        typeof(self) s = weakSelf;
        NSArray<NSString *> *apps = report[@"apps"], *others = report[@"others"];
        if (!s || !(apps.count + others.count)) { otherwise(nil); return; }
        NSMutableArray *names = [others mutableCopy];
        if (apps.count) [names insertObject:SCAppNames(apps) atIndex:0];
        NSString *hint = [NSString stringWithFormat:@"%@\n正被 %@ 使用。请手动保存后退出该应用再试。", path,
                          [names componentsJoinedByString:@"、"]];
        MPGracefulQuit *quitter = [s makeQuitter];
        if (others.count || ![report[@"complete"] isEqual:@YES] || ![quitter canQuit:apps]) { otherwise(hint); return; }
        for (NSString *app in apps) if ([s->_quitAsked containsObject:app]) { otherwise(nil); return; }
        [s askToQuit:apps path:path reply:^(BOOL quit) {
            if (!quit) {
                [s->_quitAsked addObjectsFromArray:apps];
                otherwise(nil);
                return;
            }
            s->_quitter = quitter;
            NSString *said = s->_statusLbl.stringValue;
            s->_statusBar.hidden = NO;
            s->_progressBar.hidden = YES;
            [s layoutAll:s->_root.bounds.size];
            [quitter quit:apps verify:^(void (^idle)(BOOL)) {
                [weakSelf queryBlockers:path kind:kind reply:^(NSDictionary *now) {
                    idle([now[@"complete"] isEqual:@YES] && ![now[@"apps"] count] && ![now[@"others"] count]);
                }];
            } progress:^(NSTimeInterval left) {
                typeof(self) c = weakSelf;
                if (c) c->_statusLbl.stringValue = [NSString stringWithFormat:@"正在等待「%@」保存并退出，还剩 %.0f 秒…",
                                                    SCAppNames(apps), ceil(left)];
            } done:^(MPQuitResult result) {
                typeof(self) c = weakSelf;
                if (!c) return;
                MPCancelJSONTask(c->_blockersTask);
                c->_blockersTask = nil;
                c->_quitter = nil;
                c->_statusLbl.stringValue = said;       /* no countdown is left standing */
                if (result == MPQuitReady) { retry(); return; }
                [c->_quitAsked addObjectsFromArray:apps];
                otherwise(hint);
            }];
        }];
    }];
}

/* A listed row that only its running host keeps from being cleaned. */
- (void)freeReviewRow:(NSDictionary *)row {
    NSString *path = row[@"path"];
    [_quitAsked removeAllObjects];
    [self setExecuting:YES];
    __weak typeof(self) weakSelf = self;
    void (^again)(void) = ^{
        typeof(self) s = weakSelf;
        if (!s) return;
        [s setExecuting:NO];
        [s restStatusBar];
        [s->_review reload];
        if (!s->_reviewTask) return;
        s->_resumeReview = row;
        s->_resumeTask = s->_reviewTask;
    };
    [self offerQuitForPath:path kind:row[@"kind"] otherwise:^(NSString *hint) {
        typeof(self) s = weakSelf;
        if (!s) return;
        /* No hint and no application declined: whatever held it has gone by itself. */
        if (!hint && s->_quitAsked.count == 1) { again(); return; }
        [s setExecuting:NO];
        [s restStatusBar];
        if (hint) [s showQuitHint:hint];
    } retry:again];
}

#pragma mark - Volumes & Script Resolution

- (void)populateVolumesSelecting:(nullable NSString *)preferredPath {
    [_volumePopup removeAllItems];
    _volumePaths = [NSMutableArray array];
    [_volumePopup addItemWithTitle:@"Macintosh HD"];
    [_volumePaths addObject:@"/"];

    /* Non-blocking kernel mount table snapshot: avoids sleeping-NAS stalls and
     * keeps SMB/network mounts out of the local volume scanner selector. */
    int count = getfsstat(NULL, 0, MNT_NOWAIT);
    if (count > 0 && count < 4096) {
        size_t cap = (size_t)count + 8;
        struct statfs *mounts = calloc(cap, sizeof(struct statfs));
        if (mounts) {
            int n = getfsstat(mounts, (int)(cap * sizeof(struct statfs)), MNT_NOWAIT);
            for (int i = 0; i < n; i++) {
                const struct statfs *m = &mounts[i];
                if (!(m->f_flags & MNT_LOCAL)) continue;
                if (m->f_flags & MNT_DONTBROWSE) continue;
                NSString *p = [NSString stringWithUTF8String:m->f_mntonname];
                if (!p.length || [p isEqualToString:@"/"] || [p hasPrefix:@"/System/Volumes"]) continue;
                if ([_volumePaths containsObject:p]) continue;
                NSString *name = p.lastPathComponent;
                if (!name.length) name = p;
                if ([_volumePopup itemWithTitle:name]) name = [NSString stringWithFormat:@"%@ (%@)", name, p];
                [_volumePopup addItemWithTitle:name];
                [_volumePaths addObject:p];
            }
            free(mounts);
        }
    }
    NSInteger selIdx = 0;
    if (preferredPath.length) {
        NSUInteger idx = [_volumePaths indexOfObject:preferredPath];
        if (idx != NSNotFound) selIdx = (NSInteger)idx;
    }
    [_volumePopup selectItemAtIndex:selIdx];
}

- (nullable NSString *)resolvePythonPath {
    return MPResolvePythonPath();
}

- (nullable NSString *)resolveScriptNamed:(NSString *)filename {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *resDir = [[NSBundle mainBundle] resourcePath];
    if (resDir.length) {
        NSString *p1 = [[resDir stringByAppendingPathComponent:@"scanner"] stringByAppendingPathComponent:filename];
        if ([fm fileExistsAtPath:p1]) return p1;
        NSString *p2 = [resDir stringByAppendingPathComponent:filename];
        if ([fm fileExistsAtPath:p2]) return p2;
    }
    // Only use bundled scripts. Never execute a working-directory fallback.
    return nil;
}

- (NSString *)selectedVolumePath {
    NSInteger idx = _volumePopup.indexOfSelectedItem;
    if (idx >= 0 && (NSUInteger)idx < _volumePaths.count) return _volumePaths[(NSUInteger)idx];
    return @"/";
}

- (NSString *)selectedModelId {
    NSInteger idx = _modelPopup.indexOfSelectedItem;
    if (idx >= 0 && (NSUInteger)idx < _modelIds.count) return _modelIds[(NSUInteger)idx];
    return MP_DISK_SCAN_MODEL_DEFAULT;
}

- (NSUserDefaults *)modelDefaults { return NSUserDefaults.standardUserDefaults; }

- (void)modelChanged:(id)sender {
    (void)sender;
    [self.modelDefaults setObject:[self selectedModelId] forKey:MP_DISK_SCAN_MODEL_KEY];
}

/* An unknown or missing model must never opt a user into an online scan. */
- (void)restoreModel {
    NSString *saved = [self.modelDefaults stringForKey:MP_DISK_SCAN_MODEL_KEY];
    NSUInteger i = saved ? [_modelIds indexOfObject:saved] : NSNotFound;
    if (i == NSNotFound) i = [_modelIds indexOfObject:MP_DISK_SCAN_MODEL_DEFAULT];
    [_modelPopup selectItemAtIndex:(NSInteger)i];
}

#pragma mark - Public API

- (void)showAndFocusWithVolume:(nullable NSString *)volumePath {
    if (!_isScanning && !_isExecuting) {
        NSString *active = [self selectedVolumePath];
        BOOL genericRequest = (!volumePath.length || [volumePath isEqualToString:@"/"]);
        if (_currentResult && genericRequest) {
            /* Preserve the user's active volume and results while that volume stays mounted. */
            [self populateVolumesSelecting:active];
            if (_volumePaths.count && ![_volumePaths containsObject:active]) {
                [self volumeChanged:nil];
            }
        } else if (volumePath.length && ![active isEqualToString:volumePath]) {
            [self populateVolumesSelecting:volumePath];
            [self volumeChanged:nil];
        } else {
            [self populateVolumesSelecting:active];
        }
    }
    [self refreshFDAStatus];
    [NSApp activateIgnoringOtherApps:YES];
    [_window makeKeyAndOrderFront:nil];
}

- (void)cancelActiveTasks {
    ++_viewGeneration;
    [self dropResume];
    [_quitter cancel];
    _quitter = nil;
    MPCancelJSONTask(_blockersTask);
    _blockersTask = nil;
    for (NSTask *t in [_treeTasks copy]) MPCancelJSONTask(t);
    [_treeTasks removeAllObjects];
    MPCancelJSONTask(_reviewTask);
    _reviewTask = nil;
    MPCancelJSONTask(_scanTask);
    MPCancelJSONTask(_askTask);
    MPCancelJSONTask(_contextTask);
    _contextTask = nil;
    _scanTask = _askTask = nil;
    _isScanning = _isAsking = NO;
    _qaSendBtn.title = @"问 AI";
    [self updateAdvisorControls];
    _volumePopup.enabled = !_isExecuting;
    _modelPopup.enabled = YES;
    _scope.enabled = !_isExecuting;
    /* A live transfer continues through verification. A scan or window
     * teardown must never terminate a previously confirmed file operation. */
}

- (BOOL)windowShouldClose:(NSWindow *)sender {
    if (!_isExecuting) return YES;
    NSBeep();
    _statusBar.hidden = NO;
    _progressBar.hidden = YES;
    _statusLbl.stringValue = @"文件操作进行中，请等待操作结束后再关闭窗口";
    [self layoutAll:_root.bounds.size];
    return NO;
}

- (void)setExecuting:(BOOL)busy {
    _isExecuting = busy;
    [self updateAdvisorControls];
    _tabs.enabled = !busy;
    _scope.enabled = !busy && !_isScanning;
    [_review setBusy:busy];
    _scanBtn.enabled = !busy;
    _exportBtn.enabled = !busy && _hasCompleteResult && !_isScanning;
    _volumePopup.enabled = !busy && !_isScanning;
    _backToRootBtn.enabled = !busy;
    _batchTrashBtn.enabled = !busy;
    _selectAllSafeBtn.enabled = !busy;
    _batchClearBtn.enabled = !busy;
    _indexRefreshBtn.enabled = !busy;
    for (MPScanFilterCard *card in @[_cardAll, _cardSafe, _cardReview, _cardProtected]) card.enabled = !busy;
    if (busy) return;
    _backToRootBtn.hidden = !_currentDrillPath.length;
    [self syncVolumesSoon];
}

/* Nothing is under way any more. Inside a folder the bar still offers the way back. */
- (void)restStatusBar {
    _progressBar.hidden = YES;
    _statusBar.hidden = !_currentDrillPath.length;
    if (_currentDrillPath.length) _statusLbl.stringValue = [@"当前目录 " stringByAppendingString:_currentDrillPath];
    [self layoutAll:_root.bounds.size];
}

- (void)windowWillClose:(NSNotification *)notification {
    [self cancelActiveTasks];
    if (_onWindowClosed) {
        void (^cb)(void) = _onWindowClosed;
        _onWindowClosed = nil;
        cb();
    }
}

#pragma mark - Cached Load

- (void)clearResult {
    _resultIsLive = NO;
    _hasCompleteResult = NO;
    _currentResult = nil;
    _cleanupRows = nil;
    _scope.selectedSegment = 0;
    [self refreshFDAStatus];
    _selectionCount = _selectionBytes = _eligibleCount = _eligibleBytes = 0;
    _allSelected = NO;
    _exportBtn.enabled = NO;
    [_selectedPaths removeAllObjects];
    [_doneStatuses removeAllObjects];
    [_keptPaths removeAllObjects];
    [_selectableByPath removeAllObjects];
    [_traceLines removeAllObjects];
    _qaAnswerVisible = NO;
    _qaAnswerText.string = @"";
    [self setMemorySuggestions:nil];
    [self updateQuestions];
    if (_tabs.selectedSegment == 3) [self introduceQuestions];
    _batchBar.hidden = _traceBox.hidden = _rxBox.hidden = _selectAllSafeBtn.hidden = YES;
    for (NSView *v in [_rxBox.subviews copy]) [v removeFromSuperview];
    _activeFilter = @"all";
    [self updateFilterSelection];
    for (MPScanFilterCard *card in @[_cardAll, _cardSafe, _cardReview, _cardProtected]) {
        card.valueLabel.stringValue = @"—";
        card.subLabel.stringValue = @"";
    }
    _headlineLbl.stringValue = @"选择扫描模式后点击「开始扫盘」";
    _summaryLbl.stringValue = @"文件占用按已分配磁盘块估算。离线模式不会调用在线模型。";
    _summaryLbl.toolTip = nil;
    _subLbl.stringValue = [self selectedVolumePath];
    [_ledgerBar updateWithLedger:nil];
    [self rebuildItemList];
}

- (NSString *)cachedScanPath {
    NSString *cacheDir = [NSHomeDirectory() stringByAppendingPathComponent:@".cache/macpulse"];
    NSString *slug = SCVolumeHashPrefix([self selectedVolumePath]);
    NSString *perVolume = [cacheDir stringByAppendingPathComponent:
                           [NSString stringWithFormat:@"last_scan_%@.json", slug]];
    if ([NSFileManager.defaultManager isReadableFileAtPath:perVolume]) {
        return perVolume;
    }
    return [cacheDir stringByAppendingPathComponent:@"last_scan_latest.json"];
}

- (void)volumeChanged:(id)sender {
    if (_isExecuting || _isScanning) return;
    BOOL listing = _reviewTask != nil;
    [self cancelActiveTasks];
    _currentDrillPath = nil;
    _statusBar.hidden = YES;
    [self clearResult];
    [self layoutAll:_root.bounds.size];
    /* The page stays open. Its lists belong to a disk, the applications do not. */
    if (_tabs.selectedSegment == 2 || (_tabs.selectedSegment == 1 && listing)) [_review reload];
    NSUInteger generation = _viewGeneration;
    NSString *volume = [self selectedVolumePath];
    NSString *path = [self cachedScanPath];
    __weak __typeof__(self) weakSelf = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        NSData *data = [NSData dataWithContentsOfFile:path options:NSDataReadingMappedIfSafe error:NULL];
        if (!data.length || data.length > 8 * 1024 * 1024) return;
        NSDictionary *obj = [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL];
        if (!MPScanMatchesVolume(obj, volume) || [obj[@"drill_path"] isKindOfClass:NSString.class]) return;
        dispatch_async(dispatch_get_main_queue(), ^{
            MPDiskScanWindowController *s = weakSelf;
            if (!s || s->_viewGeneration != generation) return;
            [s applyScanResult:obj preliminary:NO];
            s->_headlineLbl.stringValue = @"历史快照 · 重新扫描后才能处理文件";
        });
    });
}

#pragma mark - Scan Execution (NDJSON Streaming + Live Agent Trace)

- (void)handleScanButtonClick {
    if (_isExecuting) return;
    if (_isScanning) {
        [self cancelActiveTasks];
        _scanBtn.title = @"开始扫盘";
        _scanBtn.tintColor = SC_RGB(0.16, 0.78, 0.92, 1);
        _traceExpanded = NO;
        _traceToggleBtn.title = @"展开轨迹";
        if (!_currentResult) {
            _currentDrillPath = nil;
            _backToRootBtn.hidden = YES;
            _headlineLbl.stringValue = @"已停止本次扫盘";
        }
        _statusLbl.stringValue = @"已停止本次扫盘，当前预览只读";
        _subLbl.stringValue = @"扫描已停止";
        _progressBar.hidden = YES;
        [self layoutAll:_root.bounds.size];
        if (_tabs.selectedSegment == 2) [_review reload];
        [self syncVolumesSoon];
        return;
    }
    _currentDrillPath = nil;
    [self startScanWithDrillPath:nil];
}

- (void)startScanWithDrillPath:(nullable NSString *)drillPath {
    if (_isExecuting || _isScanning) return;
    BOOL listing = _reviewTask != nil;
    [self cancelActiveTasks];

    NSString *py = [self resolvePythonPath];
    NSString *script = [self resolveScriptNamed:@"smart_disk_scan.py"];
    if (!py || !script) {
        _statusBar.hidden = NO; _progressBar.hidden = YES;
        _statusLbl.stringValue = !py
            ? @"扫盘需要 Python 3.9+。请在终端运行 xcode-select --install，安装完成后重试。"
            : @"找不到扫盘脚本，请重新安装完整的 MacPulse.app。";
        [self layoutAll:_root.bounds.size];
        return;
    }

    [self clearResult];
    _isScanning = YES;
    [self updateAdvisorControls];
    _volumePopup.enabled = _modelPopup.enabled = _scope.enabled = NO;
    _headlineLbl.stringValue = @"正在读取本机文件信息…";
    _currentDrillPath = [drillPath copy];
    [_traceLines removeAllObjects];
    _traceExpanded = YES;
    _traceToggleBtn.title = @"收起轨迹";
    _traceBox.hidden = YES;
    _scanBtn.title = @"停止";
    _scanBtn.tintColor = SC_RGB(0.96, 0.36, 0.42, 1);
    _statusBar.hidden = NO;
    _backToRootBtn.hidden = (drillPath == nil);
    _progressBar.hidden = NO;
    _progressBar.doubleValue = 4.0;
    _statusLbl.stringValue = drillPath ? [NSString stringWithFormat:@"正在深入透视 %@…", drillPath]
                                       : @"正在统计文件占用与磁盘容量…";
    [self layoutAll:_root.bounds.size];
    if (_tabs.selectedSegment == 1 && listing) [_review reload];
    if (_tabs.selectedSegment == 2) {
        [_review presentRows:@[]];
        [_review presentDetail:@"正在扫盘，完成后会刷新此列表。"];
    }

    NSMutableArray<NSString *> *args = [NSMutableArray arrayWithArray:@[
        script, @"scan",
        @"--volume", [self selectedVolumePath],
        @"--model", [self selectedModelId],
        @"--stream-progress",
    ]];
    if (drillPath.length) {
        [args addObject:@"--drill"];
        [args addObject:drillPath];
    }

    NSTask *task = [[NSTask alloc] init];
    task.executableURL = [NSURL fileURLWithPath:py];
    task.arguments = args;
    _scanTask = task;
    NSString *volume = [self selectedVolumePath];
    __weak __typeof__(self) weakSelf = self;
    MPLaunchJSONTask(task, nil, ^(NSDictionary *evt) {
        MPDiskScanWindowController *s = weakSelf;
        if (!s || s->_scanTask != task) return;
        NSString *kind = evt[@"event"];
        if ([kind isEqual:@"progress"]) {
            s->_progressBar.doubleValue = [evt[@"percent"] doubleValue];
            if ([evt[@"message"] isKindOfClass:NSString.class]) s->_statusLbl.stringValue = evt[@"message"];
        } else if ([kind isEqual:@"preliminary"] && ![[s selectedModelId] isEqual:@"rules-only"] && MPScanMatchesVolume(evt[@"data"], volume)) {
            [s applyScanResult:evt[@"data"] preliminary:YES];
        } else if ([kind isEqual:@"agent_trace"]) {
            [s appendAgentTraceEvent:evt];
        }
    }, ^(NSDictionary *res, NSString *problem) {
        MPDiskScanWindowController *s = weakSelf;
        if (!s || s->_scanTask != task) return;
        s->_scanTask = nil;
        s->_isScanning = NO;
        [s updateAdvisorControls];
        s->_volumePopup.enabled = s->_modelPopup.enabled = YES;
        s->_scope.enabled = !s->_isExecuting;
        s->_scanBtn.title = @"重新扫盘";
        s->_scanBtn.tintColor = SC_RGB(0.16, 0.78, 0.92, 1);
        s->_progressBar.hidden = YES;
        s->_traceExpanded = NO;
        s->_traceToggleBtn.title = @"展开轨迹";
        if (problem || !MPScanMatchesVolume(res, volume)) {
            s->_statusBar.hidden = NO;
            s->_statusLbl.stringValue = [NSString stringWithFormat:@"扫盘未完成，%@", problem ?: @"结果与所选卷不符"];
            s->_subLbl.stringValue = @"未完成的扫描仅供预览";
            if (!s->_currentResult) {           /* not even a preview to look at */
                s->_headlineLbl.stringValue = @"扫盘未完成";
                s->_summaryLbl.stringValue = [NSString stringWithFormat:@"%@\n没有可显示的结果，请重新扫盘。", problem ?: @"结果与所选卷不符"];
                s->_summaryLbl.toolTip = s->_summaryLbl.stringValue;
            }
            if (s->_tabs.selectedSegment == 2) [s->_review reload];
        } else {
            s->_resultIsLive = YES;
            s->_scope.selectedSegment = 0;
            [s applyScanResult:res preliminary:NO];
            s->_statusBar.hidden = !drillPath.length && !res[@"cache_error"];
            s->_backToRootBtn.hidden = !drillPath.length;
            s->_statusLbl.stringValue = res[@"cache_error"] ? @"未能保存本地缓存，仍可导出本次结果" :
                [NSString stringWithFormat:@"当前目录 %@", drillPath ?: volume];
        }
        [s layoutAll:s->_root.bounds.size];
        [s syncVolumesSoon];
    });
}

- (void)appendAgentTraceEvent:(NSDictionary *)evt {
    NSString *kind = evt[@"kind"] ?: @"";
    NSString *line = nil;
    if ([kind isEqualToString:@"thought"]) {
        line = [NSString stringWithFormat:@"🧠 思考：%@", evt[@"message"] ?: @""];
    } else {
        line = [NSString stringWithFormat:@"🔍 %@(%@) → %@", evt[@"tool"] ?: @"", evt[@"target"] ?: @"", evt[@"finding"] ?: @""];
    }
    if (!line.length) return;
    [_traceLines addObject:line];
    _traceBox.hidden = NO;
    _traceHeaderLbl.toolTip = nil;
    _traceHeaderLbl.stringValue = [NSString stringWithFormat:@"✦ Agent 侦察现场（实时执行 %lu 步只读探测）", (unsigned long)_traceLines.count];
    _traceBodyLbl.stringValue = [_traceLines componentsJoinedByString:@"\n"];
    [self layoutAll:_root.bounds.size];
}

#pragma mark - Apply Result, Prescriptions, Items & Batch Simulator

static NSDictionary *SCNormalizedCleanupRow(NSDictionary *c) {
    NSMutableDictionary *row = [c mutableCopy];
    BOOL eligible = [c[@"eligible"] isEqual:@YES];
    if (!row[@"offline_badge"]) row[@"offline_badge"] = eligible ? @"可移入废纸篓" : @"退出应用后可清理";
    if (!row[@"offline_insight"]) {
        NSString *label = SCText(c[@"label"]) ?: @"可再生清理项";
        NSString *warn = SCText(c[@"warning"]);
        NSString *reason = SCText(c[@"reason"]);
        row[@"offline_insight"] = eligible
            ? (warn ? [NSString stringWithFormat:@"%@。%@", label, warn] : [label stringByAppendingString:@"，可直接移入废纸篓。"])
            : (reason ? [NSString stringWithFormat:@"%@ · %@", label, reason] : label);
    }
    if (!row[@"sub_items"]) row[@"sub_items"] = @[];
    return [row copy];
}

- (void)applyScanResult:(NSDictionary *)res preliminary:(BOOL)prelim {
    _currentResult = res;
    [self updateQuestions];
    [self refreshFDAStatus];
    if (!prelim) {
        _hasCompleteResult = YES;
        _exportBtn.enabled = !_isExecuting;
        [_doneStatuses removeAllObjects];
        [_keptPaths removeAllObjects];
        [_selectedPaths removeAllObjects];
    }

    NSDictionary *ledger = [res[@"ledger"] isKindOfClass:[NSDictionary class]] ? res[@"ledger"] : nil;
    [_ledgerBar updateWithLedger:ledger];

    /* Populate trace strip if loaded from cached JSON */
    NSArray *traceArr = [res[@"agent_trace"] isKindOfClass:[NSArray class]] ? res[@"agent_trace"] : @[];
    NSDictionary *ai = [res[@"ai"] isKindOfClass:[NSDictionary class]] ? res[@"ai"] : @{};
    NSString *failure = prelim ? nil : SCAnalysisFailure(ai);
    if (!prelim && (traceArr.count > 0 || failure)) {
        [_traceLines removeAllObjects];
        if (failure) {
            NSString *detail = SCLastError(ai);
            [_traceLines addObject:[NSString stringWithFormat:@"⚠️ AI 分析未完成：%@%@", failure,
                                    detail && ![detail isEqual:failure] ? [NSString stringWithFormat:@"（%@）", detail] : @""]];
        }
        for (NSDictionary *t in traceArr) {
            if ([t[@"kind"] isEqualToString:@"thought"]) {
                [_traceLines addObject:[NSString stringWithFormat:@"🧠 思考：%@", t[@"message"] ?: @""]];
            } else {
                [_traceLines addObject:[NSString stringWithFormat:@"🔍 %@(%@) → %@", t[@"tool"] ?: @"", t[@"target"] ?: @"", t[@"finding"] ?: @""]];
            }
        }
        _traceBox.hidden = NO;
        _traceExpanded = NO;
        _traceToggleBtn.title = @"展开轨迹";
        long turns = [ai[@"turns"] integerValue], probes = [ai[@"tools_called"] integerValue];
        if (failure) _traceHeaderLbl.stringValue = [NSString stringWithFormat:@"⚠️ %@· %@", SC_AI_UNFINISHED, failure];
        else if ([ai[@"mode"] isEqual:@"rules_only"])
            _traceHeaderLbl.stringValue = [NSString stringWithFormat:@"✦ 离线规则核定已完成（%ld 次只读探针，未调用模型）", probes];
        else _traceHeaderLbl.stringValue = [NSString stringWithFormat:@"✦ Agent 自主侦察已完成（%ld 轮推理 · %ld 次只读探针拆解黑盒）", turns, probes];
        _traceHeaderLbl.toolTip = _traceHeaderLbl.stringValue;
        _traceBodyLbl.stringValue = [_traceLines componentsJoinedByString:@"\n"];
    }

    NSDictionary *vol = [res[@"volume"] isKindOfClass:[NSDictionary class]] ? res[@"volume"] : @{};
    NSDictionary *stats = [res[@"stats"] isKindOfClass:[NSDictionary class]] ? res[@"stats"] : @{};

    if (prelim) {
        _subLbl.stringValue = [NSString stringWithFormat:@"剩 %@  ·  本地预览（%.1fs）· 正在分析…",
                               vol[@"avail_human"] ?: @"", [res[@"scan_ms"] doubleValue] / 1000.0];
    } else {
        NSString *modelUsed = SCText(ai[@"model_used"]) ?: SCText(ai[@"requested_model"]) ?: @"本机扫描";
        double totalSec = [res[@"total_ms"] doubleValue] / 1000.0;
        NSString *genAt = [res[@"generated_at"] isKindOfClass:[NSString class]] ? res[@"generated_at"] : @"";
        NSDate *date = [[[NSISO8601DateFormatter alloc] init] dateFromString:genAt];
        if (date) {
            NSDateFormatter *df = [[NSDateFormatter alloc] init];
            df.locale = [NSLocale localeWithLocaleIdentifier:@"zh_CN"];
            df.timeZone = [NSTimeZone timeZoneWithName:@"Asia/Shanghai"];
            df.dateFormat = @"MM-dd HH:mm '北京时间'";
            genAt = [df stringFromDate:date];
        }
        _subLbl.stringValue = [NSString stringWithFormat:@"剩 %@  ·  %@  ·  %ld轮/%ld探针  ·  %.1fs  ·  %@",
                               vol[@"avail_human"] ?: @"", failure ? @"AI 分析未完成" : modelUsed,
                               (long)[ai[@"turns"] integerValue], (long)[ai[@"tools_called"] integerValue],
                               totalSec, genAt];
    }

    NSArray *items = [res[@"items"] isKindOfClass:[NSArray class]] ? res[@"items"] : @[];
    NSArray *cleanups = [res[@"cleanup_candidates"] isKindOfClass:[NSArray class]] ? res[@"cleanup_candidates"] : @[];
    _cardAll.valueLabel.stringValue = stats[@"scanned_total_human"] ?: @"--";
    _cardAll.subLabel.stringValue = [NSString stringWithFormat:@"%lu 项", (unsigned long)items.count];
    int64_t totalSafeBytes = [stats[@"safe_bytes"] longLongValue] + [stats[@"surgical_sub_safe_bytes"] longLongValue] +
                             [stats[@"cleanup_eligible_bytes"] longLongValue] + [stats[@"reviewed_obsolete_bytes"] longLongValue];
    long totalSafeCount = (long)[stats[@"candidate_count"] integerValue] + (long)[stats[@"cleanup_eligible_count"] integerValue] +
                          (long)[stats[@"reviewed_obsolete_count"] integerValue];
    _cardSafe.valueLabel.stringValue = SCFmtBytes(totalSafeBytes);
    _cardSafe.subLabel.stringValue = [NSString stringWithFormat:@"%ld 项", totalSafeCount];
    _cardReview.valueLabel.stringValue = stats[@"review_human"] ?: @"0 B";
    _cardReview.subLabel.stringValue = [NSString stringWithFormat:@"%ld 项", (long)[stats[@"review_count"] integerValue]];
    _cardProtected.valueLabel.stringValue = stats[@"protected_human"] ?: @"0 B";
    _cardProtected.subLabel.stringValue = [NSString stringWithFormat:@"%ld 项", (long)[stats[@"protected_count"] integerValue]];

    _selectAllSafeBtn.hidden = YES;
    _headlineLbl.stringValue = [NSString stringWithFormat:@"✦ %@", res[@"headline"] ?: @"扫盘完成"];
    NSString *profile = SCProfileSummary(res);
    NSString *summary = profile ?: ([res[@"summary"] isKindOfClass:NSString.class] ? res[@"summary"] : @"");
    /* The trace strip is on another page. This is what the result page shows. */
    if (failure) summary = [NSString stringWithFormat:@"%@。原因：%@\n%@", SC_AI_UNFINISHED, failure, summary];
    if (profile) _summaryLbl.attributedStringValue = SCStyledProfile(summary);
    else _summaryLbl.stringValue = summary;
    _summaryLbl.toolTip = failure || profile ? summary : nil;
    [_summaryScroll.contentView scrollToPoint:NSZeroPoint];
    NSDictionary *coverage = res[@"coverage"];
    if ([coverage[@"partial"] boolValue]) {
        _headlineLbl.stringValue = [NSString stringWithFormat:@"部分完成 · 已统计 %@/%@ 个候选，超时 %@，未开始 %@，读取异常 %ld 次",
                                    coverage[@"completed"], coverage[@"candidates"], coverage[@"truncated"],
                                    coverage[@"not_started"], (long)([coverage[@"errors"] integerValue] +
                                    [coverage[@"discovery_errors"] integerValue])];
    }

    /* Normalize actionable cleanup_candidates once so outline rows and _selectableByPath share identity */
    NSMutableArray<NSDictionary *> *cleanupRows = [NSMutableArray array];
    for (NSDictionary *c in cleanups) {
        if (![c isKindOfClass:[NSDictionary class]] || ![c[@"path"] isKindOfClass:NSString.class]) continue;
        BOOL actionable = [c[@"eligible"] isEqual:@YES] || [SCArray(c[@"blocked_apps"]) count] > 0;
        if (!actionable) continue;
        [cleanupRows addObject:SCNormalizedCleanupRow(c)];
    }
    _cleanupRows = [cleanupRows copy];

    /* Index all selectable items, cleanup_candidates, user-confirmed obsolete & surgical sub_items */
    [_selectableByPath removeAllObjects];
    for (NSDictionary *c in _cleanupRows) {
        if (!_resultIsLive) break;
        NSString *cp = c[@"path"];
        if (cp.length && SCOutlineCanTrash(c)) _selectableByPath[cp] = c;
    }
    for (NSDictionary *it in items) {
        if (!_resultIsLive) break;
        if (![it isKindOfClass:[NSDictionary class]]) continue;
        NSString *p = it[@"path"];
        if (p.length && SCOutlineCanTrash(it)) _selectableByPath[p] = it;
        NSArray *subs = [it[@"sub_items"] isKindOfClass:[NSArray class]] ? it[@"sub_items"] : @[];
        for (NSDictionary *s in subs) {
            NSString *sp = s[@"path"];
            if (sp.length && SCOutlineCanTrash(s)) _selectableByPath[sp] = s;
        }
    }

    _eligibleBytes = 0;
    _eligibleCount = _selectableByPath.count;
    for (NSDictionary *row in _selectableByPath.allValues) _eligibleBytes += [row[@"physical_bytes"] longLongValue];
    [self rebuildPrescriptions];
    [self clearSelection];
    [self rebuildItemList];
    [self layoutAll:_root.bounds.size];         /* the summary may need more lines now */
    /* A finished scan has rewritten the index behind every list on this page. */
    if (_tabs.selectedSegment == 2 && ((_resultIsLive && !prelim) || [_review.mode isEqual:@"move"])) [_review reload];
}

- (void)rebuildPrescriptions {
    for (NSView *v in [_rxBox.subviews copy]) [v removeFromSuperview];
    NSArray *rxs = [_currentResult[@"prescriptions"] isKindOfClass:[NSArray class]] ? _currentResult[@"prescriptions"] : @[];
    /* Show actionable prescriptions first (max 4 compact rows) */
    NSMutableArray<NSDictionary *> *shown = [NSMutableArray array], *notes = [NSMutableArray array];
    for (NSDictionary *pr in rxs) {
        if (![pr isKindOfClass:[NSDictionary class]]) continue;
        // An urgent row may have no button, for example when the disk is too full to update.
        BOOL note = [pr[@"severity"] isEqual:@"info"] ||
                    ([pr[@"action_type"] isEqual:@"info"] && ![pr[@"severity"] isEqual:@"high"]);
        [(note ? notes : shown) addObject:pr];
    }
    [shown addObjectsFromArray:notes];
    if (shown.count > 4) [shown removeObjectsInRange:NSMakeRange(4, shown.count - 4)];
    if (shown.count == 0) {
        _rxBox.hidden = YES;
        return;
    }
    _rxBox.hidden = NO;
    CGFloat innerW = MAX(480.0, _root.bounds.size.width - 32.0);
    _rxBox.frame = NSMakeRect(16,0,innerW,10+24*shown.count);
    CGFloat y = 6.0;
    __weak __typeof__(self) weakSelf = self;
    for (NSDictionary *pr in shown) {
        NSString *actType = pr[@"action_type"] ?: @"info";
        NSString *btnTitle = pr[@"target_label"] ?: @"";
        CGFloat btnW = 0;
        if (btnTitle.length && _resultIsLive) {
            MPScanPillButton *btn = [[MPScanPillButton alloc] initWithTitle:btnTitle
                                                                       tint:SC_RGB(0.98, 0.72, 0.22, 1)
                                                                     filled:[pr[@"severity"] isEqual:@"high"]];
            btnW = MIN(240.0, MAX(72.0, btn.fittingWidth));     /* the name of a disk may be long */
            btn.toolTip = btnTitle;
            btn.autoresizingMask = NSViewMinXMargin;
            btn.frame = NSMakeRect(innerW - btnW - 10, y, btnW, 20);
            btn.onClick = ^{ [weakSelf handlePrescriptionAction:pr]; };
            [_rxBox addSubview:btn];
        }
        NSString *line = [NSString stringWithFormat:@"🔧 %@  —  %@", pr[@"title"] ?: @"", pr[@"detail"] ?: @""];
        NSTextField *lbl = SCMakeLabel(SC_Font(10.5, NSFontWeightMedium),
                                       [actType isEqualToString:@"info"] ? SC_W(0.68) : SC_RGB(1.0, 0.90, 0.68, 0.96),
                                       NSTextAlignmentLeft, NO);
        lbl.stringValue = line;
        lbl.toolTip = [NSString stringWithFormat:@"%@\n%@", pr[@"title"] ?: @"", pr[@"detail"] ?: @""];
        lbl.autoresizingMask = NSViewWidthSizable;
        lbl.frame = NSMakeRect(10, y + 2.5, MAX(120, innerW - btnW - 26), 15);
        [_rxBox addSubview:lbl];
        y += 24.0;
    }
    _rxBox.frame = NSMakeRect(16, _rxBox.frame.origin.y, innerW, y + 4.0);
    [_window recalculateKeyViewLoop];
}

/* The row no longer describes this Mac once its change is in place. The next scan reads the real state. */
- (void)settlePrescription:(NSDictionary *)pr outcome:(NSDictionary *)outcome {
    NSMutableArray *rows = [_currentResult[@"prescriptions"] isKindOfClass:NSArray.class] ? [_currentResult[@"prescriptions"] mutableCopy] : nil;
    NSUInteger i = rows ? [rows indexOfObjectIdenticalTo:pr] : NSNotFound;
    if (i == NSNotFound) return;
    BOOL revert = [pr[@"action_type"] isEqual:@"revert_fix"];
    NSMutableDictionary *row = [pr mutableCopy];
    NSString *detail = [outcome[@"message"] isKindOfClass:NSString.class] ? outcome[@"message"] : @"重新扫盘后更新状态。";
    if ([pr[@"fix_id"] isEqual:@"ds_dont_write_network_stores"]) {      /* goes both ways */
        [row addEntriesFromDictionary:@{@"title":revert ? @"访达会在 NAS 上写入 .DS_Store" : @"已停止在 NAS 上写入 .DS_Store", @"detail":detail,
            @"action_type":revert ? @"apply_fix" : @"revert_fix", @"target_label":revert ? @"停止写入" : @"恢复原设置"}];
    } else {
        [row addEntriesFromDictionary:@{@"title":[@"✓ 已应用 " stringByAppendingString:pr[@"title"] ?: @""], @"detail":detail,
            @"action_type":@"info", @"severity":@"low", @"target_label":@""}];
    }
    rows[i] = row;
    NSMutableDictionary *result = [_currentResult mutableCopy];
    result[@"prescriptions"] = rows;
    _currentResult = result;
    [self rebuildPrescriptions];
    [self layoutAll:_root.bounds.size];
}

- (void)updateFilterSelection {
    _cardAll.selected = [_activeFilter isEqualToString:@"all"];
    _cardSafe.selected = [_activeFilter isEqualToString:@"safe"];
    _cardReview.selected = [_activeFilter isEqualToString:@"review"];
    _cardProtected.selected = [_activeFilter isEqualToString:@"protected"];
}

- (BOOL)selectedPath:(NSString *)path {
    return _selectableByPath[path] && !_doneStatuses[path] &&
           (_allSelected != [_selectedPaths containsObject:path]);
}

- (void)resetSelectionSet {
    // Reclaim a large exception set off the main thread.
    NSSet *previous = _selectedPaths;
    _selectedPaths = [NSMutableSet set];
    if (previous.count) dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY,0), ^{
        (void)previous.count;
    });
}

- (void)clearSelection {
    _allSelected = NO;
    [self resetSelectionSet];
    _selectionCount = 0;
    _selectionBytes = 0;
    [self updateBatchBar];
}

- (void)selectAllSafeItems {
    if (!_resultIsLive || _isExecuting) return;
    // A complement set avoids touching every node when selecting everything.
    _allSelected = YES;
    [self resetSelectionSet];
    _selectionCount = _eligibleCount;
    _selectionBytes = _eligibleBytes;
    [self updateBatchBar];
}

- (void)togglePath:(NSString *)path {
    if (!_resultIsLive || !_selectableByPath[path] || _doneStatuses[path] || _isExecuting) return;
    int delta = [self selectedPath:path] ? -1 : 1;
    _selectionCount += delta;
    _selectionBytes += delta * [_selectableByPath[path][@"physical_bytes"] longLongValue];
    if ([_selectedPaths containsObject:path]) [_selectedPaths removeObject:path];
    else [_selectedPaths addObject:path];
    [self updateBatchBar];
}

- (void)updateBatchBar {
    _batchInfoLbl.stringValue = [NSString stringWithFormat:@"已选 %ld 项 · %@ · 移入废纸篓不会立即释放空间",
                                 (long)_selectionCount, SCFmtBytes(_selectionBytes)];
    _selectAllSafeBtn.hidden = !_eligibleCount;
    [self layoutAll:_root.bounds.size];
    [_listDocView syncVisible];
}

- (void)rebuildItemList {
    for (NSTask *t in [_treeTasks copy]) MPCancelJSONTask(t);
    [_treeTasks removeAllObjects];
    if (_scope.selectedSegment == 1) {
        NSString *path = _currentDrillPath ?: self.selectedVolumePath;
        _indexLbl.stringValue = [@"索引目录  " stringByAppendingString:path];
        _indexLbl.toolTip = path;
        _outlineNotice.stringValue = @"正在读取索引…";
        _outlineNotice.hidden = NO;
        [_listDocView showIndex:path];
        return;
    }
    NSMutableArray *combined = [NSMutableArray array];
    NSMutableSet *seenPaths = [NSMutableSet set];
    for (NSDictionary *row in _cleanupRows ?: @[]) {
        NSString *cp = row[@"path"];
        if (![cp isKindOfClass:NSString.class] || [seenPaths containsObject:cp]) continue;
        [seenPaths addObject:cp];
        [combined addObject:row];
    }
    for (NSDictionary *it in SCArray(_currentResult[@"items"])) {
        if ([it isKindOfClass:NSDictionary.class] && [it[@"path"] isKindOfClass:NSString.class] && [seenPaths containsObject:it[@"path"]]) continue;
        [combined addObject:it];
    }
    [_listDocView showSnapshot:combined filter:_activeFilter];
    _outlineNotice.hidden = _listDocView.numberOfRows > 0;
    _outlineNotice.stringValue = _currentResult ? @"当前筛选没有匹配项" : @"开始扫盘，或切换到目录索引浏览已收录的文件。";
}

- (void)handleOutlineAction:(NSString *)action item:(NSDictionary *)item {
    if (_isExecuting || _isScanning) {
        [_listDocView syncVisible];
        return;
    }
    NSString *path = item[@"path"];
    if (SCIntentTitle(action)) {
        [self rememberPath:path intent:action note:@"" suggestion:nil];
    } else if ([action isEqual:@"reveal"]) {
        [NSWorkspace.sharedWorkspace activateFileViewerSelectingURLs:@[[NSURL fileURLWithPath:path]]];
    } else if ([action isEqual:@"drill"]) {
        _scope.selectedSegment = 0;
        [self startScanWithDrillPath:path];
    } else if ([action isEqual:@"protect"]) {
        [self confirmProtectItem:item];
    } else if (_resultIsLive && !_scope.selectedSegment && !_doneStatuses[path]) {
        if ([action isEqual:@"toggle"]) [self togglePath:path];
        if ([action isEqual:@"trash"]) [self confirmAndTrashItem:item];
        if ([action isEqual:@"quit_trash"]) [self quitAndTrashOutlineItem:item];
        if ([action isEqual:@"move_external"]) [self confirmAndOffloadItem:item];
    }
}

- (void)quitAndTrashOutlineItem:(NSDictionary *)item {
    if (!_resultIsLive || _isExecuting || _isScanning || !SCIsTargetedCandidate(item)) return;
    NSString *path = item[@"path"];
    NSString *kind = item[@"kind"];
    [_quitAsked removeAllObjects];
    __weak typeof(self) weakSelf = self;
    [self offerQuitForPath:path kind:kind otherwise:^(NSString *hint) {
        typeof(self) s = weakSelf;
        if (!s) return;
        [s restStatusBar];
        if (hint) [s showQuitHint:hint];
    } retry:^{
        typeof(self) s = weakSelf;
        if (!s) return;
        // Switch to the matching targeted view and refresh so live identity & eligibility are verified before trashing.
        NSInteger seg = [kind isEqual:@"render_intermediates"] ? 5 : [kind isEqual:@"app_deep_caches"] ? 6 : 7;
        s->_tabs.selectedSegment = 2;
        [s changeTab];
        NSSegmentedControl *filters = [s->_review valueForKey:@"filters"];
        if (filters && seg < filters.segmentCount) {
            filters.selectedSegment = seg;
            [s->_review reload];
        }
        [s showTransientNotice:[NSString stringWithFormat:@"已退出占用应用，请在列表确认将「%@」移入废纸篓", path.lastPathComponent]];
    }];
}

/* Protection only ever forbids actions, so old results and index rows may ask for it. */
- (void)confirmProtectItem:(NSDictionary *)item {
    NSString *path = item[@"path"];
    if (![path isKindOfClass:NSString.class] || [self isPathKept:path] || _window.attachedSheet) return;
    BOOL folder = [item[@"is_dir"] isEqual:@YES];
    NSAlert *alert = [NSAlert new];
    alert.messageText = [NSString stringWithFormat:@"保护「%@」？", path.lastPathComponent];
    alert.informativeText = folder ?
        @"保护后，MacPulse 不再允许清理或外移该目录及其全部内容。\n\n放置标记会在目录内新建一个空的隐藏文件 .macpulse-protect，目录改名或移动后仍然有效。\n仅记录路径不改动目录，路径变化后需要重新设置。" :
        @"保护后，MacPulse 不再允许清理或外移该文件。只记录路径，不改动文件本身。";
    if (folder) [alert addButtonWithTitle:@"放置标记"];
    [alert addButtonWithTitle:@"仅记录路径"];
    [alert addButtonWithTitle:@"取消"];
    NSUInteger generation = _viewGeneration;
    __weak __typeof__(self) weakSelf = self;
    [alert beginSheetModalForWindow:_window completionHandler:^(NSModalResponse resp) {
        MPDiskScanWindowController *s = weakSelf;
        if (!s || generation != s->_viewGeneration || s->_isExecuting || s->_isScanning) return;
        NSInteger choice = resp - NSAlertFirstButtonReturn + !folder;
        if (choice == 0 || choice == 1) [s protectPath:path mode:choice ? @"pin" : @"sentinel"];
    }];
}

- (void)protectPath:(NSString *)path mode:(NSString *)mode {
    __weak __typeof__(self) weakSelf = self;
    [self runHelper:@"safe_executor.py" args:@[@"protect-dir",@"--path",path,@"--mode",mode] input:nil
            busyMsg:@"正在设置保护…" done:^(NSDictionary *obj, NSString *problem) {
        if (!problem) [weakSelf markProtected:path];
        [weakSelf showTransientNotice:problem ?: obj[@"message"] ?: @"已保护"];
    }];
}

/* Rows inside the folder share its protection, and no folder above it can be cleared whole. */
- (void)markProtected:(NSString *)path {
    NSString *inside = [path stringByAppendingString:@"/"];
    NSMutableArray<NSDictionary *> *rows = [NSMutableArray array];
    for (NSDictionary *c in _cleanupRows ?: @[]) {
        if ([c isKindOfClass:NSDictionary.class]) [rows addObject:c];
    }
    for (NSDictionary *item in _currentResult[@"items"]) {
        if (![item isKindOfClass:NSDictionary.class]) continue;
        [rows addObject:item];
        if ([item[@"sub_items"] isKindOfClass:NSArray.class]) [rows addObjectsFromArray:item[@"sub_items"]];
    }
    [_keptPaths addObject:path];
    for (NSDictionary *row in rows) {
        NSString *other = row[@"path"];
        if (![other isKindOfClass:NSString.class] || _doneStatuses[other]) continue;
        BOOL within = [other isEqual:path] || [other hasPrefix:inside];
        if (!within && ![path hasPrefix:[other stringByAppendingString:@"/"]]) continue;
        if (_selectableByPath[other]) {
            int64_t bytes = [_selectableByPath[other][@"physical_bytes"] longLongValue];
            if ([self selectedPath:other]) { --_selectionCount; _selectionBytes -= bytes; }
            --_eligibleCount;
            _eligibleBytes -= bytes;
        }
        _doneStatuses[other] = within ? @"已保护" : @"含受保护内容";
        [_selectedPaths removeObject:other];
        if (within) [_keptPaths addObject:other];
    }
    if (!_doneStatuses[path]) _doneStatuses[path] = @"已保护";
    [self updateBatchBar];
}

- (void)showTransientNotice:(NSString *)msg {
    if (_isScanning || _isExecuting) return;
    _statusBar.hidden = NO;
    _progressBar.hidden = YES;
    _backToRootBtn.hidden = (_currentDrillPath.length == 0);
    _statusLbl.stringValue = msg;
    [self layoutAll:_root.bounds.size];
    __weak __typeof__(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        MPDiskScanWindowController *s = weakSelf;
        if (!s || s->_isScanning || s->_isExecuting) return;
        if ([s->_statusLbl.stringValue isEqualToString:msg] && !s->_currentDrillPath.length) {
            s->_statusBar.hidden = YES;
            [s layoutAll:s->_root.bounds.size];
        }
    });
}

#pragma mark - Actions: Single & Batch Reversible Trash

- (void)confirmAndTrashItem:(NSDictionary *)item {
    NSString *path = item[@"path"];
    if (path.length && _selectableByPath[path] == item) [self confirmTrashPaths:@[path]];
}

- (void)executeBatchTrash {
    NSMutableArray *chosen = [NSMutableArray array];
    for (NSString *path in _selectableByPath) if ([self selectedPath:path]) [chosen addObject:path];
    [self confirmTrashPaths:[chosen sortedArrayUsingSelector:@selector(compare:)]];
}

- (void)confirmTrashPaths:(NSArray<NSString *> *)paths {
    if (!_resultIsLive || _isExecuting || _isScanning || !paths.count || _window.attachedSheet) return;
    NSMutableArray *items = [NSMutableArray array];
    int64_t bytes = 0;
    for (NSString *path in paths) {
        NSDictionary *item = _selectableByPath[path];
        if (!SCOutlineCanTrash(item) || _doneStatuses[path]) return;
        bytes += [item[@"physical_bytes"] longLongValue];
        [items addObject:item];
    }
    BOOL hasTargetedOrReviewed = NO;
    for (NSDictionary *it in items) {
        if (SCIsTargetedCandidate(it) || SCIsReviewedObsoleteTrashable(it)) { hasTargetedOrReviewed = YES; break; }
    }
    NSAlert *alert = [NSAlert new];
    alert.messageText = [NSString stringWithFormat:@"将 %lu 项移入废纸篓？（约 %@）",
                         (unsigned long)items.count, SCFmtBytes(bytes)];
    alert.informativeText = hasTargetedOrReviewed
        ? @"执行前会逐项实时复核文件身份、进程句柄与保护规则，任一不符即中止。原件将原子移入同卷废纸篓（可在访达废纸篓还原），清空废纸篓后才释放空间。"
        : @"仅限旧更新包。请确认无需回退，程序会逐项复查依赖和占用。移入不会立即释放空间。";
    NSScrollView *scroll = [[NSScrollView alloc] initWithFrame:NSMakeRect(0, 0, 420, MIN(180, 44 + 19 * paths.count))];
    scroll.hasVerticalScroller = YES;
    NSTextView *text = [[NSTextView alloc] initWithFrame:scroll.bounds];
    text.editable = NO;
    text.string = [paths componentsJoinedByString:@"\n"];
    scroll.documentView = text;
    alert.accessoryView = scroll;
    [alert addButtonWithTitle:@"取消"];
    [alert addButtonWithTitle:@"移入废纸篓"];
    NSUInteger generation = _viewGeneration;
    __weak __typeof__(self) weakSelf = self;
    [alert beginSheetModalForWindow:_window completionHandler:^(NSModalResponse response) {
        MPDiskScanWindowController *s = weakSelf;
        if (!s || response != NSAlertSecondButtonReturn || generation != s->_viewGeneration || s->_isExecuting || s->_isScanning) return;
        [s setExecuting:YES];
        s->_statusBar.hidden = NO;
        s->_statusLbl.stringValue = @"正在逐项核对文件并移入废纸篓…";
        [s layoutAll:s->_root.bounds.size];
        [s->_quitAsked removeAllObjects];
        [s->_quitHints removeAllObjects];
        [s processTrashItems:items index:0 done:[NSMutableArray array] problems:[NSMutableArray array]];
    }];
}

- (NSString *)trashLogPath {
    return [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Logs/MacPulse/trash.jsonl"];
}

/* Check each item after confirmation, immediately before its own operation.
 * A previous success in this batch is never permission for the next file. */
- (void)processTrashItems:(NSArray<NSDictionary *> *)items index:(NSUInteger)i
                     done:(NSMutableArray *)done problems:(NSMutableArray *)problems {
    NSString *py = [self resolvePythonPath];
    NSString *script = [self resolveScriptNamed:@"safe_executor.py"];
    if (!py || !script) [problems addObject:@"找不到复核程序，已停止"];
    if (i >= items.count || !py || !script) {
        [self setExecuting:NO];
        for (NSString *path in done) {
            int64_t bytes = [_selectableByPath[path][@"physical_bytes"] longLongValue];
            if ([self selectedPath:path]) { --_selectionCount; _selectionBytes -= bytes; }
            --_eligibleCount;
            _eligibleBytes -= bytes;
            _doneStatuses[path] = @"已移废纸篓";
            [_selectedPaths removeObject:path];
        }
        [self updateBatchBar];
        [self showTransientNotice:[NSString stringWithFormat:@"已移入废纸篓 %lu 项，跳过 %lu 项%@",
             (unsigned long)done.count, (unsigned long)(items.count - done.count),
             problems.count ? @"，悬停查看原因" : @""]];
        _statusLbl.toolTip = [problems componentsJoinedByString:@"\n"];
        if (_quitHints.count) [self showQuitHint:[_quitHints.array componentsJoinedByString:@"\n\n"]];
        [_quitHints removeAllObjects];
        return;
    }
    NSDictionary *item = items[i];
    NSString *path = item[@"path"];
    NSData *encoded = [NSJSONSerialization dataWithJSONObject:item[@"identity"] options:0 error:NULL];
    NSString *ident = [[NSString alloc] initWithData:encoded encoding:NSUTF8StringEncoding];
    if (SCIsTargetedCandidate(item) || SCIsReviewedObsoleteTrashable(item)) {
        BOOL targeted = SCIsTargetedCandidate(item);
        NSString *kind = targeted ? item[@"kind"] : nil;
        NSTask *task = [NSTask new];
        task.executableURL = [NSURL fileURLWithPath:py];
        task.arguments = targeted
            ? @[script, @"trash-targeted", @"--kind", kind, @"--source", path, @"--identity", ident ?: @"null"]
            : @[script, @"trash-reviewed", @"--source", path, @"--identity", ident ?: @"null"];
        _execTask = task;
        MPLaunchJSONTask(task, nil, nil, ^(NSDictionary *res, NSString *problem) {
            if (self->_execTask != task) return;
            self->_execTask = nil;
            BOOL ok = !problem && [res[@"ok"] isEqual:@YES];
            void (^advance)(NSString *) = ^(NSString *hint) {
                if (hint) [self->_quitHints addObject:hint];
                if (ok) [done addObject:path];
                else [problems addObject:[NSString stringWithFormat:@"%@  %@", path, problem ?: res[@"error"] ?: @"未通过本机复核"]];
                [self processTrashItems:items index:i + 1 done:done problems:problems];
            };
            if (ok || !targeted) advance(nil);
            else [self offerQuitForPath:path kind:kind otherwise:advance retry:^{
                self->_statusLbl.stringValue = @"正在逐项核对文件并移入废纸篓…";
                [self processTrashItems:items index:i done:done problems:problems];
            }];
        });
        return;
    }
    NSString *log = [self trashLogPath];
    NSString *scanTime = _currentResult[@"generated_at"] ?: @"";
    NSTask *task = [NSTask new];
    task.executableURL = [NSURL fileURLWithPath:py];
    task.arguments = @[script, @"preflight-trash", @"--source", path, @"--identity", ident ?: @"null"];
    _execTask = task;
    MPLaunchJSONTask(task, nil, nil, ^(NSDictionary *res, NSString *problem) {
        if (self->_execTask != task) return;
        self->_execTask = nil;
        BOOL approved = !problem && [res[@"ok"] isEqual:@YES] && [res[@"source"] isEqual:path] &&
                        [res[@"identity"] isEqual:item[@"identity"]] && MPScanAllowsAction(item, @"trash");
        void (^settle)(NSString *) = ^(NSString *hint) {
            if (hint) [self->_quitHints addObject:hint];
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
                NSMutableDictionary *entry = [@{@"id":NSUUID.UUID.UUIDString, @"source":path,
                    @"identity":item[@"identity"], @"scan_time":scanTime, @"status":@"pending"} mutableCopy];
                BOOL moved = NO;
                NSString *note = nil;
                if (!approved) {
                    note = problem ?: @"未通过依赖检查";
                } else if (!MPAppendTrashEvent(log, entry)) {
                    note = @"无法登记操作，保留原件";
                } else if (!MPScanItemUnchanged(item)) {
                    note = @"文件已变化，请重新扫描";
                } else {
                    NSError *error = nil;
                    NSURL *destination = nil;
                    moved = [NSFileManager.defaultManager trashItemAtURL:[NSURL fileURLWithPath:path]
                                                         resultingItemURL:&destination error:&error];
                    if (moved) entry[@"destination"] = destination.path ?: @"";
                    else note = error.localizedDescription ?: @"未能移入废纸篓";
                }
                entry[@"status"] = moved ? @"trashed" : @"skipped";
                if (note) entry[@"reason"] = note;
                BOOL recorded = MPAppendTrashEvent(log, entry);
                dispatch_async(dispatch_get_main_queue(), ^{
                    if (moved) [done addObject:path];
                    if (note) [problems addObject:[NSString stringWithFormat:@"%@  %@", path, note]];
                    if (!recorded) [problems addObject:@"操作结果未能登记，请在访达核对。其余操作已停止。"];
                    [self processTrashItems:items index:recorded ? i + 1 : items.count done:done problems:problems];
                });
            });
        };
        if (approved || !MPScanItemUnchanged(item)) settle(nil);
        else [self offerQuitForPath:path kind:nil otherwise:settle retry:^{
            self->_statusLbl.stringValue = @"正在逐项核对文件并移入废纸篓…";
            [self processTrashItems:items index:i done:done problems:problems];
        }];
    });
}

#pragma mark - Actions: Atomic External Drive Offload (mp_transfer)

/* Local disks and NAS shares in two labelled groups. A share only ever receives a
   verified copy, so each entry carries whether the original stays. */
+ (NSMenu *)offloadMenuForVolume:(nullable NSDictionary *)volume {
    NSMenu *menu = [NSMenu new];
    menu.autoenablesItems = NO;
    NSArray *groups = @[@[@"本地外接盘",@"other_volumes",@NO],@[@"NAS 网络盘（仅校验归档副本，原件保留）",@"smbfs_targets",@YES]];
    for (NSArray *group in groups) {
        BOOL archive = [group[2] boolValue], headed = NO;
        NSArray *rows = [volume[group[1]] isKindOfClass:NSArray.class] ? volume[group[1]] : @[];
        for (NSDictionary *v in rows) {
            if (![v isKindOfClass:NSDictionary.class] || ![v[@"path"] isKindOfClass:NSString.class]) continue;
            NSString *path = v[@"path"];
            if (![[path stringByDeletingLastPathComponent] isEqual:@"/Volumes"]) continue;
            if (archive && (![v[@"fs_type"] isEqual:@"smbfs"] || ![v[@"archive_only"] isEqual:@YES] ||
                            ![v[@"write_access_verified"] isEqual:@YES])) continue;
            if (!headed) {
                if (menu.numberOfItems) [menu addItem:NSMenuItem.separatorItem];
                NSMenuItem *header = [[NSMenuItem alloc] initWithTitle:group[0] action:NULL keyEquivalent:@""];
                header.enabled = NO;
                [menu addItem:header];
                headed = YES;
            }
            NSString *title = path.lastPathComponent, *room = v[@"avail_human"];
            if ([v[@"name"] isKindOfClass:NSString.class] && [v[@"name"] length]) title = v[@"name"];
            if (archive) room = [v[@"total_bytes"] longLongValue] > 0 ? [NSString stringWithFormat:@"%@ / %@，已用 %.0f%%",
                SCFmtBytes([v[@"avail_bytes"] longLongValue]), SCFmtBytes([v[@"total_bytes"] longLongValue]),
                [v[@"used_pct"] doubleValue]] : @"容量未知";
            NSMenuItem *entry = [[NSMenuItem alloc] initWithTitle:[NSString stringWithFormat:@"%@（%@, 剩 %@）", title,
                v[@"fs_type"] ?: @"", room ?: @""] action:NULL keyEquivalent:@""];
            entry.indentationLevel = 1;
            entry.representedObject = @{@"path":path,@"archive":@(archive)};
            [menu addItem:entry];
        }
    }
    return menu;
}

- (void)confirmAndOffloadItem:(NSDictionary *)item {
    if (!_resultIsLive || _isExecuting || _isScanning || _window.attachedSheet || !MPScanAllowsAction(item, @"move_external")) return;
    NSString *srcPath = item[@"path"] ?: @"";
    NSString *name = item[@"display_name"] ?: item[@"name"] ?: srcPath.lastPathComponent;
    NSString *sizeH = item[@"size_human"] ?: @"";
    NSDictionary *volume = [_currentResult[@"volume"] isKindOfClass:NSDictionary.class] ? _currentResult[@"volume"] : nil;
    NSMenu *targets = [self.class offloadMenuForVolume:volume];
    if (!srcPath.length || targets.numberOfItems == 0) {
        [self showTransientNotice:@"未检测到可用外接盘或 NAS"];
        return;
    }

    NSAlert *alert = [[NSAlert alloc] init];
    alert.alertStyle = NSAlertStyleInformational;
    alert.messageText = [NSString stringWithFormat:@"选择目标：%@（%@）", name, sizeH];
    alert.informativeText = [NSString stringWithFormat:@"%@\n\n原路径将失效，外部工程或脚本可能无法找到素材。请先核对引用。拷贝、校验并登记后，原件会移入废纸篓。\n\n选择 NAS 时只保存一份校验过的归档副本，原件保留在原处，不会释放本机空间。", srcPath];

    NSPopUpButton *volPop = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(0, 0, 380, 26) pullsDown:NO];
    volPop.autoenablesItems = NO;
    volPop.menu = targets;
    NSString *recVol = [item[@"recommended_volume"] isKindOfClass:NSString.class] ? item[@"recommended_volume"] : @"";
    NSMenuItem *chosen = nil;
    for (NSMenuItem *entry in targets.itemArray) {
        if (!entry.representedObject) continue;
        if (!chosen || [entry.representedObject[@"path"] isEqual:recVol]) chosen = entry;
    }
    [volPop selectItem:chosen];
    alert.accessoryView = volPop;
    [alert addButtonWithTitle:@"取消"];
    [alert addButtonWithTitle:@"开始校验搬移"];
    NSUInteger generation = _viewGeneration;

    __weak __typeof__(self) weakSelf = self;
    [alert beginSheetModalForWindow:_window completionHandler:^(NSModalResponse resp) {
        MPDiskScanWindowController *s = weakSelf;
        if (!s || resp != NSAlertSecondButtonReturn || generation != s->_viewGeneration || s->_isExecuting || s->_isScanning) return;
        [s->_quitAsked removeAllObjects];
        NSDictionary *target = volPop.selectedItem.representedObject;
        if (target) [s runOffloadItem:item targetVolume:target[@"path"] archive:[target[@"archive"] boolValue] displayName:name];
    }];
}

- (void)runOffloadItem:(NSDictionary *)item targetVolume:(NSString *)tvol archive:(BOOL)archive
          displayName:(NSString *)name {
    if (_isExecuting || _isScanning || !_resultIsLive || !MPScanAllowsAction(item, @"move_external") ||
        ![tvol isKindOfClass:NSString.class] || !tvol.isAbsolutePath) return;
    NSString *src = item[@"path"];
    NSString *py = [self resolvePythonPath];
    NSString *script = [self resolveScriptNamed:@"safe_executor.py"];
    if (!py || !script || ![item[@"identity"] isKindOfClass:NSDictionary.class]) {
        [self showTransientNotice:@"缺少执行程序或文件标识，请检查安装并重新扫描"];
        return;
    }
    NSData *data = [NSJSONSerialization dataWithJSONObject:item[@"identity"] options:0 error:NULL];
    NSString *ident = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    if (!ident.length) return;
    [self setExecuting:YES];
    _statusBar.hidden = NO;
    _backToRootBtn.hidden = YES;
    _progressBar.hidden = NO;
    _progressBar.doubleValue = 5.0;
    _statusLbl.stringValue = [NSString stringWithFormat:archive ? @"正在归档「%@」至 %@…" : @"正在搬移「%@」至 %@…",
                             name, tvol.lastPathComponent];
    [self layoutAll:_root.bounds.size];
    NSTask *task = [NSTask new];
    task.executableURL = [NSURL fileURLWithPath:py];
    if (!MPScanItemUnchanged(item)) {
        [self setExecuting:NO];
        _progressBar.hidden = YES;
        _statusLbl.stringValue = @"原件在确认期间发生变化，请重新扫描";
        [self layoutAll:_root.bounds.size];
        return;
    }
    NSMutableArray *arguments = [@[script, @"offload", @"--source", src, @"--target-volume", tvol,
                                    @"--identity", ident, @"--stream-progress"] mutableCopy];
    if ([item[@"is_dir"] boolValue]) [arguments addObject:@"--review-directory"];
    if (archive) [arguments addObjectsFromArray:@[@"--post-action",@"archive"]];
    task.arguments = arguments;
    _execTask = task;
    __weak __typeof__(self) weakSelf = self;
    MPLaunchJSONTask(task, nil, ^(NSDictionary *evt) {
        MPDiskScanWindowController *s = weakSelf;
        if (!s || s->_execTask != task || ![evt[@"event"] isEqual:@"progress"]) return;
        s->_progressBar.doubleValue = [evt[@"percent"] doubleValue];
        s->_statusLbl.stringValue = evt[@"message"] ?: @"";
    }, ^(NSDictionary *d, NSString *problem) {
        MPDiskScanWindowController *s = weakSelf;
        if (!s || s->_execTask != task) return;
        s->_execTask = nil;
        s->_progressBar.hidden = YES;
        BOOL ok = !problem && [d[@"ok"] boolValue];
        void (^report)(NSString *) = ^(NSString *hint) {
            [s setExecuting:NO];
            if (ok) {
                s->_doneStatuses[src] = [d[@"archive_only"] boolValue] ? @"仅归档副本" : @"已搬外接盘";
                [s->_selectedPaths removeObject:src];
                [s updateBatchBar];
                [s->_listDocView syncVisible];
                if ([s->_review.mode isEqual:@"move"]) [s->_review reload];
                s->_statusLbl.stringValue = d[@"warning"] ?: [NSString stringWithFormat:@"已校验 %@ 个文件并搬移到 %@",
                                                               d[@"verified_sha256_count"], d[@"destination"]];
            } else {
                s->_statusLbl.stringValue = [NSString stringWithFormat:@"搬移中断，%@", problem ?: d[@"error"] ?: @"未完成"];
            }
            s->_statusLbl.toolTip = [NSString stringWithFormat:@"%@\n%@", s->_statusLbl.stringValue, d[@"destination"] ?: @""];
            [s layoutAll:s->_root.bounds.size];
            if (hint) [s showQuitHint:hint];
        };
        /* Once a destination was chosen, copying may have begun. That outcome needs a person. */
        if (ok || ![d[@"destination"] isEqual:@""] || !MPScanItemUnchanged(item)) report(nil);
        else [s offerQuitForPath:src kind:nil otherwise:report retry:^{
            [s setExecuting:NO];
            [s runOffloadItem:item targetVolume:tvol archive:archive displayName:name];
        }];
    });
}

#pragma mark - Actions: Configuration and Information

/* Fixed destinations only. Scan results choose a key and can never supply a URL. */
+ (nullable NSURL *)settingsURLForFixId:(id)fixId {
    NSDictionary<NSString *, NSString *> *panes = @{
        @"macos_software_update": @"x-apple.systempreferences:com.apple.Software-Update-Settings.extension",
        @"accessibility_effects": @"x-apple.systempreferences:com.apple.Accessibility-Settings.extension",
        @"spotlight_privacy": @"x-apple.systempreferences:com.apple.Spotlight-Settings.extension",
    };
    NSString *pane = [fixId isKindOfClass:NSString.class] ? panes[fixId] : nil;
    return pane ? [NSURL URLWithString:pane] : nil;
}

- (BOOL)openSettingsURL:(NSURL *)url {
    return [NSWorkspace.sharedWorkspace openURL:url];
}

- (void)handlePrescriptionAction:(NSDictionary *)pr {
    if (!_resultIsLive || _isScanning || _isExecuting) return;
    NSString *act = pr[@"action_type"] ?: @"";
    if ([act isEqualToString:@"open_settings"]) {
        NSURL *url = [self.class settingsURLForFixId:pr[@"fix_id"]];
        if (!url || ![self openSettingsURL:url]) {
            [self showTransientNotice:@"无法直接打开对应设置，请在系统设置中手动查找"];
        }
        return;
    }
    if ([act isEqualToString:@"open_trash"]) {
        NSString *tp = [NSHomeDirectory() stringByAppendingPathComponent:@".Trash"];
        [[NSWorkspace sharedWorkspace] openURL:[NSURL fileURLWithPath:tp isDirectory:YES]];
        return;
    }
    if ([act isEqualToString:@"run_cmd"]) {
        if (_window.attachedSheet) return;
        NSString *cmdId = [pr[@"fix_id"] isKindOfClass:NSString.class] ? pr[@"fix_id"] : @"";
        if (!cmdId.length) return;
        NSAlert *alert = [NSAlert new];
        alert.alertStyle = NSAlertStyleInformational;
        alert.messageText = [NSString stringWithFormat:@"运行官方清理：%@", pr[@"target_label"] ?: pr[@"title"] ?: cmdId];
        alert.informativeText = [NSString stringWithFormat:@"%@\n\n仅运行 MacPulse 白名单内的官方清理命令，不影响已安装软件与用户数据。", pr[@"detail"] ?: @""];
        [alert addButtonWithTitle:@"确认清理"];
        [alert addButtonWithTitle:@"取消"];
        NSUInteger generation = _viewGeneration;
        __weak __typeof__(self) weakSelf = self;
        long long expectedBytes = [pr[@"estimated_save_bytes"] longLongValue];
        [alert beginSheetModalForWindow:_window completionHandler:^(NSModalResponse resp) {
            MPDiskScanWindowController *s = weakSelf;
            if (!s || resp != NSAlertFirstButtonReturn || generation != s->_viewGeneration ||
                s->_isExecuting || s->_isScanning || !s->_resultIsLive) return;
            [s runFix:pr args:@[@"run-cmd", @"--cmd-id", cmdId, @"--expected-bytes", [NSString stringWithFormat:@"%lld", expectedBytes]]
              busyMsg:[NSString stringWithFormat:@"正在执行：%@…", pr[@"target_label"] ?: cmdId]];
        }];
        return;
    }
    // Reversible preference changes name no disk and have their own wording.
    BOOL revert = [act isEqualToString:@"revert_fix"], tweak = [pr[@"fix_id"] isEqual:@"ds_dont_write_network_stores"];
    if (tweak && (revert || [act isEqualToString:@"apply_fix"])) {
        if (_window.attachedSheet) return;
        NSAlert *alert = [NSAlert new];
        alert.messageText = revert ? @"恢复 .DS_Store 的原设置？" : @"停止在网络盘写入 .DS_Store？";
        alert.informativeText = revert ? @"将写回启用前备份的原值。需要重新登录后生效。" :
            @"只影响网络盘，本机文件夹不变。访达将不再保存网络文件夹的图标位置和视图方式。原值会先备份，可随时恢复。需要重新登录后生效，不会重启访达。";
        [alert addButtonWithTitle:revert ? @"恢复" : @"确认"];
        [alert addButtonWithTitle:@"取消"];
        NSUInteger generation = _viewGeneration;
        __weak __typeof__(self) weakSelf = self;
        [alert beginSheetModalForWindow:_window completionHandler:^(NSModalResponse resp) {
            MPDiskScanWindowController *s = weakSelf;
            if (!s || resp != NSAlertFirstButtonReturn || generation != s->_viewGeneration ||
                s->_isExecuting || s->_isScanning || !s->_resultIsLive) return;
            [s runFix:pr args:@[revert ? @"revert-fix" : @"apply-fix",@"--fix-id",pr[@"fix_id"]]
              busyMsg:@"正在更新设置…"];
        }];
        return;
    }
    if ([act isEqualToString:@"apply_fix"]) {
        if (_window.attachedSheet) return;
        NSString *fixId = pr[@"fix_id"];
        NSString *tvol = pr[@"target_volume"];
        if (![fixId isKindOfClass:NSString.class] || !fixId.length ||
            ![tvol isKindOfClass:NSString.class] || !tvol.isAbsolutePath) {
            [self showTransientNotice:@"修复方案缺少有效目标卷，请连接外接盘后重新扫描"];
            return;
        }
        NSAlert *alert = [[NSAlert alloc] init];
        alert.alertStyle = NSAlertStyleInformational;
        alert.messageText = [NSString stringWithFormat:@"应用治本配置：%@", pr[@"target_label"] ?: fixId];
        alert.informativeText = [NSString stringWithFormat:@"%@\n\n目标外接盘：%@\n（涉及配置文件的修改都会自动生成 .macpulse.bak 原版备份）", pr[@"detail"] ?: @"", tvol];
        [alert addButtonWithTitle:@"确认应用"];
        [alert addButtonWithTitle:@"取消"];

        NSUInteger generation = _viewGeneration;
        __weak __typeof__(self) weakSelf = self;
        [alert beginSheetModalForWindow:_window completionHandler:^(NSModalResponse resp) {
            MPDiskScanWindowController *s = weakSelf;
            if (!s || resp != NSAlertFirstButtonReturn || generation != s->_viewGeneration ||
                s->_isExecuting || s->_isScanning || !s->_resultIsLive) return;
            [s runFix:pr args:@[ @"apply-fix", @"--fix-id", fixId, @"--target-volume", tvol ]
              busyMsg:[NSString stringWithFormat:@"正在应用治本修复：%@…", pr[@"target_label"] ?: fixId]];
        }];
    }
}

- (void)runFix:(NSDictionary *)pr args:(NSArray<NSString *> *)execArgs busyMsg:(NSString *)busyMsg {
    if (!_resultIsLive) return;
    __weak __typeof__(self) weakSelf = self;
    [self runHelper:@"safe_executor.py" args:execArgs input:nil busyMsg:busyMsg done:^(NSDictionary *obj, NSString *problem) {
        if (!problem) [weakSelf settlePrescription:pr outcome:obj];
        [weakSelf showTransientNotice:problem ?: obj[@"message"] ?:
            [NSString stringWithFormat:@"执行完成，主盘可用空间增加 %@，当前可用 %@",
             obj[@"reclaimed_human"] ?: @"0 B", obj[@"free_after_human"] ?: @""]];
    }];
}

/* done receives a problem unless the helper reported ok. */
- (void)runHelper:(NSString *)name args:(NSArray<NSString *> *)args input:(NSDictionary *)input
          busyMsg:(NSString *)busyMsg done:(void (^)(NSDictionary *obj, NSString *problem))done {
    NSString *py = [self resolvePythonPath];
    NSString *script = [self resolveScriptNamed:name];
    if (_isExecuting || _isScanning) return;
    if (!py || !script) { [self showTransientNotice:@"找不到本机辅助程序"]; return; }
    NSTask *task = [NSTask new];
    task.executableURL = [NSURL fileURLWithPath:py];
    task.arguments = [@[script] arrayByAddingObjectsFromArray:args];
    BOOL status = [args.firstObject isEqual:@"context-status"];
    if (status) {
        if (_contextTask) return;
        _contextTask = task;
        [self updateAdvisorControls];
    } else {
        [self setExecuting:YES];
        _statusBar.hidden = NO;
        _progressBar.hidden = YES;
        _statusLbl.stringValue = busyMsg;
        [self layoutAll:_root.bounds.size];
        _execTask = task;
    }
    __weak __typeof__(self) weakSelf = self;
    MPLaunchJSONTask(task, input, nil, ^(NSDictionary *obj, NSString *problem) {
        MPDiskScanWindowController *s = weakSelf;
        if (!s) return;
        if (status) {
            if (s->_contextTask != task) return;
            s->_contextTask = nil;
            [s updateAdvisorControls];
            if (!s->_contextBtn.enabled || s->_window.attachedSheet) return;
        } else {
            if (s->_execTask != task) return;
            s->_execTask = nil;
            [s setExecuting:NO];
        }
        done(obj, [obj[@"ok"] isEqual:@YES] ? problem : problem ?: SCText(obj[@"error"]) ?: @"执行未完成");
    });
}

#pragma mark - Research permissions and personal memory

/* Never use the copy of context_consent from a scan to change current permissions. */
- (NSMenu *)contextMenuForStatus:(NSDictionary *)status {
    NSDictionary *consent = SCDictionary(status[@"consent"]);
    NSDictionary *sources = SCDictionary(consent[@"sources"]);
    if (!consent || (consent[@"sources"] && !sources)) return nil;
    NSArray *permissions = @[
        @[@"allow_project_discovery", @"允许发现本机项目与标题"],
        @[@"allow_session_read", @"允许按需读取会话片段"],
        @[@"allow_cloud_summary", @"允许发送脱敏摘要给云模型"],
        @[@"allow_mcp_context", @"允许向外部 MCP 暴露关联计数"]];
    NSArray *providers = @[@[@"antigravity", @"Antigravity"], @[@"codex", @"Codex"],
                           @[@"claude", @"Claude Code"], @[@"session_mesh", @"SessionMesh"]];
    NSMenu *menu = [[NSMenu alloc] initWithTitle:@"调研"];
    NSMenu *sub = [[NSMenu alloc] initWithTitle:@"会话数据源"];
    for (NSMenu *group in @[menu, sub]) {
        BOOL source = group == sub;
        for (NSArray *pair in (source ? providers : permissions)) {
            id flag = (source ? sources : consent)[pair[0]];
            if (flag && CFGetTypeID((__bridge CFTypeRef)flag) != CFBooleanGetTypeID()) return nil;
            NSMenuItem *item = [group addItemWithTitle:pair[1] action:@selector(toggleConsent:) keyEquivalent:@""];
            item.identifier = pair[0];
            item.tag = source;
            item.representedObject = consent;
            item.target = self;
            item.state = [flag boolValue] ? NSControlStateValueOn : NSControlStateValueOff;
        }
    }
    [menu addItem:NSMenuItem.separatorItem];
    [menu addItemWithTitle:sub.title action:NULL keyEquivalent:@""].submenu = sub;
    [menu addItem:NSMenuItem.separatorItem];
    NSMenuItem *preview = [menu addItemWithTitle:@"预览发送给 AI 的脱敏画像…" action:@selector(previewContext:) keyEquivalent:@""];
    preview.target = self;
    preview.representedObject = status[@"outbound_preview"];
    NSMenuItem *manage = [menu addItemWithTitle:@"查看/管理个人记忆…" action:@selector(manageMemories:) keyEquivalent:@""];
    manage.target = self;
    manage.representedObject = SCArray(status[@"memories"]);
    [menu addItem:NSMenuItem.separatorItem];
    [menu addItemWithTitle:@"清除全部上下文索引缓存" action:@selector(clearContextIndex:) keyEquivalent:@""].target = self;
    return menu;
}

- (void)presentContextMenu:(NSMenu *)menu {
    if (_window.isKeyWindow)
        [menu popUpMenuPositioningItem:nil atLocation:NSMakePoint(0, NSHeight(_contextBtn.bounds)+4) inView:_contextBtn];
}

- (void)showContextMenu {
    if (!_contextBtn.enabled || _window.attachedSheet) return;
    __weak typeof(self) weakSelf = self;
    NSUInteger generation = _viewGeneration;
    [self runHelper:@"smart_disk_scan.py" args:@[@"context-status"] input:nil busyMsg:@"正在读取调研授权…"
               done:^(NSDictionary *obj, NSString *problem) {
        typeof(self) s = weakSelf;
        if (!s || s->_viewGeneration != generation) return;
        NSMenu *menu = problem ? nil : [s contextMenuForStatus:obj];
        if (!menu) { [s showTransientNotice:problem ?: @"调研授权配置无效，未更改授权"]; return; }
        [s presentContextMenu:menu];
    }];
}

- (void)toggleConsent:(NSMenuItem *)item {
    NSMutableDictionary *consent = [item.representedObject mutableCopy];
    NSMutableDictionary *flags = consent;
    if (item.tag) {
        flags = [consent[@"sources"] mutableCopy] ?: [NSMutableDictionary dictionary];
        consent[@"sources"] = flags;
    }
    NSString *key = item.identifier;
    NSNumber *next = item.state == NSControlStateValueOn ? @NO : @YES;
    flags[key] = next;
    BOOL source = item.tag != 0;
    __weak typeof(self) weakSelf = self;
    [self runHelper:@"smart_disk_scan.py" args:@[@"context-consent", @"--json-stdin"] input:consent
            busyMsg:@"正在保存授权…" done:^(NSDictionary *obj, NSString *problem) {
        NSDictionary *saved = SCDictionary(obj[@"consent"]);
        if (source) saved = SCDictionary(saved[@"sources"]);
        [weakSelf showTransientNotice:problem ?: ([saved[key] isEqual:next] ? @"调研授权已更新" : @"未能核实授权，请重新打开调研菜单")];
    }];
}

- (void)presentContextAlert:(NSAlert *)alert completion:(void (^)(NSModalResponse))completion {
    /* AppKit queues the second confirmation while the memory picker closes. */
    NSUInteger generation = _viewGeneration;
    __weak typeof(self) weakSelf = self;
    [alert beginSheetModalForWindow:_window completionHandler:^(NSModalResponse response) {
        typeof(self) s = weakSelf;
        if (s && generation == s->_viewGeneration && completion) completion(response);
    }];
}

static NSString *SCJSONText(id value) {
    if (!value || ![NSJSONSerialization isValidJSONObject:value]) return nil;
    NSData *data = [NSJSONSerialization dataWithJSONObject:value
        options:NSJSONWritingPrettyPrinted | NSJSONWritingSortedKeys | NSJSONWritingWithoutEscapingSlashes error:NULL];
    return data ? [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] : nil;
}

- (void)previewContext:(NSMenuItem *)item {
    NSAlert *alert = [NSAlert new];
    alert.messageText = @"发送给 AI 的脱敏画像";
    alert.informativeText = @"仅预览当前授权下的内容。打开此窗口不会发送数据。";
    [alert addButtonWithTitle:@"关闭"];
    NSScrollView *scroll = SCReadingPane(NSMakeSize(490, 260), alert.messageText);
    id preview = item.representedObject;
    [(NSTextView *)scroll.documentView setString:SCText(preview) ?: SCJSONText(preview) ?: @"暂无可发送的画像"];
    alert.accessoryView = scroll;
    [self presentContextAlert:alert completion:nil];
}

- (void)manageMemories:(NSMenuItem *)item {
    NSAlert *alert = [NSAlert new];
    alert.messageText = @"个人记忆";
    alert.informativeText = @"选择要撤销的偏好。更改记忆不会移动或删除文件。";
    [alert addButtonWithTitle:@"关闭"];
    NSButton *revoke = [alert addButtonWithTitle:@"撤销所选"];
    NSButton *clear = [alert addButtonWithTitle:@"清空全部…"];
    NSView *panel = [[NSView alloc] initWithFrame:NSMakeRect(0,0,500,250)];
    NSPopUpButton *picker = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(0,220,500,26) pullsDown:NO];
    picker.accessibilityLabel = @"选择要撤销的个人记忆";
    NSScrollView *scroll = SCReadingPane(NSMakeSize(500,210), @"已记录的个人偏好");
    NSMutableArray *entries = [NSMutableArray array];
    for (id value in SCArray(item.representedObject)) {
        NSDictionary *row = SCDictionary(value);
        NSString *path = SCText(row[@"display_path"]) ?: SCText(row[@"path"]) ?: SCText(row[@"canonical_path"]);
        if (!path || [row[@"status"] isEqual:@"revoked"]) continue;
        NSString *title = [NSString stringWithFormat:@"%lu. %@  ·  %@", (unsigned long)entries.count+1,
                           SCIntentTitle(row[@"intent"]) ?: @"已记录", path];
        NSString *note = SCText(row[@"note"]);
        [entries addObject:note ? [NSString stringWithFormat:@"%@\n    %@", title, note] : title];
        NSString *identifier = SCText(row[@"id"]);
        if (!identifier.length || [identifier hasPrefix:@"-"]) continue;
        [picker addItemWithTitle:title];
        picker.lastItem.representedObject = identifier;
    }
    picker.enabled = revoke.enabled = picker.numberOfItems > 0;
    clear.enabled = [SCArray(item.representedObject) count] > 0;
    [(NSTextView *)scroll.documentView setString:entries.count ? [entries componentsJoinedByString:@"\n\n"] : @"暂无个人记忆"];
    [panel addSubview:picker];
    [panel addSubview:scroll];
    alert.accessoryView = panel;
    __weak typeof(self) weakSelf = self;
    [self presentContextAlert:alert completion:^(NSModalResponse response) {
        NSString *identifier = picker.selectedItem.representedObject;
        if (response == NSAlertThirdButtonReturn) [weakSelf confirmPurgeMemories:YES];
        if (response != NSAlertSecondButtonReturn || !identifier.length) return;
        [weakSelf runHelper:@"smart_disk_scan.py" args:@[@"memory", @"--action", @"revoke", @"--id", identifier, @"--confirmed"]
                      input:nil busyMsg:@"正在撤销偏好…" done:^(NSDictionary *obj, NSString *problem) {
            [weakSelf showTransientNotice:problem ?: @"已撤销所选偏好"];
        }];
    }];
}

- (void)clearContextIndex:(NSMenuItem *)sender { [self confirmPurgeMemories:NO]; }

- (void)confirmPurgeMemories:(BOOL)personal {
    NSAlert *alert = [NSAlert new];
    alert.alertStyle = NSAlertStyleWarning;
    alert.messageText = personal ? @"清空全部个人记忆？" : @"清除全部上下文索引缓存？";
    alert.informativeText = personal ? @"所有偏好都将被永久移除。原文件和上下文索引不受影响。" :
        @"清除后需重新建立索引。原始会话、个人记忆和调研授权将保留。";
    [alert addButtonWithTitle:@"取消"];
    [alert addButtonWithTitle:personal ? @"清空全部记忆" : @"清除索引缓存"];
    __weak typeof(self) weakSelf = self;
    [self presentContextAlert:alert completion:^(NSModalResponse response) {
        if (response != NSAlertSecondButtonReturn) return;
        NSArray *args = personal ? @[@"memory", @"--action", @"purge", @"--confirmed"] : @[@"context-purge"];
        [weakSelf runHelper:@"smart_disk_scan.py" args:args input:nil busyMsg:@"正在清除…" done:^(NSDictionary *obj, NSString *problem) {
            [weakSelf showTransientNotice:problem ?: (personal ? @"已清空个人记忆" : @"已清除上下文索引缓存")];
        }];
    }];
}

#pragma mark - Export & Follow-Up Q&A

- (NSMenu *)exportMenu {
    NSMenu *menu = [NSMenu new];
    [menu addItemWithTitle:@"导出 Markdown 报告…" action:@selector(exportMarkdownReport) keyEquivalent:@""].target = self;
    NSMenuItem *bundle = [menu addItemWithTitle:@"导出脱敏诊断包…" action:@selector(exportDiagnosticBundle) keyEquivalent:@""];
    bundle.target = self;
    bundle.toolTip = @"只读汇总扫描结果与系统状态，已去除账号名、密钥和链接参数，供其他 Agent 接手分析";
    return menu;
}

- (void)showExportMenu {
    [self.exportMenu popUpMenuPositioningItem:nil atLocation:NSMakePoint(0, _exportBtn.bounds.size.height + 4) inView:_exportBtn];
}

/* The file keeps the extension of what is written into it. */
- (NSSavePanel *)savePanelTitled:(NSString *)title name:(NSString *)name extension:(NSString *)extension {
    NSDateFormatter *df = [NSDateFormatter new];
    df.timeZone = [NSTimeZone timeZoneWithName:@"Asia/Shanghai"];
    df.dateFormat = @"yyyyMMdd_HHmm";
    NSSavePanel *sp = [NSSavePanel savePanel];
    sp.title = title;
    sp.nameFieldStringValue = [NSString stringWithFormat:@"MacPulse_%@_%@.%@", name, [df stringFromDate:[NSDate date]], extension];
    sp.canCreateDirectories = YES;
    /* AppKit has loaded this class. Naming it here would add a framework to every link line. */
    UTType *type = [NSClassFromString(@"UTType") typeWithFilenameExtension:extension];
    if (type) sp.allowedContentTypes = @[type];
    sp.allowsOtherFileTypes = NO;
    return sp;
}

- (void)exportDiagnosticBundle {
    if (!_currentResult || _isScanning || _isExecuting || _window.attachedSheet) return;
    NSSavePanel *sp = [self savePanelTitled:@"导出脱敏诊断包 (.json)" name:@"诊断包" extension:@"json"];
    NSUInteger generation = _viewGeneration;
    __weak __typeof__(self) weakSelf = self;
    [sp beginSheetModalForWindow:_window completionHandler:^(NSModalResponse resp) {
        MPDiskScanWindowController *s = weakSelf;
        if (!s || resp != NSModalResponseOK || !sp.URL.path.length ||
            generation != s->_viewGeneration || s->_isExecuting || s->_isScanning) return;
        [s writeDiagnosticBundle:sp.URL];
    }];
}

- (void)writeDiagnosticBundle:(NSURL *)url {
    __weak __typeof__(self) weakSelf = self;
    [self runHelper:@"smart_disk_scan.py" args:@[@"diag-bundle",@"--out",url.path,@"--scan-file",@"-"] input:_currentResult
            busyMsg:@"正在生成脱敏诊断包…" done:^(NSDictionary *obj, NSString *problem) {
        (void)obj;
        [weakSelf showTransientNotice:problem ?: @"诊断包已导出，转交前请再核对一遍内容"];
        if (!problem) [weakSelf revealFile:url];
    }];
}

- (void)revealFile:(NSURL *)url {
    [NSWorkspace.sharedWorkspace activateFileViewerSelectingURLs:@[url]];
}

- (void)exportMarkdownReport {
    if (!_currentResult || _isScanning || _isExecuting || _window.attachedSheet) return;
    NSDictionary *snapshot = _currentResult;
    NSSavePanel *sp = [self savePanelTitled:[NSString stringWithFormat:@"导出 MacPulse%@ 扫盘报告 (.md)", self.versionSuffix]
                                       name:@"扫盘报告" extension:@"md"];
    __weak __typeof__(self) weakSelf = self;
    [sp beginSheetModalForWindow:_window completionHandler:^(NSModalResponse resp) {
        if (resp != NSModalResponseOK || !sp.URL.path.length) return;
        NSURL *url = sp.URL;
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY,0), ^{
            NSError *error = nil;
            BOOL written = [MPScanMarkdown(snapshot) writeToURL:url atomically:YES encoding:NSUTF8StringEncoding error:&error];
            dispatch_async(dispatch_get_main_queue(), ^{
                if (!written) { [weakSelf showTransientNotice:error.localizedDescription ?: @"报告导出失败"]; return; }
                [weakSelf showTransientNotice:@"报告已导出"];
                [NSWorkspace.sharedWorkspace activateFileViewerSelectingURLs:@[url]];
            });
        });
    }];
}

- (void)updateAdvisorControls {
    BOOL ready = !_isExecuting && !_isScanning && !_isAsking;
    _contextBtn.enabled = ready && !_contextTask;
    _contextBtn.title = _contextTask ? @"读取中…" : @"🧠 调研 ▾";
    _qaSendBtn.enabled = ready;
    for (MPScanPillButton *chip in _qaChips) chip.enabled = ready;
    _memoryChoice.enabled = _rememberBtn.enabled = ready && _pendingMemories.count > 0;
}

- (void)updateQuestions {
    NSDictionary *stats = SCDictionary(_currentResult[@"stats"]);
    NSDictionary *context = SCDictionary(_currentResult[@"context_profile"]);
    BOOL recent = [context[@"session_count"] isKindOfClass:NSNumber.class] && [context[@"session_count"] integerValue] > 0;
    BOOL protected = [stats[@"protected_count"] isKindOfClass:NSNumber.class] && [stats[@"protected_count"] integerValue] > 0;
    NSArray *questions = @[
        recent ? @"怎样保留最近活跃的项目并腾出空间？" : @"怎么不动现役项目稳妥腾出空间？",
        protected ? @"哪些受保护大目录里有可清子缓存？" : @"哪些大目录里有可再生的缓存？",
        _currentDrillPath.length ? @"这个目录最近 7 天增长最多的是什么？" : @"最近 7 天增长最多的是什么？"];
    for (NSUInteger i = 0; i < _qaChips.count; ++i) _qaChips[i].title = questions[i];
}

- (void)askShortcutAtIndex:(NSUInteger)i {
    if (i >= _qaChips.count || !_qaChips[i].enabled) return;
    _qaInput.stringValue = _qaChips[i].title;
    [self submitFollowUpQuestion];
}

static BOOL SCMemoryCandidate(NSString *path, NSString *intent, NSString *note) {
    if (!SCIntentTitle(intent) || ![path isKindOfClass:NSString.class] ||
        !([path hasPrefix:@"/"] || [path hasPrefix:@"~/"]) ||
        (note && ![note isKindOfClass:NSString.class])) return NO;
    return [path rangeOfCharacterFromSet:NSCharacterSet.controlCharacterSet].location == NSNotFound &&
           (!note || [note rangeOfString:@"\0"].location == NSNotFound);
}

- (void)setMemorySuggestions:(NSArray *)suggestions {
    [_memoryChoice removeAllItems];
    NSMutableArray *valid = [NSMutableArray array];
    for (id value in SCArray(suggestions)) {
        NSDictionary *row = SCDictionary(value);
        NSString *intent = row[@"intent"] ?: row[@"proposed_intent"];
        NSString *note = row[@"note"] ?: row[@"reason"];
        NSString *path = row[@"path"];
        if (!SCMemoryCandidate(path, intent, note) || [path containsString:@"[redacted]"]) continue;
        [valid addObject:@{@"path":path, @"intent":intent, @"note":note ?: @""}];
        [_memoryChoice addItemWithTitle:[NSString stringWithFormat:@"%lu · %@", (unsigned long)valid.count, SCIntentTitle(intent)]];
    }
    _pendingMemories = [valid copy];
    BOOL wasHidden = _memoryBar.hidden;
    _memoryBar.hidden = !valid.count;
    [self showMemorySuggestion];
    [self updateAdvisorControls];
    if (wasHidden != _memoryBar.hidden) [self layoutAll:_root.bounds.size];
}

- (NSDictionary *)selectedMemorySuggestion {
    NSUInteger index = (NSUInteger)_memoryChoice.indexOfSelectedItem;
    return index < _pendingMemories.count ? _pendingMemories[index] : nil;
}

- (void)showMemorySuggestion {
    NSDictionary *row = self.selectedMemorySuggestion;
    NSTextView *text = _memoryDetail.documentView;
    text.string = row ? [NSString stringWithFormat:@"%@\n%@", row[@"path"], SCText(row[@"note"]) ?: @"仅记录偏好，不更改文件"] : @"";
    [text scrollRangeToVisible:NSMakeRange(0,0)];
    _rememberBtn.accessibilityHelp = row ? [NSString stringWithFormat:@"%@，%@", SCIntentTitle(row[@"intent"]), text.string] : nil;
}

- (void)confirmMemorySuggestion {
    if (!_rememberBtn.enabled || _memoryBar.hidden || !_qaAnswerVisible || _tabs.selectedSegment != 3) return;
    NSDictionary *row = self.selectedMemorySuggestion;
    if (row) [self rememberPath:row[@"path"] intent:row[@"intent"] note:row[@"note"] ?: @"" suggestion:row];
}

/* Only a row menu selection or the explicit confirmation button reaches this method. */
- (void)rememberPath:(NSString *)path intent:(NSString *)intent note:(NSString *)note suggestion:(NSDictionary *)suggestion {
    if (_isExecuting || _isScanning || !SCMemoryCandidate(path,intent,note)) return;
    NSMutableArray *args = [@[@"memory", @"--action", @"set", @"--path", path, @"--intent", intent] mutableCopy];
    if ([note hasPrefix:@"-"]) [args addObject:[@"--note=" stringByAppendingString:note]];
    else [args addObjectsFromArray:@[@"--note", note ?: @""]];
    [args addObject:@"--confirmed"];
    __weak typeof(self) weakSelf = self;
    [self runHelper:@"smart_disk_scan.py" args:args input:nil busyMsg:@"正在保存个人偏好…" done:^(NSDictionary *obj, NSString *problem) {
        typeof(self) s = weakSelf;
        if (!s) return;
        if (problem) { [s showTransientNotice:problem]; return; }
        if (suggestion && [s->_pendingMemories indexOfObjectIdenticalTo:suggestion] != NSNotFound) {
            NSMutableArray *remaining = [s->_pendingMemories mutableCopy];
            [remaining removeObject:suggestion];
            [s setMemorySuggestions:remaining];
        }
        BOOL unlockedTrash = NO;
        BOOL (^canUnlock)(NSDictionary *) = ^BOOL(NSDictionary *cand) {
            return [cand isKindOfClass:NSDictionary.class] && [cand[@"path"] isEqual:path] &&
                   ![cand[@"tier"] isEqual:@"protected"] &&
                   [SCDictionary(cand[@"safety"])[@"hard_protected"] isEqual:@NO] &&
                   [cand[@"partial"] isEqual:@NO] && ![cand[@"is_package"] boolValue] && !MPScanPackagePath(path) &&
                   [cand[@"identity"] isKindOfClass:NSDictionary.class];
        };
        if ([intent isEqual:@"confirmed_obsolete"] && s->_resultIsLive && !s->_doneStatuses[path] && ![s isPathKept:path]) {
            NSMutableArray *topItems = [SCArray(s->_currentResult[@"items"]) mutableCopy];
            for (NSUInteger idx = 0; idx < topItems.count && !unlockedTrash; ++idx) {
                NSDictionary *it = topItems[idx];
                if (![it isKindOfClass:NSDictionary.class]) continue;
                if (canUnlock(it)) {
                    NSMutableDictionary *updated = [it mutableCopy];
                    updated[@"user_reviewed_trashable"] = @YES;
                    topItems[idx] = [updated copy];
                    NSMutableDictionary *nextRes = [s->_currentResult mutableCopy];
                    nextRes[@"items"] = [topItems copy];
                    s->_currentResult = [nextRes copy];
                    if (!s->_selectableByPath[path]) {
                        s->_selectableByPath[path] = topItems[idx];
                        ++s->_eligibleCount;
                        s->_eligibleBytes += [updated[@"physical_bytes"] longLongValue];
                    }
                    unlockedTrash = YES;
                    break;
                }
                NSArray *subs = SCArray(it[@"sub_items"]);
                for (NSUInteger sidx = 0; sidx < subs.count; ++sidx) {
                    NSDictionary *sub = subs[sidx];
                    if (!canUnlock(sub)) continue;
                    NSMutableArray *nextSubs = [subs mutableCopy];
                    NSMutableDictionary *updatedSub = [sub mutableCopy];
                    updatedSub[@"user_reviewed_trashable"] = @YES;
                    nextSubs[sidx] = [updatedSub copy];
                    NSMutableDictionary *updatedTop = [it mutableCopy];
                    updatedTop[@"sub_items"] = [nextSubs copy];
                    topItems[idx] = [updatedTop copy];
                    NSMutableDictionary *nextRes = [s->_currentResult mutableCopy];
                    nextRes[@"items"] = [topItems copy];
                    s->_currentResult = [nextRes copy];
                    if (!s->_selectableByPath[path]) {
                        s->_selectableByPath[path] = nextSubs[sidx];
                        ++s->_eligibleCount;
                        s->_eligibleBytes += [updatedSub[@"physical_bytes"] longLongValue];
                    }
                    unlockedTrash = YES;
                    break;
                }
            }
            if (unlockedTrash) {
                [s rebuildItemList];
                [s updateBatchBar];
            }
        }
        [s showTransientNotice:unlockedTrash
            ? [NSString stringWithFormat:@"已标记「%@」为确认已废弃，现可点击「废纸篓…」移入废纸篓", path.lastPathComponent]
            : [NSString stringWithFormat:@"已记住「%@」的偏好 · %@，文件未改动", path.lastPathComponent, SCIntentTitle(intent)]];
    }];
}

/* Cards have no required display keys. Prefer the human-readable fields and
 * retain additional measurements from newer helpers in a stable order. */
static NSString *SCVerifiedFacts(id cards) {
    NSMutableArray *lines = [NSMutableArray array];
    NSArray *headings = @[@"title", @"label", @"finding", @"fact", @"summary", @"text"];
    NSDictionary *labels = @{@"path":@"路径", @"source":@"来源", @"value":@"数值", @"evidence":@"依据",
                             @"counter_evidence":@"反证", @"detail":@"详情", @"status":@"状态",
                             @"target":@"对象", @"tool":@"探针", @"physical_bytes":@"占用", @"used_bytes":@"已用",
                             @"avail_bytes":@"可用", @"immediate_reclaim_bytes":@"可立即释放"};
    for (id value in SCArray(cards)) {
        NSDictionary *card = SCDictionary(value);
        if (!card.count) continue;
        NSMutableOrderedSet *keys = [NSMutableOrderedSet orderedSetWithArray:headings];
        [keys addObjectsFromArray:[card.allKeys sortedArrayUsingSelector:@selector(compare:)]];
        NSMutableArray *parts = [NSMutableArray array];
        for (NSString *key in keys) {
            id v = card[key];
            if (!v || v == NSNull.null || [@[@"kind", @"id", @"item_id", @"turn", @"event"] containsObject:key]) continue;
            NSString *text = SCText(v);
            if ([v isKindOfClass:NSNumber.class]) {
                text = [key hasSuffix:@"_bytes"] ? SCFmtBytes([v longLongValue]) : [v stringValue];
            } else if (!text) text = SCJSONText(v);
            if (!text.length) continue;
            NSString *label = labels[key] ?: ([headings containsObject:key] ? nil : key);
            [parts addObject:label ? [NSString stringWithFormat:@"%@  %@", label, text] : text];
        }
        if (parts.count) [lines addObject:[@"•  " stringByAppendingString:[parts componentsJoinedByString:@"   ·   "]]];
    }
    return lines.count ? [@"\n\n已核验事实\n" stringByAppendingString:[lines componentsJoinedByString:@"\n"]] : @"";
}

- (BOOL)control:(NSControl *)control textView:(NSTextView *)textView doCommandBySelector:(SEL)commandSelector {
    if (control == _qaInput && commandSelector == @selector(insertNewline:)) {
        [self submitFollowUpQuestion];
        return YES;
    }
    return NO;
}

- (void)submitFollowUpQuestion {
    if (_isAsking || _isExecuting || _isScanning) return;
    if (!_currentResult || !_exportBtn.enabled) {
        [self showTransientNotice:@"请先完成扫描"];
        return;
    }
    if (!_resultIsLive) { [self showTransientNotice:@"请先重新扫描，再核对依赖"]; return; }
    NSString *model = [self selectedModelId];
    if ([model isEqualToString:@"rules-only"]) {
        [self showTransientNotice:@"离线模式不联网。使用 AI 顾问前，请先选择在线模型。"];
        return;
    }
    NSString *q = [_qaInput.stringValue stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (!q.length) return;

    NSString *py = [self resolvePythonPath];
    NSString *script = [self resolveScriptNamed:@"smart_disk_scan.py"];
    if (!py || !script) { [self showTransientNotice:@"找不到本机辅助程序"]; return; }

    _isAsking = YES;
    [self setMemorySuggestions:nil];
    _qaSendBtn.title = @"取证中…";
    [_traceLines removeAllObjects];
    _traceExpanded = YES;
    _traceToggleBtn.title = @"收起轨迹";
    _qaAnswerVisible = YES;
    _qaAnswerText.string = [NSString stringWithFormat:@"提问：%@\n\n正在分析当前扫描结果…", q];
    [_qaAnswerText scrollRangeToVisible:NSMakeRange(0,0)];
    [self layoutAll:_root.bounds.size];

    NSTask *task = [NSTask new];
    task.executableURL = [NSURL fileURLWithPath:py];
    /* The question goes through stdin. Arguments are visible to every process on this Mac. */
    task.arguments = @[script, @"ask", @"--scan-file", @"-", @"--model", model, @"--stream-progress"];
    _askTask = task;
    __weak __typeof__(self) weakSelf = self;
    MPLaunchJSONTask(task, @{@"snapshot": _currentResult, @"question": q}, ^(NSDictionary *evt) {
        typeof(self) s = weakSelf;
        if (!s || s->_askTask != task) return;
        if ([evt[@"event"] isEqual:@"agent_trace"]) [s appendAgentTraceEvent:evt];
        if ([evt[@"event"] isEqual:@"progress"] && [evt[@"message"] isKindOfClass:NSString.class])
            s->_qaAnswerText.string = [NSString stringWithFormat:@"提问  %@\n\n%@",q,evt[@"message"]];
    }, ^(NSDictionary *obj, NSString *problem) {
        MPDiskScanWindowController *s = weakSelf;
        if (!s || s->_askTask != task) return;
        s->_isAsking = NO;
        s->_askTask = nil;
        s->_qaSendBtn.title = @"问 AI";
        [s updateAdvisorControls];
        NSString *(^text)(NSString *) = ^NSString *(NSString *key) {
            NSString *v = [obj[key] isKindOfClass:NSString.class] ? obj[key] : @"";
            return [v stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        };
        NSString *answer = text(@"answer"), *error = text(@"error"), *used = text(@"model_used");
        if (!problem && [obj[@"ok"] isEqual:@YES]) {
            s->_qaAnswerText.string = [NSString stringWithFormat:@"探针取证 · %@  /  本机安全规则核定\n%@%@",
                                       used.length ? used : model, answer, SCVerifiedFacts(obj[@"verified_cards"])];
            [s setMemorySuggestions:obj[@"pending_memory_suggestions"]];
            [s layoutAll:s->_root.bounds.size];
            [s->_qaAnswerText scrollRangeToVisible:NSMakeRange(0,0)];
            if ([s->_qaInput.stringValue isEqual:q]) s->_qaInput.stringValue = @"";
            return;
        }
        if (!error.length) error = problem ?: @"未知错误";
        /* The question stays in the field, so that it can be sent again. */
        s->_qaAnswerText.string = [obj[@"partial"] isEqual:@YES] && answer.length
            ? [NSString stringWithFormat:@"⚠️ 分析中断，以下仅为已核实的部分结果\n%@\n\n%@%@", error, answer, SCVerifiedFacts(obj[@"verified_cards"])]
            : [NSString stringWithFormat:@"提问失败，%@", error];
    });
}

@end
