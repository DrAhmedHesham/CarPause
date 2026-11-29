// CarPause core.
//
// Pausing reuses the switch iOS already has for the Screen Time "CarPlay"
// restriction. While paused, CarKit reports CarPlay as not allowed, so carkitd
// cancels its session requests and stops wireless reconnection, and
// bluetoothd / iaptransportd stop offering CarPlay to the car. Resuming flips
// it back and the car reconnects on its own. Wi-Fi and Bluetooth stay on.
//
// SpringBoard owns the state and the auto-resume timer. The daemons only read
// it. Nothing here touches the classes CarHub hooks.

#import <Foundation/Foundation.h>
#import <substrate.h>
#include <dlfcn.h>
#include <mach-o/dyld.h>
#import "../shared/CPShared.h"

#define CPLog(fmt, ...) NSLog(@"[CarPause] " fmt, ##__VA_ARGS__)

@interface CRCarKitServiceAgent : NSObject
- (id)sessionStatus;
- (void)handleCarPlayAllowedDidChange;
- (void)_dismissReconnectionEnableWiFiAlertExceptForVehicle:(id)vehicle;
@end

static NSString *CPExecutableName(void) {
    char path[1024];
    uint32_t size = sizeof(path);
    if (_NSGetExecutablePath(path, &size) != 0) return @"";
    return [[NSString stringWithUTF8String:path] lastPathComponent] ?: @"";
}

#pragma mark - CarKit, in every injected daemon

// The exported C check. Its arguments are unknown across versions, so pass the
// first two registers through untouched.
static BOOL (*orig_CRIsCarPlayAllowed)(void *, void *);
static BOOL hook_CRIsCarPlayAllowed(void *a, void *b) {
    if (CPIsPaused()) return NO;
    return orig_CRIsCarPlayAllowed(a, b);
}

%group CarKit
%hook CRCarPlayPreferences
- (BOOL)isCarPlayAllowed {
    if (CPIsPaused()) return NO;
    return %orig;
}
%end
%end

#pragma mark - carkitd

static __weak CRCarKitServiceAgent *gAgent;

@interface CARSessionStatus : NSObject
- (id)currentSession;
- (void)addSessionObserver:(id)observer;
@end

static void CPPublishConnected(BOOL connected) {
    int token = CPConnectedToken();
    if (token < 0) return;
    uint64_t old = 0;
    notify_get_state(token, &old);
    if ((old != 0) == connected) return;
    notify_set_state(token, connected ? 1 : 0);
    notify_post(kCPConnectedNotification);
    CPLog(@"carkitd: CarPlay %@", connected ? @"connected" : @"disconnected");
}

// Watches carkitd's own CARSessionStatus and republishes it for the
// Control Center button in SpringBoard.
@interface CPSessionWatcher : NSObject
@end

@implementation CPSessionWatcher
- (void)sessionDidConnect:(id)session { CPPublishConnected(YES); }
- (void)sessionDidDisconnect:(id)session { CPPublishConnected(NO); }
@end

static CPSessionWatcher *gWatcher;

static void CPWatchSessions(CRCarKitServiceAgent *agent) {
    if (gWatcher || ![agent respondsToSelector:@selector(sessionStatus)]) return;
    @try {
        CARSessionStatus *status = [(id)agent sessionStatus];
        if (![status respondsToSelector:@selector(addSessionObserver:)]) return;
        gWatcher = [CPSessionWatcher new];
        [status addSessionObserver:gWatcher];
        BOOL connected = [status respondsToSelector:@selector(currentSession)] && [status currentSession] != nil;
        CPPublishConnected(connected);
    } @catch (NSException *e) {
        CPLog(@"carkitd: watch failed %@", e);
    }
}

%group Carkitd
%hook CRCarKitServiceAgent
- (id)initWithVehicleStore:(id)store sessionStatus:(id)status bluetoothManager:(id)bt preferences:(id)prefs connectionTimeServiceAgent:(id)timeAgent {
    id agent = %orig;
    gAgent = agent;
    // carkitd starts with no session, so clear anything left from before.
    CPPublishConnected(NO);
    dispatch_async(dispatch_get_main_queue(), ^{
        CPWatchSessions(agent);
    });
    return agent;
}

// "Turn On Wi-Fi to Use Wireless CarPlay". Never shown while paused.
- (void)_presentReconnectionEnableWiFiAlertForVehicle:(id)vehicle {
    if (CPIsPaused()) return;
    %orig;
}
%end
%end

static void CPCarkitdStateChanged(void) {
    CRCarKitServiceAgent *agent = gAgent;
    if (!agent) {
        CPLog(@"carkitd: no service agent yet");
        return;
    }
    BOOL paused = CPIsPaused();
    CPLog(@"carkitd: state changed, paused=%d", paused);
    @try {
        if (paused && [agent respondsToSelector:@selector(_dismissReconnectionEnableWiFiAlertExceptForVehicle:)]) {
            [agent _dismissReconnectionEnableWiFiAlertExceptForVehicle:nil];
        }
        // Same path iOS takes when the Screen Time restriction changes. It
        // re-reads isCarPlayAllowed, cancels or allows session requests and
        // posts com.apple.carplay.allowed-changed for bluetoothd and others.
        if ([agent respondsToSelector:@selector(handleCarPlayAllowedDidChange)]) {
            [agent handleCarPlayAllowedDidChange];
        }
    } @catch (NSException *e) {
        CPLog(@"carkitd: %@", e);
    }
}

#pragma mark - SpringBoard

static dispatch_source_t gResumeTimer;

static int CPPauseMinutes(void) {
    CFPreferencesAppSynchronize(kCPPrefsDomain);
    CFPropertyListRef value = CFPreferencesCopyAppValue(CFSTR("PauseMinutes"), kCPPrefsDomain);
    int minutes = kCPDefaultMinutes;
    if (value) {
        if (CFGetTypeID(value) == CFNumberGetTypeID()) CFNumberGetValue(value, kCFNumberIntType, &minutes);
        else if (CFGetTypeID(value) == CFStringGetTypeID()) minutes = [(__bridge NSString *)value intValue];
        CFRelease(value);
    }
    return minutes < 0 ? 0 : minutes;
}

static void CPWriteState(uint64_t state);

static void CPScheduleResume(uint64_t state) {
    if (gResumeTimer) {
        dispatch_source_cancel(gResumeTimer);
        gResumeTimer = nil;
    }
    if (state == 0 || state == UINT64_MAX) return;

    uint64_t now = (uint64_t)time(NULL);
    int64_t delay = state > now ? (int64_t)(state - now) : 0;
    gResumeTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
    dispatch_source_set_timer(gResumeTimer, dispatch_walltime(NULL, delay * NSEC_PER_SEC), DISPATCH_TIME_FOREVER, NSEC_PER_SEC);
    dispatch_source_set_event_handler(gResumeTimer, ^{
        CPLog(@"auto-resume");
        CPWriteState(0);
    });
    dispatch_resume(gResumeTimer);
}

static void CPWriteState(uint64_t state) {
    int token = CPStateToken();
    if (token < 0) return;
    notify_set_state(token, state);
    notify_post(kCPStateNotification);
    CPScheduleResume(state);
}

static void CPPause(void) {
    int minutes = CPPauseMinutes();
    uint64_t state = minutes == 0 ? UINT64_MAX : (uint64_t)time(NULL) + (uint64_t)minutes * 60;
    CPLog(@"pause for %d min", minutes);
    CPWriteState(state);
}

static void CPResume(void) {
    CPLog(@"resume");
    CPWriteState(0);
}

static void CPSetUpSpringBoard(void) {
    // Pick up a pause that outlived a respring, or clear one that expired.
    uint64_t state = CPReadState();
    if (state != 0 && !CPStateIsPaused(state)) CPWriteState(0);
    else CPScheduleResume(state);

    int token;
    notify_register_dispatch(kCPToggleNotification, &token, dispatch_get_main_queue(), ^(int t) {
        if (CPIsPaused()) CPResume(); else CPPause();
    });
    notify_register_dispatch(kCPPauseNotification, &token, dispatch_get_main_queue(), ^(int t) {
        CPPause();
    });
    notify_register_dispatch(kCPResumeNotification, &token, dispatch_get_main_queue(), ^(int t) {
        CPResume();
    });
}

#pragma mark - Setup

static void CPHookCarKit(void) {
    dlopen("/System/Library/PrivateFrameworks/CarKit.framework/CarKit", RTLD_LAZY);
    void *sym = dlsym(RTLD_DEFAULT, "CRIsCarPlayAllowed");
    if (sym) MSHookFunction(sym, (void *)hook_CRIsCarPlayAllowed, (void **)&orig_CRIsCarPlayAllowed);
    else CPLog(@"CRIsCarPlayAllowed not found");
    if (objc_getClass("CRCarPlayPreferences")) %init(CarKit);
}

%ctor {
    @autoreleasepool {
        NSString *exe = CPExecutableName();

        if ([exe isEqualToString:@"SpringBoard"]) {
            CPSetUpSpringBoard();
            return;
        }

        if ([exe isEqualToString:@"carkitd"]) {
            CPHookCarKit();
            if (objc_getClass("CRCarKitServiceAgent")) %init(Carkitd);
            int token;
            notify_register_dispatch(kCPStateNotification, &token, dispatch_get_main_queue(), ^(int t) {
                CPCarkitdStateChanged();
            });
            return;
        }

        if ([exe isEqualToString:@"bluetoothd"] || [exe isEqualToString:@"iaptransportd"]) {
            CPHookCarKit();
            return;
        }
    }
}
