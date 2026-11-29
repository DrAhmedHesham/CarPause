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

static inline int CPConnectedToken(void) {
    static int token = -1;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        if (notify_register_check(kCPConnectedNotification, &token) != NOTIFY_STATUS_OK) token = -1;
    });
    return token;
}

static inline BOOL CPIsConnected(void) {
    int token = CPConnectedToken();
    if (token < 0) return NO;
    uint64_t state = 0;
    if (notify_get_state(token, &state) != NOTIFY_STATUS_OK) return NO;
    return state != 0;
}
