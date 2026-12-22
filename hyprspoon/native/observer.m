// hyprspoon/native/observer.m: Zero-spin native macOS window & app observer
// replacing hs.window.filter with WindowServer create/destroy events +
// background AXObserver + cached O(N) memory-only list().
//
// Threading model:
// - AppKit main thread (CFRunLoopGetMain(), kCFRunLoopCommonModes):
//   per-app AXObserver callbacks (focus, create, destroy, minimize, unminimize,
//   title — NO move/resize, which events.so owns), NSWorkspace & SkyLight
//   create/destroy callbacks, and synchronous Lua delivery (0 thread hops!).
//   l_list() is a pure lock-protected memory copy (<5us).
// - Per-app serial GCD queues: initial startup scans, fallback rescans, and
//   Space-change refreshes so slow/hung apps never block startup or Spaces.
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
#include "skylight.h"

extern AXError _AXUIElementGetWindow(AXUIElementRef, CGWindowID *);

// ---------------------------------------------------------------------------
// SkyLight symbols (bounds, level, active Spaces, create/destroy events)
// ---------------------------------------------------------------------------

static int (*sSLSMainConnectionID)(void) = NULL;
static CGError (*sSLSGetWindowBounds)(int, uint32_t, CGRect *) = NULL;
static CGError (*sSLSGetWindowLevel)(int, uint32_t, int64_t *) = NULL;
static CGError (*sSLSGetWindowOwner)(int, uint32_t, int *) = NULL;
static CGError (*sSLSConnectionGetPID)(int, pid_t *) = NULL;
static CFArrayRef (*sSLSCopySpacesForWindows)(int, int, CFArrayRef) = NULL;
static CFArrayRef (*sSLSCopyManagedDisplaySpaces)(int) = NULL;
static CGError (*sSLSRegisterConnectionNotifyProc)(int, void *, uint32_t, void *) = NULL;
static CGError (*sSLSRemoveConnectionNotifyProc)(int, void *, uint32_t, void *) = NULL;
static bool sSLLoaded = false;
static int sMainCid = 0;

static void ensureSkyLight(void) {
    if (sSLLoaded) return;
    sSLLoaded = true;
    slOpen();
    sSLSMainConnectionID = dlsym(RTLD_DEFAULT, "SLSMainConnectionID");
    sSLSGetWindowBounds = dlsym(RTLD_DEFAULT, "SLSGetWindowBounds");
    sSLSGetWindowLevel = dlsym(RTLD_DEFAULT, "SLSGetWindowLevel");
    sSLSGetWindowOwner = dlsym(RTLD_DEFAULT, "SLSGetWindowOwner");
    sSLSConnectionGetPID = dlsym(RTLD_DEFAULT, "SLSConnectionGetPID");
    sSLSCopySpacesForWindows = dlsym(RTLD_DEFAULT, "SLSCopySpacesForWindows");
    sSLSCopyManagedDisplaySpaces = dlsym(RTLD_DEFAULT, "SLSCopyManagedDisplaySpaces");
    sSLSRegisterConnectionNotifyProc = dlsym(RTLD_DEFAULT, "SLSRegisterConnectionNotifyProc");
    sSLSRemoveConnectionNotifyProc = dlsym(RTLD_DEFAULT, "SLSRemoveConnectionNotifyProc");
    if (sSLSMainConnectionID) sMainCid = sSLSMainConnectionID();
}

static bool slWindowBounds(uint32_t wid, CGRect *out) {
    ensureSkyLight();
    if (!sMainCid || !sSLSGetWindowBounds || !wid || !out) return false;
    CGRect r = CGRectZero;
    if (sSLSGetWindowBounds(sMainCid, wid, &r) != kCGErrorSuccess) return false;
    if (!isfinite(r.origin.x) || !isfinite(r.origin.y) || !isfinite(r.size.width) || !isfinite(r.size.height)) {
        return false;
    }
    *out = r;
    return true;
}

static bool slWindowLevel(uint32_t wid, int64_t *out) {
    ensureSkyLight();
    if (!sMainCid || !sSLSGetWindowLevel || !wid || !out) return false;
    return sSLSGetWindowLevel(sMainCid, wid, out) == kCGErrorSuccess;
}

static pid_t slWindowOwnerPid(uint32_t wid) {
    ensureSkyLight();
    if (!sMainCid || !sSLSGetWindowOwner || !sSLSConnectionGetPID || !wid) return 0;
    int ownerCid = 0;
    if (sSLSGetWindowOwner(sMainCid, wid, &ownerCid) != kCGErrorSuccess || !ownerCid) return 0;
    pid_t pid = 0;
    if (sSLSConnectionGetPID(ownerCid, &pid) != kCGErrorSuccess) return 0;
    return pid;
}

// Queries active Space IDs once per batch/Space change (never inside l_list).
static int copyActiveSpaceIDs(uint64_t *outSpaces, int cap) {
    ensureSkyLight();
    if (!sMainCid || !sSLSCopyManagedDisplaySpaces || !outSpaces || cap <= 0) return 0;
    CFArrayRef displays = sSLSCopyManagedDisplaySpaces(sMainCid);
    if (!displays) return 0;

    int count = 0;
    CFIndex dCount = CFArrayGetCount(displays);
    for (CFIndex i = 0; i < dCount && count < cap; i++) {
        CFDictionaryRef disp = (CFDictionaryRef)CFArrayGetValueAtIndex(displays, i);
        if (!disp || CFGetTypeID(disp) != CFDictionaryGetTypeID()) continue;
        CFDictionaryRef cur = (CFDictionaryRef)CFDictionaryGetValue(disp, CFSTR("Current Space"));
        if (!cur || CFGetTypeID(cur) != CFDictionaryGetTypeID()) continue;
        CFNumberRef sidNum = (CFNumberRef)CFDictionaryGetValue(cur, CFSTR("id64"));
        if (!sidNum) sidNum = (CFNumberRef)CFDictionaryGetValue(cur, CFSTR("ManagedSpaceID"));
        uint64_t sid = 0;
        if (sidNum && CFGetTypeID(sidNum) == CFNumberGetTypeID()
            && CFNumberGetValue(sidNum, kCFNumberSInt64Type, &sid) && sid) {
            outSpaces[count++] = sid;
        }
    }
    CFRelease(displays);
    return count;
}

static bool slWidInSpaces(uint32_t wid, const uint64_t *activeSpaces, int activeCount) {
    if (!activeSpaces || activeCount <= 0 || !sMainCid || !sSLSCopySpacesForWindows || !wid) {
        return true;
    }
    CFArrayRef wArr = slWindowList(wid);
    CFArrayRef spaces = sSLSCopySpacesForWindows(sMainCid, 0x7, wArr);
    CFRelease(wArr);
    if (!spaces) return true;

    bool match = false;
    CFIndex sCount = CFArrayGetCount(spaces);
    for (CFIndex i = 0; i < sCount && !match; i++) {
        CFNumberRef n = (CFNumberRef)CFArrayGetValueAtIndex(spaces, i);
        uint64_t sid = 0;
        if (n && CFNumberGetValue(n, kCFNumberSInt64Type, &sid)) {
            for (int j = 0; j < activeCount; j++) {
                if (activeSpaces[j] == sid) { match = true; break; }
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
    bool onCurrentSpace[MAX_WIDS_PER_APP];
    int widCount;
} ObservedApp;

static ObservedApp *gApps[MAX_APPS];
static int gAppCount = 0;
static os_unfair_lock gAppsLock = OS_UNFAIR_LOCK_INIT;

static char gIgnoredApps[MAX_IGNORED][128];
static int gIgnoredCount = 0;

static LuaCallback gCallback = LUA_CALLBACK_NONE;
static atomic_bool gRunning = false;
static atomic_uint_fast64_t gGeneration = 0;
static _Atomic pid_t gActivePid = 0;
static _Atomic uint32_t gFocusedWid = 0;
static _Atomic pid_t gFocusedPid = 0;

#define WS_TOKEN_COUNT 6
static id gWsTokens[WS_TOKEN_COUNT] = { nil };
static bool gSLCreateRegistered = false;
static bool gSLDestroyRegistered = false;

static dispatch_group_t gWorkGroup = NULL;
static dispatch_queue_t gTimerQueue = NULL;
static dispatch_queue_t gObsQueue = NULL;

// Heap-allocated AX notification names: HIServices retains the CFStringRef
// passed to AXObserverAddNotification and may inspect/CFRelease it on an
// internal async GCD queue (__processObserverForRemoteProcessNotifications)
// even after hs.reload() calls dlclose() on observer.so. Compile-time CFSTR()
// literals live in observer.so's __DATA.__cfstring and become unmapped memory
// after dlclose(); heap CFStrings stay valid until HIServices releases them.
static CFStringRef gNotifCreated = NULL;
static CFStringRef gNotifDestroyed = NULL;
static CFStringRef gNotifFocused = NULL;
static CFStringRef gNotifMinimized = NULL;
static CFStringRef gNotifDeminiaturized = NULL;
static CFStringRef gNotifTitleChanged = NULL;

static void initNotifStrings(void) {
    if (gNotifCreated) return;
    gNotifCreated = CFStringCreateWithCString(kCFAllocatorDefault, "AXWindowCreated", kCFStringEncodingUTF8);
    gNotifDestroyed = CFStringCreateWithCString(kCFAllocatorDefault, "AXUIElementDestroyed", kCFStringEncodingUTF8);
    gNotifFocused = CFStringCreateWithCString(kCFAllocatorDefault, "AXFocusedWindowChanged", kCFStringEncodingUTF8);
    gNotifMinimized = CFStringCreateWithCString(kCFAllocatorDefault, "AXWindowMiniaturized", kCFStringEncodingUTF8);
    gNotifDeminiaturized = CFStringCreateWithCString(kCFAllocatorDefault, "AXWindowDeminiaturized", kCFStringEncodingUTF8);
    gNotifTitleChanged = CFStringCreateWithCString(kCFAllocatorDefault, "AXTitleChanged", kCFStringEncodingUTF8);
}

static void releaseNotifStrings(void) {
    if (gNotifCreated) { CFRelease(gNotifCreated); gNotifCreated = NULL; }
    if (gNotifDestroyed) { CFRelease(gNotifDestroyed); gNotifDestroyed = NULL; }
    if (gNotifFocused) { CFRelease(gNotifFocused); gNotifFocused = NULL; }
    if (gNotifMinimized) { CFRelease(gNotifMinimized); gNotifMinimized = NULL; }
    if (gNotifDeminiaturized) { CFRelease(gNotifDeminiaturized); gNotifDeminiaturized = NULL; }
    if (gNotifTitleChanged) { CFRelease(gNotifTitleChanged); gNotifTitleChanged = NULL; }
}

#define MAX_TIMERS 64
static dispatch_source_t gTimers[MAX_TIMERS];
static int gTimerCount = 0;
static os_unfair_lock gTimersLock = OS_UNFAIR_LOCK_INIT;

enum {
    MAIN_EVENT = 1,
    MAIN_ATTACH_OBS,
    MAIN_ATTACH_PID,
};

typedef struct MainWork {
    int kind;
    uint64_t gen;
    char eventKind[32];
    uint32_t wid;
    pid_t pid;
    char appName[128];
    AXObserverRef obs;
    struct MainWork *next;
} MainWork;

static os_unfair_lock gMainLock = OS_UNFAIR_LOCK_INIT;
static CFRunLoopSourceRef gMainSource = NULL;
static MainWork *gMainHead = NULL;
static MainWork *gMainTail = NULL;

static void *packRefcon(pid_t pid, uint32_t wid) {
    return (void *)(uintptr_t)(((uint64_t)(uint32_t)pid << 32) | (uint64_t)wid);
}

static void unpackRefcon(void *refcon, pid_t *outPid, uint32_t *outWid) {
    uint64_t packed = (uint64_t)(uintptr_t)refcon;
    if (outPid) *outPid = (pid_t)(uint32_t)(packed >> 32);
    if (outWid) *outWid = (uint32_t)(packed & 0xFFFFFFFFu);
}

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
// Main-thread delivery (CFRunLoopSource) & cancelable timers
// ---------------------------------------------------------------------------

static void attachApp(NSRunningApplication *app, bool scanWindows, bool emitInitial);

static void pushMainWork(MainWork *w) {
    if (!w) return;
    bool queued = false;
    os_unfair_lock_lock(&gMainLock);
    if (gMainSource) {
        if (gMainTail) gMainTail->next = w;
        else gMainHead = w;
        gMainTail = w;
        CFRunLoopSourceSignal(gMainSource);
        queued = true;
    }
    os_unfair_lock_unlock(&gMainLock);
    if (queued) {
        CFRunLoopWakeUp(CFRunLoopGetMain());
        return;
    }
    // Stopped before queuing: release any retained CF objects immediately.
    if (w->obs) CFRelease(w->obs);
    free(w);
}

static void drainMainWork(bool execute) {
    os_unfair_lock_lock(&gMainLock);
    MainWork *head = gMainHead;
    gMainHead = gMainTail = NULL;
    os_unfair_lock_unlock(&gMainLock);

    while (head) {
        MainWork *w = head;
        head = w->next;
        switch (w->kind) {
            case MAIN_EVENT:
                if (execute && atomic_load(&gRunning) && atomic_load(&gGeneration) == w->gen
                    && luaCallbackPush(&gCallback)) {
                    lua_pushstring(gCallback.L, w->eventKind);
                    lua_pushinteger(gCallback.L, (lua_Integer)w->wid);
                    lua_pushinteger(gCallback.L, (lua_Integer)w->pid);
                    lua_pushstring(gCallback.L, w->appName);
                    luaCallbackCall(&gCallback, 4);
                }
                break;
            case MAIN_ATTACH_OBS:
                if (execute && atomic_load(&gRunning) && atomic_load(&gGeneration) == w->gen && w->obs) {
                    CFRunLoopAddSource(
                        CFRunLoopGetMain(),
                        AXObserverGetRunLoopSource(w->obs),
                        kCFRunLoopCommonModes
                    );
                }
                if (w->obs) CFRelease(w->obs);
                break;
            case MAIN_ATTACH_PID:
                if (execute && atomic_load(&gRunning) && atomic_load(&gGeneration) == w->gen) {
                    NSRunningApplication *app = [NSRunningApplication runningApplicationWithProcessIdentifier:w->pid];
                    if (app) attachApp(app, true, false);
                }
                break;
        }
        free(w);
    }
}

static void mainSourcePerform(void *info) {
    (void)info;
    drainMainWork(true);
}

static void enqueueMainAttachObs(AXObserverRef obs, uint64_t gen) {
    if (!obs) return;
    MainWork *w = calloc(1, sizeof(MainWork));
    if (!w) { CFRelease(obs); return; }
    w->kind = MAIN_ATTACH_OBS;
    w->gen = gen;
    w->obs = obs; // transfers caller's retain
    pushMainWork(w);
}

static void enqueueMainAttachPid(pid_t pid, uint64_t gen) {
    MainWork *w = calloc(1, sizeof(MainWork));
    if (!w) return;
    w->kind = MAIN_ATTACH_PID;
    w->pid = pid;
    w->gen = gen;
    pushMainWork(w);
}

static void emitLuaEvent(const char *kind, uint32_t wid, pid_t pid, const char *appName, uint64_t gen) {
    if (pthread_main_np()) {
        if (atomic_load(&gRunning) && atomic_load(&gGeneration) == gen && luaCallbackPush(&gCallback)) {
            lua_pushstring(gCallback.L, kind ? kind : "");
            lua_pushinteger(gCallback.L, (lua_Integer)wid);
            lua_pushinteger(gCallback.L, (lua_Integer)pid);
            lua_pushstring(gCallback.L, appName ? appName : "");
            luaCallbackCall(&gCallback, 4);
        }
        return;
    }
    MainWork *w = calloc(1, sizeof(MainWork));
    if (!w) return;
    w->kind = MAIN_EVENT;
    w->gen = gen;
    w->wid = wid;
    w->pid = pid;
    if (kind) strlcpy(w->eventKind, kind, sizeof(w->eventKind));
    if (appName) strlcpy(w->appName, appName, sizeof(w->appName));
    pushMainWork(w);
}

static void scheduleDelayed(double seconds, uint64_t gen, void (^block)(void)) {
    if (!atomic_load(&gRunning) || !gTimerQueue) return;
    dispatch_source_t t = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, gTimerQueue);
    if (!t) return;
    void (^copied)(void) = Block_copy(block);
    bool stored = false;
    os_unfair_lock_lock(&gTimersLock);
    if (atomic_load(&gRunning) && atomic_load(&gGeneration) == gen && gTimerCount < MAX_TIMERS) {
        gTimers[gTimerCount++] = t;
        stored = true;
    }
    os_unfair_lock_unlock(&gTimersLock);
    if (!stored) {
        Block_release(copied);
        dispatch_release(t);
        return;
    }
    dispatch_source_set_timer(
        t,
        dispatch_time(DISPATCH_TIME_NOW, (int64_t)(seconds * NSEC_PER_SEC)),
        DISPATCH_TIME_FOREVER,
        (uint64_t)(0.005 * NSEC_PER_SEC)
    );
    dispatch_source_set_event_handler(t, ^{
        bool owned = false;
        os_unfair_lock_lock(&gTimersLock);
        for (int i = 0; i < gTimerCount; i++) {
            if (gTimers[i] == t) {
                gTimers[i] = gTimers[--gTimerCount];
                owned = true;
                break;
            }
        }
        os_unfair_lock_unlock(&gTimersLock);
        if (owned) {
            if (atomic_load(&gRunning) && atomic_load(&gGeneration) == gen) {
                copied();
            }
            dispatch_source_cancel(t);
            dispatch_release(t);
        }
    });
    dispatch_source_set_cancel_handler(t, ^{
        Block_release(copied);
    });
    dispatch_resume(t);
}

static void cancelAllTimers(void) {
    dispatch_source_t pending[MAX_TIMERS];
    int count = 0;
    os_unfair_lock_lock(&gTimersLock);
    count = gTimerCount;
    for (int i = 0; i < count; i++) pending[i] = gTimers[i];
    gTimerCount = 0;
    os_unfair_lock_unlock(&gTimersLock);

    for (int i = 0; i < count; i++) {
        dispatch_source_cancel(pending[i]);
        dispatch_release(pending[i]);
    }
    if (gTimerQueue) {
        dispatch_sync(gTimerQueue, ^{});
    }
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

static char *dupCFString(CFTypeRef val) {
    if (!val || CFGetTypeID(val) != CFStringGetTypeID()) return NULL;
    CFStringRef s = (CFStringRef)val;
    CFIndex maxLen = CFStringGetMaximumSizeForEncoding(CFStringGetLength(s), kCFStringEncodingUTF8) + 1;
    char *out = malloc((size_t)maxLen);
    if (out && !CFStringGetCString(s, out, maxLen, kCFStringEncodingUTF8)) {
        free(out);
        out = NULL;
    }
    return out;
}

static bool cfBoolOr(CFTypeRef val, bool fallback) {
    if (!val || CFGetTypeID(val) != CFBooleanGetTypeID()) return fallback;
    return CFBooleanGetValue((CFBooleanRef)val);
}

static bool classifyWindow(AXUIElementRef win, uint32_t wid, bool *outMin, bool *outFull, bool fastTimeout) {
    int64_t level = 0;
    if (slWindowLevel(wid, &level) && level > 3) return false;

    AXUIElementSetMessagingTimeout(win, fastTimeout ? 0.05 : 0.25);

    // Fetch all 5 core attributes in a single AX IPC round-trip.
    static CFArrayRef kCoreAttrs = NULL;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        CFStringRef attrs[5] = {
            kAXRoleAttribute,
            kAXSubroleAttribute,
            kAXTitleAttribute,
            kAXMinimizedAttribute,
            CFSTR("AXFullScreen"),
        };
        kCoreAttrs = CFArrayCreate(kCFAllocatorDefault, (const void **)attrs, 5, &kCFTypeArrayCallBacks);
    });

    char *role = NULL, *subrole = NULL, *title = NULL;
    bool min = false, full = false;
    CFArrayRef values = NULL;
    if (AXUIElementCopyMultipleAttributeValues(win, kCoreAttrs, 0, &values) == kAXErrorSuccess
        && values && CFArrayGetCount(values) == 5) {
        role = dupCFString(CFArrayGetValueAtIndex(values, 0));
        subrole = dupCFString(CFArrayGetValueAtIndex(values, 1));
        title = dupCFString(CFArrayGetValueAtIndex(values, 2));
        min = cfBoolOr(CFArrayGetValueAtIndex(values, 3), false);
        full = cfBoolOr(CFArrayGetValueAtIndex(values, 4), false);
        CFRelease(values);
    } else {
        if (values) CFRelease(values);
        role = copyAXString(win, kAXRoleAttribute);
        subrole = copyAXString(win, kAXSubroleAttribute);
        title = copyAXString(win, kAXTitleAttribute);
        min = copyAXBool(win, kAXMinimizedAttribute, false);
        full = copyAXBool(win, CFSTR("AXFullScreen"), false);
    }

    bool ok = true;
    bool isStandard = (subrole && strcmp(subrole, "AXStandardWindow") == 0);
    if (isPiPTitle(title)) {
        ok = false;
    } else if (role && role[0] && strcmp(role, "AXWindow") != 0) {
        ok = false;
    } else if (!isManagedSubrole(subrole)) {
        ok = false;
    } else if (!isStandard) {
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

    // Only apply the tiny-bounds filter to non-standard subwindows (tooltips /
    // helper popups); brand-new AXStandardWindows may briefly report 0x0 on
    // kAXWindowCreatedNotification before WindowServer maps their frame.
    if (!min && !isStandard) {
        CGRect b = CGRectZero;
        if (slWindowBounds(wid, &b) && (b.size.width < 40.0 || b.size.height < 40.0)) {
            return false;
        }
    }
    if (outMin) *outMin = min;
    if (outFull) *outFull = full;
    return true;
}

// ---------------------------------------------------------------------------
// Per-window AX notification registration (no Move/Resize — events.so owns those)
// ---------------------------------------------------------------------------

static void rescanPid(pid_t pid, bool emitInitial);
static void axCallback(AXObserverRef obs, AXUIElementRef element, CFStringRef notification, void *refcon);

// Registration/removal (AXObserverCreate / AddNotification / RemoveNotification)
// does cross-process IPC, so it runs off-thread on the app's serial worker;
// ONLY CFRunLoopAddSource / RemoveSource touches CFRunLoopGetMain() (<1us, no IPC)
// so axCallback still fires synchronously on the main thread with 0 thread hops!
static void attachWindowNotifs(pid_t pid, uint32_t wid, AXUIElementRef winEl) {
    if (!winEl || !wid || pid <= 0 || !gObsQueue || !gWorkGroup) return;
    AXObserverRef obs = NULL;
    os_unfair_lock_lock(&gAppsLock);
    ObservedApp *a = findAppLocked(pid);
    if (a && a->observer) {
        obs = (AXObserverRef)CFRetain(a->observer);
    }
    os_unfair_lock_unlock(&gAppsLock);
    if (!obs) return;

    CFRetain(winEl);
    dispatch_group_async(gWorkGroup, gObsQueue, ^{
        if (atomic_load(&gRunning)) {
            void *rc = packRefcon(pid, wid);
            AXObserverAddNotification(obs, winEl, gNotifDestroyed, rc);
            AXObserverAddNotification(obs, winEl, gNotifTitleChanged, rc);
            AXObserverAddNotification(obs, winEl, gNotifMinimized, rc);
            AXObserverAddNotification(obs, winEl, gNotifDeminiaturized, rc);
        }
        CFRelease(obs);
        CFRelease(winEl);
    });
}

static void detachWindowNotifs(pid_t pid, AXUIElementRef winEl) {
    if (!winEl) return;
    AXObserverRef obs = NULL;
    if (gObsQueue && gWorkGroup) {
        os_unfair_lock_lock(&gAppsLock);
        ObservedApp *a = findAppLocked(pid);
        if (a && a->observer) {
            obs = (AXObserverRef)CFRetain(a->observer);
        }
        os_unfair_lock_unlock(&gAppsLock);
    }
    if (!obs) {
        CFRelease(winEl);
        return;
    }

    dispatch_group_async(gWorkGroup, gObsQueue, ^{
        if (atomic_load(&gRunning)) {
            AXObserverRemoveNotification(obs, winEl, gNotifDestroyed);
            AXObserverRemoveNotification(obs, winEl, gNotifTitleChanged);
            AXObserverRemoveNotification(obs, winEl, gNotifMinimized);
            AXObserverRemoveNotification(obs, winEl, gNotifDeminiaturized);
        }
        CFRelease(obs);
        CFRelease(winEl);
    });
}

static void attachAppObserverWithRetry(pid_t pid, uint64_t gen, int attempt, bool emitInitial) {
    if (!gObsQueue || !gWorkGroup) return;
    bool already = false;
    os_unfair_lock_lock(&gAppsLock);
    ObservedApp *check = findAppLocked(pid);
    if (!check || check->observer != NULL) {
        already = true;
    }
    os_unfair_lock_unlock(&gAppsLock);
    if (already) return;

    // Serialize all AXObserverCreate / AddNotification / RemoveNotification
    // calls on one serial queue: HIServices' internal observer registry is not
    // thread-safe across concurrent multi-thread AXObserver mutations.
    dispatch_group_async(gWorkGroup, gObsQueue, ^{
        if (!atomic_load(&gRunning) || atomic_load(&gGeneration) != gen) return;

        AXObserverRef obs = NULL;
        if (AXObserverCreate(pid, axCallback, &obs) != kAXErrorSuccess || !obs) {
            if (attempt < 5) {
                static const double kDelays[] = { 0.08, 0.20, 0.45, 0.90, 1.80 };
                double delay = kDelays[attempt];
                scheduleDelayed(delay, gen, ^{
                    attachAppObserverWithRetry(pid, gen, attempt + 1, emitInitial);
                });
            }
            return;
        }

        AXUIElementRef appEl = AXUIElementCreateApplication(pid);
        AXUIElementSetMessagingTimeout(appEl, 0.25);
        // Only lifecycle/focus/title notifications — NEVER Moved/Resized (events.so owns those).
        CFStringRef notifs[] = {
            gNotifCreated,
            gNotifDestroyed,
            gNotifFocused,
            gNotifMinimized,
            gNotifDeminiaturized,
            gNotifTitleChanged,
        };
        void *appRC = packRefcon(pid, 0);
        for (size_t i = 0; i < sizeof(notifs) / sizeof(notifs[0]); i++) {
            AXObserverAddNotification(obs, appEl, notifs[i], appRC);
        }

        bool stored = false;
        uint32_t existingWids[MAX_WIDS_PER_APP];
        AXUIElementRef existingEls[MAX_WIDS_PER_APP];
        int existingCount = 0;
        os_unfair_lock_lock(&gAppsLock);
        ObservedApp *a = findAppLocked(pid);
        if (atomic_load(&gRunning) && atomic_load(&gGeneration) == gen && a && !a->observer) {
            // Retain for `a->observer`; this queue keeps its own retain until
            // notification registration and main-runloop attach handoff complete.
            a->observer = (AXObserverRef)CFRetain(obs);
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
            CFRelease(obs);
            CFRelease(appEl);
            return;
        }

        for (int i = 0; i < existingCount; i++) {
            if (atomic_load(&gRunning) && atomic_load(&gGeneration) == gen) {
                void *wrc = packRefcon(pid, existingWids[i]);
                AXObserverAddNotification(obs, existingEls[i], gNotifDestroyed, wrc);
                AXObserverAddNotification(obs, existingEls[i], gNotifTitleChanged, wrc);
                AXObserverAddNotification(obs, existingEls[i], gNotifMinimized, wrc);
                AXObserverAddNotification(obs, existingEls[i], gNotifDeminiaturized, wrc);
            }
            CFRelease(existingEls[i]);
        }

        // Pure local runloop source attach (<1us, zero IPC): delivers axCallback
        // synchronously on CFRunLoopGetMain() in kCFRunLoopCommonModes!
        if (atomic_load(&gRunning) && atomic_load(&gGeneration) == gen) {
            enqueueMainAttachObs(obs, gen); // takes ownership of our retain
        } else {
            CFRelease(obs);
        }

        if (attempt > 0) rescanPid(pid, emitInitial);
    });
}

// ---------------------------------------------------------------------------
// Per-app window rescan, Space refresh & AX callback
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
    if (!worker || !gWorkGroup) {
        if (worker) dispatch_release(worker);
        return;
    }

    char *nameCopy = strdup(appName);
    dispatch_group_async(gWorkGroup, worker, ^{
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

        // Snapshot already-tracked windows so rescanPid only runs AX
        // classification + SkyLight space lookup on genuinely NEW windows.
        uint32_t prevWids[MAX_WIDS_PER_APP];
        bool prevMin[MAX_WIDS_PER_APP];
        bool prevFull[MAX_WIDS_PER_APP];
        bool prevOnSpace[MAX_WIDS_PER_APP];
        int prevCount = 0;
        os_unfair_lock_lock(&gAppsLock);
        ObservedApp *snap = findAppLocked(pid);
        if (snap) {
            prevCount = snap->widCount;
            for (int i = 0; i < prevCount; i++) {
                prevWids[i] = snap->wids[i];
                prevMin[i] = snap->minimized[i];
                prevFull[i] = snap->fullScreen[i];
                prevOnSpace[i] = snap->onCurrentSpace[i];
            }
        }
        os_unfair_lock_unlock(&gAppsLock);

        uint64_t activeSpaces[32];
        int activeCount = -1; // lazily fetched only if a new window needs space check

        uint32_t newWids[MAX_WIDS_PER_APP];
        AXUIElementRef newEls[MAX_WIDS_PER_APP];
        bool newMin[MAX_WIDS_PER_APP];
        bool newFull[MAX_WIDS_PER_APP];
        bool newOnSpace[MAX_WIDS_PER_APP];
        int newCount = 0;

        CFIndex n = CFArrayGetCount(list);
        for (CFIndex i = 0; i < n && newCount < MAX_WIDS_PER_APP; i++) {
            AXUIElementRef win = (AXUIElementRef)CFArrayGetValueAtIndex(list, i);
            CGWindowID wid = 0;
            if (_AXUIElementGetWindow(win, &wid) != kAXErrorSuccess || !wid) continue;

            int knownIdx = -1;
            for (int k = 0; k < prevCount; k++) {
                if (prevWids[k] == wid) { knownIdx = k; break; }
            }
            if (knownIdx >= 0) {
                newWids[newCount] = wid;
                newEls[newCount] = (AXUIElementRef)CFRetain(win);
                newMin[newCount] = prevMin[knownIdx];
                newFull[newCount] = prevFull[knownIdx];
                newOnSpace[newCount] = prevOnSpace[knownIdx];
                newCount++;
                continue;
            }

            bool isMin = false, isFull = false;
            if (!classifyWindow(win, wid, &isMin, &isFull, false)) continue;
            bool onSpace = true;
            if (emitInitial) {
                if (activeCount < 0) activeCount = copyActiveSpaceIDs(activeSpaces, 32);
                onSpace = slWidInSpaces(wid, activeSpaces, activeCount);
            }
            newWids[newCount] = wid;
            newEls[newCount] = (AXUIElementRef)CFRetain(win);
            newMin[newCount] = isMin;
            newFull[newCount] = isFull;
            newOnSpace[newCount] = onSpace;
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
            AXUIElementRef keptEls[MAX_WIDS_PER_APP];
            for (int i = 0; i < newCount; i++) {
                int oldIdx = findWidIndex(cur, newWids[i]);
                if (oldIdx < 0) {
                    added[addedCount] = newWids[i];
                    addedEls[addedCount] = (AXUIElementRef)CFRetain(newEls[i]);
                    addedCount++;
                    keptEls[i] = newEls[i];
                } else {
                    keptEls[i] = cur->winEls[oldIdx];
                    cur->winEls[oldIdx] = NULL;
                    CFRelease(newEls[i]);
                }
            }
            for (int i = 0; i < cur->widCount; i++) {
                bool stillThere = false;
                for (int j = 0; j < newCount; j++) {
                    if (newWids[j] == cur->wids[i]) { stillThere = true; break; }
                }
                if (!stillThere) {
                    removed[removedCount] = cur->wids[i];
                    removedEls[removedCount] = cur->winEls[i];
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
                cur->winEls[i] = keptEls[i];
                cur->minimized[i] = newMin[i];
                cur->fullScreen[i] = newFull[i];
                cur->onCurrentSpace[i] = newOnSpace[i];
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

// Called ONCE per macOS Space change (off main thread) to refresh cached
// `onCurrentSpace` flags in a single SkyLight batch — keeping l_list() pure O(N).
static void refreshAllSpacesAsync(void) {
    uint64_t gen = atomic_load(&gGeneration);
    if (!gWorkGroup) return;
    dispatch_group_async(gWorkGroup, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        if (!atomic_load(&gRunning) || atomic_load(&gGeneration) != gen) return;
        uint64_t activeSpaces[32];
        int activeCount = copyActiveSpaceIDs(activeSpaces, 32);

        typedef struct { uint32_t wid; pid_t pid; bool prevOn; char appName[128]; } Snap;
        Snap snaps[1024];
        int snapCount = 0;

        os_unfair_lock_lock(&gAppsLock);
        for (int i = 0; i < gAppCount && snapCount < 1024; i++) {
            ObservedApp *a = gApps[i];
            for (int j = 0; j < a->widCount && snapCount < 1024; j++) {
                snaps[snapCount].wid = a->wids[j];
                snaps[snapCount].pid = a->pid;
                snaps[snapCount].prevOn = a->onCurrentSpace[j];
                strlcpy(snaps[snapCount].appName, a->appName, sizeof(snaps[snapCount].appName));
                snapCount++;
            }
        }
        os_unfair_lock_unlock(&gAppsLock);

        bool nextOn[1024];
        for (int i = 0; i < snapCount; i++) {
            nextOn[i] = slWidInSpaces(snaps[i].wid, activeSpaces, activeCount);
        }

        os_unfair_lock_lock(&gAppsLock);
        for (int i = 0; i < snapCount; i++) {
            ObservedApp *a = findAppLocked(snaps[i].pid);
            if (!a) continue;
            int idx = findWidIndex(a, snaps[i].wid);
            if (idx >= 0) a->onCurrentSpace[idx] = nextOn[i];
        }
        os_unfair_lock_unlock(&gAppsLock);

        for (int i = 0; i < snapCount; i++) {
            if (nextOn[i] != snaps[i].prevOn) {
                emitLuaEvent(nextOn[i] ? "inCurrentSpace" : "notInCurrentSpace",
                    snaps[i].wid, snaps[i].pid, snaps[i].appName, gen);
            }
        }
    });
}

static bool tryRegisterNewWindow(pid_t pid, uint32_t wid, AXUIElementRef winEl, const char *appName, uint64_t gen, bool fastTimeout) {
    if (!winEl || !wid || pid <= 0) return false;
    bool already = false;
    os_unfair_lock_lock(&gAppsLock);
    ObservedApp *check = findAppLocked(pid);
    already = (check == NULL) || (findWidIndex(check, wid) >= 0);
    os_unfair_lock_unlock(&gAppsLock);
    if (already) return true;

    bool isMin = false, isFull = false;
    if (!classifyWindow(winEl, wid, &isMin, &isFull, fastTimeout)) return false;

    bool inserted = false;
    os_unfair_lock_lock(&gAppsLock);
    ObservedApp *cur = findAppLocked(pid);
    if (cur && findWidIndex(cur, wid) < 0 && cur->widCount < MAX_WIDS_PER_APP) {
        int idx = cur->widCount++;
        cur->wids[idx] = wid;
        cur->winEls[idx] = (AXUIElementRef)CFRetain(winEl);
        cur->minimized[idx] = isMin;
        cur->fullScreen[idx] = isFull;
        cur->onCurrentSpace[idx] = true;
        inserted = true;
    }
    os_unfair_lock_unlock(&gAppsLock);
    if (inserted) {
        attachWindowNotifs(pid, wid, winEl);
        emitLuaEvent("created", wid, pid, appName, gen);
    }
    return true;
}

// Emits "focused" only if `pid` is still the frontmost active application and
// `wid` is tracked (not hidden/minimized/background) and not already focused.
static void emitFocusedIfActive(uint32_t wid, pid_t pid, const char *appName, uint64_t gen) {
    if (!wid || pid <= 0) return;
    if (pid != atomic_load(&gActivePid)) return;

    bool tracked = false;
    os_unfair_lock_lock(&gAppsLock);
    ObservedApp *a = findAppLocked(pid);
    if (a && !a->hidden && findWidIndex(a, wid) >= 0) tracked = true;
    os_unfair_lock_unlock(&gAppsLock);
    if (!tracked) return;

    if (atomic_exchange(&gFocusedWid, wid) == wid) return;
    atomic_store(&gFocusedPid, pid);
    emitLuaEvent("focused", wid, pid, appName, gen);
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
    if (!worker || !gWorkGroup) {
        if (worker) dispatch_release(worker);
        return;
    }

    char *nameCopy = strdup(appName);
    dispatch_group_async(gWorkGroup, worker, ^{
        if (!atomic_load(&gRunning) || atomic_load(&gGeneration) != gen
            || pid != atomic_load(&gActivePid)) {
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
                if (_AXUIElementGetWindow((AXUIElementRef)winRef, &wid) == kAXErrorSuccess && wid
                    && pid == atomic_load(&gActivePid)) {
                    tryRegisterNewWindow(pid, wid, (AXUIElementRef)winRef, nameCopy, gen, false);
                    emitFocusedIfActive(wid, pid, nameCopy, gen);
                }
                CFRelease(winRef);
            }
            CFRelease(appEl);
        }
        free(nameCopy);
    });
    dispatch_release(worker);
}

static void removeTrackedWidAndEmit(uint32_t wid, uint64_t gen) {
    if (!wid) return;
    pid_t pid = 0;
    char appName[128] = {0};
    AXUIElementRef oldEl = NULL;
    bool found = false;

    os_unfair_lock_lock(&gAppsLock);
    for (int i = 0; i < gAppCount && !found; i++) {
        ObservedApp *a = gApps[i];
        int idx = findWidIndex(a, wid);
        if (idx >= 0) {
            found = true;
            pid = a->pid;
            strlcpy(appName, a->appName, sizeof(appName));
            oldEl = a->winEls[idx];
            int last = --a->widCount;
            a->wids[idx] = a->wids[last];
            a->winEls[idx] = a->winEls[last];
            a->winEls[last] = NULL;
            a->minimized[idx] = a->minimized[last];
            a->fullScreen[idx] = a->fullScreen[last];
            a->onCurrentSpace[idx] = a->onCurrentSpace[last];
        }
    }
    os_unfair_lock_unlock(&gAppsLock);

    if (oldEl) detachWindowNotifs(pid, oldEl);
    if (found) {
        uint32_t expected = wid;
        atomic_compare_exchange_strong(&gFocusedWid, &expected, 0);
        emitLuaEvent("destroyed", wid, pid, appName, gen);
    }
}

// Runs directly on CFRunLoopGetMain() in kCFRunLoopCommonModes (0 thread hops!)
// matching hs.window.filter's exact creation/focus timing while keeping
// l_list() O(N) memory-only and dropping Move/Resize AX echo.
static void axCallback(AXObserverRef obs, AXUIElementRef element, CFStringRef notification, void *refcon) {
    (void)obs;
    if (!atomic_load(&gRunning) || !notification) return;
    pid_t pid = 0;
    uint32_t refWid = 0;
    unpackRefcon(refcon, &pid, &refWid);
    if (pid <= 0) return;
    uint64_t gen = atomic_load(&gGeneration);

    char appName[128] = {0};
    bool foundApp = false;
    os_unfair_lock_lock(&gAppsLock);
    ObservedApp *a = findAppLocked(pid);
    if (a) {
        foundApp = true;
        strlcpy(appName, a->appName, sizeof(appName));
    }
    os_unfair_lock_unlock(&gAppsLock);
    if (!foundApp) return;

    if (element) CFRetain(element);
    CGWindowID wid = refWid;
    if (!wid && element) _AXUIElementGetWindow(element, &wid);

    if (CFEqual(notification, kAXWindowCreatedNotification)) {
        if (element && wid) {
            if (!tryRegisterNewWindow(pid, wid, element, appName, gen, true)) {
                scheduleDelayed(0.05, gen, ^{
                    rescanPid(pid, false);
                });
            }
        }
    } else if (CFEqual(notification, kAXUIElementDestroyedNotification)) {
        if (wid) {
            removeTrackedWidAndEmit(wid, gen);
        } else {
            rescanPid(pid, false);
        }
    } else if (CFEqual(notification, kAXFocusedWindowChangedNotification)) {
        // Ignore focus notifications from background (non-frontmost) apps:
        // macOS can deliver AXFocusedWindowChanged for hidden/background apps
        // (Electron, browsers, TextEdit), which would otherwise steal focus
        // and drop the active window's accent border.
        if (wid && pid == atomic_load(&gActivePid)) {
            if (element) tryRegisterNewWindow(pid, wid, element, appName, gen, true);
            if (atomic_load(&gRunning) && atomic_load(&gGeneration) == gen) {
                emitFocusedIfActive(wid, pid, appName, gen);
            }
        }
    } else if (CFEqual(notification, kAXWindowMiniaturizedNotification)) {
        if (wid) {
            os_unfair_lock_lock(&gAppsLock);
            ObservedApp *cur = findAppLocked(pid);
            if (cur) {
                int idx = findWidIndex(cur, wid);
                if (idx >= 0) cur->minimized[idx] = true;
            }
            os_unfair_lock_unlock(&gAppsLock);
            emitLuaEvent("minimized", wid, pid, appName, gen);
        }
    } else if (CFEqual(notification, kAXWindowDeminiaturizedNotification)) {
        if (wid) {
            os_unfair_lock_lock(&gAppsLock);
            ObservedApp *cur = findAppLocked(pid);
            if (cur) {
                int idx = findWidIndex(cur, wid);
                if (idx >= 0) cur->minimized[idx] = false;
            }
            os_unfair_lock_unlock(&gAppsLock);
            emitLuaEvent("unminimized", wid, pid, appName, gen);
        }
    } else if (CFEqual(notification, kAXTitleChangedNotification)) {
        if (wid) emitLuaEvent("titleChanged", wid, pid, appName, gen);
    }

    if (element) CFRelease(element);
}

// ---------------------------------------------------------------------------
// SkyLight instant window create / destroy callbacks (sub-1ms close!)
// ---------------------------------------------------------------------------

static void onSLWindowDestroyed(uint32_t event, void *data, size_t length, void *ctx, int conn) {
    (void)event; (void)ctx; (void)conn;
    if (!atomic_load(&gRunning) || !data || length < 12) return;
    uint32_t wid = 0;
    memcpy(&wid, (const char *)data + 8, sizeof(uint32_t));
    if (!wid) return;
    removeTrackedWidAndEmit(wid, atomic_load(&gGeneration));
}

static void onSLWindowCreated(uint32_t event, void *data, size_t length, void *ctx, int conn) {
    (void)event; (void)ctx; (void)conn;
    if (!atomic_load(&gRunning) || !data || length < 12) return;
    uint32_t wid = 0;
    memcpy(&wid, (const char *)data + 8, sizeof(uint32_t));
    if (!wid) return;

    // Fast filter: ignore elevated overlays before touching any app worker.
    int64_t level = 0;
    if (slWindowLevel(wid, &level) && level > 3) return;

    pid_t pid = slWindowOwnerPid(wid);
    if (pid <= 0 || pid == getpid()) return;

    bool tracked = false;
    bool hasObserver = false;
    bool alreadyHasWid = false;
    os_unfair_lock_lock(&gAppsLock);
    ObservedApp *a = findAppLocked(pid);
    if (a) {
        tracked = true;
        hasObserver = (a->observer != NULL);
        alreadyHasWid = (findWidIndex(a, wid) >= 0);
    }
    os_unfair_lock_unlock(&gAppsLock);

    if (alreadyHasWid) return;
    uint64_t gen = atomic_load(&gGeneration);
    if (tracked && hasObserver) {
        // Give synchronous main-thread kAXWindowCreatedNotification a brief
        // head start so we don't spawn a redundant AXWindows rescan.
        scheduleDelayed(0.025, gen, ^{
            bool stillMissing = false;
            os_unfair_lock_lock(&gAppsLock);
            ObservedApp *cur = findAppLocked(pid);
            if (cur && findWidIndex(cur, wid) < 0) stillMissing = true;
            os_unfair_lock_unlock(&gAppsLock);
            if (stillMissing) rescanPid(pid, false);
        });
    } else if (tracked) {
        rescanPid(pid, false);
    } else {
        enqueueMainAttachPid(pid, gen);
    }
}

static void attachApp(NSRunningApplication *app, bool scanWindows, bool emitInitial) {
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
            dispatch_queue_attr_t attr = dispatch_queue_attr_make_with_qos_class(
                DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, 0);
            a->worker = dispatch_queue_create(label, attr);
            gApps[gAppCount++] = a;
            added = true;
        }
    }
    os_unfair_lock_unlock(&gAppsLock);
    if (!added) return;

    attachAppObserverWithRetry(pid, atomic_load(&gGeneration), 0, emitInitial);
    if (scanWindows) rescanPid(pid, emitInitial);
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

    // Remove from main runloop immediately (we're on main thread), then
    // serialize CFRelease behind any in-flight AXObserverAdd/Remove on gObsQueue.
    if (obs) {
        CFRunLoopRemoveSource(
            CFRunLoopGetMain(),
            AXObserverGetRunLoopSource(obs),
            kCFRunLoopCommonModes
        );
    }
    if (gObsQueue && (obs || appEl) && gWorkGroup) {
        dispatch_group_async(gWorkGroup, gObsQueue, ^{
            if (obs) CFRelease(obs);
            if (appEl) CFRelease(appEl);
        });
    } else {
        if (obs) CFRelease(obs);
        if (appEl) CFRelease(appEl);
    }
    if (worker) dispatch_release(worker);
}

// ---------------------------------------------------------------------------
// NSWorkspace notification handlers (block observers — no ObjC class in bundle)
// ---------------------------------------------------------------------------

static void handleAppActivated(NSRunningApplication *app) {
    if (!app) return;
    pid_t pid = app.processIdentifier;
    atomic_store(&gActivePid, pid);
    uint64_t gen = atomic_load(&gGeneration);

    bool isExcluded = (pid <= 0 || pid == getpid()
        || app.activationPolicy == NSApplicationActivationPolicyProhibited
        || isSystemExcludedBundle(app.bundleIdentifier ? app.bundleIdentifier.UTF8String : "",
                                  app.localizedName ? app.localizedName.UTF8String : "")
        || isUserIgnored(app.localizedName ? app.localizedName.UTF8String : ""));

    if (isExcluded) {
        uint32_t prevWid = atomic_exchange(&gFocusedWid, 0);
        pid_t prevPid = atomic_exchange(&gFocusedPid, 0);
        if (prevWid) emitLuaEvent("unfocused", prevWid, prevPid, "", gen);
        return;
    }

    bool needsAttach = false;
    bool needsObs = false;
    os_unfair_lock_lock(&gAppsLock);
    ObservedApp *a = findAppLocked(pid);
    if (!a) needsAttach = true;
    else if (!a->observer) needsObs = true;
    os_unfair_lock_unlock(&gAppsLock);

    if (needsAttach) attachApp(app, true, false);
    else if (needsObs) attachAppObserverWithRetry(pid, gen, 0, false);
    queryFocusedWindowForPid(pid, gen);
}

static void handleAppHidden(NSRunningApplication *app) {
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

    if (atomic_load(&gFocusedPid) == pid) {
        atomic_store(&gFocusedWid, 0);
        atomic_store(&gFocusedPid, 0);
    }
    for (int i = 0; i < n; i++) emitLuaEvent("hidden", wids[i], pid, appName, gen);
}

static void handleAppUnhidden(NSRunningApplication *app) {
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

    for (int i = 0; i < n; i++) emitLuaEvent("visible", wids[i], pid, appName, gen);
    rescanPid(pid, true);
}

// ---------------------------------------------------------------------------
// Lifecycle & Lua bindings
// ---------------------------------------------------------------------------

static void stopObserver(void) {
    atomic_store(&gRunning, false);
    atomic_fetch_add(&gGeneration, 1);

    if (sMainCid && sSLSRemoveConnectionNotifyProc) {
        if (gSLCreateRegistered) {
            sSLSRemoveConnectionNotifyProc(sMainCid, (void *)onSLWindowCreated, SL_EVENT_WINDOW_CREATE, NULL);
            gSLCreateRegistered = false;
        }
        if (gSLDestroyRegistered) {
            sSLSRemoveConnectionNotifyProc(sMainCid, (void *)onSLWindowDestroyed, SL_EVENT_WINDOW_DESTROY, NULL);
            gSLDestroyRegistered = false;
        }
    }

    NSNotificationCenter *nc = [[NSWorkspace sharedWorkspace] notificationCenter];
    for (int i = 0; i < WS_TOKEN_COUNT; i++) {
        if (gWsTokens[i]) {
            [nc removeObserver:gWsTokens[i]];
            [gWsTokens[i] release];
            gWsTokens[i] = nil;
        }
    }

    cancelAllTimers();

    ObservedApp *toFree[MAX_APPS];
    int n = 0;
    os_unfair_lock_lock(&gAppsLock);
    n = gAppCount;
    memcpy(toFree, gApps, sizeof(ObservedApp *) * (size_t)n);
    gAppCount = 0;
    os_unfair_lock_unlock(&gAppsLock);

    // Wait for every background AXObserver/rescan/space block to finish before
    // detaching and releasing any AXObserverRef or unloading the bundle.
    if (gWorkGroup) {
        dispatch_group_wait(gWorkGroup, DISPATCH_TIME_FOREVER);
    }

    CFRunLoopSourceRef src = NULL;
    os_unfair_lock_lock(&gMainLock);
    src = gMainSource;
    gMainSource = NULL;
    os_unfair_lock_unlock(&gMainLock);
    if (src) {
        CFRunLoopRemoveSource(CFRunLoopGetMain(), src, kCFRunLoopCommonModes);
        CFRunLoopSourceInvalidate(src);
        CFRelease(src);
    }
    drainMainWork(false);

    for (int i = 0; i < n; i++) {
        if (toFree[i]->observer) {
            CFRunLoopRemoveSource(
                CFRunLoopGetMain(),
                AXObserverGetRunLoopSource(toFree[i]->observer),
                kCFRunLoopCommonModes
            );
            CFRelease(toFree[i]->observer);
        }
        if (toFree[i]->appElement) CFRelease(toFree[i]->appElement);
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
    ensureSkyLight();

    if (!gWorkGroup) gWorkGroup = dispatch_group_create();
    if (!gTimerQueue) gTimerQueue = dispatch_queue_create("hyprspoon.obs.timers", DISPATCH_QUEUE_SERIAL);
    if (!gObsQueue) gObsQueue = dispatch_queue_create("hyprspoon.obs.ax", DISPATCH_QUEUE_SERIAL);
    initNotifStrings();

    CFRunLoopSourceContext ctx = { 0 };
    ctx.perform = mainSourcePerform;
    CFRunLoopSourceRef src = CFRunLoopSourceCreate(kCFAllocatorDefault, 0, &ctx);
    os_unfair_lock_lock(&gMainLock);
    gMainSource = src;
    os_unfair_lock_unlock(&gMainLock);
    if (src) CFRunLoopAddSource(CFRunLoopGetMain(), src, kCFRunLoopCommonModes);

    gIgnoredCount = 0;
    if (lua_istable(L, 2)) {
        lua_Integer len = luaL_len(L, 2);
        for (lua_Integer i = 1; i <= len && gIgnoredCount < MAX_IGNORED; i++) {
            lua_rawgeti(L, 2, i);
            const char *s = lua_tostring(L, -1);
            if (s && s[0]) strlcpy(gIgnoredApps[gIgnoredCount++], s, sizeof(gIgnoredApps[0]));
            lua_pop(L, 1);
        }
    }

    luaCallbackSet(&gCallback, L, 1);
    atomic_fetch_add(&gGeneration, 1);
    NSRunningApplication *front = [[NSWorkspace sharedWorkspace] frontmostApplication];
    atomic_store(&gActivePid, front ? front.processIdentifier : 0);
    atomic_store(&gFocusedWid, 0);
    atomic_store(&gFocusedPid, 0);
    atomic_store(&gRunning, true);

    if (sMainCid && sSLSRegisterConnectionNotifyProc) {
        gSLCreateRegistered = sSLSRegisterConnectionNotifyProc(
            sMainCid, (void *)onSLWindowCreated, SL_EVENT_WINDOW_CREATE, NULL
        ) == kCGErrorSuccess;
        gSLDestroyRegistered = sSLSRegisterConnectionNotifyProc(
            sMainCid, (void *)onSLWindowDestroyed, SL_EVENT_WINDOW_DESTROY, NULL
        ) == kCGErrorSuccess;
    }

    NSNotificationCenter *nc = [[NSWorkspace sharedWorkspace] notificationCenter];
    gWsTokens[0] = [[nc addObserverForName:NSWorkspaceDidLaunchApplicationNotification object:nil queue:nil usingBlock:^(NSNotification *note) {
        NSRunningApplication *app = note.userInfo[NSWorkspaceApplicationKey];
        if (app) attachApp(app, true, false);
    }] retain];
    gWsTokens[1] = [[nc addObserverForName:NSWorkspaceDidTerminateApplicationNotification object:nil queue:nil usingBlock:^(NSNotification *note) {
        NSRunningApplication *app = note.userInfo[NSWorkspaceApplicationKey];
        if (app) detachApp(app.processIdentifier, true);
    }] retain];
    gWsTokens[2] = [[nc addObserverForName:NSWorkspaceDidActivateApplicationNotification object:nil queue:nil usingBlock:^(NSNotification *note) {
        handleAppActivated(note.userInfo[NSWorkspaceApplicationKey]);
    }] retain];
    gWsTokens[3] = [[nc addObserverForName:NSWorkspaceDidHideApplicationNotification object:nil queue:nil usingBlock:^(NSNotification *note) {
        handleAppHidden(note.userInfo[NSWorkspaceApplicationKey]);
    }] retain];
    gWsTokens[4] = [[nc addObserverForName:NSWorkspaceDidUnhideApplicationNotification object:nil queue:nil usingBlock:^(NSNotification *note) {
        handleAppUnhidden(note.userInfo[NSWorkspaceApplicationKey]);
    }] retain];
    gWsTokens[5] = [[nc addObserverForName:NSWorkspaceActiveSpaceDidChangeNotification object:nil queue:nil usingBlock:^(NSNotification *note) {
        (void)note;
        refreshAllSpacesAsync();
    }] retain];

    // Attach the frontmost app first so its focused window & border appear
    // immediately after a reload before background apps finish scanning.
    if (front) attachApp(front, true, true);
    for (NSRunningApplication *app in [[NSWorkspace sharedWorkspace] runningApplications]) {
        if (front && app.processIdentifier == front.processIdentifier) continue;
        attachApp(app, true, true);
    }

    lua_pushboolean(L, true);
    return 1;
}

static int l_stop(lua_State *L) {
    stopObserver();
    (void)L;
    return 0;
}

// Pure O(N) lock-protected memory read (< 5 microseconds, ZERO SkyLight/AX IPC).
static int l_list(lua_State *L) {
    uint32_t out[1024];
    int count = 0;

    os_unfair_lock_lock(&gAppsLock);
    for (int i = 0; i < gAppCount && count < 1024; i++) {
        ObservedApp *a = gApps[i];
        if (a->hidden) continue;
        for (int j = 0; j < a->widCount && count < 1024; j++) {
            if (a->minimized[j] || !a->onCurrentSpace[j]) continue;
            out[count++] = a->wids[j];
        }
    }
    os_unfair_lock_unlock(&gAppsLock);

    lua_createtable(L, count, 0);
    for (int i = 0; i < count; i++) {
        lua_pushinteger(L, (lua_Integer)out[i]);
        lua_rawseti(L, -2, i + 1);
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

static const luaL_Reg funcs[] = {
    { "start", l_start },
    { "stop", l_stop },
    { "list", l_list },
    { "rescan", l_rescan },
    { NULL, NULL },
};

static int l_gc(lua_State *L) {
    (void)L;
    stopObserver();
    releaseNotifStrings();
    if (gTimerQueue) { dispatch_release(gTimerQueue); gTimerQueue = NULL; }
    if (gObsQueue) { dispatch_release(gObsQueue); gObsQueue = NULL; }
    if (gWorkGroup) { dispatch_release(gWorkGroup); gWorkGroup = NULL; }
    return 0;
}

int luaopen_hyprspoon_native_observer(lua_State *L) {
    luaKeepLoaded((const void *)luaopen_hyprspoon_native_observer);
    luaL_newlib(L, funcs);

    lua_newuserdata(L, 1);
    lua_newtable(L);
    lua_pushcfunction(L, l_gc);
    lua_setfield(L, -2, "__gc");
    lua_setmetatable(L, -2);
    lua_setfield(L, -2, "_sentinel");
    return 1;
}
