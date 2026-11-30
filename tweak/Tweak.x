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
#include <spawn.h>
#include <sys/wait.h>
#import "../shared/CPShared.h"

#define CPLog(fmt, ...) NSLog(@"[CarPause] " fmt, ##__VA_ARGS__)

@interface CRCarKitServiceAgent : NSObject
- (id)sessionStatus;
- (id)vehicleStore;
- (NSSet *)pairedVehiclesConnectedOnBluetooth;
- (void)attemptConnectionWithVehicles:(id)vehicles;
- (void)handleCarPlayAllowedDidChange;
- (void)_dismissReconnectionEnableWiFiAlertExceptForVehicle:(id)vehicle;
- (id)bluetoothManager;
@end

// carkitd's own wrapper around BluetoothManager.framework.
@interface CRBluetoothManager : NSObject
- (id)_deviceForBluetoothAddress:(NSString *)address;
- (void)connectWithBluetoothAddress:(NSString *)address;
@end

static NSString *CPExecutableName(void) {
    char path[1024];
    uint32_t size = sizeof(path);
    if (_NSGetExecutablePath(path, &size) != 0) return @"";
    return [[NSString stringWithUTF8String:path] lastPathComponent] ?: @"";
}

#pragma mark - Hook status

// Records which hooks took in this process, for the debug report.
static uint64_t gHookFlags;
static uint64_t gLoadTime;
static char gLoadedName[128];

static void CPMarkHook(uint64_t flag) {
    gHookFlags |= flag;
    if (!gLoadedName[0]) return;
    // Keep the registration open for the life of the process: notifyd drops a
    // name's state once nobody is registered for it.
    static int token = -1;
    if (token < 0 && notify_register_check(gLoadedName, &token) != NOTIFY_STATUS_OK) {
        token = -1;
        return;
    }
    notify_set_state(token, (gLoadTime << 8) | gHookFlags);
}

static void CPStartHookStatus(NSString *exe) {
    gLoadTime = (uint64_t)time(NULL);
    snprintf(gLoadedName, sizeof(gLoadedName), "%s%s", kCPLoadedPrefix, exe.UTF8String);
    CPMarkHook(0);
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

static volatile BOOL gConnected;

static void CPPublishConnected(BOOL connected) {
    gConnected = connected;
    int token = CPConnectedToken();
    if (token < 0) return;
    uint64_t old = 0;
    notify_get_state(token, &old);
    if ((old != 0) == connected) return;
    notify_set_state(token, connected ? 1 : 0);
    notify_post(kCPConnectedNotification);
    CPLog(@"carkitd: CarPlay %@", connected ? @"connected" : @"disconnected");
}

static void CPPublishCurrentCar(CRCarKitServiceAgent *agent, BOOL connected);

// Watches carkitd's own CARSessionStatus and republishes it for the
// Control Center button in SpringBoard.
@interface CPSessionWatcher : NSObject
@end

@implementation CPSessionWatcher
- (void)sessionDidConnect:(id)session {
    CPPublishConnected(YES);
    dispatch_async(dispatch_get_main_queue(), ^{
        CPPublishCurrentCar(gAgent, YES);
    });
}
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
        CPPublishCurrentCar(agent, connected);
        CPMarkHook(CPHookSessionWatcher);
    } @catch (NSException *e) {
        CPLog(@"carkitd: watch failed %@", e);
    }
}

%group Carkitd
%hook CRCarKitServiceAgent
- (id)initWithVehicleStore:(id)store sessionStatus:(id)status bluetoothManager:(id)bt preferences:(id)prefs connectionTimeServiceAgent:(id)timeAgent {
    id agent = %orig;
    gAgent = agent;
    if (agent) CPMarkHook(CPHookAgentCaptured);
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

// Reconnecting after a pause.
//
// A short pause comes back on its own: the car is still trying. After a longer
// one the car gives up, so on resume carkitd reaches out itself in steps:
//
// 1. attemptConnectionWithVehicles:, the call carkitd makes when its vehicle
//    store becomes available. Over a live iAP2 link it tells the car CarPlay
//    is available again and asks for its Wi-Fi details.
// 2. If that has not brought a session up, the car has stopped listening on
//    that link. Drop the car's Bluetooth connection and connect it again, the
//    same as getting into the car, so the car starts wireless CarPlay from
//    scratch. Skipped during a phone call, which would go with it.
// 3. A few more attemptConnectionWithVehicles: calls while that settles.

static NSSet *gPausedVehicles;
static NSUInteger gReconnectGeneration;

// state = (attempt << 16) | (Bluetooth restarted ? 0x8000 : 0) | cars.
// The registration stays open so SpringBoard can still read the state.
static void CPReportReconnect(NSUInteger attempt, NSUInteger vehicles, BOOL bluetooth) {
    static int token = -1;
    if (token < 0 && notify_register_check(kCPReconnectNotification, &token) != NOTIFY_STATUS_OK) {
        token = -1;
        return;
    }
    notify_set_state(token, ((uint64_t)attempt << 16) | (bluetooth ? kCPReconnectBluetooth : 0) | (vehicles & 0x7fff));
    notify_post(kCPReconnectNotification);
}

static id CPMostRecentPairedVehicle(CRCarKitServiceAgent *agent) {
    id store = [agent respondsToSelector:@selector(vehicleStore)] ? [agent vehicleStore] : nil;
    if (![store respondsToSelector:@selector(allStoredVehicles)]) return nil;
    id best = nil;
    NSDate *bestDate = nil;
    for (id vehicle in [store performSelector:@selector(allStoredVehicles)]) {
        if ([vehicle respondsToSelector:@selector(isPaired)] && ![[vehicle valueForKey:@"paired"] boolValue]) continue;
        NSDate *date = [vehicle respondsToSelector:@selector(lastConnectedDate)] ? [vehicle valueForKey:@"lastConnectedDate"] : nil;
        if (!best || (date && (!bestDate || [date compare:bestDate] == NSOrderedDescending))) {
            best = vehicle;
            bestDate = date;
        }
    }
    return best;
}

// Publishes a car's name for Settings. The writer keeps its registrations
// open, since notifyd drops a name's state once nobody holds it.
static void CPPublishCarName(NSString *car) {
    static int tokens[kCPCarNameChunks];
    static BOOL registered;
    if (!registered) {
        for (int i = 0; i < kCPCarNameChunks; i++) {
            char name[96];
            snprintf(name, sizeof(name), "%s.%d", kCPCarNameNotification, i);
            if (notify_register_check(name, &tokens[i]) != NOTIFY_STATUS_OK) return;
        }
        registered = YES;
    }

    // Truncate on a character boundary so the UTF-8 stays valid.
    NSString *trimmed = [car stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet] ?: @"";
    NSData *data = [trimmed dataUsingEncoding:NSUTF8StringEncoding];
    while (data.length > kCPCarNameChunks * 8 && trimmed.length) {
        trimmed = [trimmed substringToIndex:trimmed.length - 1];
        data = [trimmed dataUsingEncoding:NSUTF8StringEncoding];
    }
    char bytes[kCPCarNameChunks * 8] = {0};
    memcpy(bytes, data.bytes, MIN(data.length, sizeof(bytes)));
    for (int i = 0; i < kCPCarNameChunks; i++) {
        uint64_t chunk = 0;
        memcpy(&chunk, bytes + i * 8, 8);
        notify_set_state(tokens[i], chunk);
    }
    notify_post(kCPCarNameNotification);
}

static NSString *CPVehicleName(id vehicle) {
    if (![vehicle respondsToSelector:@selector(vehicleName)]) return nil;
    id name = [vehicle valueForKey:@"vehicleName"];
    return [name isKindOfClass:NSString.class] && [name length] ? name : nil;
}

static NSSet *CPVehiclesOnBluetooth(CRCarKitServiceAgent *agent);

// The car connected over Bluetooth. Only when a CarPlay session has just come
// up does it fall back to the most recently used car; otherwise it would name
// any paired car. SpringBoard remembers the last one for when nothing is near.
static void CPPublishCurrentCar(CRCarKitServiceAgent *agent, BOOL connected) {
    @try {
        NSString *name = nil;
        for (id vehicle in CPVehiclesOnBluetooth(agent)) {
            name = CPVehicleName(vehicle);
            if (name) break;
        }
        if (!name && connected) name = CPVehicleName(CPMostRecentPairedVehicle(agent));
        if (name) CPPublishCarName(name);
    } @catch (NSException *e) {
        CPLog(@"carkitd: car name failed %@", e);
    }
}

static NSSet *CPVehiclesOnBluetooth(CRCarKitServiceAgent *agent) {
    if (![agent respondsToSelector:@selector(pairedVehiclesConnectedOnBluetooth)]) return [NSSet set];
    id vehicles = [agent pairedVehiclesConnectedOnBluetooth];
    return [vehicles isKindOfClass:NSSet.class] ? vehicles : [NSSet set];
}

// Whether a phone call is up, so a Bluetooth restart does not drop it.
static BOOL CPCallActive(void) {
    static Class observerClass;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        dlopen("/System/Library/Frameworks/CallKit.framework/CallKit", RTLD_LAZY);
        observerClass = objc_getClass("CXCallObserver");
    });
    if (!observerClass) return NO;
    @try {
        id observer = [observerClass new];
        for (id call in [observer valueForKey:@"calls"]) {
            if (![[call valueForKey:@"hasEnded"] boolValue]) return YES;
        }
    } @catch (NSException *e) {
    }
    return NO;
}

// Drops each car's Bluetooth link and connects it again a few seconds later.
static BOOL CPRestartBluetooth(CRCarKitServiceAgent *agent, NSSet *vehicles) {
    CRBluetoothManager *bluetooth = [agent respondsToSelector:@selector(bluetoothManager)] ? [agent bluetoothManager] : nil;
    if (![bluetooth respondsToSelector:@selector(_deviceForBluetoothAddress:)] ||
        ![bluetooth respondsToSelector:@selector(connectWithBluetoothAddress:)]) return NO;

    BOOL restarted = NO;
    for (id vehicle in vehicles) {
        id address = [vehicle respondsToSelector:@selector(bluetoothAddress)] ? [vehicle valueForKey:@"bluetoothAddress"] : nil;
        if (![address isKindOfClass:NSString.class] || ![address length]) continue;
        id device = [bluetooth _deviceForBluetoothAddress:address];
        if (![device respondsToSelector:@selector(disconnect)]) continue;
        CPLog(@"carkitd: restarting Bluetooth to %@", address);
        [device performSelector:@selector(disconnect)];
        restarted = YES;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            if (CPIsPaused()) return;
            @try {
                [bluetooth connectWithBluetoothAddress:address];
            } @catch (NSException *e) {
                CPLog(@"carkitd: Bluetooth connect failed %@", e);
            }
        });
    }
    return restarted;
}

static const NSUInteger kCPBluetoothAttempt = 2;
static const NSUInteger kCPLastAttempt = 5;

static void CPReconnect(NSUInteger generation, NSUInteger attempt) {
    CRCarKitServiceAgent *agent = gAgent;
    if (!agent || generation != gReconnectGeneration || gConnected || CPIsPaused()) return;
    if (![agent respondsToSelector:@selector(attemptConnectionWithVehicles:)]) return;

    NSMutableSet *vehicles = [NSMutableSet setWithSet:CPVehiclesOnBluetooth(agent)];
    if (gPausedVehicles) [vehicles unionSet:gPausedVehicles];
    if (!vehicles.count) {
        id recent = CPMostRecentPairedVehicle(agent);
        if (recent) [vehicles addObject:recent];
    }

    BOOL bluetooth = NO;
    @try {
        if (attempt == kCPBluetoothAttempt && vehicles.count && !CPCallActive()) {
            bluetooth = CPRestartBluetooth(agent, vehicles);
        } else if (vehicles.count) {
            [agent attemptConnectionWithVehicles:vehicles];
        }
    } @catch (NSException *e) {
        CPLog(@"carkitd: reconnect failed %@", e);
    }
    CPLog(@"carkitd: reconnect attempt %lu with %lu vehicles%@", (unsigned long)attempt, (unsigned long)vehicles.count, bluetooth ? @", Bluetooth restarted" : @"");
    CPReportReconnect(attempt, vehicles.count, bluetooth);
    if (!vehicles.count || attempt >= kCPLastAttempt) return;

    // The first try gets a few seconds, a Bluetooth restart longer to come
    // back up, and the rest are spaced out.
    int64_t wait = attempt == 1 ? 8 : (bluetooth ? 10 : 12);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, wait * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        CPReconnect(generation, attempt + 1);
    });
}

static void CPCarkitdStateChanged(void);

// carkitd keeps its own timer for an auto resume, so it never depends on
// SpringBoard being around to tell it the pause is over.
static dispatch_source_t gCarkitdResumeTimer;

static void CPScheduleCarkitdResume(void) {
    if (gCarkitdResumeTimer) {
        dispatch_source_cancel(gCarkitdResumeTimer);
        gCarkitdResumeTimer = nil;
    }
    uint64_t state = CPReadState();
    if (state == 0 || state == UINT64_MAX || !CPStateIsPaused(state)) return;
    uint64_t now = (uint64_t)time(NULL);
    int64_t delay = (int64_t)(state - now) + 1;
    gCarkitdResumeTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
    dispatch_source_set_timer(gCarkitdResumeTimer, dispatch_walltime(NULL, delay * NSEC_PER_SEC), DISPATCH_TIME_FOREVER, NSEC_PER_SEC);
    dispatch_source_set_event_handler(gCarkitdResumeTimer, ^{
        CPLog(@"carkitd: pause expired");
        dispatch_source_cancel(gCarkitdResumeTimer);
        gCarkitdResumeTimer = nil;
        CPCarkitdStateChanged();
    });
    dispatch_resume(gCarkitdResumeTimer);
}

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
        if (paused) {
            // Remember which car to call back on resume, in case its Bluetooth
            // link drops while CarPlay is off.
            NSMutableSet *vehicles = [NSMutableSet setWithSet:CPVehiclesOnBluetooth(agent)];
            id recent = vehicles.count ? nil : CPMostRecentPairedVehicle(agent);
            if (recent) [vehicles addObject:recent];
            gPausedVehicles = vehicles;
        }
        if ([agent respondsToSelector:@selector(handleCarPlayAllowedDidChange)]) {
            [agent handleCarPlayAllowedDidChange];
        }
    } @catch (NSException *e) {
        CPLog(@"carkitd: %@", e);
    }

    CPScheduleCarkitdResume();

    NSUInteger generation = ++gReconnectGeneration;
    if (!paused) {
        // Give the allowed-changed handling a moment to settle first.
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            CPReconnect(generation, 1);
        });
    }
}

#pragma mark - SpringBoard

static dispatch_source_t gResumeTimer;

// Appends one line to the event log and keeps it to the last few hundred lines.
static void CPEvent(NSString *format, ...) NS_FORMAT_FUNCTION(1, 2);
static void CPEvent(NSString *format, ...) {
    va_list args;
    va_start(args, format);
    NSString *message = [[NSString alloc] initWithFormat:format arguments:args];
    va_end(args);
    CPLog(@"%@", message);

    static NSDateFormatter *formatter;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        formatter = [NSDateFormatter new];
        formatter.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
        formatter.dateFormat = @"yyyy-MM-dd HH:mm:ss";
    });
    NSString *line = [NSString stringWithFormat:@"%@  %@\n", [formatter stringFromDate:NSDate.date], message];

    NSString *path = kCPEventLogPath;
    NSString *existing = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:nil] ?: @"";
    NSString *combined = [existing stringByAppendingString:line];
    NSArray *lines = [combined componentsSeparatedByString:@"\n"];
    if (lines.count > 400) {
        combined = [[lines subarrayWithRange:NSMakeRange(lines.count - 300, 300)] componentsJoinedByString:@"\n"];
    }
    [combined writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:nil];
}

static NSString *CPDescribeState(uint64_t state) {
    if (!CPStateIsPaused(state)) return @"running";
    if (state == UINT64_MAX) return @"paused until resumed";
    return [NSString stringWithFormat:@"paused for %llu more s", state - (uint64_t)time(NULL)];
}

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
        CPEvent(@"Auto resume");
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

static void CPPause(NSString *source) {
    int minutes = CPPauseMinutes();
    uint64_t state = minutes == 0 ? UINT64_MAX : (uint64_t)time(NULL) + (uint64_t)minutes * 60;
    CPEvent(@"Pause from %@ (%@, CarPlay %@)", source,
            minutes == 0 ? @"until resumed" : [NSString stringWithFormat:@"%d min", minutes],
            CPIsConnected() ? @"connected" : @"not connected");
    CPWriteState(state);
}

static void CPResume(NSString *source) {
    CPEvent(@"Resume from %@", source);
    CPWriteState(0);
}

// Restarts carkitd through launchctl, which relaunches it straight away.
// carkitd runs as mobile in the user domain, so SpringBoard is allowed to.
static BOOL CPKickstartCarkitd(void) {
    const char *paths[] = {"/var/jb/usr/bin/launchctl", "/var/jb/bin/launchctl"};
    for (size_t i = 0; i < sizeof(paths) / sizeof(paths[0]); i++) {
        if (access(paths[i], X_OK) != 0) continue;
        char *argv[] = {(char *)paths[i], "kickstart", "-k", "user/foreground/com.apple.carkitd", NULL};
        pid_t pid;
        if (posix_spawn(&pid, paths[i], NULL, NULL, argv, NULL) != 0) continue;
        int status = 0;
        waitpid(pid, &status, 0);
        if (WIFEXITED(status) && WEXITSTATUS(status) == 0) return YES;
    }
    return NO;
}

static void CPSetUpSpringBoard(void) {
    // Pick up a pause that outlived a respring, or clear one that expired.
    uint64_t state = CPReadState();
    CPEvent(@"SpringBoard started, %@, CarPlay %@", CPDescribeState(state), CPIsConnected() ? @"connected" : @"not connected");
    if (state != 0 && !CPStateIsPaused(state)) CPWriteState(0);
    else CPScheduleResume(state);
    CPMarkHook(CPHookSpringBoard);

    int token;
    notify_register_dispatch(kCPToggleNotification, &token, dispatch_get_main_queue(), ^(int t) {
        if (CPIsPaused()) CPResume(@"toggle"); else CPPause(@"toggle");
    });
    notify_register_dispatch(kCPPauseNotification, &token, dispatch_get_main_queue(), ^(int t) {
        CPPause(@"Control Center");
    });
    notify_register_dispatch(kCPResumeNotification, &token, dispatch_get_main_queue(), ^(int t) {
        CPResume(@"Control Center");
    });
    notify_register_dispatch(kCPResetNotification, &token, dispatch_get_main_queue(), ^(int t) {
        CPWriteState(0);
        // Let carkitd see the cleared state before it restarts.
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)), dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            BOOL restarted = CPKickstartCarkitd();
            if (!restarted) notify_post(kCPRestartCarkitd);
            dispatch_async(dispatch_get_main_queue(), ^{
                CPEvent(@"Reset from Settings, carkitd %@", restarted ? @"restarted" : @"asked to restart");
            });
        });
    });
    notify_register_dispatch(kCPConnectedNotification, &token, dispatch_get_main_queue(), ^(int t) {
        CPEvent(@"CarPlay %@", CPIsConnected() ? @"connected" : @"disconnected");
    });
    // Hold the car name open so it survives carkitd restarts, and remember the
    // connected car for "Last used with" after a reboot.
    for (int i = 0; i < kCPCarNameChunks; i++) {
        char name[96];
        snprintf(name, sizeof(name), "%s.%d", kCPCarNameNotification, i);
        int held;
        notify_register_check(name, &held);
    }
    void (^rememberCar)(void) = ^{
        NSString *car = CPReadCarName();
        if (!car || !CPIsConnected()) return;
        CFPreferencesSetAppValue(CFSTR("LastCar"), (__bridge CFStringRef)car, kCPPrefsDomain);
        CFPreferencesAppSynchronize(kCPPrefsDomain);
    };
    notify_register_dispatch(kCPCarNameNotification, &token, dispatch_get_main_queue(), ^(int t) {
        rememberCar();
    });
    notify_register_dispatch(kCPConnectedNotification, &token, dispatch_get_main_queue(), ^(int t) {
        rememberCar();
    });
    notify_register_dispatch(kCPReconnectNotification, &token, dispatch_get_main_queue(), ^(int t) {
        uint64_t value = 0;
        notify_get_state(t, &value);
        unsigned attempt = (unsigned)(value >> 16), vehicles = (unsigned)(value & 0x7fff);
        BOOL bluetooth = (value & kCPReconnectBluetooth) != 0;
        if (vehicles) CPEvent(@"Reconnect attempt %u (%u car%@%@)", attempt, vehicles, vehicles == 1 ? @"" : @"s", bluetooth ? @", Bluetooth restarted" : @"");
        else CPEvent(@"Reconnect attempt %u found no paired car", attempt);
    });
}

#pragma mark - Setup

static void CPHookCarKit(void) {
    dlopen("/System/Library/PrivateFrameworks/CarKit.framework/CarKit", RTLD_LAZY);
    void *sym = dlsym(RTLD_DEFAULT, "CRIsCarPlayAllowed");
    if (sym) {
        MSHookFunction(sym, (void *)hook_CRIsCarPlayAllowed, (void **)&orig_CRIsCarPlayAllowed);
        CPMarkHook(CPHookCarPlayAllowedFn);
    } else {
        CPLog(@"CRIsCarPlayAllowed not found");
    }
    if (objc_getClass("CRCarPlayPreferences")) {
        %init(CarKit);
        CPMarkHook(CPHookPreferencesClass);
    }
}

%ctor {
    @autoreleasepool {
        NSString *exe = CPExecutableName();
        if ([@[@"SpringBoard", @"carkitd", @"bluetoothd", @"iaptransportd"] containsObject:exe]) {
            CPStartHookStatus(exe);
        }

        if ([exe isEqualToString:@"SpringBoard"]) {
            CPSetUpSpringBoard();
            return;
        }

        if ([exe isEqualToString:@"carkitd"]) {
            CPHookCarKit();
            if (objc_getClass("CRCarKitServiceAgent")) {
                %init(Carkitd);
                CPMarkHook(CPHookServiceAgentClass);
            }
            int token;
            notify_register_dispatch(kCPStateNotification, &token, dispatch_get_main_queue(), ^(int t) {
                CPCarkitdStateChanged();
            });
            // A pause can outlive a carkitd restart; pick up its resume time.
            dispatch_async(dispatch_get_main_queue(), ^{
                CPScheduleCarkitdResume();
            });
            // Reset from Settings: exit cleanly and let launchd start a fresh
            // carkitd, which reconnects to the car the way it does at boot.
            notify_register_dispatch(kCPRestartCarkitd, &token, dispatch_get_main_queue(), ^(int t) {
                CPLog(@"carkitd: restarting on request");
                exit(0);
            });
            return;
        }

        if ([exe isEqualToString:@"bluetoothd"] || [exe isEqualToString:@"iaptransportd"]) {
            CPHookCarKit();
            return;
        }
    }
}
