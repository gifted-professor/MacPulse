/*
 * MacPulse v3.0 — Native AppKit Agentic Disk Optimizer Cockpit.
 *
 * Upgraded per Gemini 4 Carbon's architectural review:
 *   - 100% Zero-Gap APFS Holographic Ledger Bar (System/VM, Safe, Review,
 *     Protected, Long-Tail, Snapshots/TCC, Free — 0 B closure error)
 *   - Live streaming Multi-Turn Agent Investigation Trace ("Agent 侦察现场")
 *   - Preliminary instant-render frame before Turn 2 LLM finishes
 *   - Root-Cause Prescription Strip (one-click AE Disk Cache & screencapture fixes)
 *   - Surgical Sub-Item Dissection rendered cleanly inside black-box parent cards
 *   - Batch Checkboxes + Live "瘦身模拟器" (current free -> projected free GB)
 *   - One-Click Atomic External Drive Offload (ditto + SHA-256 verify + ledger)
 *   - Whitelisted Official Cleanup CLI Executor + Interactive Gemini Q&A
 *
 * Pure AppKit + QuartzCore (zero SwiftUI/Combine/Metal, zero idle footprint when closed).
 */
#import "MPDiskScanWindowController.h"
#import <QuartzCore/QuartzCore.h>
#include <math.h>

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
    if ([tier isEqualToString:@"safe"])      return @"可放心清";
    if ([tier isEqualToString:@"review"])    return @"建议确认";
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

static NSTextField *SCMakeLabel(NSFont *font, NSColor *color, NSTextAlignment align, BOOL wraps) {
    NSTextField *tf = [[NSTextField alloc] initWithFrame:NSZeroRect];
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
@end

@implementation MPScanFlippedView
- (BOOL)isFlipped { return YES; }
- (void)layout {
    [super layout];
    if (_onLayout) _onLayout(self.bounds.size);
}
@end

@interface MPScanPillButton : NSView
@property (nonatomic, copy) NSString *title;
@property (nonatomic, strong) NSColor *tintColor;
@property (nonatomic, assign) BOOL filled;
@property (nonatomic, assign) BOOL enabled;
@property (nonatomic, copy, nullable) void (^onClick)(void);
@end

@implementation MPScanPillButton {
    NSTextField *_label;
    BOOL _hover;
    BOOL _pressed;
    NSTrackingArea *_tracking;
}

- (instancetype)initWithTitle:(NSString *)title tint:(NSColor *)tint filled:(BOOL)filled {
    if ((self = [super initWithFrame:NSZeroRect])) {
        self.wantsLayer = YES;
        self.layer.cornerRadius = 7.5;
        self.layer.cornerCurve = kCACornerCurveContinuous;
        _title = [title copy];
        _tintColor = tint;
        _filled = filled;
        _enabled = YES;
        _label = SCMakeLabel(SC_Font(10.5, filled ? NSFontWeightSemibold : NSFontWeightMedium),
                             filled ? [NSColor whiteColor] : tint,
                             NSTextAlignmentCenter, NO);
        _label.stringValue = title;
        [self addSubview:_label];
        [self refreshStyle];
    }
    return self;
}

- (BOOL)isFlipped { return YES; }
- (void)setTitle:(NSString *)title { _title = [title copy]; _label.stringValue = title ?: @""; }
- (void)setTintColor:(NSColor *)tintColor { _tintColor = tintColor; [self refreshStyle]; }
- (void)setEnabled:(BOOL)enabled { _enabled = enabled; self.alphaValue = enabled ? 1.0 : 0.42; [self refreshStyle]; }

- (void)layout {
    [super layout];
    CGFloat h = self.bounds.size.height;
    _label.frame = NSMakeRect(5, floor((h - 14.0) * 0.5), MAX(0, self.bounds.size.width - 10), 14.0);
}

- (void)refreshStyle {
    NSColor *bg, *bd, *fg;
    if (_filled) {
        bg = [_tintColor colorWithAlphaComponent:(_pressed ? 0.95 : (_hover ? 0.88 : 0.78))];
        bd = [_tintColor colorWithAlphaComponent:0.95];
        fg = [NSColor whiteColor];
    } else {
        bg = [_tintColor colorWithAlphaComponent:(_pressed ? 0.28 : (_hover ? 0.21 : 0.11))];
        bd = [_tintColor colorWithAlphaComponent:(_hover ? 0.58 : 0.30)];
        fg = _hover ? [NSColor whiteColor] : _tintColor;
    }
    self.layer.backgroundColor = bg.CGColor;
    self.layer.borderColor = bd.CGColor;
    self.layer.borderWidth = 0.8;
    _label.textColor = fg;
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
    if (NSPointInRect(p, self.bounds) && _onClick) _onClick();
}
@end

/* ========================================================================== */
/* 100% Zero-Gap APFS Holographic Ledger Bar                                   */
/* ========================================================================== */

@interface MPLedgerBarView : NSView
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
        self.wantsLayer = YES;
        self.layer.cornerRadius = 11.0;
        self.layer.cornerCurve = kCACornerCurveContinuous;
        self.layer.backgroundColor = SC_W(0.055).CGColor;
        self.layer.borderColor = SC_W(0.10).CGColor;
        self.layer.borderWidth = 0.7;

        _segLayers = [NSMutableArray array];
        _headerLeft = SCMakeLabel(SC_Font(11.0, NSFontWeightSemibold), SC_W(0.90), NSTextAlignmentLeft, NO);
        _headerLeft.stringValue = @"100% APFS 容器全息对账";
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
        _legendLbl.stringValue = @"启动扫描后按 系统/VM · 可清缓存 · 可外移 · 保护核心 · 长尾 · 快照/盲区 · 可用 100% 闭合对账";
        [self addSubview:_legendLbl];
    }
    return self;
}

- (BOOL)isFlipped { return YES; }

- (void)updateWithLedger:(nullable NSDictionary *)ledger {
    _ledger = ledger;
    if (!ledger) return;

    NSString *totalH = ledger[@"total_human"] ?: @"";
    NSString *usedH = ledger[@"used_human"] ?: @"";
    NSString *freeH = ledger[@"free_human"] ?: @"";
    NSString *errH = ledger[@"closure_error_human"] ?: @"0 B";
    _headerLeft.stringValue = [NSString stringWithFormat:@"100%% APFS 容器空间对账（已用 %@ / %@ · 可用 %@）", usedH, totalH, freeH];
    _headerRight.stringValue = [NSString stringWithFormat:@"闭环误差 %@", errH];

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
    for (CALayer *l in _segLayers) [l removeFromSuperlayer];
    [_segLayers removeAllObjects];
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
    for (NSUInteger i = 0; i < segs.count; i++) {
        NSDictionary *s = segs[i];
        double b = [s[@"bytes"] doubleValue];
        if (b <= 0) continue;
        CGFloat segW = (i == segs.count - 1) ? MAX(0, barW - x) : MAX(2.0, (CGFloat)(b / total) * barW);
        if (x + segW > barW) segW = MAX(0, barW - x);
        CALayer *l = [CALayer layer];
        l.backgroundColor = SCLedgerColor(s[@"key"] ?: @"").CGColor;
        l.frame = CGRectMake(x, 0, MAX(0, segW - 1.0), barH);
        [_barTrack.layer addSublayer:l];
        [_segLayers addObject:l];
        x += segW;
    }
    [CATransaction commit];
}
@end

/* ========================================================================== */
/* Filter KPI Card                                                             */
/* ========================================================================== */

@interface MPScanFilterCard : NSView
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
    BOOL _hover;
    NSTrackingArea *_tracking;
}

- (instancetype)initWithKey:(NSString *)key title:(NSString *)title accent:(NSColor *)accent {
    if ((self = [super initWithFrame:NSZeroRect])) {
        self.wantsLayer = YES;
        self.layer.cornerRadius = 10.0;
        self.layer.cornerCurve = kCACornerCurveContinuous;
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
- (BOOL)isFlipped { return YES; }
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
    NSColor *bg = _selected ? [_accentColor colorWithAlphaComponent:0.16] : SC_W(_hover ? 0.09 : 0.052);
    NSColor *bd = _selected ? [_accentColor colorWithAlphaComponent:0.65] : SC_W(_hover ? 0.18 : 0.09);
    self.layer.backgroundColor = bg.CGColor;
    self.layer.borderColor = bd.CGColor;
    self.layer.borderWidth = _selected ? 1.1 : 0.7;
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
- (void)mouseExited:(NSEvent *)event { _hover = NO; [self refreshStyle]; }
- (void)mouseUp:(NSEvent *)event {
    NSPoint p = [self convertPoint:event.locationInWindow fromView:nil];
    if (NSPointInRect(p, self.bounds) && _onClick) _onClick(_filterKey);
}
@end

/* ========================================================================== */
/* Surgical Item Card (with Checkboxes + Nested Agent Sub-Items)               */
/* ========================================================================== */

@interface MPCheckToggleTarget : NSObject
@property (nonatomic, copy) NSString *path;
@property (nonatomic, copy) void (^onToggle)(NSString *path, BOOL checked);
- (void)toggled:(NSButton *)sender;
@end

@implementation MPCheckToggleTarget
- (void)toggled:(NSButton *)sender {
    if (_onToggle) _onToggle(_path, sender.state == NSControlStateValueOn);
}
@end

@interface MPScanItemCard : NSView
@property (nonatomic, strong) NSMutableArray<MPCheckToggleTarget *> *toggleTargets;
- (instancetype)initWithItem:(NSDictionary *)item
                       width:(CGFloat)width
                doneStatuses:(NSDictionary<NSString *, NSString *> *)doneStatuses
               selectedPaths:(NSSet<NSString *> *)selectedPaths
              onToggleSelect:(void (^)(NSString *path, BOOL selected))onToggleSelect
                    onReveal:(void (^)(NSString *path))onReveal
                     onDrill:(void (^)(NSString *path))onDrill
                     onTrash:(void (^)(NSDictionary *item))onTrash
                   onOffload:(void (^)(NSDictionary *item))onOffload
                    onRunCmd:(void (^)(NSDictionary *item))onRunCmd;
@end

@implementation MPScanItemCard

- (BOOL)isFlipped { return YES; }

- (instancetype)initWithItem:(NSDictionary *)item
                       width:(CGFloat)width
                doneStatuses:(NSDictionary<NSString *, NSString *> *)doneStatuses
               selectedPaths:(NSSet<NSString *> *)selectedPaths
              onToggleSelect:(void (^)(NSString *path, BOOL selected))onToggleSelect
                    onReveal:(void (^)(NSString *path))onReveal
                     onDrill:(void (^)(NSString *path))onDrill
                     onTrash:(void (^)(NSDictionary *item))onTrash
                   onOffload:(void (^)(NSDictionary *item))onOffload
                    onRunCmd:(void (^)(NSDictionary *item))onRunCmd {
    if ((self = [super initWithFrame:NSMakeRect(0, 0, width, 110)])) {
        _toggleTargets = [NSMutableArray array];
        self.wantsLayer = YES;
        self.layer.cornerRadius = 11.0;
        self.layer.cornerCurve = kCACornerCurveContinuous;

        NSString *path = [item[@"path"] isKindOfClass:[NSString class]] ? item[@"path"] : @"";
        NSString *doneTag = path.length ? doneStatuses[path] : nil;
        BOOL isDone = (doneTag.length > 0);

        self.layer.backgroundColor = SC_W(isDone ? 0.032 : 0.056).CGColor;
        self.layer.borderColor = SC_W(0.095).CGColor;
        self.layer.borderWidth = 0.7;

        NSString *tier = [item[@"tier"] isKindOfClass:[NSString class]] ? item[@"tier"] : @"review";
        NSColor *accent = isDone ? SC_W(0.35) : SCTierColor(tier);
        NSString *name = [item[@"display_name"] isKindOfClass:[NSString class]] ? item[@"display_name"] : @"未知目录";
        NSString *cat = [item[@"category"] isKindOfClass:[NSString class]] ? item[@"category"] : @"";
        NSString *sizeHuman = [item[@"size_human"] isKindOfClass:[NSString class]] ? item[@"size_human"] : @"";
        NSString *dispPath = [item[@"display_path"] isKindOfClass:[NSString class]] ? item[@"display_path"] : path;
        NSString *what = [item[@"what_is_it"] isKindOfClass:[NSString class]] ? item[@"what_is_it"] : @"";
        NSString *why = [item[@"why_safe_or_not"] isKindOfClass:[NSString class]] ? item[@"why_safe_or_not"] : @"";
        NSString *safeCmdId = [item[@"safe_cmd_id"] isKindOfClass:[NSString class]] ? item[@"safe_cmd_id"] : @"";
        NSString *cmdDisp = [item[@"action_command"] isKindOfClass:[NSString class]] ? item[@"action_command"] : @"";
        BOOL isDir = [item[@"is_dir"] boolValue];
        BOOL canTrash = [item[@"can_trash"] boolValue] && !isDone;
        BOOL canOffload = [item[@"can_offload"] boolValue] && !isDone;
        NSInteger fileCount = [item[@"file_count"] integerValue];
        NSInteger ageDays = [item[@"newest_age_days"] integerValue];

        NSDictionary *safety = [item[@"safety"] isKindOfClass:[NSDictionary class]] ? item[@"safety"] : @{};
        BOOL hardProtected = [safety[@"hard_protected"] boolValue];
        NSArray *launchdRefs = [safety[@"launchd_refs"] isKindOfClass:[NSArray class]] ? safety[@"launchd_refs"] : @[];
        NSArray *symlinkRefs = [safety[@"symlink_refs"] isKindOfClass:[NSArray class]] ? safety[@"symlink_refs"] : @[];
        NSArray *activeProcs = [safety[@"active_procs"] isKindOfClass:[NSArray class]] ? safety[@"active_procs"] : @[];
        if (hardProtected) { canTrash = NO; canOffload = NO; }

        const CGFloat padL = 15.0;
        const CGFloat padR = 13.0;
        const CGFloat contentW = MAX(200.0, width - padL - padR);
        CGFloat y = 10.0;

        /* Row 1: Optional Checkbox + Tier badge + Name + Category + Size */
        CGFloat rxLeft = padL;
        if (canTrash) {
            NSButton *chk = [NSButton checkboxWithTitle:@"" target:nil action:nil];
            chk.controlSize = NSControlSizeSmall;
            chk.state = [selectedPaths containsObject:path] ? NSControlStateValueOn : NSControlStateValueOff;
            chk.frame = NSMakeRect(rxLeft, y + 1, 18, 18);
            MPCheckToggleTarget *t = [[MPCheckToggleTarget alloc] init];
            t.path = path;
            t.onToggle = onToggleSelect;
            chk.target = t;
            chk.action = @selector(toggled:);
            [_toggleTargets addObject:t];
            [self addSubview:chk];
            rxLeft += 20.0;
        }

        NSTextField *badge = SCMakeLabel(SC_Font(9.5, NSFontWeightSemibold), accent, NSTextAlignmentCenter, NO);
        badge.stringValue = isDone ? doneTag : SCTierLabel(tier);
        badge.wantsLayer = YES;
        badge.layer.cornerRadius = 5.0;
        badge.layer.backgroundColor = [accent colorWithAlphaComponent:0.16].CGColor;
        CGFloat badgeW = isDone ? 72.0 : 52.0;
        badge.frame = NSMakeRect(rxLeft, y + 1.5, badgeW, 16.0);
        [self addSubview:badge];

        NSTextField *sizeLbl = SCMakeLabel(SC_Rounded(14.5, NSFontWeightBold),
                                           isDone ? SC_W(0.42) : [NSColor whiteColor],
                                           NSTextAlignmentRight, NO);
        sizeLbl.stringValue = sizeHuman;
        sizeLbl.frame = NSMakeRect(width - padR - 86, y - 1, 86, 20);
        [self addSubview:sizeLbl];

        NSString *titleStr = cat.length ? [NSString stringWithFormat:@"%@  ·  %@", name, cat] : name;
        NSTextField *titleLbl = SCMakeLabel(SC_Font(13.0, NSFontWeightSemibold),
                                            isDone ? SC_W(0.46) : [NSColor whiteColor],
                                            NSTextAlignmentLeft, NO);
        titleLbl.stringValue = titleStr;
        titleLbl.frame = NSMakeRect(rxLeft + badgeW + 8, y, MAX(80, width - padR - 92 - (rxLeft + badgeW + 8)), 19);
        [self addSubview:titleLbl];
        y += 22.0;

        /* Row 2: Path + metadata + safety badges */
        NSMutableString *meta = [NSMutableString stringWithFormat:@"%@  ·  %ld 个文件  ·  %@",
                                 dispPath, (long)fileCount,
                                 ageDays == 0 ? @"今天更新" : [NSString stringWithFormat:@"%ld 天前更新", (long)ageDays]];
        if (launchdRefs.count > 0) [meta appendString:@"  ·  🔒 LaunchAgent护栏"];
        else if (symlinkRefs.count > 0) [meta appendString:@"  ·  🔗 软链保护"];
        else if (hardProtected) [meta appendString:@"  ·  🔒 核心保护"];
        if (activeProcs.count > 0) [meta appendString:@"  ·  ⚡ 运行中"];

        NSTextField *metaLbl = SCMakeLabel(SC_Mono(10.0, NSFontWeightRegular), SC_W(0.52), NSTextAlignmentLeft, NO);
        metaLbl.stringValue = meta;
        metaLbl.toolTip = dispPath;
        metaLbl.frame = NSMakeRect(padL, y, contentW, 14);
        [self addSubview:metaLbl];
        y += 17.0;

        /* Row 3 & 4: What + Why */
        NSFont *bodyFont = SC_Font(11.5, NSFontWeightRegular);
        NSString *whatLine = [NSString stringWithFormat:@"这是什么：%@", what];
        CGFloat whatH = SCMeasureTextHeight(whatLine, bodyFont, contentW);
        NSTextField *whatLbl = SCMakeLabel(bodyFont, SC_W(isDone ? 0.42 : 0.86), NSTextAlignmentLeft, YES);
        whatLbl.stringValue = whatLine;
        whatLbl.frame = NSMakeRect(padL, y, contentW, whatH);
        [self addSubview:whatLbl];
        y += whatH + 3.0;

        NSString *whyLine = [NSString stringWithFormat:@"优化建议：%@", why];
        CGFloat whyH = SCMeasureTextHeight(whyLine, bodyFont, contentW);
        NSColor *whyColor = isDone ? SC_W(0.38)
            : ([tier isEqualToString:@"safe"] ? SC_RGB(0.62, 0.95, 0.78, 0.95)
               : ([tier isEqualToString:@"review"] ? SC_RGB(1.0, 0.88, 0.62, 0.95)
                  : SC_RGB(1.0, 0.70, 0.72, 0.92)));
        NSTextField *whyLbl = SCMakeLabel(bodyFont, whyColor, NSTextAlignmentLeft, YES);
        whyLbl.stringValue = whyLine;
        whyLbl.frame = NSMakeRect(padL, y, contentW, whyH);
        [self addSubview:whyLbl];
        y += whyH + 8.0;

        /* Row 5: Surgical Sub-Items (if Agent dissected this black-box directory!) */
        NSArray *subs = [item[@"sub_items"] isKindOfClass:[NSArray class]] ? item[@"sub_items"] : @[];
        if (subs.count > 0) {
            CGFloat subBoxY = y;
            NSView *subBox = [[MPScanFlippedView alloc] initWithFrame:NSZeroRect];
            subBox.wantsLayer = YES;
            subBox.layer.cornerRadius = 8.0;
            subBox.layer.backgroundColor = SC_RGB(0.10, 0.12, 0.22, 0.65).CGColor;
            subBox.layer.borderColor = SC_RGB(0.42, 0.62, 1.0, 0.22).CGColor;
            subBox.layer.borderWidth = 0.7;

            NSTextField *sh = SCMakeLabel(SC_Font(10.0, NSFontWeightSemibold), SC_RGB(0.66, 0.84, 1.0, 0.92), NSTextAlignmentLeft, NO);
            sh.stringValue = [NSString stringWithFormat:@"✦ Agent 外科拆解子项（共 %lu 项，已分离内部缓存与核心态）", (unsigned long)subs.count];
            sh.frame = NSMakeRect(10, 6, contentW - 20, 14);
            [subBox addSubview:sh];

            CGFloat sy = 24.0;
            for (NSDictionary *sub in subs) {
                if (![sub isKindOfClass:[NSDictionary class]]) continue;
                NSString *sp = [sub[@"path"] isKindOfClass:[NSString class]] ? sub[@"path"] : @"";
                NSString *sDoneTag = sp.length ? doneStatuses[sp] : nil;
                BOOL sDone = (sDoneTag.length > 0);
                NSString *sTier = [sub[@"tier"] isKindOfClass:[NSString class]] ? sub[@"tier"] : @"review";
                NSColor *sCol = sDone ? SC_W(0.38) : SCTierColor(sTier);
                BOOL sCanTrash = [sub[@"can_trash"] boolValue] && !sDone;
                BOOL sCanOffload = [sub[@"can_offload"] boolValue] && !sDone;

                CGFloat sx = 10.0;
                if (sCanTrash) {
                    NSButton *schk = [NSButton checkboxWithTitle:@"" target:nil action:nil];
                    schk.controlSize = NSControlSizeSmall;
                    schk.state = [selectedPaths containsObject:sp] ? NSControlStateValueOn : NSControlStateValueOff;
                    schk.frame = NSMakeRect(sx, sy + 2, 16, 16);
                    MPCheckToggleTarget *st = [[MPCheckToggleTarget alloc] init];
                    st.path = sp;
                    st.onToggle = onToggleSelect;
                    schk.target = st;
                    schk.action = @selector(toggled:);
                    [_toggleTargets addObject:st];
                    [subBox addSubview:schk];
                    sx += 19.0;
                }

                NSTextField *sb = SCMakeLabel(SC_Font(9.0, NSFontWeightSemibold), sCol, NSTextAlignmentCenter, NO);
                sb.stringValue = sDone ? sDoneTag : SCTierLabel(sTier);
                sb.wantsLayer = YES;
                sb.layer.cornerRadius = 4.0;
                sb.layer.backgroundColor = [sCol colorWithAlphaComponent:0.16].CGColor;
                sb.frame = NSMakeRect(sx, sy + 2.5, 48, 15);
                [subBox addSubview:sb];
                sx += 54.0;

                /* Right-side compact buttons for surgical sub-item */
                CGFloat brx = contentW - 10.0;
                if (sCanTrash) {
                    brx -= 54.0;
                    MPScanPillButton *bt = [[MPScanPillButton alloc] initWithTitle:@"废纸篓" tint:sCol filled:NO];
                    bt.frame = NSMakeRect(brx, sy + 1, 54, 18);
                    bt.onClick = ^{ if (onTrash) onTrash(sub); };
                    [subBox addSubview:bt];
                    brx -= 5.0;
                }
                if (sCanOffload) {
                    brx -= 62.0;
                    MPScanPillButton *bo = [[MPScanPillButton alloc] initWithTitle:@"搬外接盘" tint:SC_RGB(0.28, 0.78, 1.0, 1) filled:NO];
                    bo.frame = NSMakeRect(brx, sy + 1, 62, 18);
                    bo.onClick = ^{ if (onOffload) onOffload(sub); };
                    [subBox addSubview:bo];
                    brx -= 5.0;
                }
                if (sp.length) {
                    brx -= 44.0;
                    MPScanPillButton *bf = [[MPScanPillButton alloc] initWithTitle:@"访达" tint:SC_W(0.74) filled:NO];
                    bf.frame = NSMakeRect(brx, sy + 1, 44, 18);
                    bf.onClick = ^{ if (onReveal) onReveal(sp); };
                    [subBox addSubview:bf];
                    brx -= 6.0;
                }

                brx -= 64.0;
                NSTextField *ssz = SCMakeLabel(SC_Rounded(11.5, NSFontWeightBold), sDone ? SC_W(0.40) : [NSColor whiteColor], NSTextAlignmentRight, NO);
                ssz.stringValue = sub[@"size_human"] ?: @"";
                ssz.frame = NSMakeRect(brx, sy + 2, 62, 16);
                [subBox addSubview:ssz];

                NSString *sText = [NSString stringWithFormat:@"%@ — %@", sub[@"display_name"] ?: sub[@"name"] ?: @"", sub[@"what"] ?: @""];
                NSTextField *sl = SCMakeLabel(SC_Font(10.5, NSFontWeightRegular), sDone ? SC_W(0.42) : SC_W(0.84), NSTextAlignmentLeft, NO);
                sl.stringValue = sText;
                sl.toolTip = [NSString stringWithFormat:@"%@\n%@", sub[@"display_path"] ?: sp, sText];
                sl.frame = NSMakeRect(sx, sy + 2.5, MAX(60, brx - sx - 6), 15);
                [subBox addSubview:sl];

                sy += 24.0;
            }
            subBox.frame = NSMakeRect(padL, subBoxY, contentW, sy + 4.0);
            [self addSubview:subBox];
            y += subBox.frame.size.height + 8.0;
        }

        /* Row 6: Parent Action Bar */
        CGFloat btnX = width - padR;
        const CGFloat btnH = 22.0;

        if (canTrash) {
            CGFloat bw = 78.0;
            btnX -= bw;
            MPScanPillButton *bTrash = [[MPScanPillButton alloc] initWithTitle:@"移入废纸篓"
                                                                          tint:([tier isEqualToString:@"safe"] ? SC_RGB(0.22, 0.88, 0.58, 1) : SC_RGB(0.98, 0.72, 0.22, 1))
                                                                        filled:NO];
            bTrash.frame = NSMakeRect(btnX, y, bw, btnH);
            bTrash.onClick = ^{ if (onTrash) onTrash(item); };
            [self addSubview:bTrash];
            btnX -= 6.0;
        }

        if (canOffload) {
            CGFloat bw = 84.0;
            btnX -= bw;
            MPScanPillButton *bOff = [[MPScanPillButton alloc] initWithTitle:@"搬到外接盘"
                                                                        tint:SC_RGB(0.26, 0.78, 1.0, 1)
                                                                      filled:YES];
            bOff.frame = NSMakeRect(btnX, y, bw, btnH);
            bOff.toolTip = @"使用 ditto 跨盘拷贝 + SHA-256 完整性校验 + 回滚台账，再将原件安全移入废纸篓";
            bOff.onClick = ^{ if (onOffload) onOffload(item); };
            [self addSubview:bOff];
            btnX -= 6.0;
        }

        if (safeCmdId.length > 0 && !isDone) {
            CGFloat bw = 78.0;
            btnX -= bw;
            MPScanPillButton *bExec = [[MPScanPillButton alloc] initWithTitle:@"执行官方清理"
                                                                         tint:SC_RGB(0.32, 0.84, 0.96, 1)
                                                                       filled:NO];
            bExec.frame = NSMakeRect(btnX, y, bw, btnH);
            bExec.toolTip = cmdDisp;
            bExec.onClick = ^{ if (onRunCmd) onRunCmd(item); };
            [self addSubview:bExec];
            btnX -= 6.0;
        }

        if (isDir && !isDone && path.length > 0) {
            CGFloat bw = 66.0;
            btnX -= bw;
            MPScanPillButton *bDrill = [[MPScanPillButton alloc] initWithTitle:@"深入透视"
                                                                          tint:SC_RGB(0.68, 0.60, 1.0, 1)
                                                                        filled:NO];
            bDrill.frame = NSMakeRect(btnX, y, bw, btnH);
            bDrill.onClick = ^{ if (onDrill) onDrill(path); };
            [self addSubview:bDrill];
            btnX -= 6.0;
        }

        if (path.length > 0) {
            CGFloat bw = 66.0;
            btnX -= bw;
            MPScanPillButton *bRev = [[MPScanPillButton alloc] initWithTitle:@"访达查看" tint:SC_W(0.76) filled:NO];
            bRev.frame = NSMakeRect(btnX, y, bw, btnH);
            bRev.onClick = ^{ if (onReveal) onReveal(path); };
            [self addSubview:bRev];
        }

        if (cmdDisp.length > 0 && !isDone) {
            CGFloat cmdW = MAX(0, btnX - padL - 10);
            if (cmdW > 90) {
                NSTextField *cmdLbl = SCMakeLabel(SC_Mono(10.0, NSFontWeightRegular), SC_RGB(0.50, 0.84, 1.0, 0.85), NSTextAlignmentLeft, NO);
                cmdLbl.stringValue = [NSString stringWithFormat:@"官方命令: %@", cmdDisp];
                cmdLbl.frame = NSMakeRect(padL, y + 4, cmdW, 14);
                [self addSubview:cmdLbl];
            }
        }

        y += btnH + 10.0;
        self.frame = NSMakeRect(0, 0, width, y);

        CALayer *stripe = [CALayer layer];
        stripe.backgroundColor = accent.CGColor;
        stripe.cornerRadius = 1.75;
        stripe.frame = CGRectMake(5, 10, 3.5, MAX(20, y - 20));
        [self.layer addSublayer:stripe];
    }
    return self;
}
@end

/* ========================================================================== */
/* MPDiskScanWindowController (v3.0 Cockpit)                                   */
/* ========================================================================== */

@implementation MPDiskScanWindowController {
    NSWindow *_window;
    MPScanFlippedView *_root;
    CAGradientLayer *_bgTint;
    CAGradientLayer *_aura;

    /* Header */
    NSTextField *_titleLbl;
    NSTextField *_subLbl;
    NSPopUpButton *_volumePopup;
    NSMutableArray<NSString *> *_volumePaths;
    NSPopUpButton *_modelPopup;
    NSArray<NSString *> *_modelIds;
    MPScanPillButton *_scanBtn;
    MPScanPillButton *_exportBtn;

    /* Progress & drill bar */
    NSView *_statusBar;
    NSProgressIndicator *_progressBar;
    NSTextField *_statusLbl;
    MPScanPillButton *_backToRootBtn;

    /* 100% APFS Ledger Bar */
    MPLedgerBarView *_ledgerBar;

    /* Agent Live Investigation Trace Strip */
    NSView *_traceBox;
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
    NSView *_summaryBox;
    NSTextField *_headlineLbl;
    NSTextField *_summaryLbl;
    MPScanPillButton *_selectAllSafeBtn;

    /* Scrollable Items */
    NSScrollView *_scrollView;
    MPScanFlippedView *_listDocView;

    /* Bottom Batch Simulator Bar */
    NSView *_batchBar;
    NSTextField *_batchInfoLbl;
    MPScanPillButton *_batchTrashBtn;
    MPScanPillButton *_openTrashBtn;
    MPScanPillButton *_batchClearBtn;

    /* Bottom Gemini Q&A */
    NSView *_qaAnswerBox;
    NSScrollView *_qaAnswerScroll;
    NSTextView *_qaAnswerText;
    MPScanPillButton *_qaCloseBtn;
    BOOL _qaAnswerVisible;
    NSView *_qaBar;
    NSTextField *_qaInput;
    MPScanPillButton *_qaSendBtn;

    /* State & async subprocesses */
    NSDictionary *_currentResult;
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
    dispatch_queue_t _ioQueue;
    NSMutableData *_stdoutBuffer;
    NSMutableData *_execStdoutBuffer;
}

- (instancetype)initWithInitialVolume:(nullable NSString *)volumePath {
    if ((self = [super init])) {
        _ioQueue = dispatch_queue_create("com.giftedprofessor.macpulse.diskscan.io", DISPATCH_QUEUE_SERIAL);
        _doneStatuses = [NSMutableDictionary dictionary];
        _selectedPaths = [NSMutableSet set];
        _selectableByPath = [NSMutableDictionary dictionary];
        _traceLines = [NSMutableArray array];
        _activeFilter = @"all";
        _modelIds = @[
            @"agy/gemini-4-hydrogen",
            @"agy/gemini-4-neon",
            @"gemini-3.5-flash-lite",
            @"rules-only",
        ];
        [self buildWindow];
        [self populateVolumesSelecting:volumePath];
        [self loadCachedScanIfAvailable];
    }
    return self;
}

- (void)dealloc {
    [self cancelActiveTasks];
    _window.delegate = nil;
}

- (NSWindow *)window { return _window; }

#pragma mark - Build Window

- (void)buildWindow {
    NSRect frame = NSMakeRect(0, 0, 940, 740);
    _window = [[NSWindow alloc] initWithContentRect:frame
                                          styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable |
                                                    NSWindowStyleMaskMiniaturizable | NSWindowStyleMaskResizable |
                                                    NSWindowStyleMaskFullSizeContentView
                                            backing:NSBackingStoreBuffered
                                              defer:NO];
    _window.title = @"MacPulse AI 智能扫盘 v3.0";
    _window.titleVisibility = NSWindowTitleHidden;
    _window.titlebarAppearsTransparent = YES;
    _window.appearance = [NSAppearance appearanceNamed:NSAppearanceNameDarkAqua];
    _window.backgroundColor = [NSColor clearColor];
    _window.opaque = NO;
    _window.minSize = NSMakeSize(760, 600);
    _window.releasedWhenClosed = NO;
    _window.delegate = self;
    [_window center];

    NSVisualEffectView *vev = [[NSVisualEffectView alloc] initWithFrame:frame];
    vev.material = NSVisualEffectMaterialHUDWindow;
    vev.blendingMode = NSVisualEffectBlendingModeBehindWindow;
    vev.state = NSVisualEffectStateActive;
    vev.appearance = [NSAppearance appearanceNamed:NSAppearanceNameDarkAqua];
    vev.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    vev.wantsLayer = YES;

    _bgTint = [CAGradientLayer layer];
    _bgTint.colors = @[
        (id)SC_RGB(0.065, 0.075, 0.145, 0.86).CGColor,
        (id)SC_RGB(0.038, 0.045, 0.095, 0.94).CGColor,
    ];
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
    _titleLbl.stringValue = @"✦ AI 智能扫盘 v3.0";
    [_root addSubview:_titleLbl];

    _subLbl = SCMakeLabel(SC_Font(10.5, NSFontWeightRegular), SC_W(0.58), NSTextAlignmentLeft, NO);
    _subLbl.stringValue = @"多轮只读侦察 Agent · 100% APFS 闭环账本 · 治本处方与安全外移";
    [_root addSubview:_subLbl];

    _volumePopup = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
    _volumePopup.controlSize = NSControlSizeSmall;
    _volumePopup.font = SC_Font(11.0, NSFontWeightMedium);
    [_root addSubview:_volumePopup];

    _modelPopup = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
    _modelPopup.controlSize = NSControlSizeSmall;
    _modelPopup.font = SC_Font(11.0, NSFontWeightMedium);
    [_modelPopup addItemsWithTitles:@[
        @"Gemini 4 Hydrogen (推荐)",
        @"Gemini 4 Neon (深度)",
        @"Gemini 3.5 Flash-Lite (极速)",
        @"离线规则模式 (秒级)",
    ]];
    [_modelPopup selectItemAtIndex:0];
    [_root addSubview:_modelPopup];

    _scanBtn = [[MPScanPillButton alloc] initWithTitle:@"开始扫盘" tint:SC_RGB(0.16, 0.78, 0.92, 1) filled:YES];
    _scanBtn.onClick = ^{ [weakSelf handleScanButtonClick]; };
    [_root addSubview:_scanBtn];

    _exportBtn = [[MPScanPillButton alloc] initWithTitle:@"导出 MD" tint:SC_W(0.75) filled:NO];
    _exportBtn.enabled = NO;
    _exportBtn.onClick = ^{ [weakSelf exportMarkdownReport]; };
    [_root addSubview:_exportBtn];

    /* ---- Progress / drill / action bar ---- */
    _statusBar = [[MPScanFlippedView alloc] initWithFrame:NSZeroRect];
    _statusBar.wantsLayer = YES;
    _statusBar.layer.cornerRadius = 8.0;
    _statusBar.layer.backgroundColor = SC_W(0.055).CGColor;
    _statusBar.hidden = YES;
    [_root addSubview:_statusBar];

    _backToRootBtn = [[MPScanPillButton alloc] initWithTitle:@"← 返回全盘" tint:SC_RGB(0.68, 0.60, 1.0, 1) filled:NO];
    _backToRootBtn.hidden = YES;
    _backToRootBtn.onClick = ^{
        MPDiskScanWindowController *s = weakSelf; if (!s) return;
        s->_currentDrillPath = nil;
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

    /* ---- 100% APFS Ledger Bar ---- */
    _ledgerBar = [[MPLedgerBarView alloc] initWithFrame:NSZeroRect];
    [_root addSubview:_ledgerBar];

    /* ---- Agent Live Investigation Trace Strip ---- */
    _traceBox = [[MPScanFlippedView alloc] initWithFrame:NSZeroRect];
    _traceBox.wantsLayer = YES;
    _traceBox.layer.cornerRadius = 9.0;
    _traceBox.layer.backgroundColor = SC_RGB(0.14, 0.12, 0.28, 0.55).CGColor;
    _traceBox.layer.borderColor = SC_RGB(0.56, 0.48, 1.0, 0.28).CGColor;
    _traceBox.layer.borderWidth = 0.7;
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
    _rxBox.wantsLayer = YES;
    _rxBox.layer.cornerRadius = 10.0;
    _rxBox.layer.backgroundColor = SC_RGB(0.98, 0.70, 0.20, 0.09).CGColor;
    _rxBox.layer.borderColor = SC_RGB(0.98, 0.74, 0.26, 0.30).CGColor;
    _rxBox.layer.borderWidth = 0.75;
    _rxBox.hidden = YES;
    [_root addSubview:_rxBox];

    /* ---- KPI Filter Cards ---- */
    void (^onFilter)(NSString *) = ^(NSString *key) {
        MPDiskScanWindowController *s = weakSelf; if (!s) return;
        s->_activeFilter = key;
        [s updateFilterSelection];
        [s rebuildItemList];
    };
    _cardAll = [[MPScanFilterCard alloc] initWithKey:@"all" title:@"核心高占用项" accent:SC_RGB(0.36, 0.78, 1.0, 1)];
    _cardSafe = [[MPScanFilterCard alloc] initWithKey:@"safe" title:@"可放心清理" accent:SCTierColor(@"safe")];
    _cardReview = [[MPScanFilterCard alloc] initWithKey:@"review" title:@"建议确认 / 外移" accent:SCTierColor(@"review")];
    _cardProtected = [[MPScanFilterCard alloc] initWithKey:@"protected" title:@"保护禁删 (含拆解)" accent:SCTierColor(@"protected")];
    for (MPScanFilterCard *c in @[ _cardAll, _cardSafe, _cardReview, _cardProtected ]) {
        c.onClick = onFilter;
        [_root addSubview:c];
    }
    [self updateFilterSelection];

    /* ---- Summary Card ---- */
    _summaryBox = [[MPScanFlippedView alloc] initWithFrame:NSZeroRect];
    _summaryBox.wantsLayer = YES;
    _summaryBox.layer.cornerRadius = 10.0;
    _summaryBox.layer.backgroundColor = SC_RGB(0.14, 0.65, 0.85, 0.09).CGColor;
    _summaryBox.layer.borderColor = SC_RGB(0.22, 0.80, 0.96, 0.26).CGColor;
    _summaryBox.layer.borderWidth = 0.75;
    [_root addSubview:_summaryBox];

    _headlineLbl = SCMakeLabel(SC_Font(12.0, NSFontWeightSemibold), SC_RGB(0.62, 0.93, 1.0, 1), NSTextAlignmentLeft, NO);
    _headlineLbl.stringValue = @"点击右上角「开始扫盘」，由 Gemini Agent 自主解剖磁盘黑盒";
    [_summaryBox addSubview:_headlineLbl];

    _selectAllSafeBtn = [[MPScanPillButton alloc] initWithTitle:@"全选绿灯缓存" tint:SCTierColor(@"safe") filled:NO];
    _selectAllSafeBtn.hidden = YES;
    _selectAllSafeBtn.onClick = ^{ [weakSelf selectAllSafeItems]; };
    [_summaryBox addSubview:_selectAllSafeBtn];

    _summaryLbl = SCMakeLabel(SC_Font(11.0, NSFontWeightRegular), SC_W(0.84), NSTextAlignmentLeft, YES);
    _summaryLbl.stringValue = @"先在 12 秒内建立 100% APFS 闭合账本，再由 Gemini 多轮自主调用只读探针拆解大型黑盒目录并输出治本方案。";
    [_summaryBox addSubview:_summaryLbl];

    /* ---- Scrollable Item List ---- */
    _scrollView = [[NSScrollView alloc] initWithFrame:NSZeroRect];
    _scrollView.drawsBackground = NO;
    _scrollView.hasVerticalScroller = YES;
    _scrollView.autohidesScrollers = YES;
    _scrollView.borderType = NSNoBorder;
    _listDocView = [[MPScanFlippedView alloc] initWithFrame:NSMakeRect(0, 0, 880, 200)];
    _scrollView.documentView = _listDocView;
    [_root addSubview:_scrollView];

    /* ---- Batch Cleanup Simulator Bar ---- */
    _batchBar = [[MPScanFlippedView alloc] initWithFrame:NSZeroRect];
    _batchBar.wantsLayer = YES;
    _batchBar.layer.cornerRadius = 10.0;
    _batchBar.layer.backgroundColor = SC_RGB(0.12, 0.34, 0.24, 0.82).CGColor;
    _batchBar.layer.borderColor = SC_RGB(0.24, 0.88, 0.58, 0.52).CGColor;
    _batchBar.layer.borderWidth = 0.9;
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
        [s->_selectedPaths removeAllObjects];
        [s updateBatchBar];
        [s rebuildItemList];
    };
    [_batchBar addSubview:_batchClearBtn];

    /* ---- Bottom Gemini Q&A Answer Box ---- */
    _qaAnswerBox = [[MPScanFlippedView alloc] initWithFrame:NSZeroRect];
    _qaAnswerBox.wantsLayer = YES;
    _qaAnswerBox.layer.cornerRadius = 10.0;
    _qaAnswerBox.layer.backgroundColor = SC_RGB(0.16, 0.12, 0.30, 0.72).CGColor;
    _qaAnswerBox.layer.borderColor = SC_RGB(0.60, 0.50, 1.0, 0.40).CGColor;
    _qaAnswerBox.layer.borderWidth = 0.8;
    _qaAnswerBox.hidden = YES;
    [_root addSubview:_qaAnswerBox];

    _qaAnswerScroll = [[NSScrollView alloc] initWithFrame:NSZeroRect];
    _qaAnswerScroll.drawsBackground = NO;
    _qaAnswerScroll.hasVerticalScroller = YES;
    _qaAnswerScroll.autohidesScrollers = YES;
    _qaAnswerScroll.borderType = NSNoBorder;
    _qaAnswerText = [[NSTextView alloc] initWithFrame:NSMakeRect(0, 0, 740, 100)];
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

    /* ---- Bottom Q&A Input Bar ---- */
    _qaBar = [[MPScanFlippedView alloc] initWithFrame:NSZeroRect];
    _qaBar.wantsLayer = YES;
    _qaBar.layer.cornerRadius = 10.0;
    _qaBar.layer.backgroundColor = SC_W(0.065).CGColor;
    _qaBar.layer.borderColor = SC_W(0.12).CGColor;
    _qaBar.layer.borderWidth = 0.7;
    [_root addSubview:_qaBar];

    _qaInput = [[NSTextField alloc] initWithFrame:NSZeroRect];
    _qaInput.bezeled = NO;
    _qaInput.drawsBackground = NO;
    _qaInput.focusRingType = NSFocusRingTypeNone;
    _qaInput.font = SC_Font(12.0, NSFontWeightRegular);
    _qaInput.textColor = [NSColor whiteColor];
    _qaInput.placeholderString = @"向 Gemini 追问这次扫盘账本与黑盒拆解结果（回车发送）";
    _qaInput.delegate = self;
    [_qaBar addSubview:_qaInput];

    _qaSendBtn = [[MPScanPillButton alloc] initWithTitle:@"问 Gemini" tint:SC_RGB(0.62, 0.52, 1.0, 1) filled:YES];
    _qaSendBtn.onClick = ^{ [weakSelf submitFollowUpQuestion]; };
    [_qaBar addSubview:_qaSendBtn];

    [self layoutAll:frame.size];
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
    rx -= 176.0; _modelPopup.frame = NSMakeRect(rx, y + 4, 176, 22); rx -= 8.0;
    rx -= 118.0; _volumePopup.frame = NSMakeRect(rx, y + 4, 118, 22);

    CGFloat leftW = MAX(180.0, rx - pad - 10.0);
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

    /* 100% APFS Ledger Bar */
    _ledgerBar.frame = NSMakeRect(pad, y, innerW, 63.0);
    y += 70.0;

    /* Agent Trace Strip */
    if (!_traceBox.hidden) {
        _traceToggleBtn.frame = NSMakeRect(innerW - 72, 4, 64, 19);
        _traceHeaderLbl.frame = NSMakeRect(11, 6, MAX(120, innerW - 92), 15);
        if (_traceExpanded && _traceBodyLbl.stringValue.length > 0) {
            CGFloat th = MIN(105.0, SCMeasureTextHeight(_traceBodyLbl.stringValue, _traceBodyLbl.font, innerW - 22));
            _traceBodyLbl.hidden = NO;
            _traceBodyLbl.frame = NSMakeRect(11, 26, innerW - 22, th);
            _traceBox.frame = NSMakeRect(pad, y, innerW, 26 + th + 7);
        } else {
            _traceBodyLbl.hidden = YES;
            _traceBox.frame = NSMakeRect(pad, y, innerW, 27);
        }
        y += _traceBox.frame.size.height + 7.0;
    }

    /* Root-Cause Prescription Strip */
    if (!_rxBox.hidden) {
        CGFloat rxH = _rxBox.frame.size.height;
        if (rxH < 24) rxH = 30;
        _rxBox.frame = NSMakeRect(pad, y, innerW, rxH);
        y += rxH + 7.0;
    }

    /* 4 KPI Filter Cards */
    const CGFloat cardGap = 8.0;
    const CGFloat cardW = floor((innerW - 3 * cardGap) / 4.0);
    const CGFloat cardH = 49.0;
    NSArray<MPScanFilterCard *> *cards = @[ _cardAll, _cardSafe, _cardReview, _cardProtected ];
    for (NSUInteger i = 0; i < cards.count; i++) {
        CGFloat w = (i == cards.count - 1) ? (innerW - i * (cardW + cardGap)) : cardW;
        cards[i].frame = NSMakeRect(pad + i * (cardW + cardGap), y, w, cardH);
    }
    y += cardH + 8.0;

    /* Summary card */
    CGFloat sumTextW = innerW - 24.0;
    CGFloat sumH = MIN(56.0, SCMeasureTextHeight(_summaryLbl.stringValue, _summaryLbl.font, sumTextW));
    CGFloat boxH = 8 + 18 + 3 + sumH + 8;
    _summaryBox.frame = NSMakeRect(pad, y, innerW, boxH);
    _selectAllSafeBtn.frame = NSMakeRect(innerW - 96, 6, 86, 20);
    _headlineLbl.frame = NSMakeRect(12, 8, MAX(120, innerW - (_selectAllSafeBtn.hidden ? 24 : 114)), 17);
    _summaryLbl.frame = NSMakeRect(12, 28, sumTextW, sumH);
    y += boxH + 8.0;

    /* Bottom Q&A Bar */
    const CGFloat qaBarH = 36.0;
    CGFloat bottomY = sz.height - pad - qaBarH;
    _qaBar.frame = NSMakeRect(pad, bottomY, innerW, qaBarH);
    _qaSendBtn.frame = NSMakeRect(innerW - 86, 6, 78, 24);
    _qaInput.frame = NSMakeRect(12, 8, MAX(120, innerW - 108), 20);

    CGFloat scrollBottom = bottomY - 8.0;

    /* Collapsible Q&A Answer */
    if (_qaAnswerVisible) {
        const CGFloat ansH = 122.0;
        CGFloat ansY = scrollBottom - ansH;
        _qaAnswerBox.hidden = NO;
        _qaAnswerBox.frame = NSMakeRect(pad, ansY, innerW, ansH);
        _qaCloseBtn.frame = NSMakeRect(innerW - 54, 7, 46, 20);
        _qaAnswerScroll.frame = NSMakeRect(6, 6, innerW - 66, ansH - 12);
        scrollBottom = ansY - 8.0;
    } else {
        _qaAnswerBox.hidden = YES;
    }

    /* Batch Simulator Bar (appears whenever items are checked!) */
    if (!_batchBar.hidden) {
        const CGFloat bH = 38.0;
        CGFloat bY = scrollBottom - bH;
        _batchBar.frame = NSMakeRect(pad, bY, innerW, bH);
        CGFloat bx = innerW - 10.0;
        bx -= 68.0; _batchClearBtn.frame = NSMakeRect(bx, 7, 68, 24); bx -= 6.0;
        bx -= 78.0; _openTrashBtn.frame = NSMakeRect(bx, 7, 78, 24); bx -= 6.0;
        bx -= 104.0; _batchTrashBtn.frame = NSMakeRect(bx, 7, 104, 24); bx -= 10.0;
        _batchInfoLbl.frame = NSMakeRect(12, 10, MAX(120, bx - 12), 18);
        scrollBottom = bY - 8.0;
    }

    /* Scrollable Item List */
    CGFloat scrollH = MAX(130.0, scrollBottom - y);
    _scrollView.frame = NSMakeRect(pad, y, innerW, scrollH);

    CGFloat listW = MAX(420.0, _scrollView.contentSize.width);
    if (fabs(_listDocView.frame.size.width - listW) > 2.0 && _currentResult != nil) {
        [self rebuildPrescriptions];
        [self rebuildItemList];
    }
}

#pragma mark - Volumes & Script Resolution

- (void)populateVolumesSelecting:(nullable NSString *)preferredPath {
    [_volumePopup removeAllItems];
    _volumePaths = [NSMutableArray array];
    [_volumePopup addItemWithTitle:@"Macintosh HD"];
    [_volumePaths addObject:@"/"];

    NSArray<NSURLResourceKey> *keys = @[ NSURLVolumeNameKey, NSURLVolumeIsBrowsableKey ];
    NSArray<NSURL *> *urls = [[NSFileManager defaultManager]
        mountedVolumeURLsIncludingResourceValuesForKeys:keys
                                                options:NSVolumeEnumerationSkipHiddenVolumes];
    for (NSURL *u in urls) {
        NSString *p = u.path;
        if (!p.length || [p isEqualToString:@"/"] || [p hasPrefix:@"/System/Volumes"]) continue;
        NSString *name = nil;
        [u getResourceValue:&name forKey:NSURLVolumeNameKey error:NULL];
        if (!name.length) name = p.lastPathComponent;
        [_volumePopup addItemWithTitle:name];
        [_volumePaths addObject:p];
    }
    NSInteger selIdx = 0;
    if (preferredPath.length) {
        NSUInteger idx = [_volumePaths indexOfObject:preferredPath];
        if (idx != NSNotFound) selIdx = (NSInteger)idx;
    }
    [_volumePopup selectItemAtIndex:selIdx];
}

- (nullable NSString *)resolvePythonPath {
    NSArray<NSString *> *cands = @[ @"/opt/homebrew/bin/python3", @"/usr/local/bin/python3", @"/usr/bin/python3" ];
    NSFileManager *fm = [NSFileManager defaultManager];
    for (NSString *p in cands) {
        if ([fm isExecutableFileAtPath:p]) return p;
    }
    return nil;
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
    NSString *repo = [@"/Volumes/SN580X/coding/05-本机服务与工具/电脑组件/scanner" stringByAppendingPathComponent:filename];
    if ([fm fileExistsAtPath:repo]) return repo;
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
    return @"agy/gemini-4-hydrogen";
}

#pragma mark - Public API

- (void)showAndFocusWithVolume:(nullable NSString *)volumePath {
    [self populateVolumesSelecting:volumePath];
    [NSApp activateIgnoringOtherApps:YES];
    [_window makeKeyAndOrderFront:nil];
}

- (void)cancelActiveTasks {
    if (_scanTask) {
        NSPipe *p = [_scanTask.standardOutput isKindOfClass:[NSPipe class]] ? _scanTask.standardOutput : nil;
        p.fileHandleForReading.readabilityHandler = nil;
        if (_scanTask.isRunning) [_scanTask terminate];
        _scanTask = nil;
    }
    if (_execTask) {
        NSPipe *p = [_execTask.standardOutput isKindOfClass:[NSPipe class]] ? _execTask.standardOutput : nil;
        p.fileHandleForReading.readabilityHandler = nil;
        if (_execTask.isRunning) [_execTask terminate];
        _execTask = nil;
    }
    if (_askTask) {
        if (_askTask.isRunning) [_askTask terminate];
        _askTask = nil;
    }
    _isScanning = NO;
    _isExecuting = NO;
    _isAsking = NO;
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

- (void)loadCachedScanIfAvailable {
    NSString *cachePath = [NSHomeDirectory() stringByAppendingPathComponent:@".cache/macpulse/last_scan_latest.json"];
    NSData *data = [NSData dataWithContentsOfFile:cachePath];
    if (!data.length) return;
    NSDictionary *obj = [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL];
    if (![obj isKindOfClass:[NSDictionary class]] || ![obj[@"items"] isKindOfClass:[NSArray class]]) return;
    [self applyScanResult:obj preliminary:NO];
}

#pragma mark - Scan Execution (NDJSON Streaming + Live Agent Trace)

- (void)handleScanButtonClick {
    if (_isScanning) {
        [self cancelActiveTasks];
        _scanBtn.title = @"开始扫盘";
        _scanBtn.tintColor = SC_RGB(0.16, 0.78, 0.92, 1);
        _statusLbl.stringValue = @"已停止本次扫盘";
        _progressBar.hidden = YES;
        return;
    }
    _currentDrillPath = nil;
    [self startScanWithDrillPath:nil];
}

- (void)startScanWithDrillPath:(nullable NSString *)drillPath {
    [self cancelActiveTasks];

    NSString *py = [self resolvePythonPath];
    NSString *script = [self resolveScriptNamed:@"smart_disk_scan.py"];
    if (!py || !script) {
        _statusBar.hidden = NO; _progressBar.hidden = YES;
        _statusLbl.stringValue = @"未找到 Python3 或 smart_disk_scan.py";
        [self layoutAll:_root.bounds.size];
        return;
    }

    _isScanning = YES;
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
                                       : @"正在构建 100% APFS 容器账本与安全护栏…";
    [self layoutAll:_root.bounds.size];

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
    NSMutableDictionary *env = [NSMutableDictionary dictionaryWithDictionary:[NSProcessInfo processInfo].environment];
    env[@"PATH"] = @"/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin";
    env[@"PYTHONUNBUFFERED"] = @"1";
    task.environment = env;

    NSPipe *outPipe = [NSPipe pipe];
    NSPipe *errPipe = [NSPipe pipe];
    task.standardOutput = outPipe;
    task.standardError = errPipe;
    task.standardInput = [NSFileHandle fileHandleWithNullDevice];
    _stdoutBuffer = [NSMutableData data];
    _scanTask = task;

    __weak __typeof__(self) weakSelf = self;
    outPipe.fileHandleForReading.readabilityHandler = ^(NSFileHandle *fh) {
        NSData *chunk = fh.availableData;
        if (!chunk.length) { fh.readabilityHandler = nil; return; }
        MPDiskScanWindowController *s = weakSelf; if (!s) return;
        dispatch_async(s->_ioQueue, ^{
            [s->_stdoutBuffer appendData:chunk];
            [s drainStdoutLines];
        });
    };

    task.terminationHandler = ^(NSTask *finished) {
        NSData *errData = [errPipe.fileHandleForReading readDataToEndOfFileAndReturnError:NULL];
        NSString *errStr = errData.length ? [[NSString alloc] initWithData:errData encoding:NSUTF8StringEncoding] : @"";
        dispatch_async(dispatch_get_main_queue(), ^{
            MPDiskScanWindowController *s = weakSelf;
            if (!s || s->_scanTask != finished) return;
            outPipe.fileHandleForReading.readabilityHandler = nil;
            s->_scanTask = nil;
            s->_isScanning = NO;
            s->_scanBtn.title = @"重新扫盘";
            s->_scanBtn.tintColor = SC_RGB(0.16, 0.78, 0.92, 1);
            s->_progressBar.hidden = YES;
            if (s->_traceLines.count > 0) {
                /* Collapse trace neatly once scan finishes so items have max viewport */
                s->_traceExpanded = NO;
                s->_traceToggleBtn.title = @"展开轨迹";
            }
            if (finished.terminationStatus != 0) {
                s->_statusBar.hidden = NO;
                NSString *brief = errStr.length > 160 ? [errStr substringToIndex:160] : errStr;
                s->_statusLbl.stringValue = [NSString stringWithFormat:@"扫盘异常结束：%@", brief.length ? brief : @"已取消"];
            } else if (!s->_currentDrillPath.length) {
                s->_statusBar.hidden = YES;
            } else {
                s->_backToRootBtn.hidden = NO;
                s->_statusLbl.stringValue = [NSString stringWithFormat:@"当前深入透视：%@", s->_currentDrillPath];
            }
            [s layoutAll:s->_root.bounds.size];
        });
    };

    NSError *launchErr = nil;
    if (![task launchAndReturnError:&launchErr]) {
        _isScanning = NO; _scanTask = nil;
        _scanBtn.title = @"开始扫盘";
        _progressBar.hidden = YES;
        _statusLbl.stringValue = [NSString stringWithFormat:@"启动扫盘引擎失败：%@", launchErr.localizedDescription ?: @""];
    }
}

/* _ioQueue */
- (void)drainStdoutLines {
    const uint8_t nl = '\n';
    NSData *nlData = [NSData dataWithBytes:&nl length:1];
    while (YES) {
        NSRange r = [_stdoutBuffer rangeOfData:nlData options:0 range:NSMakeRange(0, _stdoutBuffer.length)];
        if (r.location == NSNotFound) break;
        NSData *lineData = [_stdoutBuffer subdataWithRange:NSMakeRange(0, r.location)];
        [_stdoutBuffer replaceBytesInRange:NSMakeRange(0, r.location + 1) withBytes:NULL length:0];
        if (!lineData.length) continue;

        NSDictionary *evt = [NSJSONSerialization JSONObjectWithData:lineData options:0 error:NULL];
        if (![evt isKindOfClass:[NSDictionary class]]) continue;
        NSString *kind = evt[@"event"];
        if ([kind isEqualToString:@"progress"]) {
            double pct = [evt[@"percent"] doubleValue];
            NSString *msg = [evt[@"message"] isKindOfClass:[NSString class]] ? evt[@"message"] : @"";
            dispatch_async(dispatch_get_main_queue(), ^{
                self->_progressBar.doubleValue = pct;
                if (msg.length) self->_statusLbl.stringValue = msg;
            });
        } else if ([kind isEqualToString:@"preliminary"]) {
            NSDictionary *data = [evt[@"data"] isKindOfClass:[NSDictionary class]] ? evt[@"data"] : nil;
            if (data) dispatch_async(dispatch_get_main_queue(), ^{ [self applyScanResult:data preliminary:YES]; });
        } else if ([kind isEqualToString:@"agent_trace"]) {
            dispatch_async(dispatch_get_main_queue(), ^{ [self appendAgentTraceEvent:evt]; });
        } else if ([kind isEqualToString:@"result"]) {
            NSDictionary *data = [evt[@"data"] isKindOfClass:[NSDictionary class]] ? evt[@"data"] : nil;
            if (data) dispatch_async(dispatch_get_main_queue(), ^{ [self applyScanResult:data preliminary:NO]; });
        }
    }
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
    _traceHeaderLbl.stringValue = [NSString stringWithFormat:@"✦ Agent 侦察现场（实时执行 %lu 步只读探测）", (unsigned long)_traceLines.count];
    _traceBodyLbl.stringValue = [_traceLines componentsJoinedByString:@"\n"];
    [self layoutAll:_root.bounds.size];
}

#pragma mark - Apply Result, Prescriptions, Items & Batch Simulator

- (void)applyScanResult:(NSDictionary *)res preliminary:(BOOL)prelim {
    _currentResult = res;
    if (!prelim) {
        _exportBtn.enabled = YES;
        [_doneStatuses removeAllObjects];
        [_selectedPaths removeAllObjects];
    }

    NSDictionary *ledger = [res[@"ledger"] isKindOfClass:[NSDictionary class]] ? res[@"ledger"] : nil;
    [_ledgerBar updateWithLedger:ledger];

    /* Populate trace strip if loaded from cached JSON */
    NSArray *traceArr = [res[@"agent_trace"] isKindOfClass:[NSArray class]] ? res[@"agent_trace"] : @[];
    if (!prelim && traceArr.count > 0 && _traceLines.count == 0) {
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
        NSDictionary *ai = [res[@"ai"] isKindOfClass:[NSDictionary class]] ? res[@"ai"] : @{};
        _traceHeaderLbl.stringValue = [NSString stringWithFormat:@"✦ Agent 自主侦察已完成（%ld 轮推理 · %ld 次只读探针拆解黑盒）",
                                       (long)[ai[@"turns"] integerValue], (long)[ai[@"tools_called"] integerValue]];
        _traceBodyLbl.stringValue = [_traceLines componentsJoinedByString:@"\n"];
    }

    NSDictionary *vol = [res[@"volume"] isKindOfClass:[NSDictionary class]] ? res[@"volume"] : @{};
    NSDictionary *stats = [res[@"stats"] isKindOfClass:[NSDictionary class]] ? res[@"stats"] : @{};
    NSDictionary *ai = [res[@"ai"] isKindOfClass:[NSDictionary class]] ? res[@"ai"] : @{};

    if (prelim) {
        _subLbl.stringValue = [NSString stringWithFormat:@"剩 %@  ·  本地 APFS 账本已就绪（%.1fs），Agent 正在拆解黑盒…",
                               vol[@"avail_human"] ?: @"", [res[@"scan_ms"] doubleValue] / 1000.0];
    } else {
        NSString *modelUsed = [ai[@"model_used"] isKindOfClass:[NSString class]] ? ai[@"model_used"] : @"Gemini";
        double totalSec = [res[@"total_ms"] doubleValue] / 1000.0;
        NSString *genAt = [res[@"generated_at"] isKindOfClass:[NSString class]] ? res[@"generated_at"] : @"";
        if (genAt.length >= 16) genAt = [[genAt substringWithRange:NSMakeRange(5, 11)] stringByReplacingOccurrencesOfString:@"T" withString:@" "];
        _subLbl.stringValue = [NSString stringWithFormat:@"剩 %@  ·  %@  ·  %ld轮/%ld探针  ·  %.1fs  ·  %@",
                               vol[@"avail_human"] ?: @"", modelUsed,
                               (long)[ai[@"turns"] integerValue], (long)[ai[@"tools_called"] integerValue],
                               totalSec, genAt];
    }

    NSArray *items = [res[@"items"] isKindOfClass:[NSArray class]] ? res[@"items"] : @[];
    _cardAll.valueLabel.stringValue = stats[@"scanned_total_human"] ?: @"--";
    _cardAll.subLabel.stringValue = [NSString stringWithFormat:@"%lu 项", (unsigned long)items.count];
    _cardSafe.valueLabel.stringValue = stats[@"safe_human"] ?: @"0 B";
    _cardSafe.subLabel.stringValue = [NSString stringWithFormat:@"%ld 项", (long)[stats[@"safe_count"] integerValue]];
    _cardReview.valueLabel.stringValue = stats[@"review_human"] ?: @"0 B";
    _cardReview.subLabel.stringValue = [NSString stringWithFormat:@"%ld 项", (long)[stats[@"review_count"] integerValue]];
    _cardProtected.valueLabel.stringValue = stats[@"protected_human"] ?: @"0 B";
    _cardProtected.subLabel.stringValue = [NSString stringWithFormat:@"%ld 项", (long)[stats[@"protected_count"] integerValue]];

    _selectAllSafeBtn.hidden = ([stats[@"safe_count"] integerValue] == 0);
    _headlineLbl.stringValue = [NSString stringWithFormat:@"✦ %@", res[@"headline"] ?: @"扫盘完成"];
    _summaryLbl.stringValue = res[@"summary"] ?: @"";

    /* Index all selectable items & surgical sub_items for batch simulator */
    [_selectableByPath removeAllObjects];
    for (NSDictionary *it in items) {
        if (![it isKindOfClass:[NSDictionary class]]) continue;
        NSString *p = it[@"path"];
        if (p.length && [it[@"can_trash"] boolValue]) _selectableByPath[p] = it;
        NSArray *subs = [it[@"sub_items"] isKindOfClass:[NSArray class]] ? it[@"sub_items"] : @[];
        for (NSDictionary *s in subs) {
            NSString *sp = s[@"path"];
            if (sp.length && [s[@"can_trash"] boolValue]) _selectableByPath[sp] = s;
        }
    }

    [self rebuildPrescriptions];
    [self updateBatchBar];
    [self layoutAll:_root.bounds.size];
    [self rebuildItemList];
}

- (void)rebuildPrescriptions {
    for (NSView *v in [_rxBox.subviews copy]) [v removeFromSuperview];
    NSArray *rxs = [_currentResult[@"prescriptions"] isKindOfClass:[NSArray class]] ? _currentResult[@"prescriptions"] : @[];
    /* Show actionable prescriptions first (max 3 compact rows) */
    NSMutableArray<NSDictionary *> *shown = [NSMutableArray array];
    for (NSDictionary *pr in rxs) {
        if (![pr isKindOfClass:[NSDictionary class]]) continue;
        if (![pr[@"action_type"] isEqualToString:@"info"] || shown.count < 2) [shown addObject:pr];
        if (shown.count >= 3) break;
    }
    if (shown.count == 0) {
        _rxBox.hidden = YES;
        return;
    }
    _rxBox.hidden = NO;
    CGFloat innerW = MAX(480.0, _root.bounds.size.width - 32.0);
    CGFloat y = 6.0;
    __weak __typeof__(self) weakSelf = self;
    for (NSDictionary *pr in shown) {
        NSString *actType = pr[@"action_type"] ?: @"info";
        NSString *btnTitle = pr[@"target_label"] ?: @"";
        CGFloat btnW = btnTitle.length ? 108.0 : 0.0;
        if (btnW > 0) {
            MPScanPillButton *btn = [[MPScanPillButton alloc] initWithTitle:btnTitle
                                                                       tint:SC_RGB(0.98, 0.72, 0.22, 1)
                                                                     filled:[pr[@"severity"] isEqualToString:@"high"]];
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
        lbl.frame = NSMakeRect(10, y + 2.5, MAX(120, innerW - btnW - 26), 15);
        [_rxBox addSubview:lbl];
        y += 24.0;
    }
    _rxBox.frame = NSMakeRect(16, _rxBox.frame.origin.y, innerW, y + 4.0);
}

- (void)updateFilterSelection {
    _cardAll.selected = [_activeFilter isEqualToString:@"all"];
    _cardSafe.selected = [_activeFilter isEqualToString:@"safe"];
    _cardReview.selected = [_activeFilter isEqualToString:@"review"];
    _cardProtected.selected = [_activeFilter isEqualToString:@"protected"];
}

- (void)selectAllSafeItems {
    NSArray *items = [_currentResult[@"items"] isKindOfClass:[NSArray class]] ? _currentResult[@"items"] : @[];
    for (NSDictionary *it in items) {
        NSString *p = it[@"path"];
        if (p.length && [it[@"tier"] isEqualToString:@"safe"] && [it[@"can_trash"] boolValue] && !_doneStatuses[p]) {
            [_selectedPaths addObject:p];
        }
    }
    [self updateBatchBar];
    [self rebuildItemList];
}

- (void)updateBatchBar {
    if (_selectedPaths.count == 0) {
        if (!_batchBar.hidden) {
            _batchBar.hidden = YES;
            [self layoutAll:_root.bounds.size];
        }
        return;
    }
    int64_t selBytes = 0;
    for (NSString *p in _selectedPaths) {
        NSDictionary *d = _selectableByPath[p];
        if (d && !_doneStatuses[p]) selBytes += [d[@"physical_bytes"] longLongValue];
    }
    int64_t curFree = [_currentResult[@"volume"][@"avail_bytes"] longLongValue];
    int64_t projFree = curFree + selBytes;
    _batchInfoLbl.stringValue = [NSString stringWithFormat:@"已选 %lu 项 (+%@)  ·  移入并清空废纸篓后主盘可用：%@ ➔ %@",
                                 (unsigned long)_selectedPaths.count, SCFmtBytes(selBytes),
                                 SCFmtBytes(curFree), SCFmtBytes(projFree)];
    BOOL wasHidden = _batchBar.hidden;
    _batchBar.hidden = NO;
    if (wasHidden) [self layoutAll:_root.bounds.size];
}

- (void)rebuildItemList {
    for (NSView *sub in [_listDocView.subviews copy]) [sub removeFromSuperview];
    NSArray *items = [_currentResult[@"items"] isKindOfClass:[NSArray class]] ? _currentResult[@"items"] : @[];
    CGFloat listW = MAX(420.0, _scrollView.contentSize.width);
    CGFloat y = 2.0;

    __weak __typeof__(self) weakSelf = self;
    NSInteger shown = 0;
    for (NSDictionary *item in items) {
        if (![item isKindOfClass:[NSDictionary class]]) continue;
        NSString *tier = [item[@"tier"] isKindOfClass:[NSString class]] ? item[@"tier"] : @"review";
        if (![_activeFilter isEqualToString:@"all"] && ![tier isEqualToString:_activeFilter]) continue;

        MPScanItemCard *card = [[MPScanItemCard alloc] initWithItem:item
                                                              width:listW - 4.0
                                                       doneStatuses:_doneStatuses
                                                      selectedPaths:_selectedPaths
                                                     onToggleSelect:^(NSString *p, BOOL sel) {
            MPDiskScanWindowController *s = weakSelf; if (!s) return;
            if (sel) [s->_selectedPaths addObject:p]; else [s->_selectedPaths removeObject:p];
            [s updateBatchBar];
        }
                                                           onReveal:^(NSString *path) {
            [[NSWorkspace sharedWorkspace] activateFileViewerSelectingURLs:@[ [NSURL fileURLWithPath:path] ]];
        }
                                                            onDrill:^(NSString *path) {
            [weakSelf startScanWithDrillPath:path];
        }
                                                            onTrash:^(NSDictionary *it) {
            [weakSelf confirmAndTrashItem:it];
        }
                                                          onOffload:^(NSDictionary *it) {
            [weakSelf confirmAndOffloadItem:it];
        }
                                                           onRunCmd:^(NSDictionary *it) {
            [weakSelf confirmAndRunSafeCommand:it[@"safe_cmd_id"] display:it[@"action_command"]];
        }];
        card.frame = NSMakeRect(0, y, listW - 4.0, card.frame.size.height);
        [_listDocView addSubview:card];
        y += card.frame.size.height + 8.0;
        shown++;
    }

    if (shown == 0) {
        NSTextField *empty = SCMakeLabel(SC_Font(12.0, NSFontWeightRegular), SC_W(0.45), NSTextAlignmentCenter, NO);
        empty.stringValue = _currentResult ? @"该分类下没有命中项目" : @"点击右上角「开始扫盘」即可启动 v3.0 多轮 Agent 智能分析";
        empty.frame = NSMakeRect(0, 60, listW, 20);
        [_listDocView addSubview:empty];
        y = 120.0;
    }
    _listDocView.frame = NSMakeRect(0, 0, listW, MAX(y + 6.0, _scrollView.contentSize.height));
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
    NSString *path = item[@"path"] ?: @"";
    NSString *name = item[@"display_name"] ?: item[@"name"] ?: path.lastPathComponent;
    NSString *sizeHuman = item[@"size_human"] ?: @"";
    NSDictionary *safety = [item[@"safety"] isKindOfClass:[NSDictionary class]] ? item[@"safety"] : @{};
    if (!path.length || [safety[@"hard_protected"] boolValue] ||
        [path hasPrefix:@"/System"] || [path hasPrefix:@"/Library/"] || [path hasPrefix:@"/private/"]) return;

    NSAlert *alert = [[NSAlert alloc] init];
    alert.alertStyle = NSAlertStyleInformational;
    alert.messageText = [NSString stringWithFormat:@"移入废纸篓：%@（%@）", name, sizeHuman];
    alert.informativeText = [NSString stringWithFormat:@"路径：%@\n\n采用 macOS 标准废纸篓机制（随时可还原）。提示：移入废纸篓不会立刻增加 APFS 可用空间，确认无误后清空废纸篓即可立刻腾出 %@。", path, sizeHuman];
    [alert addButtonWithTitle:@"移入废纸篓"];
    [alert addButtonWithTitle:@"取消"];

    __weak __typeof__(self) weakSelf = self;
    [alert beginSheetModalForWindow:_window completionHandler:^(NSModalResponse resp) {
        if (resp != NSAlertFirstButtonReturn) return;
        MPDiskScanWindowController *s = weakSelf; if (!s) return;
        NSError *err = nil;
        BOOL ok = [[NSFileManager defaultManager] trashItemAtURL:[NSURL fileURLWithPath:path] resultingItemURL:nil error:&err];
        if (ok) {
            s->_doneStatuses[path] = @"已移废纸篓";
            [s->_selectedPaths removeObject:path];
            [s updateBatchBar];
            [s rebuildItemList];
            [s showTransientNotice:[NSString stringWithFormat:@"✓ 已将「%@」(%@) 移入废纸篓（清空废纸篓后立刻释放物理空间）", name, sizeHuman]];
        } else {
            [s showTransientNotice:[NSString stringWithFormat:@"移入废纸篓失败：%@", err.localizedDescription ?: @"权限不足或正在占用"]];
        }
    }];
}

- (void)executeBatchTrash {
    NSArray<NSString *> *paths = [_selectedPaths allObjects];
    if (!paths.count) return;
    int64_t totalB = 0;
    for (NSString *p in paths) totalB += [_selectableByPath[p][@"physical_bytes"] longLongValue];

    NSAlert *alert = [[NSAlert alloc] init];
    alert.alertStyle = NSAlertStyleInformational;
    alert.messageText = [NSString stringWithFormat:@"批量移入废纸篓（共 %lu 项，合计 %@）", (unsigned long)paths.count, SCFmtBytes(totalB)];
    alert.informativeText = @"全部走 macOS 废纸篓（可随时还原）。移入后点击「打开废纸篓」检查并清空，即可立刻释放真实 APFS 空间。";
    [alert addButtonWithTitle:@"确认全部移入废纸篓"];
    [alert addButtonWithTitle:@"取消"];

    __weak __typeof__(self) weakSelf = self;
    [alert beginSheetModalForWindow:_window completionHandler:^(NSModalResponse resp) {
        if (resp != NSAlertFirstButtonReturn) return;
        MPDiskScanWindowController *s = weakSelf; if (!s) return;
        NSInteger okCount = 0, failCount = 0;
        for (NSString *p in paths) {
            if ([p hasPrefix:@"/System"] || [p hasPrefix:@"/Library/"] || [p hasPrefix:@"/private/"]) continue;
            NSError *err = nil;
            if ([[NSFileManager defaultManager] trashItemAtURL:[NSURL fileURLWithPath:p] resultingItemURL:nil error:&err]) {
                s->_doneStatuses[p] = @"已移废纸篓";
                [s->_selectedPaths removeObject:p];
                okCount++;
            } else {
                failCount++;
            }
        }
        [s updateBatchBar];
        [s rebuildItemList];
        [s showTransientNotice:[NSString stringWithFormat:@"✓ 批量完成：成功移入废纸篓 %ld 项%@",
                                (long)okCount, failCount ? [NSString stringWithFormat:@"（%ld 项失败）", (long)failCount] : @"（清空废纸篓即可释放空间）"]];
    }];
}

#pragma mark - Actions: Atomic External Drive Offload (ditto + SHA-256 + Ledger)

- (void)confirmAndOffloadItem:(NSDictionary *)item {
    if (_isExecuting || _isScanning) return;
    NSString *srcPath = item[@"path"] ?: @"";
    NSString *name = item[@"display_name"] ?: item[@"name"] ?: srcPath.lastPathComponent;
    NSString *sizeH = item[@"size_human"] ?: @"";
    NSArray *extVols = [_currentResult[@"volume"][@"other_volumes"] isKindOfClass:[NSArray class]]
        ? _currentResult[@"volume"][@"other_volumes"] : @[];
    if (!srcPath.length || extVols.count == 0) {
        [self showTransientNotice:@"未检测到可用外接盘"];
        return;
    }

    NSAlert *alert = [[NSAlert alloc] init];
    alert.alertStyle = NSAlertStyleInformational;
    alert.messageText = [NSString stringWithFormat:@"安全无损搬移至外接盘：%@（%@）", name, sizeH];
    alert.informativeText = @"执行协议：ditto 保留全部元数据跨盘拷贝 → 文件数/字节数 + SHA-256 完整性校验 → 写入回滚台账 → 100% 一致后才把主盘原件移入废纸篓（零丢失风险）。";

    NSPopUpButton *volPop = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(0, 0, 280, 26) pullsDown:NO];
    NSString *recVol = item[@"recommended_volume"] ?: @"";
    NSInteger defaultIdx = 0;
    for (NSUInteger i = 0; i < extVols.count; i++) {
        NSDictionary *v = extVols[i];
        [volPop addItemWithTitle:[NSString stringWithFormat:@"%@（%@, 剩 %@）", v[@"name"] ?: @"", v[@"fs_type"] ?: @"", v[@"avail_human"] ?: @""]];
        if ([v[@"path"] isEqualToString:recVol]) defaultIdx = (NSInteger)i;
    }
    [volPop selectItemAtIndex:defaultIdx];
    alert.accessoryView = volPop;
    [alert addButtonWithTitle:@"开始校验搬移"];
    [alert addButtonWithTitle:@"取消"];

    __weak __typeof__(self) weakSelf = self;
    [alert beginSheetModalForWindow:_window completionHandler:^(NSModalResponse resp) {
        if (resp != NSAlertFirstButtonReturn) return;
        NSInteger idx = volPop.indexOfSelectedItem;
        if (idx < 0 || (NSUInteger)idx >= extVols.count) return;
        NSString *tvol = extVols[(NSUInteger)idx][@"path"];
        [weakSelf runOffloadSource:srcPath targetVolume:tvol displayName:name];
    }];
}

- (void)runOffloadSource:(NSString *)src targetVolume:(NSString *)tvol displayName:(NSString *)name {
    NSString *py = [self resolvePythonPath];
    NSString *execScript = [self resolveScriptNamed:@"safe_executor.py"];
    if (!py || !execScript) return;

    _isExecuting = YES;
    _statusBar.hidden = NO;
    _backToRootBtn.hidden = YES;
    _progressBar.hidden = NO;
    _progressBar.doubleValue = 5.0;
    _statusLbl.stringValue = [NSString stringWithFormat:@"正在安全搬移「%@」至 %@…", name, tvol.lastPathComponent];
    [self layoutAll:_root.bounds.size];

    NSTask *task = [[NSTask alloc] init];
    task.executableURL = [NSURL fileURLWithPath:py];
    task.arguments = @[ execScript, @"offload", @"--source", src, @"--target-volume", tvol, @"--stream-progress" ];
    NSPipe *outPipe = [NSPipe pipe];
    task.standardOutput = outPipe;
    task.standardError = [NSFileHandle fileHandleWithNullDevice];
    task.standardInput = [NSFileHandle fileHandleWithNullDevice];
    _execStdoutBuffer = [NSMutableData data];
    _execTask = task;

    __weak __typeof__(self) weakSelf = self;
    outPipe.fileHandleForReading.readabilityHandler = ^(NSFileHandle *fh) {
        NSData *chunk = fh.availableData;
        if (!chunk.length) { fh.readabilityHandler = nil; return; }
        MPDiskScanWindowController *s = weakSelf; if (!s) return;
        dispatch_async(s->_ioQueue, ^{
            [s->_execStdoutBuffer appendData:chunk];
            const uint8_t nl = '\n';
            NSData *nlData = [NSData dataWithBytes:&nl length:1];
            while (YES) {
                NSRange r = [s->_execStdoutBuffer rangeOfData:nlData options:0 range:NSMakeRange(0, s->_execStdoutBuffer.length)];
                if (r.location == NSNotFound) break;
                NSData *ld = [s->_execStdoutBuffer subdataWithRange:NSMakeRange(0, r.location)];
                [s->_execStdoutBuffer replaceBytesInRange:NSMakeRange(0, r.location + 1) withBytes:NULL length:0];
                NSDictionary *ev = [NSJSONSerialization JSONObjectWithData:ld options:0 error:NULL];
                if (![ev isKindOfClass:[NSDictionary class]]) continue;
                if ([ev[@"event"] isEqualToString:@"progress"]) {
                    double pct = [ev[@"percent"] doubleValue];
                    NSString *msg = ev[@"message"] ?: @"";
                    dispatch_async(dispatch_get_main_queue(), ^{
                        s->_progressBar.doubleValue = pct;
                        if (msg.length) s->_statusLbl.stringValue = msg;
                    });
                } else if ([ev[@"event"] isEqualToString:@"result"]) {
                    NSDictionary *d = ev[@"data"];
                    dispatch_async(dispatch_get_main_queue(), ^{
                        if ([d[@"ok"] boolValue]) {
                            s->_doneStatuses[src] = @"已搬外接盘";
                            [s->_selectedPaths removeObject:src];
                            [s updateBatchBar];
                            [s rebuildItemList];
                            s->_statusLbl.stringValue = [NSString stringWithFormat:@"✓ 已校验搬移至 %@（原件已入废纸篓，清空即可释出 %@）",
                                                         d[@"destination"] ?: tvol, d[@"size_human"] ?: @""];
                        } else {
                            s->_statusLbl.stringValue = [NSString stringWithFormat:@"搬移中断：%@", d[@"error"] ?: @"未知错误"];
                        }
                    });
                }
            }
        });
    };

    task.terminationHandler = ^(NSTask *finished) {
        dispatch_async(dispatch_get_main_queue(), ^{
            MPDiskScanWindowController *s = weakSelf;
            if (!s || s->_execTask != finished) return;
            outPipe.fileHandleForReading.readabilityHandler = nil;
            s->_execTask = nil;
            s->_isExecuting = NO;
            s->_progressBar.hidden = YES;
        });
    };
    [task launchAndReturnError:NULL];
}

#pragma mark - Actions: Whitelisted Official CLI & Root-Cause Prescriptions

- (void)confirmAndRunSafeCommand:(NSString *)cmdId display:(NSString *)cmdDisp {
    if (!cmdId.length || _isExecuting) return;
    NSAlert *alert = [[NSAlert alloc] init];
    alert.alertStyle = NSAlertStyleInformational;
    alert.messageText = @"执行官方安全清理命令";
    alert.informativeText = [NSString stringWithFormat:@"命令：%@\n\n该命令属于白名单只清缓存/无效快照指令，不会触碰用户个人文件。执行完成后自动回报真实释放空间。", cmdDisp ?: cmdId];
    [alert addButtonWithTitle:@"立即执行"];
    [alert addButtonWithTitle:@"取消"];

    __weak __typeof__(self) weakSelf = self;
    [alert beginSheetModalForWindow:_window completionHandler:^(NSModalResponse resp) {
        if (resp != NSAlertFirstButtonReturn) return;
        [weakSelf runExecutorArgs:@[ @"run-cmd", @"--cmd-id", cmdId ] busyMsg:[NSString stringWithFormat:@"正在执行 %@…", cmdDisp ?: cmdId]];
    }];
}

- (void)handlePrescriptionAction:(NSDictionary *)pr {
    NSString *act = pr[@"action_type"] ?: @"";
    if ([act isEqualToString:@"open_trash"]) {
        NSString *tp = [NSHomeDirectory() stringByAppendingPathComponent:@".Trash"];
        [[NSWorkspace sharedWorkspace] openURL:[NSURL fileURLWithPath:tp isDirectory:YES]];
        return;
    }
    if ([act isEqualToString:@"run_cmd"]) {
        [self confirmAndRunSafeCommand:pr[@"fix_id"] display:@"tmutil thinlocalsnapshots / 20000000000 4"];
        return;
    }
    if ([act isEqualToString:@"apply_fix"]) {
        NSString *fixId = pr[@"fix_id"] ?: @"";
        NSString *tvol = pr[@"target_volume"] ?: @"/Volumes/GPFS";
        NSAlert *alert = [[NSAlert alloc] init];
        alert.alertStyle = NSAlertStyleInformational;
        alert.messageText = [NSString stringWithFormat:@"应用治本配置：%@", pr[@"target_label"] ?: fixId];
        alert.informativeText = [NSString stringWithFormat:@"%@\n\n目标外接盘：%@\n（涉及配置文件的修改都会自动生成 .macpulse.bak 原版备份）", pr[@"detail"] ?: @"", tvol];
        [alert addButtonWithTitle:@"确认应用"];
        [alert addButtonWithTitle:@"取消"];

        __weak __typeof__(self) weakSelf = self;
        [alert beginSheetModalForWindow:_window completionHandler:^(NSModalResponse resp) {
            if (resp != NSAlertFirstButtonReturn) return;
            [weakSelf runExecutorArgs:@[ @"apply-fix", @"--fix-id", fixId, @"--target-volume", tvol ]
                              busyMsg:[NSString stringWithFormat:@"正在应用治本修复：%@…", pr[@"target_label"] ?: fixId]];
        }];
    }
}

- (void)runExecutorArgs:(NSArray<NSString *> *)execArgs busyMsg:(NSString *)busyMsg {
    NSString *py = [self resolvePythonPath];
    NSString *execScript = [self resolveScriptNamed:@"safe_executor.py"];
    if (!py || !execScript || _isExecuting) return;

    _isExecuting = YES;
    _statusBar.hidden = NO;
    _progressBar.hidden = YES;
    _statusLbl.stringValue = busyMsg;
    [self layoutAll:_root.bounds.size];

    __weak __typeof__(self) weakSelf = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        NSTask *t = [[NSTask alloc] init];
        t.executableURL = [NSURL fileURLWithPath:py];
        NSMutableArray *allArgs = [NSMutableArray arrayWithObject:execScript];
        [allArgs addObjectsFromArray:execArgs];
        t.arguments = allArgs;
        NSPipe *p = [NSPipe pipe];
        t.standardOutput = p;
        t.standardError = [NSFileHandle fileHandleWithNullDevice];
        t.standardInput = [NSFileHandle fileHandleWithNullDevice];
        [t launchAndReturnError:NULL];
        NSData *d = [p.fileHandleForReading readDataToEndOfFileAndReturnError:NULL];
        [t waitUntilExit];
        NSDictionary *obj = d.length ? [NSJSONSerialization JSONObjectWithData:d options:0 error:NULL] : nil;
        dispatch_async(dispatch_get_main_queue(), ^{
            MPDiskScanWindowController *s = weakSelf; if (!s) return;
            s->_isExecuting = NO;
            if ([obj isKindOfClass:[NSDictionary class]] && [obj[@"ok"] boolValue]) {
                NSString *msg = obj[@"message"];
                if (!msg.length) {
                    msg = [NSString stringWithFormat:@"✓ 执行成功（本次真实释放 %@，当前主盘可用 %@）",
                           obj[@"reclaimed_human"] ?: @"0 B", obj[@"free_after_human"] ?: @""];
                }
                [s showTransientNotice:msg];
            } else {
                [s showTransientNotice:[NSString stringWithFormat:@"提示：%@", obj[@"error"] ?: @"执行未完成"]];
            }
        });
    });
}

#pragma mark - Export & Follow-Up Q&A

- (void)exportMarkdownReport {
    NSString *py = [self resolvePythonPath];
    NSString *script = [self resolveScriptNamed:@"smart_disk_scan.py"];
    if (!py || !script || !_currentResult) return;
    NSSavePanel *sp = [NSSavePanel savePanel];
    sp.title = @"导出 MacPulse v3.0 AI 扫盘报告 (.md)";
    NSDateFormatter *df = [[NSDateFormatter alloc] init];
    df.dateFormat = @"yyyyMMdd_HHmm";
    sp.nameFieldStringValue = [NSString stringWithFormat:@"MacPulse_v3_AI扫盘报告_%@.md", [df stringFromDate:[NSDate date]]];
    sp.canCreateDirectories = YES;

    __weak __typeof__(self) weakSelf = self;
    [sp beginSheetModalForWindow:_window completionHandler:^(NSModalResponse resp) {
        if (resp != NSModalResponseOK || !sp.URL.path.length) return;
        NSString *outPath = sp.URL.path;
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
            NSTask *t = [[NSTask alloc] init];
            t.executableURL = [NSURL fileURLWithPath:py];
            t.arguments = @[ script, @"report", @"--md-out", outPath ];
            [t launchAndReturnError:NULL];
            [t waitUntilExit];
            dispatch_async(dispatch_get_main_queue(), ^{
                if (t.terminationStatus == 0) {
                    [weakSelf showTransientNotice:[NSString stringWithFormat:@"✓ 已导出报告：%@", outPath]];
                    [[NSWorkspace sharedWorkspace] activateFileViewerSelectingURLs:@[ [NSURL fileURLWithPath:outPath] ]];
                }
            });
        });
    }];
}

- (BOOL)control:(NSControl *)control textView:(NSTextView *)textView doCommandBySelector:(SEL)commandSelector {
    if (control == _qaInput && commandSelector == @selector(insertNewline:)) {
        [self submitFollowUpQuestion];
        return YES;
    }
    return NO;
}

- (void)submitFollowUpQuestion {
    if (_isAsking) return;
    NSString *q = [_qaInput.stringValue stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (!q.length) return;

    NSString *py = [self resolvePythonPath];
    NSString *script = [self resolveScriptNamed:@"smart_disk_scan.py"];
    if (!py || !script) return;

    _isAsking = YES;
    _qaSendBtn.title = @"思考中…";
    _qaSendBtn.enabled = NO;
    _qaAnswerVisible = YES;
    _qaAnswerText.string = [NSString stringWithFormat:@"提问：%@\n\n正在结合 100%% APFS 账本与 Agent 拆解结果为你分析…", q];
    [self layoutAll:_root.bounds.size];

    NSString *model = [self selectedModelId];
    if ([model isEqualToString:@"rules-only"]) model = @"gemini-3.5-flash-lite";

    NSTask *task = [[NSTask alloc] init];
    task.executableURL = [NSURL fileURLWithPath:py];
    task.arguments = @[ script, @"ask", @"--model", model, @"--question", q ];
    NSPipe *outPipe = [NSPipe pipe];
    task.standardOutput = outPipe;
    task.standardError = [NSFileHandle fileHandleWithNullDevice];
    task.standardInput = [NSFileHandle fileHandleWithNullDevice];
    _askTask = task;

    __weak __typeof__(self) weakSelf = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        if (![task launchAndReturnError:NULL]) {
            dispatch_async(dispatch_get_main_queue(), ^{
                MPDiskScanWindowController *s = weakSelf; if (!s) return;
                s->_isAsking = NO; s->_askTask = nil;
                s->_qaSendBtn.title = @"问 Gemini"; s->_qaSendBtn.enabled = YES;
                s->_qaAnswerText.string = @"调用失败";
            });
            return;
        }
        NSData *data = [outPipe.fileHandleForReading readDataToEndOfFileAndReturnError:NULL];
        [task waitUntilExit];
        NSDictionary *obj = data.length ? [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL] : nil;
        dispatch_async(dispatch_get_main_queue(), ^{
            MPDiskScanWindowController *s = weakSelf; if (!s) return;
            s->_isAsking = NO; s->_askTask = nil;
            s->_qaSendBtn.title = @"问 Gemini"; s->_qaSendBtn.enabled = YES;
            if ([obj isKindOfClass:[NSDictionary class]] && [obj[@"ok"] boolValue]) {
                s->_qaAnswerText.string = [NSString stringWithFormat:@"✦ Gemini (%@) 回复：\n%@",
                                           obj[@"model_used"] ?: model, obj[@"answer"] ?: @""];
                s->_qaInput.stringValue = @"";
            } else {
                s->_qaAnswerText.string = [NSString stringWithFormat:@"提问失败：%@", obj[@"error"] ?: @"未知错误"];
            }
        });
    });
}

@end
