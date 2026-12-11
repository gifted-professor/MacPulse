/*
 * MacPulse v2.2 — Native AppKit AI Smart Disk Scanner window.
 *
 * Pure AppKit + QuartzCore (zero SwiftUI/Combine/Metal).
 * Spawns bundled scanner/smart_disk_scan.py asynchronously, streams NDJSON
 * progress updates, renders tier-filtered cards with reversible Finder/Trash
 * actions, folder drill-down, Markdown export, and Gemini follow-up Q&A.
 */
#import "MPDiskScanWindowController.h"
#import <QuartzCore/QuartzCore.h>
#include <math.h>

/* ========================================================================== */
/* Color & Typography Helpers                                                  */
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
/* Flipped Container & Interactive Glass Button / Filter Card                  */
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
        self.layer.cornerRadius = 8.0;
        self.layer.cornerCurve = kCACornerCurveContinuous;
        _title = [title copy];
        _tintColor = tint;
        _filled = filled;
        _enabled = YES;

        _label = SCMakeLabel(SC_Font(11.0, filled ? NSFontWeightSemibold : NSFontWeightMedium),
                             filled ? [NSColor whiteColor] : tint,
                             NSTextAlignmentCenter, NO);
        _label.stringValue = title;
        [self addSubview:_label];
        [self refreshStyle];
    }
    return self;
}

- (BOOL)isFlipped { return YES; }

- (void)setTitle:(NSString *)title {
    _title = [title copy];
    _label.stringValue = title ?: @"";
}

- (void)setTintColor:(NSColor *)tintColor {
    _tintColor = tintColor;
    [self refreshStyle];
}

- (void)setEnabled:(BOOL)enabled {
    _enabled = enabled;
    self.alphaValue = enabled ? 1.0 : 0.45;
    [self refreshStyle];
}

- (void)layout {
    [super layout];
    CGFloat h = self.bounds.size.height;
    _label.frame = NSMakeRect(6, floor((h - 15.0) * 0.5), MAX(0, self.bounds.size.width - 12), 15.0);
}

- (void)refreshStyle {
    NSColor *bg, *bd, *fg;
    if (_filled) {
        bg = [_tintColor colorWithAlphaComponent:(_pressed ? 0.95 : (_hover ? 0.88 : 0.76))];
        bd = [_tintColor colorWithAlphaComponent:0.95];
        fg = [NSColor whiteColor];
    } else {
        bg = [_tintColor colorWithAlphaComponent:(_pressed ? 0.28 : (_hover ? 0.20 : 0.11))];
        bd = [_tintColor colorWithAlphaComponent:(_hover ? 0.55 : 0.30)];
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
- (void)mouseDown:(NSEvent *)event {
    if (!_enabled) return;
    _pressed = YES;
    [self refreshStyle];
}
- (void)mouseUp:(NSEvent *)event {
    if (!_enabled || !_pressed) return;
    _pressed = NO;
    [self refreshStyle];
    NSPoint p = [self convertPoint:event.locationInWindow fromView:nil];
    if (NSPointInRect(p, self.bounds) && _onClick) _onClick();
}
@end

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
        self.layer.cornerRadius = 11.0;
        self.layer.cornerCurve = kCACornerCurveContinuous;
        _filterKey = [key copy];
        _accentColor = accent;

        _dot = [CALayer layer];
        _dot.cornerRadius = 3.5;
        _dot.backgroundColor = accent.CGColor;
        [self.layer addSublayer:_dot];

        _titleLabel = SCMakeLabel(SC_Font(10.5, NSFontWeightMedium), SC_W(0.76), NSTextAlignmentLeft, NO);
        _titleLabel.stringValue = title;
        [self addSubview:_titleLabel];

        _valueLabel = SCMakeLabel(SC_Rounded(16.0, NSFontWeightBold), [NSColor whiteColor], NSTextAlignmentLeft, NO);
        _valueLabel.stringValue = @"--";
        [self addSubview:_valueLabel];

        _subLabel = SCMakeLabel(SC_Font(10.0, NSFontWeightRegular), SC_W(0.50), NSTextAlignmentRight, NO);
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
    _dot.frame = CGRectMake(11, 12.5, 7, 7);
    _titleLabel.frame = NSMakeRect(22, 8.5, w - 32, 15);
    _valueLabel.frame = NSMakeRect(11, 27, w - 62, 22);
    _subLabel.frame = NSMakeRect(w - 58, 33, 47, 14);
}

- (void)setSelected:(BOOL)selected {
    _selected = selected;
    [self refreshStyle];
}

- (void)refreshStyle {
    NSColor *bg = _selected ? [_accentColor colorWithAlphaComponent:0.16] : SC_W(_hover ? 0.095 : 0.055);
    NSColor *bd = _selected ? [_accentColor colorWithAlphaComponent:0.65] : SC_W(_hover ? 0.18 : 0.09);
    self.layer.backgroundColor = bg.CGColor;
    self.layer.borderColor = bd.CGColor;
    self.layer.borderWidth = _selected ? 1.15 : 0.7;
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
/* Item Row Card                                                               */
/* ========================================================================== */

@interface MPScanItemCard : NSView
- (instancetype)initWithItem:(NSDictionary *)item
                       width:(CGFloat)width
                     trashed:(BOOL)trashed
                    onReveal:(void (^)(NSString *path))onReveal
                     onDrill:(void (^)(NSString *path))onDrill
                     onTrash:(void (^)(NSDictionary *item))onTrash
                   onCopyCmd:(void (^)(NSString *cmd))onCopyCmd;
@end

@implementation MPScanItemCard

- (BOOL)isFlipped { return YES; }

- (instancetype)initWithItem:(NSDictionary *)item
                       width:(CGFloat)width
                     trashed:(BOOL)trashed
                    onReveal:(void (^)(NSString *path))onReveal
                     onDrill:(void (^)(NSString *path))onDrill
                     onTrash:(void (^)(NSDictionary *item))onTrash
                   onCopyCmd:(void (^)(NSString *cmd))onCopyCmd {
    if ((self = [super initWithFrame:NSMakeRect(0, 0, width, 110)])) {
        self.wantsLayer = YES;
        self.layer.cornerRadius = 11.0;
        self.layer.cornerCurve = kCACornerCurveContinuous;
        self.layer.backgroundColor = SC_W(trashed ? 0.035 : 0.058).CGColor;
        self.layer.borderColor = SC_W(0.095).CGColor;
        self.layer.borderWidth = 0.7;

        NSString *tier = [item[@"tier"] isKindOfClass:[NSString class]] ? item[@"tier"] : @"review";
        NSColor *accent = trashed ? SC_W(0.35) : SCTierColor(tier);
        NSString *name = [item[@"display_name"] isKindOfClass:[NSString class]] ? item[@"display_name"] : @"未知目录";
        NSString *cat = [item[@"category"] isKindOfClass:[NSString class]] ? item[@"category"] : @"";
        NSString *sizeHuman = [item[@"size_human"] isKindOfClass:[NSString class]] ? item[@"size_human"] : @"";
        NSString *path = [item[@"path"] isKindOfClass:[NSString class]] ? item[@"path"] : @"";
        NSString *dispPath = [item[@"display_path"] isKindOfClass:[NSString class]] ? item[@"display_path"] : path;
        NSString *what = [item[@"what_is_it"] isKindOfClass:[NSString class]] ? item[@"what_is_it"] : @"";
        NSString *why = [item[@"why_safe_or_not"] isKindOfClass:[NSString class]] ? item[@"why_safe_or_not"] : @"";
        NSString *cmd = [item[@"action_command"] isKindOfClass:[NSString class]] ? item[@"action_command"] : @"";
        BOOL isDir = [item[@"is_dir"] boolValue];
        BOOL canTrash = [item[@"can_trash"] boolValue] && !trashed;
        NSInteger fileCount = [item[@"file_count"] integerValue];
        NSInteger ageDays = [item[@"newest_age_days"] integerValue];

        NSDictionary *safety = [item[@"safety"] isKindOfClass:[NSDictionary class]] ? item[@"safety"] : @{};
        BOOL hardProtected = [safety[@"hard_protected"] boolValue];
        NSArray *launchdRefs = [safety[@"launchd_refs"] isKindOfClass:[NSArray class]] ? safety[@"launchd_refs"] : @[];
        NSArray *symlinkRefs = [safety[@"symlink_refs"] isKindOfClass:[NSArray class]] ? safety[@"symlink_refs"] : @[];
        NSArray *activeProcs = [safety[@"active_procs"] isKindOfClass:[NSArray class]] ? safety[@"active_procs"] : @[];
        if (hardProtected) canTrash = NO;

        const CGFloat padL = 16.0;
        const CGFloat padR = 13.0;
        const CGFloat contentW = MAX(200.0, width - padL - padR);
        CGFloat y = 10.0;

        /* Row 1: Tier badge + Name + Category + Size */
        NSTextField *badge = SCMakeLabel(SC_Font(9.5, NSFontWeightSemibold), accent, NSTextAlignmentCenter, NO);
        badge.stringValue = trashed ? @"已移废纸篓" : SCTierLabel(tier);
        badge.wantsLayer = YES;
        badge.layer.cornerRadius = 5.0;
        badge.layer.backgroundColor = [accent colorWithAlphaComponent:0.16].CGColor;
        CGFloat badgeW = trashed ? 62.0 : 52.0;
        badge.frame = NSMakeRect(padL, y + 1.5, badgeW, 16.0);
        [self addSubview:badge];

        NSTextField *sizeLbl = SCMakeLabel(SC_Rounded(14.5, NSFontWeightBold),
                                           trashed ? SC_W(0.42) : [NSColor whiteColor],
                                           NSTextAlignmentRight, NO);
        sizeLbl.stringValue = sizeHuman;
        sizeLbl.frame = NSMakeRect(width - padR - 86, y - 1, 86, 20);
        [self addSubview:sizeLbl];

        NSString *titleStr = cat.length ? [NSString stringWithFormat:@"%@  ·  %@", name, cat] : name;
        NSTextField *titleLbl = SCMakeLabel(SC_Font(13.0, NSFontWeightSemibold),
                                            trashed ? SC_W(0.48) : [NSColor whiteColor],
                                            NSTextAlignmentLeft, NO);
        titleLbl.stringValue = titleStr;
        titleLbl.frame = NSMakeRect(padL + badgeW + 8, y, MAX(80, width - padR - 92 - (padL + badgeW + 8)), 19);
        [self addSubview:titleLbl];
        y += 22.0;

        /* Row 2: Path + file metadata + safety badges */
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
        y += 18.0;

        /* Row 3: What is it */
        NSString *whatLine = [NSString stringWithFormat:@"这是什么：%@", what];
        NSFont *bodyFont = SC_Font(11.5, NSFontWeightRegular);
        CGFloat whatH = SCMeasureTextHeight(whatLine, bodyFont, contentW);
        NSTextField *whatLbl = SCMakeLabel(bodyFont, SC_W(trashed ? 0.45 : 0.86), NSTextAlignmentLeft, YES);
        whatLbl.stringValue = whatLine;
        whatLbl.frame = NSMakeRect(padL, y, contentW, whatH);
        [self addSubview:whatLbl];
        y += whatH + 4.0;

        /* Row 4: Optimization advice / risk explanation */
        NSString *whyLine = [NSString stringWithFormat:@"优化建议：%@", why];
        CGFloat whyH = SCMeasureTextHeight(whyLine, bodyFont, contentW);
        NSColor *whyColor = trashed ? SC_W(0.40)
            : ([tier isEqualToString:@"safe"] ? SC_RGB(0.62, 0.95, 0.78, 0.95)
               : ([tier isEqualToString:@"review"] ? SC_RGB(1.0, 0.88, 0.62, 0.95)
                  : SC_RGB(1.0, 0.70, 0.72, 0.92)));
        NSTextField *whyLbl = SCMakeLabel(bodyFont, whyColor, NSTextAlignmentLeft, YES);
        whyLbl.stringValue = whyLine;
        whyLbl.frame = NSMakeRect(padL, y, contentW, whyH);
        [self addSubview:whyLbl];
        y += whyH + 8.0;

        /* Row 5: Action buttons + optional command preview */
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

        if (cmd.length > 0 && !trashed) {
            CGFloat bw = 68.0;
            btnX -= bw;
            MPScanPillButton *bCmd = [[MPScanPillButton alloc] initWithTitle:@"复制命令"
                                                                        tint:SC_RGB(0.46, 0.78, 1.0, 1)
                                                                      filled:NO];
            bCmd.frame = NSMakeRect(btnX, y, bw, btnH);
            bCmd.toolTip = cmd;
            bCmd.onClick = ^{ if (onCopyCmd) onCopyCmd(cmd); };
            [self addSubview:bCmd];
            btnX -= 6.0;
        }

        if (isDir && !trashed && path.length > 0) {
            CGFloat bw = 68.0;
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
            CGFloat bw = 68.0;
            btnX -= bw;
            MPScanPillButton *bRev = [[MPScanPillButton alloc] initWithTitle:@"访达查看"
                                                                        tint:SC_W(0.78)
                                                                      filled:NO];
            bRev.frame = NSMakeRect(btnX, y, bw, btnH);
            bRev.onClick = ^{ if (onReveal) onReveal(path); };
            [self addSubview:bRev];
        }

        if (cmd.length > 0 && !trashed) {
            CGFloat cmdW = MAX(0, btnX - padL - 10);
            if (cmdW > 90) {
                NSTextField *cmdLbl = SCMakeLabel(SC_Mono(10.0, NSFontWeightRegular), SC_RGB(0.50, 0.84, 1.0, 0.85), NSTextAlignmentLeft, NO);
                cmdLbl.stringValue = [NSString stringWithFormat:@"命令: %@", cmd];
                cmdLbl.frame = NSMakeRect(padL, y + 4, cmdW, 14);
                [self addSubview:cmdLbl];
            }
        }

        y += btnH + 10.0;
        self.frame = NSMakeRect(0, 0, width, y);

        /* Left tier accent stripe */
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
/* MPDiskScanWindowController                                                  */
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

    /* Filter KPI cards */
    MPScanFilterCard *_cardAll;
    MPScanFilterCard *_cardSafe;
    MPScanFilterCard *_cardReview;
    MPScanFilterCard *_cardProtected;
    NSString *_activeFilter; /* @"all" | @"safe" | @"review" | @"protected" */

    /* Summary card */
    NSView *_summaryBox;
    NSTextField *_headlineLbl;
    NSTextField *_summaryLbl;

    /* Items scroll list */
    NSScrollView *_scrollView;
    MPScanFlippedView *_listDocView;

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
    NSMutableSet<NSString *> *_trashedPaths;
    BOOL _isScanning;
    BOOL _isAsking;
    NSTask *_scanTask;
    NSTask *_askTask;
    dispatch_queue_t _ioQueue;
    NSMutableData *_stdoutBuffer;
}

- (instancetype)initWithInitialVolume:(nullable NSString *)volumePath {
    if ((self = [super init])) {
        _ioQueue = dispatch_queue_create("com.giftedprofessor.macpulse.diskscan.io", DISPATCH_QUEUE_SERIAL);
        _trashedPaths = [NSMutableSet set];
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

#pragma mark - Window Construction

- (void)buildWindow {
    NSRect frame = NSMakeRect(0, 0, 880, 680);
    _window = [[NSWindow alloc] initWithContentRect:frame
                                          styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable |
                                                    NSWindowStyleMaskMiniaturizable | NSWindowStyleMaskResizable |
                                                    NSWindowStyleMaskFullSizeContentView
                                            backing:NSBackingStoreBuffered
                                              defer:NO];
    _window.title = @"MacPulse AI 智能扫盘";
    _window.titleVisibility = NSWindowTitleHidden;
    _window.titlebarAppearsTransparent = YES;
    _window.appearance = [NSAppearance appearanceNamed:NSAppearanceNameDarkAqua];
    _window.backgroundColor = [NSColor clearColor];
    _window.opaque = NO;
    _window.minSize = NSMakeSize(700, 540);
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
        (id)SC_RGB(0.07, 0.08, 0.15, 0.84).CGColor,
        (id)SC_RGB(0.04, 0.05, 0.10, 0.92).CGColor,
    ];
    _bgTint.startPoint = CGPointMake(0, 1);
    _bgTint.endPoint = CGPointMake(1, 0);
    [vev.layer addSublayer:_bgTint];

    _aura = [CAGradientLayer layer];
    _aura.type = kCAGradientLayerRadial;
    _aura.colors = @[
        (id)SC_RGB(0.16, 0.80, 0.92, 0.20).CGColor,
        (id)SC_RGB(0.16, 0.80, 0.92, 0.0).CGColor,
    ];
    _aura.startPoint = CGPointMake(0.15, 0.92);
    _aura.endPoint = CGPointMake(0.75, 0.20);
    [vev.layer addSublayer:_aura];

    __weak __typeof__(self) weakSelf = self;
    _root = [[MPScanFlippedView alloc] initWithFrame:frame];
    _root.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    _root.onLayout = ^(NSSize sz) { [weakSelf layoutAll:sz]; };
    [vev addSubview:_root];
    _window.contentView = vev;

    /* ---- Header ---- */
    _titleLbl = SCMakeLabel(SC_Font(15.5, NSFontWeightBold), [NSColor whiteColor], NSTextAlignmentLeft, NO);
    _titleLbl.stringValue = @"✦ AI 智能扫盘";
    [_root addSubview:_titleLbl];

    _subLbl = SCMakeLabel(SC_Font(10.5, NSFontWeightRegular), SC_W(0.55), NSTextAlignmentLeft, NO);
    _subLbl.stringValue = @"Gemini 驱动 · APFS 真实物理占用 + 本机服务硬护栏";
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

    /* ---- Status / Progress / Drill bar ---- */
    _statusBar = [[MPScanFlippedView alloc] initWithFrame:NSZeroRect];
    _statusBar.wantsLayer = YES;
    _statusBar.layer.cornerRadius = 8.0;
    _statusBar.layer.backgroundColor = SC_W(0.05).CGColor;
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

    _statusLbl = SCMakeLabel(SC_Font(11.0, NSFontWeightRegular), SC_W(0.80), NSTextAlignmentLeft, NO);
    [_statusBar addSubview:_statusLbl];

    /* ---- KPI Filter Cards ---- */
    void (^onFilter)(NSString *) = ^(NSString *key) {
        MPDiskScanWindowController *s = weakSelf; if (!s) return;
        s->_activeFilter = key;
        [s updateFilterSelection];
        [s rebuildItemList];
    };
    _cardAll = [[MPScanFilterCard alloc] initWithKey:@"all" title:@"扫描覆盖总计" accent:SC_RGB(0.36, 0.78, 1.0, 1)];
    _cardSafe = [[MPScanFilterCard alloc] initWithKey:@"safe" title:@"可放心清理" accent:SCTierColor(@"safe")];
    _cardReview = [[MPScanFilterCard alloc] initWithKey:@"review" title:@"建议确认 / 外移" accent:SCTierColor(@"review")];
    _cardProtected = [[MPScanFilterCard alloc] initWithKey:@"protected" title:@"系统与服务保护" accent:SCTierColor(@"protected")];
    for (MPScanFilterCard *c in @[ _cardAll, _cardSafe, _cardReview, _cardProtected ]) {
        c.onClick = onFilter;
        [_root addSubview:c];
    }
    [self updateFilterSelection];

    /* ---- Summary Card ---- */
    _summaryBox = [[MPScanFlippedView alloc] initWithFrame:NSZeroRect];
    _summaryBox.wantsLayer = YES;
    _summaryBox.layer.cornerRadius = 11.0;
    _summaryBox.layer.cornerCurve = kCACornerCurveContinuous;
    _summaryBox.layer.backgroundColor = SC_RGB(0.14, 0.65, 0.85, 0.10).CGColor;
    _summaryBox.layer.borderColor = SC_RGB(0.22, 0.80, 0.96, 0.28).CGColor;
    _summaryBox.layer.borderWidth = 0.8;
    [_root addSubview:_summaryBox];

    _headlineLbl = SCMakeLabel(SC_Font(12.5, NSFontWeightSemibold), SC_RGB(0.62, 0.93, 1.0, 1), NSTextAlignmentLeft, NO);
    _headlineLbl.stringValue = @"点击右上角「开始扫盘」，由 Gemini 拆解磁盘黑盒";
    [_summaryBox addSubview:_headlineLbl];

    _summaryLbl = SCMakeLabel(SC_Font(11.5, NSFontWeightRegular), SC_W(0.84), NSTextAlignmentLeft, YES);
    _summaryLbl.stringValue = @"自动过滤 APFS 零占用克隆体，先核验本机 LaunchAgent、软链与运行中进程护栏，再按绿/黄/红三层给出大白话优化方案。";
    [_summaryBox addSubview:_summaryLbl];

    /* ---- Scrollable Item List ---- */
    _scrollView = [[NSScrollView alloc] initWithFrame:NSZeroRect];
    _scrollView.drawsBackground = NO;
    _scrollView.hasVerticalScroller = YES;
    _scrollView.autohidesScrollers = YES;
    _scrollView.borderType = NSNoBorder;
    _listDocView = [[MPScanFlippedView alloc] initWithFrame:NSMakeRect(0, 0, 760, 200)];
    _scrollView.documentView = _listDocView;
    [_root addSubview:_scrollView];

    /* ---- Bottom Gemini Q&A Answer Box (collapsible) ---- */
    _qaAnswerBox = [[MPScanFlippedView alloc] initWithFrame:NSZeroRect];
    _qaAnswerBox.wantsLayer = YES;
    _qaAnswerBox.layer.cornerRadius = 10.0;
    _qaAnswerBox.layer.backgroundColor = SC_RGB(0.16, 0.12, 0.30, 0.68).CGColor;
    _qaAnswerBox.layer.borderColor = SC_RGB(0.60, 0.50, 1.0, 0.38).CGColor;
    _qaAnswerBox.layer.borderWidth = 0.8;
    _qaAnswerBox.hidden = YES;
    [_root addSubview:_qaAnswerBox];

    _qaAnswerScroll = [[NSScrollView alloc] initWithFrame:NSZeroRect];
    _qaAnswerScroll.drawsBackground = NO;
    _qaAnswerScroll.hasVerticalScroller = YES;
    _qaAnswerScroll.autohidesScrollers = YES;
    _qaAnswerScroll.borderType = NSNoBorder;
    _qaAnswerText = [[NSTextView alloc] initWithFrame:NSMakeRect(0, 0, 680, 100)];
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
    _qaInput.placeholderString = @"向 Gemini 追问这次扫盘结果，例如：「Desktop 里的 64G 录屏怎么处理最稳？」（回车发送）";
    _qaInput.delegate = self;
    [_qaBar addSubview:_qaInput];

    _qaSendBtn = [[MPScanPillButton alloc] initWithTitle:@"问 Gemini" tint:SC_RGB(0.62, 0.52, 1.0, 1) filled:YES];
    _qaSendBtn.onClick = ^{ [weakSelf submitFollowUpQuestion]; };
    [_qaBar addSubview:_qaSendBtn];

    [self layoutAll:frame.size];
}

- (void)layoutAll:(NSSize)sz {
    const CGFloat pad = 16.0;
    const CGFloat innerW = MAX(400.0, sz.width - 2 * pad);
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    _bgTint.frame = CGRectMake(0, 0, sz.width, sz.height);
    _aura.frame = CGRectMake(0, 0, sz.width, sz.height);
    [CATransaction commit];

    /* Header row (below macOS traffic lights) */
    CGFloat y = 32.0;
    CGFloat rx = sz.width - pad;

    CGFloat exportW = 64.0;
    rx -= exportW;
    _exportBtn.frame = NSMakeRect(rx, y + 3, exportW, 24);
    rx -= 8.0;

    CGFloat scanW = 78.0;
    rx -= scanW;
    _scanBtn.frame = NSMakeRect(rx, y + 3, scanW, 24);
    rx -= 8.0;

    CGFloat modelW = 178.0;
    rx -= modelW;
    _modelPopup.frame = NSMakeRect(rx, y + 4, modelW, 22);
    rx -= 8.0;

    CGFloat volW = 122.0;
    rx -= volW;
    _volumePopup.frame = NSMakeRect(rx, y + 4, volW, 22);

    CGFloat leftW = MAX(140.0, rx - pad - 10.0);
    _titleLbl.frame = NSMakeRect(pad, y - 2, leftW, 20);
    _subLbl.frame = NSMakeRect(pad, y + 18, leftW, 14);
    y += 38.0;

    /* Progress / drill bar */
    if (!_statusBar.hidden) {
        _statusBar.frame = NSMakeRect(pad, y, innerW, 28);
        CGFloat sx = 10.0;
        if (!_backToRootBtn.hidden) {
            _backToRootBtn.frame = NSMakeRect(sx, 3, 82, 22);
            sx += 90.0;
        }
        if (!_progressBar.hidden) {
            _progressBar.frame = NSMakeRect(sx, 7, 150, 14);
            sx += 160.0;
        }
        _statusLbl.frame = NSMakeRect(sx, 6, MAX(60, innerW - sx - 10), 16);
        y += 34.0;
    }

    /* 4 KPI Filter Cards */
    const CGFloat cardGap = 8.0;
    const CGFloat cardW = floor((innerW - 3 * cardGap) / 4.0);
    const CGFloat cardH = 56.0;
    NSArray<MPScanFilterCard *> *cards = @[ _cardAll, _cardSafe, _cardReview, _cardProtected ];
    for (NSUInteger i = 0; i < cards.count; i++) {
        CGFloat w = (i == cards.count - 1) ? (innerW - i * (cardW + cardGap)) : cardW;
        cards[i].frame = NSMakeRect(pad + i * (cardW + cardGap), y, w, cardH);
    }
    y += cardH + 10.0;

    /* Summary card */
    CGFloat sumTextW = innerW - 24.0;
    CGFloat sumH = SCMeasureTextHeight(_summaryLbl.stringValue, _summaryLbl.font, sumTextW);
    CGFloat boxH = MIN(118.0, 10 + 18 + 4 + sumH + 10);
    _summaryBox.frame = NSMakeRect(pad, y, innerW, boxH);
    _headlineLbl.frame = NSMakeRect(12, 9, sumTextW, 18);
    _summaryLbl.frame = NSMakeRect(12, 30, sumTextW, MAX(18, boxH - 38));
    y += boxH + 10.0;

    /* Bottom Q&A Bar */
    const CGFloat qaBarH = 38.0;
    CGFloat bottomY = sz.height - pad - qaBarH;
    _qaBar.frame = NSMakeRect(pad, bottomY, innerW, qaBarH);
    CGFloat sendW = 80.0;
    _qaSendBtn.frame = NSMakeRect(innerW - sendW - 7, 7, sendW, 24);
    _qaInput.frame = NSMakeRect(12, 9, MAX(120, innerW - sendW - 26), 20);

    CGFloat scrollBottom = bottomY - 10.0;
    if (_qaAnswerVisible) {
        const CGFloat ansH = 128.0;
        CGFloat ansY = bottomY - 8.0 - ansH;
        _qaAnswerBox.hidden = NO;
        _qaAnswerBox.frame = NSMakeRect(pad, ansY, innerW, ansH);
        _qaCloseBtn.frame = NSMakeRect(innerW - 54, 7, 46, 20);
        _qaAnswerScroll.frame = NSMakeRect(6, 6, innerW - 66, ansH - 12);
        scrollBottom = ansY - 8.0;
    } else {
        _qaAnswerBox.hidden = YES;
    }

    /* Item Scroll List */
    CGFloat scrollH = MAX(120.0, scrollBottom - y);
    _scrollView.frame = NSMakeRect(pad, y, innerW, scrollH);

    /* Reflow card widths if window resized horizontally */
    CGFloat listW = MAX(360.0, _scrollView.contentSize.width);
    if (fabs(_listDocView.frame.size.width - listW) > 2.0 && _currentResult != nil) {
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
        if (!p.length || [p isEqualToString:@"/"]) continue;
        if ([p hasPrefix:@"/System/Volumes"]) continue;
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

- (nullable NSString *)resolveScannerScript {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *bundled = [[NSBundle mainBundle] pathForResource:@"smart_disk_scan" ofType:@"py"];
    if (bundled.length && [fm fileExistsAtPath:bundled]) return bundled;
    NSString *repo = @"/Volumes/SN580X/coding/05-本机服务与工具/电脑组件/scanner/smart_disk_scan.py";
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
    if (_askTask) {
        if (_askTask.isRunning) [_askTask terminate];
        _askTask = nil;
    }
    _isScanning = NO;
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

#pragma mark - Cached Scan Auto-Load

- (void)loadCachedScanIfAvailable {
    NSString *cachePath = [NSHomeDirectory() stringByAppendingPathComponent:@".cache/macpulse/last_scan_latest.json"];
    NSData *data = [NSData dataWithContentsOfFile:cachePath];
    if (!data.length) return;
    NSDictionary *obj = [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL];
    if (![obj isKindOfClass:[NSDictionary class]] || ![obj[@"items"] isKindOfClass:[NSArray class]]) return;
    [self applyScanResult:obj];
}

#pragma mark - Scanning Execution (Streaming NDJSON)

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
    NSString *script = [self resolveScannerScript];
    if (!py || !script) {
        _statusBar.hidden = NO;
        _progressBar.hidden = YES;
        _statusLbl.stringValue = @"未找到 Python3 或 smart_disk_scan.py，请检查安装。";
        [self layoutAll:_root.bounds.size];
        return;
    }

    _isScanning = YES;
    _currentDrillPath = [drillPath copy];
    _scanBtn.title = @"停止";
    _scanBtn.tintColor = SC_RGB(0.96, 0.36, 0.42, 1);
    _statusBar.hidden = NO;
    _backToRootBtn.hidden = (drillPath == nil);
    _progressBar.hidden = NO;
    _progressBar.doubleValue = 4.0;
    _statusLbl.stringValue = drillPath ? [NSString stringWithFormat:@"正在深入透视 %@…", drillPath]
                                       : @"正在启动 APFS 扫盘与安全护栏核验…";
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
        if (!chunk.length) {
            fh.readabilityHandler = nil;
            return;
        }
        MPDiskScanWindowController *s = weakSelf;
        if (!s) return;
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
        _isScanning = NO;
        _scanTask = nil;
        _scanBtn.title = @"开始扫盘";
        _scanBtn.tintColor = SC_RGB(0.16, 0.78, 0.92, 1);
        _progressBar.hidden = YES;
        _statusLbl.stringValue = [NSString stringWithFormat:@"启动扫盘引擎失败：%@", launchErr.localizedDescription ?: @""];
    }
}

/* Called on _ioQueue */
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
        } else if ([kind isEqualToString:@"result"]) {
            NSDictionary *data = [evt[@"data"] isKindOfClass:[NSDictionary class]] ? evt[@"data"] : nil;
            if (data) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    [self applyScanResult:data];
                });
            }
        }
    }
}

#pragma mark - Render Scan Result

- (void)applyScanResult:(NSDictionary *)res {
    _currentResult = res;
    _exportBtn.enabled = YES;
    [_trashedPaths removeAllObjects];

    NSDictionary *vol = [res[@"volume"] isKindOfClass:[NSDictionary class]] ? res[@"volume"] : @{};
    NSDictionary *stats = [res[@"stats"] isKindOfClass:[NSDictionary class]] ? res[@"stats"] : @{};
    NSDictionary *ai = [res[@"ai"] isKindOfClass:[NSDictionary class]] ? res[@"ai"] : @{};

    NSString *modelUsed = [ai[@"model_used"] isKindOfClass:[NSString class]] ? ai[@"model_used"] : @"Gemini";
    double totalSec = [res[@"total_ms"] doubleValue] / 1000.0;
    NSString *genAt = [res[@"generated_at"] isKindOfClass:[NSString class]] ? res[@"generated_at"] : @"";
    if (genAt.length >= 16) genAt = [[genAt substringWithRange:NSMakeRange(5, 11)] stringByReplacingOccurrencesOfString:@"T" withString:@" "];

    NSString *avail = [vol[@"avail_human"] isKindOfClass:[NSString class]] ? vol[@"avail_human"] : @"";
    _subLbl.stringValue = [NSString stringWithFormat:@"剩 %@  ·  %@  ·  %.1fs  ·  %@",
                           avail, modelUsed, totalSec, genAt];

    _cardAll.valueLabel.stringValue = stats[@"scanned_total_human"] ?: @"--";
    NSArray *items = [res[@"items"] isKindOfClass:[NSArray class]] ? res[@"items"] : @[];
    _cardAll.subLabel.stringValue = [NSString stringWithFormat:@"%lu 项", (unsigned long)items.count];

    _cardSafe.valueLabel.stringValue = stats[@"safe_human"] ?: @"0 B";
    _cardSafe.subLabel.stringValue = [NSString stringWithFormat:@"%ld 项", (long)[stats[@"safe_count"] integerValue]];

    _cardReview.valueLabel.stringValue = stats[@"review_human"] ?: @"0 B";
    _cardReview.subLabel.stringValue = [NSString stringWithFormat:@"%ld 项", (long)[stats[@"review_count"] integerValue]];

    _cardProtected.valueLabel.stringValue = stats[@"protected_human"] ?: @"0 B";
    _cardProtected.subLabel.stringValue = [NSString stringWithFormat:@"%ld 项", (long)[stats[@"protected_count"] integerValue]];

    NSString *headline = [res[@"headline"] isKindOfClass:[NSString class]] ? res[@"headline"] : @"扫盘完成";
    NSString *summary = [res[@"summary"] isKindOfClass:[NSString class]] ? res[@"summary"] : @"";
    NSArray *recs = [res[@"top_recommendations"] isKindOfClass:[NSArray class]] ? res[@"top_recommendations"] : @[];
    NSMutableString *fullSum = [NSMutableString stringWithString:summary];
    if (recs.count > 0) {
        if (fullSum.length) [fullSum appendString:@"\n"];
        for (NSUInteger i = 0; i < MIN((NSUInteger)3, recs.count); i++) {
            [fullSum appendFormat:@"%s• %@", i == 0 ? "" : "   ", recs[i]];
        }
    }
    _headlineLbl.stringValue = [NSString stringWithFormat:@"✦ %@", headline];
    _summaryLbl.stringValue = fullSum;

    NSString *drill = [res[@"drill_path"] isKindOfClass:[NSString class]] ? res[@"drill_path"] : nil;
    _currentDrillPath = drill;
    if (drill.length && !_isScanning) {
        _statusBar.hidden = NO;
        _backToRootBtn.hidden = NO;
        _progressBar.hidden = YES;
        _statusLbl.stringValue = [NSString stringWithFormat:@"当前深入透视：%@", drill];
    }

    [self layoutAll:_root.bounds.size];
    [self rebuildItemList];
}

- (void)updateFilterSelection {
    _cardAll.selected = [_activeFilter isEqualToString:@"all"];
    _cardSafe.selected = [_activeFilter isEqualToString:@"safe"];
    _cardReview.selected = [_activeFilter isEqualToString:@"review"];
    _cardProtected.selected = [_activeFilter isEqualToString:@"protected"];
}

- (void)rebuildItemList {
    for (NSView *sub in [_listDocView.subviews copy]) {
        [sub removeFromSuperview];
    }
    NSArray *items = [_currentResult[@"items"] isKindOfClass:[NSArray class]] ? _currentResult[@"items"] : @[];
    CGFloat listW = MAX(360.0, _scrollView.contentSize.width);
    CGFloat y = 2.0;

    __weak __typeof__(self) weakSelf = self;
    NSInteger shown = 0;
    for (NSDictionary *item in items) {
        if (![item isKindOfClass:[NSDictionary class]]) continue;
        NSString *tier = [item[@"tier"] isKindOfClass:[NSString class]] ? item[@"tier"] : @"review";
        if (![_activeFilter isEqualToString:@"all"] && ![tier isEqualToString:_activeFilter]) continue;

        NSString *p = [item[@"path"] isKindOfClass:[NSString class]] ? item[@"path"] : @"";
        BOOL trashed = p.length && [_trashedPaths containsObject:p];
        MPScanItemCard *card = [[MPScanItemCard alloc] initWithItem:item
                                                              width:listW - 4.0
                                                            trashed:trashed
                                                           onReveal:^(NSString *path) {
            NSURL *u = [NSURL fileURLWithPath:path];
            [[NSWorkspace sharedWorkspace] activateFileViewerSelectingURLs:@[ u ]];
        }
                                                            onDrill:^(NSString *path) {
            [weakSelf startScanWithDrillPath:path];
        }
                                                            onTrash:^(NSDictionary *it) {
            [weakSelf confirmAndTrashItem:it];
        }
                                                          onCopyCmd:^(NSString *cmd) {
            NSPasteboard *pb = [NSPasteboard generalPasteboard];
            [pb clearContents];
            [pb setString:cmd forType:NSPasteboardTypeString];
            [weakSelf showTransientNotice:[NSString stringWithFormat:@"已复制安全命令到剪贴板：%@", cmd]];
        }];
        card.frame = NSMakeRect(0, y, listW - 4.0, card.frame.size.height);
        [_listDocView addSubview:card];
        y += card.frame.size.height + 8.0;
        shown++;
    }

    if (shown == 0) {
        NSTextField *empty = SCMakeLabel(SC_Font(12.0, NSFontWeightRegular), SC_W(0.45), NSTextAlignmentCenter, NO);
        empty.stringValue = _currentResult ? @"该分类下没有命中项目" : @"点击右上角「开始扫盘」即可分析当前磁盘";
        empty.frame = NSMakeRect(0, 60, listW, 20);
        [_listDocView addSubview:empty];
        y = 120.0;
    }

    _listDocView.frame = NSMakeRect(0, 0, listW, MAX(y + 6.0, _scrollView.contentSize.height));
}

- (void)showTransientNotice:(NSString *)msg {
    if (_isScanning) return;
    _statusBar.hidden = NO;
    _progressBar.hidden = YES;
    _backToRootBtn.hidden = (_currentDrillPath.length == 0);
    _statusLbl.stringValue = msg;
    [self layoutAll:_root.bounds.size];
    __weak __typeof__(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        MPDiskScanWindowController *s = weakSelf;
        if (!s || s->_isScanning) return;
        if ([s->_statusLbl.stringValue isEqualToString:msg]) {
            if (!s->_currentDrillPath.length) {
                s->_statusBar.hidden = YES;
                [s layoutAll:s->_root.bounds.size];
            } else {
                s->_statusLbl.stringValue = [NSString stringWithFormat:@"当前深入透视：%@", s->_currentDrillPath];
            }
        }
    });
}

#pragma mark - Reversible Safe Trash Action

- (void)confirmAndTrashItem:(NSDictionary *)item {
    NSString *path = [item[@"path"] isKindOfClass:[NSString class]] ? item[@"path"] : @"";
    NSString *name = [item[@"display_name"] isKindOfClass:[NSString class]] ? item[@"display_name"] : path.lastPathComponent;
    NSString *sizeHuman = [item[@"size_human"] isKindOfClass:[NSString class]] ? item[@"size_human"] : @"";
    NSDictionary *safety = [item[@"safety"] isKindOfClass:[NSDictionary class]] ? item[@"safety"] : @{};
    if (!path.length || [safety[@"hard_protected"] boolValue] ||
        [path hasPrefix:@"/System"] || [path hasPrefix:@"/Library/"] || [path hasPrefix:@"/private/"]) {
        return;
    }

    NSAlert *alert = [[NSAlert alloc] init];
    alert.alertStyle = NSAlertStyleInformational;
    alert.messageText = [NSString stringWithFormat:@"移入废纸篓：%@（%@）", name, sizeHuman];
    alert.informativeText = [NSString stringWithFormat:@"路径：%@\n\n操作采用 macOS 标准废纸篓机制，随时可在废纸篓中一键还原，不会直接永久抹除。", path];
    [alert addButtonWithTitle:@"移入废纸篓"];
    [alert addButtonWithTitle:@"取消"];

    __weak __typeof__(self) weakSelf = self;
    [alert beginSheetModalForWindow:_window completionHandler:^(NSModalResponse resp) {
        if (resp != NSAlertFirstButtonReturn) return;
        MPDiskScanWindowController *s = weakSelf; if (!s) return;
        NSURL *url = [NSURL fileURLWithPath:path];
        NSError *err = nil;
        BOOL ok = [[NSFileManager defaultManager] trashItemAtURL:url resultingItemURL:nil error:&err];
        if (ok) {
            [s->_trashedPaths addObject:path];
            [s rebuildItemList];
            [s showTransientNotice:[NSString stringWithFormat:@"✓ 已将「%@」(%@) 移入废纸篓（可在废纸篓随时还原）", name, sizeHuman]];
        } else {
            [s showTransientNotice:[NSString stringWithFormat:@"移入废纸篓失败：%@", err.localizedDescription ?: @"权限不足或文件正被占用"]];
        }
    }];
}

#pragma mark - Export Markdown Report

- (void)exportMarkdownReport {
    NSString *py = [self resolvePythonPath];
    NSString *script = [self resolveScannerScript];
    if (!py || !script || !_currentResult) return;

    NSSavePanel *sp = [NSSavePanel savePanel];
    sp.title = @"导出 AI 扫盘报告 (.md)";
    NSDateFormatter *df = [[NSDateFormatter alloc] init];
    df.dateFormat = @"yyyyMMdd_HHmm";
    sp.nameFieldStringValue = [NSString stringWithFormat:@"MacPulse_AI扫盘报告_%@.md", [df stringFromDate:[NSDate date]]];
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

#pragma mark - Interactive Gemini Follow-Up Q&A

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
    NSString *script = [self resolveScannerScript];
    if (!py || !script) return;

    _isAsking = YES;
    _qaSendBtn.title = @"思考中…";
    _qaSendBtn.enabled = NO;
    _qaAnswerVisible = YES;
    _qaAnswerText.string = [NSString stringWithFormat:@"提问：%@\n\n正在请 Gemini 结合当前扫盘数据为你分析…", q];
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
        NSError *err = nil;
        if (![task launchAndReturnError:&err]) {
            dispatch_async(dispatch_get_main_queue(), ^{
                MPDiskScanWindowController *s = weakSelf; if (!s) return;
                s->_isAsking = NO;
                s->_askTask = nil;
                s->_qaSendBtn.title = @"问 Gemini";
                s->_qaSendBtn.enabled = YES;
                s->_qaAnswerText.string = [NSString stringWithFormat:@"调用失败：%@", err.localizedDescription ?: @""];
            });
            return;
        }
        NSData *data = [outPipe.fileHandleForReading readDataToEndOfFileAndReturnError:NULL];
        [task waitUntilExit];
        NSDictionary *obj = data.length ? [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL] : nil;
        dispatch_async(dispatch_get_main_queue(), ^{
            MPDiskScanWindowController *s = weakSelf; if (!s) return;
            s->_isAsking = NO;
            s->_askTask = nil;
            s->_qaSendBtn.title = @"问 Gemini";
            s->_qaSendBtn.enabled = YES;
            if ([obj isKindOfClass:[NSDictionary class]] && [obj[@"ok"] boolValue]) {
                NSString *ans = [obj[@"answer"] isKindOfClass:[NSString class]] ? obj[@"answer"] : @"";
                NSString *used = [obj[@"model_used"] isKindOfClass:[NSString class]] ? obj[@"model_used"] : model;
                s->_qaAnswerText.string = [NSString stringWithFormat:@"✦ Gemini (%@) 回复：\n%@", used, ans];
                s->_qaInput.stringValue = @"";
            } else {
                NSString *msg = [obj isKindOfClass:[NSDictionary class]] ? (obj[@"error"] ?: @"未知错误") : @"响应解析失败";
                s->_qaAnswerText.string = [NSString stringWithFormat:@"提问失败：%@", msg];
            }
        });
    });
}

@end
