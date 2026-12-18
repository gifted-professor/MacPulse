#import "MPGauges.h"
#import "MPDashboardView.h"     /* theme and motion, for MPGlassIconButton */
#import <CoreText/CoreText.h>
#include <math.h>
#include <string.h>

/* ========================================================================== */
/* Shared helpers                                                              */
/* ========================================================================== */

static CGFloat MPViewScale(NSView *view) {
    return view.window.backingScaleFactor ?: NSScreen.mainScreen.backingScaleFactor ?: 1.0;
}

static void MPSetLayerScale(CALayer *layer, CGFloat scale) {
    if (!layer || layer.delegate) return;
    if (layer.contentsScale != scale) layer.contentsScale = scale;
    if (layer.mask) MPSetLayerScale(layer.mask, scale);
    for (CALayer *child in layer.sublayers) MPSetLayerScale(child, scale);
}

void MPUpdateDrawingScale(NSView *view) {
    CGFloat scale = MPViewScale(view);
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    for (CALayer *layer in view.layer.sublayers) MPSetLayerScale(layer, scale);
    [CATransaction commit];
}

@implementation MPGaugeView
- (void)viewDidMoveToWindow {
    [super viewDidMoveToWindow];
    if (self.window) MPUpdateDrawingScale(self);
}
- (void)viewDidChangeBackingProperties {
    [super viewDidChangeBackingProperties];
    MPUpdateDrawingScale(self);
}
@end

static inline double mp_clampd(double v, double lo, double hi) {
    if (!(v >= lo)) return lo; /* NaN -> lo */
    return v > hi ? hi : v;
}

static CGColorRef mp_white(CGFloat alpha) {
    return [NSColor colorWithWhite:1.0 alpha:alpha].CGColor;
}

static CGColorRef mp_rgb(CGFloat r, CGFloat g, CGFloat b, CGFloat a) {
    return [NSColor colorWithSRGBRed:r green:g blue:b alpha:a].CGColor;
}

/* Rounded + monospaced-digit system font (cached by size/weight). */
static NSFont *mp_rounded_mono_font(CGFloat size, NSFontWeight weight) {
    typedef struct { CGFloat size; NSFontWeight weight; NSFont * __unsafe_unretained font; } mp_rfont_t;
    static mp_rfont_t sCache[16];
    static int sCount = 0;
    static NSMutableArray<NSFont *> *sRetain = nil;
    for (int i = 0; i < sCount; i++) {
        if (sCache[i].size == size && sCache[i].weight == weight) return sCache[i].font;
    }
    NSFont *base = [NSFont monospacedDigitSystemFontOfSize:size weight:weight];
    NSFontDescriptor *rounded = [base.fontDescriptor fontDescriptorWithDesign:NSFontDescriptorSystemDesignRounded];
    NSFont *f = (rounded ? [NSFont fontWithDescriptor:rounded size:size] : nil) ?: base;
    if (f && sCount < 16) {
        if (!sRetain) sRetain = [NSMutableArray arrayWithCapacity:16];
        [sRetain addObject:f];
        sCache[sCount++] = (mp_rfont_t){ size, weight, f };
    }
    return f;
}

static CGFloat mp_line_height(NSFont *font) {
    return ceil(font.ascender - font.descender + font.leading);
}

/* Copies a C string into a fixed cache. Returns YES when the content changed. */
static BOOL mp_cstr_update(char *cache, size_t cap, const char *value) {
    if (!value) value = "";
    if (strcmp(cache, value) == 0) return NO;
    strlcpy(cache, value, cap);
    return YES;
}

/* ========================================================================== */
/* MPArcGaugeView                                                              */
/* ========================================================================== */

#define MP_ARC_IMAGE_PX 112

typedef struct { CGFloat r0, g0, b0, r1, g1, b1; } mp_arc_colors_t;

static mp_arc_colors_t mp_arc_palette_colors(MPArcPalette p) {
    if (p == MPArcPaletteMemory) {
        /* electric violet #8F5EFC -> sky cyan #38BFFA */
        return (mp_arc_colors_t){ 0x8F / 255.0, 0x5E / 255.0, 0xFC / 255.0,
                                  0x38 / 255.0, 0xBF / 255.0, 0xFA / 255.0 };
    }
    /* coral-pink #FF4D8F -> tangerine #FF9157 */
    return (mp_arc_colors_t){ 0xFF / 255.0, 0x4D / 255.0, 0x8F / 255.0,
                              0xFF / 255.0, 0x91 / 255.0, 0x57 / 255.0 };
}

/* Bakes the 270° sweep gradient ONCE. Arc parameter t runs 0 at the start angle
 * (225°, bottom-left, y-up AppKit angles) clockwise over the top to 1 at -45°
 * (bottom-right). Pixels in the 90° bottom gap snap to the nearest end colour
 * so the round caps never show a seam. */
static CGImageRef mp_bake_arc_gradient(MPArcPalette palette) {
    const int W = MP_ARC_IMAGE_PX, H = MP_ARC_IMAGE_PX;
    mp_arc_colors_t c = mp_arc_palette_colors(palette);

    CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGContextRef ctx = CGBitmapContextCreate(NULL, W, H, 8, (size_t)W * 4, cs,
                                             kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big);
    CGColorSpaceRelease(cs);
    if (!ctx) return NULL;

    uint8_t *px = (uint8_t *)CGBitmapContextGetData(ctx);
    size_t stride = CGBitmapContextGetBytesPerRow(ctx);
    const double cx = W * 0.5, cy = H * 0.5;

    for (int row = 0; row < H; row++) {
        /* Bitmap row 0 is the TOP of the resulting image; convert to y-up. */
        double y = (double)(H - 1 - row) + 0.5 - cy;
        uint8_t *line = px + (size_t)row * stride;
        for (int col = 0; col < W; col++) {
            double x = (double)col + 0.5 - cx;
            double deg = atan2(y, x) * (180.0 / M_PI);         /* -180..180, CCW */
            double d = fmod(225.0 - deg + 720.0, 360.0);        /* clockwise distance from start */
            double t;
            if (d <= 270.0)      t = d / 270.0;
            else if (d <= 315.0) t = 1.0;                       /* just past the end cap */
            else                 t = 0.0;                       /* just before the start cap */

            uint8_t *p = line + (size_t)col * 4;
            p[0] = (uint8_t)lround((c.r0 + (c.r1 - c.r0) * t) * 255.0);
            p[1] = (uint8_t)lround((c.g0 + (c.g1 - c.g0) * t) * 255.0);
            p[2] = (uint8_t)lround((c.b0 + (c.b1 - c.b0) * t) * 255.0);
            p[3] = 255;
        }
    }

    CGImageRef img = CGBitmapContextCreateImage(ctx);
    CGContextRelease(ctx);
    return img;
}

static CGImageRef mp_arc_gradient_image(MPArcPalette palette) {
    static CGImageRef cache[2];
    static dispatch_once_t once[2];
    int idx = palette == MPArcPaletteMemory ? 1 : 0;
    dispatch_once(&once[idx], ^{ cache[idx] = mp_bake_arc_gradient((MPArcPalette)idx); });
    return cache[idx];
}

@implementation MPArcGaugeView {
    MPArcPalette _palette;
    CAShapeLayer *_trackLayer;
    CALayer *_gradientLayer;
    CAShapeLayer *_maskLayer;
    CATextLayer *_centerLayer;
    CATextLayer *_subLayer;

    NSDictionary *_centerAttrs;
    NSDictionary *_subAttrs;
    NSFont *_centerFont;
    NSFont *_subFont;
    CGFloat _fontSizeForWidth;

    char _lastCenter[64];
    char _lastSub[64];
    double _lastStrokeEnd;
    CGSize _lastLayoutSize;
}

static const CGFloat kArcLineWidth = 6.5;

- (instancetype)initWithFrame:(NSRect)frame {
    return [self initWithFrame:frame palette:MPArcPaletteCPU];
}

- (instancetype)initWithCoder:(NSCoder *)coder {
    if ((self = [super initWithCoder:coder])) {
        [self commonInitWithPalette:MPArcPaletteCPU];
    }
    return self;
}

- (instancetype)initWithFrame:(NSRect)frame palette:(MPArcPalette)palette {
    if ((self = [super initWithFrame:frame])) {
        [self commonInitWithPalette:palette];
    }
    return self;
}

- (void)commonInitWithPalette:(MPArcPalette)palette {
    _palette = palette;
    _lastStrokeEnd = 0.015;
    _lastCenter[0] = '\0';
    _lastSub[0] = '\0';
    self.wantsLayer = YES;
    self.layerContentsRedrawPolicy = NSViewLayerContentsRedrawNever;

    _trackLayer = [CAShapeLayer layer];
    _trackLayer.fillColor = NULL;
    _trackLayer.strokeColor = mp_white(0.10);
    _trackLayer.lineWidth = kArcLineWidth;
    _trackLayer.lineCap = kCALineCapRound;
    _trackLayer.contentsScale = MPViewScale(self);

    _maskLayer = [CAShapeLayer layer];
    _maskLayer.fillColor = NULL;
    _maskLayer.strokeColor = CGColorGetConstantColor(kCGColorBlack);
    _maskLayer.lineWidth = kArcLineWidth;
    _maskLayer.lineCap = kCALineCapRound;
    _maskLayer.strokeStart = 0.0;
    _maskLayer.strokeEnd = _lastStrokeEnd;
    _maskLayer.contentsScale = MPViewScale(self);

    _gradientLayer = [CALayer layer];
    _gradientLayer.contents = (__bridge id)mp_arc_gradient_image(palette);
    _gradientLayer.contentsGravity = kCAGravityResize;
    _gradientLayer.contentsScale = MPViewScale(self);
    _gradientLayer.mask = _maskLayer;

    _centerLayer = [CATextLayer layer];
    _centerLayer.alignmentMode = kCAAlignmentCenter;
    _centerLayer.contentsScale = MPViewScale(self);
    _centerLayer.truncationMode = kCATruncationNone;

    _subLayer = [CATextLayer layer];
    _subLayer.alignmentMode = kCAAlignmentCenter;
    _subLayer.contentsScale = MPViewScale(self);
    _subLayer.truncationMode = kCATruncationEnd;

    [self.layer addSublayer:_trackLayer];
    [self.layer addSublayer:_gradientLayer];
    [self.layer addSublayer:_centerLayer];
    [self.layer addSublayer:_subLayer];

    [self rebuildFontsIfNeeded];
    [self layoutGaugeLayers];
}

- (BOOL)isFlipped { return NO; }
- (BOOL)wantsUpdateLayer { return YES; }
- (void)updateLayer {}

- (void)rebuildFontsIfNeeded {
    CGFloat side = MIN(self.bounds.size.width, self.bounds.size.height);
    if (side <= 0) side = 56;
    CGFloat size = round(side * 0.25 * 2.0) / 2.0;
    if (_centerFont && size == _fontSizeForWidth) return;
    _fontSizeForWidth = size;

    _centerFont = mp_rounded_mono_font(size, NSFontWeightBold);
    _subFont = [NSFont systemFontOfSize:8.5 weight:NSFontWeightMedium];
    _centerAttrs = @{
        NSFontAttributeName: _centerFont,
        (__bridge NSString *)kCTForegroundColorAttributeName: (__bridge id)mp_white(1.0),
    };
    _subAttrs = @{
        NSFontAttributeName: _subFont,
        (__bridge NSString *)kCTForegroundColorAttributeName: (__bridge id)mp_white(0.55),
    };

    /* Re-render cached strings with new font metrics. */
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    _centerLayer.string = [[NSAttributedString alloc] initWithString:[NSString stringWithUTF8String:_lastCenter] ?: @""
                                                          attributes:_centerAttrs];
    _subLayer.string = [[NSAttributedString alloc] initWithString:[NSString stringWithUTF8String:_lastSub] ?: @""
                                                       attributes:_subAttrs];
    [CATransaction commit];
}

- (void)setFrameSize:(NSSize)newSize {
    [super setFrameSize:newSize];
    [self rebuildFontsIfNeeded];
    [self layoutGaugeLayers];
}

- (void)layout {
    [super layout];
    [self layoutGaugeLayers];
}

- (void)layoutGaugeLayers {
    CGRect b = self.bounds;
    BOOL sizeChanged = !CGSizeEqualToSize(b.size, _lastLayoutSize);

    [CATransaction begin];
    [CATransaction setDisableActions:YES];

    if (sizeChanged) {
        _lastLayoutSize = b.size;
        CGFloat side = MIN(b.size.width, b.size.height);
        CGRect square = CGRectMake(CGRectGetMidX(b) - side * 0.5, CGRectGetMidY(b) - side * 0.5, side, side);
        CGFloat radius = MAX(1.0, side * 0.5 - kArcLineWidth * 0.5 - 0.5);

        /* 270° open arc: 225° (bottom-left) clockwise over the top to -45° (bottom-right). */
        CGMutablePathRef arc = CGPathCreateMutable();
        CGPathAddArc(arc, NULL, side * 0.5, side * 0.5, radius,
                     (CGFloat)(225.0 * M_PI / 180.0), (CGFloat)(-45.0 * M_PI / 180.0), true);

        _trackLayer.frame = square;
        _trackLayer.path = arc;
        _gradientLayer.frame = square;
        _maskLayer.frame = CGRectMake(0, 0, side, side);
        _maskLayer.path = arc;
        CGPathRelease(arc);
    }

    /* Stack centre text + optional subtext (v1: VStack spacing 1, offset y +1 down). */
    CGFloat h1 = mp_line_height(_centerFont);
    BOOL hasSub = _lastSub[0] != '\0';
    CGFloat h2 = hasSub ? mp_line_height(_subFont) : 0;
    CGFloat total = h1 + (hasSub ? 1.0 + h2 : 0);
    CGFloat top = round(CGRectGetMidY(b) + total * 0.5 - 1.0);
    CGFloat textW = b.size.width;
    _centerLayer.frame = CGRectMake(b.origin.x, top - h1, textW, h1);
    _subLayer.frame = CGRectMake(b.origin.x, top - h1 - 1.0 - h2, textW, h2);
    _subLayer.hidden = !hasSub;

    [CATransaction commit];
}

- (void)updateProgress:(double)progress
            centerText:(const char *)centerText
         centerSubtext:(const char *)centerSubtext
              animated:(BOOL)animated {
    double end = mp_clampd(progress, 0.015, 1.0);

    BOOL centerChanged = mp_cstr_update(_lastCenter, sizeof(_lastCenter), centerText);
    BOOL hadSub = _lastSub[0] != '\0';
    BOOL subChanged = mp_cstr_update(_lastSub, sizeof(_lastSub), centerSubtext);
    BOOL strokeChanged = fabs(end - _lastStrokeEnd) >= 0.0005;

    if (!centerChanged && !subChanged && !strokeChanged) return; /* zero allocations */

    if (strokeChanged) {
        _lastStrokeEnd = end;
        [CATransaction begin];
        if (animated) {
            [CATransaction setAnimationDuration:0.18];
            [CATransaction setAnimationTimingFunction:
                [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseOut]];
        } else {
            [CATransaction setDisableActions:YES];
        }
        _maskLayer.strokeEnd = (CGFloat)end;
        [CATransaction commit];
    }

    if (centerChanged || subChanged) {
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        if (centerChanged) {
            NSString *s = [NSString stringWithUTF8String:_lastCenter] ?: @"";
            _centerLayer.string = [[NSAttributedString alloc] initWithString:s attributes:_centerAttrs];
        }
        if (subChanged) {
            NSString *s = [NSString stringWithUTF8String:_lastSub] ?: @"";
            _subLayer.string = [[NSAttributedString alloc] initWithString:s attributes:_subAttrs];
        }
        [CATransaction commit];
        BOOL hasSub = _lastSub[0] != '\0';
        if (hasSub != hadSub) [self layoutGaugeLayers];
    }
}

@end

/* ========================================================================== */
/* MPSparklineView                                                             */
/* ========================================================================== */

#define MP_SPARK_MAX_POINTS 32

@implementation MPSparklineView {
    CAShapeLayer *_lineLayer;
    CAGradientLayer *_fillLayer;
    CAShapeLayer *_fillMask;

    float _lastValues[MP_SPARK_MAX_POINTS];
    uint8_t _lastCount;
    double _lastCeiling;
    CGSize _lastSize;
    BOOL _hasData;
}

- (instancetype)initWithFrame:(NSRect)frame {
    return [self initWithFrame:frame
                     lineColor:[NSColor whiteColor]
                  topFillColor:[NSColor colorWithWhite:1.0 alpha:0.25]
               bottomFillColor:[NSColor colorWithWhite:1.0 alpha:0.0]];
}

- (instancetype)initWithFrame:(NSRect)frame
                    lineColor:(NSColor *)lineColor
                 topFillColor:(NSColor *)topFillColor
              bottomFillColor:(NSColor *)bottomFillColor {
    if ((self = [super initWithFrame:frame])) {
        self.wantsLayer = YES;
        self.layerContentsRedrawPolicy = NSViewLayerContentsRedrawNever;

        _fillMask = [CAShapeLayer layer];
        _fillMask.fillColor = CGColorGetConstantColor(kCGColorBlack);
        _fillMask.strokeColor = NULL;
        _fillMask.contentsScale = MPViewScale(self);

        _fillLayer = [CAGradientLayer layer];
        _fillLayer.colors = @[ (__bridge id)topFillColor.CGColor, (__bridge id)bottomFillColor.CGColor ];
        _fillLayer.startPoint = CGPointMake(0.5, 1.0); /* top (y-up layer space) */
        _fillLayer.endPoint = CGPointMake(0.5, 0.0);   /* bottom */
        _fillLayer.contentsScale = MPViewScale(self);
        _fillLayer.mask = _fillMask;

        _lineLayer = [CAShapeLayer layer];
        _lineLayer.fillColor = NULL;
        _lineLayer.strokeColor = lineColor.CGColor;
        _lineLayer.lineWidth = 1.5;
        _lineLayer.lineCap = kCALineCapRound;
        _lineLayer.lineJoin = kCALineJoinRound;
        _lineLayer.contentsScale = MPViewScale(self);

        [self.layer addSublayer:_fillLayer];
        [self.layer addSublayer:_lineLayer];
        [self layoutSparkLayers];
    }
    return self;
}

- (BOOL)wantsUpdateLayer { return YES; }
- (void)updateLayer {}

- (void)setFrameSize:(NSSize)newSize {
    [super setFrameSize:newSize];
    [self layoutSparkLayers];
}

- (void)layoutSparkLayers {
    CGRect b = self.bounds;
    if (CGSizeEqualToSize(b.size, _lastSize)) return;
    _lastSize = b.size;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    _fillLayer.frame = b;
    _fillMask.frame = CGRectMake(0, 0, b.size.width, b.size.height);
    _lineLayer.frame = b;
    [CATransaction commit];
    if (_hasData) [self rebuildPathFromCache];
}

- (void)updateRingBuffer:(const float *)buf
                  length:(uint8_t)len
                    head:(uint8_t)head
                   count:(uint8_t)count
                maxValue:(double)maxValue {
    if (!buf) count = 0;
    if (count > len) count = len;
    uint8_t n = count > MP_SPARK_MAX_POINTS ? MP_SPARK_MAX_POINTS : count;
    uint8_t skip = (uint8_t)(count - n); /* keep the newest samples */

    float vals[MP_SPARK_MAX_POINTS];
    float vmax = 0.0f;
    for (uint8_t i = 0; i < n; i++) {
        vals[i] = mp_ring_at(buf, len, head, count, (uint8_t)(skip + i));
        if (vals[i] > vmax) vmax = vals[i];
    }
    double ceiling = maxValue > 0 ? maxValue : (double)vmax;
    if (ceiling < 1.0) ceiling = 1.0;

    if (_hasData && n == _lastCount && ceiling == _lastCeiling &&
        memcmp(vals, _lastValues, sizeof(float) * n) == 0) {
        return; /* data unchanged: skip path rebuild entirely */
    }

    memcpy(_lastValues, vals, sizeof(float) * n);
    _lastCount = n;
    _lastCeiling = ceiling;
    _hasData = YES;
    [self rebuildPathFromCache];
}

- (void)rebuildPathFromCache {
    CGFloat w = self.bounds.size.width, h = self.bounds.size.height;
    uint8_t n = _lastCount;

    [CATransaction begin];
    [CATransaction setDisableActions:YES];

    if (n < 1 || w <= 4 || h <= 4) {
        _lineLayer.path = NULL;
        _fillMask.path = NULL;
        [CATransaction commit];
        return;
    }

    CGPoint pts[MP_SPARK_MAX_POINTS];
    uint8_t drawN = n;
    if (n == 1) {
        double norm = mp_clampd((double)_lastValues[0] / _lastCeiling, 0.0, 1.0);
        CGFloat y = 1.5 + (CGFloat)norm * (h - 3.0);
        pts[0] = CGPointMake(0.0, y);
        pts[1] = CGPointMake(w, y);
        drawN = 2;
    } else {
        for (uint8_t i = 0; i < n; i++) {
            double norm = mp_clampd((double)_lastValues[i] / _lastCeiling, 0.0, 1.0);
            pts[i].x = w * (CGFloat)i / (CGFloat)(n - 1);
            pts[i].y = 1.5 + (CGFloat)norm * (h - 3.0); /* y-up */
        }
    }

    CGMutablePathRef line = CGPathCreateMutable();
    CGMutablePathRef area = CGPathCreateMutable();
    CGPathMoveToPoint(line, NULL, pts[0].x, pts[0].y);
    CGPathMoveToPoint(area, NULL, pts[0].x, 0);
    CGPathAddLineToPoint(area, NULL, pts[0].x, pts[0].y);
    for (uint8_t i = 1; i < drawN; i++) {
        CGPoint p = pts[i - 1], c = pts[i];
        CGFloat mx = (p.x + c.x) * 0.5;
        CGPathAddCurveToPoint(line, NULL, mx, p.y, mx, c.y, c.x, c.y);
        CGPathAddCurveToPoint(area, NULL, mx, p.y, mx, c.y, c.x, c.y);
    }
    CGPathAddLineToPoint(area, NULL, pts[drawN - 1].x, 0);
    CGPathCloseSubpath(area);

    _lineLayer.path = line;
    _fillMask.path = area;
    CGPathRelease(line);
    CGPathRelease(area);

    [CATransaction commit];
}

@end

/* ========================================================================== */
/* MPGradientBarView                                                           */
/* ========================================================================== */

@implementation MPGradientBarView {
    CALayer *_trackLayer;
    CAGradientLayer *_fillLayer;
    NSColor *_startColor;
    NSColor *_endColor;
    double _fraction;
    CGSize _lastSize;
}

- (instancetype)initWithFrame:(NSRect)frame {
    return [self initWithFrame:frame
                    startColor:[NSColor colorWithSRGBRed:0.22 green:0.84 blue:0.95 alpha:1]
                      endColor:[NSColor colorWithSRGBRed:0.22 green:0.87 blue:0.57 alpha:1]];
}

- (instancetype)initWithFrame:(NSRect)frame
                   startColor:(NSColor *)startColor
                     endColor:(NSColor *)endColor {
    if ((self = [super initWithFrame:frame])) {
        self.wantsLayer = YES;
        self.layerContentsRedrawPolicy = NSViewLayerContentsRedrawNever;
        _fraction = 0.02;

        _trackLayer = [CALayer layer];
        _trackLayer.backgroundColor = mp_white(0.10);
        _trackLayer.contentsScale = MPViewScale(self);

        _fillLayer = [CAGradientLayer layer];
        _fillLayer.startPoint = CGPointMake(0.0, 0.5);
        _fillLayer.endPoint = CGPointMake(1.0, 0.5);
        _fillLayer.anchorPoint = CGPointMake(0.0, 0.5);
        _fillLayer.masksToBounds = YES;
        _fillLayer.contentsScale = MPViewScale(self);

        [self.layer addSublayer:_trackLayer];
        [self.layer addSublayer:_fillLayer];

        [self setStartColor:startColor endColor:endColor];
        [self layoutBar:NO];
    }
    return self;
}

- (BOOL)wantsUpdateLayer { return YES; }
- (void)updateLayer {}

- (void)setFrameSize:(NSSize)newSize {
    [super setFrameSize:newSize];
    if (!CGSizeEqualToSize(newSize, _lastSize)) [self layoutBar:NO];
}

- (void)setStartColor:(NSColor *)startColor endColor:(NSColor *)endColor {
    if ([startColor isEqual:_startColor] && [endColor isEqual:_endColor]) return;
    _startColor = startColor;
    _endColor = endColor;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    _fillLayer.colors = @[ (__bridge id)startColor.CGColor, (__bridge id)endColor.CGColor ];
    [CATransaction commit];
}

- (CGFloat)fillWidthForBounds:(CGRect)b {
    CGFloat h = b.size.height;
    return MAX(h, b.size.width * (CGFloat)_fraction);
}

- (void)layoutBar:(BOOL)animated {
    CGRect b = self.bounds;
    _lastSize = b.size;
    CGFloat h = b.size.height;
    CGFloat radius = h * 0.5;

    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    _trackLayer.frame = b;
    _trackLayer.cornerRadius = radius;
    _fillLayer.cornerRadius = radius;
    _fillLayer.position = CGPointMake(b.origin.x, CGRectGetMidY(b));
    [CATransaction commit];

    [CATransaction begin];
    if (animated) {
        [CATransaction setAnimationDuration:0.4];
        [CATransaction setAnimationTimingFunction:
            [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseOut]];
    } else {
        [CATransaction setDisableActions:YES];
    }
    _fillLayer.bounds = CGRectMake(0, 0, [self fillWidthForBounds:b], h);
    [CATransaction commit];
}

- (void)updateFraction:(double)fraction animated:(BOOL)animated {
    double f = mp_clampd(fraction, 0.02, 1.0);
    if (fabs(f - _fraction) < 0.0005) return;
    _fraction = f;

    CGRect b = self.bounds;
    [CATransaction begin];
    if (animated) {
        [CATransaction setAnimationDuration:0.4];
        [CATransaction setAnimationTimingFunction:
            [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseOut]];
    } else {
        [CATransaction setDisableActions:YES];
    }
    _fillLayer.bounds = CGRectMake(0, 0, [self fillWidthForBounds:b], b.size.height);
    [CATransaction commit];
}

@end

/* ========================================================================== */
/* MPMemoryBreakdownView                                                       */
/* ========================================================================== */

@implementation MPMemoryBreakdownView {
    CALayer *_trackLayer;
    CALayer *_segments[4];
    CGFloat _lastWidths[4];
    CGSize _lastSize;
    double _fractions[4];
}

- (instancetype)initWithFrame:(NSRect)frame {
    if ((self = [super initWithFrame:frame])) {
        self.wantsLayer = YES;
        self.layerContentsRedrawPolicy = NSViewLayerContentsRedrawNever;

        _trackLayer = [CALayer layer];
        _trackLayer.backgroundColor = mp_white(0.08);
        _trackLayer.masksToBounds = YES;
        _trackLayer.contentsScale = MPViewScale(self);
        [self.layer addSublayer:_trackLayer];

        CGColorRef colors[4] = {
            mp_rgb(0.56, 0.39, 0.99, 1.0),  /* App: violet          */
            mp_rgb(0.99, 0.45, 0.56, 1.0),  /* Wired: coral-pink    */
            mp_rgb(0.98, 0.72, 0.22, 1.0),  /* Compressed: amber    */
            mp_rgb(0.22, 0.74, 0.97, 0.55), /* Cached: sky-cyan     */
        };
        for (int i = 0; i < 4; i++) {
            CALayer *seg = [CALayer layer];
            seg.backgroundColor = colors[i];
            seg.cornerRadius = 2.0;
            seg.anchorPoint = CGPointZero;
            seg.hidden = YES;
            seg.contentsScale = MPViewScale(self);
            [_trackLayer addSublayer:seg];
            _segments[i] = seg;
            _lastWidths[i] = -1;
        }
        [self layoutSegmentsForce:YES];
    }
    return self;
}

- (BOOL)wantsUpdateLayer { return YES; }
- (void)updateLayer {}

- (void)setFrameSize:(NSSize)newSize {
    [super setFrameSize:newSize];
    if (!CGSizeEqualToSize(newSize, _lastSize)) [self layoutSegmentsForce:YES];
}

- (void)layoutSegmentsForce:(BOOL)force {
    CGRect b = self.bounds;
    BOOL sizeChanged = !CGSizeEqualToSize(b.size, _lastSize);
    _lastSize = b.size;

    const CGFloat inset = 1.0, spacing = 1.5;
    CGFloat innerW = MAX(0, b.size.width - inset * 2);
    CGFloat innerH = MAX(0, b.size.height - inset * 2);

    CGFloat widths[4];
    BOOL changed = force || sizeChanged;
    for (int i = 0; i < 4; i++) {
        widths[i] = _fractions[i] > 0.005 ? MAX(3.0, round(innerW * (CGFloat)_fractions[i] * 2.0) / 2.0) : 0;
        if (widths[i] != _lastWidths[i]) changed = YES;
    }
    if (!changed) return;

    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    if (force || sizeChanged) {
        _trackLayer.frame = b;
        _trackLayer.cornerRadius = b.size.height * 0.5;
    }
    CGFloat x = inset;
    for (int i = 0; i < 4; i++) {
        CALayer *seg = _segments[i];
        _lastWidths[i] = widths[i];
        if (widths[i] <= 0 || x >= inset + innerW) {
            seg.hidden = YES;
            continue;
        }
        CGFloat w = MIN(widths[i], inset + innerW - x);
        seg.hidden = NO;
        seg.bounds = CGRectMake(0, 0, w, innerH);
        seg.position = CGPointMake(x, inset);
        x += w + spacing;
    }
    [CATransaction commit];
}

- (void)updateWithMemory:(const mp_memory_t *)mem {
    if (!mem) return;
    double total = mem->total_bytes > 0 ? (double)mem->total_bytes : 1.0;
    _fractions[0] = (double)mem->app_bytes / total;
    _fractions[1] = (double)mem->wired_bytes / total;
    _fractions[2] = (double)mem->compressed_bytes / total;
    _fractions[3] = (double)mem->cached_bytes / total;
    [self layoutSegmentsForce:NO];
}

@end

/* ========================================================================== */
/* MPGlassIconButton                                                           */
/* ========================================================================== */

@implementation MPGlassIconButton {
    CALayer *_circleLayer;
    NSImageView *_imageView;
    NSTrackingArea *_trackingArea;
    NSString *_symbolName;
    BOOL _hovered;
    BOOL _pressed;
}

static NSImageSymbolConfiguration *mp_button_symbol_config(void) {
    static NSImageSymbolConfiguration *cfg;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        cfg = [NSImageSymbolConfiguration configurationWithPointSize:11 weight:NSFontWeightSemibold];
    });
    return cfg;
}

- (instancetype)initWithFrame:(NSRect)frame {
    return [self initWithFrame:frame symbolName:@"circle" tooltip:@""];
}

- (instancetype)initWithFrame:(NSRect)frame
                   symbolName:(NSString *)symbolName
                      tooltip:(NSString *)tooltip {
    if ((self = [super initWithFrame:frame])) {
        self.wantsLayer = YES;
        self.layerContentsRedrawPolicy = NSViewLayerContentsRedrawNever;
        _activeColor = [NSColor colorWithSRGBRed:0.36 green:0.78 blue:1.0 alpha:1.0];

        _circleLayer = [CALayer layer];
        _circleLayer.borderWidth = 0.6;
        _circleLayer.contentsScale = MPViewScale(self);
        [self.layer addSublayer:_circleLayer];

        _imageView = [[NSImageView alloc] initWithFrame:NSZeroRect];
        _imageView.imageScaling = NSImageScaleNone;
        _imageView.imageAlignment = NSImageAlignCenter;
        _imageView.editable = NO;
        [self addSubview:_imageView];

        [self setSymbolName:symbolName tooltip:tooltip];
        [self layoutButton];
        [self refreshAppearance];
    }
    return self;
}

- (BOOL)wantsUpdateLayer { return YES; }
- (void)updateLayer {}
- (BOOL)mouseDownCanMoveWindow { return NO; }
- (BOOL)acceptsFirstMouse:(NSEvent *)event { return YES; }

/* Clicks land on the button itself, never on the inner image view. */
- (NSView *)hitTest:(NSPoint)point {
    NSView *hit = [super hitTest:point];
    return hit ? self : nil;
}

- (void)setFrameSize:(NSSize)newSize {
    [super setFrameSize:newSize];
    [self layoutButton];
}

- (void)layoutButton {
    CGRect b = self.bounds;
    CGFloat side = MIN(24.0, MIN(b.size.width, b.size.height));
    CGRect circle = CGRectMake(round(CGRectGetMidX(b) - side * 0.5), round(CGRectGetMidY(b) - side * 0.5), side, side);
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    _circleLayer.frame = circle;
    _circleLayer.cornerRadius = side * 0.5;
    [CATransaction commit];
    _imageView.frame = NSRectFromCGRect(circle);
}

- (void)setSymbolName:(NSString *)symbolName tooltip:(NSString *)tooltip {
    if (![symbolName isEqualToString:_symbolName]) {
        _symbolName = [symbolName copy];
        NSImage *img = [NSImage imageWithSystemSymbolName:symbolName accessibilityDescription:tooltip];
        img = [img imageWithSymbolConfiguration:mp_button_symbol_config()];
        if (img) img.template = YES;
        _imageView.image = img;
    }
    if (![tooltip isEqualToString:self.toolTip]) {
        self.toolTip = tooltip;
        self.accessibilityLabel = tooltip;
    }
}

- (void)setActive:(BOOL)active {
    if (_active == active) return;
    _active = active;
    [self refreshAppearance];
}

- (void)setActiveColor:(NSColor *)activeColor {
    _activeColor = activeColor ?: [NSColor colorWithSRGBRed:0.36 green:0.78 blue:1.0 alpha:1.0];
    if (_active) [self refreshAppearance];
}

/* The dashboard around the button decides: its theme can be high contrast
 * without the system option. A button built later learns it on arrival. */
- (BOOL)highContrast {
    for (NSView *v = self.superview; v; v = v.superview)
        if ([v isKindOfClass:MPDashboardView.class]) return ((MPDashboardView *)v).effectiveTheme == MPGlassThemeHighContrast;
    return NO;
}

- (void)viewDidMoveToWindow {
    [super viewDidMoveToWindow];
    if (self.window) [self refreshAppearance];
}

- (void)refreshAppearance {
    const BOOL solid = [self highContrast];
    NSColor *tint;
    CGColorRef fill, border;
    if (_active) {
        tint = _activeColor;
        fill = [_activeColor colorWithAlphaComponent:0.18].CGColor;
        border = [_activeColor colorWithAlphaComponent:solid ? 1.0 : 0.45].CGColor;
    } else {
        BOOL lit = _hovered || _pressed;
        tint = [NSColor colorWithWhite:1.0 alpha:lit ? 0.95 : solid ? 0.86 : 0.68];
        fill = mp_white(_pressed ? 0.20 : (_hovered ? 0.14 : 0.07));
        border = mp_white(solid ? 0.60 : 0.10);
    }
    [CATransaction begin];
    if (MPDashboardView.reduceMotion()) [CATransaction setDisableActions:YES];
    else [CATransaction setAnimationDuration:0.12];
    _circleLayer.borderWidth = solid ? 1.0 : 0.6;
    _circleLayer.backgroundColor = fill;
    _circleLayer.borderColor = border;
    [CATransaction commit];
    _imageView.contentTintColor = tint;
}

#pragma mark Hover tracking

- (void)updateTrackingAreas {
    if (_trackingArea) [self removeTrackingArea:_trackingArea];
    _trackingArea = [[NSTrackingArea alloc] initWithRect:NSZeroRect
                                                 options:NSTrackingMouseEnteredAndExited |
                                                         NSTrackingActiveAlways |
                                                         NSTrackingInVisibleRect
                                                   owner:self
                                                userInfo:nil];
    [self addTrackingArea:_trackingArea];
    [super updateTrackingAreas];
}

- (void)mouseEntered:(NSEvent *)event {
    _hovered = YES;
    [self refreshAppearance];
}

- (void)mouseExited:(NSEvent *)event {
    _hovered = NO;
    _pressed = NO;
    [self refreshAppearance];
}

#pragma mark Click handling

- (void)mouseDown:(NSEvent *)event {
    _pressed = YES;
    [self refreshAppearance];
}

- (void)mouseDragged:(NSEvent *)event {
    NSPoint p = [self convertPoint:event.locationInWindow fromView:nil];
    BOOL inside = NSPointInRect(p, self.bounds);
    if (inside != _pressed) {
        _pressed = inside;
        [self refreshAppearance];
    }
}

- (void)mouseUp:(NSEvent *)event {
    NSPoint p = [self convertPoint:event.locationInWindow fromView:nil];
    BOOL inside = NSPointInRect(p, self.bounds);
    _pressed = NO;
    [self refreshAppearance];
    if (inside && self.onClick) self.onClick();
}

@end
