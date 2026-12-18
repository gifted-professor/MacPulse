#import <AppKit/AppKit.h>
#import <QuartzCore/QuartzCore.h>
#include "../core/mp_core.h"

NS_ASSUME_NONNULL_BEGIN

/* AppKit manages view backing layers. Explicit drawing layers, including
   gradient masks and text, must follow the receiving window separately. */
extern void MPUpdateDrawingScale(NSView *view);
@interface MPGaugeView : NSView
@end

typedef NS_ENUM(NSInteger, MPArcPalette) {
    MPArcPaletteCPU = 0,     /* coral-pink -> warm tangerine */
    MPArcPaletteMemory = 1,  /* electric violet -> sky cyan  */
};

/* GPU-native arc gauge: pre-baked static 2x gradient CGImage masked by CAShapeLayer.strokeEnd.
 * ZERO CPU conic rasterization (argb32_shade_conic_RGB completely eliminated). */
@interface MPArcGaugeView : MPGaugeView
- (instancetype)initWithFrame:(NSRect)frame palette:(MPArcPalette)palette;
- (void)updateProgress:(double)progress
            centerText:(const char *)centerText
         centerSubtext:(const char *)centerSubtext
              animated:(BOOL)animated;
@end

/* Smooth cubic-bezier sparkline using direct CAShapeLayer + vertical CAGradientLayer mask. */
@interface MPSparklineView : MPGaugeView
- (instancetype)initWithFrame:(NSRect)frame
                    lineColor:(NSColor *)lineColor
                 topFillColor:(NSColor *)topFillColor
              bottomFillColor:(NSColor *)bottomFillColor;
- (void)updateRingBuffer:(const float *)buf
                  length:(uint8_t)len
                    head:(uint8_t)head
                   count:(uint8_t)count
                maxValue:(double)maxValue;
@end

/* Capsule progress bar with dynamic gradient colors for Disk / Compact pills. */
@interface MPGradientBarView : MPGaugeView
- (instancetype)initWithFrame:(NSRect)frame
                   startColor:(NSColor *)startColor
                     endColor:(NSColor *)endColor;
- (void)setStartColor:(NSColor *)startColor endColor:(NSColor *)endColor;
- (void)updateFraction:(double)fraction animated:(BOOL)animated;
@end

/* 4-segment stacked memory bar: App (violet), Wired (coral), Compressed (amber), Cached (cyan). */
@interface MPMemoryBreakdownView : MPGaugeView
- (void)updateWithMemory:(const mp_memory_t *)mem;
@end

/* Subtle circular glass hover icon button. */
@interface MPGlassIconButton : MPGaugeView
@property (nonatomic, assign) BOOL active;
@property (nonatomic, strong) NSColor *activeColor;
@property (nonatomic, copy, nullable) void (^onClick)(void);

- (instancetype)initWithFrame:(NSRect)frame
                   symbolName:(NSString *)symbolName
                      tooltip:(NSString *)tooltip;
- (void)setSymbolName:(NSString *)symbolName tooltip:(NSString *)tooltip;
@end

NS_ASSUME_NONNULL_END
