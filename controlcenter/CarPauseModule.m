#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <ControlCenterUIKit/CCUIToggleModule.h>
#import "../shared/CPShared.h"
#import "../shared/CPGlyphs.h"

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
    int _reconnectingToken;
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
        notify_register_dispatch(kCPReconnectingNotification, &_reconnectingToken, dispatch_get_main_queue(), ^(int token) {
            [weakSelf CP_refresh];
        });
    }
    return self;
}

- (void)dealloc {
    notify_cancel(_stateToken);
    notify_cancel(_connectedToken);
    notify_cancel(_reconnectingToken);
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
    if (CPIsConnected()) return CPGlyphStateActive;
    return CPIsReconnecting() ? CPGlyphStateReconnecting : CPGlyphStateInactive;
}

// Control Center asks for both glyphs but does not always show the selected
// one: on iOS 16 a selected toggle can draw the normal glyph with the selected
// tint. Pausing also ends the CarPlay session straight away, so "connected"
// is already false by then. Both glyphs follow the full state, so the button
// shows the pause badge whichever one Control Center picks.
- (UIImage *)iconGlyph {
    return CPGlyph([self CP_state]);
}

- (UIImage *)selectedIconGlyph {
    return CPGlyph([self CP_state]);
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
        // Nothing to pause with no car connected. A tap then means "bring
        // CarPlay back": run the reconnect sequence and put the button back.
        notify_post(kCPReconnectNowNotification);
        dispatch_async(dispatch_get_main_queue(), ^{ [self CP_refresh]; });
        return;
    }
    notify_post(selected ? kCPPauseNotification : kCPResumeNotification);
}

@end
