/*
 * MacPulse v2 — CleanMyMac-style dark glass bento dashboard.
 *
 * Pure AppKit + CoreAnimation, manual top-down frame layout in a flipped
 * coordinate space (zero AutoLayout solver work). Every dynamic string is
 * formatted into a stack C buffer and compared with strcmp() against a cached
 * copy; an NSString is only created when the text really changed.
 */
#import "MPDashboardView.h"
#import "MPGauges.h"
#import <QuartzCore/QuartzCore.h>
#include <string.h>
#include <math.h>
#include <time.h>

const CGFloat MPDashboardWidgetWidth = 356.0;

/* ------------------------------------------------------------------------ */
/* Layout constants                                                          */
/* ------------------------------------------------------------------------ */
#define MP_PAD_X        13.0
#define MP_PAD_Y        14.0
#define MP_GAP          10.0
#define MP_INNER        (356.0 - 2.0 * MP_PAD_X)   /* 330 */
#define MP_CARD_W       160.0
#define MP_HEADER_H     42.0
#define MP_RING_CARD_H  134.0
#define MP_FOOTER_H     48.0
#define MP_CPU_DRAWER_H 161.0
#define MP_MEM_DRAWER_H 184.0
#define MP_SET_DRAWER_H 259.0
#define MP_AI_CARD_H    145.0   /* 11 + 16 + 9 + 44 + 10 + 44 + 11 */
#define MP_AI_ROW_H     44.0
#define MP_PILL_H       40.0
#define MP_STRIP_H      30.0
#define MP_MAX_EXTRA    4
#define MP_CSTR         128

typedef char mp_cstr_t[MP_CSTR];

/* ------------------------------------------------------------------------ */
/* Small helpers                                                             */
/* ------------------------------------------------------------------------ */
static inline NSColor *MPRGB(CGFloat r, CGFloat g, CGFloat b, CGFloat a) {
    return [NSColor colorWithSRGBRed:r green:g blue:b alpha:a];
}
static inline NSColor *MPWhite(CGFloat a) { return [NSColor colorWithWhite:1.0 alpha:a]; }

static NSFont *MPFont(CGFloat size, NSFontWeight w) { return [NSFont systemFontOfSize:size weight:w]; }
static NSFont *MPMono(CGFloat size, NSFontWeight w) { return [NSFont monospacedDigitSystemFontOfSize:size weight:w]; }
static NSFont *MPRounded(CGFloat size, NSFontWeight w) {
    NSFont *base = [NSFont monospacedDigitSystemFontOfSize:size weight:w];
    NSFontDescriptor *d = [base.fontDescriptor fontDescriptorWithDesign:NSFontDescriptorSystemDesignRounded];
    NSFont *f = d ? [NSFont fontWithDescriptor:d size:size] : nil;
    return f ?: base;
}

static NSColor *MPHealthColor(mp_health_level_t l) {
    switch (l) {
        case MP_HEALTH_CAUTION:  return MPRGB(0.98, 0.72, 0.22, 1);
        case MP_HEALTH_CRITICAL: return MPRGB(0.99, 0.36, 0.42, 1);
        case MP_HEALTH_GOOD:
        default:                 return MPRGB(0.22, 0.87, 0.57, 1);
    }
}
static NSColor *MPPressureColor(mp_pressure_t p) {
    switch (p) {
        case MP_PRESSURE_WARNING:  return MPRGB(0.98, 0.72, 0.22, 1);
        case MP_PRESSURE_CRITICAL: return MPRGB(0.99, 0.36, 0.42, 1);
        case MP_PRESSURE_NORMAL:
        default:                   return MPRGB(0.22, 0.87, 0.57, 1);
    }
}
static const char *MPPressureLabel(mp_pressure_t p) {
    switch (p) {
        case MP_PRESSURE_WARNING:  return "压力偏高";
        case MP_PRESSURE_CRITICAL: return "内存紧张";
        case MP_PRESSURE_NORMAL:
        default:                   return "压力正常";
    }
}
static NSColor *MPThermalColor(mp_thermal_t t) {
    switch (t) {
        case MP_THERMAL_FAIR:     return MPRGB(0.98, 0.72, 0.22, 1);
        case MP_THERMAL_SERIOUS:  return MPRGB(0.99, 0.52, 0.24, 1);
        case MP_THERMAL_CRITICAL: return MPRGB(0.99, 0.36, 0.42, 1);
        case MP_THERMAL_NOMINAL:
        default:                  return MPRGB(0.22, 0.87, 0.57, 1);
    }
}
static const char *MPThermalLabel(mp_thermal_t t) {
    switch (t) {
        case MP_THERMAL_FAIR:     return "机身温热";
        case MP_THERMAL_SERIOUS:  return "机身偏热";
        case MP_THERMAL_CRITICAL: return "温度过高";
        case MP_THERMAL_NOMINAL:
        default:                  return "温控正常";
    }
}
static void MPDiskColors(mp_health_level_t l, NSColor *__strong *start, NSColor *__strong *end) {
    switch (l) {
        case MP_HEALTH_CAUTION:
            *start = MPRGB(0.97, 0.64, 0.16, 1); *end = MPRGB(1.0, 0.78, 0.26, 1); break;
        case MP_HEALTH_CRITICAL:
            *start = MPRGB(0.96, 0.28, 0.42, 1); *end = MPRGB(1.0, 0.46, 0.36, 1); break;
        case MP_HEALTH_GOOD:
        default:
            *start = MPRGB(0.08, 0.72, 0.88, 1); *end = MPRGB(0.22, 0.88, 0.66, 1); break;
    }
}

static NSImage *MPSymbol(NSString *name, CGFloat pt, NSFontWeight w) {
    NSImage *img = [NSImage imageWithSystemSymbolName:name accessibilityDescription:nil];
    if (!img) return nil;
    NSImageSymbolConfiguration *c = [NSImageSymbolConfiguration configurationWithPointSize:pt weight:w];
    return [img imageWithSymbolConfiguration:c] ?: img;
}

/* Theme palette (mirrors v1 ThemePalette). */
typedef struct {
    CGFloat tintTop[4], tintBottom[4];
    CGFloat cardFill, cardHover, cardBorder, outerTop, outerBottom;
    NSVisualEffectMaterial material;
} mp_palette_t;

static mp_palette_t MPPalette(MPGlassTheme t) {
    switch (t) {
        case MPGlassThemeObsidian:
            return (mp_palette_t){ {0.06, 0.06, 0.08, 0.88}, {0.03, 0.03, 0.05, 0.92},
                                   0.055, 0.095, 0.08, 0.18, 0.05, NSVisualEffectMaterialPopover };
        case MPGlassThemeFrosted:
            return (mp_palette_t){ {0.11, 0.13, 0.21, 0.42}, {0.07, 0.09, 0.15, 0.52},
                                   0.085, 0.135, 0.14, 0.32, 0.10, NSVisualEffectMaterialHUDWindow };
        case MPGlassThemeMidnight:
        default:
            return (mp_palette_t){ {0.08, 0.09, 0.16, 0.76}, {0.05, 0.06, 0.11, 0.84},
                                   0.065, 0.105, 0.09, 0.24, 0.07, NSVisualEffectMaterialHUDWindow };
    }
}

/* Health aura: 3 tiny radial CGImages built once per process, swapped only
 * when health.level changes. */
static CGImageRef MPAuraImage(mp_health_level_t level) {
    static CGImageRef cache[3];
    int idx = (level == MP_HEALTH_CRITICAL) ? 2 : (level == MP_HEALTH_CAUTION ? 1 : 0);
    if (cache[idx]) return cache[idx];

    const size_t px = 128;
    CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGContextRef ctx = CGBitmapContextCreate(NULL, px, px, 8, 0, cs,
                                             (CGBitmapInfo)kCGImageAlphaPremultipliedLast);
    if (!ctx) { CGColorSpaceRelease(cs); return NULL; }
    CGFloat r, g, b;
    switch (idx) {
        case 2:  r = 0.99; g = 0.36; b = 0.42; break;
        case 1:  r = 0.98; g = 0.72; b = 0.22; break;
        default: r = 0.22; g = 0.87; b = 0.57; break;
    }
    CGFloat comps[8] = { r, g, b, 0.20, r, g, b, 0.0 };
    CGFloat locs[2] = { 0.0, 1.0 };
    CGGradientRef grad = CGGradientCreateWithColorComponents(cs, comps, locs, 2);
    CGFloat scale = (CGFloat)px / 210.0;
    CGPoint c = CGPointMake(0, (CGFloat)px); /* top-left of resulting image */
    CGContextDrawRadialGradient(ctx, grad, c, 6.0 * scale, c, (CGFloat)px, 0);
    cache[idx] = CGBitmapContextCreateImage(ctx);
    CGGradientRelease(grad);
    CGContextRelease(ctx);
    CGColorSpaceRelease(cs);
    return cache[idx];
}

static NSImage *MPRoundedMaskImage(CGFloat radius) {
    CGFloat d = radius * 2.0 + 1.0;
    NSImage *img = [NSImage imageWithSize:NSMakeSize(d, d) flipped:NO drawingHandler:^BOOL(NSRect rect) {
        [[NSColor blackColor] setFill];
        [[NSBezierPath bezierPathWithRoundedRect:rect xRadius:radius yRadius:radius] fill];
        return YES;
    }];
    img.capInsets = NSEdgeInsetsMake(radius, radius, radius, radius);
    img.resizingMode = NSImageResizingModeStretch;
    return img;
}

/* ------------------------------------------------------------------------ */
/* Lightweight view primitives                                               */
/* ------------------------------------------------------------------------ */

/* Read-only label as a bare CATextLayer: no NSView, no NSTextFieldCell, no
 * _NSViewLayoutAux / autoresizing constraints, never participates in
 * hit-testing (window stays draggable). Frames use the host view's flipped
 * coordinates; setFrame: applies the same 2pt horizontal text inset that
 * NSTextFieldCell used, so existing layout coordinates keep pixel parity. */
#define MP_LABEL_INSET 2.0

@interface MPLabel : CATextLayer
@property (nonatomic, strong) NSFont *mpFont;
@property (nonatomic, strong) NSColor *mpColor;
@property (nonatomic, copy) NSString *stringValue;
/* Measured single-line width of the current string (no inset). */
- (CGFloat)textWidth;
@end

@implementation MPLabel
- (void)setFrame:(CGRect)frame {
    [super setFrame:CGRectInset(frame, MP_LABEL_INSET, 0)];
}
- (void)setMpFont:(NSFont *)f {
    if (f == _mpFont || [f isEqual:_mpFont]) return;
    _mpFont = f;
    self.font = (__bridge CFTypeRef)f;
    self.fontSize = f.pointSize;
}
- (void)setMpColor:(NSColor *)c {
    if (c == _mpColor || [c isEqual:_mpColor]) return;
    _mpColor = c;
    self.foregroundColor = c.CGColor;
}
- (void)setStringValue:(NSString *)s {
    _stringValue = [s copy];
    self.string = _stringValue;
}
- (CGFloat)textWidth {
    if (!_stringValue.length || !_mpFont) return 0;
    return ceil([_stringValue sizeWithAttributes:@{ NSFontAttributeName: _mpFont }].width);
}
@end

static NSDictionary *MPNoActions(void) {
    static NSDictionary *d;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSNull *n = [NSNull null];
        d = @{ @"contents": n, @"string": n, @"position": n, @"bounds": n, @"frame": n,
               @"hidden": n, @"foregroundColor": n, @"font": n, @"fontSize": n, @"opacity": n };
    });
    return d;
}

static CGFloat MPLineHeight(NSFont *f) {
    return ceil(f.ascender - f.descender + f.leading);
}

static MPLabel *MPMakeLabel(NSFont *font, NSColor *color, NSTextAlignment align) {
    MPLabel *l = [MPLabel layer];
    l.actions = MPNoActions();
    l.contentsScale = 2.0;
    l.wrapped = NO;
    l.truncationMode = kCATruncationEnd;
    l.alignmentMode = align == NSTextAlignmentRight ? kCAAlignmentRight
                    : (align == NSTextAlignmentCenter ? kCAAlignmentCenter : kCAAlignmentLeft);
    l.mpFont = font;
    l.mpColor = color;
    l.stringValue = @"";
    return l;
}

/* strcmp dirty check: NSString only allocated when the text changed. */
static BOOL MPSetText(MPLabel *f, char *cache, const char *s) {
    if (strcmp(cache, s) == 0) return NO;
    strlcpy(cache, s, MP_CSTR);
    f.stringValue = [NSString stringWithUTF8String:cache] ?: @"";
    return YES;
}

@interface MPIconView : NSImageView
@end
@implementation MPIconView
- (NSView *)hitTest:(NSPoint)point { return nil; }
@end

static MPIconView *MPMakeIcon(NSString *name, CGFloat pt, NSFontWeight w, NSColor *tint) {
    MPIconView *v = [[MPIconView alloc] initWithFrame:NSZeroRect];
    v.image = MPSymbol(name, pt, w);
    v.imageScaling = NSImageScaleProportionallyDown;
    v.contentTintColor = tint;
    return v;
}

/* Flipped container whose empty area is transparent to hit-testing. */
@interface MPPassView : NSView
@end
@implementation MPPassView
- (instancetype)initWithFrame:(NSRect)frame {
    if ((self = [super initWithFrame:frame])) {
        self.wantsLayer = YES;
        self.layerContentsRedrawPolicy = NSViewLayerContentsRedrawNever;
    }
    return self;
}
- (BOOL)isFlipped { return YES; }
- (NSView *)hitTest:(NSPoint)point {
    NSView *v = [super hitTest:point];
    return v == self ? nil : v;
}
@end

/* Glass card: rounded continuous layer, optional hover / click / selection. */
@interface MPGlassCard : NSView
@property (nonatomic, assign) BOOL interactive;
@property (nonatomic, assign) BOOL selected;
@property (nonatomic, strong) NSColor *fillColor;
@property (nonatomic, strong) NSColor *hoverFillColor;
@property (nonatomic, strong, nullable) NSColor *selectedFillColor;
@property (nonatomic, strong) NSColor *borderColor;
@property (nonatomic, strong, nullable) NSColor *selectedBorderColor;
@property (nonatomic, assign) CGFloat borderWidth;
@property (nonatomic, assign) CGFloat selectedBorderWidth;
@property (nonatomic, copy, nullable) void (^onClick)(void);
@property (nonatomic, strong, nullable) MPLabel *textLabel;   /* chip / text-button caption */
- (instancetype)initWithRadius:(CGFloat)radius;
- (void)refreshStyle;
@end

@implementation MPGlassCard {
    BOOL _hover;
    BOOL _pressed;
    NSTrackingArea *_tracking;
}
- (instancetype)initWithRadius:(CGFloat)radius {
    if ((self = [super initWithFrame:NSZeroRect])) {
        self.wantsLayer = YES;
        self.layerContentsRedrawPolicy = NSViewLayerContentsRedrawNever;
        self.layer.cornerRadius = radius;
        self.layer.cornerCurve = kCACornerCurveContinuous;
        _fillColor = [NSColor clearColor];
        _hoverFillColor = [NSColor clearColor];
        _borderColor = [NSColor clearColor];
        _borderWidth = 0.6;
        _selectedBorderWidth = 1.0;
    }
    return self;
}
- (BOOL)isFlipped { return YES; }
- (BOOL)mouseDownCanMoveWindow { return !_interactive; }
- (NSView *)hitTest:(NSPoint)point {
    NSView *v = [super hitTest:point];
    if (_interactive) return v ? self : nil;
    return v == self ? nil : v;
}
- (void)refreshStyle {
    NSColor *fill = _fillColor;
    if (_selected && _selectedFillColor) fill = _selectedFillColor;
    else if (_selected || _hover) fill = _hoverFillColor;
    NSColor *border = (_selected && _selectedBorderColor) ? _selectedBorderColor : _borderColor;
    CGFloat bw = (_selected && _selectedBorderColor) ? _selectedBorderWidth : _borderWidth;
    self.layer.backgroundColor = fill.CGColor;
    self.layer.borderColor = border.CGColor;
    self.layer.borderWidth = bw;
}
- (void)setSelected:(BOOL)selected {
    if (_selected == selected) return;
    _selected = selected;
    [self refreshStyle];
}
- (void)setInteractive:(BOOL)interactive {
    _interactive = interactive;
    [self updateTrackingAreas];
}
- (void)updateTrackingAreas {
    if (_tracking) { [self removeTrackingArea:_tracking]; _tracking = nil; }
    if (_interactive) {
        _tracking = [[NSTrackingArea alloc] initWithRect:NSZeroRect
                                                 options:NSTrackingMouseEnteredAndExited | NSTrackingActiveAlways | NSTrackingInVisibleRect
                                                   owner:self
                                                userInfo:nil];
        [self addTrackingArea:_tracking];
    }
    [super updateTrackingAreas];
}
- (void)mouseEntered:(NSEvent *)event { _hover = YES; [self refreshStyle]; }
- (void)mouseExited:(NSEvent *)event { _hover = NO; [self refreshStyle]; }
- (void)viewDidHide { _hover = NO; [self refreshStyle]; [super viewDidHide]; }
- (void)mouseDown:(NSEvent *)event {
    if (!_interactive) { [super mouseDown:event]; return; }
    _pressed = YES;
    self.alphaValue = 0.85;
}
- (void)mouseUp:(NSEvent *)event {
    if (!_interactive) { [super mouseUp:event]; return; }
    self.alphaValue = 1.0;
    if (!_pressed) return;
    _pressed = NO;
    NSPoint p = [self convertPoint:event.locationInWindow fromView:nil];
    if (NSPointInRect(p, self.bounds) && _onClick) _onClick();
}
- (BOOL)acceptsFirstMouse:(NSEvent *)event { return YES; }
@end

/* ------------------------------------------------------------------------ */
/* Dashboard                                                                 */
/* ------------------------------------------------------------------------ */
typedef struct {
    MPLabel *name;
    MPLabel *value;
} mp_proc_row_t;

/* One provider row of the AI 额度 card (Claude / Codex). */
typedef struct {
    MPPassView *host;
    CALayer *dot;
    MPLabel *name;
    CALayer *pillBg;
    MPLabel *pill;
    MPLabel *value;
    MPGradientBarView *bar;
    MPLabel *sub;
    MPLabel *reset;
    int band;            /* -1 unknown, 0 <70%, 1 70-89%, 2 >=90%, 3 unavailable */
} mp_ai_row_t;

@implementation MPDashboardView {
    MPSettings *_settings;
    CGFloat _cornerRadius;
    const mp_engine_t *_lastEngine;
    uint64_t _cpuHistoryVersion, _netHistoryVersion;

    /* background */
    NSVisualEffectView *_effect;
    MPPassView *_backdrop;
    CAGradientLayer *_tint;
    CALayer *_aura;
    MPPassView *_rimView;
    CAGradientLayer *_rim;
    CAShapeLayer *_rimMask;
    MPPassView *_content;

    /* header */
    MPPassView *_header;
    CALayer *_orbHalo, *_orbDot;
    MPLabel *_title, *_subtitle;
    MPPassView *_modePill;
    MPLabel *_modePillLabel;
    MPGlassIconButton *_btnPrimary, *_btnCompact, *_btnGear;
    int _prevLevel;
    BOOL _headerDirty;

    /* full body */
    BOOL _fullBuilt;
    MPGlassCard *_cpuCard, *_memCard, *_storageCard, *_netCard, *_sysCard;
    MPIconView *_cpuChevron, *_memChevron;
    MPLabel *_cpuCores, *_cpuLoad, *_cpuUser, *_cpuSys;
    MPArcGaugeView *_cpuGauge, *_memGauge;
    MPSparklineView *_cpuSpark, *_netSpark;
    MPLabel *_memUsed, *_memComp, *_memSwap;
    MPPassView *_pressPill;
    CALayer *_pressDot;
    MPLabel *_pressLabel;
    int _prevPressure;

    /* storage */
    MPLabel *_storageCount;
    MPGlassCard *_aiScanBtn;
    MPGlassCard *_volRow[1 + MP_MAX_EXTRA];
    MPLabel *_volName[1 + MP_MAX_EXTRA];
    MPLabel *_volAvail[1 + MP_MAX_EXTRA];
    MPGradientBarView *_volBar[1 + MP_MAX_EXTRA];
    MPIconView *_volIcon[1 + MP_MAX_EXTRA];
    MPLabel *_volUsed, *_volPurge;
    char _volPath[1 + MP_MAX_EXTRA][256];
    int _volStatus[1 + MP_MAX_EXTRA];
    int _volIconKind[1 + MP_MAX_EXTRA];
    BOOL _hasRootVol;
    int _extraCount;

    /* footer */
    MPIconView *_netDownIcon, *_netUpIcon;
    MPLabel *_netRx, *_netTx;
    MPIconView *_sysIcon;
    MPLabel *_sysValue, *_sysSub;
    int _footerMode;   /* -1 unknown, 0 thermal, 1 battery */
    int _sysIconKey;

    /* compact */
    BOOL _compactBuilt;
    MPGlassCard *_cCpuPill, *_cMemPill, *_cStrip;
    MPLabel *_cCpuValue, *_cMemValue, *_cDisk, *_cRx, *_cTx;
    MPGradientBarView *_cCpuBar, *_cMemBar;
    MPIconView *_cDiskIcon;
    int _cDiskStatus;

    /* CPU drawer */
    MPGlassCard *_cpuDrawer;
    MPLabel *_cpuDrawerLoad;
    mp_proc_row_t _cpuRows[MP_TOP_PROCS];
    MPLabel *_cpuPlaceholder;

    /* memory drawer */
    MPGlassCard *_memDrawer;
    MPLabel *_memHeadroom;
    MPMemoryBreakdownView *_memBreakdown;
    MPLabel *_memLegend[4];
    mp_proc_row_t _memRows[MP_TOP_PROCS];
    MPLabel *_memPlaceholder;

    /* settings drawer */
    MPGlassCard *_setDrawer;
    NSArray<MPGlassCard *> *_chipsPlacement, *_chipsTheme, *_chipsInterval, *_chipsMenuBar;
    NSSwitch *_loginSwitch;
    MPGlassCard *_btnToggleWidget;
    MPLabel *_btnToggleWidgetLabel;

    /* themed glass cards */
    NSMutableArray<MPGlassCard *> *_themedCards;

    /* process snapshots */
    mp_proc_t _topCPU[MP_TOP_PROCS];
    uint32_t _topCPUCount;
    mp_proc_t _topMem[MP_TOP_PROCS];
    uint32_t _topMemCount;

    /* C-string caches */
    mp_cstr_t c_title, c_subtitle, c_pill;
    mp_cstr_t c_cpuCores, c_cpuLoad, c_cpuUser, c_cpuSys, c_cpuGaugeTxt;
    mp_cstr_t c_memUsed, c_memComp, c_memSwap, c_memGaugeTxt, c_memGaugeSub, c_press;
    mp_cstr_t c_storageCount, c_volName[1 + MP_MAX_EXTRA], c_volAvail[1 + MP_MAX_EXTRA], c_volUsed, c_volPurge;
    mp_cstr_t c_netRx, c_netTx, c_sysValue, c_sysSub;
    mp_cstr_t c_cCpu, c_cMem, c_cDisk, c_cRx, c_cTx;
    mp_cstr_t c_cpuDrawerLoad, c_memHeadroom, c_memLegend[4];
    mp_cstr_t c_cpuRowName[MP_TOP_PROCS], c_cpuRowVal[MP_TOP_PROCS];
    mp_cstr_t c_memRowName[MP_TOP_PROCS], c_memRowVal[MP_TOP_PROCS];
    mp_cstr_t c_toggleWidget;
    int _cpuRowHot[MP_TOP_PROCS];

    /* v2.1 AI quota card */
    mp_ai_quota_t _aiQuota;
    BOOL _hasAIQuota;
    int64_t _aiMinute;
    MPGlassCard *_aiCard;
    MPLabel *_aiFresh;
    MPGlassIconButton *_aiRefreshBtn;
    mp_ai_row_t _aiRows[2];
    mp_cstr_t c_aiFresh, c_aiPill[2], c_aiValue[2], c_aiSub[2], c_aiReset[2];

    /* v2.1 compact AI strip */
    MPGlassCard *_cAIStrip;
    MPLabel *_cAILabel[2];
    int _cAIBand[2];
    mp_cstr_t c_cAI[2];

    /* v2.1 settings switch */
    NSSwitch *_aiSwitch;
}

#pragma mark - Init

- (instancetype)initWithHostMode:(MPDashboardHostMode)hostMode settings:(MPSettings *)settings {
    if ((self = [super initWithFrame:NSMakeRect(0, 0, MPDashboardWidgetWidth, 300)])) {
        _hostMode = hostMode;
        _settings = settings;
        _expandedSection = MPExpandSectionNone;
        _cornerRadius = (hostMode == MPDashboardHostModeDesktopWidget) ? 20.0 : 16.0;
        _prevLevel = -1;
        _prevPressure = -1;
        _footerMode = -1;
        _sysIconKey = -1;
        _cDiskStatus = -1;
        _extraCount = -1;
        for (int i = 0; i < 1 + MP_MAX_EXTRA; i++) { _volStatus[i] = -1; _volIconKind[i] = -1; }
        for (int i = 0; i < MP_TOP_PROCS; i++) _cpuRowHot[i] = -1;
        _aiRows[0].band = _aiRows[1].band = -1;
        _cAIBand[0] = _cAIBand[1] = -1;
        _aiMinute = -1;
        _themedCards = [NSMutableArray arrayWithCapacity:10];

        self.wantsLayer = YES;
        self.layerContentsRedrawPolicy = NSViewLayerContentsRedrawNever;
        self.appearance = [NSAppearance appearanceNamed:NSAppearanceNameDarkAqua];
        self.layer.cornerRadius = _cornerRadius;
        self.layer.cornerCurve = kCACornerCurveContinuous;
        self.layer.masksToBounds = YES;

        [self buildBackground];
        _content = [[MPPassView alloc] initWithFrame:self.bounds];
        _content.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
        [self addSubview:_content];
        [self buildHeader];
        [self addSubview:_rimView]; /* rim on top of everything */

        [self applySettingsAnimated:NO];
    }
    return self;
}

- (BOOL)isFlipped { return YES; }
- (BOOL)isOpaque { return NO; }

#pragma mark - Background

- (void)buildBackground {
    _effect = [[NSVisualEffectView alloc] initWithFrame:self.bounds];
    _effect.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    _effect.material = NSVisualEffectMaterialHUDWindow;
    _effect.blendingMode = NSVisualEffectBlendingModeBehindWindow;
    _effect.state = NSVisualEffectStateActive;
    _effect.appearance = [NSAppearance appearanceNamed:NSAppearanceNameDarkAqua];
    _effect.maskImage = MPRoundedMaskImage(_cornerRadius);
    [self addSubview:_effect];

    _backdrop = [[MPPassView alloc] initWithFrame:self.bounds];
    _backdrop.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    _backdrop.wantsLayer = YES;
    [self addSubview:_backdrop];

    _tint = [CAGradientLayer layer];
    _tint.startPoint = CGPointMake(0, 0);
    _tint.endPoint = CGPointMake(1, 1);
    [_backdrop.layer addSublayer:_tint];

    _aura = [CALayer layer];
    _aura.contentsGravity = kCAGravityResize;
    _aura.frame = CGRectMake(0, 0, 210, 210);
    [_backdrop.layer addSublayer:_aura];

    _rimView = [[MPPassView alloc] initWithFrame:self.bounds];
    _rimView.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    _rimView.wantsLayer = YES;
    _rim = [CAGradientLayer layer];
    _rim.startPoint = CGPointMake(0, 0);
    _rim.endPoint = CGPointMake(1, 1);
    _rimMask = [CAShapeLayer layer];
    _rimMask.fillColor = [NSColor clearColor].CGColor;
    _rimMask.strokeColor = [NSColor blackColor].CGColor;
    _rimMask.lineWidth = 1.0;
    _rim.mask = _rimMask;
    [_rimView.layer addSublayer:_rim];
    [self layoutBackgroundLayers];
}

- (void)layoutBackgroundLayers {
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    CGRect b = self.bounds;
    _tint.frame = b;
    _rim.frame = b;
    _rimMask.frame = b;
    CGFloat r = _cornerRadius - 0.5;
    CGPathRef p = CGPathCreateWithRoundedRect(CGRectInset(b, 0.5, 0.5), r, r, NULL);
    _rimMask.path = p;
    CGPathRelease(p);
    [CATransaction commit];
}

- (void)setFrameSize:(NSSize)newSize {
    BOOL changed = !NSEqualSizes(newSize, self.frame.size);
    [super setFrameSize:newSize];
    if (changed && _tint) [self layoutBackgroundLayers];
}

- (void)applyHealthLevel:(mp_health_level_t)level {
    if ((int)level == _prevLevel) return;
    _prevLevel = (int)level;
    NSColor *c = MPHealthColor(level);
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    _orbHalo.backgroundColor = [c colorWithAlphaComponent:0.24].CGColor;
    _orbDot.backgroundColor = c.CGColor;
    _orbDot.shadowColor = c.CGColor;
    _aura.contents = (__bridge id)MPAuraImage(level);
    [CATransaction commit];
}

#pragma mark - Header

- (void)buildHeader {
    _header = [[MPPassView alloc] initWithFrame:NSMakeRect(MP_PAD_X, MP_PAD_Y, MP_INNER, MP_HEADER_H)];
    [_content addSubview:_header];

    MPPassView *orb = [[MPPassView alloc] initWithFrame:NSMakeRect(0, 9, 24, 24)];
    orb.wantsLayer = YES;
    _orbHalo = [CALayer layer];
    _orbHalo.frame = CGRectMake(0, 0, 24, 24);
    _orbHalo.cornerRadius = 12;
    _orbDot = [CALayer layer];
    _orbDot.frame = CGRectMake(7.5, 7.5, 9, 9);
    _orbDot.cornerRadius = 4.5;
    _orbDot.shadowOpacity = 0.85;
    _orbDot.shadowRadius = 5;
    _orbDot.shadowOffset = CGSizeZero;
    [orb.layer addSublayer:_orbHalo];
    [orb.layer addSublayer:_orbDot];
    [_header addSubview:orb];
    [self applyHealthLevel:MP_HEALTH_GOOD];

    _title = MPMakeLabel(MPFont(13.5, NSFontWeightSemibold), [NSColor whiteColor], NSTextAlignmentLeft);
    _subtitle = MPMakeLabel(MPFont(10.5, NSFontWeightRegular), MPWhite(0.58), NSTextAlignmentLeft);
    [_header.layer addSublayer:_title];
    [_header.layer addSublayer:_subtitle];

    _modePill = [[MPPassView alloc] initWithFrame:NSZeroRect];
    _modePill.wantsLayer = YES;
    _modePill.layer.backgroundColor = MPWhite(0.09).CGColor;
    _modePill.layer.cornerRadius = 8;
    _modePillLabel = MPMakeLabel(MPFont(9, NSFontWeightSemibold), MPWhite(0.65), NSTextAlignmentCenter);
    [_modePill.layer addSublayer:_modePillLabel];
    _modePill.hidden = (_hostMode != MPDashboardHostModeDesktopWidget);
    [_header addSubview:_modePill];

    __weak __typeof__(self) weakSelf = self;
    NSRect bf = NSMakeRect(0, 9, 24, 24);
    if (_hostMode == MPDashboardHostModeDesktopWidget) {
        _btnPrimary = [[MPGlassIconButton alloc] initWithFrame:bf symbolName:@"pin.fill" tooltip:@""];
        _btnPrimary.activeColor = MPRGB(0.36, 0.80, 1.0, 1);
        _btnPrimary.onClick = ^{
            MPDashboardView *s = weakSelf; if (!s) return;
            s->_settings.placementMode = (s->_settings.placementMode == MPPlacementModeFloating)
                ? MPPlacementModeDesktop : MPPlacementModeFloating;
            [s applySettingsAnimated:YES];
        };
        _btnCompact = [[MPGlassIconButton alloc] initWithFrame:bf symbolName:@"rectangle.compress.vertical" tooltip:@""];
        _btnCompact.onClick = ^{
            MPDashboardView *s = weakSelf; if (!s) return;
            BOOL compact = !s->_settings.compactMode;
            s->_settings.compactMode = compact;
            if (compact && (s->_expandedSection == MPExpandSectionCPU || s->_expandedSection == MPExpandSectionMemory)) {
                [s setSection:MPExpandSectionNone];
            }
            [s applySettingsAnimated:YES];
        };
        [_header addSubview:_btnCompact];
    } else {
        _btnPrimary = [[MPGlassIconButton alloc] initWithFrame:bf symbolName:@"macwindow" tooltip:@""];
        _btnPrimary.activeColor = MPRGB(0.22, 0.87, 0.57, 1);
        _btnPrimary.onClick = ^{
            MPDashboardView *s = weakSelf; if (!s) return;
            if (s.onToggleDesktopWidget) s.onToggleDesktopWidget();
            [s applySettingsAnimated:YES];
        };
    }
    [_header addSubview:_btnPrimary];

    _btnGear = [[MPGlassIconButton alloc] initWithFrame:bf symbolName:@"gearshape.fill" tooltip:@"小组件设置"];
    _btnGear.onClick = ^{
        MPDashboardView *s = weakSelf; if (!s) return;
        [s setSection:(s->_expandedSection == MPExpandSectionSettings) ? MPExpandSectionNone : MPExpandSectionSettings];
    };
    [_header addSubview:_btnGear];
    _headerDirty = YES;
}

- (void)layoutHeader {
    _headerDirty = NO;
    CGFloat x = MP_INNER;
    NSArray<NSView *> *buttons = _btnCompact ? @[_btnGear, _btnCompact, _btnPrimary] : @[_btnGear, _btnPrimary];
    for (NSView *b in buttons) {
        x -= 24;
        b.frame = NSMakeRect(x, 9, 24, 24);
        x -= 5;
    }
    CGFloat buttonsLeft = x + 5;
    CGFloat titleX = 34;
    CGFloat maxRight = buttonsLeft - 6;

    /* Mode pill: measured text + 12pt horizontal padding, never below 34x16. */
    CGFloat pillW = 0;
    if (!_modePill.hidden) {
        pillW = MAX(34.0, _modePillLabel.textWidth + 12.0);
        CGFloat lh = MPLineHeight(_modePillLabel.mpFont);
        /* Centered label; frame is widened by the label inset on both sides. */
        _modePillLabel.frame = NSMakeRect(0, floor((16.0 - lh) / 2.0), pillW, lh);
    }
    /* Title: measured text width + 4pt padding, capped before the pill/buttons. */
    CGFloat titleTextW = _title.textWidth;
    CGFloat titleMax = maxRight - titleX - (pillW > 0 ? pillW + 6 : 0);
    CGFloat titleW = MIN(titleTextW + 4 + 2 * MP_LABEL_INSET, MAX(40, titleMax));
    _title.frame = NSMakeRect(titleX, 4, titleW, 18);
    if (pillW > 0) {
        CGFloat textRight = titleX + MIN(titleTextW + MP_LABEL_INSET, titleW);
        CGFloat titleMid = 4 + MPLineHeight(_title.mpFont) / 2.0;
        _modePill.frame = NSMakeRect(ceil(textRight + 6), round(titleMid - 8.0), pillW, 16);
    }
    _subtitle.frame = NSMakeRect(titleX, 23, maxRight - titleX, 15);
}

#pragma mark - Card factories

- (MPGlassCard *)themedCardWithRadius:(CGFloat)radius {
    MPGlassCard *c = [[MPGlassCard alloc] initWithRadius:radius];
    [_themedCards addObject:c];
    return c;
}

- (MPGlassCard *)drawerWithBorder:(NSColor *)border fillAlpha:(CGFloat)a {
    MPGlassCard *c = [[MPGlassCard alloc] initWithRadius:13];
    c.fillColor = [NSColor colorWithWhite:0 alpha:a];
    c.hoverFillColor = c.fillColor;
    c.borderColor = border;
    c.borderWidth = 0.7;
    [c refreshStyle];
    return c;
}

static MPLabel *MPAdd(NSView *parent, MPLabel *l, NSRect f) {
    l.frame = f;
    [parent.layer addSublayer:l];
    return l;
}

#pragma mark - Full body

- (void)ensureFullBody {
    if (_fullBuilt) return;
    _fullBuilt = YES;
    __weak __typeof__(self) weakSelf = self;

    NSColor *cpuA = MPRGB(1.0, 0.30, 0.56, 1);
    NSColor *memA = MPRGB(0.56, 0.37, 0.99, 1);

    /* ---- CPU card ---- */
    _cpuCard = [self themedCardWithRadius:14];
    _cpuCard.interactive = YES;
    _cpuCard.selectedBorderColor = [cpuA colorWithAlphaComponent:0.55];
    _cpuCard.onClick = ^{
        MPDashboardView *s = weakSelf; if (!s) return;
        [s setSection:s->_expandedSection == MPExpandSectionCPU ? MPExpandSectionNone : MPExpandSectionCPU];
    };
    MPIconView *cpuIcon = MPMakeIcon(@"cpu.fill", 10.5, NSFontWeightSemibold, cpuA);
    cpuIcon.frame = NSMakeRect(12, 13, 13, 13);
    [_cpuCard addSubview:cpuIcon];
    MPLabel *cpuT = MPAdd(_cpuCard, MPMakeLabel(MPFont(11.5, NSFontWeightSemibold), MPWhite(0.88), NSTextAlignmentLeft),
                          NSMakeRect(28, 12, 32, 16));
    cpuT.stringValue = @"CPU";
    _cpuCores = MPAdd(_cpuCard, MPMakeLabel(MPFont(9.5, NSFontWeightMedium), MPWhite(0.45), NSTextAlignmentLeft),
                      NSMakeRect(58, 14, 50, 13));
    _cpuChevron = MPMakeIcon(@"chevron.down", 9, NSFontWeightBold, MPWhite(0.45));
    _cpuChevron.frame = NSMakeRect(136, 14, 12, 12);
    [_cpuCard addSubview:_cpuChevron];
    _cpuGauge = [[MPArcGaugeView alloc] initWithFrame:NSMakeRect(12, 40, 56, 56) palette:MPArcPaletteCPU];
    [_cpuCard addSubview:_cpuGauge];
    _cpuSpark = [[MPSparklineView alloc] initWithFrame:NSMakeRect(76, 44, 72, 28)
                                             lineColor:cpuA
                                          topFillColor:[cpuA colorWithAlphaComponent:0.32]
                                       bottomFillColor:[cpuA colorWithAlphaComponent:0.02]];
    [_cpuCard addSubview:_cpuSpark];
    MPLabel *loadT = MPAdd(_cpuCard, MPMakeLabel(MPFont(9.5, NSFontWeightRegular), MPWhite(0.48), NSTextAlignmentLeft),
                           NSMakeRect(76, 77, 28, 13));
    loadT.stringValue = @"负载";
    _cpuLoad = MPAdd(_cpuCard, MPMakeLabel(MPRounded(10.5, NSFontWeightSemibold), MPWhite(0.9), NSTextAlignmentLeft),
                     NSMakeRect(100, 76, 48, 15));
    _cpuUser = MPAdd(_cpuCard, MPMakeLabel(MPMono(9.5, NSFontWeightMedium), MPWhite(0.55), NSTextAlignmentLeft),
                     NSMakeRect(12, 108, 68, 14));
    _cpuSys = MPAdd(_cpuCard, MPMakeLabel(MPMono(9.5, NSFontWeightMedium), MPWhite(0.55), NSTextAlignmentRight),
                    NSMakeRect(80, 108, 68, 14));
    [_content addSubview:_cpuCard];

    /* ---- Memory card ---- */
    _memCard = [self themedCardWithRadius:14];
    _memCard.interactive = YES;
    _memCard.selectedBorderColor = [memA colorWithAlphaComponent:0.55];
    _memCard.onClick = ^{
        MPDashboardView *s = weakSelf; if (!s) return;
        [s setSection:s->_expandedSection == MPExpandSectionMemory ? MPExpandSectionNone : MPExpandSectionMemory];
    };
    MPIconView *memIcon = MPMakeIcon(@"memorychip.fill", 10.5, NSFontWeightSemibold, memA);
    memIcon.frame = NSMakeRect(12, 13, 13, 13);
    [_memCard addSubview:memIcon];
    MPLabel *memT = MPAdd(_memCard, MPMakeLabel(MPFont(11.5, NSFontWeightSemibold), MPWhite(0.88), NSTextAlignmentLeft),
                          NSMakeRect(28, 12, 40, 16));
    memT.stringValue = @"内存";
    _memChevron = MPMakeIcon(@"chevron.down", 9, NSFontWeightBold, MPWhite(0.45));
    _memChevron.frame = NSMakeRect(136, 14, 12, 12);
    [_memCard addSubview:_memChevron];
    _memGauge = [[MPArcGaugeView alloc] initWithFrame:NSMakeRect(12, 40, 56, 56) palette:MPArcPaletteMemory];
    [_memCard addSubview:_memGauge];
    _memUsed = MPAdd(_memCard, MPMakeLabel(MPRounded(13.5, NSFontWeightBold), [NSColor whiteColor], NSTextAlignmentLeft),
                     NSMakeRect(76, 46, 76, 19));
    _pressPill = [[MPPassView alloc] initWithFrame:NSMakeRect(76, 70, 64, 16)];
    _pressPill.wantsLayer = YES;
    _pressPill.layer.cornerRadius = 8;
    _pressDot = [CALayer layer];
    _pressDot.frame = CGRectMake(6, 5, 6, 6);
    _pressDot.cornerRadius = 3;
    [_pressPill.layer addSublayer:_pressDot];
    _pressLabel = MPAdd(_pressPill, MPMakeLabel(MPFont(9.5, NSFontWeightSemibold), [NSColor whiteColor], NSTextAlignmentLeft),
                        NSMakeRect(15, 1.5, 50, 13));
    [_memCard addSubview:_pressPill];
    _memComp = MPAdd(_memCard, MPMakeLabel(MPMono(9.5, NSFontWeightMedium), MPWhite(0.55), NSTextAlignmentLeft),
                     NSMakeRect(12, 108, 72, 14));
    _memSwap = MPAdd(_memCard, MPMakeLabel(MPMono(9.5, NSFontWeightMedium), MPWhite(0.55), NSTextAlignmentRight),
                     NSMakeRect(76, 108, 72, 14));
    [_content addSubview:_memCard];

    /* ---- Storage card ---- */
    _storageCard = [self themedCardWithRadius:14];
    MPIconView *diskIcon = MPMakeIcon(@"internaldrive.fill", 11, NSFontWeightSemibold, MPRGB(0.16, 0.80, 0.92, 1));
    diskIcon.frame = NSMakeRect(11, 11, 14, 14);
    [_storageCard addSubview:diskIcon];
    MPLabel *stT = MPAdd(_storageCard, MPMakeLabel(MPFont(11.5, NSFontWeightSemibold), MPWhite(0.88), NSTextAlignmentLeft),
                         NSMakeRect(30, 10, 56, 16));
    stT.stringValue = @"存储空间";

    _aiScanBtn = [[MPGlassCard alloc] initWithRadius:8.5];
    _aiScanBtn.interactive = YES;
    _aiScanBtn.fillColor = MPRGB(0.16, 0.80, 0.92, 0.16);
    _aiScanBtn.hoverFillColor = MPRGB(0.16, 0.80, 0.92, 0.30);
    _aiScanBtn.borderColor = MPRGB(0.32, 0.88, 0.98, 0.48);
    _aiScanBtn.borderWidth = 0.7;
    [_aiScanBtn refreshStyle];
    _aiScanBtn.frame = NSMakeRect(86, 9, 62, 17);
    _aiScanBtn.toolTip = @"用 Gemini AI 智能扫盘，分辨可清理缓存与核心保护目录";
    MPLabel *scanLbl = MPAdd(_aiScanBtn, MPMakeLabel(MPFont(9.5, NSFontWeightSemibold), MPRGB(0.62, 0.94, 1.0, 1), NSTextAlignmentCenter),
                             NSMakeRect(2, 2, 58, 13));
    scanLbl.stringValue = @"✦ AI 扫盘";
    _aiScanBtn.textLabel = scanLbl;
    _aiScanBtn.onClick = ^{
        MPDashboardView *s = weakSelf;
        if (s && s.onOpenDiskScanner) s.onOpenDiskScanner(@"/");
    };
    [_storageCard addSubview:_aiScanBtn];

    _storageCount = MPAdd(_storageCard, MPMakeLabel(MPFont(9.5, NSFontWeightRegular), MPWhite(0.42), NSTextAlignmentRight),
                          NSMakeRect(152, 12, MP_INNER - 11 - 152, 13));
    const CGFloat rowW = MP_INNER - 22;
    for (int i = 0; i < 1 + MP_MAX_EXTRA; i++) {
        MPGlassCard *row = [[MPGlassCard alloc] initWithRadius:6];
        row.interactive = YES;
        row.hoverFillColor = MPWhite(0.04);
        row.borderWidth = 0;
        [row refreshStyle];
        const int idx = i;
        row.onClick = ^{
            MPDashboardView *s = weakSelf; if (!s || !s->_volPath[idx][0]) return;
            NSString *p = [NSString stringWithUTF8String:s->_volPath[idx]];
            if (p.length) [[NSWorkspace sharedWorkspace] openURL:[NSURL fileURLWithPath:p isDirectory:YES]];
        };
        _volRow[i] = row;
        NSColor *s0, *s1;
        MPDiskColors(MP_HEALTH_GOOD, &s0, &s1);
        if (i == 0) {
            _volName[0] = MPAdd(row, MPMakeLabel(MPFont(12, NSFontWeightSemibold), [NSColor whiteColor], NSTextAlignmentLeft),
                                NSMakeRect(0, 0, 150, 17));
            _volAvail[0] = MPAdd(row, MPMakeLabel(MPRounded(12.5, NSFontWeightBold), [NSColor whiteColor], NSTextAlignmentRight),
                                 NSMakeRect(150, -1, rowW - 150, 18));
            _volBar[0] = [[MPGradientBarView alloc] initWithFrame:NSMakeRect(0, 21, rowW, 7) startColor:s0 endColor:s1];
            [row addSubview:_volBar[0]];
            _volUsed = MPAdd(row, MPMakeLabel(MPMono(9.5, NSFontWeightRegular), MPWhite(0.54), NSTextAlignmentLeft),
                             NSMakeRect(0, 32, 200, 13));
            _volPurge = MPAdd(row, MPMakeLabel(MPFont(9, NSFontWeightMedium), MPRGB(0.34, 0.85, 0.96, 0.85), NSTextAlignmentRight),
                              NSMakeRect(200, 32.5, rowW - 200, 12));
            _volPurge.hidden = YES;
        } else {
            _volIcon[i] = MPMakeIcon(@"externaldrive.fill", 10, NSFontWeightRegular, MPWhite(0.52));
            _volIcon[i].frame = NSMakeRect(0, 1, 14, 12);
            [row addSubview:_volIcon[i]];
            _volName[i] = MPAdd(row, MPMakeLabel(MPFont(10.5, NSFontWeightMedium), MPWhite(0.84), NSTextAlignmentLeft),
                                NSMakeRect(22, 0, 74, 14));
            _volBar[i] = [[MPGradientBarView alloc] initWithFrame:NSMakeRect(104, 4.5, rowW - 104 - 76, 5) startColor:s0 endColor:s1];
            [row addSubview:_volBar[i]];
            _volAvail[i] = MPAdd(row, MPMakeLabel(MPRounded(10, NSFontWeightSemibold), MPWhite(0.75), NSTextAlignmentRight),
                                 NSMakeRect(rowW - 68, 0, 68, 14));
        }
        row.hidden = YES;
        [_storageCard addSubview:row];
    }
    [_content addSubview:_storageCard];

    /* ---- Footer: network ---- */
    NSColor *green = MPRGB(0.20, 0.88, 0.65, 1);
    NSColor *blue = MPRGB(0.46, 0.74, 1.0, 1);
    _netCard = [self themedCardWithRadius:13];
    _netDownIcon = MPMakeIcon(@"arrow.down", 9, NSFontWeightBold, green);
    [_netCard addSubview:_netDownIcon];
    _netUpIcon = MPMakeIcon(@"arrow.up", 9, NSFontWeightBold, blue);
    [_netCard addSubview:_netUpIcon];
    _netRx = MPMakeLabel(MPRounded(11, NSFontWeightSemibold), [NSColor whiteColor], NSTextAlignmentLeft);
    _netTx = MPMakeLabel(MPRounded(10.5, NSFontWeightMedium), MPWhite(0.74), NSTextAlignmentLeft);
    [_netCard.layer addSublayer:_netRx];
    [_netCard.layer addSublayer:_netTx];
    _netSpark = [[MPSparklineView alloc] initWithFrame:NSMakeRect(0, 11, 58, 26)
                                             lineColor:green
                                          topFillColor:[green colorWithAlphaComponent:0.30]
                                       bottomFillColor:[green colorWithAlphaComponent:0.0]];
    [_netCard addSubview:_netSpark];
    [_content addSubview:_netCard];

    /* ---- Footer: battery / thermal ---- */
    _sysCard = [self themedCardWithRadius:13];
    _sysIcon = MPMakeIcon(@"thermometer.medium", 10.5, NSFontWeightRegular, MPThermalColor(MP_THERMAL_NOMINAL));
    [_sysCard addSubview:_sysIcon];
    _sysValue = MPMakeLabel(MPRounded(11.5, NSFontWeightBold), [NSColor whiteColor], NSTextAlignmentLeft);
    _sysSub = MPMakeLabel(MPMono(9.5, NSFontWeightRegular), MPWhite(0.54), NSTextAlignmentLeft);
    [_sysCard.layer addSublayer:_sysValue];
    [_sysCard.layer addSublayer:_sysSub];
    [_content addSubview:_sysCard];

    [self applyThemeToCards];
}

- (CGFloat)storageHeight {
    CGFloat h = 11 + 16;                     /* top pad + header */
    if (_hasRootVol) h += 9 + 45;            /* primary block    */
    int n = _extraCount > 0 ? _extraCount : 0;
    if (n > 0) h += 11 + n * 14 + (n - 1) * 6;
    return h + 11;
}

- (void)layoutStorage {
    const CGFloat rowW = MP_INNER - 22;
    CGFloat y = 11 + 16;
    _volRow[0].hidden = !_hasRootVol;
    if (_hasRootVol) {
        y += 9;
        _volRow[0].frame = NSMakeRect(11, y, rowW, 45);
        y += 45;
    }
    int n = _extraCount > 0 ? _extraCount : 0;
    if (n > 0) y += 11;
    for (int i = 1; i <= MP_MAX_EXTRA; i++) {
        BOOL show = i <= n;
        _volRow[i].hidden = !show;
        if (show) {
            _volRow[i].frame = NSMakeRect(11, y, rowW, 14);
            y += 14 + 6;
        }
    }
    _storageCount.hidden = (n == 0);
}

- (void)layoutFooter {
    BOOL battery = (_footerMode == 1);
    CGFloat rightW = battery ? 106 : 118;
    CGFloat leftW = MP_INNER - MP_GAP - rightW;
    NSRect f = _netCard.frame;
    _netCard.frame = NSMakeRect(f.origin.x, f.origin.y, leftW, MP_FOOTER_H);
    _sysCard.frame = NSMakeRect(f.origin.x + leftW + MP_GAP, f.origin.y, rightW, MP_FOOTER_H);

    CGFloat textW = leftW - 24 - 8 - 58 - 11;
    _netDownIcon.frame = NSMakeRect(11, 10, 10, 12);
    _netRx.frame = NSMakeRect(24, 8, textW, 16);
    _netUpIcon.frame = NSMakeRect(11, 26, 10, 12);
    _netTx.frame = NSMakeRect(24, 25, textW, 15);
    _netSpark.frame = NSMakeRect(leftW - 11 - 58, 11, 58, 26);

    _sysIcon.frame = NSMakeRect(11, 9, 15, 15);
    _sysValue.frame = NSMakeRect(29, 8, rightW - 29 - 8, 16);
    _sysSub.frame = NSMakeRect(11, 26, rightW - 19, 14);
}

#pragma mark - Compact body

- (void)ensureCompactBody {
    if (_compactBuilt) return;
    _compactBuilt = YES;

    NSColor *cpu0 = MPRGB(1.0, 0.31, 0.56, 1), *cpu1 = MPRGB(1.0, 0.57, 0.36, 1);
    NSColor *mem0 = MPRGB(0.55, 0.36, 0.99, 1), *mem1 = MPRGB(0.22, 0.74, 0.97, 1);

    _cCpuPill = [self themedCardWithRadius:12];
    MPLabel *t1 = MPAdd(_cCpuPill, MPMakeLabel(MPFont(10.5, NSFontWeightSemibold), MPWhite(0.65), NSTextAlignmentLeft),
                        NSMakeRect(10, 8, 40, 14));
    t1.stringValue = @"CPU";
    _cCpuValue = MPAdd(_cCpuPill, MPMakeLabel(MPRounded(11.5, NSFontWeightBold), [NSColor whiteColor], NSTextAlignmentRight),
                       NSMakeRect(50, 7, MP_CARD_W - 60, 15));
    _cCpuBar = [[MPGradientBarView alloc] initWithFrame:NSMakeRect(10, 27, MP_CARD_W - 20, 5) startColor:cpu0 endColor:cpu1];
    [_cCpuPill addSubview:_cCpuBar];
    [_content addSubview:_cCpuPill];

    _cMemPill = [self themedCardWithRadius:12];
    MPLabel *t2 = MPAdd(_cMemPill, MPMakeLabel(MPFont(10.5, NSFontWeightSemibold), MPWhite(0.65), NSTextAlignmentLeft),
                        NSMakeRect(10, 8, 40, 14));
    t2.stringValue = @"内存";
    _cMemValue = MPAdd(_cMemPill, MPMakeLabel(MPRounded(11.5, NSFontWeightBold), [NSColor whiteColor], NSTextAlignmentRight),
                       NSMakeRect(44, 7, MP_CARD_W - 54, 15));
    _cMemBar = [[MPGradientBarView alloc] initWithFrame:NSMakeRect(10, 27, MP_CARD_W - 20, 5) startColor:mem0 endColor:mem1];
    [_cMemPill addSubview:_cMemBar];
    [_content addSubview:_cMemPill];

    _cStrip = [self themedCardWithRadius:11];
    NSColor *d0, *d1;
    MPDiskColors(MP_HEALTH_GOOD, &d0, &d1);
    _cDiskIcon = MPMakeIcon(@"internaldrive.fill", 10, NSFontWeightRegular, d0);
    _cDiskIcon.frame = NSMakeRect(10, 8.5, 13, 13);
    [_cStrip addSubview:_cDiskIcon];
    _cDisk = MPAdd(_cStrip, MPMakeLabel(MPMono(11, NSFontWeightMedium), MPWhite(0.88), NSTextAlignmentLeft),
                   NSMakeRect(27, 7.5, 150, 15));
    _cRx = MPAdd(_cStrip, MPMakeLabel(MPMono(10.5, NSFontWeightMedium), MPRGB(0.24, 0.88, 0.68, 1), NSTextAlignmentRight),
                 NSMakeRect(160, 8, 76, 14));
    _cTx = MPAdd(_cStrip, MPMakeLabel(MPMono(10.5, NSFontWeightMedium), MPRGB(0.45, 0.74, 1.0, 1), NSTextAlignmentRight),
                 NSMakeRect(244, 8, 76, 14));
    [_content addSubview:_cStrip];

    [self applyThemeToCards];
}

- (void)layoutCompactNet {
    CGFloat txW = _cTx.textWidth + 2 * MP_LABEL_INSET + 2;
    CGFloat rxW = _cRx.textWidth + 2 * MP_LABEL_INSET + 2;
    CGFloat right = MP_INNER - 10;
    _cTx.frame = NSMakeRect(right - txW, 8, txW, 14);
    CGFloat rxX = right - txW - 8 - rxW;
    _cRx.frame = NSMakeRect(rxX, 8, rxW, 14);
    /* Disk text never runs under the network rates. */
    _cDisk.frame = NSMakeRect(27, 7.5, MAX(60, rxX - 4 - 27), 15);
}

#pragma mark - Drawers

- (void)buildProcRows:(mp_proc_row_t *)rows inCard:(NSView *)card startY:(CGFloat)y0 valueWidth:(CGFloat)vw valueColor:(NSColor *)vc {
    for (int i = 0; i < MP_TOP_PROCS; i++) {
        CGFloat y = y0 + i * 20;
        MPLabel *n = MPMakeLabel(MPFont(11, NSFontWeightMedium), MPWhite(0.88), NSTextAlignmentLeft);
        n.truncationMode = kCATruncationMiddle;
        n.frame = NSMakeRect(11, y, MP_INNER - 22 - vw - 8, 15);
        MPLabel *v = MPMakeLabel(MPRounded(10.5, NSFontWeightSemibold), vc, NSTextAlignmentRight);
        v.frame = NSMakeRect(MP_INNER - 11 - vw, y, vw, 15);
        [card.layer addSublayer:n];
        [card.layer addSublayer:v];
        rows[i].name = n;
        rows[i].value = v;
    }
}

- (void)ensureCpuDrawer {
    if (_cpuDrawer) return;
    _cpuDrawer = [self drawerWithBorder:MPRGB(1.0, 0.35, 0.56, 0.28) fillAlpha:0.24];
    MPLabel *t = MPAdd(_cpuDrawer, MPMakeLabel(MPFont(11, NSFontWeightSemibold), MPWhite(0.85), NSTextAlignmentLeft),
                       NSMakeRect(11, 10, 150, 15));
    t.stringValue = @"高占用 CPU 进程";
    _cpuDrawerLoad = MPAdd(_cpuDrawer, MPMakeLabel(MPMono(9.5, NSFontWeightRegular), MPWhite(0.48), NSTextAlignmentRight),
                           NSMakeRect(150, 11, MP_INNER - 11 - 150, 13));
    [self buildProcRows:_cpuRows inCard:_cpuDrawer startY:33 valueWidth:48 valueColor:MPWhite(0.75)];
    _cpuPlaceholder = MPAdd(_cpuDrawer, MPMakeLabel(MPFont(10.5, NSFontWeightRegular), MPWhite(0.55), NSTextAlignmentLeft),
                            NSMakeRect(11, 34, 200, 14));
    _cpuPlaceholder.stringValue = @"正在读取进程数据…";

    MPGlassCard *link = [[MPGlassCard alloc] initWithRadius:5];
    link.interactive = YES;
    link.hoverFillColor = MPWhite(0.06);
    link.borderWidth = 0;
    [link refreshStyle];
    link.onClick = ^{
        [[NSWorkspace sharedWorkspace] openURL:[NSURL fileURLWithPath:@"/System/Applications/Utilities/Activity Monitor.app"]];
    };
    NSColor *lc = MPRGB(0.56, 0.80, 1.0, 1);
    MPIconView *li = MPMakeIcon(@"arrow.up.right.square", 10, NSFontWeightMedium, lc);
    li.frame = NSMakeRect(4, 2, 12, 12);
    [link addSubview:li];
    MPLabel *ll = MPAdd(link, MPMakeLabel(MPFont(10, NSFontWeightMedium), lc, NSTextAlignmentLeft), NSMakeRect(19, 1.5, 84, 14));
    ll.stringValue = @"打开活动监视器";
    CGFloat lw = 19 + ll.textWidth + 2 + 2 * MP_LABEL_INSET + 6;
    ll.frame = NSMakeRect(19, 1.5, lw - 25, 14);
    link.frame = NSMakeRect(MP_INNER - 8 - lw, 134, lw, 17);
    [_cpuDrawer addSubview:link];
    [_content addSubview:_cpuDrawer];
    [self renderProcRows];
}

- (void)ensureMemDrawer {
    if (_memDrawer) return;
    _memDrawer = [self drawerWithBorder:MPRGB(0.56, 0.39, 0.99, 0.32) fillAlpha:0.24];
    MPLabel *t = MPAdd(_memDrawer, MPMakeLabel(MPFont(11, NSFontWeightSemibold), MPWhite(0.85), NSTextAlignmentLeft),
                       NSMakeRect(11, 10, 180, 15));
    t.stringValue = @"内存分布与占用 Top 5";
    _memHeadroom = MPAdd(_memDrawer, MPMakeLabel(MPMono(9.5, NSFontWeightMedium), MPPressureColor(MP_PRESSURE_NORMAL), NSTextAlignmentRight),
                         NSMakeRect(190, 11, MP_INNER - 11 - 190, 13));
    _memBreakdown = [[MPMemoryBreakdownView alloc] initWithFrame:NSMakeRect(11, 33, MP_INNER - 22, 8)];
    [_memDrawer addSubview:_memBreakdown];

    NSColor *legend[4] = { MPRGB(0.56, 0.39, 0.99, 1), MPRGB(0.99, 0.45, 0.56, 1),
                           MPRGB(0.98, 0.72, 0.22, 1), MPRGB(0.22, 0.74, 0.97, 0.75) };
    CGFloat colW = (MP_INNER - 22) / 4.0;
    MPPassView *legendHost = [[MPPassView alloc] initWithFrame:NSMakeRect(11, 47, MP_INNER - 22, 14)];
    legendHost.wantsLayer = YES;
    for (int i = 0; i < 4; i++) {
        CALayer *dot = [CALayer layer];
        dot.frame = CGRectMake(i * colW, 4.5, 5, 5);
        dot.cornerRadius = 2.5;
        dot.backgroundColor = legend[i].CGColor;
        [legendHost.layer addSublayer:dot];
        _memLegend[i] = MPAdd(legendHost, MPMakeLabel(MPMono(9, NSFontWeightMedium), MPWhite(0.68), NSTextAlignmentLeft),
                              NSMakeRect(i * colW + 8, 0.5, colW - 9, 13));
    }
    [_memDrawer addSubview:legendHost];

    MPPassView *divider = [[MPPassView alloc] initWithFrame:NSMakeRect(11, 69, MP_INNER - 22, 1)];
    divider.wantsLayer = YES;
    divider.layer.backgroundColor = MPWhite(0.08).CGColor;
    [_memDrawer addSubview:divider];

    [self buildProcRows:_memRows inCard:_memDrawer startY:78 valueWidth:56 valueColor:MPRGB(0.72, 0.65, 1.0, 1)];
    _memPlaceholder = MPAdd(_memDrawer, MPMakeLabel(MPFont(10.5, NSFontWeightRegular), MPWhite(0.55), NSTextAlignmentLeft),
                            NSMakeRect(11, 79, 200, 14));
    _memPlaceholder.stringValue = @"正在读取进程数据…";
    [_content addSubview:_memDrawer];
    [self renderProcRows];
}

- (MPGlassCard *)chipWithTitle:(NSString *)title action:(void (^)(void))action {
    MPGlassCard *c = [[MPGlassCard alloc] initWithRadius:6];
    c.interactive = YES;
    c.fillColor = MPWhite(0.06);
    c.hoverFillColor = MPWhite(0.11);
    c.selectedFillColor = MPRGB(0.36, 0.65, 1.0, 0.32);
    c.borderColor = [NSColor clearColor];
    c.selectedBorderColor = MPRGB(0.42, 0.78, 1.0, 0.55);
    c.borderWidth = 0;
    c.selectedBorderWidth = 0.7;
    MPLabel *l = MPMakeLabel(MPFont(9.5, NSFontWeightMedium), MPWhite(0.60), NSTextAlignmentCenter);
    l.stringValue = title;
    NSDictionary *attrs = @{ NSFontAttributeName: MPFont(9.5, NSFontWeightSemibold) };
    CGFloat w = ceil([title sizeWithAttributes:attrs].width) + 14;
    c.frame = NSMakeRect(0, 0, w, 20);
    l.frame = NSMakeRect(0, 3, w, 13);
    [c.layer addSublayer:l];
    c.textLabel = l;
    c.onClick = action;
    [c refreshStyle];
    return c;
}

static void MPChipSetSelected(MPGlassCard *c, BOOL sel) {
    if (c.selected == sel && c.layer.backgroundColor) return;
    c.selected = sel;
    [c refreshStyle];
    MPLabel *l = c.textLabel;
    l.mpFont = MPFont(9.5, sel ? NSFontWeightSemibold : NSFontWeightMedium);
    l.mpColor = sel ? [NSColor whiteColor] : MPWhite(0.60);
}

- (void)addSettingRow:(NSString *)title chips:(NSArray<MPGlassCard *> *)chips y:(CGFloat)y {
    MPLabel *t = MPAdd(_setDrawer, MPMakeLabel(MPFont(10.5, NSFontWeightMedium), MPWhite(0.72), NSTextAlignmentLeft),
                       NSMakeRect(11, y + 3, 80, 14));
    t.stringValue = title;
    CGFloat x = MP_INNER - 11;
    for (NSInteger i = (NSInteger)chips.count - 1; i >= 0; i--) {
        MPGlassCard *c = chips[(NSUInteger)i];
        x -= c.frame.size.width;
        c.frame = NSMakeRect(x, y, c.frame.size.width, 20);
        x -= 4;
        [_setDrawer addSubview:c];
    }
}

- (MPGlassCard *)textButton:(NSString *)title color:(NSColor *)color fill:(NSColor *)fill bold:(BOOL)bold
                     action:(void (^)(void))action label:(MPLabel *__strong *)outLabel {
    MPGlassCard *b = [[MPGlassCard alloc] initWithRadius:7];
    b.interactive = YES;
    b.fillColor = fill;
    b.hoverFillColor = [fill colorWithAlphaComponent:MIN(1.0, fill.alphaComponent + 0.06)];
    b.borderWidth = 0;
    MPLabel *l = MPMakeLabel(MPFont(10.5, bold ? NSFontWeightSemibold : NSFontWeightMedium), color, NSTextAlignmentCenter);
    l.stringValue = title;
    NSDictionary *attrs = @{ NSFontAttributeName: l.mpFont };
    CGFloat w = MAX(ceil([@"显示组件" sizeWithAttributes:attrs].width), ceil([title sizeWithAttributes:attrs].width)) + 20;
    b.frame = NSMakeRect(0, 0, w, 24);
    l.frame = NSMakeRect(0, 4.5, w, 14);
    [b.layer addSublayer:l];
    b.textLabel = l;
    b.onClick = action;
    [b refreshStyle];
    if (outLabel) *outLabel = l;
    return b;
}

- (void)ensureSettingsDrawer {
    if (_setDrawer) return;
    __weak __typeof__(self) weakSelf = self;
    _setDrawer = [self drawerWithBorder:MPWhite(0.12) fillAlpha:0.28];

    MPLabel *t = MPAdd(_setDrawer, MPMakeLabel(MPFont(11.5, NSFontWeightSemibold), [NSColor whiteColor], NSTextAlignmentLeft),
                       NSMakeRect(11, 10, 150, 16));
    t.stringValue = @"MacPulse 设置";
    MPLabel *t2 = MPAdd(_setDrawer, MPMakeLabel(MPFont(9.5, NSFontWeightRegular), MPWhite(0.42), NSTextAlignmentRight),
                        NSMakeRect(160, 12, MP_INNER - 11 - 160, 13));
    t2.stringValue = @"原生轻量监控";

    MPSettings *st = _settings;
    void (^refresh)(void) = ^{ [weakSelf applySettingsAnimated:YES]; };

    _chipsPlacement = @[
        [self chipWithTitle:@"贴在桌面" action:^{ st.placementMode = MPPlacementModeDesktop; refresh(); }],
        [self chipWithTitle:@"悬浮置顶" action:^{ st.placementMode = MPPlacementModeFloating; refresh(); }],
    ];
    _chipsTheme = @[
        [self chipWithTitle:@"星夜玻璃" action:^{ st.glassTheme = MPGlassThemeMidnight; refresh(); }],
        [self chipWithTitle:@"深邃磨砂" action:^{ st.glassTheme = MPGlassThemeObsidian; refresh(); }],
        [self chipWithTitle:@"通透轻盈" action:^{ st.glassTheme = MPGlassThemeFrosted; refresh(); }],
    ];
    _chipsInterval = @[
        [self chipWithTitle:@"1秒" action:^{ st.refreshInterval = 1.0; refresh(); }],
        [self chipWithTitle:@"2秒" action:^{ st.refreshInterval = 2.0; refresh(); }],
        [self chipWithTitle:@"3秒" action:^{ st.refreshInterval = 3.0; refresh(); }],
        [self chipWithTitle:@"5秒" action:^{ st.refreshInterval = 5.0; refresh(); }],
    ];
    _chipsMenuBar = @[
        [self chipWithTitle:@"CPU + 内存" action:^{ st.menuBarStyle = MPMenuBarStyleCPUAndRAM; refresh(); }],
        [self chipWithTitle:@"仅 CPU" action:^{ st.menuBarStyle = MPMenuBarStyleCPUOnly; refresh(); }],
        [self chipWithTitle:@"仅图标" action:^{ st.menuBarStyle = MPMenuBarStyleIconOnly; refresh(); }],
    ];
    [self addSettingRow:@"桌面层级" chips:_chipsPlacement y:35];
    [self addSettingRow:@"玻璃风格" chips:_chipsTheme y:65];
    [self addSettingRow:@"刷新间隔" chips:_chipsInterval y:95];
    [self addSettingRow:@"顶部状态栏" chips:_chipsMenuBar y:125];

    MPLabel *lt = MPAdd(_setDrawer, MPMakeLabel(MPFont(10.5, NSFontWeightMedium), MPWhite(0.75), NSTextAlignmentLeft),
                        NSMakeRect(11, 158, 120, 14));
    lt.stringValue = @"开机自动启动";
    _loginSwitch = [[NSSwitch alloc] initWithFrame:NSZeroRect];
    _loginSwitch.controlSize = NSControlSizeMini;
    [_loginSwitch sizeToFit];
    NSSize sw = _loginSwitch.frame.size;
    _loginSwitch.frame = NSMakeRect(MP_INNER - 11 - sw.width, 155 + (20 - sw.height) / 2.0, sw.width, sw.height);
    _loginSwitch.target = self;
    _loginSwitch.action = @selector(loginSwitchChanged:);
    [_setDrawer addSubview:_loginSwitch];

    /* v2.1: AI quota card toggle (measured label, never truncated). */
    MPLabel *at = MPAdd(_setDrawer, MPMakeLabel(MPFont(10.5, NSFontWeightMedium), MPWhite(0.75), NSTextAlignmentLeft),
                        NSMakeRect(11, 186, 120, 14));
    at.stringValue = @"显示 AI 额度";
    at.frame = NSMakeRect(11, 186, MAX(120.0, at.textWidth + 2 * MP_LABEL_INSET + 2), 14);
    _aiSwitch = [[NSSwitch alloc] initWithFrame:NSZeroRect];
    _aiSwitch.controlSize = NSControlSizeMini;
    [_aiSwitch sizeToFit];
    NSSize asw = _aiSwitch.frame.size;
    _aiSwitch.frame = NSMakeRect(MP_INNER - 11 - asw.width, 183 + (20 - asw.height) / 2.0, asw.width, asw.height);
    _aiSwitch.target = self;
    _aiSwitch.action = @selector(aiSwitchChanged:);
    [_setDrawer addSubview:_aiSwitch];

    MPPassView *divider = [[MPPassView alloc] initWithFrame:NSMakeRect(11, 213, MP_INNER - 22, 1)];
    divider.wantsLayer = YES;
    divider.layer.backgroundColor = MPWhite(0.09).CGColor;
    [_setDrawer addSubview:divider];

    NSColor *btnFill = MPWhite(0.08);
    MPGlassCard *reset = [self textButton:@"重置位置" color:MPWhite(0.8) fill:btnFill bold:NO action:^{
        MPDashboardView *s = weakSelf;
        if (s.onResetPosition) s.onResetPosition();
    } label:NULL];
    reset.frame = NSMakeRect(11, 224, reset.frame.size.width, 24);
    [_setDrawer addSubview:reset];

    MPLabel *toggleLabel = nil;
    _btnToggleWidget = [self textButton:@"隐藏组件" color:MPWhite(0.8) fill:btnFill bold:NO action:^{
        MPDashboardView *s = weakSelf;
        if (s.onToggleDesktopWidget) s.onToggleDesktopWidget();
        [s applySettingsAnimated:YES];
    } label:&toggleLabel];
    _btnToggleWidgetLabel = toggleLabel;
    _btnToggleWidget.frame = NSMakeRect(NSMaxX(reset.frame) + 8, 224, _btnToggleWidget.frame.size.width, 24);
    [_setDrawer addSubview:_btnToggleWidget];

    MPGlassCard *quit = [self textButton:@"退出" color:MPRGB(1.0, 0.45, 0.50, 1) fill:MPRGB(1.0, 0.35, 0.42, 0.16) bold:YES action:^{
        MPDashboardView *s = weakSelf;
        if (s.onQuit) s.onQuit();
    } label:NULL];
    CGFloat qw = 52;
    quit.frame = NSMakeRect(MP_INNER - 11 - qw, 224, qw, 24);
    quit.textLabel.frame = NSMakeRect(0, 4.5, qw, 14);
    [_setDrawer addSubview:quit];

    [_content addSubview:_setDrawer];
    [self applySettingsChips];
}

- (void)loginSwitchChanged:(NSSwitch *)sender {
    _settings.launchAtLogin = (sender.state == NSControlStateValueOn);
    sender.state = _settings.launchAtLogin ? NSControlStateValueOn : NSControlStateValueOff;
}

- (void)aiSwitchChanged:(NSSwitch *)sender {
    _settings.showAIQuota = (sender.state == NSControlStateValueOn);
    sender.state = _settings.showAIQuota ? NSControlStateValueOn : NSControlStateValueOff;
    [self applySettingsAnimated:YES];
}

- (void)applySettingsChips {
    if (!_setDrawer) return;
    for (NSUInteger i = 0; i < _chipsPlacement.count; i++)
        MPChipSetSelected(_chipsPlacement[i], (NSInteger)i == (_settings.placementMode == MPPlacementModeDesktop ? 0 : 1));
    for (NSUInteger i = 0; i < _chipsTheme.count; i++)
        MPChipSetSelected(_chipsTheme[i], (NSInteger)i == _settings.glassTheme);
    static const double kIntervals[4] = { 1.0, 2.0, 3.0, 5.0 };
    for (NSUInteger i = 0; i < _chipsInterval.count; i++)
        MPChipSetSelected(_chipsInterval[i], fabs(_settings.refreshInterval - kIntervals[i]) < 0.1);
    for (NSUInteger i = 0; i < _chipsMenuBar.count; i++)
        MPChipSetSelected(_chipsMenuBar[i], (NSInteger)i == _settings.menuBarStyle);
    NSControlStateValue sv = _settings.launchAtLogin ? NSControlStateValueOn : NSControlStateValueOff;
    if (_loginSwitch.state != sv) _loginSwitch.state = sv;
    NSControlStateValue av = _settings.showAIQuota ? NSControlStateValueOn : NSControlStateValueOff;
    if (_aiSwitch.state != av) _aiSwitch.state = av;
    MPSetText(_btnToggleWidgetLabel, c_toggleWidget, _settings.widgetVisible ? "隐藏组件" : "显示组件");
}

#pragma mark - Section / layout

- (BOOL)isCompact {
    return _hostMode == MPDashboardHostModeDesktopWidget && _settings.compactMode;
}

- (void)setSection:(MPExpandSection)section {
    if (section == _expandedSection) return;
    MPExpandSection old = _expandedSection;
    _expandedSection = section;
    if (old == MPExpandSectionCPU || old == MPExpandSectionMemory) {
        /* Drop stale winners so the next open shows the loading row. */
        _topCPUCount = 0;
        _topMemCount = 0;
    }
    [self applySectionChrome];
    [self relayout];
    if (_lastEngine) [self updateWithEngine:_lastEngine animated:NO];
    [self renderProcRows];
    if (_onExpandedSectionChange) _onExpandedSectionChange(section);
}

- (void)applySectionChrome {
    BOOL cpuSel = _expandedSection == MPExpandSectionCPU;
    BOOL memSel = _expandedSection == MPExpandSectionMemory;
    if (_fullBuilt) {
        _cpuCard.selected = cpuSel;
        _memCard.selected = memSel;
        _cpuChevron.image = MPSymbol(cpuSel ? @"chevron.up" : @"chevron.down", 9, NSFontWeightBold);
        _memChevron.image = MPSymbol(memSel ? @"chevron.up" : @"chevron.down", 9, NSFontWeightBold);
    }
    _btnGear.active = (_expandedSection == MPExpandSectionSettings);
}

- (void)relayout {
    BOOL compact = [self isCompact];
    CGFloat y = MP_PAD_Y;
    if (_headerDirty) [self layoutHeader];
    _header.frame = NSMakeRect(MP_PAD_X, y, MP_INNER, MP_HEADER_H);
    y += MP_HEADER_H;

    if (compact) {
        [self ensureCompactBody];
        _cCpuPill.hidden = _cMemPill.hidden = _cStrip.hidden = NO;
        _cCpuPill.frame = NSMakeRect(MP_PAD_X, y + MP_GAP, MP_CARD_W, MP_PILL_H);
        _cMemPill.frame = NSMakeRect(MP_PAD_X + MP_CARD_W + MP_GAP, y + MP_GAP, MP_CARD_W, MP_PILL_H);
        y += MP_GAP + MP_PILL_H;
        _cStrip.frame = NSMakeRect(MP_PAD_X, y + 8, MP_INNER, MP_STRIP_H);
        y += 8 + MP_STRIP_H;
        [self layoutCompactNet];
        if (_settings.showAIQuota) {
            [self ensureCompactAIStrip];
            _cAIStrip.hidden = NO;
            _cAIStrip.frame = NSMakeRect(MP_PAD_X, y + 8, MP_INNER, MP_STRIP_H);
            y += 8 + MP_STRIP_H;
        } else {
            _cAIStrip.hidden = YES;
        }
        _aiCard.hidden = YES;
        if (_fullBuilt) _cpuCard.hidden = _memCard.hidden = _storageCard.hidden = _netCard.hidden = _sysCard.hidden = YES;
        _cpuDrawer.hidden = YES;
        _memDrawer.hidden = YES;
    } else {
        [self ensureFullBody];
        if (_compactBuilt) _cCpuPill.hidden = _cMemPill.hidden = _cStrip.hidden = YES;
        _cAIStrip.hidden = YES;
        _cpuCard.hidden = _memCard.hidden = _storageCard.hidden = _netCard.hidden = _sysCard.hidden = NO;
        _cpuCard.frame = NSMakeRect(MP_PAD_X, y + MP_GAP, MP_CARD_W, MP_RING_CARD_H);
        _memCard.frame = NSMakeRect(MP_PAD_X + MP_CARD_W + MP_GAP, y + MP_GAP, MP_CARD_W, MP_RING_CARD_H);
        y += MP_GAP + MP_RING_CARD_H;

        if (_expandedSection == MPExpandSectionCPU) {
            [self ensureCpuDrawer];
            _cpuDrawer.hidden = NO;
            _cpuDrawer.frame = NSMakeRect(MP_PAD_X, y + MP_GAP, MP_INNER, MP_CPU_DRAWER_H);
            y += MP_GAP + MP_CPU_DRAWER_H;
        } else {
            _cpuDrawer.hidden = YES;
        }
        if (_expandedSection == MPExpandSectionMemory) {
            [self ensureMemDrawer];
            _memDrawer.hidden = NO;
            _memDrawer.frame = NSMakeRect(MP_PAD_X, y + MP_GAP, MP_INNER, MP_MEM_DRAWER_H);
            y += MP_GAP + MP_MEM_DRAWER_H;
        } else {
            _memDrawer.hidden = YES;
        }

        CGFloat sh = [self storageHeight];
        _storageCard.frame = NSMakeRect(MP_PAD_X, y + MP_GAP, MP_INNER, sh);
        [self layoutStorage];
        y += MP_GAP + sh;

        if (_settings.showAIQuota) {
            [self ensureAICard];
            _aiCard.hidden = NO;
            _aiCard.frame = NSMakeRect(MP_PAD_X, y + MP_GAP, MP_INNER, MP_AI_CARD_H);
            y += MP_GAP + MP_AI_CARD_H;
        } else {
            _aiCard.hidden = YES;
        }

        _netCard.frame = NSMakeRect(MP_PAD_X, y + MP_GAP, 10, MP_FOOTER_H);
        [self layoutFooter];
        y += MP_GAP + MP_FOOTER_H;
    }

    if (_expandedSection == MPExpandSectionSettings) {
        [self ensureSettingsDrawer];
        _setDrawer.hidden = NO;
        _setDrawer.frame = NSMakeRect(MP_PAD_X, y + MP_GAP, MP_INNER, MP_SET_DRAWER_H);
        y += MP_GAP + MP_SET_DRAWER_H;
    } else {
        _setDrawer.hidden = YES;
    }

    /* Card / strip may have just become visible: sync its texts (strcmp-cheap). */
    if (_settings.showAIQuota && _hasAIQuota) [self renderAIQuota];

    y += MP_PAD_Y;
    _idealHeight = ceil(y);
    if (_onHeightChange) _onHeightChange(_idealHeight);
}

- (NSSize)intrinsicContentSize {
    return NSMakeSize(MPDashboardWidgetWidth, _idealHeight > 0 ? _idealHeight : NSViewNoIntrinsicMetric);
}

#pragma mark - Settings

- (void)applyThemeToCards {
    mp_palette_t p = MPPalette(_settings.glassTheme);
    NSColor *fill = MPWhite(p.cardFill), *hover = MPWhite(p.cardHover), *border = MPWhite(p.cardBorder);
    for (MPGlassCard *c in _themedCards) {
        c.fillColor = fill;
        c.hoverFillColor = c.interactive ? hover : fill;
        c.borderColor = border;
        [c refreshStyle];
    }
}

- (void)applySettingsAnimated:(BOOL)animated {
    mp_palette_t p = MPPalette(_settings.glassTheme);
    if (_effect.material != p.material) _effect.material = p.material;
    [CATransaction begin];
    [CATransaction setDisableActions:!animated];
    _tint.colors = @[ (__bridge id)MPRGB(p.tintTop[0], p.tintTop[1], p.tintTop[2], p.tintTop[3]).CGColor,
                      (__bridge id)MPRGB(p.tintBottom[0], p.tintBottom[1], p.tintBottom[2], p.tintBottom[3]).CGColor ];
    _rim.colors = @[ (__bridge id)MPWhite(p.outerTop).CGColor, (__bridge id)MPWhite(p.outerBottom).CGColor ];
    [CATransaction commit];
    [self applyThemeToCards];

    BOOL floating = _settings.placementMode == MPPlacementModeFloating;
    if (_hostMode == MPDashboardHostModeDesktopWidget) {
        [_btnPrimary setSymbolName:floating ? @"pin.fill" : @"pin.slash"
                           tooltip:floating ? @"当前：悬浮置顶（点击切为贴在桌面）" : @"当前：贴在桌面（点击切为悬浮置顶）"];
        _btnPrimary.active = floating;
        BOOL compact = _settings.compactMode;
        [_btnCompact setSymbolName:compact ? @"rectangle.expand.vertical" : @"rectangle.compress.vertical"
                           tooltip:compact ? @"展开完整视图" : @"切换精简模式"];
        _btnCompact.active = compact;
        if (MPSetText(_modePillLabel, c_pill, floating ? "置顶" : "桌面")) _headerDirty = YES;
        if (compact && (_expandedSection == MPExpandSectionCPU || _expandedSection == MPExpandSectionMemory)) {
            _expandedSection = MPExpandSectionNone;
            _topCPUCount = _topMemCount = 0;
            if (_onExpandedSectionChange) _onExpandedSectionChange(MPExpandSectionNone);
        }
    } else {
        BOOL vis = _settings.widgetVisible;
        [_btnPrimary setSymbolName:vis ? @"macwindow.badge.plus" : @"macwindow"
                           tooltip:vis ? @"隐藏桌面小组件" : @"显示桌面小组件"];
        _btnPrimary.active = vis;
    }
    [self applySectionChrome];
    [self applySettingsChips];
    [self relayout];
    if (_lastEngine) [self updateWithEngine:_lastEngine animated:NO];
}

#pragma mark - Telemetry

/* Pressure pill: dot(6) + 4pt + measured text + 12pt, at least 68pt, and it
 * may grow up to the card's right padding (160 - 76 - 8 = 76pt). */
- (void)layoutPressurePill {
    CGFloat tw = _pressLabel.textWidth;
    CGFloat textX = 6 + 6 + 4;                       /* dot x + dot w + gap */
    CGFloat w = MIN(MAX(68.0, textX + tw + 12.0), MP_CARD_W - 76 - 8);
    CGFloat lh = MPLineHeight(_pressLabel.mpFont);
    _pressLabel.frame = NSMakeRect(textX - MP_LABEL_INSET, floor((16.0 - lh) / 2.0),
                                   w - textX + MP_LABEL_INSET, lh);
    _pressPill.frame = NSMakeRect(76, 70, w, 16);
}

static float MPRingMax(const float *buf, uint8_t len, uint8_t head, uint8_t count) {
    float m = 0;
    for (uint8_t i = 0; i < count; i++) {
        float v = mp_ring_at(buf, len, head, count, i);
        if (v > m) m = v;
    }
    return m;
}

- (void)updateWithEngine:(const mp_engine_t *)e animated:(BOOL)animated {
    if (!e) return;
    _lastEngine = e;
    char buf[MP_CSTR], a[48], b[48];

    /* AI quota relative texts ("X分钟前", "2天11小时后重置") advance once per minute. */
    if (_hasAIQuota && _settings.showAIQuota && (int64_t)time(NULL) / 60 != _aiMinute) [self renderAIQuota];

    /* ---- header ---- */
    mp_health_t health;
    mp_compute_health(e, &health);
    [self applyHealthLevel:health.level];
    if (MPSetText(_title, c_title, health.title)) _headerDirty = YES;
    MPSetText(_subtitle, c_subtitle, health.detail);
    if (_headerDirty) [self layoutHeader];

    /* ---- volume topology (drives layout) ---- */
    const mp_volume_t *root = mp_system_volume(e);
    const mp_volume_t *extras[MP_MAX_EXTRA];
    int nExtra = 0;
    for (uint32_t i = 0; i < e->volume_count && nExtra < MP_MAX_EXTRA; i++) {
        if (&e->volumes[i] != root) extras[nExtra++] = &e->volumes[i];
    }
    int footerMode = e->battery.present ? 1 : 0;

    BOOL compact = [self isCompact];

    if (compact) {
        if (!_compactBuilt) [self relayout];
        /* CPU pill */
        snprintf(buf, sizeof buf, "%d%%", (int)lroundf(e->cpu.total_pct));
        MPSetText(_cCpuValue, c_cCpu, buf);
        [_cCpuBar updateFraction:e->cpu.total_pct / 100.0 animated:animated];
        /* Memory pill */
        mp_fmt_mem_total_short(e->mem.total_bytes, a, sizeof a);
        snprintf(buf, sizeof buf, "%d / %s", (int)llround((double)e->mem.used_bytes / 1073741824.0), a);
        MPSetText(_cMemValue, c_cMem, buf);
        [_cMemBar updateFraction:e->mem.total_bytes ? (double)e->mem.used_bytes / (double)e->mem.total_bytes : 0 animated:animated];
        /* Strip */
        if (root) {
            mp_fmt_disk_bytes(root->available_bytes, a, sizeof a);
            snprintf(buf, sizeof buf, "主盘剩 %s", a);
            if ((int)root->status != _cDiskStatus) {
                _cDiskStatus = (int)root->status;
                NSColor *s0, *s1;
                MPDiskColors(root->status, &s0, &s1);
                _cDiskIcon.contentTintColor = s0;
            }
        } else {
            strlcpy(buf, "主盘 --", sizeof buf);
        }
        MPSetText(_cDisk, c_cDisk, buf);
        mp_fmt_speed(e->net.rx_bps, a, sizeof a);
        snprintf(buf, sizeof buf, "↓ %s", a);
        BOOL netChanged = MPSetText(_cRx, c_cRx, buf);
        mp_fmt_speed(e->net.tx_bps, a, sizeof a);
        snprintf(buf, sizeof buf, "↑ %s", a);
        netChanged |= MPSetText(_cTx, c_cTx, buf);
        if (netChanged) [self layoutCompactNet];
        return;
    }

    BOOL needLayout = !_fullBuilt;
    if ((root != NULL) != _hasRootVol || nExtra != _extraCount) {
        _hasRootVol = (root != NULL);
        _extraCount = nExtra;
        needLayout = YES;
    }
    if (footerMode != _footerMode) {
        _footerMode = footerMode;
        needLayout = YES;
    }
    if (needLayout) [self relayout];

    /* ---- CPU card ---- */
    snprintf(buf, sizeof buf, "%u核", e->cpu.core_count);
    MPSetText(_cpuCores, c_cpuCores, buf);
    snprintf(buf, sizeof buf, "%d%%", (int)lroundf(e->cpu.total_pct));
    [_cpuGauge updateProgress:e->cpu.total_pct / 100.0 centerText:buf centerSubtext:"总占用" animated:animated];
    if (_cpuHistoryVersion != e->cpu.history_version) {
        _cpuHistoryVersion = e->cpu.history_version;
        [_cpuSpark updateRingBuffer:e->cpu.history length:MP_CPU_HIST_LEN head:e->cpu.hist_head
                              count:e->cpu.hist_count maxValue:100.0];
    }
    snprintf(buf, sizeof buf, "%.1f", e->cpu.load_1m);
    MPSetText(_cpuLoad, c_cpuLoad, buf);
    snprintf(buf, sizeof buf, "用户 %d%%", (int)lroundf(e->cpu.user_pct));
    MPSetText(_cpuUser, c_cpuUser, buf);
    snprintf(buf, sizeof buf, "系统 %d%%", (int)lroundf(e->cpu.system_pct));
    MPSetText(_cpuSys, c_cpuSys, buf);

    /* ---- Memory card ---- */
    snprintf(buf, sizeof buf, "%d%%", (int)lroundf(e->mem.used_pct));
    mp_fmt_mem_total_short(e->mem.total_bytes, a, sizeof a);
    double memFrac = e->mem.total_bytes ? (double)e->mem.used_bytes / (double)e->mem.total_bytes : 0;
    [_memGauge updateProgress:memFrac centerText:buf centerSubtext:a animated:animated];
    mp_fmt_mem_gb(e->mem.used_bytes, false, buf, sizeof buf);
    MPSetText(_memUsed, c_memUsed, buf);
    if ((int)e->mem.pressure != _prevPressure) {
        _prevPressure = (int)e->mem.pressure;
        NSColor *pc = MPPressureColor(e->mem.pressure);
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        _pressPill.layer.backgroundColor = [pc colorWithAlphaComponent:0.14].CGColor;
        _pressDot.backgroundColor = pc.CGColor;
        [CATransaction commit];
        _pressLabel.mpColor = pc;
        if (_memHeadroom) _memHeadroom.mpColor = pc;
        MPSetText(_pressLabel, c_press, MPPressureLabel(e->mem.pressure));
        [self layoutPressurePill];
    }
    mp_fmt_mem_gb(e->mem.compressed_bytes, true, a, sizeof a);
    snprintf(buf, sizeof buf, "压缩 %s", a);
    MPSetText(_memComp, c_memComp, buf);
    mp_fmt_mem_gb(e->mem.swap_used_bytes, true, a, sizeof a);
    snprintf(buf, sizeof buf, "Swap %s", a);
    MPSetText(_memSwap, c_memSwap, buf);

    /* ---- Drawers ---- */
    if (_expandedSection == MPExpandSectionCPU && _cpuDrawer) {
        snprintf(buf, sizeof buf, "负载 %.2f · %.2f · %.2f", e->cpu.load_1m, e->cpu.load_5m, e->cpu.load_15m);
        MPSetText(_cpuDrawerLoad, c_cpuDrawerLoad, buf);
    } else if (_expandedSection == MPExpandSectionMemory && _memDrawer) {
        snprintf(buf, sizeof buf, "剩余余量 %d%%", (int)e->mem.headroom_pct);
        MPSetText(_memHeadroom, c_memHeadroom, buf);
        _memHeadroom.mpColor = MPPressureColor(e->mem.pressure);
        [_memBreakdown updateWithMemory:&e->mem];
        static const char *names[4] = { "应用", "联动", "压缩", "缓存" };
        const uint64_t vals[4] = { e->mem.app_bytes, e->mem.wired_bytes, e->mem.compressed_bytes, e->mem.cached_bytes };
        for (int i = 0; i < 4; i++) {
            mp_fmt_mem_gb(vals[i], true, a, sizeof a);
            snprintf(buf, sizeof buf, "%s %s", names[i], a);
            MPSetText(_memLegend[i], c_memLegend[i], buf);
        }
    }

    /* ---- Storage ---- */
    snprintf(buf, sizeof buf, "共 %u 个卷宗 · 点击打开", e->volume_count);
    MPSetText(_storageCount, c_storageCount, buf);
    if (root) {
        if (strcmp(_volPath[0], root->path) != 0) strlcpy(_volPath[0], root->path, sizeof _volPath[0]);
        MPSetText(_volName[0], c_volName[0], root->name);
        mp_fmt_disk_bytes(root->available_bytes, a, sizeof a);
        snprintf(buf, sizeof buf, "可用 %s", a);
        MPSetText(_volAvail[0], c_volAvail[0], buf);
        if ((int)root->status != _volStatus[0]) {
            _volStatus[0] = (int)root->status;
            NSColor *s0, *s1;
            MPDiskColors(root->status, &s0, &s1);
            [_volBar[0] setStartColor:s0 endColor:s1];
            _volAvail[0].mpColor = root->status == MP_HEALTH_GOOD ? [NSColor whiteColor] : MPHealthColor(root->status);
        }
        [_volBar[0] updateFraction:root->used_pct / 100.0 animated:animated];
        int64_t used = root->total_bytes - root->available_bytes;
        if (used < 0) used = 0;
        mp_fmt_disk_bytes(used, a, sizeof a);
        mp_fmt_disk_bytes(root->total_bytes, b, sizeof b);
        snprintf(buf, sizeof buf, "已用 %s / %s (%d%%)", a, b, (int)lroundf(root->used_pct));
        MPSetText(_volUsed, c_volUsed, buf);
        BOOL showPurge = root->purgeable_bytes >= 1000000000LL;
        BOOL purgeLayout = (_volPurge.hidden == showPurge);
        if (showPurge) {
            mp_fmt_disk_bytes(root->purgeable_bytes, a, sizeof a);
            snprintf(buf, sizeof buf, "+%s 可释放", a);
            purgeLayout |= MPSetText(_volPurge, c_volPurge, buf);
        }
        if (_volPurge.hidden == showPurge) _volPurge.hidden = !showPurge;
        if (purgeLayout) {
            /* Used-line and purge badge share the row: size both from measured text. */
            const CGFloat rowW = MP_INNER - 22;
            CGFloat pw = showPurge ? _volPurge.textWidth + 2 + 2 * MP_LABEL_INSET : 0;
            if (showPurge) _volPurge.frame = NSMakeRect(rowW - pw, 32.5, pw, 12);
            _volUsed.frame = NSMakeRect(0, 32, rowW - (showPurge ? pw + 6 : 0), 13);
        }
    }
    for (int i = 0; i < nExtra; i++) {
        const mp_volume_t *v = extras[i];
        int r = i + 1;
        if (strcmp(_volPath[r], v->path) != 0) strlcpy(_volPath[r], v->path, sizeof _volPath[r]);
        MPSetText(_volName[r], c_volName[r], v->name);
        mp_fmt_disk_bytes(v->available_bytes, a, sizeof a);
        snprintf(buf, sizeof buf, "剩 %s", a);
        MPSetText(_volAvail[r], c_volAvail[r], buf);
        int kind = v->is_internal ? 1 : 0;
        if (kind != _volIconKind[r]) {
            _volIconKind[r] = kind;
            _volIcon[r].image = MPSymbol(kind ? @"internaldrive" : @"externaldrive.fill", 10, NSFontWeightRegular);
        }
        if ((int)v->status != _volStatus[r]) {
            _volStatus[r] = (int)v->status;
            NSColor *s0, *s1;
            MPDiskColors(v->status, &s0, &s1);
            [_volBar[r] setStartColor:s0 endColor:s1];
            _volAvail[r].mpColor = v->status == MP_HEALTH_GOOD ? MPWhite(0.75) : MPHealthColor(v->status);
        }
        [_volBar[r] updateFraction:v->used_pct / 100.0 animated:animated];
    }

    /* ---- Footer: network ---- */
    mp_fmt_speed(e->net.rx_bps, buf, sizeof buf);
    MPSetText(_netRx, c_netRx, buf);
    mp_fmt_speed(e->net.tx_bps, buf, sizeof buf);
    MPSetText(_netTx, c_netTx, buf);
    if (_netHistoryVersion != e->net.history_version) {
        _netHistoryVersion = e->net.history_version;
        float mx = MPRingMax(e->net.rx_history, MP_NET_HIST_LEN, e->net.hist_head, e->net.hist_count) * 1.15f;
        if (mx < 65536.0f) mx = 65536.0f;
        [_netSpark updateRingBuffer:e->net.rx_history length:MP_NET_HIST_LEN head:e->net.hist_head
                              count:e->net.hist_count maxValue:mx];
    }

    /* ---- Footer: battery / thermal ---- */
    if (footerMode == 1) {
        BOOL low = e->battery.percent <= 20;
        int key = 10 + (e->battery.charging ? 1 : 0) + (low ? 2 : 0);
        if (key != _sysIconKey) {
            _sysIconKey = key;
            _sysIcon.image = MPSymbol(e->battery.charging ? @"battery.100.bolt" : @"battery.75", 10.5, NSFontWeightRegular);
            _sysIcon.contentTintColor = low ? MPRGB(0.99, 0.36, 0.42, 1) : MPRGB(0.22, 0.87, 0.57, 1);
            _sysValue.mpFont = MPRounded(11.5, NSFontWeightBold);
        }
        snprintf(buf, sizeof buf, "%d%%", (int)e->battery.percent);
        MPSetText(_sysValue, c_sysValue, buf);
        MPSetText(_sysSub, c_sysSub, e->battery.charging ? "充电中" : (e->battery.plugged_in ? "电源供电" : "电池供电"));
    } else {
        int key = (int)e->thermal;
        if (key != _sysIconKey) {
            _sysIconKey = key;
            _sysIcon.image = MPSymbol(@"thermometer.medium", 10.5, NSFontWeightRegular);
            _sysIcon.contentTintColor = MPThermalColor(e->thermal);
            _sysValue.mpFont = MPFont(11, NSFontWeightSemibold);
        }
        MPSetText(_sysValue, c_sysValue, MPThermalLabel(e->thermal));
        mp_fmt_uptime(e->uptime_sec, a, sizeof a);
        snprintf(buf, sizeof buf, "已运行 %s", a);
        MPSetText(_sysSub, c_sysSub, buf);
    }
}

#pragma mark - AI quota (v2.1)

/* Claude terracotta / Codex emerald accents. */
static NSColor *MPAIAccent(int i) {
    return i == 0 ? MPRGB(0xE0 / 255.0, 0x7A / 255.0, 0x5F / 255.0, 1)
                  : MPRGB(0x10 / 255.0, 0xB9 / 255.0, 0x81 / 255.0, 1);
}

static int MPAIBand(const mp_provider_quota_t *p) {
    if (!p->available) return 3;
    if (p->primary_used_pct >= 90.0f) return 2;
    if (p->primary_used_pct >= 70.0f) return 1;
    return 0;
}

static NSColor *MPAIValueColor(int band) {
    switch (band) {
        case 1:  return MPRGB(0.98, 0.72, 0.22, 1);
        case 2:  return MPRGB(0.99, 0.36, 0.42, 1);
        case 3:  return MPWhite(0.45);
        default: return [NSColor whiteColor];
    }
}

static void MPAIBarColors(int provider, int band, NSColor *__strong *start, NSColor *__strong *end) {
    switch (band) {
        case 1:  *start = MPRGB(0.97, 0.64, 0.16, 1); *end = MPRGB(1.0, 0.78, 0.26, 1); break;
        case 2:  *start = MPRGB(0.96, 0.28, 0.42, 1); *end = MPRGB(1.0, 0.46, 0.36, 1); break;
        default:
            if (provider == 0) { *start = MPRGB(0xE0 / 255.0, 0x7A / 255.0, 0x5F / 255.0, 1); *end = MPRGB(0xF5 / 255.0, 0x9E / 255.0, 0x0B / 255.0, 1); }
            else               { *start = MPRGB(0x10 / 255.0, 0xB9 / 255.0, 0x81 / 255.0, 1); *end = MPRGB(0x38 / 255.0, 0xBD / 255.0, 0xF8 / 255.0, 1); }
            break;
    }
}

/* "70.3%" or "3%" (whole numbers drop the decimal). */
static void MPAIFmtPct(float v, char *out, size_t len) {
    if (fabsf(v - roundf(v)) < 0.05f) snprintf(out, len, "%d%%", (int)lroundf(v));
    else snprintf(out, len, "%.1f%%", v);
}

static const char *MPAIWindowName(int32_t mins, char *tmp, size_t len) {
    if (mins == 10080) return "周额度";
    if (mins == 300) return "5h";
    if (mins > 0 && mins % 1440 == 0) { snprintf(tmp, len, "%d天额度", mins / 1440); return tmp; }
    if (mins > 0 && mins % 60 == 0) { snprintf(tmp, len, "%dh", mins / 60); return tmp; }
    return "";
}

static void MPAIFmtReset(int64_t resetsAt, int64_t now, char *out, size_t len) {
    if (resetsAt <= 0) { out[0] = '\0'; return; }
    int64_t d = resetsAt - now;
    if (d <= 0) { strlcpy(out, "即将重置", len); return; }
    int days = (int)(d / 86400), hours = (int)((d % 86400) / 3600), mins = (int)((d % 3600) / 60);
    if (days > 0) {
        if (hours > 0) snprintf(out, len, "%d天%d小时后重置", days, hours);
        else snprintf(out, len, "%d天后重置", days);
    } else if (hours > 0) {
        if (mins > 0) snprintf(out, len, "%d小时%d分后重置", hours, mins);
        else snprintf(out, len, "%d小时后重置", hours);
    } else {
        snprintf(out, len, "%d分钟后重置", mins > 0 ? mins : 1);
    }
}

- (void)buildAIRow:(int)i title:(NSString *)title {
    const CGFloat rowW = MP_INNER - 22;
    mp_ai_row_t *r = &_aiRows[i];
    NSColor *accent = MPAIAccent(i);
    r->host = [[MPPassView alloc] initWithFrame:NSMakeRect(11, 0, rowW, MP_AI_ROW_H)];
    r->dot = [CALayer layer];
    r->dot.actions = MPNoActions();
    r->dot.frame = CGRectMake(0, 5.5, 6, 6);
    r->dot.cornerRadius = 3;
    r->dot.backgroundColor = accent.CGColor;
    [r->host.layer addSublayer:r->dot];

    r->name = MPMakeLabel(MPFont(12, NSFontWeightSemibold), [NSColor whiteColor], NSTextAlignmentLeft);
    r->name.stringValue = title;
    r->name.frame = NSMakeRect(8, 0, r->name.textWidth + 2 * MP_LABEL_INSET + 2, 17);
    [r->host.layer addSublayer:r->name];

    r->pillBg = [CALayer layer];
    r->pillBg.actions = MPNoActions();
    r->pillBg.cornerRadius = 7.5;
    r->pillBg.backgroundColor = [accent colorWithAlphaComponent:0.16].CGColor;
    r->pillBg.borderColor = [accent colorWithAlphaComponent:0.30].CGColor;
    r->pillBg.borderWidth = 0.5;
    r->pillBg.hidden = YES;
    [r->host.layer addSublayer:r->pillBg];
    NSColor *pillText = i == 0 ? MPRGB(0.97, 0.70, 0.60, 1) : MPRGB(0.45, 0.90, 0.72, 1);
    r->pill = MPMakeLabel(MPFont(9, NSFontWeightSemibold), pillText, NSTextAlignmentCenter);
    r->pill.hidden = YES;
    [r->host.layer addSublayer:r->pill];

    r->value = MPMakeLabel(MPRounded(12.5, NSFontWeightBold), [NSColor whiteColor], NSTextAlignmentRight);
    [r->host.layer addSublayer:r->value];

    NSColor *s0, *s1;
    MPAIBarColors(i, 0, &s0, &s1);
    r->bar = [[MPGradientBarView alloc] initWithFrame:NSMakeRect(0, 21, rowW, 5) startColor:s0 endColor:s1];
    [r->host addSubview:r->bar];

    r->sub = MPMakeLabel(MPMono(9.5, NSFontWeightRegular), MPWhite(0.54), NSTextAlignmentLeft);
    [r->host.layer addSublayer:r->sub];
    r->reset = MPMakeLabel(MPMono(9.5, NSFontWeightRegular), MPWhite(0.46), NSTextAlignmentRight);
    [r->host.layer addSublayer:r->reset];
    [_aiCard addSubview:r->host];
}

- (void)ensureAICard {
    if (_aiCard) return;
    __weak __typeof__(self) weakSelf = self;
    _aiCard = [self themedCardWithRadius:14];

    MPIconView *icon = MPMakeIcon(@"sparkles", 11, NSFontWeightSemibold, MPRGB(0.98, 0.78, 0.36, 1));
    icon.frame = NSMakeRect(11, 11, 14, 14);
    [_aiCard addSubview:icon];
    MPLabel *t = MPAdd(_aiCard, MPMakeLabel(MPFont(11.5, NSFontWeightSemibold), MPWhite(0.88), NSTextAlignmentLeft),
                       NSMakeRect(30, 10, 80, 16));
    t.stringValue = @"AI 额度";
    t.frame = NSMakeRect(30, 10, t.textWidth + 2 * MP_LABEL_INSET + 2, 16);

    _aiRefreshBtn = [[MPGlassIconButton alloc] initWithFrame:NSMakeRect(MP_INNER - 9 - 20, 8, 20, 20)
                                                  symbolName:@"arrow.clockwise"
                                                     tooltip:@"立即刷新 AI 额度"];
    _aiRefreshBtn.activeColor = MPRGB(0.98, 0.78, 0.36, 1);
    _aiRefreshBtn.onClick = ^{
        MPDashboardView *s = weakSelf; if (!s) return;
        if (s.onRefreshAIQuota) s.onRefreshAIQuota();
    };
    [_aiCard addSubview:_aiRefreshBtn];

    _aiFresh = MPAdd(_aiCard, MPMakeLabel(MPFont(9.5, NSFontWeightRegular), MPWhite(0.42), NSTextAlignmentRight),
                     NSMakeRect(120, 12, 60, 13));

    [self buildAIRow:0 title:@"Claude"];
    [self buildAIRow:1 title:@"Codex"];
    _aiRows[0].host.frame = NSMakeRect(11, 11 + 16 + 9, MP_INNER - 22, MP_AI_ROW_H);
    _aiRows[1].host.frame = NSMakeRect(11, 11 + 16 + 9 + MP_AI_ROW_H + 10, MP_INNER - 22, MP_AI_ROW_H);

    [_content addSubview:_aiCard];
    [self applyThemeToCards];
    c_aiFresh[0] = '\x01';
    for (int i = 0; i < 2; i++) { c_aiPill[i][0] = c_aiValue[i][0] = c_aiSub[i][0] = c_aiReset[i][0] = '\x01'; }
    _aiMinute = -1;
    [self renderAIQuota];
}

- (void)ensureCompactAIStrip {
    if (_cAIStrip) return;
    _cAIStrip = [self themedCardWithRadius:11];
    const CGFloat half = MP_INNER / 2.0;
    for (int i = 0; i < 2; i++) {
        CGFloat x0 = i == 0 ? 10 : half + 6;
        CALayer *dot = [CALayer layer];
        dot.actions = MPNoActions();
        dot.frame = CGRectMake(x0, 12, 6, 6);
        dot.cornerRadius = 3;
        dot.backgroundColor = MPAIAccent(i).CGColor;
        [_cAIStrip.layer addSublayer:dot];
        _cAILabel[i] = MPAdd(_cAIStrip, MPMakeLabel(MPMono(11, NSFontWeightMedium), MPWhite(0.88), NSTextAlignmentLeft),
                             NSMakeRect(x0 + 8, 7.5, half - 8 - 18, 15));
        c_cAI[i][0] = '\x01';
        _cAIBand[i] = -1;
    }
    [_content addSubview:_cAIStrip];
    [self applyThemeToCards];
    _aiMinute = -1;
    [self renderAIQuota];
}

- (void)updateAIQuota:(const mp_ai_quota_t *)quota animated:(BOOL)animated {
    if (!quota) return;
    _aiQuota = *quota;
    _hasAIQuota = YES;
    [self renderAIQuotaAnimated:animated];
}

- (void)renderAIQuota { [self renderAIQuotaAnimated:NO]; }

- (void)renderAIQuotaAnimated:(BOOL)animated {
    if (!_hasAIQuota) return;
    const int64_t now = (int64_t)time(NULL);
    _aiMinute = now / 60;
    const mp_ai_quota_t *q = &_aiQuota;
    const mp_provider_quota_t *prov[2] = { &q->claude, &q->codex };
    char buf[MP_CSTR], pa[24], pb[24], wn[24];

    /* ---- compact strip ---- */
    if (_cAIStrip && !_cAIStrip.hidden) {
        static const char *names[2] = { "Claude", "Codex" };
        for (int i = 0; i < 2; i++) {
            const mp_provider_quota_t *p = prov[i];
            if (p->available) snprintf(buf, sizeof buf, "%s 剩 %d%%", names[i], (int)lroundf(100.0f - p->primary_used_pct));
            else snprintf(buf, sizeof buf, "%s %s", names[i], p->loading ? "读取中…" : "未获取");
            if (MPSetText(_cAILabel[i], c_cAI[i], buf)) {
                CGFloat x0 = i == 0 ? 10 : MP_INNER / 2.0 + 6;
                CGFloat maxW = (i == 0 ? MP_INNER / 2.0 - 4 : MP_INNER - 6) - (x0 + 8);
                _cAILabel[i].frame = NSMakeRect(x0 + 8, 7.5, MAX(maxW, _cAILabel[i].textWidth + 2 * MP_LABEL_INSET + 2), 15);
            }
            int band = MPAIBand(p);
            if (band != _cAIBand[i]) {
                _cAIBand[i] = band;
                _cAILabel[i].mpColor = band == 0 ? MPWhite(0.88) : MPAIValueColor(band);
            }
        }
    }

    if (!_aiCard || _aiCard.hidden) return;

    /* ---- header freshness ---- */
    int64_t up = MAX(q->claude.updated_at, q->codex.updated_at);
    if (q->refreshing) {
        strlcpy(buf, "刷新中…", sizeof buf);
    } else if (up <= 0) {
        buf[0] = '\0';
    } else {
        int64_t age = now - up;
        if (age < 60) strlcpy(buf, "刚刚", sizeof buf);
        else if (age < 3600) snprintf(buf, sizeof buf, "%d分钟前", (int)(age / 60));
        else if (age < 86400) snprintf(buf, sizeof buf, "%d小时前", (int)(age / 3600));
        else snprintf(buf, sizeof buf, "%d天前", (int)(age / 86400));
    }
    if (MPSetText(_aiFresh, c_aiFresh, buf)) {
        CGFloat fw = _aiFresh.textWidth + 2 * MP_LABEL_INSET + 2;
        _aiFresh.frame = NSMakeRect(NSMinX(_aiRefreshBtn.frame) - 5 - fw, 12, fw, 13);
    }
    _aiRefreshBtn.active = q->refreshing;

    /* ---- provider rows ---- */
    const CGFloat rowW = MP_INNER - 22;
    for (int i = 0; i < 2; i++) {
        const mp_provider_quota_t *p = prov[i];
        mp_ai_row_t *r = &_aiRows[i];

        /* Plan pill: measured, sits right after the measured name. */
        if (MPSetText(r->pill, c_aiPill[i], p->plan_label)) {
            BOOL show = p->plan_label[0] != '\0';
            r->pill.hidden = !show;
            r->pillBg.hidden = !show;
            if (show) {
                CGFloat pillX = ceil(8 + MP_LABEL_INSET + (r->name.textWidth) + 7);
                CGFloat pillW = ceil(r->pill.textWidth + 12);
                CGFloat lh = MPLineHeight(r->pill.mpFont);
                r->pillBg.frame = CGRectMake(pillX, 1, pillW, 15);
                r->pill.frame = NSMakeRect(pillX, 1 + floor((15.0 - lh) / 2.0), pillW, lh);
            }
        }

        /* Remaining value. */
        if (p->available) snprintf(buf, sizeof buf, "剩 %d%%", (int)lroundf(100.0f - p->primary_used_pct));
        else strlcpy(buf, p->loading ? "读取中…" : "未获取", sizeof buf);
        if (MPSetText(r->value, c_aiValue[i], buf)) {
            CGFloat vw = r->value.textWidth + 2 * MP_LABEL_INSET + 2;
            r->value.frame = NSMakeRect(rowW - vw, -1, vw, 18);
        }

        int band = MPAIBand(p);
        if (band != r->band) {
            r->band = band;
            NSColor *s0, *s1;
            MPAIBarColors(i, band == 3 ? 0 : band, &s0, &s1);
            [r->bar setStartColor:s0 endColor:s1];
            r->value.mpColor = MPAIValueColor(band);
        }
        [r->bar updateFraction:p->available ? p->primary_used_pct / 100.0 : 0.0 animated:animated];

        /* Sub-line: window usage (+ secondary / free reset credits). */
        if (p->available) {
            MPAIFmtPct(p->primary_used_pct, pa, sizeof pa);
            const char *w = MPAIWindowName(p->primary_window_mins, wn, sizeof wn);
            int n = snprintf(buf, sizeof buf, "%s已用 %s", w, pa);
            if (p->has_secondary && n > 0 && (size_t)n < sizeof buf) {
                char wn2[24];
                MPAIFmtPct(p->secondary_used_pct, pb, sizeof pb);
                const char *w2 = MPAIWindowName(p->secondary_window_mins, wn2, sizeof wn2);
                snprintf(buf + n, sizeof buf - (size_t)n, " · %s %s", w2, pb);
            } else if (p->reset_credits > 0 && n > 0 && (size_t)n < sizeof buf) {
                snprintf(buf + n, sizeof buf - (size_t)n, " · 赠 %d次重置", (int)p->reset_credits);
            }
        } else if (p->error_msg[0]) {
            strlcpy(buf, p->error_msg, sizeof buf);
        } else {
            strlcpy(buf, p->loading ? "正在读取额度…" : "暂无数据", sizeof buf);
        }
        BOOL subChanged = MPSetText(r->sub, c_aiSub[i], buf);

        if (p->available) MPAIFmtReset(p->primary_resets_at, now, buf, sizeof buf);
        else buf[0] = '\0';
        BOOL resetChanged = MPSetText(r->reset, c_aiReset[i], buf);

        if (subChanged || resetChanged) {
            /* Both texts measured: the reset label keeps its full width, the
             * usage line takes the rest (they never overlap at 330pt). */
            CGFloat rw = r->reset.textWidth > 0 ? r->reset.textWidth + 2 * MP_LABEL_INSET + 2 : 0;
            r->reset.frame = NSMakeRect(rowW - rw, 31, rw, 13);
            CGFloat sw = r->sub.textWidth + 2 * MP_LABEL_INSET + 2;
            r->sub.frame = NSMakeRect(0, 31, MAX(sw, rowW - rw - 6), 13);
        }
    }
}

#pragma mark - Processes

- (void)updateProcessesTopCPU:(const mp_proc_t *)topCPU
                     cpuCount:(uint32_t)cpuCount
                       topMem:(const mp_proc_t *)topMem
                     memCount:(uint32_t)memCount {
    if (cpuCount > MP_TOP_PROCS) cpuCount = MP_TOP_PROCS;
    if (memCount > MP_TOP_PROCS) memCount = MP_TOP_PROCS;
    if (topCPU && cpuCount) memcpy(_topCPU, topCPU, sizeof(mp_proc_t) * cpuCount);
    if (topMem && memCount) memcpy(_topMem, topMem, sizeof(mp_proc_t) * memCount);
    _topCPUCount = topCPU ? cpuCount : 0;
    _topMemCount = topMem ? memCount : 0;
    [self renderProcRows];
}

- (void)renderProcRows {
    char buf[MP_CSTR];
    if (_cpuDrawer && _expandedSection == MPExpandSectionCPU) {
        _cpuPlaceholder.hidden = _topCPUCount > 0;
        for (uint32_t i = 0; i < MP_TOP_PROCS; i++) {
            BOOL show = i < _topCPUCount;
            _cpuRows[i].name.hidden = !show;
            _cpuRows[i].value.hidden = !show;
            if (!show) continue;
            const mp_proc_t *p = &_topCPU[i];
            MPSetText(_cpuRows[i].name, c_cpuRowName[i], p->name);
            snprintf(buf, sizeof buf, "%.1f%%", p->cpu_pct);
            MPSetText(_cpuRows[i].value, c_cpuRowVal[i], buf);
            int hot = p->cpu_pct >= 50.0f ? 1 : 0;
            if (hot != _cpuRowHot[i]) {
                _cpuRowHot[i] = hot;
                _cpuRows[i].value.mpColor = hot ? MPRGB(1.0, 0.42, 0.56, 1) : MPWhite(0.75);
            }
        }
    }
    if (_memDrawer && _expandedSection == MPExpandSectionMemory) {
        _memPlaceholder.hidden = _topMemCount > 0;
        for (uint32_t i = 0; i < MP_TOP_PROCS; i++) {
            BOOL show = i < _topMemCount;
            _memRows[i].name.hidden = !show;
            _memRows[i].value.hidden = !show;
            if (!show) continue;
            const mp_proc_t *p = &_topMem[i];
            MPSetText(_memRows[i].name, c_memRowName[i], p->name);
            mp_fmt_mem_gb(p->mem_bytes, false, buf, sizeof buf);
            MPSetText(_memRows[i].value, c_memRowVal[i], buf);
        }
    }
}

@end
