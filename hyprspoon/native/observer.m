// hyprspoon/native/observer.m: Native macOS window & application observer
// replacing hs.window.filter with zero main-thread AX blocking.
//
// Threading model:
// - AppKit main thread: NSWorkspace notifications & Lua callback delivery.
// - Dedicated background CFRunLoop thread: per-app AXObserver callbacks.
// - Per-app serial GCD queues: bounded AX attribute reads & classification so
//   a slow/hung app never stalls Hammerspoon or other apps.
//
// Compiled without ARC (matching border.m & slide.m).

#import <AppKit/AppKit.h>
#import <ApplicationServices/ApplicationServices.h>
#import <CoreGraphics/CoreGraphics.h>
#import <dlfcn.h>
#import <os/lock.h>
#import <pthread.h>
#import <stdatomic.h>
#import <stdbool.h>
#import <stdint.h>
#import <stdlib.h>
#import <string.h>
#import <strings.h>
#import <unistd.h>

#include "luacall.h"

extern AXError _AXUIElementGetWindow(AXUIElementRef, CGWindowID *);

// ---------------------------------------------------------------------------
// SkyLight helpers (level, bounds, active-Space filtering)
// ---------------------------------------------------------------------------

static int (*sSLSMainConnectionID)(void) = NULL;
static CGError (*sSLSGetWindowBounds)(int, uint32_t, CGRect *) = NULL;
static CGError (*sSLSGetWindowLevel)(int, uint32_t, int64_t *) = NULL;
static CFArrayRef (*sSLSCopySpacesForWindows)(int, int, CFArrayRef) = NULL;
static CFArrayRef (*sSLSCopyManagedDisplaySpaces)(int) = NULL;
static bool sSLLoaded = false;

static void ensureSkyLight(void) {
    if (sSLLoaded) return;
    sSLLoaded = true;
    dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY);
    sSLSMainConnectionID = dlsym(RTLD_DEFAULT, "SLSMainConnectionID");
    sSLSGetWindowBounds = dlsym(RTLD_DEFAULT, "SLSGetWindowBounds");
    sSLSGetWindowLevel = dlsym(RTLD_DEFAULT, "SLSGetWindowLevel");
    sSLSCopySpacesForWindows = dlsym(RTLD_DEFAULT, "SLSCopySpacesForWindows");
    sSLSCopyManagedDisplaySpaces = dlsym(RTLD_DEFAULT, "SLSCopyManagedDisplaySpaces");
}

static bool slWindowBounds(uint32_t wid, CGRect *out) {
    ensureSkyLight();
    if (!sSLSMainConnectionID || !sSLSGetWindowBounds || !wid || !out) return false;
    CGRect r = CGRectZero;
    if (sSLSGetWindowBounds(sSLSMainConnectionID(), wid, &r) != kCGErrorSuccess) return false;
    if (!isfinite(r.origin.x) || !isfinite(r.origin.y) || !isfinite(r.size.width) || !isfinite(r.size.height)) {
        return false;
    }
    *out = r;
    return true;
}

static bool slWindowLevel(uint32_t wid, int64_t *out) {
    ensureSkyLight();
    if (!sSLSMainConnectionID || !sSLSGetWindowLevel || !wid || !out) return false;
    return sSLSGetWindowLevel(sSLSMainConnectionID(), wid, out) == kCGErrorSuccess;
}

// Checks whether `wid` resides on at least one currently active macOS Space
// (or returns true if SkyLight space APIs are unavailable).
static bool slWindowOnCurrentSpace(uint32_t wid) {
    ensureSkyLight();
    if (!sSLSMainConnectionID || !sSLSCopySpacesForWindows || !sSLSCopyManagedDisplaySpaces || !wid) {
        return true;
    }
    int cid = sSLSMainConnectionID();
    CFArrayRef displays = sSLSCopyManagedDisplaySpaces(cid);
    if (!displays) return true;

    uint64_t activeSpaces[32];
    int activeCount = 0;
    CFIndex dCount = CFArrayGetCount(displays);
    for (CFIndex i = 0; i < dCount && activeCount < 32; i++) {
        CFDictionaryRef disp = (CFDictionaryRef)CFArrayGetValueAtIndex(displays, i);
        if (!disp || CFGetTypeID(disp) != CFDictionaryGetTypeID()) continue;
        CFDictionaryRef cur = (CFDictionaryRef)CFDictionaryGetValue(disp, CFSTR("Current Space"));
        if (!cur || CFGetTypeID(cur) != CFDictionaryGetTypeID()) continue;
        CFNumberRef sidNum = (CFNumberRef)CFDictionaryGetValue(cur, CFSTR("id64"));
        if (!sidNum) sidNum = (CFNumberRef)CFDictionaryGetValue(cur, CFSTR("ManagedSpaceID"));
        uint64_t sid = 0;
        if (sidNum && CFGetTypeID(sidNum) == CFNumberGetTypeID()
            && CFNumberGetValue(sidNum, kCFNumberSInt64Type, &sid) && sid) {
            activeSpaces[activeCount++] = sid;
        }
    }
    CFRelease(displays);
    if (activeCount == 0) return true;

    CFNumberRef wNum = CFNumberCreate(NULL, kCFNumberSInt32Type, &wid);
    const void *vals[] = { wNum };
    CFArrayRef wArr = CFArrayCreate(NULL, vals, 1, &kCFTypeArrayCallBacks);
    CFRelease(wNum);
    CFArrayRef spaces = sSLSCopySpacesForWindows(cid, 0x7, wArr);
    CFRelease(wArr);
    if (!spaces) return true;

    bool match = false;
    CFIndex sCount = CFArrayGetCount(spaces);
    if (sCount == 0) {
        match = false;
    } else {
        for (CFIndex i = 0; i < sCount && !match; i++) {
            CFNumberRef n = (CFNumberRef)CFArrayGetValueAtIndex(spaces, i);
            uint64_t sid = 0;
            if (n && CFNumberGetValue(n, kCFNumberSInt64Type, &sid)) {
                for (int j = 0; j < activeCount; j++) {
                    if (activeSpaces[j] == sid) { match = true; break; }
                }
            }
        }
    }
    CFRelease(spaces);
    return match;
}

// ---------------------------------------------------------------------------
// Classification & exclusions (matching hyprspoon/util.lua + system overlays)
// ---------------------------------------------------------------------------

static bool isSystemExcludedBundle(const char *bundleID, const char *appName) {
    static const char *const kExcludedBundles[] = {
        "com.apple.dock",
        "com.apple.WindowManager",
        "com.apple.controlcenter",
        "com.apple.notificationcenterui",
        "com.apple.Spotlight",
        "com.apple.systemuiserver",
        "com.apple.loginwindow",
        "com.apple.screencaptureui",
        "com.apple.universalcontrol",
        "com.apple.TextInputMenuAgent",
        "com.apple.TextInputSwitcher",
        "com.apple.PressAndHold",
        "com.apple.OSDUIHelper",
        "com.apple.Siri",
        "com.apple.AirPlayUIAgent",
        "com.apple.WiFiAgent",
        "com.apple.WallpaperAgent",
        "com.apple.ScreenContinuityShell",
        "com.apple.CoreLocationAgent",
        "com.apple.UserNotificationCenter",
        "com.apple.SecurityAgent",
    };
    if (bundleID && bundleID[0]) {
        for (size_t i = 0; i < sizeof(kExcludedBundles) / sizeof(kExcludedBundles[0]); i++) {
            if (strcmp(bundleID, kExcludedBundles[i]) == 0) return true;
        }
    }
    static const char *const kExcludedNames[] = {
        "Dock", "WindowManager", "Control Center", "Notification Center",
        "Spotlight", "SystemUIServer", "Wallpaper", "OSDUIHelper", "Siri",
    };
    if (appName && appName[0]) {
        for (size_t i = 0; i < sizeof(kExcludedNames) / sizeof(kExcludedNames[0]); i++) {
            if (strcmp(appName, kExcludedNames[i]) == 0) return true;
        }
    }
    return false;
}

static bool isPiPTitle(const char *title) {
    if (!title || !title[0]) return false;
    return strcasecmp(title, "Picture in Picture") == 0
        || strcasecmp(title, "Picture-in-Picture") == 0
        || strcasecmp(title, "PiP") == 0;
}

static bool isManagedSubrole(const char *subrole) {
    if (!subrole || !subrole[0]) return false;
    return strcmp(subrole, "AXStandardWindow") == 0
        || strcmp(subrole, "AXDialog") == 0
        || strcmp(subrole, "AXFloatingWindow") == 0
        || strcmp(subrole, "AXSystemDialog") == 0;
}

// ---------------------------------------------------------------------------
// Per-app state & ignored app list
// ---------------------------------------------------------------------------

#define MAX_APPS 256
#define MAX_WIDS_PER_APP 128
#define MAX_IGNORED 64

typedef struct {
    pid_t pid;
    char appName[128];
    char bundleID[128];
    bool hidden;
    dispatch_queue_t worker;
    AXObserverRef observer;
    AXUIElementRef appElement;
    uint32_t wids[MAX_WIDS_PER_APP];
    AXUIElementRef winEls[MAX_WIDS_PER_APP];
    bool minimized[MAX_WIDS_PER_APP];
    bool fullScreen[MAX_WIDS_PER_APP];
    int widCount;
} ObservedApp;

static void *packRefcon(pid_t pid, uint32_t wid) {
    return (void *)(uintptr_t)(((uint64_t)(uint32_t)pid << 32) | (uint64_t)wid);
}

static void unpackRefcon(void *refcon, pid_t *outPid, uint32_t *outWid) {
    uint64_t packed = (uint64_t)(uintptr_t)refcon;
    if (outPid) *outPid = (pid_t)(uint32_t)(packed >> 32);
    if (outWid) *outWid = (uint32_t)(packed & 0xFFFFFFFFu);
}

static ObservedApp *gApps[MAX_APPS];
static int gAppCount = 0;
static os_unfair_lock gAppsLock = OS_UNFAIR_LOCK_INIT;

static char gIgnoredApps[MAX_IGNORED][128];
static int gIgnoredCount = 0;

static LuaCallback gCallback = LUA_CALLBACK_NONE;
static atomic_bool gRunning = false;
static atomic_uint_fast64_t gGeneration = 0;

static pthread_t gObsThread;
static CFRunLoopRef gObsLoop = NULL;
static bool gObsThreadRunning = false;
static atomic_bool gObsQuitting = false;
static id gWsObserver = nil;

static bool isUserIgnored(const char *appName) {
    if (!appName || !appName[0]) return false;
    for (int i = 0; i < gIgnoredCount; i++) {
        if (strcmp(gIgnoredApps[i], appName) == 0) return true;
    }
    return false;
}

static ObservedApp *findAppLocked(pid_t pid) {
    for (int i = 0; i < gAppCount; i++) {
        if (gApps[i]->pid == pid) return gApps[i];
    }
    return NULL;
}

static int findWidIndex(const ObservedApp *a, uint32_t wid) {
    for (int i = 0; i < a->widCount; i++) {
        if (a->wids[i] == wid) return i;
    }
    return -1;
}

// ---------------------------------------------------------------------------
// Main-thread Lua event delivery
// ---------------------------------------------------------------------------

static void emitLuaEvent(const char *kind, uint32_t wid, pid_t pid, const char *appName, uint64_t gen) {
    char *kindCopy = kind ? strdup(kind) : NULL;
    char *nameCopy = appName ? strdup(appName) : NULL;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (atomic_load(&gRunning) && atomic_load(&gGeneration) == gen && luaCallbackPush(&gCallback)) {
            lua_pushstring(gCallback.L, kindCopy ? kindCopy : "");
            lua_pushinteger(gCallback.L, (lua_Integer)wid);
            lua_pushinteger(gCallback.L, (lua_Integer)pid);
            lua_pushstring(gCallback.L, nameCopy ? nameCopy : "");
            luaCallbackCall(&gCallback, 4);
        }
        free(kindCopy);
        free(nameCopy);
    });
}

// ---------------------------------------------------------------------------
// Background AXObserver run-loop thread
// ---------------------------------------------------------------------------

static void *obsThreadMain(void *arg) {
    dispatch_semaphore_t ready = (__bridge dispatch_semaphore_t)arg;
    pthread_setname_np("hyprspoon.observer");
    gObsLoop = CFRunLoopGetCurrent();
    CFRetain(gObsLoop);
    dispatch_semaphore_signal(ready);

    while (!atomic_load(&gObsQuitting)) {
        CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.5, true);
    }

    CFRunLoopRef loop = gObsLoop;
    gObsLoop = NULL;
    if (loop) CFRelease(loop);
    return NULL;
}

static void runOnObsThread(bool wait, void (^block)(void)) {
    CFRunLoopRef loop = gObsLoop;
    if (!loop) return;
    if (!wait) {
        void (^copy)(void) = Block_copy(block);
        CFRunLoopPerformBlock(loop, kCFRunLoopCommonModes, ^{
            copy();
            Block_release(copy);
        });
        CFRunLoopWakeUp(loop);
        return;
    }
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    void (^copy)(void) = Block_copy(block);
    CFRunLoopPerformBlock(loop, kCFRunLoopCommonModes, ^{
        copy();
        Block_release(copy);
        dispatch_semaphore_signal(sem);
    });
    CFRunLoopWakeUp(loop);
    dispatch_semaphore_wait(sem, DISPATCH_TIME_FOREVER);
    dispatch_release(sem);
}

// ---------------------------------------------------------------------------
// AX attribute helpers (always called on per-app serial worker queue)
// ---------------------------------------------------------------------------

static char *copyAXString(AXUIElementRef el, CFStringRef attr) {
    CFTypeRef val = NULL;
    if (AXUIElementCopyAttributeValue(el, attr, &val) != kAXErrorSuccess || !val) return NULL;
    char *out = NULL;
    if (CFGetTypeID(val) == CFStringGetTypeID()) {
        CFStringRef s = (CFStringRef)val;
        CFIndex maxLen = CFStringGetMaximumSizeForEncoding(CFStringGetLength(s), kCFStringEncodingUTF8) + 1;
        out = malloc((size_t)maxLen);
        if (out && !CFStringGetCString(s, out, maxLen, kCFStringEncodingUTF8)) {
            free(out);
            out = NULL;
        }
    }
    CFRelease(val);
    return out;
}

static bool copyAXBool(AXUIElementRef el, CFStringRef attr, bool fallback) {
    CFTypeRef val = NULL;
    if (AXUIElementCopyAttributeValue(el, attr, &val) != kAXErrorSuccess || !val) return fallback;
    bool res = fallback;
    if (CFGetTypeID(val) == CFBooleanGetTypeID()) {
        res = CFBooleanGetValue((CFBooleanRef)val);
    }
    CFRelease(val);
    return res;
}

static bool hasAXAttr(AXUIElementRef el, CFStringRef attr) {
    CFTypeRef val = NULL;
    if (AXUIElementCopyAttributeValue(el, attr, &val) == kAXErrorSuccess && val) {
        CFRelease(val);
        return true;
    }
    return false;
}

// Classifies an AX window element; returns true if manageable (and writes
// minimized/fullScreen flags), false if it should be ignored.
static bool classifyWindow(AXUIElementRef win, uint32_t wid, bool *outMin, bool *outFull) {
    int64_t level = 0;
    if (slWindowLevel(wid, &level) && level > 3) return false;

    AXUIElementSetMessagingTimeout(win, 0.25);
    char *role = copyAXString(win, kAXRoleAttribute);
    char *subrole = copyAXString(win, kAXSubroleAttribute);
    char *title = copyAXString(win, kAXTitleAttribute);

    bool ok = true;
    if (isPiPTitle(title)) {
        ok = false;
    } else if (role && role[0] && strcmp(role, "AXWindow") != 0) {
        ok = false;
    } else if (!isManagedSubrole(subrole)) {
        ok = false;
    } else if (strcmp(subrole, "AXStandardWindow") != 0) {
        bool hasClose = hasAXAttr(win, kAXCloseButtonAttribute);
        bool isModal = copyAXBool(win, kAXModalAttribute, false);
        bool hasDefault = hasAXAttr(win, kAXDefaultButtonAttribute);
        bool hasCancel = hasAXAttr(win, kAXCancelButtonAttribute);
        if (!hasClose && !isModal && !hasDefault && !hasCancel) ok = false;
    }

    free(role);
    free(subrole);
    free(title);
    if (!ok) return false;

    bool min = copyAXBool(win, kAXMinimizedAttribute, false);
    bool full = copyAXBool(win, CFSTR("AXFullScreen"), false);
    if (!min) {
        CGRect b = CGRectZero;
        if (slWindowBounds(wid, &b) && (b.size.width < 40.0 || b.size.height < 40.0)) {
            return false;
        }
    }
    if (outMin) *outMin = min;
    if (outFull) *outFull = full;
    return true;
}

static void attachWindowNotifs(pid_t pid, uint32_t wid, AXUIElementRef winEl) {
    if (!winEl || !wid || pid <= 0) return;
    CFRetain(winEl);
    runOnObsThread(false, ^{
        if (!atomic_load(&gRunning)) {
            CFRelease(winEl);
            return;
        }
        AXObserverRef obs = NULL;
        os_unfair_lock_lock(&gAppsLock);
        ObservedApp *a = findAppLocked(pid);
        if (a && a->observer) {
            obs = (AXObserverRef)CFRetain(a->observer);
        }
        os_unfair_lock_unlock(&gAppsLock);

        if (obs) {
            void *rc = packRefcon(pid, wid);
            AXObserverAddNotification(obs, winEl, kAXUIElementDestroyedNotification, rc);
            AXObserverAddNotification(obs, winEl, kAXTitleChangedNotification, rc);
            AXObserverAddNotification(obs, winEl, kAXWindowMiniaturizedNotification, rc);
            AXObserverAddNotification(obs, winEl, kAXWindowDeminiaturizedNotification, rc);
            CFRelease(obs);
        }
        CFRelease(winEl);
    });
}

static void detachWindowNotifs(pid_t pid, AXUIElementRef winEl) {
    if (!winEl) return;
    // Ownership of `winEl` is transferred to this block, which releases it on obs thread.
    runOnObsThread(false, ^{
        AXObserverRef obs = NULL;
        os_unfair_lock_lock(&gAppsLock);
        ObservedApp *a = findAppLocked(pid);
        if (a && a->observer) {
            obs = (AXObserverRef)CFRetain(a->observer);
        }
        os_unfair_lock_unlock(&gAppsLock);

        if (obs) {
            AXObserverRemoveNotification(obs, winEl, kAXUIElementDestroyedNotification);
            AXObserverRemoveNotification(obs, winEl, kAXTitleChangedNotification);
            AXObserverRemoveNotification(obs, winEl, kAXWindowMiniaturizedNotification);
            AXObserverRemoveNotification(obs, winEl, kAXWindowDeminiaturizedNotification);
            CFRelease(obs);
        }
        CFRelease(winEl);
    });
}

// ---------------------------------------------------------------------------
// Per-app window rescan & AX callback
// ---------------------------------------------------------------------------

static void rescanPid(pid_t pid, bool emitInitial) {
    uint64_t gen = atomic_load(&gGeneration);
    dispatch_queue_t worker = NULL;
    char appName[128] = {0};

    os_unfair_lock_lock(&gAppsLock);
    ObservedApp *a = findAppLocked(pid);
    if (a && a->worker) {
        worker = a->worker;
        dispatch_retain(worker);
        strlcpy(appName, a->appName, sizeof(appName));
    }
    os_unfair_lock_unlock(&gAppsLock);
    if (!worker) return;

    char *nameCopy = strdup(appName);
    dispatch_async(worker, ^{
        if (!atomic_load(&gRunning) || atomic_load(&gGeneration) != gen) {
            free(nameCopy);
            return;
        }
        AXUIElementRef appEl = AXUIElementCreateApplication(pid);
        if (!appEl) {
            free(nameCopy);
            return;
        }
        AXUIElementSetMessagingTimeout(appEl, 0.35);
        CFArrayRef list = NULL;
        AXError err = AXUIElementCopyAttributeValue(appEl, kAXWindowsAttribute, (CFTypeRef *)&list);
        CFRelease(appEl);

        if (err != kAXErrorSuccess || !list) {
            free(nameCopy);
            return;
        }

        uint32_t newWids[MAX_WIDS_PER_APP];
        AXUIElementRef newEls[MAX_WIDS_PER_APP];
        bool newMin[MAX_WIDS_PER_APP];
        bool newFull[MAX_WIDS_PER_APP];
        int newCount = 0;

        CFIndex n = CFArrayGetCount(list);
        for (CFIndex i = 0; i < n && newCount < MAX_WIDS_PER_APP; i++) {
            AXUIElementRef win = (AXUIElementRef)CFArrayGetValueAtIndex(list, i);
            CGWindowID wid = 0;
            if (_AXUIElementGetWindow(win, &wid) != kAXErrorSuccess || !wid) continue;
            bool isMin = false, isFull = false;
            if (!classifyWindow(win, wid, &isMin, &isFull)) continue;
            newWids[newCount] = wid;
            newEls[newCount] = (AXUIElementRef)CFRetain(win);
            newMin[newCount] = isMin;
            newFull[newCount] = isFull;
            newCount++;
        }
        CFRelease(list);

        uint32_t added[MAX_WIDS_PER_APP];
        AXUIElementRef addedEls[MAX_WIDS_PER_APP];
        int addedCount = 0;
        uint32_t removed[MAX_WIDS_PER_APP];
        AXUIElementRef removedEls[MAX_WIDS_PER_APP];
        int removedCount = 0;

        os_unfair_lock_lock(&gAppsLock);
        ObservedApp *cur = findAppLocked(pid);
        if (cur) {
            // Keep track of old elements to release/detach.
            for (int i = 0; i < newCount; i++) {
                if (findWidIndex(cur, newWids[i]) < 0) {
                    added[addedCount] = newWids[i];
                    addedEls[addedCount] = (AXUIElementRef)CFRetain(newEls[i]);
                    addedCount++;
                }
            }
            for (int i = 0; i < cur->widCount; i++) {
                bool stillThere = false;
                for (int j = 0; j < newCount; j++) {
                    if (newWids[j] == cur->wids[i]) { stillThere = true; break; }
                }
                if (!stillThere) {
                    removed[removedCount] = cur->wids[i];
                    removedEls[removedCount] = cur->winEls[i]; // transfer ownership
                    cur->winEls[i] = NULL;
                    removedCount++;
                } else if (cur->winEls[i]) {
                    CFRelease(cur->winEls[i]);
                    cur->winEls[i] = NULL;
                }
            }
            cur->widCount = newCount;
            for (int i = 0; i < newCount; i++) {
                cur->wids[i] = newWids[i];
                cur->winEls[i] = newEls[i]; // transfer ownership
                cur->minimized[i] = newMin[i];
                cur->fullScreen[i] = newFull[i];
            }
        } else {
            for (int i = 0; i < newCount; i++) CFRelease(newEls[i]);
        }
        os_unfair_lock_unlock(&gAppsLock);

        for (int i = 0; i < addedCount; i++) {
            attachWindowNotifs(pid, added[i], addedEls[i]);
            CFRelease(addedEls[i]);
            emitLuaEvent(emitInitial ? "allowed" : "created", added[i], pid, nameCopy, gen);
        }
        for (int i = 0; i < removedCount; i++) {
            if (removedEls[i]) detachWindowNotifs(pid, removedEls[i]);
            emitLuaEvent("destroyed", removed[i], pid, nameCopy, gen);
        }
        free(nameCopy);
    });
    dispatch_release(worker);
}

static void queryFocusedWindowForPid(pid_t pid, uint64_t gen) {
    dispatch_queue_t worker = NULL;
    char appName[128] = {0};

    os_unfair_lock_lock(&gAppsLock);
    ObservedApp *a = findAppLocked(pid);
    if (a && a->worker) {
        worker = a->worker;
        dispatch_retain(worker);
        strlcpy(appName, a->appName, sizeof(appName));
    }
    os_unfair_lock_unlock(&gAppsLock);
    if (!worker) return;

    char *nameCopy = strdup(appName);
    dispatch_async(worker, ^{
        if (!atomic_load(&gRunning) || atomic_load(&gGeneration) != gen) {
            free(nameCopy);
            return;
        }
        AXUIElementRef appEl = AXUIElementCreateApplication(pid);
        if (appEl) {
            AXUIElementSetMessagingTimeout(appEl, 0.25);
            CFTypeRef winRef = NULL;
            if (AXUIElementCopyAttributeValue(appEl, kAXFocusedWindowAttribute, &winRef) != kAXErrorSuccess || !winRef) {
                if (winRef) { CFRelease(winRef); winRef = NULL; }
                AXUIElementCopyAttributeValue(appEl, kAXMainWindowAttribute, &winRef);
            }
            if (winRef) {
                CGWindowID wid = 0;
                if (_AXUIElementGetWindow((AXUIElementRef)winRef, &wid) == kAXErrorSuccess && wid) {
                    emitLuaEvent("focused", wid, pid, nameCopy, gen);
                }
                CFRelease(winRef);
            }
            CFRelease(appEl);
        }
        free(nameCopy);
    });
    dispatch_release(worker);
}

static void axCallback(AXObserverRef obs, AXUIElementRef element, CFStringRef notification, void *refcon) {
    (void)obs;
    if (!atomic_load(&gRunning)) return;
    pid_t pid = 0;
    uint32_t refWid = 0;
    unpackRefcon(refcon, &pid, &refWid);
    if (pid <= 0) return;
    uint64_t gen = atomic_load(&gGeneration);

    dispatch_queue_t worker = NULL;
    char appName[128] = {0};
    os_unfair_lock_lock(&gAppsLock);
    ObservedApp *a = findAppLocked(pid);
    if (a && a->worker) {
        worker = a->worker;
        dispatch_retain(worker);
        strlcpy(appName, a->appName, sizeof(appName));
    }
    os_unfair_lock_unlock(&gAppsLock);
    if (!worker) return;

    AXUIElementRef elCopy = element ? (AXUIElementRef)CFRetain(element) : NULL;
    CFStringRef notifCopy = notification ? (CFStringRef)CFRetain(notification) : NULL;
    char *nameCopy = strdup(appName);

    dispatch_async(worker, ^{
        if (!atomic_load(&gRunning) || atomic_load(&gGeneration) != gen) {
            if (elCopy) CFRelease(elCopy);
            if (notifCopy) CFRelease(notifCopy);
            free(nameCopy);
            return;
        }
        CGWindowID wid = refWid;
        if (!wid && elCopy) _AXUIElementGetWindow(elCopy, &wid);

        if (CFEqual(notifCopy, kAXWindowCreatedNotification)) {
            if (elCopy && wid) {
                bool isMin = false, isFull = false;
                if (classifyWindow(elCopy, wid, &isMin, &isFull)) {
                    bool inserted = false;
                    os_unfair_lock_lock(&gAppsLock);
                    ObservedApp *cur = findAppLocked(pid);
                    if (cur && findWidIndex(cur, wid) < 0 && cur->widCount < MAX_WIDS_PER_APP) {
                        int idx = cur->widCount++;
                        cur->wids[idx] = wid;
                        cur->winEls[idx] = (AXUIElementRef)CFRetain(elCopy);
                        cur->minimized[idx] = isMin;
                        cur->fullScreen[idx] = isFull;
                        inserted = true;
                    }
                    os_unfair_lock_unlock(&gAppsLock);
                    if (inserted) {
                        attachWindowNotifs(pid, wid, elCopy);
                        emitLuaEvent("created", wid, pid, nameCopy, gen);
                    }
                }
            }
        } else if (CFEqual(notifCopy, kAXUIElementDestroyedNotification)) {
            if (wid) {
                bool had = false;
                AXUIElementRef oldEl = NULL;
                os_unfair_lock_lock(&gAppsLock);
                ObservedApp *cur = findAppLocked(pid);
                if (cur) {
                    int idx = findWidIndex(cur, wid);
                    if (idx >= 0) {
                        had = true;
                        oldEl = cur->winEls[idx];
                        int last = --cur->widCount;
                        cur->wids[idx] = cur->wids[last];
                        cur->winEls[idx] = cur->winEls[last];
                        cur->winEls[last] = NULL;
                        cur->minimized[idx] = cur->minimized[last];
                        cur->fullScreen[idx] = cur->fullScreen[last];
                    }
                }
                os_unfair_lock_unlock(&gAppsLock);
                if (oldEl) detachWindowNotifs(pid, oldEl);
                if (had) emitLuaEvent("destroyed", wid, pid, nameCopy, gen);
            } else {
                // App-level destroy without wid: rescan this PID immediately.
                rescanPid(pid, false);
            }
        } else if (CFEqual(notifCopy, kAXFocusedWindowChangedNotification)) {
            if (wid) {
                emitLuaEvent("focused", wid, pid, nameCopy, gen);
            }
        } else if (CFEqual(notifCopy, kAXWindowMiniaturizedNotification)) {
            if (wid) {
                os_unfair_lock_lock(&gAppsLock);
                ObservedApp *cur = findAppLocked(pid);
                if (cur) {
                    int idx = findWidIndex(cur, wid);
                    if (idx >= 0) cur->minimized[idx] = true;
                }
                os_unfair_lock_unlock(&gAppsLock);
                emitLuaEvent("minimized", wid, pid, nameCopy, gen);
            }
        } else if (CFEqual(notifCopy, kAXWindowDeminiaturizedNotification)) {
            if (wid) {
                os_unfair_lock_lock(&gAppsLock);
                ObservedApp *cur = findAppLocked(pid);
                if (cur) {
                    int idx = findWidIndex(cur, wid);
                    if (idx >= 0) cur->minimized[idx] = false;
                }
                os_unfair_lock_unlock(&gAppsLock);
                emitLuaEvent("unminimized", wid, pid, nameCopy, gen);
            }
        } else if (CFEqual(notifCopy, kAXTitleChangedNotification)) {
            if (wid) emitLuaEvent("titleChanged", wid, pid, nameCopy, gen);
        } else if (CFEqual(notifCopy, kAXWindowMovedNotification)
                || CFEqual(notifCopy, kAXWindowResizedNotification)) {
            if (wid) {
                // Also detect fullscreen transitions on resize.
                bool nowFull = elCopy ? copyAXBool(elCopy, CFSTR("AXFullScreen"), false) : false;
                bool prevFull = false;
                bool tracked = false;
                os_unfair_lock_lock(&gAppsLock);
                ObservedApp *cur = findAppLocked(pid);
                if (cur) {
                    int idx = findWidIndex(cur, wid);
                    if (idx >= 0) {
                        tracked = true;
                        prevFull = cur->fullScreen[idx];
                        cur->fullScreen[idx] = nowFull;
                    }
                }
                os_unfair_lock_unlock(&gAppsLock);
                if (tracked && nowFull != prevFull) {
                    emitLuaEvent(nowFull ? "fullscreened" : "unfullscreened", wid, pid, nameCopy, gen);
                } else {
                    emitLuaEvent("moved", wid, pid, nameCopy, gen);
                }
            }
        }

        if (elCopy) CFRelease(elCopy);
        if (notifCopy) CFRelease(notifCopy);
        free(nameCopy);
    });
    dispatch_release(worker);
}

static void attachApp(NSRunningApplication *app, bool scanWindows) {
    if (!app) return;
    pid_t pid = app.processIdentifier;
    if (pid <= 0 || pid == getpid()) return;
    if (app.activationPolicy == NSApplicationActivationPolicyProhibited) return;

    const char *name = app.localizedName ? app.localizedName.UTF8String : "";
    const char *bundle = app.bundleIdentifier ? app.bundleIdentifier.UTF8String : "";
    if (isSystemExcludedBundle(bundle, name) || isUserIgnored(name)) return;

    bool added = false;
    os_unfair_lock_lock(&gAppsLock);
    if (!findAppLocked(pid) && gAppCount < MAX_APPS) {
        ObservedApp *a = calloc(1, sizeof(ObservedApp));
        if (a) {
            a->pid = pid;
            a->hidden = app.hidden;
            strlcpy(a->appName, name, sizeof(a->appName));
            strlcpy(a->bundleID, bundle, sizeof(a->bundleID));
            char label[64];
            snprintf(label, sizeof(label), "hyprspoon.obs.%d", pid);
            a->worker = dispatch_queue_create(label, DISPATCH_QUEUE_SERIAL);
            gApps[gAppCount++] = a;
            added = true;
        }
    }
    os_unfair_lock_unlock(&gAppsLock);
    if (!added) return;

    runOnObsThread(false, ^{
        if (!atomic_load(&gRunning)) return;
        AXObserverRef obs = NULL;
        if (AXObserverCreate(pid, axCallback, &obs) != kAXErrorSuccess || !obs) return;
        AXUIElementRef appEl = AXUIElementCreateApplication(pid);
        CFStringRef notifs[] = {
            kAXWindowCreatedNotification,
            kAXUIElementDestroyedNotification,
            kAXFocusedWindowChangedNotification,
            kAXWindowMiniaturizedNotification,
            kAXWindowDeminiaturizedNotification,
            kAXTitleChangedNotification,
            kAXWindowMovedNotification,
            kAXWindowResizedNotification,
        };
        void *appRC = packRefcon(pid, 0);
        for (size_t i = 0; i < sizeof(notifs) / sizeof(notifs[0]); i++) {
            AXObserverAddNotification(obs, appEl, notifs[i], appRC);
        }
        CFRunLoopAddSource(CFRunLoopGetCurrent(), AXObserverGetRunLoopSource(obs), kCFRunLoopCommonModes);

        bool stored = false;
        uint32_t existingWids[MAX_WIDS_PER_APP];
        AXUIElementRef existingEls[MAX_WIDS_PER_APP];
        int existingCount = 0;
        os_unfair_lock_lock(&gAppsLock);
        ObservedApp *a = findAppLocked(pid);
        if (a && !a->observer) {
            a->observer = obs;
            a->appElement = appEl;
            stored = true;
            for (int i = 0; i < a->widCount; i++) {
                if (a->winEls[i]) {
                    existingWids[existingCount] = a->wids[i];
                    existingEls[existingCount] = (AXUIElementRef)CFRetain(a->winEls[i]);
                    existingCount++;
                }
            }
        }
        os_unfair_lock_unlock(&gAppsLock);
        if (!stored) {
            CFRunLoopRemoveSource(CFRunLoopGetCurrent(), AXObserverGetRunLoopSource(obs), kCFRunLoopCommonModes);
            CFRelease(obs);
            CFRelease(appEl);
        } else {
            // Attach per-window notifications for any windows discovered before observer attached.
            for (int i = 0; i < existingCount; i++) {
                void *wrc = packRefcon(pid, existingWids[i]);
                AXObserverAddNotification(obs, existingEls[i], kAXUIElementDestroyedNotification, wrc);
                AXObserverAddNotification(obs, existingEls[i], kAXTitleChangedNotification, wrc);
                AXObserverAddNotification(obs, existingEls[i], kAXWindowMiniaturizedNotification, wrc);
                AXObserverAddNotification(obs, existingEls[i], kAXWindowDeminiaturizedNotification, wrc);
                CFRelease(existingEls[i]);
            }
        }
    });

    if (scanWindows) {
        rescanPid(pid, true);
    }
}

static void detachApp(pid_t pid, bool emitDestroyed) {
    ObservedApp *removed = NULL;
    os_unfair_lock_lock(&gAppsLock);
    for (int i = 0; i < gAppCount; i++) {
        if (gApps[i]->pid == pid) {
            removed = gApps[i];
            gApps[i] = gApps[--gAppCount];
            break;
        }
    }
    os_unfair_lock_unlock(&gAppsLock);
    if (!removed) return;

    uint64_t gen = atomic_load(&gGeneration);
    if (emitDestroyed) {
        for (int i = 0; i < removed->widCount; i++) {
            emitLuaEvent("destroyed", removed->wids[i], pid, removed->appName, gen);
        }
    }

    AXObserverRef obs = removed->observer;
    AXUIElementRef appEl = removed->appElement;
    dispatch_queue_t worker = removed->worker;
    for (int i = 0; i < removed->widCount; i++) {
        if (removed->winEls[i]) CFRelease(removed->winEls[i]);
    }
    free(removed);

    if (obs || appEl) {
        runOnObsThread(false, ^{
            if (obs) {
                CFRunLoopRemoveSource(CFRunLoopGetCurrent(), AXObserverGetRunLoopSource(obs), kCFRunLoopCommonModes);
                CFRelease(obs);
            }
            if (appEl) CFRelease(appEl);
        });
    }
    if (worker) dispatch_release(worker);
}

// ---------------------------------------------------------------------------
// NSWorkspace observer
// ---------------------------------------------------------------------------

@interface HyprspoonNativeWorkspaceObserver : NSObject
@end

@implementation HyprspoonNativeWorkspaceObserver

- (void)appLaunched:(NSNotification *)note {
    NSRunningApplication *app = note.userInfo[NSWorkspaceApplicationKey];
    if (app) attachApp(app, true);
}

- (void)appTerminated:(NSNotification *)note {
    NSRunningApplication *app = note.userInfo[NSWorkspaceApplicationKey];
    if (app) detachApp(app.processIdentifier, true);
}

- (void)appActivated:(NSNotification *)note {
    NSRunningApplication *app = note.userInfo[NSWorkspaceApplicationKey];
    if (!app) return;
    pid_t pid = app.processIdentifier;
    uint64_t gen = atomic_load(&gGeneration);
    queryFocusedWindowForPid(pid, gen);
}

- (void)appHidden:(NSNotification *)note {
    NSRunningApplication *app = note.userInfo[NSWorkspaceApplicationKey];
    if (!app) return;
    pid_t pid = app.processIdentifier;
    uint64_t gen = atomic_load(&gGeneration);
    uint32_t wids[MAX_WIDS_PER_APP];
    int n = 0;
    char appName[128] = {0};

    os_unfair_lock_lock(&gAppsLock);
    ObservedApp *a = findAppLocked(pid);
    if (a) {
        a->hidden = true;
        strlcpy(appName, a->appName, sizeof(appName));
        for (int i = 0; i < a->widCount; i++) wids[n++] = a->wids[i];
    }
    os_unfair_lock_unlock(&gAppsLock);

    for (int i = 0; i < n; i++) {
        emitLuaEvent("hidden", wids[i], pid, appName, gen);
    }
}

- (void)appUnhidden:(NSNotification *)note {
    NSRunningApplication *app = note.userInfo[NSWorkspaceApplicationKey];
    if (!app) return;
    pid_t pid = app.processIdentifier;
    uint64_t gen = atomic_load(&gGeneration);
    uint32_t wids[MAX_WIDS_PER_APP];
    int n = 0;
    char appName[128] = {0};

    os_unfair_lock_lock(&gAppsLock);
    ObservedApp *a = findAppLocked(pid);
    if (a) {
        a->hidden = false;
        strlcpy(appName, a->appName, sizeof(appName));
        for (int i = 0; i < a->widCount; i++) wids[n++] = a->wids[i];
    }
    os_unfair_lock_unlock(&gAppsLock);

    for (int i = 0; i < n; i++) {
        emitLuaEvent("visible", wids[i], pid, appName, gen);
    }
    rescanPid(pid, true);
}

@end

// ---------------------------------------------------------------------------
// Lifecycle & Lua bindings
// ---------------------------------------------------------------------------

static void stopObserver(void) {
    atomic_store(&gRunning, false);
    atomic_fetch_add(&gGeneration, 1);

    if (gWsObserver) {
        [[[NSWorkspace sharedWorkspace] notificationCenter] removeObserver:gWsObserver];
        [gWsObserver release];
        gWsObserver = nil;
    }

    ObservedApp *toFree[MAX_APPS];
    int n = 0;
    os_unfair_lock_lock(&gAppsLock);
    n = gAppCount;
    memcpy(toFree, gApps, sizeof(ObservedApp *) * (size_t)n);
    gAppCount = 0;
    os_unfair_lock_unlock(&gAppsLock);

    ObservedApp **list = toFree;
    if (gObsThreadRunning) {
        runOnObsThread(true, ^{
            for (int i = 0; i < n; i++) {
                if (list[i]->observer) {
                    CFRunLoopRemoveSource(
                        CFRunLoopGetCurrent(),
                        AXObserverGetRunLoopSource(list[i]->observer),
                        kCFRunLoopCommonModes
                    );
                    CFRelease(list[i]->observer);
                }
                if (list[i]->appElement) CFRelease(list[i]->appElement);
            }
            atomic_store(&gObsQuitting, true);
            CFRunLoopStop(CFRunLoopGetCurrent());
        });
        pthread_join(gObsThread, NULL);
        gObsThreadRunning = false;
    }

    for (int i = 0; i < n; i++) {
        for (int j = 0; j < toFree[i]->widCount; j++) {
            if (toFree[i]->winEls[j]) CFRelease(toFree[i]->winEls[j]);
        }
        if (toFree[i]->worker) dispatch_release(toFree[i]->worker);
        free(toFree[i]);
    }
    luaCallbackClear(&gCallback);
}

static int l_start(lua_State *L) {
    luaL_checktype(L, 1, LUA_TFUNCTION);
    stopObserver();

    gIgnoredCount = 0;
    if (lua_istable(L, 2)) {
        lua_Integer len = luaL_len(L, 2);
        for (lua_Integer i = 1; i <= len && gIgnoredCount < MAX_IGNORED; i++) {
            lua_rawgeti(L, 2, i);
            const char *s = lua_tostring(L, -1);
            if (s && s[0]) {
                strlcpy(gIgnoredApps[gIgnoredCount++], s, sizeof(gIgnoredApps[0]));
            }
            lua_pop(L, 1);
        }
    }

    luaCallbackSet(&gCallback, L, 1);
    atomic_fetch_add(&gGeneration, 1);
    atomic_store(&gRunning, true);
    atomic_store(&gObsQuitting, false);

    if (!gObsThreadRunning) {
        dispatch_semaphore_t ready = dispatch_semaphore_create(0);
        if (pthread_create(&gObsThread, NULL, obsThreadMain, (__bridge void *)ready) != 0) {
            dispatch_release(ready);
            atomic_store(&gRunning, false);
            lua_pushboolean(L, false);
            return 1;
        }
        dispatch_semaphore_wait(ready, DISPATCH_TIME_FOREVER);
        dispatch_release(ready);
        gObsThreadRunning = true;
    }

    gWsObserver = [[HyprspoonNativeWorkspaceObserver alloc] init];
    NSNotificationCenter *nc = [[NSWorkspace sharedWorkspace] notificationCenter];
    [nc addObserver:gWsObserver selector:@selector(appLaunched:) name:NSWorkspaceDidLaunchApplicationNotification object:nil];
    [nc addObserver:gWsObserver selector:@selector(appTerminated:) name:NSWorkspaceDidTerminateApplicationNotification object:nil];
    [nc addObserver:gWsObserver selector:@selector(appActivated:) name:NSWorkspaceDidActivateApplicationNotification object:nil];
    [nc addObserver:gWsObserver selector:@selector(appHidden:) name:NSWorkspaceDidHideApplicationNotification object:nil];
    [nc addObserver:gWsObserver selector:@selector(appUnhidden:) name:NSWorkspaceDidUnhideApplicationNotification object:nil];

    for (NSRunningApplication *app in [[NSWorkspace sharedWorkspace] runningApplications]) {
        attachApp(app, true);
    }

    lua_pushboolean(L, true);
    return 1;
}

static int l_stop(lua_State *L) {
    stopObserver();
    (void)L;
    return 0;
}

// Returns array of visible, non-minimized, current-Space window IDs (zero AX IPC).
static int l_list(lua_State *L) {
    uint32_t out[1024];
    int count = 0;

    os_unfair_lock_lock(&gAppsLock);
    for (int i = 0; i < gAppCount && count < 1024; i++) {
        ObservedApp *a = gApps[i];
        if (a->hidden) continue;
        for (int j = 0; j < a->widCount && count < 1024; j++) {
            if (a->minimized[j]) continue;
            out[count++] = a->wids[j];
        }
    }
    os_unfair_lock_unlock(&gAppsLock);

    lua_createtable(L, count, 0);
    int idx = 1;
    for (int i = 0; i < count; i++) {
        if (slWindowOnCurrentSpace(out[i])) {
            lua_pushinteger(L, (lua_Integer)out[i]);
            lua_rawseti(L, -2, idx++);
        }
    }
    return 1;
}

static int l_rescan(lua_State *L) {
    if (lua_isinteger(L, 1)) {
        rescanPid((pid_t)lua_tointeger(L, 1), true);
        return 0;
    }
    pid_t pids[MAX_APPS];
    int n = 0;
    os_unfair_lock_lock(&gAppsLock);
    for (int i = 0; i < gAppCount; i++) pids[n++] = gApps[i]->pid;
    os_unfair_lock_unlock(&gAppsLock);
    for (int i = 0; i < n; i++) rescanPid(pids[i], true);
    return 0;
}

static int l_running(lua_State *L) {
    lua_pushboolean(L, atomic_load(&gRunning));
    return 1;
}

static const luaL_Reg funcs[] = {
    { "start", l_start },
    { "stop", l_stop },
    { "list", l_list },
    { "rescan", l_rescan },
    { "running", l_running },
    { NULL, NULL },
};

int luaopen_hyprspoon_native_observer(lua_State *L) {
    luaL_newlib(L, funcs);
    return 1;
}
