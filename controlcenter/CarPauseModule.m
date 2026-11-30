#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <ControlCenterUIKit/CCUIToggleModule.h>
#import "../shared/CPShared.h"

typedef NS_ENUM(NSInteger, CPGlyphState) {
    CPGlyphStateInactive,   // no CarPlay session
    CPGlyphStateActive,     // CarPlay connected
    CPGlyphStatePaused,
};

// The glyph is drawn on a square canvas with the wheel at its exact center,
// so it sits in the middle of the tile. The status dot and the pause badge
// hang off the top right corner without moving the wheel.
static const CGFloat kCanvas = 34;
static const CGFloat kWheelRadius = 12;
static const CGFloat kStroke = 2.4;

static UIColor *CPOrange(void) { return [UIColor colorWithRed:1.0 green:0.624 blue:0.039 alpha:1]; }

static void CPDrawWheel(CGContextRef ctx, UIColor *color) {
    // Draw opaque inside a transparency layer and fade the layer as a whole,
    // so a dimmed wheel has no darker spots where strokes overlap.
    CGFloat alpha = 1;
    [color getWhite:NULL alpha:&alpha] || [color getRed:NULL green:NULL blue:NULL alpha:&alpha];
    UIColor *solid = [color colorWithAlphaComponent:1];
    CGContextSaveGState(ctx);
    CGContextSetAlpha(ctx, alpha);
    CGContextBeginTransparencyLayer(ctx, NULL);

    CGFloat c = kCanvas / 2;
    [solid setStroke];
    [solid setFill];

    UIBezierPath *rim = [UIBezierPath bezierPathWithArcCenter:CGPointMake(c, c) radius:kWheelRadius startAngle:0 endAngle:2 * M_PI clockwise:YES];
    rim.lineWidth = kStroke;
    [rim stroke];

    [[UIBezierPath bezierPathWithArcCenter:CGPointMake(c, c) radius:3.4 startAngle:0 endAngle:2 * M_PI clockwise:YES] fill];

    // A T: one bar across the hub, one spoke down to the rim.
    UIBezierPath *spokes = [UIBezierPath bezierPath];
    spokes.lineWidth = kStroke;
    spokes.lineCapStyle = kCGLineCapRound;
    [spokes moveToPoint:CGPointMake(c - kWheelRadius + 0.5, c)];
    [spokes addLineToPoint:CGPointMake(c + kWheelRadius - 0.5, c)];
    [spokes moveToPoint:CGPointMake(c, c)];
    [spokes addLineToPoint:CGPointMake(c, c + kWheelRadius - 0.5)];
    [spokes stroke];

    CGContextEndTransparencyLayer(ctx);
    CGContextRestoreGState(ctx);
}

// Punches a transparent ring into whatever is drawn, so a badge reads as
// sitting on top of the wheel.
static void CPCutCircle(CGContextRef ctx, CGPoint center, CGFloat radius) {
    CGContextSaveGState(ctx);
    CGContextSetBlendMode(ctx, kCGBlendModeClear);
    [[UIBezierPath bezierPathWithArcCenter:center radius:radius startAngle:0 endAngle:2 * M_PI clockwise:YES] fill];
    CGContextRestoreGState(ctx);
}

// A filled badge in the top right corner with a symbol knocked out of it.
// Everything is one color, so Control Center can tint it like its own glyphs.
static void CPDrawBadge(CGContextRef ctx, BOOL pause) {
    CGPoint center = CGPointMake(27.5, 6.5);
    CPCutCircle(ctx, center, 7.4);
    [UIColor.whiteColor setFill];
    [[UIBezierPath bezierPathWithArcCenter:center radius:6 startAngle:0 endAngle:2 * M_PI clockwise:YES] fill];

    CGContextSaveGState(ctx);
    CGContextSetBlendMode(ctx, kCGBlendModeClear);
    if (pause) {
        [[UIBezierPath bezierPathWithRoundedRect:CGRectMake(center.x - 2.6, center.y - 2.9, 1.9, 5.8) cornerRadius:0.7] fill];
        [[UIBezierPath bezierPathWithRoundedRect:CGRectMake(center.x + 0.7, center.y - 2.9, 1.9, 5.8) cornerRadius:0.7] fill];
    } else {
        UIBezierPath *play = [UIBezierPath bezierPath];
        [play moveToPoint:CGPointMake(center.x - 1.9, center.y - 3.1)];
        [play addLineToPoint:CGPointMake(center.x + 3.1, center.y)];
        [play addLineToPoint:CGPointMake(center.x - 1.9, center.y + 3.1)];
        [play closePath];
        [play fill];
    }
    CGContextRestoreGState(ctx);
}

static UIImage *CPGlyph(CPGlyphState state) {
    UIGraphicsImageRendererFormat *format = [UIGraphicsImageRendererFormat preferredFormat];
    format.opaque = NO;
    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:CGSizeMake(kCanvas, kCanvas) format:format];
    UIImage *image = [renderer imageWithActions:^(UIGraphicsImageRendererContext *rc) {
        CGContextRef ctx = rc.CGContext;
        switch (state) {
            case CPGlyphStateInactive:
                CPDrawWheel(ctx, [UIColor colorWithWhite:1 alpha:0.45]);
                break;
            case CPGlyphStateActive:
                CPDrawWheel(ctx, UIColor.whiteColor);
                CPDrawBadge(ctx, NO);
                break;
            case CPGlyphStatePaused:
                CPDrawWheel(ctx, UIColor.whiteColor);
                CPDrawBadge(ctx, YES);
                break;
        }
    }];
    // Template, so Control Center tints it the same way as its own glyphs:
    // white normally and orange while paused.
    return [image imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate];
}

@interface CarPauseModule : CCUIToggleModule
@end

@interface UIViewController (CPGlyphs)
- (void)setGlyphImage:(UIImage *)image;
- (void)setSelectedGlyphImage:(UIImage *)image;
- (void)reconfigureView;
@end

// The button's view controller, kept so its glyphs can be replaced when the
// state changes. Control Center creates it through the module, using
// -contentViewControllerForContext: on iOS 16 and later and
// -contentViewController before that. Only the one the base class really has
// is wrapped, so the module never claims a method it cannot back.
static __weak UIViewController *gButtonController;

static void CPWrapControllerFactory(Class cls) {
    Class base = class_getSuperclass(cls);

    SEL withContext = NSSelectorFromString(@"contentViewControllerForContext:");
    Method baseWithContext = class_getInstanceMethod(base, withContext);
    if (baseWithContext) {
        id (*original)(id, SEL, id) = (id (*)(id, SEL, id))method_getImplementation(baseWithContext);
        IMP wrapped = imp_implementationWithBlock(^id(id module, id context) {
            id controller = original(module, withContext, context);
            if ([controller isKindOfClass:UIViewController.class]) gButtonController = controller;
            return controller;
        });
        class_addMethod(cls, withContext, wrapped, method_getTypeEncoding(baseWithContext));
    }

    SEL plain = NSSelectorFromString(@"contentViewController");
    Method basePlain = class_getInstanceMethod(base, plain);
    if (basePlain) {
        id (*original)(id, SEL) = (id (*)(id, SEL))method_getImplementation(basePlain);
        IMP wrapped = imp_implementationWithBlock(^id(id module) {
            id controller = original(module, plain);
            if ([controller isKindOfClass:UIViewController.class]) gButtonController = controller;
            return controller;
        });
        class_addMethod(cls, plain, wrapped, method_getTypeEncoding(basePlain));
    }
}

@implementation CarPauseModule {
    int _stateToken;
    int _connectedToken;
}

+ (void)initialize {
    if (self == CarPauseModule.class) CPWrapControllerFactory(self);
}

- (instancetype)init {
    if ((self = [super init])) {
        __weak typeof(self) weakSelf = self;
        // Refresh when SpringBoard pauses or auto-resumes, and when the car
        // connects or disconnects.
        notify_register_dispatch(kCPStateNotification, &_stateToken, dispatch_get_main_queue(), ^(int token) {
            [weakSelf CP_refresh];
        });
        notify_register_dispatch(kCPConnectedNotification, &_connectedToken, dispatch_get_main_queue(), ^(int token) {
            [weakSelf CP_refresh];
        });
    }
    return self;
}

- (void)dealloc {
    notify_cancel(_stateToken);
    notify_cancel(_connectedToken);
}

// Control Center reads the glyph images once and caches them, so a change of
// state alone does not redraw the button. Hand the new images to the button's
// view controller directly, then let it reconfigure.
- (void)CP_refresh {
    @try {
        [self refreshState];
        UIViewController *controller = gButtonController;
        if (!controller) return;
        if ([controller respondsToSelector:@selector(setGlyphImage:)]) [controller setGlyphImage:[self iconGlyph]];
        if ([controller respondsToSelector:@selector(setSelectedGlyphImage:)]) [controller setSelectedGlyphImage:[self selectedIconGlyph]];
        if ([controller respondsToSelector:@selector(reconfigureView)]) [controller reconfigureView];
    } @catch (NSException *e) {
        NSLog(@"[CarPause] refresh failed: %@", e);
    }
}

- (CPGlyphState)CP_state {
    if (CPIsPaused()) return CPGlyphStatePaused;
    return CPIsConnected() ? CPGlyphStateActive : CPGlyphStateInactive;
}

// Control Center asks for both glyphs and shows one based on isSelected.
// Selected means paused; unselected shows active or inactive.
- (UIImage *)iconGlyph {
    CPGlyphState state = [self CP_state];
    return CPGlyph(state == CPGlyphStatePaused ? CPGlyphStateInactive : state);
}

- (UIImage *)selectedIconGlyph {
    return CPGlyph(CPGlyphStatePaused);
}

- (UIColor *)selectedColor {
    return CPOrange();
}

- (BOOL)isSelected {
    return CPIsPaused();
}

- (void)setSelected:(BOOL)selected {
    // CCUIToggleModule has no setSelected: of its own, so never call super.
    // The button redraws from isSelected once SpringBoard posts the new state.
    if (selected && !CPIsConnected()) {
        // Nothing to pause with no car connected; put the button back.
        dispatch_async(dispatch_get_main_queue(), ^{ [self CP_refresh]; });
        return;
    }
    notify_post(selected ? kCPPauseNotification : kCPResumeNotification);
}

@end
