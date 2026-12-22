/*
 * MacPulse v4.0 — dark glass desktop and menu dashboard.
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
#define MP_MEM_DRAWER_H 206.0
#define MP_PROC_DETAIL_H 52.0
#define MP_SET_DRAWER_H 361.0
#define MP_AI_CARD_H(n) (11.0 + 16.0 + 9.0 + (n) * MP_AI_ROW_H + ((n) - 1) * MP_GAP + 11.0)
#define MP_AI_ROW_H     44.0
#define MP_AI_POOLS     4
#define MP_AI_STRIP_H   50.0
#define MP_HARDWARE_H   52.0
#define MP_NOTICE_H     26.0
#define MP_CLUSTER_H    17.0
#define MP_VPS_ROW_H    44.0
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

/* All dashboards share one settings object, so the contrast mode is shared too. */
static BOOL gHighContrast;
/* Faint whites carry the hierarchy on glass. On a solid background they would
 * only be hard to read. */
static NSColor *MPReadable(NSColor *c) {
    return gHighContrast && c.alphaComponent < 0.86 && c.alphaComponent > 0 ? [c colorWithAlphaComponent:0.86] : c;
}

static NSFont *MPFontLookup(int kind, CGFloat size, NSFontWeight w) {
    typedef struct { int kind; CGFloat size; NSFontWeight w; NSFont * __unsafe_unretained font; } mp_font_slot_t;
    static mp_font_slot_t sSlots[48];
    static int sCount = 0;
    static NSMutableArray<NSFont *> *sRetain = nil;
    for (int i = 0; i < sCount; i++) {
        if (sSlots[i].kind == kind && sSlots[i].size == size && sSlots[i].w == w) return sSlots[i].font;
    }
    NSFont *f = nil;
    if (kind == 0) {
        f = [NSFont systemFontOfSize:size weight:w];
    } else if (kind == 1) {
        f = [NSFont monospacedDigitSystemFontOfSize:size weight:w];
    } else {
        NSFont *base = [NSFont monospacedDigitSystemFontOfSize:size weight:w];
        NSFontDescriptor *d = [base.fontDescriptor fontDescriptorWithDesign:NSFontDescriptorSystemDesignRounded];
        f = (d ? [NSFont fontWithDescriptor:d size:size] : nil) ?: base;
    }
    if (f && sCount < 48) {
        if (!sRetain) sRetain = [NSMutableArray arrayWithCapacity:48];
        [sRetain addObject:f];
        sSlots[sCount++] = (mp_font_slot_t){ kind, size, w, f };
    }
    return f;
}
static NSFont *MPFont(CGFloat size, NSFontWeight w) { return MPFontLookup(0, size, w); }
static NSFont *MPMono(CGFloat size, NSFontWeight w) { return MPFontLookup(1, size, w); }
static NSFont *MPRounded(CGFloat size, NSFontWeight w) { return MPFontLookup(2, size, w); }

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
        case MPGlassThemeHighContrast:  /* opaque and flat, nothing shines through */
            return (mp_palette_t){ {0.04, 0.04, 0.05, 1.0}, {0.04, 0.04, 0.05, 1.0},
                                   0.06, 0.16, 0.60, 0.90, 0.90, NSVisualEffectMaterialHUDWindow };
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
- (void)refreshColor;
@end

@implementation MPLabel {
    CGFloat _cachedTextWidth;
    BOOL _textWidthValid;
}
- (void)setFrame:(CGRect)frame {
    [super setFrame:CGRectInset(frame, MP_LABEL_INSET, 0)];
}
- (void)setMpFont:(NSFont *)f {
    if (f == _mpFont || [f isEqual:_mpFont]) return;
    _mpFont = f;
    self.font = (__bridge CFTypeRef)f;
    self.fontSize = f.pointSize;
    _textWidthValid = NO;
}
- (void)setMpColor:(NSColor *)c {
    if (c == _mpColor || [c isEqual:_mpColor]) return;
    _mpColor = c;
    [self refreshColor];
}
- (void)refreshColor { self.foregroundColor = MPReadable(_mpColor).CGColor; }
- (void)setStringValue:(NSString *)s {
    if (_stringValue == s || [_stringValue isEqualToString:s]) return;
    _stringValue = [s copy];
    self.string = _stringValue;
    _textWidthValid = NO;
}
- (CGFloat)textWidth {
    if (!_stringValue.length || !_mpFont) return 0;
    if (!_textWidthValid) {
        _cachedTextWidth = ceil([_stringValue sizeWithAttributes:@{ NSFontAttributeName: _mpFont }].width);
        _textWidthValid = YES;
    }
    return _cachedTextWidth;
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
    l.contentsScale = NSScreen.mainScreen.backingScaleFactor ?: 1.0;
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

/* Preserve background dragging through the clip view's empty margins.
   Real controls still receive their own clicks, including the scroller. */
@interface MPDashboardClipView : NSClipView
@end
@implementation MPDashboardClipView
- (BOOL)mouseDownCanMoveWindow { return YES; }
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
    if (gHighContrast) {
        /* Chips, buttons and links have a caption and no border on glass. On a solid
         * background they need one to look clickable. A list row gets it while it is
         * hovered or selected, a box around every row would only be noise. */
        BOOL control = _interactive && (_textLabel || _selected || _hover);
        if (bw > 0 || control) {
            bw = MAX(bw, 1.0);
            border = border.alphaComponent > 0 ? [border colorWithAlphaComponent:MAX(border.alphaComponent, 0.6)]
                                               : control ? MPWhite(0.6) : border;
        }
    }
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

@interface MPGlassIconButton (MPTheme)
- (void)refreshAppearance;
@end

/* ------------------------------------------------------------------------ */
/* Dashboard                                                                 */
/* ------------------------------------------------------------------------ */
typedef struct {
    MPGlassCard *card;
    MPLabel *name;
    MPLabel *value;
} mp_proc_row_t;

/* SMB share row below the local volumes. */
typedef struct {
    MPGlassCard *card;
    MPLabel *name, *value;
    MPGradientBarView *bar;
    int status;
} mp_net_row_t;

/* One row per independent quota pool. */
typedef struct {
    NSView *host;
    CALayer *dot;
    MPLabel *name;
    CALayer *pillBg;
    MPLabel *pill;
    MPLabel *value;
    MPGradientBarView *bar;
    MPLabel *sub;
    MPLabel *reset;
    int band;            /* -1 unknown, 0 <70%, 1 70-89%, 2 >=90%, 3 unavailable */
    int resetStale;      /* -1 unknown, 0 normal, 1 amber stale */
} mp_ai_row_t;

/* One GPT / Codex OAuth account row inside _codexDrawer. */
typedef struct {
    MPGlassCard *card;
    CALayer *dot;
    MPLabel *email;
    CALayer *planBg;
    MPLabel *plan;
    MPLabel *value;
    MPLabel *sub;
    MPLabel *reset;
    int band;
    int activeStyle;
} mp_codex_row_t;

/* One VPS node row of the VPS 流量 card. */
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
    int band;            /* -1 unknown, 0 <75%, 1 75-89%, 2 >=90%, 3 unavailable */
    int resetStale;      /* -1 unknown, 0 normal, 1 amber stale/risk */
    int roleStyle;       /* -1 unknown, 0 ai, 1 bulk, 2+ extra */
} mp_vps_row_t;

@implementation MPDashboardView {
    MPSettings *_settings;
    CGFloat _cornerRadius;
    const mp_engine_t *_lastEngine;
    uint64_t _cpuHistoryVersion, _netHistoryVersion, _volumesVersion;

    /* background */
    NSVisualEffectView *_effect;
    MPPassView *_backdrop;
    CAGradientLayer *_tint;
    CALayer *_aura;
    MPPassView *_rimView;
    CAGradientLayer *_rim;
    CAShapeLayer *_rimMask;
    NSScrollView *_scrollView;
    MPPassView *_content;
    CGFloat _heightLimit;

    /* header */
    MPPassView *_header;
    CALayer *_orbHalo, *_orbDot;
    MPLabel *_title, *_subtitle;
    MPPassView *_modePill;
    MPLabel *_modePillLabel;
    MPGlassIconButton *_btnPrimary, *_btnCompact, *_btnGear;
    int _prevLevel;
    BOOL _headerDirty;
    char c_healthTip[1024];
    /* Only while Preboot looks like a staged system update. */
    MPGlassCard *_noticeCard;
    MPLabel *_noticeLabel;
    mp_cstr_t c_notice;
    BOOL _noticeShown;
    BOOL _reduceMotion;

    /* full body */
    BOOL _fullBuilt;
    MPGlassCard *_cpuCard, *_memCard, *_storageCard, *_netCard, *_sysCard;
    MPGlassCard *_hardwareCard;
    MPLabel *_gpuUsage, *_topFootprint, *_nvmeRead, *_nvmeWrite;
    mp_cstr_t c_gpuUsage, c_topFootprint, c_nvmeRead, c_nvmeWrite;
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

    /* v4.1 SMB shares */
    MPLabel *_netCaption;
    mp_net_row_t _netRows[MP_NET_MAX_VOLUMES];
    mp_net_volume_t _netVolumes[MP_NET_MAX_VOLUMES];
    uint32_t _netCount;
    mp_cstr_t c_netName[MP_NET_MAX_VOLUMES], c_netValue[MP_NET_MAX_VOLUMES];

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
    MPLabel *_cpuDrawerLoad, *_cpuClusters, *_cpuScale;
    CGFloat _cpuScaleX;
    BOOL _clustersShown;
    mp_cstr_t c_cpuClusters;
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
    NSArray<MPGlassCard *> *_chipsPlacement, *_chipsTheme, *_chipsInterval, *_chipsMenuBar, *_chipsAIPools;
    NSSwitch *_loginSwitch;
    MPGlassCard *_btnToggleWidget;
    MPLabel *_btnToggleWidgetLabel;

    /* themed glass cards */
    NSMutableArray<MPGlassCard *> *_themedCards;

    /* process snapshots */
    mp_proc_board_t _board;
    BOOL _singleProcesses;         /* NO: grouped by family */
    MPGlassCard *_cpuGroupChip, *_memGroupChip, *_activityLink;
    MPLabel *_cpuGap, *_memPaging;
    mp_cstr_t c_cpuGap, c_memPaging;

    /* selected process, shared by both drawers */
    BOOL _hasPick, _hasDetail;
    BOOL _pickLeads;             /* still the heaviest of its family */
    mp_proc_item_t _pick;
    mp_proc_detail_t _detail;
    MPGlassCard *_detailCard, *_detailPriority, *_detailStop;
    MPLabel *_detailTitle, *_detailState;
    mp_cstr_t c_detailTitle, c_detailState;

    /* C-string caches */
    mp_cstr_t c_title, c_subtitle, c_pill;
    mp_cstr_t c_cpuCores, c_cpuLoad, c_cpuUser, c_cpuSys, c_cpuGaugeTxt;
    mp_cstr_t c_memUsed, c_memComp, c_memSwap, c_memGaugeTxt, c_memGaugeSub, c_press;
    mp_cstr_t c_storageCount, c_volName[1 + MP_MAX_EXTRA], c_volAvail[1 + MP_MAX_EXTRA], c_volUsed, c_volPurge;
    mp_cstr_t c_netRx, c_netTx, c_sysValue, c_sysSub;
    mp_cstr_t c_cCpu, c_cMem, c_cDisk, c_cRx, c_cTx;
    mp_cstr_t c_cpuScale, c_cpuDrawerLoad, c_memHeadroom, c_memLegend[4];
    mp_cstr_t c_cpuRowName[MP_TOP_PROCS], c_cpuRowVal[MP_TOP_PROCS];
    mp_cstr_t c_memRowName[MP_TOP_PROCS], c_memRowVal[MP_TOP_PROCS];
    mp_cstr_t c_toggleWidget;
    int _cpuRowHot[MP_TOP_PROCS];

    /* v2.1 AI quota card */
    mp_ai_quota_t _aiQuota;
    BOOL _hasAIQuota;
    int64_t _aiMinute;
    int _aiVisibleMask;
    int _aiVisibleCount;
    MPGlassCard *_aiCard;
    MPLabel *_aiFresh;
    int _aiFreshStale;
    MPGlassIconButton *_aiRefreshBtn;
    mp_ai_row_t _aiRows[MP_AI_POOLS];
    mp_cstr_t c_aiFresh, c_aiPill[MP_AI_POOLS], c_aiValue[MP_AI_POOLS], c_aiSub[MP_AI_POOLS], c_aiReset[MP_AI_POOLS];
    char c_aiTip[640];

    /* v2.1 compact AI strip */
    MPGlassCard *_cAIStrip;
    MPGlassCard *_cCodexHit;
    CALayer *_cAIDot[MP_AI_POOLS];
    MPLabel *_cAILabel[MP_AI_POOLS];
    int _cAIBand[MP_AI_POOLS];
    mp_cstr_t c_cAI[MP_AI_POOLS];

    /* GPT / Codex OAuth account switcher drawer */
    mp_codex_accounts_t _codexAccounts;
    BOOL _hasCodexAccounts;
    MPGlassCard *_codexRowCard;
    MPIconView *_codexChevron;
    MPLabel *_codexAcctHint;
    mp_cstr_t c_codexAcctHint;
    char c_codexRowTip[256];
    MPGlassCard *_codexDrawer;
    MPLabel *_codexModeLabel;
    MPGlassIconButton *_codexRefreshBtn;
    mp_codex_row_t _codexRows[MP_CODEX_MAX_ACCOUNTS];
    MPLabel *_codexEmptyLabel;
    MPLabel *_codexStatusLabel;
    MPGlassCard *_codexAddChip, *_codexNextChip;
    mp_cstr_t c_codexMode, c_codexEmpty, c_codexStatus;
    mp_cstr_t c_codexEmail[MP_CODEX_MAX_ACCOUNTS], c_codexPlan[MP_CODEX_MAX_ACCOUNTS];
    mp_cstr_t c_codexVal[MP_CODEX_MAX_ACCOUNTS], c_codexSub[MP_CODEX_MAX_ACCOUNTS], c_codexReset[MP_CODEX_MAX_ACCOUNTS];
    uint32_t _codexLayoutCount;
    BOOL _codexLayoutHasStatus;

    /* v2.1 settings switch */
    NSSwitch *_aiSwitch;

    /* v3.2 VPS traffic card */
    mp_vps_quota_t _vpsQuota;
    BOOL _hasVpsQuota;
    int64_t _vpsMinute;
    int _vpsRowCount;
    MPGlassCard *_vpsCard;
    CALayer *_vpsSumPillBg;
    MPLabel *_vpsSumPill;
    MPLabel *_vpsFresh;
    int _vpsFreshStale;
    MPGlassIconButton *_vpsRefreshBtn;
    mp_vps_row_t _vpsRows[MP_VPS_MAX_NODES];
    mp_cstr_t c_vpsSum, c_vpsFresh;
    mp_cstr_t c_vpsName[MP_VPS_MAX_NODES], c_vpsPill[MP_VPS_MAX_NODES];
    mp_cstr_t c_vpsValue[MP_VPS_MAX_NODES], c_vpsSub[MP_VPS_MAX_NODES], c_vpsReset[MP_VPS_MAX_NODES];
    char c_vpsTip[512];

    /* v3.2 compact VPS strip */
    MPGlassCard *_cVpsStrip;
    CALayer *_cVpsDot[2];
    MPLabel *_cVpsLabel[2];
    int _cVpsBand[2];
    mp_cstr_t c_cVps[2];

    /* v3.2 settings switch */
    NSSwitch *_vpsSwitch;
    NSSwitch *_alertSwitch;
    MPGlassCard *_alertChip;             /* notification permission; right edge fixed */
    NSInteger _alertChipState;

    /* v3.3 API & Tailscale status line in settings drawer */
    MPLabel *_apiStatusLabel;
    mp_cstr_t c_apiStatus;
}

#pragma mark - Accessibility

static BOOL (^sReduceTransparency)(void);
static BOOL (^sReduceMotion)(void);
+ (BOOL (^)(void))reduceTransparency {
    return sReduceTransparency ?: ^BOOL { return NSWorkspace.sharedWorkspace.accessibilityDisplayShouldReduceTransparency; };
}
+ (void)setReduceTransparency:(BOOL (^)(void))block { sReduceTransparency = [block copy]; }
+ (BOOL (^)(void))reduceMotion {
    return sReduceMotion ?: ^BOOL { return NSWorkspace.sharedWorkspace.accessibilityDisplayShouldReduceMotion; };
}
+ (void)setReduceMotion:(BOOL (^)(void))block { sReduceMotion = [block copy]; }

- (MPGlassTheme)effectiveTheme {
    return MPDashboardView.reduceTransparency() ? MPGlassThemeHighContrast : _settings.glassTheme;
}

/* The saved theme is never touched, so switching the system option off restores it. */
- (void)accessibilityDisplayChanged:(NSNotification *)note {
    [self applySettingsAnimated:NO];
}

static void MPRefreshColors(NSView *view) {
    if ([view isKindOfClass:MPGlassCard.class]) [(MPGlassCard *)view refreshStyle];
    else if ([view isKindOfClass:MPGlassIconButton.class]) [(MPGlassIconButton *)view refreshAppearance];
    for (CALayer *l in view.layer.sublayers) if ([l isKindOfClass:MPLabel.class]) [(MPLabel *)l refreshColor];
    for (NSView *child in view.subviews) MPRefreshColors(child);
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
        for (int i = 0; i < MP_AI_POOLS; ++i) {
            _aiRows[i].band = _aiRows[i].resetStale = _cAIBand[i] = -1;
        }
        for (int i = 0; i < MP_CODEX_MAX_ACCOUNTS; ++i) {
            _codexRows[i].band = _codexRows[i].activeStyle = -1;
        }
        _aiVisibleMask = -1;
        _aiVisibleCount = MP_AI_POOLS;
        _aiFreshStale = -1;
        _aiMinute = -1;
        _vpsRowCount = 2;
        for (int i = 0; i < MP_VPS_MAX_NODES; i++) {
            _vpsRows[i].band = -1;
            _vpsRows[i].resetStale = -1;
            _vpsRows[i].roleStyle = -1;
        }
        _vpsFreshStale = -1;
        _cVpsBand[0] = _cVpsBand[1] = -1;
        _vpsMinute = -1;
        _themedCards = [NSMutableArray arrayWithCapacity:12];

        self.wantsLayer = YES;
        self.layerContentsRedrawPolicy = NSViewLayerContentsRedrawNever;
        self.appearance = [NSAppearance appearanceNamed:NSAppearanceNameDarkAqua];
        self.layer.cornerRadius = _cornerRadius;
        self.layer.cornerCurve = kCACornerCurveContinuous;
        self.layer.masksToBounds = YES;

        [self buildBackground];
        _scrollView = [[NSScrollView alloc] initWithFrame:self.bounds];
        _scrollView.contentView = [[MPDashboardClipView alloc] initWithFrame:self.bounds];
        _scrollView.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
        _scrollView.borderType = NSNoBorder;
        _scrollView.drawsBackground = NO;
        _scrollView.hasHorizontalScroller = NO;
        _scrollView.hasVerticalScroller = YES;
        _scrollView.scrollerStyle = NSScrollerStyleOverlay;
        _scrollView.autohidesScrollers = YES;
        _scrollView.horizontalScrollElasticity = NSScrollElasticityNone;
        _content = [[MPPassView alloc] initWithFrame:self.bounds];
        _scrollView.documentView = _content;
        [self addSubview:_scrollView];
        [self fitToScreen:NSScreen.mainScreen];
        [self buildHeader];
        [self addSubview:_rimView]; /* rim on top of everything */

        [NSWorkspace.sharedWorkspace.notificationCenter addObserver:self selector:@selector(accessibilityDisplayChanged:)
            name:NSWorkspaceAccessibilityDisplayOptionsDidChangeNotification object:nil];
        [self applySettingsAnimated:NO];
    }
    return self;
}

- (void)dealloc {
    [NSWorkspace.sharedWorkspace.notificationCenter removeObserver:self];
}

- (BOOL)isFlipped { return YES; }
- (BOOL)isOpaque { return NO; }

#pragma mark - Screen and backing changes

- (void)updateViewport {
    CGFloat height = MIN(_content.frame.size.height, _heightLimit);
    if (height == _idealHeight) return;
    _idealHeight = height;
    [self invalidateIntrinsicContentSize];
    if (_onHeightChange) _onHeightChange(height);
}

- (void)fitToScreen:(NSScreen *)screen {
    screen = screen ?: self.window.screen ?: NSScreen.mainScreen;
    /* Leave space for the popover's pointer, shadow and menu anchor. */
    CGFloat allowance = _hostMode == MPDashboardHostModeMenuBarPopover ? 48.0 : 12.0;
    _heightLimit = screen ? MAX(1.0, floor(screen.visibleFrame.size.height - allowance)) : CGFLOAT_MAX;
    [self updateViewport];
}

- (void)screenDidChange:(NSNotification *)note {
    [self fitToScreen:self.window.screen];
}

- (void)viewWillMoveToWindow:(NSWindow *)window {
    NSNotificationCenter *nc = NSNotificationCenter.defaultCenter;
    if (self.window) {
        [nc removeObserver:self name:NSWindowDidChangeScreenNotification object:self.window];
        [nc removeObserver:self name:NSApplicationDidChangeScreenParametersNotification object:nil];
    }
    [super viewWillMoveToWindow:window];
}

- (void)viewDidMoveToWindow {
    [super viewDidMoveToWindow];
    if (!self.window) return;
    NSNotificationCenter *nc = NSNotificationCenter.defaultCenter;
    [nc addObserver:self selector:@selector(screenDidChange:)
               name:NSWindowDidChangeScreenNotification object:self.window];
    [nc addObserver:self selector:@selector(screenDidChange:)
               name:NSApplicationDidChangeScreenParametersNotification object:nil];
    if (self.window.screen) [self fitToScreen:self.window.screen];
    [self refreshDrawingScale];
}

/* Visit only dashboard-owned layers. AppKit's blur, switches, scroll bars,
   and image views own their own backing-resolution policy. */
static void MPScaleCardContents(NSView *view) {
    MPUpdateDrawingScale(view);
    for (NSView *child in view.subviews) {
        if ([child isKindOfClass:MPPassView.class] || [child isKindOfClass:MPGlassCard.class])
            MPScaleCardContents(child);
    }
}

- (void)refreshDrawingScale {
    MPUpdateDrawingScale(_rimView);
    MPUpdateDrawingScale(_backdrop);
    MPScaleCardContents(_content);
}

- (void)viewDidChangeBackingProperties {
    [super viewDidChangeBackingProperties];
    if (_content) [self refreshDrawingScale];
}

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
    [self buildNetRows];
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

- (void)buildNetRows {
    const CGFloat rowW = MP_INNER - 22;
    NSColor *tone = MPRGB(0.70, 0.64, 1.0, 1);
    _netCaption = MPAdd(_storageCard, MPMakeLabel(MPFont(9.5, NSFontWeightSemibold), tone, NSTextAlignmentLeft),
                        NSMakeRect(11, 0, rowW, 13));
    _netCaption.stringValue = @"网络存储 · SMB（系统缓存容量）";
    _netCaption.hidden = YES;
    __weak __typeof__(self) weakSelf = self;
    for (int i = 0; i < MP_NET_MAX_VOLUMES; i++) {
        mp_net_row_t *r = &_netRows[i];
        MPGlassCard *row = [[MPGlassCard alloc] initWithRadius:6];
        row.interactive = YES;
        row.hoverFillColor = MPWhite(0.04);
        row.borderWidth = 0;
        [row refreshStyle];
        row.onClick = ^{
            MPDashboardView *s = weakSelf;
            if (!s || (uint32_t)i >= s->_netCount) return;
            NSString *path = [NSString stringWithUTF8String:s->_netVolumes[i].path];
            if (!path) return;
            /* Finder may have to wait for an offline server. This thread must not. */
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
                [[NSWorkspace sharedWorkspace] openURL:[NSURL fileURLWithPath:path isDirectory:YES]];
            });
        };
        MPIconView *icon = MPMakeIcon(@"externaldrive.connected.to.line.below", 10, NSFontWeightRegular, tone);
        icon.frame = NSMakeRect(0, 1, 14, 12);
        [row addSubview:icon];
        r->name = MPAdd(row, MPMakeLabel(MPFont(10.5, NSFontWeightMedium), MPWhite(0.84), NSTextAlignmentLeft),
                        NSMakeRect(22, 0, 74, 14));
        r->bar = [[MPGradientBarView alloc] initWithFrame:NSMakeRect(104, 4.5, rowW - 104 - 112, 5) startColor:tone endColor:tone];
        [row addSubview:r->bar];
        r->value = MPAdd(row, MPMakeLabel(MPRounded(10, NSFontWeightSemibold), MPWhite(0.75), NSTextAlignmentRight),
                         NSMakeRect(rowW - 106, 0, 106, 14));
        r->card = row;
        r->status = -1;
        row.hidden = YES;
        [_storageCard addSubview:row];
    }
}

- (void)updateNetVolumes:(const mp_net_volume_t *)volumes count:(uint32_t)count {
    count = volumes ? MIN(count, MP_NET_MAX_VOLUMES) : 0;
    BOOL resized = count != _netCount;
    if (count) memcpy(_netVolumes, volumes, sizeof(*volumes) * count);
    _netCount = count;
    if (!_fullBuilt) return;       /* relayout renders them once built */
    if (resized && ![self isCompact]) [self relayout];
    else [self renderNetRows];
}

- (void)renderNetRows {
    char buf[MP_CSTR], a[48];
    for (uint32_t i = 0; i < _netCount; i++) {
        const mp_net_volume_t *v = &_netVolumes[i];
        mp_net_row_t *r = &_netRows[i];
        MPSetText(r->name, c_netName[i], v->name);
        if (v->total_bytes > 0) {
            mp_fmt_disk_bytes(v->available_bytes, a, sizeof a);
            snprintf(buf, sizeof buf, "剩 %s · %d%%", a, (int)lroundf(v->used_pct));
        } else strlcpy(buf, "容量未知", sizeof buf);
        MPSetText(r->value, c_netValue[i], buf);
        if ((int)v->status != r->status) {
            r->status = (int)v->status;
            NSColor *s0 = MPRGB(0.50, 0.44, 0.98, 1), *s1 = MPRGB(0.74, 0.66, 1.0, 1);
            if (v->status != MP_HEALTH_GOOD) MPDiskColors(v->status, &s0, &s1);
            [r->bar setStartColor:s0 endColor:s1];
            r->value.mpColor = v->status == MP_HEALTH_GOOD ? MPWhite(0.75) : MPHealthColor(v->status);
        }
        [r->bar updateFraction:v->used_pct / 100.0 animated:NO];
    }
}

- (CGFloat)storageHeight {
    CGFloat h = 11 + 16;                     /* top pad + header */
    if (_hasRootVol) h += 9 + 45;            /* primary block    */
    int n = _extraCount > 0 ? _extraCount : 0;
    if (n > 0) h += 11 + n * 14 + (n - 1) * 6;
    if (_netCount) h += 11 + 13 + _netCount * 20;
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
    if (n > 0) y -= 6;
    _storageCount.hidden = (n == 0);
    _netCaption.hidden = !_netCount;
    if (_netCount) {
        y += 11;
        _netCaption.frame = NSMakeRect(11, y, rowW, 13);
        y += 13;
    }
    for (uint32_t i = 0; i < MP_NET_MAX_VOLUMES; i++) {
        _netRows[i].card.hidden = i >= _netCount;
        if (i >= _netCount) continue;
        y += 6;
        _netRows[i].card.frame = NSMakeRect(11, y, rowW, 14);
        y += 14;
    }
    [self renderNetRows];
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

static void MPChipSetSelected(MPGlassCard *c, BOOL sel);

- (void)buildProcRows:(mp_proc_row_t *)rows inCard:(NSView *)card startY:(CGFloat)y0 valueWidth:(CGFloat)vw valueColor:(NSColor *)vc memory:(BOOL)memory {
    __weak __typeof__(self) weakSelf = self;
    for (int i = 0; i < MP_TOP_PROCS; i++) {
        MPGlassCard *row = [[MPGlassCard alloc] initWithRadius:5];
        row.interactive = YES;
        row.hoverFillColor = MPWhite(0.06);
        row.selectedFillColor = MPWhite(0.11);
        row.borderWidth = 0;
        row.frame = NSMakeRect(5, y0 + i * 20 - 2, MP_INNER - 10, 19);
        row.onClick = ^{ [weakSelf pickRow:i memory:memory]; };
        [row refreshStyle];
        row.hidden = YES;
        MPLabel *n = MPMakeLabel(MPFont(11, NSFontWeightMedium), MPWhite(0.88), NSTextAlignmentLeft);
        n.truncationMode = kCATruncationMiddle;
        MPLabel *v = MPMakeLabel(MPRounded(10.5, NSFontWeightSemibold), vc, NSTextAlignmentRight);
        rows[i].card = row;
        rows[i].name = MPAdd(row, n, NSMakeRect(6, 2, MP_INNER - 22 - vw - 8, 15));
        rows[i].value = MPAdd(row, v, NSMakeRect(MP_INNER - 16 - vw, 2, vw, 15));
        [card addSubview:row];
    }
}

/* Family / single switch at the bottom left of either process drawer. */
- (MPGlassCard *)groupChipInDrawer:(NSView *)drawer {
    __weak __typeof__(self) weakSelf = self;
    MPGlassCard *chip = [self chipWithTitle:@"按应用聚合" action:^{
        MPDashboardView *s = weakSelf; if (!s) return;
        s->_singleProcesses = !s->_singleProcesses;
        [s clearPick];
        [s relayout];
        [s renderProcRows];
    }];
    chip.toolTip = @"点击在按应用（进程族）聚合与单个进程之间切换";
    [drawer addSubview:chip];
    return chip;
}

/* New caption, same right edge. */
static void MPChipSetTitle(MPGlassCard *chip, NSString *title) {
    if ([(NSString *)chip.textLabel.stringValue isEqualToString:title]) return;
    CGFloat w = ceil([title sizeWithAttributes:@{ NSFontAttributeName: MPFont(9.5, NSFontWeightSemibold) }].width) + 14;
    chip.frame = NSMakeRect(NSMaxX(chip.frame) - w, NSMinY(chip.frame), w, NSHeight(chip.frame));
    chip.textLabel.frame = NSMakeRect(0, 3, w, 13);
    chip.textLabel.stringValue = title;
}

- (void)ensureDetailInDrawer:(NSView *)drawer {
    if (!_detailCard) {
        __weak __typeof__(self) weakSelf = self;
        _detailCard = [[MPGlassCard alloc] initWithRadius:8];
        _detailCard.fillColor = MPWhite(0.06);
        _detailCard.borderColor = MPWhite(0.10);
        [_detailCard refreshStyle];
        CGFloat w = MP_INNER - 22;
        _detailTitle = MPAdd(_detailCard, MPMakeLabel(MPFont(10.5, NSFontWeightSemibold), MPWhite(0.90), NSTextAlignmentLeft),
                             NSMakeRect(8, 5, w - 16, 14));
        _detailTitle.truncationMode = kCATruncationMiddle;
        _detailState = MPAdd(_detailCard, MPMakeLabel(MPFont(9.5, NSFontWeightRegular), MPWhite(0.55), NSTextAlignmentLeft),
                             NSMakeRect(8, 26, w - 16 - 132, 13));
        _detailStop = [self chipWithTitle:@"温和停止…" action:^{ [weakSelf requestAction:MP_PROC_ACTION_TERMINATE]; }];
        _detailStop.textLabel.mpColor = MPRGB(1.0, 0.55, 0.58, 1);
        _detailStop.frame = NSMakeRect(w - 8 - _detailStop.frame.size.width, 23, _detailStop.frame.size.width, 20);
        _detailPriority = [self chipWithTitle:@"后台降级" action:^{
            MPDashboardView *s = weakSelf; if (!s) return;
            [s requestAction:s->_detail.background ? MP_PROC_ACTION_RESTORE : MP_PROC_ACTION_BACKGROUND];
        }];
        _detailPriority.frame = NSMakeRect(NSMinX(_detailStop.frame) - 6 - _detailPriority.frame.size.width, 23,
                                           _detailPriority.frame.size.width, 20);
        [_detailCard addSubview:_detailStop];
        [_detailCard addSubview:_detailPriority];
    }
    if (_detailCard.superview != drawer) [drawer addSubview:_detailCard];
}

- (const mp_proc_item_t *)rowsForMemory:(BOOL)memory count:(uint32_t *)count {
    const mp_proc_board_t *b = &_board;
    *count = memory ? (_singleProcesses ? b->mem_count : b->mem_family_count)
                    : (_singleProcesses ? b->cpu_count : b->cpu_family_count);
    return memory ? (_singleProcesses ? b->mem : b->mem_family) : (_singleProcesses ? b->cpu : b->cpu_family);
}

static BOOL MPSameProcess(const mp_proc_item_t *a, const mp_proc_item_t *b) {
    return a->pid == b->pid && a->start_abstime == b->start_abstime && a->system == b->system;
}

/* One row of the list. A family keeps its row while its heaviest member changes. */
- (BOOL)isPickedRow:(const mp_proc_item_t *)p {
    if (!_hasPick) return NO;
    return _singleProcesses ? MPSameProcess(p, &_pick) : p->system == _pick.system && !strcmp(p->name, _pick.name);
}

- (void)clearPick {
    _hasPick = _hasDetail = NO;
}

/* Actions stay on the process the user picked, even if another member of its family
 * is heavier by now. Only when it has exited does the selection move on. */
- (void)syncPick {
    if (!_hasPick) return;
    uint32_t count;
    const mp_proc_item_t *rows = [self rowsForMemory:_expandedSection == MPExpandSectionMemory count:&count], *row = NULL;
    for (uint32_t i = 0; i < count && !row; i++) if ([self isPickedRow:&rows[i]]) row = &rows[i];
    if (row) {
        if (_pick.system || (_hasDetail && !_detail.alive && !MPSameProcess(row, &_pick))) {
            _pick = *row;
            _hasDetail = NO;
        }
        _pick.count = row->count;
        _pickLeads = MPSameProcess(row, &_pick);
    }
    [self renderDetail];
    /* Exited, demoted or renamed since: the drawer is open, so look again. */
    if (!_pick.system && _onInspectProcess) _onInspectProcess(_pick);
}

- (void)pickRow:(int)index memory:(BOOL)memory {
    uint32_t count;
    const mp_proc_item_t *rows = [self rowsForMemory:memory count:&count];
    if (index < 0 || (uint32_t)index >= count) return;
    mp_proc_item_t item = rows[index];
    BOOL again = [self isPickedRow:&item];
    [self clearPick];
    if (!again) {
        _pick = item;
        _hasPick = _pickLeads = YES;
    }
    [self relayout];
    [self renderProcRows];
    /* Nothing is read about another user's process beyond what ps printed. */
    if (_hasPick && !item.system && _onInspectProcess) _onInspectProcess(item);
}

- (void)requestAction:(mp_proc_action_t)action {
    if (_hasPick && _hasDetail && _detail.actionable && !_pick.system && _onProcessAction) _onProcessAction(_pick, action);
}

- (void)updateProcessDetail:(const mp_proc_detail_t *)detail {
    if (!detail || !_hasPick || _pick.system || detail->pid != _pick.pid || detail->start_abstime != _pick.start_abstime) return;
    _detail = *detail;
    _hasDetail = YES;
    [self renderDetail];
}

- (void)renderDetail {
    if (!_detailCard) return;
    _detailCard.hidden = !_hasPick;
    if (!_hasPick) return;
    char buf[MP_CSTR];
    int n = _pick.count > 1 ? snprintf(buf, sizeof buf, "%s ×%u · %sPID %d", _pick.name, _pick.count, _pickLeads ? "占用最高 " : "", (int)_pick.pid)
                            : snprintf(buf, sizeof buf, "%s%s · PID %d", _pick.system ? "[系统] " : "", _pick.name, (int)_pick.pid);
    if (_hasDetail && _detail.script[0] && n > 0 && (size_t)n + 4 + strlen(_detail.script) < sizeof buf)
        snprintf(buf + n, sizeof buf - (size_t)n, " · %s", _detail.script);
    MPSetText(_detailTitle, c_detailTitle, buf);
    BOOL act = _hasDetail && _detail.actionable;
    const char *state = _pick.system ? "系统进程，仅供查看" : !_hasDetail ? "正在读取…"
        : !_detail.alive ? "进程已退出" : _detail.policy_invalid ? "安全策略文件无效，操作已锁定" : _detail.daemon ? "远程或网络服务，已锁定" : !act ? "受保护进程，仅供查看"
        : _detail.background ? "已降为后台优先级" : _pick.count > 1 ? "操作只影响此 PID" : "可降级或停止";
    MPSetText(_detailState, c_detailState, state);
    _detailCard.toolTip = _hasDetail && _detail.alive && _detail.policy_invalid
        ? @"~/.config/macpulse/safety_policy.json 无法通过校验（键名、取值、属主或权限）。\n修正前无法判断哪些进程受保护，因此不提供任何操作。" : nil;
    _detailStop.hidden = _detailPriority.hidden = !act;
    MPChipSetTitle(_detailPriority, _hasDetail && _detail.background ? @"恢复优先级" : @"后台降级");
    CGFloat right = act ? NSMinX(_detailPriority.frame) - 6 : NSWidth(_detailCard.frame) - 8;
    _detailState.frame = NSMakeRect(8, 26, MAX(0, right - 8), 13);
}

/* Positions everything below the rows. Returns the drawer height. */
- (CGFloat)layoutProcDrawer:(NSView *)drawer base:(CGFloat)base chip:(MPGlassCard *)chip {
    CGFloat height = base;
    [self ensureDetailInDrawer:drawer];
    if (_hasPick) {
        _detailCard.frame = NSMakeRect(11, base - 27, MP_INNER - 22, MP_PROC_DETAIL_H - 6);
        height += MP_PROC_DETAIL_H;
    }
    chip.frame = NSMakeRect(9, height - 27, chip.frame.size.width, 20);
    MPChipSetSelected(chip, !_singleProcesses);
    [self renderDetail];
    return height;
}

- (void)ensureCpuDrawer {
    if (_cpuDrawer) return;
    _cpuDrawer = [self drawerWithBorder:MPRGB(1.0, 0.35, 0.56, 0.28) fillAlpha:0.24];
    MPLabel *t = MPAdd(_cpuDrawer, MPMakeLabel(MPFont(11, NSFontWeightSemibold), MPWhite(0.85), NSTextAlignmentLeft),
                       NSMakeRect(11, 10, 150, 15));
    t.stringValue = @"CPU 进程";
    t.frame = NSMakeRect(11, 10, t.textWidth + 2 * MP_LABEL_INSET + 2, 15);
    _cpuScaleX = 11 + t.textWidth + 2 * MP_LABEL_INSET + 4;
    _cpuScale = MPAdd(_cpuDrawer, MPMakeLabel(MPFont(9, NSFontWeightRegular), MPWhite(0.48), NSTextAlignmentLeft), NSZeroRect);
    _cpuDrawerLoad = MPAdd(_cpuDrawer, MPMakeLabel(MPMono(9.5, NSFontWeightRegular), MPWhite(0.48), NSTextAlignmentRight),
                           NSMakeRect(150, 11, MP_INNER - 11 - 150, 13));
    [self buildProcRows:_cpuRows inCard:_cpuDrawer startY:33 valueWidth:54 valueColor:MPWhite(0.75) memory:NO];
    _cpuPlaceholder = MPAdd(_cpuDrawer, MPMakeLabel(MPFont(10.5, NSFontWeightRegular), MPWhite(0.55), NSTextAlignmentLeft),
                            NSMakeRect(11, 34, 200, 14));
    _cpuPlaceholder.stringValue = @"正在读取进程数据…";
    _cpuClusters = MPAdd(_cpuDrawer, MPMakeLabel(MPMono(9.5, NSFontWeightMedium), MPWhite(0.68), NSTextAlignmentLeft),
                         NSMakeRect(11, 135, MP_INNER - 22, 13));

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
    link.textLabel = ll;
    [link refreshStyle];
    CGFloat lw = 19 + ll.textWidth + 2 + 2 * MP_LABEL_INSET + 6;
    ll.frame = NSMakeRect(19, 1.5, lw - 25, 14);
    link.frame = NSMakeRect(MP_INNER - 8 - lw, 134, lw, 17);
    [_cpuDrawer addSubview:link];
    _activityLink = link;
    _cpuGroupChip = [self groupChipInDrawer:_cpuDrawer];
    _cpuGap = MPAdd(_cpuDrawer, MPMakeLabel(MPMono(9.5, NSFontWeightMedium), MPRGB(0.98, 0.72, 0.22, 1), NSTextAlignmentLeft), NSZeroRect);
    [_content addSubview:_cpuDrawer];
    [self renderProcRows];
}

- (void)ensureMemDrawer {
    if (_memDrawer) return;
    _memDrawer = [self drawerWithBorder:MPRGB(0.56, 0.39, 0.99, 0.32) fillAlpha:0.24];
    MPLabel *t = MPAdd(_memDrawer, MPMakeLabel(MPFont(11, NSFontWeightSemibold), MPWhite(0.85), NSTextAlignmentLeft),
                       NSMakeRect(11, 10, 180, 15));
    t.stringValue = @"内存分布与物理占用 Top 5";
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

    [self buildProcRows:_memRows inCard:_memDrawer startY:78 valueWidth:56 valueColor:MPRGB(0.72, 0.65, 1.0, 1) memory:YES];
    _memPlaceholder = MPAdd(_memDrawer, MPMakeLabel(MPFont(10.5, NSFontWeightRegular), MPWhite(0.55), NSTextAlignmentLeft),
                            NSMakeRect(11, 79, 200, 14));
    _memPlaceholder.stringValue = @"正在读取进程数据…";
    _memGroupChip = [self groupChipInDrawer:_memDrawer];
    _memPaging = MPAdd(_memDrawer, MPMakeLabel(MPFont(9.5, NSFontWeightRegular), MPWhite(0.55), NSTextAlignmentRight), NSZeroRect);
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
        [self chipWithTitle:@"高对比度" action:^{ st.glassTheme = MPGlassThemeHighContrast; refresh(); }],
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
    for (MPGlassCard *chip in _chipsTheme)
        chip.toolTip = @"系统开启「减少透明度」时自动使用高对比度，关闭后恢复这里的选择";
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

    /* v2.1: AI quota card toggle + per-pool visibility chips. */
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
    _aiSwitch.toolTip = @"开启后会读取本机登录信息并向已配置的服务查询额度。展示项只控制显示。";
    [_setDrawer addSubview:_aiSwitch];

    NSArray<NSString *> *poolTitles = @[ @"Claude", @"Codex", @"Gemini", @"AGY 3P" ];
    NSMutableArray<MPGlassCard *> *poolChips = [NSMutableArray arrayWithCapacity:MP_AI_POOLS];
    for (int i = 0; i < MP_AI_POOLS; i++) {
        const NSUInteger bit = (1u << i);
        MPGlassCard *chip = [self chipWithTitle:poolTitles[(NSUInteger)i] action:^{
            if (!st.showAIQuota) {
                st.aiQuotaPoolMask = bit;
                st.showAIQuota = YES;
            } else {
                st.aiQuotaPoolMask = st.aiQuotaPoolMask ^ bit;
            }
            refresh();
        }];
        chip.toolTip = @"点击可开启额度查询。单项开关仅控制显示，关闭「显示 AI 额度」可停止自动查询。";
        [poolChips addObject:chip];
    }
    _chipsAIPools = poolChips;
    [self addSettingRow:@"AI 展示项" chips:_chipsAIPools y:212];

    /* v3.2: VPS traffic card toggle. */
    MPLabel *vt = MPAdd(_setDrawer, MPMakeLabel(MPFont(10.5, NSFontWeightMedium), MPWhite(0.75), NSTextAlignmentLeft),
                        NSMakeRect(11, 242, 120, 14));
    vt.stringValue = @"显示 VPS 流量";
    vt.frame = NSMakeRect(11, 242, MAX(120.0, vt.textWidth + 2 * MP_LABEL_INSET + 2), 14);
    _vpsSwitch = [[NSSwitch alloc] initWithFrame:NSZeroRect];
    _vpsSwitch.controlSize = NSControlSizeMini;
    [_vpsSwitch sizeToFit];
    NSSize vsw = _vpsSwitch.frame.size;
    _vpsSwitch.frame = NSMakeRect(MP_INNER - 11 - vsw.width, 239 + (20 - vsw.height) / 2.0, vsw.width, vsw.height);
    _vpsSwitch.target = self;
    _vpsSwitch.action = @selector(vpsSwitchChanged:);
    _vpsSwitch.toolTip = @"开启后按本机配置查询 VPS 流量，可能连接远程节点。";
    [_setDrawer addSubview:_vpsSwitch];

    /* v4.1: system notification toggle. */
    MPLabel *nt = MPAdd(_setDrawer, MPMakeLabel(MPFont(10.5, NSFontWeightMedium), MPWhite(0.75), NSTextAlignmentLeft),
                        NSMakeRect(11, 270, 160, 14));
    nt.stringValue = @"系统告警通知";
    _alertSwitch = [[NSSwitch alloc] initWithFrame:NSZeroRect];
    _alertSwitch.controlSize = NSControlSizeMini;
    [_alertSwitch sizeToFit];
    NSSize nsw = _alertSwitch.frame.size;
    _alertSwitch.frame = NSMakeRect(MP_INNER - 11 - nsw.width, 267 + (20 - nsw.height) / 2.0, nsw.width, nsw.height);
    _alertSwitch.target = self;
    _alertSwitch.action = @selector(alertSwitchChanged:);
    _alertSwitch.toolTip = @"空间不足、持续换页、CPU 长时间满载等情况发送系统通知";
    [_setDrawer addSubview:_alertSwitch];
    _alertChip = [self chipWithTitle:@"" action:^{
        void (^resolve)(void) = MPSettings.resolveAlertAuthorization;
        if (resolve) resolve();
    }];
    _alertChip.frame = NSMakeRect(NSMinX(_alertSwitch.frame) - 8, 267, 0, 20);
    _alertChipState = -1;
    [_setDrawer addSubview:_alertChip];

    _apiStatusLabel = MPAdd(_setDrawer, MPMakeLabel(MPMono(9.5, NSFontWeightRegular), MPWhite(0.50), NSTextAlignmentLeft),
                            NSMakeRect(11, 296, MP_INNER - 22, 13));
    if (c_apiStatus[0]) _apiStatusLabel.stringValue = [NSString stringWithUTF8String:c_apiStatus] ?: @"";

    MPPassView *divider = [[MPPassView alloc] initWithFrame:NSMakeRect(11, 316, MP_INNER - 22, 1)];
    divider.wantsLayer = YES;
    divider.layer.backgroundColor = MPWhite(0.09).CGColor;
    [_setDrawer addSubview:divider];

    NSColor *btnFill = MPWhite(0.08);
    MPGlassCard *reset = [self textButton:@"重置位置" color:MPWhite(0.8) fill:btnFill bold:NO action:^{
        MPDashboardView *s = weakSelf;
        if (s.onResetPosition) s.onResetPosition();
    } label:NULL];
    reset.frame = NSMakeRect(11, 326, reset.frame.size.width, 24);
    [_setDrawer addSubview:reset];

    MPLabel *toggleLabel = nil;
    _btnToggleWidget = [self textButton:@"隐藏组件" color:MPWhite(0.8) fill:btnFill bold:NO action:^{
        MPDashboardView *s = weakSelf;
        if (s.onToggleDesktopWidget) s.onToggleDesktopWidget();
        [s applySettingsAnimated:YES];
    } label:&toggleLabel];
    _btnToggleWidgetLabel = toggleLabel;
    _btnToggleWidget.frame = NSMakeRect(NSMaxX(reset.frame) + 8, 326, _btnToggleWidget.frame.size.width, 24);
    [_setDrawer addSubview:_btnToggleWidget];

    MPGlassCard *quit = [self textButton:@"退出" color:MPRGB(1.0, 0.45, 0.50, 1) fill:MPRGB(1.0, 0.35, 0.42, 0.16) bold:YES action:^{
        MPDashboardView *s = weakSelf;
        if (s.onQuit) s.onQuit();
    } label:NULL];
    CGFloat qw = 52;
    quit.frame = NSMakeRect(MP_INNER - 11 - qw, 326, qw, 24);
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
    BOOL on = (sender.state == NSControlStateValueOn);
    if (on && (_settings.aiQuotaPoolMask & MP_AI_POOL_MASK_ALL) == 0) {
        _settings.aiQuotaPoolMask = MP_AI_POOL_MASK_ALL;
    }
    _settings.showAIQuota = on;
    sender.state = _settings.showAIQuota ? NSControlStateValueOn : NSControlStateValueOff;
    [self applySettingsAnimated:YES];
}

- (void)vpsSwitchChanged:(NSSwitch *)sender {
    _settings.showVpsTraffic = (sender.state == NSControlStateValueOn);
    sender.state = _settings.showVpsTraffic ? NSControlStateValueOn : NSControlStateValueOff;
    [self applySettingsAnimated:YES];
}

- (void)alertSwitchChanged:(NSSwitch *)sender {
    _settings.enableSystemAlerts = (sender.state == NSControlStateValueOn);
    sender.state = _settings.enableSystemAlerts ? NSControlStateValueOn : NSControlStateValueOff;
}

/* What macOS allows, next to what the switch wants. Only an open question or a
 * refusal can be clicked. */
- (void)applyAlertAuthorization {
    MPAlertAuthorization state = MPSettings.alertAuthorization;
    if (_alertChipState == (NSInteger)state) return;
    _alertChipState = state;
    NSString *title = @"当前不可用", *tip = @"只有从「应用程序」启动的 MacPulse 才能发送系统通知";
    NSColor *color = MPWhite(0.42);
    BOOL act = NO;
    switch (state) {
    case MPAlertAuthorizationNotDetermined:
        title = @"未授权 · 点此请求"; tip = @"macOS 还没有询问是否允许 MacPulse 发送通知，点按后会弹出系统授权窗口";
        color = MPRGB(1.0, 0.76, 0.35, 1); act = YES;
        break;
    case MPAlertAuthorizationRequesting:
        title = @"等待系统授权…"; tip = @"请在系统弹出的通知授权窗口中选择";
        color = MPWhite(0.60);
        break;
    case MPAlertAuthorizationAuthorized:
        title = @"已授权"; tip = @"macOS 已允许 MacPulse 发送通知";
        color = MPRGB(0.35, 0.85, 0.55, 1);
        break;
    case MPAlertAuthorizationDenied:
        title = @"已拒绝 · 去系统设置开启"; tip = @"macOS 不允许 MacPulse 发送通知，点按打开「系统设置 › 通知」";
        color = MPRGB(1.0, 0.55, 0.58, 1); act = YES;
        break;
    case MPAlertAuthorizationUnavailable:
        break;
    }
    CGFloat right = NSMaxX(_alertChip.frame);
    CGFloat w = ceil([title sizeWithAttributes:@{ NSFontAttributeName: MPFont(9.5, NSFontWeightSemibold) }].width) + 14;
    _alertChip.frame = NSMakeRect(right - w, NSMinY(_alertChip.frame), w, 20);
    _alertChip.textLabel.frame = NSMakeRect(0, 3, w, 13);
    _alertChip.textLabel.stringValue = title;
    _alertChip.textLabel.mpColor = color;
    _alertChip.fillColor = act ? MPWhite(0.08) : NSColor.clearColor;
    _alertChip.hoverFillColor = act ? MPWhite(0.14) : NSColor.clearColor;   /* it often changes under the pointer */
    _alertChip.interactive = act;
    _alertChip.alphaValue = 1.0;
    _alertChip.toolTip = tip;
    [_alertChip refreshStyle];
}

- (void)applySettingsChips {
    if (!_setDrawer) return;
    [self applyAlertAuthorization];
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
    NSUInteger poolMask = _settings.aiQuotaPoolMask & MP_AI_POOL_MASK_ALL;
    for (NSUInteger i = 0; i < _chipsAIPools.count; i++) {
        MPGlassCard *c = _chipsAIPools[i];
        MPChipSetSelected(c, _settings.showAIQuota && ((poolMask & (1u << i)) != 0));
        c.alphaValue = _settings.showAIQuota ? 1.0 : 0.48;
    }
    NSControlStateValue vv = _settings.showVpsTraffic ? NSControlStateValueOn : NSControlStateValueOff;
    if (_vpsSwitch.state != vv) _vpsSwitch.state = vv;
    NSControlStateValue nv = _settings.enableSystemAlerts ? NSControlStateValueOn : NSControlStateValueOff;
    if (_alertSwitch.state != nv) _alertSwitch.state = nv;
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
        memset(&_board, 0, sizeof _board);
        [self clearPick];
    }
    [self applySectionChrome];
    [self relayout];
    /* The login item is a file that System Settings or the service script may have changed. */
    if (section == MPExpandSectionSettings) [self applySettingsChips];
    if (_lastEngine) [self updateWithEngine:_lastEngine animated:NO];
    [self renderProcRows];
    if (_onExpandedSectionChange) _onExpandedSectionChange(section);
}

- (void)applySectionChrome {
    BOOL cpuSel = _expandedSection == MPExpandSectionCPU;
    BOOL memSel = _expandedSection == MPExpandSectionMemory;
    BOOL codexSel = _expandedSection == MPExpandSectionCodex;
    if (_fullBuilt) {
        _cpuCard.selected = cpuSel;
        _memCard.selected = memSel;
        _cpuChevron.image = MPSymbol(cpuSel ? @"chevron.up" : @"chevron.down", 9, NSFontWeightBold);
        _memChevron.image = MPSymbol(memSel ? @"chevron.up" : @"chevron.down", 9, NSFontWeightBold);
    }
    if (_codexRowCard) {
        _codexRowCard.selected = codexSel;
        _codexChevron.image = MPSymbol(codexSel ? @"chevron.up" : @"chevron.down", 8.5, NSFontWeightBold);
    }
    if (_cCodexHit) _cCodexHit.selected = codexSel;
    _btnGear.active = (_expandedSection == MPExpandSectionSettings);
}

/* Hardware values come from the worker snapshot. No registry or process
 * calls run in AppKit layout, and unavailable samples never look like zero. */
- (void)ensureHardwareCard {
    if (_hardwareCard) return;
    _hardwareCard = [self themedCardWithRadius:12];
    NSFont *font = MPMono(10.5, NSFontWeightMedium);
    CGFloat w = MP_INNER / 2.0 - 13;
    _gpuUsage = MPAdd(_hardwareCard, MPMakeLabel(font, MPRGB(0.63, 0.80, 1.0, 1), NSTextAlignmentLeft),
                      NSMakeRect(10, 8, w, 16));
    _topFootprint = MPAdd(_hardwareCard, MPMakeLabel(font, MPWhite(0.76), NSTextAlignmentRight),
                          NSMakeRect(MP_INNER-10-w, 8, w, 16));
    _nvmeRead = MPAdd(_hardwareCard, MPMakeLabel(font, MPWhite(0.88), NSTextAlignmentLeft),
                      NSMakeRect(10, 28, w, 16));
    _nvmeWrite = MPAdd(_hardwareCard, MPMakeLabel(font, MPWhite(0.88), NSTextAlignmentRight),
                       NSMakeRect(MP_INNER-10-w, 28, w, 16));
    _hardwareCard.toolTip = @"GPU 利用率与已分配内存、单进程最大物理占用、NVMe 每秒读写量。横线表示尚无有效样本。";
    [_content addSubview:_hardwareCard];
    [self applyThemeToCards];
}

- (void)renderHardware:(const mp_hardware_t *)hw {
    char buf[MP_CSTR], a[48];
    if (hw->gpu_available && isfinite(hw->gpu_util_pct) && hw->gpu_util_pct >= 0 && hw->gpu_util_pct <= 100) {
        mp_fmt_mem_gb(hw->gpu_alloc_bytes, false, a, sizeof a);
        snprintf(buf, sizeof buf, "GPU %.0f%% · %s", hw->gpu_util_pct, a);
    } else strlcpy(buf, "GPU —", sizeof buf);
    MPSetText(_gpuUsage, c_gpuUsage, buf);
    if (hw->footprint_available) {
        mp_fmt_mem_gb(hw->top_proc_phys_footprint, false, a, sizeof a);
        snprintf(buf, sizeof buf, "单进程最高 %s", a);
    } else strlcpy(buf, "单进程最高 —", sizeof buf);
    MPSetText(_topFootprint, c_topFootprint, buf);
    if (hw->nvme_available) {
        mp_fmt_speed(hw->nvme_read_bps, a, sizeof a);
        snprintf(buf, sizeof buf, "NVMe 读 %s", a);
        MPSetText(_nvmeRead, c_nvmeRead, buf);
        mp_fmt_speed(hw->nvme_write_bps, a, sizeof a);
        snprintf(buf, sizeof buf, "NVMe 写 %s", a);
        MPSetText(_nvmeWrite, c_nvmeWrite, buf);
    } else {
        MPSetText(_nvmeRead, c_nvmeRead, "NVMe 读 —");
        MPSetText(_nvmeWrite, c_nvmeWrite, "NVMe 写 —");
    }
}

static BOOL MPAIPoolUnconfiguredError(const char *err) {
    if (!err || !err[0]) return NO;
    return strcmp(err, "未登录Claude") == 0 ||
           strcmp(err, "未登录Codex") == 0 ||
           strcmp(err, "未安装Codex") == 0 ||
           strcmp(err, "未安装agy") == 0;
}

- (int)computeAIVisibleMask {
    int userMask = (int)(_settings.aiQuotaPoolMask & MP_AI_POOL_MASK_ALL);
    if (userMask == 0) return 0;
    /* Before any quota snapshot arrives, hide unconfigured rows only once known. */
    if (!_hasAIQuota) return (_hasCodexAccounts && _codexAccounts.count > 0) ? ((1 << 1) & userMask) : 0;
    const mp_provider_quota_t *prov[MP_AI_POOLS] = { &_aiQuota.claude, &_aiQuota.codex, &_aiQuota.agy_gemini, &_aiQuota.agy_3p };
    int mask = 0;
    for (int i = 0; i < MP_AI_POOLS; i++) {
        if (!(userMask & (1 << i))) continue;
        const mp_provider_quota_t *p = prov[i];
        BOOL codexHasAccts = (i == 1 && _hasCodexAccounts && _codexAccounts.count > 0);
        if (codexHasAccts || p->available || p->loading) {
            mask |= (1 << i);
        } else if (p->error_msg[0] && !MPAIPoolUnconfiguredError(p->error_msg)) {
            /* Configured provider with transient error (429/timeout/token expired): keep visible. */
            mask |= (1 << i);
        }
    }
    return mask;
}

- (BOOL)shouldShowAICard {
    return _settings.showAIQuota && [self computeAIVisibleMask] != 0;
}

- (BOOL)shouldShowVpsCard {
    if (!_settings.showVpsTraffic || !_hasVpsQuota) return NO;
    return _vpsQuota.node_count > 0 || _vpsQuota.refreshing || _vpsQuota.error_msg[0] != '\0';
}

- (void)relayout {
    BOOL compact = [self isCompact];
    CGFloat y = MP_PAD_Y;
    if (_headerDirty) [self layoutHeader];
    _header.frame = NSMakeRect(MP_PAD_X, y, MP_INNER, MP_HEADER_H);
    y += MP_HEADER_H;
    if (_noticeShown) {
        _noticeCard.frame = NSMakeRect(MP_PAD_X, y + 6, MP_INNER, MP_NOTICE_H);
        y += 6 + MP_NOTICE_H;
    }
    [self ensureHardwareCard];

    int aiMask = _settings.showAIQuota ? [self computeAIVisibleMask] : 0;
    int aiCount = 0;
    for (int i = 0; i < MP_AI_POOLS; i++) if (aiMask & (1 << i)) aiCount++;
    _aiVisibleMask = aiMask;
    _aiVisibleCount = aiCount;
    BOOL showAI = aiCount > 0;
    BOOL showVps = [self shouldShowVpsCard];
    if ((!showAI || !(aiMask & (1 << 1))) && _expandedSection == MPExpandSectionCodex) {
        _expandedSection = MPExpandSectionNone;
        [self applySectionChrome];
    }

    if (compact) {
        [self ensureCompactBody];
        _cCpuPill.hidden = _cMemPill.hidden = _cStrip.hidden = NO;
        _cCpuPill.frame = NSMakeRect(MP_PAD_X, y + MP_GAP, MP_CARD_W, MP_PILL_H);
        _cMemPill.frame = NSMakeRect(MP_PAD_X + MP_CARD_W + MP_GAP, y + MP_GAP, MP_CARD_W, MP_PILL_H);
        y += MP_GAP + MP_PILL_H;
        _cStrip.frame = NSMakeRect(MP_PAD_X, y + 8, MP_INNER, MP_STRIP_H);
        y += 8 + MP_STRIP_H;
        [self layoutCompactNet];
        _hardwareCard.frame = NSMakeRect(MP_PAD_X, y + 8, MP_INNER, MP_HARDWARE_H);
        y += 8 + MP_HARDWARE_H;
        if (showAI) {
            [self ensureCompactAIStrip];
            _cAIStrip.hidden = NO;
            CGFloat stripH = [self layoutCompactAIStripForMask:aiMask];
            _cAIStrip.frame = NSMakeRect(MP_PAD_X, y + 8, MP_INNER, stripH);
            y += 8 + stripH;
            if (_expandedSection == MPExpandSectionCodex) {
                [self ensureCodexDrawer];
                _codexDrawer.hidden = NO;
                CGFloat cdh = [self layoutCodexDrawer];
                _codexDrawer.frame = NSMakeRect(MP_PAD_X, y + 8, MP_INNER, cdh);
                y += 8 + cdh;
            } else {
                _codexDrawer.hidden = YES;
            }
        } else {
            _cAIStrip.hidden = YES;
            _codexDrawer.hidden = YES;
        }
        if (showVps) {
            [self ensureCompactVpsStrip];
            _cVpsStrip.hidden = NO;
            _cVpsStrip.frame = NSMakeRect(MP_PAD_X, y + 8, MP_INNER, MP_STRIP_H);
            y += 8 + MP_STRIP_H;
        } else {
            _cVpsStrip.hidden = YES;
        }
        _aiCard.hidden = YES;
        _vpsCard.hidden = YES;
        if (_fullBuilt) _cpuCard.hidden = _memCard.hidden = _storageCard.hidden = _netCard.hidden = _sysCard.hidden = YES;
        _cpuDrawer.hidden = YES;
        _memDrawer.hidden = YES;
    } else {
        [self ensureFullBody];
        if (_compactBuilt) _cCpuPill.hidden = _cMemPill.hidden = _cStrip.hidden = YES;
        _cAIStrip.hidden = YES;
        _cVpsStrip.hidden = YES;
        _cpuCard.hidden = _memCard.hidden = _storageCard.hidden = _netCard.hidden = _sysCard.hidden = NO;
        _cpuCard.frame = NSMakeRect(MP_PAD_X, y + MP_GAP, MP_CARD_W, MP_RING_CARD_H);
        _memCard.frame = NSMakeRect(MP_PAD_X + MP_CARD_W + MP_GAP, y + MP_GAP, MP_CARD_W, MP_RING_CARD_H);
        y += MP_GAP + MP_RING_CARD_H;

        if (_expandedSection == MPExpandSectionCPU) {
            [self ensureCpuDrawer];
            _cpuDrawer.hidden = NO;
            /* A chip with one kind of core has nothing to compare. */
            _cpuClusters.hidden = !_clustersShown;
            CGFloat dh = [self layoutProcDrawer:_cpuDrawer base:MP_CPU_DRAWER_H + (_clustersShown ? MP_CLUSTER_H : 0)
                                           chip:_cpuGroupChip];
            _activityLink.frame = NSMakeRect(NSMinX(_activityLink.frame), dh - 25, NSWidth(_activityLink.frame), 17);
            CGFloat gx = NSMaxX(_cpuGroupChip.frame) + 6;
            _cpuGap.frame = NSMakeRect(gx, dh - 23, MAX(0, NSMinX(_activityLink.frame) - gx - 4), 13);
            _cpuDrawer.frame = NSMakeRect(MP_PAD_X, y + MP_GAP, MP_INNER, dh);
            y += MP_GAP + dh;
        } else {
            _cpuDrawer.hidden = YES;
        }
        if (_expandedSection == MPExpandSectionMemory) {
            [self ensureMemDrawer];
            _memDrawer.hidden = NO;
            CGFloat dh = [self layoutProcDrawer:_memDrawer base:MP_MEM_DRAWER_H chip:_memGroupChip];
            CGFloat px = NSMaxX(_memGroupChip.frame) + 6;
            _memPaging.frame = NSMakeRect(px, dh - 23, MP_INNER - 11 - px, 13);
            _memDrawer.frame = NSMakeRect(MP_PAD_X, y + MP_GAP, MP_INNER, dh);
            y += MP_GAP + dh;
        } else {
            _memDrawer.hidden = YES;
        }

        _hardwareCard.frame = NSMakeRect(MP_PAD_X, y + MP_GAP, MP_INNER, MP_HARDWARE_H);
        y += MP_GAP + MP_HARDWARE_H;
        CGFloat sh = [self storageHeight];
        _storageCard.frame = NSMakeRect(MP_PAD_X, y + MP_GAP, MP_INNER, sh);
        [self layoutStorage];
        y += MP_GAP + sh;

        if (showAI) {
            [self ensureAICard];
            _aiCard.hidden = NO;
            CGFloat aiHeight = MP_AI_CARD_H(aiCount);
            _aiCard.frame = NSMakeRect(MP_PAD_X, y + MP_GAP, MP_INNER, aiHeight);
            [self layoutAIRowsForMask:aiMask];
            y += MP_GAP + aiHeight;
            if (_expandedSection == MPExpandSectionCodex) {
                [self ensureCodexDrawer];
                _codexDrawer.hidden = NO;
                CGFloat cdh = [self layoutCodexDrawer];
                _codexDrawer.frame = NSMakeRect(MP_PAD_X, y + MP_GAP, MP_INNER, cdh);
                y += MP_GAP + cdh;
            } else {
                _codexDrawer.hidden = YES;
            }
        } else {
            _aiCard.hidden = YES;
            _codexDrawer.hidden = YES;
        }

        if (showVps) {
            [self ensureVpsCard];
            _vpsCard.hidden = NO;
            CGFloat vh = [self vpsCardHeight];
            _vpsCard.frame = NSMakeRect(MP_PAD_X, y + MP_GAP, MP_INNER, vh);
            [self layoutVpsRows];
            y += MP_GAP + vh;
        } else {
            _vpsCard.hidden = YES;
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
    if (showAI && _hasAIQuota) [self renderAIQuota];
    if (showAI && _hasCodexAccounts) [self renderCodexAccounts];
    if (showVps && _hasVpsQuota) [self renderVpsQuotaAnimated:NO];

    y += MP_PAD_Y;
    /* The document retains its natural height. Only the host viewport is
       capped. Newly built cards can appear after a display transition. */
    _content.frame = NSMakeRect(0, 0, MPDashboardWidgetWidth, ceil(y));
    [self refreshDrawingScale];
    [self updateViewport];
}

- (NSSize)intrinsicContentSize {
    return NSMakeSize(MPDashboardWidgetWidth, _idealHeight > 0 ? _idealHeight : NSViewNoIntrinsicMetric);
}

#pragma mark - Settings

- (void)applyThemeToCards {
    mp_palette_t p = MPPalette(self.effectiveTheme);
    NSColor *fill = MPWhite(p.cardFill), *hover = MPWhite(p.cardHover), *border = MPWhite(p.cardBorder);
    for (MPGlassCard *c in _themedCards) {
        c.fillColor = fill;
        c.hoverFillColor = c.interactive ? hover : fill;
        c.borderColor = border;
        [c refreshStyle];
    }
}

- (void)applySettingsAnimated:(BOOL)animated {
    MPGlassTheme theme = self.effectiveTheme;
    BOOL solid = theme == MPGlassThemeHighContrast;
    _reduceMotion = MPDashboardView.reduceMotion();
    animated = animated && !_reduceMotion;
    gHighContrast = solid;
    mp_palette_t p = MPPalette(theme);
    if (_effect.material != p.material) _effect.material = p.material;
    /* A hidden blur costs the window server nothing. */
    _effect.hidden = solid;
    _effect.state = solid ? NSVisualEffectStateInactive : NSVisualEffectStateActive;
    [CATransaction begin];
    [CATransaction setDisableActions:!animated];
    _tint.colors = @[ (__bridge id)MPRGB(p.tintTop[0], p.tintTop[1], p.tintTop[2], p.tintTop[3]).CGColor,
                      (__bridge id)MPRGB(p.tintBottom[0], p.tintBottom[1], p.tintBottom[2], p.tintBottom[3]).CGColor ];
    _rim.colors = @[ (__bridge id)MPWhite(p.outerTop).CGColor, (__bridge id)MPWhite(p.outerBottom).CGColor ];
    _aura.hidden = solid;
    [CATransaction commit];
    [self applyThemeToCards];
    MPRefreshColors(_content);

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
            memset(&_board, 0, sizeof _board);
            [self clearPick];
            if (_onExpandedSectionChange) _onExpandedSectionChange(MPExpandSectionNone);
        }
    } else {
        BOOL vis = _settings.widgetVisible;
        [_btnPrimary setSymbolName:vis ? @"macwindow.badge.plus" : @"macwindow"
                           tooltip:vis ? @"隐藏桌面小组件" : @"显示桌面小组件"];
        _btnPrimary.active = vis;
    }
    if ((!_settings.showAIQuota || !(_settings.aiQuotaPoolMask & (1u << 1))) &&
        _expandedSection == MPExpandSectionCodex) {
        _expandedSection = MPExpandSectionNone;
        if (_onExpandedSectionChange) _onExpandedSectionChange(MPExpandSectionNone);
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

/* Returns YES when the notice appeared or went away. */
- (BOOL)renderNotice:(const mp_engine_t *)e health:(const mp_health_t *)health {
    BOOL show = ((health->crit_mask | health->warn_mask) & MP_ISSUE_PREBOOT) != 0;
    if (show) {
        if (!_noticeCard) {
            __weak __typeof__(self) weakSelf = self;
            _noticeCard = [[MPGlassCard alloc] initWithRadius:10];
            _noticeCard.interactive = YES;
            _noticeCard.fillColor = MPRGB(0.98, 0.72, 0.22, 0.12);
            _noticeCard.hoverFillColor = MPRGB(0.98, 0.72, 0.22, 0.20);
            _noticeCard.borderColor = MPRGB(0.98, 0.72, 0.22, 0.40);
            _noticeCard.toolTip = @"系统更新的准备文件放在 Preboot 卷。安装更新并重启后由系统自动释放，请不要手动删除。\n点击打开「软件更新」。";
            [_noticeCard refreshStyle];
            _noticeCard.onClick = ^{
                MPDashboardView *s = weakSelf;
                if (s.onOpenSoftwareUpdate) s.onOpenSoftwareUpdate();
            };
            MPLabel *go = MPAdd(_noticeCard, MPMakeLabel(MPFont(10, NSFontWeightSemibold), MPRGB(1.0, 0.82, 0.42, 1), NSTextAlignmentRight),
                                NSMakeRect(MP_INNER - 78, 6, 70, 14));
            go.stringValue = @"软件更新 ›";
            _noticeLabel = MPAdd(_noticeCard, MPMakeLabel(MPFont(10, NSFontWeightMedium), MPWhite(0.88), NSTextAlignmentLeft),
                                 NSMakeRect(8, 6, MP_INNER - 90, 14));
            [_content addSubview:_noticeCard];
        }
        /* The header already carries the size when nothing else is wrong. */
        char size[48], text[MP_CSTR];
        mp_fmt_disk_bytes((int64_t)e->apfs.preboot_bytes, size, sizeof size);
        if (health->primary == MP_ISSUE_PREBOOT) strlcpy(text, "安装更新并重启后会自动释放", sizeof text);
        else snprintf(text, sizeof text, "Preboot 占 %s（疑似待装系统更新）", size);
        MPSetText(_noticeLabel, c_notice, text);
    }
    _noticeCard.hidden = !show;
    if (show == _noticeShown) return NO;
    _noticeShown = show;
    return YES;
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
    animated = animated && !_reduceMotion;
    char buf[MP_CSTR], a[48], b[48];
    [self renderHardware:&e->hardware];

    /* AI quota relative texts ("X分钟前", "2天11小时后重置") advance once per minute. */
    int64_t nowMin = (int64_t)time(NULL) / 60;
    if (_hasAIQuota && _settings.showAIQuota && nowMin != _aiMinute) {
        [self renderAIQuota];
        if (_hasCodexAccounts && _codexDrawer && !_codexDrawer.hidden) [self renderCodexAccounts];
    }
    if (_hasVpsQuota && _settings.showVpsTraffic && nowMin != _vpsMinute) [self renderVpsQuotaAnimated:NO];

    /* ---- header ---- */
    mp_health_t health;
    mp_compute_health(e, &health);
    [self applyHealthLevel:health.level];
    mp_fmt_health_title(&health, buf, sizeof buf);
    if (MPSetText(_title, c_title, buf)) _headerDirty = YES;
    MPSetText(_subtitle, c_subtitle, health.detail);
    if (_headerDirty) [self layoutHeader];
    char tip[sizeof c_healthTip];
    mp_fmt_health_issues(e, &health, tip, sizeof tip);
    if (strcmp(tip, c_healthTip)) {
        strlcpy(c_healthTip, tip, sizeof c_healthTip);
        _header.toolTip = tip[0] ? [NSString stringWithUTF8String:tip] : nil;
    }
    BOOL layoutNotice = [self renderNotice:e health:&health];
    BOOL clusters = e->clusters.cluster_count >= 2;
    layoutNotice |= clusters != _clustersShown;
    _clustersShown = clusters;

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
        if (!_compactBuilt || layoutNotice) [self relayout];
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

    BOOL needLayout = !_fullBuilt || layoutNotice;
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
        BOOL fit = MPSetText(_cpuDrawerLoad, c_cpuDrawerLoad, buf);
        /* The ring counts all cores as 100 %, the list counts one. */
        snprintf(buf, sizeof buf, "单核 100%% · 满载 %u%%", MAX(1u, (unsigned)e->cpu.core_count) * 100);
        if (MPSetText(_cpuScale, c_cpuScale, buf) || fit) {
            CGFloat room = MP_INNER - 11 - _cpuDrawerLoad.textWidth - 6 - _cpuScaleX;
            _cpuScale.frame = NSMakeRect(_cpuScaleX, 11.5, MAX(0, MIN(room, _cpuScale.textWidth + 2 * MP_LABEL_INSET + 2)), 12);
        }
        if (clusters) {
            mp_fmt_clusters(&e->clusters, buf, sizeof buf);
            MPSetText(_cpuClusters, c_cpuClusters, buf);
        }
    } else if (_expandedSection == MPExpandSectionMemory && _memDrawer) {
        if (e->mem.swap_thrashing) {
            snprintf(buf, sizeof buf, "换页抖动 · 换入 %ld 页/秒", lroundf(e->mem.swapin_pages_per_sec));
            _memPaging.mpColor = MPHealthColor(MP_HEALTH_CRITICAL);
        } else {
            if (e->mem.swap_stale_info) strlcpy(buf, "Swap 历史峰值残留，当前无压力", sizeof buf);
            else snprintf(buf, sizeof buf, "换入 %ld · 换出 %ld 页/秒", lroundf(e->mem.swapin_pages_per_sec),
                          lroundf(e->mem.swapout_pages_per_sec));
            _memPaging.mpColor = MPWhite(0.55);
        }
        MPSetText(_memPaging, c_memPaging, buf);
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
    if (needLayout || _volumesVersion == 0 || _volumesVersion != e->volumes_version) {
        _volumesVersion = e->volumes_version;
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

#pragma mark - AI quota

static const char *const MPAIPoolName[MP_AI_POOLS] = {"Claude", "Codex", "AGY Gemini", "AGY Claude / GPT"};

static NSColor *MPAIAccent(int i) {
    switch (i) {
        case 0: return MPRGB(0.88, 0.48, 0.37, 1);
        case 1: return MPRGB(0.06, 0.73, 0.51, 1);
        case 2: return MPRGB(0.36, 0.65, 1.00, 1);
        default:return MPRGB(0.70, 0.52, 0.99, 1);
    }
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
            *start = MPAIAccent(provider);
            if (provider == 0) *end = MPRGB(0.96, 0.62, 0.04, 1);
            else if (provider == 3) *end = MPRGB(0.91, 0.55, 0.86, 1);
            else *end = MPRGB(0.22, 0.78, 0.97, 1);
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

static const char *MPAISourceLabel(const char *src) {
    if (!src || !src[0]) return "缓存";
    if (strcmp(src, "oauth") == 0) return "OAuth 直连";
    if (strcmp(src, "claude_cli") == 0) return "Claude CLI";
    if (strcmp(src, "desktop") == 0) return "Claude 桌面端";
    if (strcmp(src, "abtop") == 0) return "abtop 缓存";
    if (strcmp(src, "codex_http") == 0) return "HTTP 直连";
    if (strcmp(src, "codex") == 0) return "Codex CLI";
    if (strcmp(src, "agy") == 0) return "AGY CLI";
    return src;
}

static void MPAIFmtAge(int64_t updatedAt, int64_t now, char *out, size_t len) {
    if (updatedAt <= 0) { out[0] = '\0'; return; }
    int64_t age = now - updatedAt;
    if (age < 60) strlcpy(out, "刚刚", len);
    else if (age < 3600) snprintf(out, len, "%d分钟前", (int)(age / 60));
    else if (age < 86400) snprintf(out, len, "%d小时前", (int)(age / 3600));
    else snprintf(out, len, "%d天前", (int)(age / 86400));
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
    if (i == 1) {
        __weak __typeof__(self) weakSelf = self;
        MPGlassCard *card = [[MPGlassCard alloc] initWithRadius:7];
        card.frame = NSMakeRect(11, 0, rowW, MP_AI_ROW_H);
        card.interactive = YES;
        card.fillColor = [NSColor clearColor];
        card.hoverFillColor = MPWhite(0.05);
        card.selectedFillColor = MPRGB(0.06, 0.73, 0.51, 0.10);
        card.borderColor = [NSColor clearColor];
        card.selectedBorderColor = MPRGB(0.06, 0.73, 0.51, 0.42);
        card.borderWidth = 0;
        card.selectedBorderWidth = 0.8;
        card.toolTip = @"点击展开 GPT / Codex OAuth 切号面板（直连 OpenAI，不走反代）";
        [card refreshStyle];
        card.onClick = ^{
            MPDashboardView *s = weakSelf; if (!s) return;
            [s setSection:(s->_expandedSection == MPExpandSectionCodex) ? MPExpandSectionNone : MPExpandSectionCodex];
        };
        _codexRowCard = card;
        r->host = card;
    } else {
        r->host = [[MPPassView alloc] initWithFrame:NSMakeRect(11, 0, rowW, MP_AI_ROW_H)];
    }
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
    NSColor *pillText = [accent blendedColorWithFraction:0.42 ofColor:NSColor.whiteColor];
    r->pill = MPMakeLabel(MPFont(9, NSFontWeightSemibold), pillText, NSTextAlignmentCenter);
    r->pill.hidden = YES;
    [r->host.layer addSublayer:r->pill];

    if (i == 1) {
        _codexAcctHint = MPMakeLabel(MPFont(9.5, NSFontWeightMedium), MPWhite(0.56), NSTextAlignmentLeft);
        _codexAcctHint.truncationMode = kCATruncationMiddle;
        _codexAcctHint.hidden = YES;
        [r->host.layer addSublayer:_codexAcctHint];
        _codexChevron = MPMakeIcon(@"chevron.down", 8.5, NSFontWeightBold, MPRGB(0.06, 0.73, 0.51, 0.80));
        _codexChevron.frame = NSMakeRect(0, 3, 11, 11);
        [r->host addSubview:_codexChevron];
        c_codexAcctHint[0] = '\x01';
    }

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

    for (int i = 0; i < MP_AI_POOLS; ++i) {
        [self buildAIRow:i title:@(MPAIPoolName[i])];
        CGFloat y = 11 + 16 + 9 + i * (MP_AI_ROW_H + MP_GAP);
        _aiRows[i].host.frame = NSMakeRect(11, y, MP_INNER - 22, MP_AI_ROW_H);
        c_aiPill[i][0] = c_aiValue[i][0] = c_aiSub[i][0] = c_aiReset[i][0] = '\x01';
    }

    [_content addSubview:_aiCard];
    [self applyThemeToCards];
    [self applySectionChrome];
    c_aiFresh[0] = '\x01';
    c_aiTip[0] = '\x01';
    _aiMinute = -1;
    [self renderAIQuota];
    if (_hasCodexAccounts) [self renderCodexAccounts];
    else [self layoutCodexRowHeader];
}

- (void)layoutAIRowsForMask:(int)mask {
    if (!_aiCard) return;
    CGFloat y = 11.0 + 16.0 + 9.0;
    for (int i = 0; i < MP_AI_POOLS; i++) {
        BOOL show = (mask & (1 << i)) != 0;
        _aiRows[i].host.hidden = !show;
        if (show) {
            _aiRows[i].host.frame = NSMakeRect(11, y, MP_INNER - 22, MP_AI_ROW_H);
            y += MP_AI_ROW_H + MP_GAP;
        }
    }
}

- (CGFloat)layoutCompactAIStripForMask:(int)mask {
    const CGFloat half = MP_INNER / 2.0;
    int slot = 0;
    BOOL codexVisible = NO;
    for (int i = 0; i < MP_AI_POOLS; i++) {
        BOOL show = (mask & (1 << i)) != 0;
        _cAIDot[i].hidden = !show;
        _cAILabel[i].hidden = !show;
        if (!show) continue;
        CGFloat x0 = (slot % 2 == 0) ? 10.0 : (half + 6.0);
        CGFloat y0 = 7.5 + (slot / 2) * 20.0;
        _cAIDot[i].frame = CGRectMake(x0, y0 + 4.5, 6, 6);
        _cAILabel[i].frame = NSMakeRect(x0 + 8, y0, half - 22, 15);
        if (i == 1) {
            codexVisible = YES;
            _cCodexHit.frame = NSMakeRect(x0 - 4, y0 - 3.5, half - 8, 22);
        }
        slot++;
    }
    _cCodexHit.hidden = !codexVisible;
    return slot > 2 ? MP_AI_STRIP_H : MP_STRIP_H;
}

- (void)ensureCompactAIStrip {
    if (_cAIStrip) return;
    __weak __typeof__(self) weakSelf = self;
    _cAIStrip = [self themedCardWithRadius:11];
    const CGFloat half = MP_INNER / 2.0;
    _cCodexHit = [[MPGlassCard alloc] initWithRadius:6];
    _cCodexHit.frame = NSMakeRect(half + 2, 4, half - 8, 22);
    _cCodexHit.interactive = YES;
    _cCodexHit.fillColor = [NSColor clearColor];
    _cCodexHit.hoverFillColor = MPWhite(0.06);
    _cCodexHit.selectedFillColor = MPRGB(0.06, 0.73, 0.51, 0.14);
    _cCodexHit.borderColor = [NSColor clearColor];
    _cCodexHit.selectedBorderColor = MPRGB(0.06, 0.73, 0.51, 0.42);
    _cCodexHit.borderWidth = 0;
    _cCodexHit.selectedBorderWidth = 0.7;
    _cCodexHit.toolTip = @"点击展开 GPT / Codex OAuth 切号面板";
    [_cCodexHit refreshStyle];
    _cCodexHit.onClick = ^{
        MPDashboardView *s = weakSelf; if (!s) return;
        [s setSection:(s->_expandedSection == MPExpandSectionCodex) ? MPExpandSectionNone : MPExpandSectionCodex];
    };
    [_cAIStrip addSubview:_cCodexHit];
    for (int i = 0; i < MP_AI_POOLS; i++) {
        CGFloat x0 = i % 2 == 0 ? 10 : half + 6;
        CGFloat y0 = 7.5 + (i / 2) * 20;
        CALayer *dot = [CALayer layer];
        dot.actions = MPNoActions();
        dot.frame = CGRectMake(x0, y0 + 4.5, 6, 6);
        dot.cornerRadius = 3;
        dot.backgroundColor = MPAIAccent(i).CGColor;
        [_cAIStrip.layer addSublayer:dot];
        _cAIDot[i] = dot;
        _cAILabel[i] = MPAdd(_cAIStrip, MPMakeLabel(MPMono(10.5, NSFontWeightMedium), MPWhite(0.88), NSTextAlignmentLeft),
                             NSMakeRect(x0 + 8, y0, half - 22, 15));
        c_cAI[i][0] = '\x01';
        _cAIBand[i] = -1;
    }
    [_content addSubview:_cAIStrip];
    [self applyThemeToCards];
    [self applySectionChrome];
    _aiMinute = -1;
    [self renderAIQuota];
}

- (void)updateAIQuota:(const mp_ai_quota_t *)quota animated:(BOOL)animated {
    if (!quota) return;
    _aiQuota = *quota;
    _hasAIQuota = YES;
    int newMask = _settings.showAIQuota ? [self computeAIVisibleMask] : 0;
    if (newMask != _aiVisibleMask) {
        [self relayout];
    }
    [self renderAIQuotaAnimated:animated];
}

- (void)renderAIQuota { [self renderAIQuotaAnimated:NO]; }

- (void)renderAIQuotaAnimated:(BOOL)animated {
    animated = animated && !_reduceMotion;
    if (!_hasAIQuota) return;
    const int64_t now = (int64_t)time(NULL);
    _aiMinute = now / 60;
    const mp_ai_quota_t *q = &_aiQuota;
    const mp_provider_quota_t *prov[MP_AI_POOLS] = { &q->claude, &q->codex, &q->agy_gemini, &q->agy_3p };
    char buf[MP_CSTR], pa[24], pb[24], wn[24];

    /* ---- compact strip ---- */
    if (_cAIStrip && !_cAIStrip.hidden) {
        static const char *names[MP_AI_POOLS] = { "Claude", "Codex", "AGY Gemini", "AGY 3P" };
        for (int i = 0; i < MP_AI_POOLS; i++) {
            const mp_provider_quota_t *p = prov[i];
            if (p->available) {
                int rem = (int)lroundf(100.0f - p->primary_used_pct);
                snprintf(buf, sizeof buf, "%s 剩 %d%%%s", names[i], rem, p->stale ? " 旧" : "");
            } else {
                snprintf(buf, sizeof buf, "%s %s", names[i], p->loading ? "读取中…" : "未获取");
            }
            MPSetText(_cAILabel[i], c_cAI[i], buf);
            int band = MPAIBand(p);
            if (band != _cAIBand[i]) {
                _cAIBand[i] = band;
                _cAILabel[i].mpColor = band == 0 ? MPWhite(0.88) : MPAIValueColor(band);
            }
        }
    }

    if (!_aiCard || _aiCard.hidden) return;

    /* ---- header freshness ---- */
    int available = 0, stale = 0;
    int64_t oldest = 0;
    int visMask = _aiVisibleMask >= 0 ? _aiVisibleMask : [self computeAIVisibleMask];
    for (int i = 0; i < MP_AI_POOLS; i++) {
        if (!(visMask & (1 << i))) continue;
        const mp_provider_quota_t *p = prov[i];
        if (!p->available) continue;
        available++;
        if (p->stale) stale++;
        if (p->updated_at > 0 && (!oldest || p->updated_at < oldest)) oldest = p->updated_at;
    }
    BOOL anyStale = !q->refreshing && stale > 0;
    if (q->refreshing) {
        strlcpy(buf, "刷新中…", sizeof buf);
    } else if (anyStale) {
        strlcpy(buf, stale < available ? "部分过期" : "缓存数据", sizeof buf);
    } else {
        MPAIFmtAge(oldest, now, buf, sizeof buf);
    }
    int freshStale = anyStale ? 1 : 0;
    if (freshStale != _aiFreshStale) {
        _aiFreshStale = freshStale;
        _aiFresh.mpColor = anyStale ? MPRGB(0.98, 0.72, 0.22, 0.88) : MPWhite(0.42);
    }
    if (MPSetText(_aiFresh, c_aiFresh, buf)) {
        CGFloat fw = _aiFresh.textWidth + 2 * MP_LABEL_INSET + 2;
        _aiFresh.frame = NSMakeRect(NSMinX(_aiRefreshBtn.frame) - 5 - fw, 12, fw, 13);
    }
    _aiRefreshBtn.active = q->refreshing;

    /* Dynamic hover tooltip on refresh button: shows exact source + freshness per provider. */
    {
        char tip[sizeof c_aiTip] = "立即刷新 AI 额度";
        size_t pos = strlen(tip);
        for (int i = 0; i < MP_AI_POOLS; i++) {
            if (!(visMask & (1 << i))) continue;
            const mp_provider_quota_t *p = prov[i];
            char age[32];
            MPAIFmtAge(p->updated_at, now, age, sizeof age);
            const char *status = p->available ? (age[0] ? age : "已读取") : "未获取";
            if ((!p->available || p->stale) && p->error_msg[0]) status = p->error_msg;
            int n = snprintf(tip + pos, sizeof tip - pos, "\n%s · %s · %s", MPAIPoolName[i],
                             MPAISourceLabel(p->source), status);
            if (n < 0 || (size_t)n >= sizeof tip - pos) break;
            pos += (size_t)n;
        }
        if (strcmp(tip, c_aiTip) != 0) {
            strlcpy(c_aiTip, tip, sizeof c_aiTip);
            _aiRefreshBtn.toolTip = [NSString stringWithUTF8String:c_aiTip] ?: @"立即刷新 AI 额度";
        }
    }

    /* ---- provider rows ---- */
    const CGFloat rowW = MP_INNER - 22;
    for (int i = 0; i < MP_AI_POOLS; i++) {
        const mp_provider_quota_t *p = prov[i];
        mp_ai_row_t *r = &_aiRows[i];

        /* Plan pill: measured, sits right after the measured name. */
        // AGY reports the pool name as its plan, already shown in the title.
        const char *plan = i < 2 ? p->plan_label : "";
        if (MPSetText(r->pill, c_aiPill[i], plan)) {
            BOOL show = plan[0] != '\0';
            r->pill.hidden = !show;
            r->pillBg.hidden = !show;
            if (show) {
                CGFloat pillX = ceil(8 + MP_LABEL_INSET + (r->name.textWidth) + 7);
                CGFloat pillW = MIN(ceil(r->pill.textWidth + 12), rowW - pillX - 80);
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
            if (i == 1) [self layoutCodexRowHeader];
        }
        if (i == 1) [self layoutCodexRowHeader];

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

        BOOL rowStale = p->available && p->stale;
        if (rowStale) {
            char ageBuf[32];
            MPAIFmtAge(p->updated_at, now, ageBuf, sizeof ageBuf);
            if (p->error_msg[0]) {
                if (ageBuf[0]) snprintf(buf, sizeof buf, "%s·%s", ageBuf, p->error_msg);
                else strlcpy(buf, p->error_msg, sizeof buf);
            } else if (ageBuf[0]) {
                snprintf(buf, sizeof buf, "%s·缓存", ageBuf);
            } else {
                strlcpy(buf, "缓存数据", sizeof buf);
            }
        } else if (p->available) {
            MPAIFmtReset(p->primary_resets_at, now, buf, sizeof buf);
        } else {
            buf[0] = '\0';
        }
        int rStale = rowStale ? 1 : 0;
        if (rStale != r->resetStale) {
            r->resetStale = rStale;
            r->reset.mpColor = rowStale ? MPRGB(0.98, 0.72, 0.22, 0.92) : MPWhite(0.46);
        }
        BOOL resetChanged = MPSetText(r->reset, c_aiReset[i], buf);

        if (subChanged || resetChanged) {
            /* Clamp reset width and give sub the exact remaining room so they never overlap. */
            CGFloat rw = r->reset.textWidth > 0 ? r->reset.textWidth + 2 * MP_LABEL_INSET + 2 : 0;
            CGFloat maxResetW = floor(rowW * 0.58);
            if (rw > maxResetW) rw = maxResetW;
            r->reset.frame = NSMakeRect(rowW - rw, 31, rw, 13);
            CGFloat maxSubW = MAX(0.0, rowW - rw - (rw > 0 ? 6.0 : 0.0));
            r->sub.frame = NSMakeRect(0, 31, maxSubW, 13);
        }
    }
}

#pragma mark - GPT / Codex OAuth switcher drawer

static void MPChipSetTitleLeft(MPGlassCard *chip, NSString *title) {
    if ([(NSString *)chip.textLabel.stringValue isEqualToString:title]) return;
    CGFloat w = ceil([title sizeWithAttributes:@{ NSFontAttributeName: MPFont(9.5, NSFontWeightSemibold) }].width) + 14;
    chip.frame = NSMakeRect(NSMinX(chip.frame), NSMinY(chip.frame), w, NSHeight(chip.frame));
    chip.textLabel.frame = NSMakeRect(0, 3, w, 13);
    chip.textLabel.stringValue = title;
}

static void MPCodexShortHandle(const char *email, char *out, size_t len) {
    if (!email || !email[0]) { out[0] = '\0'; return; }
    const char *at = strchr(email, '@');
    size_t n = at ? (size_t)(at - email) : strlen(email);
    if (n >= len) n = len - 1;
    memcpy(out, email, n);
    out[n] = '\0';
}

- (void)layoutCodexRowHeader {
    if (!_codexRowCard || !_codexChevron || !_codexAcctHint) return;
    const CGFloat rowW = MP_INNER - 22;
    mp_ai_row_t *r = &_aiRows[1];
    CGFloat leftX = (!r->pillBg.hidden) ? CGRectGetMaxX(r->pillBg.frame) + 6.0
                                        : ceil(8 + MP_LABEL_INSET + r->name.textWidth + 6.0);
    CGFloat valLeft = r->value.frame.size.width > 0 ? NSMinX(r->value.frame) - 4.0 : (rowW - 56.0);
    CGFloat chevW = 11.0;
    CGFloat avail = valLeft - leftX;
    BOOL hasHandle = _hasCodexAccounts && _codexAccounts.active_email[0] != '\0';
    if (hasHandle && avail >= 32.0 + chevW) {
        CGFloat maxTextW = avail - chevW - 2.0;
        CGFloat wantW = _codexAcctHint.textWidth + 2 * MP_LABEL_INSET + 2;
        CGFloat w = MIN(wantW, maxTextW);
        _codexAcctHint.hidden = NO;
        _codexAcctHint.frame = NSMakeRect(leftX - MP_LABEL_INSET, 2.5, w, 13);
        _codexChevron.hidden = NO;
        _codexChevron.frame = NSMakeRect(leftX + w - MP_LABEL_INSET + 1.0, 3.0, chevW, 11.0);
    } else {
        _codexAcctHint.hidden = YES;
        if (avail >= chevW) {
            _codexChevron.hidden = NO;
            _codexChevron.frame = NSMakeRect(leftX, 3.0, chevW, 11.0);
        } else {
            _codexChevron.hidden = YES;
        }
    }
}

- (void)ensureCodexDrawer {
    if (_codexDrawer) return;
    __weak __typeof__(self) weakSelf = self;
    _codexDrawer = [self drawerWithBorder:MPRGB(0.06, 0.73, 0.51, 0.34) fillAlpha:0.26];

    MPLabel *title = MPAdd(_codexDrawer, MPMakeLabel(MPFont(11, NSFontWeightSemibold), MPWhite(0.88), NSTextAlignmentLeft),
                           NSMakeRect(11, 10, 140, 15));
    title.stringValue = @"GPT OAuth 切号";
    title.frame = NSMakeRect(11, 10, title.textWidth + 2 * MP_LABEL_INSET + 2, 15);

    _codexRefreshBtn = [[MPGlassIconButton alloc] initWithFrame:NSMakeRect(MP_INNER - 9 - 20, 8, 20, 20)
                                                     symbolName:@"arrow.clockwise"
                                                        tooltip:@"刷新所有 GPT OAuth 账号额度"];
    _codexRefreshBtn.activeColor = MPRGB(0.06, 0.73, 0.51, 1);
    _codexRefreshBtn.onClick = ^{
        MPDashboardView *s = weakSelf; if (!s) return;
        if (s.onRefreshCodexAccounts) s.onRefreshCodexAccounts();
    };
    [_codexDrawer addSubview:_codexRefreshBtn];

    _codexModeLabel = MPAdd(_codexDrawer, MPMakeLabel(MPFont(9, NSFontWeightMedium), MPRGB(0.28, 0.88, 0.68, 0.85), NSTextAlignmentRight),
                            NSMakeRect(150, 11.5, NSMinX(_codexRefreshBtn.frame) - 156, 13));
    c_codexMode[0] = '\x01';

    const CGFloat rowW = MP_INNER - 18;
    NSColor *emerald = MPRGB(0.06, 0.73, 0.51, 1);
    for (int i = 0; i < MP_CODEX_MAX_ACCOUNTS; i++) {
        mp_codex_row_t *r = &_codexRows[i];
        MPGlassCard *card = [[MPGlassCard alloc] initWithRadius:7];
        card.interactive = YES;
        card.fillColor = MPWhite(0.04);
        card.hoverFillColor = MPWhite(0.09);
        card.selectedFillColor = MPRGB(0.06, 0.73, 0.51, 0.14);
        card.borderColor = MPWhite(0.07);
        card.selectedBorderColor = MPRGB(0.06, 0.73, 0.51, 0.48);
        card.borderWidth = 0.5;
        card.selectedBorderWidth = 0.8;
        [card refreshStyle];
        const int idx = i;
        card.onClick = ^{
            MPDashboardView *s = weakSelf;
            if (!s || (uint32_t)idx >= s->_codexAccounts.count) return;
            const mp_codex_account_t *a = &s->_codexAccounts.accounts[idx];
            if (s->_codexAccounts.switching || a->active || !a->email[0]) return;
            NSString *email = [NSString stringWithUTF8String:a->email];
            if (email.length && s.onSwitchCodexAccount) s.onSwitchCodexAccount(email);
        };
        card.hidden = YES;

        r->dot = [CALayer layer];
        r->dot.actions = MPNoActions();
        r->dot.frame = CGRectMake(8, 8.5, 6, 6);
        r->dot.cornerRadius = 3;
        r->dot.backgroundColor = MPWhite(0.28).CGColor;
        [card.layer addSublayer:r->dot];

        r->email = MPMakeLabel(MPFont(10.5, NSFontWeightSemibold), MPWhite(0.88), NSTextAlignmentLeft);
        r->email.truncationMode = kCATruncationMiddle;
        [card.layer addSublayer:r->email];

        r->planBg = [CALayer layer];
        r->planBg.actions = MPNoActions();
        r->planBg.cornerRadius = 6.5;
        r->planBg.backgroundColor = [emerald colorWithAlphaComponent:0.16].CGColor;
        r->planBg.borderColor = [emerald colorWithAlphaComponent:0.32].CGColor;
        r->planBg.borderWidth = 0.5;
        r->planBg.hidden = YES;
        [card.layer addSublayer:r->planBg];
        NSColor *pillTxt = [emerald blendedColorWithFraction:0.42 ofColor:NSColor.whiteColor];
        r->plan = MPMakeLabel(MPFont(8.5, NSFontWeightSemibold), pillTxt, NSTextAlignmentCenter);
        r->plan.hidden = YES;
        [card.layer addSublayer:r->plan];

        r->value = MPMakeLabel(MPRounded(11, NSFontWeightBold), [NSColor whiteColor], NSTextAlignmentRight);
        [card.layer addSublayer:r->value];

        r->sub = MPMakeLabel(MPMono(9, NSFontWeightRegular), MPWhite(0.54), NSTextAlignmentLeft);
        [card.layer addSublayer:r->sub];
        r->reset = MPMakeLabel(MPMono(9, NSFontWeightRegular), MPWhite(0.46), NSTextAlignmentRight);
        [card.layer addSublayer:r->reset];

        r->card = card;
        r->band = -1;
        r->activeStyle = -1;
        c_codexEmail[i][0] = c_codexPlan[i][0] = c_codexVal[i][0] = c_codexSub[i][0] = c_codexReset[i][0] = '\x01';
        [_codexDrawer addSubview:card];
        (void)rowW;
    }

    _codexEmptyLabel = MPAdd(_codexDrawer, MPMakeLabel(MPFont(10, NSFontWeightRegular), MPWhite(0.54), NSTextAlignmentLeft),
                             NSMakeRect(11, 35, MP_INNER - 22, 16));
    c_codexEmpty[0] = '\x01';

    _codexStatusLabel = MPAdd(_codexDrawer, MPMakeLabel(MPFont(9.5, NSFontWeightMedium), MPRGB(0.28, 0.88, 0.68, 0.92), NSTextAlignmentLeft),
                              NSMakeRect(11, 0, MP_INNER - 22, 14));
    _codexStatusLabel.truncationMode = kCATruncationMiddle;
    _codexStatusLabel.hidden = YES;
    c_codexStatus[0] = '\x01';

    _codexAddChip = [self chipWithTitle:@"+ OAuth 登录新号" action:^{
        MPDashboardView *s = weakSelf; if (!s) return;
        if (s->_codexAccounts.adding) {
            if (s.onCancelAddCodexAccount) s.onCancelAddCodexAccount();
        } else if (s.onAddCodexAccount) {
            s.onAddCodexAccount();
        }
    }];
    _codexAddChip.toolTip = @"在浏览器中通过官方 ChatGPT OAuth 登录添加新账号（不走反代）";
    [_codexDrawer addSubview:_codexAddChip];

    _codexNextChip = [self chipWithTitle:@"切到下一可用" action:^{
        MPDashboardView *s = weakSelf; if (!s) return;
        if (s->_codexAccounts.switching || s->_codexAccounts.count < 2) return;
        if (s.onSwitchNextCodexAccount) s.onSwitchNextCodexAccount();
    }];
    _codexNextChip.toolTip = @"一键切换到剩余额度最多的另一个 GPT OAuth 账号";
    [_codexDrawer addSubview:_codexNextChip];

    [_content addSubview:_codexDrawer];
    [self renderCodexAccounts];
}

- (CGFloat)layoutCodexDrawer {
    const CGFloat rowW = MP_INNER - 18;
    const CGFloat rowH = 36.0;
    const CGFloat rowGap = 5.0;
    CGFloat y = 33.0;
    uint32_t n = MIN(_codexAccounts.count, (uint32_t)MP_CODEX_MAX_ACCOUNTS);
    _codexEmptyLabel.hidden = (n > 0);
    if (n > 0) {
        for (uint32_t i = 0; i < MP_CODEX_MAX_ACCOUNTS; i++) {
            BOOL show = i < n;
            _codexRows[i].card.hidden = !show;
            if (show) {
                _codexRows[i].card.frame = NSMakeRect(9, y, rowW, rowH);
                y += rowH + rowGap;
            }
        }
        y -= rowGap;
    } else {
        for (uint32_t i = 0; i < MP_CODEX_MAX_ACCOUNTS; i++) _codexRows[i].card.hidden = YES;
        _codexEmptyLabel.frame = NSMakeRect(11, y + 2, MP_INNER - 22, 16);
        y += 22.0;
    }

    BOOL hasStatus = _codexAccounts.status_msg[0] != '\0';
    _codexStatusLabel.hidden = !hasStatus;
    if (hasStatus) {
        y += 6.0;
        _codexStatusLabel.frame = NSMakeRect(11, y, MP_INNER - 22, 14);
        y += 14.0;
    }

    y += 8.0;
    MPChipSetTitleLeft(_codexAddChip, _codexAccounts.adding ? @"取消 OAuth 登录" : @"+ OAuth 登录新号");
    _codexAddChip.frame = NSMakeRect(11, y, NSWidth(_codexAddChip.frame), 20);
    _codexAddChip.textLabel.mpColor = _codexAccounts.adding ? MPRGB(1.0, 0.55, 0.58, 1) : MPRGB(0.36, 0.90, 0.72, 1);

    BOOL showNext = n >= 2;
    _codexNextChip.hidden = !showNext;
    if (showNext) {
        _codexNextChip.frame = NSMakeRect(NSMaxX(_codexAddChip.frame) + 6, y, NSWidth(_codexNextChip.frame), 20);
        _codexNextChip.alphaValue = _codexAccounts.switching ? 0.5 : 1.0;
    }
    y += 20.0 + 10.0;
    _codexLayoutCount = n;
    _codexLayoutHasStatus = hasStatus;
    return ceil(y);
}

- (void)updateCodexAccounts:(const mp_codex_accounts_t *)accounts {
    if (!accounts) return;
    _codexAccounts = *accounts;
    _hasCodexAccounts = YES;
    int newMask = _settings.showAIQuota ? [self computeAIVisibleMask] : 0;
    BOOL needLayout = (newMask != _aiVisibleMask) ||
        (_codexDrawer && !_codexDrawer.hidden &&
         (_codexLayoutCount != MIN(accounts->count, (uint32_t)MP_CODEX_MAX_ACCOUNTS) ||
          _codexLayoutHasStatus != (accounts->status_msg[0] != '\0')));
    [self renderCodexAccounts];
    if (needLayout) [self relayout];
}

- (void)renderCodexAccounts {
    if (!_hasCodexAccounts) return;
    const mp_codex_accounts_t *st = &_codexAccounts;

    /* Update Codex row active handle badge & tooltip even when drawer is closed. */
    if (_codexAcctHint) {
        char handle[64];
        MPCodexShortHandle(st->active_email, handle, sizeof handle);
        if (MPSetText(_codexAcctHint, c_codexAcctHint, handle)) {
            [self layoutCodexRowHeader];
        } else {
            [self layoutCodexRowHeader];
        }
    }
    if (_codexRowCard) {
        char tip[sizeof c_codexRowTip];
        if (st->active_email[0]) {
            snprintf(tip, sizeof tip, "当前 GPT OAuth 账号：%s（共 %u 个）\n点击展开切号面板（OAuth 直连，不走反代）",
                     st->active_email, (unsigned)st->count);
        } else {
            strlcpy(tip, "点击展开 GPT / Codex OAuth 切号面板（OAuth 直连，不走反代）", sizeof tip);
        }
        if (strcmp(tip, c_codexRowTip) != 0) {
            strlcpy(c_codexRowTip, tip, sizeof c_codexRowTip);
            _codexRowCard.toolTip = [NSString stringWithUTF8String:c_codexRowTip];
        }
    }

    if (!_codexDrawer) return;
    _codexRefreshBtn.active = st->loading;
    const char *modeTxt = st->backend == MPCodexBackendMagpie ? "Magpie 同步 · 直连"
                        : (st->backend == MPCodexBackendNative ? "原生 OAuth · 直连" : "OAuth 直连");
    if (MPSetText(_codexModeLabel, c_codexMode, modeTxt)) {
        CGFloat mw = _codexModeLabel.textWidth + 2 * MP_LABEL_INSET + 2;
        _codexModeLabel.frame = NSMakeRect(NSMinX(_codexRefreshBtn.frame) - 6 - mw, 11.5, mw, 13);
    }

    const char *emptyTxt = st->loading ? "正在读取 GPT OAuth 账号…" : "暂无已保存的 GPT OAuth 账号，点击下方登录";
    MPSetText(_codexEmptyLabel, c_codexEmpty, emptyTxt);

    if (st->status_msg[0]) {
        MPSetText(_codexStatusLabel, c_codexStatus, st->status_msg);
        _codexStatusLabel.mpColor = st->status_is_error ? MPRGB(0.99, 0.45, 0.48, 0.95)
                                  : ((st->adding || st->switching) ? MPRGB(0.46, 0.78, 1.0, 0.95)
                                                                   : MPRGB(0.28, 0.88, 0.68, 0.95));
    } else {
        MPSetText(_codexStatusLabel, c_codexStatus, "");
    }
    MPChipSetTitleLeft(_codexAddChip, st->adding ? @"取消 OAuth 登录" : @"+ OAuth 登录新号");
    _codexAddChip.textLabel.mpColor = st->adding ? MPRGB(1.0, 0.55, 0.58, 1) : MPRGB(0.36, 0.90, 0.72, 1);
    if (_codexNextChip && !_codexNextChip.hidden) {
        _codexNextChip.frame = NSMakeRect(NSMaxX(_codexAddChip.frame) + 6, NSMinY(_codexAddChip.frame),
                                          NSWidth(_codexNextChip.frame), 20);
        _codexNextChip.alphaValue = st->switching ? 0.5 : 1.0;
    }

    const CGFloat rowW = MP_INNER - 18;
    const int64_t now = (int64_t)time(NULL);
    uint32_t n = MIN(st->count, (uint32_t)MP_CODEX_MAX_ACCOUNTS);
    char buf[MP_CSTR], pa[24], wn[24];
    for (uint32_t i = 0; i < n; i++) {
        const mp_codex_account_t *a = &st->accounts[i];
        mp_codex_row_t *r = &_codexRows[i];
        BOOL isSwitchingMe = st->switching && st->switching_email[0] && strcasecmp(st->switching_email, a->email) == 0;

        int aStyle = a->active ? 1 : 0;
        if (aStyle != r->activeStyle) {
            r->activeStyle = aStyle;
            r->card.selected = a->active;
            r->dot.backgroundColor = a->active ? MPRGB(0.06, 0.73, 0.51, 1).CGColor : MPWhite(0.28).CGColor;
            r->email.mpColor = a->active ? [NSColor whiteColor] : MPWhite(0.84);
            r->sub.mpColor = a->active ? MPRGB(0.28, 0.88, 0.68, 0.92) : MPWhite(0.52);
        }
        r->card.toolTip = a->active
            ? [NSString stringWithFormat:@"当前已登录 %s（OAuth 直连）", a->email]
            : [NSString stringWithFormat:@"点击切换 Codex OAuth 账号至 %s（不走反代）", a->email];

        /* Right value first so email + plan pill never collide with it. */
        int band = 3;
        if (isSwitchingMe) {
            strlcpy(buf, "切号中…", sizeof buf);
            band = 4;
        } else if (a->has_quota) {
            snprintf(buf, sizeof buf, "剩 %d%%", (int)lroundf(100.0f - a->used_pct));
            band = a->used_pct >= 90.0f ? 2 : (a->used_pct >= 70.0f ? 1 : 0);
        } else {
            strlcpy(buf, st->loading ? "读取中…" : "—", sizeof buf);
            band = 3;
        }
        MPSetText(r->value, c_codexVal[i], buf);
        if (band != r->band) {
            r->band = band;
            r->value.mpColor = band == 4 ? MPRGB(0.46, 0.78, 1.0, 1) : MPAIValueColor(band);
        }
        CGFloat vw = r->value.textWidth + 2 * MP_LABEL_INSET + 2;
        r->value.frame = NSMakeRect(rowW - 8 - vw, 3.5, vw, 15);

        BOOL hasPlan = a->plan_label[0] != '\0';
        MPSetText(r->plan, c_codexPlan[i], a->plan_label);
        r->plan.hidden = !hasPlan;
        r->planBg.hidden = !hasPlan;
        CGFloat planW = hasPlan ? ceil(r->plan.textWidth + 10.0) : 0;

        MPSetText(r->email, c_codexEmail[i], a->email);
        CGFloat emailX = 18.0;
        CGFloat maxEmailW = MAX(40.0, (rowW - 8 - vw - 6) - emailX - (hasPlan ? (planW + 6.0) : 0));
        CGFloat emailW = MIN(r->email.textWidth + 2 * MP_LABEL_INSET + 2, maxEmailW);
        r->email.frame = NSMakeRect(emailX - MP_LABEL_INSET, 4, emailW, 15);
        if (hasPlan) {
            CGFloat pillX = emailX + emailW - MP_LABEL_INSET + 5.0;
            CGFloat lh = MPLineHeight(r->plan.mpFont);
            r->planBg.frame = CGRectMake(pillX, 4.5, planW, 13.5);
            r->plan.frame = NSMakeRect(pillX, 4.5 + floor((13.5 - lh) / 2.0), planW, lh);
        }

        /* Bottom sub-line & reset countdown. */
        if (a->has_quota) {
            MPAIFmtPct(a->used_pct, pa, sizeof pa);
            const char *w = MPAIWindowName(a->window_mins, wn, sizeof wn);
            snprintf(buf, sizeof buf, "%s · %s已用 %s", a->active ? "当前使用" : "点击切号", w, pa);
        } else {
            strlcpy(buf, a->active ? "当前使用 · OAuth 直连" : "点击切到此账号", sizeof buf);
        }
        MPSetText(r->sub, c_codexSub[i], buf);

        if (a->has_quota && a->resets_at > 0) {
            MPAIFmtReset(a->resets_at, now, buf, sizeof buf);
            r->reset.mpColor = MPWhite(0.46);
        } else if (a->error_msg[0]) {
            strlcpy(buf, a->error_msg, sizeof buf);
            r->reset.mpColor = MPRGB(0.98, 0.72, 0.22, 0.90);
        } else {
            buf[0] = '\0';
        }
        MPSetText(r->reset, c_codexReset[i], buf);
        CGFloat rw = r->reset.textWidth > 0 ? MIN(r->reset.textWidth + 2 * MP_LABEL_INSET + 2, floor((rowW - 16) * 0.50)) : 0;
        r->reset.frame = NSMakeRect(rowW - 8 - rw, 20.5, rw, 12);
        CGFloat maxSubW = MAX(0.0, (rowW - 16) - rw - (rw > 0 ? 6.0 : 0.0));
        r->sub.frame = NSMakeRect(8 - MP_LABEL_INSET, 20.5, maxSubW, 12);
    }
}

#pragma mark - VPS traffic (v3.2)

static int MPVpsRoleStyle(int i, const char *role) {
    if (role && strcmp(role, "ai") == 0) return 0;
    if (role && strcmp(role, "bulk") == 0) return 1;
    return (i == 0) ? 0 : (i == 1 ? 1 : 2);
}

static NSColor *MPVpsAccent(int style) {
    switch (style) {
        case 0:  return MPRGB(0.22, 0.78, 0.98, 1);
        case 1:  return MPRGB(0.45, 0.52, 1.0, 1);
        default: return MPRGB(0.16, 0.84, 0.72, 1);
    }
}

static NSColor *MPVpsPillTextColor(int style) {
    switch (style) {
        case 0:  return MPRGB(0.56, 0.90, 1.0, 1);
        case 1:  return MPRGB(0.68, 0.74, 1.0, 1);
        default: return MPRGB(0.45, 0.94, 0.84, 1);
    }
}

static int MPVpsBand(const mp_vps_node_t *n) {
    if (!n->valid || !n->ok) return 3;
    if (n->pct_used >= 90.0f) return 2;
    if (n->pct_used >= 75.0f) return 1;
    return 0;
}

static void MPVpsBarColors(int style, int band, NSColor *__strong *start, NSColor *__strong *end) {
    switch (band) {
        case 1:  *start = MPRGB(0.97, 0.64, 0.16, 1); *end = MPRGB(1.0, 0.78, 0.26, 1); break;
        case 2:  *start = MPRGB(0.96, 0.28, 0.42, 1); *end = MPRGB(1.0, 0.46, 0.36, 1); break;
        default:
            if (style == 0)      { *start = MPRGB(0.22, 0.78, 0.98, 1); *end = MPRGB(0.38, 0.88, 1.0, 1); }
            else if (style == 1) { *start = MPRGB(0.45, 0.52, 1.0, 1);  *end = MPRGB(0.56, 0.37, 0.99, 1); }
            else                 { *start = MPRGB(0.16, 0.84, 0.72, 1); *end = MPRGB(0.32, 0.88, 0.94, 1); }
            break;
    }
}

static void MPVpsCleanLabel(const char *src, char *out, size_t len) {
    if (!src || !src[0]) { out[0] = '\0'; return; }
    strlcpy(out, src, len);
    size_t n = strlen(out);
    if (n > 3 && out[n - 1] == ')') {
        char *p = strstr(out, " (");
        if (p) *p = '\0';
    }
}

static void MPVpsFmtTrafficGB(double gb, const char *prefix, BOOL spaceBeforeUnit, char *out, size_t len) {
    const char *sp = spaceBeforeUnit ? " " : "";
    if (gb >= 1000.0) snprintf(out, len, "%s%.2f%sTB", prefix, gb / 1000.0, sp);
    else if (gb >= 100.0) snprintf(out, len, "%s%.0f%sGB", prefix, gb, sp);
    else snprintf(out, len, "%s%.1f%sGB", prefix, gb, sp);
}

static void MPVpsFmtCapPill(double quotaGB, char *out, size_t len) {
    if (quotaGB <= 0.0) { out[0] = '\0'; return; }
    if (quotaGB >= 1000.0) {
        double tb = quotaGB / 1000.0;
        if (fabs(tb - round(tb)) < 0.05) snprintf(out, len, "%.0fTB", tb);
        else snprintf(out, len, "%.1fTB", tb);
    } else {
        snprintf(out, len, "%.0fGB", quotaGB);
    }
}

static const char *MPVpsSourceLabel(const char *src) {
    if (!src || !src[0]) return "缓存";
    if (strcmp(src, "http") == 0) return "本地服务";
    if (strcmp(src, "cli") == 0) return "SSH 实时";
    if (strcmp(src, "ssh_mux") == 0) return "SSH 直连";
    if (strcmp(src, "cache") == 0) return "本地缓存";
    return src;
}

static void MPVpsShortCompactName(const mp_vps_node_t *n, int idx, char *out, size_t len) {
    if (n && n->valid) {
        if (strcmp(n->role, "ai") == 0 || strstr(n->node_id, "la") != NULL) {
            strlcpy(out, "AI专线", len);
            return;
        }
        if (strcmp(n->role, "bulk") == 0 || strstr(n->node_id, "bulk") != NULL) {
            strlcpy(out, "大流量", len);
            return;
        }
        MPVpsCleanLabel(n->label[0] ? n->label : n->node_id, out, len);
        return;
    }
    strlcpy(out, idx == 0 ? "AI专线" : "大流量", len);
}

- (CGFloat)vpsCardHeight {
    int n = _vpsRowCount > 0 ? _vpsRowCount : 2;
    if (n > MP_VPS_MAX_NODES) n = MP_VPS_MAX_NODES;
    return 11.0 + 16.0 + 9.0 + n * MP_VPS_ROW_H + (n - 1) * 10.0 + 11.0;
}

- (void)layoutVpsRows {
    if (!_vpsCard) return;
    int n = _vpsRowCount > 0 ? _vpsRowCount : 2;
    if (n > MP_VPS_MAX_NODES) n = MP_VPS_MAX_NODES;
    const CGFloat rowW = MP_INNER - 22;
    CGFloat y = 11.0 + 16.0 + 9.0;
    for (int i = 0; i < MP_VPS_MAX_NODES; i++) {
        BOOL show = i < n;
        _vpsRows[i].host.hidden = !show;
        if (show) {
            _vpsRows[i].host.frame = NSMakeRect(11, y, rowW, MP_VPS_ROW_H);
            y += MP_VPS_ROW_H + 10.0;
        }
    }
}

- (void)buildVpsRow:(int)i defaultTitle:(NSString *)title {
    const CGFloat rowW = MP_INNER - 22;
    mp_vps_row_t *r = &_vpsRows[i];
    int style = MPVpsRoleStyle(i, NULL);
    NSColor *accent = MPVpsAccent(style);
    r->roleStyle = style;

    r->host = [[MPPassView alloc] initWithFrame:NSMakeRect(11, 0, rowW, MP_VPS_ROW_H)];
    r->dot = [CALayer layer];
    r->dot.actions = MPNoActions();
    r->dot.frame = CGRectMake(0, 5.5, 6, 6);
    r->dot.cornerRadius = 3;
    r->dot.backgroundColor = accent.CGColor;
    [r->host.layer addSublayer:r->dot];

    r->name = MPMakeLabel(MPFont(12, NSFontWeightSemibold), [NSColor whiteColor], NSTextAlignmentLeft);
    r->name.stringValue = title;
    strlcpy(c_vpsName[i], title.UTF8String ?: "", MP_CSTR);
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
    r->pill = MPMakeLabel(MPFont(9, NSFontWeightSemibold), MPVpsPillTextColor(style), NSTextAlignmentCenter);
    r->pill.hidden = YES;
    [r->host.layer addSublayer:r->pill];

    r->value = MPMakeLabel(MPRounded(12.5, NSFontWeightBold), [NSColor whiteColor], NSTextAlignmentRight);
    [r->host.layer addSublayer:r->value];

    NSColor *s0, *s1;
    MPVpsBarColors(style, 0, &s0, &s1);
    r->bar = [[MPGradientBarView alloc] initWithFrame:NSMakeRect(0, 21, rowW, 5) startColor:s0 endColor:s1];
    [r->host addSubview:r->bar];

    r->sub = MPMakeLabel(MPMono(9.5, NSFontWeightRegular), MPWhite(0.54), NSTextAlignmentLeft);
    [r->host.layer addSublayer:r->sub];
    r->reset = MPMakeLabel(MPMono(9.5, NSFontWeightRegular), MPWhite(0.46), NSTextAlignmentRight);
    [r->host.layer addSublayer:r->reset];
    [_vpsCard addSubview:r->host];
}

- (void)ensureVpsCard {
    if (_vpsCard) return;
    __weak __typeof__(self) weakSelf = self;
    _vpsCard = [self themedCardWithRadius:14];

    NSColor *vpsAccent = MPRGB(0.28, 0.80, 1.0, 1);
    MPIconView *icon = MPMakeIcon(@"network", 11, NSFontWeightSemibold, vpsAccent);
    icon.frame = NSMakeRect(11, 11, 14, 14);
    [_vpsCard addSubview:icon];
    MPLabel *t = MPAdd(_vpsCard, MPMakeLabel(MPFont(11.5, NSFontWeightSemibold), MPWhite(0.88), NSTextAlignmentLeft),
                       NSMakeRect(30, 10, 80, 16));
    t.stringValue = @"VPS 流量";
    CGFloat titleRight = 30 + t.textWidth + 2 * MP_LABEL_INSET + 2;
    t.frame = NSMakeRect(30, 10, titleRight - 30, 16);

    _vpsSumPillBg = [CALayer layer];
    _vpsSumPillBg.actions = MPNoActions();
    _vpsSumPillBg.cornerRadius = 7.5;
    _vpsSumPillBg.backgroundColor = [vpsAccent colorWithAlphaComponent:0.14].CGColor;
    _vpsSumPillBg.borderColor = [vpsAccent colorWithAlphaComponent:0.30].CGColor;
    _vpsSumPillBg.borderWidth = 0.5;
    _vpsSumPillBg.hidden = YES;
    [_vpsCard.layer addSublayer:_vpsSumPillBg];
    _vpsSumPill = MPMakeLabel(MPFont(9, NSFontWeightSemibold), MPRGB(0.56, 0.90, 1.0, 1), NSTextAlignmentCenter);
    _vpsSumPill.hidden = YES;
    [_vpsCard.layer addSublayer:_vpsSumPill];

    _vpsRefreshBtn = [[MPGlassIconButton alloc] initWithFrame:NSMakeRect(MP_INNER - 9 - 20, 8, 20, 20)
                                                   symbolName:@"arrow.clockwise"
                                                      tooltip:@"立即刷新 VPS 流量"];
    _vpsRefreshBtn.activeColor = vpsAccent;
    _vpsRefreshBtn.onClick = ^{
        MPDashboardView *s = weakSelf; if (!s) return;
        if (s.onRefreshVpsQuota) s.onRefreshVpsQuota();
    };
    [_vpsCard addSubview:_vpsRefreshBtn];

    _vpsFresh = MPAdd(_vpsCard, MPMakeLabel(MPFont(9.5, NSFontWeightRegular), MPWhite(0.42), NSTextAlignmentRight),
                      NSMakeRect(120, 12, 60, 13));

    for (int i = 0; i < MP_VPS_MAX_NODES; i++) {
        NSString *defTitle = (i == 0) ? @"美西 AI 专线" : (i == 1 ? @"美西大流量机" : [NSString stringWithFormat:@"VPS 节点 %d", i + 1]);
        [self buildVpsRow:i defaultTitle:defTitle];
    }
    [self layoutVpsRows];

    [_content addSubview:_vpsCard];
    [self applyThemeToCards];
    c_vpsSum[0] = '\x01';
    c_vpsFresh[0] = '\x01';
    c_vpsTip[0] = '\x01';
    for (int i = 0; i < MP_VPS_MAX_NODES; i++) {
        c_vpsPill[i][0] = c_vpsValue[i][0] = c_vpsSub[i][0] = c_vpsReset[i][0] = '\x01';
    }
    _vpsMinute = -1;
    [self renderVpsQuotaAnimated:NO];
}

- (void)ensureCompactVpsStrip {
    if (_cVpsStrip) return;
    _cVpsStrip = [self themedCardWithRadius:11];
    const CGFloat half = MP_INNER / 2.0;
    for (int i = 0; i < 2; i++) {
        CGFloat x0 = i == 0 ? 10 : half + 6;
        _cVpsDot[i] = [CALayer layer];
        _cVpsDot[i].actions = MPNoActions();
        _cVpsDot[i].frame = CGRectMake(x0, 12, 6, 6);
        _cVpsDot[i].cornerRadius = 3;
        _cVpsDot[i].backgroundColor = MPVpsAccent(i).CGColor;
        [_cVpsStrip.layer addSublayer:_cVpsDot[i]];
        _cVpsLabel[i] = MPAdd(_cVpsStrip, MPMakeLabel(MPMono(11, NSFontWeightMedium), MPWhite(0.88), NSTextAlignmentLeft),
                               NSMakeRect(x0 + 8, 7.5, half - 8 - 18, 15));
        c_cVps[i][0] = '\x01';
        _cVpsBand[i] = -1;
    }
    [_content addSubview:_cVpsStrip];
    [self applyThemeToCards];
    _vpsMinute = -1;
    [self renderVpsQuotaAnimated:NO];
}

- (void)updateVpsQuota:(const mp_vps_quota_t *)quota animated:(BOOL)animated {
    if (!quota) return;
    BOOL wasShown = (_vpsCard && !_vpsCard.hidden) || (_cVpsStrip && !_cVpsStrip.hidden);
    _vpsQuota = *quota;
    _hasVpsQuota = YES;
    BOOL nowShown = [self shouldShowVpsCard];
    int targetRows = quota->node_count > 0 ? (int)MIN(quota->node_count, (uint32_t)MP_VPS_MAX_NODES) : 2;
    BOOL rowsChanged = (targetRows != _vpsRowCount);
    _vpsRowCount = targetRows;
    if (wasShown != nowShown || (nowShown && rowsChanged)) {
        [self relayout];
    }
    [self renderVpsQuotaAnimated:animated];
}

- (void)renderVpsQuotaAnimated:(BOOL)animated {
    animated = animated && !_reduceMotion;
    if (!_hasVpsQuota) return;
    const int64_t now = (int64_t)time(NULL);
    _vpsMinute = now / 60;
    const mp_vps_quota_t *q = &_vpsQuota;
    char buf[MP_CSTR], valBuf[48];

    /* ---- compact strip ---- */
    if (_cVpsStrip && !_cVpsStrip.hidden) {
        for (int i = 0; i < 2; i++) {
            const mp_vps_node_t *n = ((uint32_t)i < q->node_count && q->nodes[i].valid) ? &q->nodes[i] : NULL;
            char shortName[32];
            MPVpsShortCompactName(n, i, shortName, sizeof shortName);
            if (n && n->ok) {
                MPVpsFmtTrafficGB(n->remaining_gb, "剩 ", NO, valBuf, sizeof valBuf);
                if (n->stale) snprintf(buf, sizeof buf, "%s %s (旧)", shortName, valBuf);
                else snprintf(buf, sizeof buf, "%s %s", shortName, valBuf);
            } else {
                BOOL loading = (n && n->loading) || q->refreshing;
                snprintf(buf, sizeof buf, "%s %s", shortName, loading ? "读取中…" : "未获取");
            }
            if (MPSetText(_cVpsLabel[i], c_cVps[i], buf)) {
                CGFloat x0 = i == 0 ? 10 : MP_INNER / 2.0 + 6;
                CGFloat maxW = (i == 0 ? MP_INNER / 2.0 - 4 : MP_INNER - 6) - (x0 + 8);
                _cVpsLabel[i].frame = NSMakeRect(x0 + 8, 7.5, maxW, 15);
            }
            int band = n ? MPVpsBand(n) : 3;
            if (band != _cVpsBand[i]) {
                _cVpsBand[i] = band;
                _cVpsLabel[i].mpColor = band == 0 ? MPWhite(0.88) : MPAIValueColor(band);
            }
        }
    }

    if (!_vpsCard || _vpsCard.hidden) return;

    /* ---- header summary pill ---- */
    if (q->has_summary && q->total_quota_gb > 0.0) {
        MPVpsFmtTrafficGB(q->total_remaining_gb, "总剩 ", YES, buf, sizeof buf);
    } else {
        buf[0] = '\0';
    }
    if (MPSetText(_vpsSumPill, c_vpsSum, buf)) {
        BOOL show = buf[0] != '\0';
        _vpsSumPill.hidden = !show;
        _vpsSumPillBg.hidden = !show;
        if (show) {
            CGFloat pillX = 96.0;
            CGFloat pillW = ceil(_vpsSumPill.textWidth + 12.0);
            CGFloat lh = MPLineHeight(_vpsSumPill.mpFont);
            _vpsSumPillBg.frame = CGRectMake(pillX, 10.5, pillW, 15);
            _vpsSumPill.frame = NSMakeRect(pillX, 10.5 + floor((15.0 - lh) / 2.0), pillW, lh);
        }
    }

    /* ---- header freshness ---- */
    uint32_t rowCount = q->node_count > 0 ? MIN(q->node_count, (uint32_t)MP_VPS_MAX_NODES) : 2;
    int availCount = 0, staleCount = 0;
    for (uint32_t i = 0; i < q->node_count && i < MP_VPS_MAX_NODES; i++) {
        if (q->nodes[i].valid && q->nodes[i].ok) {
            availCount++;
            if (q->nodes[i].stale) staleCount++;
        }
    }
    BOOL anyStale = !q->refreshing && staleCount > 0;
    if (q->refreshing) {
        strlcpy(buf, "刷新中…", sizeof buf);
    } else if (anyStale) {
        strlcpy(buf, (availCount > staleCount) ? "部分过期" : "缓存数据", sizeof buf);
    } else if (q->updated_at > 0 && availCount > 0) {
        MPAIFmtAge(q->updated_at, now, buf, sizeof buf);
    } else {
        buf[0] = '\0';
    }
    int freshStale = anyStale ? 1 : 0;
    if (freshStale != _vpsFreshStale) {
        _vpsFreshStale = freshStale;
        _vpsFresh.mpColor = anyStale ? MPRGB(0.98, 0.72, 0.22, 0.88) : MPWhite(0.42);
    }
    if (MPSetText(_vpsFresh, c_vpsFresh, buf)) {
        CGFloat fw = _vpsFresh.textWidth + 2 * MP_LABEL_INSET + 2;
        _vpsFresh.frame = NSMakeRect(NSMinX(_vpsRefreshBtn.frame) - 5 - fw, 12, fw, 13);
    }
    _vpsRefreshBtn.active = q->refreshing;

    /* ---- hover tooltip ---- */
    {
        char tip[512];
        char ageBuf[32] = { 0 };
        MPAIFmtAge(q->updated_at, now, ageBuf, sizeof ageBuf);
        int pos = snprintf(tip, sizeof tip, "立即刷新 VPS 流量（%s%s%s）",
                           MPVpsSourceLabel(q->source),
                           ageBuf[0] ? " · " : "",
                           ageBuf[0] ? ageBuf : "");
        for (uint32_t i = 0; i < q->node_count && i < MP_VPS_MAX_NODES && pos > 0 && (size_t)pos < sizeof tip; i++) {
            const mp_vps_node_t *n = &q->nodes[i];
            if (!n->valid) continue;
            char clean[64];
            MPVpsCleanLabel(n->label[0] ? n->label : n->node_id, clean, sizeof clean);
            if (n->ok) {
                char rateBuf[24] = { 0 }, estBuf[24] = { 0 };
                if (n->recent_5m_mbps >= 0.0f) snprintf(rateBuf, sizeof rateBuf, " · %.1f Mbps", n->recent_5m_mbps);
                if (n->est_days_until_exhausted > 0.0f) snprintf(estBuf, sizeof estBuf, " · 约%.0f天", n->est_days_until_exhausted);
                pos += snprintf(tip + pos, sizeof tip - (size_t)pos,
                                "\n%s：%.1f/%.0fGB · 24h %.1fGB%s%s",
                                clean, n->used_gb, n->monthly_quota_gb, n->last_24h_used_gb, rateBuf, estBuf);
            } else {
                pos += snprintf(tip + pos, sizeof tip - (size_t)pos,
                                "\n%s：%s", clean, n->error_msg[0] ? n->error_msg : "未获取");
            }
        }
        if (strcmp(tip, c_vpsTip) != 0) {
            strlcpy(c_vpsTip, tip, sizeof c_vpsTip);
            _vpsRefreshBtn.toolTip = [NSString stringWithUTF8String:c_vpsTip] ?: @"立即刷新 VPS 流量";
        }
    }

    /* ---- node rows ---- */
    const CGFloat rowW = MP_INNER - 22;
    for (uint32_t i = 0; i < rowCount && i < MP_VPS_MAX_NODES; i++) {
        mp_vps_row_t *r = &_vpsRows[i];
        mp_vps_node_t emptyNode;
        memset(&emptyNode, 0, sizeof emptyNode);
        const mp_vps_node_t *n = (i < q->node_count && q->nodes[i].valid) ? &q->nodes[i] : &emptyNode;

        int style = MPVpsRoleStyle((int)i, n->role);
        int band = MPVpsBand(n);
        if (style != r->roleStyle) {
            r->roleStyle = style;
            r->band = -1;
            NSColor *accent = MPVpsAccent(style);
            r->dot.backgroundColor = accent.CGColor;
            r->pillBg.backgroundColor = [accent colorWithAlphaComponent:0.16].CGColor;
            r->pillBg.borderColor = [accent colorWithAlphaComponent:0.30].CGColor;
            r->pill.mpColor = MPVpsPillTextColor(style);
        }

        char dispName[64];
        if (n->valid && (n->label[0] || n->node_id[0])) {
            MPVpsCleanLabel(n->label[0] ? n->label : n->node_id, dispName, sizeof dispName);
        } else {
            strlcpy(dispName, i == 0 ? "美西 AI 专线" : (i == 1 ? "美西大流量机" : "VPS 节点"), sizeof dispName);
        }
        BOOL nameChanged = MPSetText(r->name, c_vpsName[i], dispName);

        char capPill[24];
        if (n->valid && n->ok && n->monthly_quota_gb > 0.0) {
            MPVpsFmtCapPill(n->monthly_quota_gb, capPill, sizeof capPill);
        } else {
            capPill[0] = '\0';
        }
        if (n->valid && n->ok) {
            MPVpsFmtTrafficGB(n->remaining_gb, "剩 ", YES, buf, sizeof buf);
        } else {
            BOOL loading = (n->valid && n->loading) || q->refreshing;
            strlcpy(buf, loading ? "读取中…" : "未获取", sizeof buf);
        }
        BOOL valChanged = MPSetText(r->value, c_vpsValue[i], buf);
        if (valChanged) {
            CGFloat vw = r->value.textWidth + 2 * MP_LABEL_INSET + 2;
            r->value.frame = NSMakeRect(rowW - vw, -1, vw, 18);
        }

        BOOL pillChanged = MPSetText(r->pill, c_vpsPill[i], capPill);
        if (nameChanged || pillChanged || valChanged) {
            CGFloat valMinX = r->value.frame.size.width > 0 ? NSMinX(r->value.frame) : (rowW - 72.0);
            CGFloat maxNameW = MAX(40.0, MIN(rowW - 110.0, valMinX - 14.0));
            CGFloat nw = MIN(r->name.textWidth + 2 * MP_LABEL_INSET + 2, maxNameW);
            r->name.frame = NSMakeRect(8, 0, nw, 17);
            BOOL showPill = capPill[0] != '\0';
            if (showPill) {
                CGFloat pillX = ceil(8 + nw + 5);
                CGFloat availW = floor(valMinX - 6.0 - pillX);
                CGFloat minPillW = MAX(24.0, ceil(r->pill.textWidth + 4.0));
                CGFloat pillW = MIN(ceil(r->pill.textWidth + 12.0), availW);
                if (availW < minPillW) {
                    showPill = NO;
                } else {
                    CGFloat lh = MPLineHeight(r->pill.mpFont);
                    r->pillBg.frame = CGRectMake(pillX, 1, pillW, 15);
                    r->pill.frame = NSMakeRect(pillX, 1 + floor((15.0 - lh) / 2.0), pillW, lh);
                }
            }
            r->pill.hidden = !showPill;
            r->pillBg.hidden = !showPill;
        }

        if (band != r->band || (band == 0 && style != r->roleStyle)) {
            r->band = band;
            NSColor *s0, *s1;
            MPVpsBarColors(style, band == 3 ? 0 : band, &s0, &s1);
            [r->bar setStartColor:s0 endColor:s1];
            r->value.mpColor = MPAIValueColor(band);
        }
        [r->bar updateFraction:(n->valid && n->ok) ? (n->pct_used / 100.0) : 0.0 animated:animated];

        /* Sub-line left */
        if (n->valid && n->ok) {
            char pctBuf[16];
            MPAIFmtPct(n->pct_used, pctBuf, sizeof pctBuf);
            snprintf(buf, sizeof buf, "已用 %s · 今日 %.1fGB", pctBuf, n->today_used_gb);
        } else if (n->valid && n->error_msg[0]) {
            strlcpy(buf, n->error_msg, sizeof buf);
        } else if ((n->valid && n->loading) || q->refreshing) {
            strlcpy(buf, "正在查询节点流量…", sizeof buf);
        } else {
            strlcpy(buf, "暂无流量数据", sizeof buf);
        }
        BOOL subChanged = MPSetText(r->sub, c_vpsSub[i], buf);

        /* Sub-line right */
        BOOL rowStale = n->valid && n->ok && n->stale;
        BOOL burnRisk = n->valid && n->ok && !rowStale &&
                        n->est_days_until_exhausted > 0.0f && n->days_left > 0.0f &&
                        n->est_days_until_exhausted < n->days_left;
        if (rowStale) {
            char ageBuf[32];
            MPAIFmtAge(n->updated_at, now, ageBuf, sizeof ageBuf);
            if (n->error_msg[0]) {
                if (ageBuf[0]) snprintf(buf, sizeof buf, "%s·%s", ageBuf, n->error_msg);
                else strlcpy(buf, n->error_msg, sizeof buf);
            } else if (ageBuf[0]) {
                snprintf(buf, sizeof buf, "%s·缓存", ageBuf);
            } else {
                strlcpy(buf, "缓存数据", sizeof buf);
            }
        } else if (burnRisk) {
            int estD = (int)lroundf(n->est_days_until_exhausted);
            int leftD = (int)ceilf(n->days_left);
            snprintf(buf, sizeof buf, "约%d天耗尽 · %d天重置", estD > 0 ? estD : 1, leftD > 0 ? leftD : 1);
        } else if (n->valid && n->ok && n->days_left > 0.0f) {
            int leftD = (int)ceilf(n->days_left);
            if (n->recent_5m_mbps >= 1.0f) {
                snprintf(buf, sizeof buf, "%.1f Mbps · %d天重置", n->recent_5m_mbps, leftD > 0 ? leftD : 1);
            } else {
                snprintf(buf, sizeof buf, "%d天后重置", leftD > 0 ? leftD : 1);
            }
        } else {
            buf[0] = '\0';
        }

        int rWarn = (rowStale || burnRisk) ? 1 : 0;
        if (rWarn != r->resetStale) {
            r->resetStale = rWarn;
            r->reset.mpColor = rWarn ? MPRGB(0.98, 0.72, 0.22, 0.92) : MPWhite(0.46);
        }
        BOOL resetChanged = MPSetText(r->reset, c_vpsReset[i], buf);

        if (subChanged || resetChanged) {
            CGFloat rw = r->reset.textWidth > 0 ? r->reset.textWidth + 2 * MP_LABEL_INSET + 2 : 0;
            CGFloat maxResetW = floor(rowW * 0.56);
            if (rw > maxResetW) rw = maxResetW;
            r->reset.frame = NSMakeRect(rowW - rw, 31, rw, 13);
            CGFloat maxSubW = MAX(0.0, rowW - rw - (rw > 0 ? 6.0 : 0.0));
            r->sub.frame = NSMakeRect(0, 31, maxSubW, 13);
        }
    }
}

- (void)updateTailscaleStatus:(const mp_ts_state_t *)ts
                      apiPort:(uint16_t)port
                     localAPI:(BOOL)localAPI
                 tailscaleAPI:(BOOL)tsAPI {
    char buf[MP_CSTR], api[96], mesh[64];
    BOOL address = ts && ts->self_ip[0];
    if (tsAPI && address) snprintf(api, sizeof api, "API :%u (%s)", (unsigned)port, ts->self_ip);
    else snprintf(api, sizeof api, "API :%u %s", (unsigned)port, (localAPI || tsAPI) ? "运行中" : "已关闭");
    /* The two halves are independent: whether the API listens says nothing about
     * Tailscale. After a failed query the counts are those of an earlier one. */
    const char *error = ts ? ts->error_msg : "";
    if (ts && ts->available)
        snprintf(mesh, sizeof mesh, "TS %u/%u在线%s", (unsigned)ts->online_peers, (unsigned)ts->total_peers,
                 ts->from_cache || error[0] ? "（缓存）" : "");
    else strlcpy(mesh, strstr(error, "未安装") ? "TS 未安装" : strstr(error, "不可用") ? "TS 状态未知"
                       : address ? "TS 已连接" : "TS 未连接", sizeof mesh);
    snprintf(buf, sizeof buf, "%s · %s", api, mesh);
    if (_apiStatusLabel) {
        MPSetText(_apiStatusLabel, c_apiStatus, buf);
    } else {
        strlcpy(c_apiStatus, buf, sizeof c_apiStatus);
    }
}

#pragma mark - Processes

- (void)updateProcessBoard:(const mp_proc_board_t *)board {
    if (!board) return;
    _board = *board;
    [self syncPick];
    [self renderProcRows];
}

- (void)renderRows:(mp_proc_row_t *)rows memory:(BOOL)memory names:(mp_cstr_t *)names values:(mp_cstr_t *)values {
    char buf[MP_CSTR];
    uint32_t count;
    const mp_proc_item_t *items = [self rowsForMemory:memory count:&count];
    for (uint32_t i = 0; i < MP_TOP_PROCS; i++) {
        BOOL show = i < count;
        rows[i].card.hidden = !show;
        if (!show) continue;
        const mp_proc_item_t *p = &items[i];
        snprintf(buf, sizeof buf, p->count > 1 ? "%s%s ×%u" : "%s%s", p->system ? "[系统] " : "", p->name, p->count);
        MPSetText(rows[i].name, names[i], buf);
        rows[i].name.mpColor = p->system ? MPRGB(0.98, 0.80, 0.50, 0.90) : MPWhite(0.88);
        rows[i].card.selected = [self isPickedRow:p];
        if (memory) {
            mp_fmt_mem_gb(p->mem_bytes, false, buf, sizeof buf);
        } else {
            snprintf(buf, sizeof buf, "%.1f%%", p->cpu_pct);
            int hot = p->cpu_pct >= 50.0f ? 1 : 0;
            if (hot != _cpuRowHot[i]) {
                _cpuRowHot[i] = hot;
                rows[i].value.mpColor = hot ? MPRGB(1.0, 0.42, 0.56, 1) : MPWhite(0.75);
            }
        }
        MPSetText(rows[i].value, values[i], buf);
    }
}

- (void)renderProcRows {
    if (_cpuDrawer && _expandedSection == MPExpandSectionCPU) {
        _cpuPlaceholder.hidden = _board.cpu_count > 0;
        [self renderRows:_cpuRows memory:NO names:c_cpuRowName values:c_cpuRowVal];
        char buf[MP_CSTR] = "";
        if (_board.unaccounted_cpu_pct >= MP_UNACCOUNTED_TRIGGER_PCT)
            snprintf(buf, sizeof buf, "系统侧约 %.0f%%", _board.unaccounted_cpu_pct);
        MPSetText(_cpuGap, c_cpuGap, buf);
    }
    if (_memDrawer && _expandedSection == MPExpandSectionMemory) {
        _memPlaceholder.hidden = _board.mem_count > 0;
        [self renderRows:_memRows memory:YES names:c_memRowName values:c_memRowVal];
    }
}

@end
