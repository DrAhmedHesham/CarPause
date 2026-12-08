#pragma once

#import <Foundation/Foundation.h>
#include <notify.h>
#include <stdint.h>
#include <time.h>
#include <uuid/uuid.h>

// Pause state lives in notifyd rather than a file, so sandboxed daemons
// (carkitd, bluetoothd, iaptransportd) can read it without file access.
//   0           running normally
//   UINT64_MAX  paused until turned back on
//   otherwise   paused until this Unix time (seconds)
#define kCPStateNotification   "com.drahmedhesham.carpause.state"
#define kCPToggleNotification  "com.drahmedhesham.carpause.toggle"
#define kCPPauseNotification   "com.drahmedhesham.carpause.pause"
#define kCPResumeNotification  "com.drahmedhesham.carpause.resume"
// Clears any pause and asks carkitd to restart itself, for when CarPlay is stuck.
#define kCPResetNotification   "com.drahmedhesham.carpause.reset"
#define kCPRestartCarkitd      "com.drahmedhesham.carpause.restart-carkitd"

#define kCPPrefsDomain         CFSTR("com.drahmedhesham.carpause")
#define kCPPrefsChanged        "com.drahmedhesham.carpause.prefs"
#define kCPDefaultMinutes      5

// Apple's own notification for the Screen Time "CarPlay" restriction.
#define kCPAppleAllowedChanged "com.apple.carplay.allowed-changed"

static inline int CPStateToken(void) {
    static int token = -1;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        if (notify_register_check(kCPStateNotification, &token) != NOTIFY_STATUS_OK) token = -1;
    });
    return token;
}

static inline uint64_t CPReadState(void) {
    int token = CPStateToken();
    if (token < 0) return 0;
    uint64_t state = 0;
    if (notify_get_state(token, &state) != NOTIFY_STATUS_OK) return 0;
    return state;
}

static inline BOOL CPStateIsPaused(uint64_t state) {
    if (state == 0) return NO;
    if (state == UINT64_MAX) return YES;
    return (uint64_t)time(NULL) < state;
}

static inline BOOL CPIsPaused(void) {
    return CPStateIsPaused(CPReadState());
}

// Whether a CarPlay session is connected right now. carkitd publishes it,
// state 1 = connected, 0 = not.
#define kCPConnectedNotification "com.drahmedhesham.carpause.connected"

// carkitd reports each reconnect attempt after a resume:
//   bits  0-7   cars tried
//   bits  8-15  paired cars on Bluetooth
//   bits 16-23  cars with a live iAP2 link
//   bits 32-47  attempt number
//   plus the flags below.
#define kCPReconnectNotification "com.drahmedhesham.carpause.reconnect"
#define kCPReconnectBluetooth    (1ULL << 24)  // restarted the car's Bluetooth link
#define kCPReconnectWiFiAsked    (1ULL << 25)  // the car was asked for its Wi-Fi details
#define kCPReconnectCarCalled    (1ULL << 26)  // run because the car came back on Bluetooth or iAP2
#define kCPReconnectGaveUp       (1ULL << 27)  // the retry window ended without CarPlay
#define kCPReconnectManual       (1ULL << 28)  // started from Reconnect Now
#define kCPReconnectCallWait     (1ULL << 29)  // Bluetooth restart skipped for a phone call

static inline uint64_t CPReconnectPack(unsigned attempt, unsigned tried, unsigned bluetooth, unsigned iap, uint64_t flags) {
    return ((uint64_t)(attempt & 0xffff) << 32) | ((uint64_t)MIN(iap, 255u) << 16) |
           ((uint64_t)MIN(bluetooth, 255u) << 8) | MIN(tried, 255u) | flags;
}
#define CPReconnectAttempt(v)   ((unsigned)(((v) >> 32) & 0xffff))
#define CPReconnectTried(v)     ((unsigned)((v) & 0xff))
#define CPReconnectOnBT(v)      ((unsigned)(((v) >> 8) & 0xff))
#define CPReconnectOnIAP(v)     ((unsigned)(((v) >> 16) & 0xff))

// 1 while carkitd is still trying to bring CarPlay back after a resume.
#define kCPReconnectingNotification "com.drahmedhesham.carpause.reconnecting"
// Asks carkitd to run the whole reconnect sequence again.
#define kCPReconnectNowNotification "com.drahmedhesham.carpause.reconnect-now"
// carkitd saved the car to bring back; its name is in the car name state and
// the state says how it was matched.
#define kCPPausedCarNotification    "com.drahmedhesham.carpause.paused-car"

typedef NS_ENUM(NSInteger, CPCarMatch) {
    CPCarMatchNone = 0,
    CPCarMatchCertificate,  // the session's MFi certificate serial
    CPCarMatchName,         // the session's car name
    CPCarMatchBluetooth,    // the only car on Bluetooth
    CPCarMatchIAP,          // the only car with an iAP2 link
    CPCarMatchRemembered,   // the car remembered from before
};

static inline NSString *CPDescribeMatch(CPCarMatch how) {
    switch (how) {
        case CPCarMatchCertificate: return @"matched by its certificate";
        case CPCarMatchName:        return @"matched by name";
        case CPCarMatchBluetooth:   return @"the car on Bluetooth";
        case CPCarMatchIAP:         return @"the car on iAP2";
        case CPCarMatchRemembered:  return @"remembered from before";
        default:                    return @"not identified";
    }
}

// The remembered car's CRVehicle identifier, a UUID in two 8-byte states.
// carkitd writes it when CarPlay connects; SpringBoard holds the names open
// and saves the value, so it outlives carkitd restarts and reboots.
#define kCPCarIDNotification "com.drahmedhesham.carpause.car-id"

static inline uint64_t CPReadNamedState(const char *name);

static inline void CPCarIDName(char *buffer, size_t size, int index) {
    snprintf(buffer, size, "%s.%d", kCPCarIDNotification, index);
}

static inline void CPPublishCarID(const uuid_t identifier) {
    static int tokens[2] = {-1, -1};
    uint64_t halves[2];
    memcpy(halves, identifier, 16);
    for (int i = 0; i < 2; i++) {
        char name[96];
        CPCarIDName(name, sizeof(name), i);
        if (tokens[i] < 0 && notify_register_check(name, &tokens[i]) != NOTIFY_STATUS_OK) {
            tokens[i] = -1;
            return;
        }
        notify_set_state(tokens[i], halves[i]);
    }
    notify_post(kCPCarIDNotification);
}

static inline BOOL CPReadCarID(uuid_t out) {
    uint64_t halves[2] = {0, 0};
    for (int i = 0; i < 2; i++) {
        char name[96];
        CPCarIDName(name, sizeof(name), i);
        halves[i] = CPReadNamedState(name);
    }
    if (!halves[0] && !halves[1]) return NO;
    memcpy(out, halves, 16);
    return YES;
}
// carkitd saw no car on Bluetooth for a while during an open-ended pause.
#define kCPLeftCarNotification      "com.drahmedhesham.carpause.left-car"

static inline uint64_t CPReadNamedState(const char *name) {
    int token;
    if (notify_register_check(name, &token) != NOTIFY_STATUS_OK) return 0;
    uint64_t state = 0;
    notify_get_state(token, &state);
    notify_cancel(token);
    return state;
}

static inline BOOL CPIsReconnecting(void) {
    return CPReadNamedState(kCPReconnectingNotification) != 0;
}

static inline int CPConnectedToken(void) {
    static int token = -1;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        if (notify_register_check(kCPConnectedNotification, &token) != NOTIFY_STATUS_OK) token = -1;
    });
    return token;
}

// Each injected process records when its hooks loaded and which of them took,
// for the debug report: state = (load time << 8) | flags.
#define kCPLoadedPrefix "com.drahmedhesham.carpause.loaded."
enum {
    CPHookCarPlayAllowedFn  = 1 << 0,  // CRIsCarPlayAllowed hooked
    CPHookPreferencesClass  = 1 << 1,  // -[CRCarPlayPreferences isCarPlayAllowed] hooked
    CPHookServiceAgentClass = 1 << 2,  // CRCarKitServiceAgent hooked
    CPHookAgentCaptured     = 1 << 3,  // carkitd service agent found
    CPHookSessionWatcher    = 1 << 4,  // watching CarPlay sessions
    CPHookSpringBoard       = 1 << 5,  // SpringBoard controller running
    CPHookCarCallbacks      = 1 << 6,  // told when the car comes back on Bluetooth or iAP2
};

static inline uint64_t CPReadLoaded(const char *process) {
    char name[128];
    snprintf(name, sizeof(name), "%s%s", kCPLoadedPrefix, process);
    int token;
    if (notify_register_check(name, &token) != NOTIFY_STATUS_OK) return 0;
    uint64_t state = 0;
    notify_get_state(token, &state);
    notify_cancel(token);
    return state;
}

// The connected or last used car's name. carkitd is sandboxed and cannot
// write files, so the name travels as UTF-8 in eight 8-byte notifyd states.
#define kCPCarNameNotification "com.drahmedhesham.carpause.car"
#define kCPCarNameChunks 8

static inline NSString *CPReadCarName(void) {
    char bytes[kCPCarNameChunks * 8 + 1] = {0};
    for (int i = 0; i < kCPCarNameChunks; i++) {
        char name[96];
        snprintf(name, sizeof(name), "%s.%d", kCPCarNameNotification, i);
        int token;
        if (notify_register_check(name, &token) != NOTIFY_STATUS_OK) return nil;
        uint64_t chunk = 0;
        notify_get_state(token, &chunk);
        notify_cancel(token);
        memcpy(bytes + i * 8, &chunk, 8);
    }
    NSString *car = [NSString stringWithUTF8String:bytes];
    return car.length ? car : nil;
}

// SpringBoard keeps a short log of what CarPause did, for the debug report.
#define kCPEventLogPath @"/var/mobile/Library/Logs/CarPause.log"

static inline BOOL CPIsConnected(void) {
    int token = CPConnectedToken();
    if (token < 0) return NO;
    uint64_t state = 0;
    if (notify_get_state(token, &state) != NOTIFY_STATUS_OK) return NO;
    return state != 0;
}
