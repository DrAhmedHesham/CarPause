#pragma once

#import <Foundation/Foundation.h>
#include <notify.h>
#include <stdint.h>
#include <time.h>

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
// state = (attempt << 16) | 0x8000 if it restarted Bluetooth | cars tried.
#define kCPReconnectNotification "com.drahmedhesham.carpause.reconnect"
#define kCPReconnectBluetooth 0x8000ULL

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
