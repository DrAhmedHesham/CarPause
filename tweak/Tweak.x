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
#include <objc/runtime.h>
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
static __weak id gLiveSession;  // the session carkitd last reported connected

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
static void CPSetReconnecting(BOOL reconnecting);
static BOOL gPendingReconnect;
static void CPManualReconnect(void);

// Watches carkitd's own CARSessionStatus and republishes it for the
// Control Center button in SpringBoard.
@interface CPSessionWatcher : NSObject
@end

@implementation CPSessionWatcher
- (void)sessionDidConnect:(id)session {
    gLiveSession = session;
    CPPublishConnected(YES);
    dispatch_async(dispatch_get_main_queue(), ^{
        CPSetReconnecting(NO);
        CPPublishCurrentCar(gAgent, YES);
    });
    // The car's last connected date is updated a moment later; look again so
    // the right car is remembered when two are on Bluetooth.
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(4 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (gConnected) CPPublishCurrentCar(gAgent, YES);
    });
}
- (void)sessionDidDisconnect:(id)session {
    gLiveSession = nil;
    CPPublishConnected(NO);
}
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
    if (agent && gPendingReconnect) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
            if (gPendingReconnect) CPManualReconnect();
        });
    }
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
// one the car gives up, so on resume carkitd reaches out itself, for up to ten
// minutes:
//
// 1. attemptConnectionWithVehicles:, the call carkitd makes when its vehicle
//    store becomes available. Over a live iAP2 link it tells the car CarPlay
//    is available again and asks for its Wi-Fi details.
// 2. If that has not brought a session up, the car has stopped listening on
//    that link. Drop the car's Bluetooth connection and connect it again, the
//    same as getting into the car, so the car starts wireless CarPlay from
//    scratch. Done again later in the window, and never during a phone call.
// 3. More attemptConnectionWithVehicles: calls in between, quickly at first
//    and then every 45 seconds, plus one each time the car comes back on
//    Bluetooth or iAP2 by itself.
//
// The car CarPlay was connected to when it was paused is tried, plus any car
// that is on Bluetooth right now.

static NSUInteger gReconnectGeneration;
static NSUInteger gReconnectAttempt;
static CFAbsoluteTime gReconnectStart;
static BOOL gWiFiAsked;

static const NSTimeInterval kCPReconnectWindow = 600;
static const NSUInteger kCPBluetoothAttempts[] = {2, 8, 14};

static NSString *CPVehicleName(id vehicle);
static NSSet *CPVehiclesOnBluetooth(CRCarKitServiceAgent *agent);

static void CPHoldState(const char *name, int *token, uint64_t state) {
    if (*token < 0 && notify_register_check(name, token) != NOTIFY_STATUS_OK) {
        *token = -1;
        return;
    }
    notify_set_state(*token, state);
    notify_post(name);
}

// The registration stays open so SpringBoard can still read the state.
static void CPReportReconnect(uint64_t value) {
    static int token = -1;
    CPHoldState(kCPReconnectNotification, &token, value);
}

static void CPSetReconnecting(BOOL reconnecting) {
    static int token = -1;
    static BOOL current;
    if (token >= 0 && current == reconnecting) return;
    current = reconnecting;
    CPHoldState(kCPReconnectingNotification, &token, reconnecting ? 1 : 0);
}

#pragma mark Which car

// Knowing the right car is what everything else rests on: reconnecting calls
// a specific car, and the wrong one never answers. 1.3.2 guessed from
// Bluetooth and the last connected date and, with neither available during
// wireless CarPlay, picked whichever paired car came first.
//
// Now the car is matched to the live CarPlay session, by its MFi certificate
// serial or its name, then by Bluetooth or iAP2, and remembered by its
// CRVehicle identifier. SpringBoard keeps that identifier in notifyd and in
// preferences, so it survives a carkitd restart, a respring and a reboot.
// When nothing matches, nothing is guessed.

static id gSavedCar;          // the car to bring back
static CPCarMatch gSavedHow;  // how it was found

static NSArray *CPStoredVehicles(CRCarKitServiceAgent *agent) {
    @try {
        id store = [agent respondsToSelector:@selector(vehicleStore)] ? [agent vehicleStore] : nil;
        if (![store respondsToSelector:@selector(allStoredVehicles)]) return @[];
        id all = [store performSelector:@selector(allStoredVehicles)];
        if ([all isKindOfClass:NSSet.class]) return [all allObjects];
        return [all isKindOfClass:NSArray.class] ? all : @[];
    } @catch (NSException *e) {
        return @[];
    }
}

static id CPValue(id object, NSString *key) {
    if (!object || ![object respondsToSelector:NSSelectorFromString(key)]) return nil;
    @try {
        return [object valueForKey:key];
    } @catch (NSException *e) {
        return nil;
    }
}

static BOOL CPGetVehicleID(id vehicle, uuid_t out) {
    id identifier = CPValue(vehicle, @"identifier");
    if ([identifier isKindOfClass:NSString.class]) identifier = [[NSUUID alloc] initWithUUIDString:identifier];
    if (![identifier isKindOfClass:NSUUID.class]) return NO;
    [(NSUUID *)identifier getUUIDBytes:out];
    return YES;
}

static NSString *CPVehicleAddress(id vehicle) {
    id address = CPValue(vehicle, @"bluetoothAddress");
    return [address isKindOfClass:NSString.class] && [address length] ? [address uppercaseString] : nil;
}

static NSData *CPCertificate(id object) {
    for (NSString *key in @[@"certificateSerialNumber", @"MFiCertificateSerialNumber", @"certificateSerial"]) {
        id value = CPValue(object, key);
        if ([value isKindOfClass:NSData.class] && [value length]) return value;
    }
    return nil;
}

static NSString *CPNormalName(NSString *name) {
    if (![name isKindOfClass:NSString.class]) return nil;
    name = [[name stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet] lowercaseString];
    return name.length ? name : nil;
}

// Addresses of every Bluetooth device connected right now.
static NSSet *CPConnectedAddresses(CRCarKitServiceAgent *agent) {
    @try {
        id bluetooth = [agent respondsToSelector:@selector(bluetoothManager)] ? [agent bluetoothManager] : nil;
        id addresses = CPValue(bluetooth, @"connectedBluetoothAddresses");
        NSMutableSet *set = [NSMutableSet set];
        if ([addresses conformsToProtocol:@protocol(NSFastEnumeration)]) {
            for (id address in addresses) {
                if ([address isKindOfClass:NSString.class]) [set addObject:[address uppercaseString]];
            }
        }
        return set;
    } @catch (NSException *e) {
        return [NSSet set];
    }
}

// The cars carkitd has a live iAP2 link with.
static NSArray *CPMessagingVehicles(CRCarKitServiceAgent *agent) {
    id connector = CPValue(agent, @"messagingConnector");
    id vehicles = CPValue(connector, @"connectedVehicles");
    if ([vehicles isKindOfClass:NSSet.class]) return [vehicles allObjects];
    return [vehicles isKindOfClass:NSArray.class] ? vehicles : @[];
}

// Finds the stored car a CarPlay session or an iAP2 link belongs to.
static id CPStoredMatch(CRCarKitServiceAgent *agent, id thing, BOOL byName) {
    NSData *certificate = CPCertificate(thing);
    NSString *name = nil;
    if (byName) {
        name = CPNormalName(CPValue(thing, @"vehicleName")) ?: CPNormalName(CPValue(thing, @"name"));
        if (!name) name = CPNormalName(CPValue(CPValue(thing, @"configuration"), @"name"));
    }
    NSString *address = CPVehicleAddress(thing);
    for (id vehicle in CPStoredVehicles(agent)) {
        if (certificate && [CPCertificate(vehicle) isEqualToData:certificate]) return vehicle;
    }
    for (id vehicle in CPStoredVehicles(agent)) {
        if (address && [CPVehicleAddress(vehicle) isEqualToString:address]) return vehicle;
    }
    if (name) {
        id found = nil;
        for (id vehicle in CPStoredVehicles(agent)) {
            if (![CPNormalName(CPVehicleName(vehicle)) isEqualToString:name]) continue;
            if (found) return nil;  // two cars with that name: no way to tell
            found = vehicle;
        }
        return found;
    }
    return nil;
}

// The car stored under the identifier SpringBoard remembers.
static id CPRememberedCar(CRCarKitServiceAgent *agent) {
    uuid_t wanted;
    if (!CPReadCarID(wanted)) return nil;
    for (id vehicle in CPStoredVehicles(agent)) {
        uuid_t candidate;
        if (CPGetVehicleID(vehicle, candidate) && uuid_compare(candidate, wanted) == 0) return vehicle;
    }
    return nil;
}

// Works out which car a live session runs with. Returns nil rather than
// guess when nothing ties a car to it.
static id CPIdentifyCar(CRCarKitServiceAgent *agent, id session, CPCarMatch *how) {
    id car = session ? CPStoredMatch(agent, session, YES) : nil;
    if (car) {
        *how = CPCertificate(session) ? CPCarMatchCertificate : CPCarMatchName;
        return car;
    }
    NSSet *onBluetooth = CPVehiclesOnBluetooth(agent);
    if (onBluetooth.count == 1) {
        *how = CPCarMatchBluetooth;
        return onBluetooth.anyObject;
    }
    NSMutableSet *viaIAP = [NSMutableSet set];
    for (id link in CPMessagingVehicles(agent)) {
        id match = CPStoredMatch(agent, link, YES);
        if (match) [viaIAP addObject:match];
    }
    if (viaIAP.count == 1) {
        *how = CPCarMatchIAP;
        return viaIAP.anyObject;
    }
    // Several on Bluetooth: prefer the one already remembered.
    car = CPRememberedCar(agent);
    if (car) {
        *how = CPCarMatchRemembered;
        return car;
    }
    *how = CPCarMatchNone;
    return nil;
}

static void CPRememberCar(id car, CPCarMatch how) {
    if (!car) return;
    gSavedCar = car;
    gSavedHow = how;
    uuid_t identifier;
    if (CPGetVehicleID(car, identifier)) CPPublishCarID(identifier);
}

static id CPCurrentSession(CRCarKitServiceAgent *agent) {
    id session = gLiveSession;
    if (session) return session;
    id status = [agent respondsToSelector:@selector(sessionStatus)] ? [(id)agent sessionStatus] : nil;
    return CPValue(status, @"currentSession");
}

// Cars with a live iAP2 messaging link.
static NSUInteger CPVehiclesOnIAP(CRCarKitServiceAgent *agent) {
    return CPMessagingVehicles(agent).count;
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

// Names the car for Settings. When a session is up it also remembers which
// car that is, so a pause brings back the right one.
static void CPPublishCurrentCar(CRCarKitServiceAgent *agent, BOOL connected) {
    @try {
        id car = nil;
        if (connected) {
            CPCarMatch how = CPCarMatchNone;
            car = CPIdentifyCar(agent, CPCurrentSession(agent), &how);
            if (car) {
                if (car != gSavedCar) CPLog(@"carkitd: session car %@ (match %ld)", CPVehicleName(car), (long)how);
                CPRememberCar(car, how);
            }
        } else {
            NSSet *onBluetooth = CPVehiclesOnBluetooth(agent);
            car = onBluetooth.count == 1 ? onBluetooth.anyObject : nil;
        }
        NSString *name = CPVehicleName(car);
        // Not matched to a stored car: the session still knows the car's
        // name, which beats showing an old one.
        if (!name && connected) {
            id sessionName = CPValue(CPValue(CPCurrentSession(agent), @"configuration"), @"name");
            if ([sessionName isKindOfClass:NSString.class] && [sessionName length]) name = sessionName;
        }
        if (name) CPPublishCarName(name);
    } @catch (NSException *e) {
        CPLog(@"carkitd: car name failed %@", e);
    }
}

// Stored cars connected over Bluetooth: what carkitd reports, plus any car
// whose address is among the connected Bluetooth devices.
static NSSet *CPVehiclesOnBluetooth(CRCarKitServiceAgent *agent) {
    NSMutableSet *set = [NSMutableSet set];
    @try {
        if ([agent respondsToSelector:@selector(pairedVehiclesConnectedOnBluetooth)]) {
            id vehicles = [agent pairedVehiclesConnectedOnBluetooth];
            if ([vehicles isKindOfClass:NSSet.class]) [set unionSet:vehicles];
            else if ([vehicles isKindOfClass:NSArray.class]) [set addObjectsFromArray:vehicles];
        }
        NSSet *addresses = CPConnectedAddresses(agent);
        if (addresses.count) {
            for (id vehicle in CPStoredVehicles(agent)) {
                NSString *address = CPVehicleAddress(vehicle);
                if (address && [addresses containsObject:address]) [set addObject:vehicle];
            }
        }
    } @catch (NSException *e) {
    }
    return set;
}

// Whether the saved car, or any stored car, is reachable right now.
static BOOL CPCarNearby(CRCarKitServiceAgent *agent) {
    return CPVehiclesOnBluetooth(agent).count || CPMessagingVehicles(agent).count;
}

// Whether a phone call is up, so a Bluetooth restart does not drop it and an
// auto resume does not move its audio.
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
        if ([device respondsToSelector:@selector(disconnect)]) {
            CPLog(@"carkitd: restarting Bluetooth to %@", address);
            [device performSelector:@selector(disconnect)];
        } else {
            CPLog(@"carkitd: connecting Bluetooth to %@", address);
        }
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

static BOOL CPIsBluetoothAttempt(NSUInteger attempt) {
    for (size_t i = 0; i < sizeof(kCPBluetoothAttempts) / sizeof(kCPBluetoothAttempts[0]); i++) {
        if (kCPBluetoothAttempts[i] == attempt) return YES;
    }
    return NO;
}

// The cars to call: the saved car (or the remembered one after a carkitd
// restart) plus any car on Bluetooth right now, which is in reach either way.
// Only with nothing at all to go on are all wireless cars tried, so a run is
// never stuck calling nobody.
static NSSet *CPReconnectVehicles(CRCarKitServiceAgent *agent) {
    NSMutableSet *vehicles = [NSMutableSet setWithSet:CPVehiclesOnBluetooth(agent)];
    id saved = gSavedCar ?: CPRememberedCar(agent);
    if (saved) {
        if (!gSavedCar) CPRememberCar(saved, CPCarMatchRemembered);
        [vehicles addObject:saved];
    }
    if (!vehicles.count) {
        for (id vehicle in CPStoredVehicles(agent)) {
            if (CPVehicleAddress(vehicle)) [vehicles addObject:vehicle];
        }
    }
    return vehicles;
}

static void CPReconnectFinished(void) {
    gReconnectAttempt = 0;
    CPSetReconnecting(NO);
}

// One step of the sequence. extra is a one-off try when the car shows up by
// itself, outside the regular schedule.
static void CPReconnectStep(NSUInteger generation, BOOL extra, uint64_t flags) {
    CRCarKitServiceAgent *agent = gAgent;
    if (!agent || generation != gReconnectGeneration) return;
    if (gConnected || CPIsPaused()) {
        if (!extra) CPReconnectFinished();
        return;
    }
    if (![agent respondsToSelector:@selector(attemptConnectionWithVehicles:)]) {
        CPReconnectFinished();
        return;
    }

    NSUInteger attempt = extra ? gReconnectAttempt : ++gReconnectAttempt;
    NSSet *vehicles = CPReconnectVehicles(agent);
    NSUInteger onBluetooth = CPVehiclesOnBluetooth(agent).count;
    NSUInteger onIAP = CPVehiclesOnIAP(agent);

    @try {
        if (!extra && CPIsBluetoothAttempt(attempt) && vehicles.count) {
            if (CPCallActive()) {
                flags |= kCPReconnectCallWait;
                [agent attemptConnectionWithVehicles:vehicles];
            } else if (CPRestartBluetooth(agent, vehicles)) {
                flags |= kCPReconnectBluetooth;
            } else {
                [agent attemptConnectionWithVehicles:vehicles];
            }
        } else if (vehicles.count) {
            [agent attemptConnectionWithVehicles:vehicles];
        }
    } @catch (NSException *e) {
        CPLog(@"carkitd: reconnect failed %@", e);
    }
    if (gWiFiAsked) flags |= kCPReconnectWiFiAsked;
    gWiFiAsked = NO;

    CPLog(@"carkitd: reconnect attempt %lu, %lu cars, Bluetooth %lu, iAP2 %lu, flags %llx", (unsigned long)attempt,
          (unsigned long)vehicles.count, (unsigned long)onBluetooth, (unsigned long)onIAP, flags);
    CPReportReconnect(CPReconnectPack((unsigned)attempt, (unsigned)vehicles.count, (unsigned)onBluetooth, (unsigned)onIAP, flags));
    if (extra) return;

    NSTimeInterval elapsed = CFAbsoluteTimeGetCurrent() - gReconnectStart;
    if (!vehicles.count || elapsed >= kCPReconnectWindow) {
        CPLog(@"carkitd: giving up after %.0f s", elapsed);
        CPReportReconnect(CPReconnectPack((unsigned)attempt, (unsigned)vehicles.count, (unsigned)onBluetooth, (unsigned)onIAP, kCPReconnectGaveUp));
        CPReconnectFinished();
        return;
    }

    // The first try gets a few seconds, a Bluetooth restart longer to come
    // back up, the next few are spaced out and the rest wait 45 seconds.
    int64_t wait = attempt == 1 ? 8 : ((flags & kCPReconnectBluetooth) ? 10 : (attempt < 6 ? 12 : 45));
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, wait * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        CPReconnectStep(generation, NO, 0);
    });
}

// Starts the sequence from the beginning, replacing any run in progress.
static void CPStartReconnect(uint64_t flags, NSTimeInterval delay) {
    NSUInteger generation = ++gReconnectGeneration;
    gReconnectAttempt = 0;
    gReconnectStart = CFAbsoluteTimeGetCurrent();
    gWiFiAsked = NO;
    CPSetReconnecting(YES);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        CPReconnectStep(generation, NO, flags);
    });
}

// Reconnect Now, from Settings, Control Center, the alert or a reset. Runs
// whenever there is any car to call, even with nothing on Bluetooth: that is
// exactly when the car needs its Bluetooth link brought back. Asked before
// carkitd is ready, it runs once the service agent exists.

static void CPManualReconnect(void) {
    CRCarKitServiceAgent *agent = gAgent;
    if (CPIsPaused() || gConnected) return;
    if (!agent) {
        CPLog(@"carkitd: reconnect requested before the agent, holding it");
        gPendingReconnect = YES;
        return;
    }
    gPendingReconnect = NO;
    if (!CPReconnectVehicles(agent).count) {
        CPLog(@"carkitd: reconnect requested with no car paired");
        CPReportReconnect(CPReconnectPack(0, 0, 0, 0, kCPReconnectGaveUp | kCPReconnectManual));
        return;
    }
    CPLog(@"carkitd: reconnect requested");
    CPStartReconnect(kCPReconnectManual, 0.2);
}

// Self-healing: a car came back on Bluetooth with CarPlay allowed and no
// run going, yet no session shows up. iOS normally starts CarPlay by itself
// here; if it has not after 15 seconds, give it the same nudge a resume does.
// At most once every two minutes.
static void CPNudgeIfStuck(void) {
    static CFAbsoluteTime last;
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (now - last < 120) return;
    last = now;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 15 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        CRCarKitServiceAgent *agent = gAgent;
        if (!agent || gConnected || CPIsPaused() || CPIsReconnecting()) return;
        if (![agent respondsToSelector:@selector(attemptConnectionWithVehicles:)]) return;
        // Only cars that are really here: headphones connecting must not
        // send the phone calling a parked car.
        NSMutableSet *vehicles = [NSMutableSet setWithSet:CPVehiclesOnBluetooth(agent)];
        for (id link in CPMessagingVehicles(agent)) {
            id match = CPStoredMatch(agent, link, YES);
            if (match) [vehicles addObject:match];
        }
        if (!vehicles.count) return;
        CPLog(@"carkitd: car is back but CarPlay is not, nudging");
        @try {
            [agent attemptConnectionWithVehicles:vehicles];
        } @catch (NSException *e) {
            return;
        }
        CPReportReconnect(CPReconnectPack(0, (unsigned)vehicles.count, (unsigned)CPVehiclesOnBluetooth(agent).count,
                                          (unsigned)CPVehiclesOnIAP(agent), kCPReconnectCarCalled));
    });
}

// The car came back on Bluetooth or iAP2 by itself while a reconnect is
// running: that is the best moment to tell it CarPlay is available again.
static void CPCarCameBack(NSString *how) {
    if (!gConnected && !CPIsPaused() && !CPIsReconnecting()) {
        CPNudgeIfStuck();
        return;
    }
    if (!gReconnectAttempt || !CPIsReconnecting() || gConnected || CPIsPaused()) return;
    CPLog(@"carkitd: car back on %@", how);
    NSUInteger generation = gReconnectGeneration;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        CPReconnectStep(generation, YES, kCPReconnectCarCalled);
    });
}

static void (*orig_didConnectBluetooth)(id, SEL, id, id);
static void hook_didConnectBluetooth(id self, SEL _cmd, id address, id reply) {
    orig_didConnectBluetooth(self, _cmd, address, reply);
    dispatch_async(dispatch_get_main_queue(), ^{ CPCarCameBack(@"Bluetooth"); });
}

static void (*orig_didConnectMessaging)(id, SEL, id);
static void hook_didConnectMessaging(id self, SEL _cmd, id vehicles) {
    orig_didConnectMessaging(self, _cmd, vehicles);
    dispatch_async(dispatch_get_main_queue(), ^{ CPCarCameBack(@"iAP2"); });
}

static void (*orig_requestWiFi)(id, SEL, id);
static void hook_requestWiFi(id self, SEL _cmd, id vehicle) {
    gWiFiAsked = YES;
    orig_requestWiFi(self, _cmd, vehicle);
}

// Hooks a method only when the class really has it, so a different iOS
// version just goes without that trigger.
static BOOL CPHookIfPresent(Class cls, SEL sel, IMP replacement, IMP *original) {
    if (!cls || !class_getInstanceMethod(cls, sel)) return NO;
    MSHookMessageEx(cls, sel, replacement, original);
    return YES;
}

static void CPInstallCarCallbacks(void) {
    Class agent = objc_getClass("CRCarKitServiceAgent");
    BOOL bt = CPHookIfPresent(agent, @selector(handleDidConnectBluetoothAddress:reply:), (IMP)hook_didConnectBluetooth, (IMP *)&orig_didConnectBluetooth);
    BOOL iap = CPHookIfPresent(agent, @selector(handleDidConnectMessagingToVehicles:), (IMP)hook_didConnectMessaging, (IMP *)&orig_didConnectMessaging);
    BOOL wifi = CPHookIfPresent(agent, @selector(_requestWiFiCredentialsIfNecessaryForApprovedMessagingVehicle:), (IMP)hook_requestWiFi, (IMP *)&orig_requestWiFi);
    if (bt || iap) CPMarkHook(CPHookCarCallbacks);
    CPLog(@"carkitd: car callbacks Bluetooth %d iAP2 %d Wi-Fi %d", bt, iap, wifi);
}

// An open-ended pause ends once no car has been on Bluetooth or iAP2 for ten
// minutes, so the next drive does not start with CarPlay blocked.
static const NSTimeInterval kCPLeftCarAfter = 600;
static dispatch_source_t gLeftCarTimer;
static CFAbsoluteTime gNoCarSince;
static BOOL gLeftCar;

static void CPStopLeftCarWatch(void) {
    if (gLeftCarTimer) dispatch_source_cancel(gLeftCarTimer);
    gLeftCarTimer = nil;
    gNoCarSince = 0;
}

static void CPStartLeftCarWatch(void) {
    CPStopLeftCarWatch();
    gLeftCarTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
    dispatch_source_set_timer(gLeftCarTimer, dispatch_time(DISPATCH_TIME_NOW, 30 * NSEC_PER_SEC), 30 * NSEC_PER_SEC, 5 * NSEC_PER_SEC);
    dispatch_source_set_event_handler(gLeftCarTimer, ^{
        CRCarKitServiceAgent *agent = gAgent;
        if (CPReadState() != UINT64_MAX || !agent) {
            CPStopLeftCarWatch();
            return;
        }
        if (CPCarNearby(agent)) {
            gNoCarSince = 0;
            return;
        }
        CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
        if (!gNoCarSince) gNoCarSince = now;
        if (now - gNoCarSince < kCPLeftCarAfter) return;
        CPLog(@"carkitd: no car nearby for %.0f s, ending the pause", now - gNoCarSince);
        CPStopLeftCarWatch();
        gLeftCar = YES;
        notify_post(kCPLeftCarNotification);
    });
    dispatch_resume(gLeftCarTimer);
}

static void CPCarkitdStateChanged(void);

// carkitd keeps its own timer for an auto resume, so it never depends on
// SpringBoard being around to tell it the pause is over. During a phone call
// it waits for the call to end.
static dispatch_source_t gCarkitdResumeTimer;

static void CPArmCarkitdResume(int64_t delay) {
    if (gCarkitdResumeTimer) dispatch_source_cancel(gCarkitdResumeTimer);
    gCarkitdResumeTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
    dispatch_source_set_timer(gCarkitdResumeTimer, dispatch_walltime(NULL, delay * NSEC_PER_SEC), DISPATCH_TIME_FOREVER, NSEC_PER_SEC);
    dispatch_source_set_event_handler(gCarkitdResumeTimer, ^{
        dispatch_source_cancel(gCarkitdResumeTimer);
        gCarkitdResumeTimer = nil;
        if (CPIsPaused()) return;
        if (CPCallActive()) {
            CPLog(@"carkitd: pause expired during a call, waiting");
            CPArmCarkitdResume(10);
            return;
        }
        CPLog(@"carkitd: pause expired");
        CPCarkitdStateChanged();
    });
    dispatch_resume(gCarkitdResumeTimer);
}

static void CPScheduleCarkitdResume(void) {
    if (gCarkitdResumeTimer) {
        dispatch_source_cancel(gCarkitdResumeTimer);
        gCarkitdResumeTimer = nil;
    }
    uint64_t state = CPReadState();
    if (state == 0 || state == UINT64_MAX || !CPStateIsPaused(state)) return;
    uint64_t now = (uint64_t)time(NULL);
    CPArmCarkitdResume((int64_t)(state - now) + 1);
}

static BOOL gWasPaused;

static void CPCarkitdStateChanged(void) {
    CRCarKitServiceAgent *agent = gAgent;
    if (!agent) {
        CPLog(@"carkitd: no service agent yet");
        return;
    }
    BOOL paused = CPIsPaused();
    BOOL wasPaused = gWasPaused;
    gWasPaused = paused;
    CPLog(@"carkitd: state changed, paused=%d", paused);
    @try {
        if (paused && [agent respondsToSelector:@selector(_dismissReconnectionEnableWiFiAlertExceptForVehicle:)]) {
            [agent _dismissReconnectionEnableWiFiAlertExceptForVehicle:nil];
        }
        if (paused && !wasPaused) {
            // Remember the car to call back on resume: the one this CarPlay
            // session runs with. Paused again before CarPlay came back, there
            // is no session to look at, so the car saved last time stays.
            if (gConnected) {
                CPCarMatch how = CPCarMatchNone;
                id car = CPIdentifyCar(agent, CPCurrentSession(agent), &how);
                if (car) CPRememberCar(car, how);
            } else if (!gSavedCar) {
                id car = CPRememberedCar(agent);
                if (car) CPRememberCar(car, CPCarMatchRemembered);
            }
            NSString *name = CPVehicleName(gSavedCar);
            if (name) CPPublishCarName(name);
            static int token = -1;
            CPHoldState(kCPPausedCarNotification, &token, gSavedCar ? (uint64_t)gSavedHow : 0);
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

    CPScheduleCarkitdResume();
    if (paused && CPReadState() == UINT64_MAX) CPStartLeftCarWatch();
    else CPStopLeftCarWatch();

    if (paused) {
        ++gReconnectGeneration;
        CPReconnectFinished();
    } else if (wasPaused && gLeftCar) {
        // Ended because the car is gone: nothing to call back. The car finds
        // the phone by itself on the next drive.
        CPLog(@"carkitd: pause ended after leaving the car, not reconnecting");
    } else if (wasPaused && !gConnected) {
        // Give the allowed-changed handling a moment to settle first.
        CPStartReconnect(0, 1.5);
    }
    if (!paused) gLeftCar = NO;
}

#pragma mark - SpringBoard

static dispatch_source_t gResumeTimer;
static BOOL gWaitingForCall;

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
        // Moving audio back to the car mid-call is jarring, so a call holds
        // the pause until it ends.
        if (CPCallActive()) {
            if (!gWaitingForCall) CPEvent(@"Auto resume waiting for the call to end");
            gWaitingForCall = YES;
            CPWriteState((uint64_t)time(NULL) + 10);
            return;
        }
        CPEvent(gWaitingForCall ? @"Auto resume after the call" : @"Auto resume");
        gWaitingForCall = NO;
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

#pragma mark Volume

// Ending CarPlay moves audio to another output, which has its own volume, and
// some cars set that to zero. CarPause notes the volume when it pauses and,
// if it drops to nothing right after, puts it back. Capped at half, since the
// new output may be the car's Bluetooth audio, which can be much louder.

@interface AVSystemController : NSObject
+ (instancetype)sharedAVSystemController;
- (BOOL)getActiveCategoryVolume:(float *)volume andName:(NSString **)name;
- (BOOL)setActiveCategoryVolumeTo:(float)volume;
@end

static float gPauseVolume = -1;
static NSUInteger gVolumeWatch;

static AVSystemController *CPAudio(void) {
    static Class cls;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        dlopen("/System/Library/PrivateFrameworks/Celestial.framework/Celestial", RTLD_LAZY);
        cls = objc_getClass("AVSystemController");
    });
    if (![cls respondsToSelector:@selector(sharedAVSystemController)]) return nil;
    AVSystemController *audio = [cls sharedAVSystemController];
    if (![audio respondsToSelector:@selector(getActiveCategoryVolume:andName:)] ||
        ![audio respondsToSelector:@selector(setActiveCategoryVolumeTo:)]) return nil;
    return audio;
}

static float CPVolume(void) {
    float volume = -1;
    NSString *name = nil;
    @try {
        if (![CPAudio() getActiveCategoryVolume:&volume andName:&name]) return -1;
    } @catch (NSException *e) {
        return -1;
    }
    return volume;
}

// Checks a few times over the next seconds, while the audio settles on its
// new output, and stops as soon as the volume is fine or the user changes it.
static void CPWatchVolume(float target, NSString *when) {
    NSUInteger watch = ++gVolumeWatch;
    if (target <= 0.02) return;
    double delays[] = {1, 2.5, 4, 6, 9};
    for (size_t i = 0; i < sizeof(delays) / sizeof(delays[0]); i++) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delays[i] * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            if (watch != gVolumeWatch) return;
            float now = CPVolume();
            if (now < 0 || now > 0.02) return;
            @try {
                [CPAudio() setActiveCategoryVolumeTo:target];
            } @catch (NSException *e) {
                return;
            }
            gVolumeWatch++;
            CPEvent(@"Volume was muted %@, set back to %.0f%%", when, target * 100);
        });
    }
}

static void CPPause(NSString *source) {
    gWaitingForCall = NO;
    gPauseVolume = CPVolume();
    if (gPauseVolume >= 0) CPWatchVolume(MIN(gPauseVolume, 0.5f), @"after pausing");
    int minutes = CPPauseMinutes();
    uint64_t state = minutes == 0 ? UINT64_MAX : (uint64_t)time(NULL) + (uint64_t)minutes * 60;
    CPEvent(@"Pause from %@ (%@, CarPlay %@)", source,
            minutes == 0 ? @"until resumed" : [NSString stringWithFormat:@"%d min", minutes],
            CPIsConnected() ? @"connected" : @"not connected");
    CPWriteState(state);
}

static void CPResume(NSString *source) {
    gWaitingForCall = NO;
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

#pragma mark Gave up alert

typedef struct __CFUserNotification *CFUserNotificationRef;
extern CFUserNotificationRef CFUserNotificationCreate(CFAllocatorRef, CFTimeInterval, CFOptionFlags, SInt32 *, CFDictionaryRef);
extern SInt32 CFUserNotificationReceiveResponse(CFUserNotificationRef, CFTimeInterval, CFOptionFlags *);
extern const CFStringRef kCFUserNotificationAlertHeaderKey;
extern const CFStringRef kCFUserNotificationAlertMessageKey;
extern const CFStringRef kCFUserNotificationDefaultButtonTitleKey;
extern const CFStringRef kCFUserNotificationAlternateButtonTitleKey;
#define kCPUserNotificationDefaultResponse 0

// Tells the user CarPlay did not come back, with a button to try again. Runs
// on a background queue since waiting for the answer blocks.
static void CPShowGaveUp(BOOL canRetry) {
    static BOOL showing;
    if (showing || CPIsConnected() || CPIsPaused()) return;
    showing = YES;
    NSString *car = CPReadCarName();
    NSString *message = canRetry
        ? [NSString stringWithFormat:@"CarPlay did not come back%@ after 10 minutes of trying. Turning the car off and on again also brings it back.", car ? [NSString stringWithFormat:@" on %@", car] : @""]
        : @"There is no paired CarPlay car to reconnect to.";
    NSMutableDictionary *info = [@{
        (__bridge NSString *)kCFUserNotificationAlertHeaderKey: @"CarPlay Did Not Reconnect",
        (__bridge NSString *)kCFUserNotificationAlertMessageKey: message,
    } mutableCopy];
    if (canRetry) {
        info[(__bridge NSString *)kCFUserNotificationDefaultButtonTitleKey] = @"Try Again";
        info[(__bridge NSString *)kCFUserNotificationAlternateButtonTitleKey] = @"Close";
    } else {
        info[(__bridge NSString *)kCFUserNotificationDefaultButtonTitleKey] = @"OK";
    }
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        SInt32 error = 0;
        CFUserNotificationRef note = CFUserNotificationCreate(kCFAllocatorDefault, 0, 0, &error, (__bridge CFDictionaryRef)info);
        CFOptionFlags response = 1;
        if (note) {
            CFUserNotificationReceiveResponse(note, 0, &response);
            CFRelease(note);
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            showing = NO;
            if (canRetry && note && (response & 0x3) == kCPUserNotificationDefaultResponse) {
                CPEvent(@"Reconnect again from the alert");
                notify_post(kCPReconnectNowNotification);
            }
        });
    });
}

// Turns carkitd's packed reconnect report into an event log line.
static void CPLogReconnect(uint64_t value) {
    unsigned attempt = CPReconnectAttempt(value), tried = CPReconnectTried(value);
    if (value & kCPReconnectGaveUp) {
        if (tried) CPEvent(@"Reconnect gave up after attempt %u (Bluetooth %u, iAP2 %u)", attempt, CPReconnectOnBT(value), CPReconnectOnIAP(value));
        else if (value & kCPReconnectManual) CPEvent(@"Reconnect asked for with no car paired");
        else CPEvent(@"Reconnect found no paired car");
        // Only worth an alert while still in the car, or when asked by hand.
        if ((tried && CPReconnectOnBT(value)) || (value & kCPReconnectManual)) CPShowGaveUp(tried != 0);
        return;
    }
    NSMutableArray *notes = [NSMutableArray array];
    [notes addObject:[NSString stringWithFormat:@"Bluetooth %u, iAP2 %u", CPReconnectOnBT(value), CPReconnectOnIAP(value)]];
    if (value & kCPReconnectManual) [notes addObject:@"by hand"];
    if (value & kCPReconnectCarCalled) [notes addObject:@"car came back"];
    if (value & kCPReconnectBluetooth) [notes addObject:@"Bluetooth restarted"];
    if (value & kCPReconnectCallWait) [notes addObject:@"Bluetooth restart skipped for a call"];
    if (value & kCPReconnectWiFiAsked) [notes addObject:@"asked for Wi-Fi"];
    CPEvent(@"Reconnect attempt %u (%u car%@, %@)", attempt, tried, tried == 1 ? @"" : @"s", [notes componentsJoinedByString:@", "]);
}

// Keeps the remembered car's identifier in notifyd for carkitd and saves it
// in preferences, so it is back after a respring or a reboot.
static void CPRestoreCarID(void) {
    static int held[2];
    for (int i = 0; i < 2; i++) {
        char name[96];
        CPCarIDName(name, sizeof(name), i);
        notify_register_check(name, &held[i]);
    }
    uuid_t current;
    if (!CPReadCarID(current)) {
        CFPreferencesAppSynchronize(kCPPrefsDomain);
        NSString *saved = CFBridgingRelease(CFPreferencesCopyAppValue(CFSTR("LastCarID"), kCPPrefsDomain));
        NSUUID *uuid = [saved isKindOfClass:NSString.class] ? [[NSUUID alloc] initWithUUIDString:saved] : nil;
        if (uuid) {
            uuid_t bytes;
            [uuid getUUIDBytes:bytes];
            uint64_t halves[2];
            memcpy(halves, bytes, 16);
            for (int i = 0; i < 2; i++) notify_set_state(held[i], halves[i]);
        }
    }
    int token;
    notify_register_dispatch(kCPCarIDNotification, &token, dispatch_get_main_queue(), ^(int t) {
        uuid_t bytes;
        if (!CPReadCarID(bytes)) return;
        NSString *value = [[NSUUID alloc] initWithUUIDBytes:bytes].UUIDString;
        CFPreferencesSetAppValue(CFSTR("LastCarID"), (__bridge CFStringRef)value, kCPPrefsDomain);
        CFPreferencesAppSynchronize(kCPPrefsDomain);
    });
}

static void CPSetUpSpringBoard(void) {
    // Pick up a pause that outlived a respring, or clear one that expired.
    uint64_t state = CPReadState();
    CPEvent(@"SpringBoard started, %@, CarPlay %@", CPDescribeState(state), CPIsConnected() ? @"connected" : @"not connected");
    if (state != 0 && !CPStateIsPaused(state)) CPWriteState(0);
    else CPScheduleResume(state);
    CPMarkHook(CPHookSpringBoard);

    CPRestoreCarID();

    // Taps closer together than a second are one tap, so a quick double tap
    // never leaves carkitd half way between pausing and resuming.
    BOOL (^settled)(void) = ^BOOL {
        static CFAbsoluteTime last;
        CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
        if (now - last < 1.0) {
            CPEvent(@"Ignored a second tap within a second");
            return NO;
        }
        last = now;
        return YES;
    };
    int token;
    notify_register_dispatch(kCPToggleNotification, &token, dispatch_get_main_queue(), ^(int t) {
        if (!settled()) return;
        if (CPIsPaused()) CPResume(@"toggle"); else CPPause(@"toggle");
    });
    notify_register_dispatch(kCPPauseNotification, &token, dispatch_get_main_queue(), ^(int t) {
        if (!settled() || CPIsPaused()) return;
        CPPause(@"Control Center");
    });
    notify_register_dispatch(kCPResumeNotification, &token, dispatch_get_main_queue(), ^(int t) {
        if (!settled() || !CPIsPaused()) return;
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
            // Then reconnect, rather than wait for the car to try again. A
            // fresh carkitd holds the request until it is ready.
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                if (!CPIsConnected()) notify_post(kCPReconnectNowNotification);
            });
        });
    });
    notify_register_dispatch(kCPConnectedNotification, &token, dispatch_get_main_queue(), ^(int t) {
        BOOL connected = CPIsConnected();
        CPEvent(@"CarPlay %@", connected ? @"connected" : @"disconnected");
        if (connected && gPauseVolume > 0.02 && !CPIsPaused()) {
            CPWatchVolume(gPauseVolume, @"after CarPlay came back");
            gPauseVolume = -1;
        }
    });
    notify_register_dispatch(kCPPausedCarNotification, &token, dispatch_get_main_queue(), ^(int t) {
        uint64_t how = 0;
        notify_get_state(t, &how);
        NSString *car = CPReadCarName();
        if (how) CPEvent(@"Saved %@ to bring back, %@", car ?: @"a car", CPDescribeMatch((CPCarMatch)how));
        else CPEvent(@"Could not tell which car this is, will call any car in reach");
    });
    notify_register_dispatch(kCPLeftCarNotification, &token, dispatch_get_main_queue(), ^(int t) {
        if (CPReadState() != UINT64_MAX) return;
        CPEvent(@"Pause ended, no car nearby for 10 min");
        CPWriteState(0);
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
        CPLogReconnect(value);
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
                CPInstallCarCallbacks();
            }
            gWasPaused = CPIsPaused();
            // Control Center holds the name open, so a run cut short by a
            // carkitd restart would otherwise still show as reconnecting.
            CPSetReconnecting(NO);
            int token;
            notify_register_dispatch(kCPStateNotification, &token, dispatch_get_main_queue(), ^(int t) {
                CPCarkitdStateChanged();
            });
            // A pause can outlive a carkitd restart; pick up its resume time.
            dispatch_async(dispatch_get_main_queue(), ^{
                CPScheduleCarkitdResume();
                if (CPReadState() == UINT64_MAX) CPStartLeftCarWatch();
            });
            notify_register_dispatch(kCPReconnectNowNotification, &token, dispatch_get_main_queue(), ^(int t) {
                CPManualReconnect();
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
