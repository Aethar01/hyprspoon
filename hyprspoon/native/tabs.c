// Native tabs are off screen and have no Space. Frames are deliberately not
// consulted: WindowServer leaves a background tab's old frame behind.
#include "frames.h"
#include "skylight.h"
#include <string.h>
#include <stdlib.h>
#include <stdatomic.h>
#include <os/lock.h>
#include "luacall.h"

extern AXError _AXUIElementGetWindow(AXUIElementRef, CGWindowID *);
static AXUIElementRef (*remoteElement)(CFDataRef);
static int (*mainConnection)(void);
static CFArrayRef (*windowSpaces)(int, int, CFArrayRef);

static CFTypeRef attribute(AXUIElementRef el, CFStringRef name) {
    AXUIElementSetMessagingTimeout(el, 0.05);
    CFTypeRef value = NULL;
    if (AXUIElementCopyAttributeValue(el, name, &value) != kAXErrorSuccess) return NULL;
    return value;
}

static CFArrayRef arrayAttribute(AXUIElementRef el, CFStringRef name) {
    CFTypeRef value = attribute(el, name);
    if (!value) return NULL;
    if (CFGetTypeID(value) != CFArrayGetTypeID()) {
        CFRelease(value);
        return NULL;
    }
    return (CFArrayRef)value;
}

static bool equalsAttribute(AXUIElementRef el, CFStringRef name, CFStringRef expected) {
    CFTypeRef value = attribute(el, name);
    bool equal = value && CFEqual(value, expected);
    if (value) CFRelease(value);
    return equal;
}

// Only AXWindow roots count: descendants also report their containing wid.
// The bounded scan is a repair path, never the normal detection path.
static AXUIElementRef remoteWindow(pid_t pid, uint64_t index) {
    if (!remoteElement) return NULL;
    unsigned char bytes[20] = {0};
    uint32_t magic = 0x636f636f;
    memcpy(bytes, &pid, 4);
    memcpy(bytes + 8, &magic, 4);
    memcpy(bytes + 12, &index, 8);
    CFDataRef token = CFDataCreate(NULL, bytes, sizeof(bytes));
    AXUIElementRef el = remoteElement(token);
    CFRelease(token);
    return el;
}

static void pushString(lua_State *L, CFTypeRef value) {
    if (!value || CFGetTypeID(value) != CFStringGetTypeID()) {
        lua_pushliteral(L, "");
        return;
    }
    char text[4096];
    if (CFStringGetCString(value, text, sizeof(text), kCFStringEncodingUTF8)) {
        lua_pushstring(L, text);
        return;
    }
    CFIndex max = CFStringGetMaximumSizeForEncoding(CFStringGetLength(value), kCFStringEncodingUTF8) + 1;
    char *buf = max > 0 ? malloc((size_t)max) : NULL;
    if (buf && CFStringGetCString(value, buf, max, kCFStringEncodingUTF8)) lua_pushstring(L, buf);
    else lua_pushliteral(L, "");
    free(buf);
}

// Results cross back through a run-loop source, never through Lua on a
// worker. Shutdown drains workers before invalidating and freeing sources.
typedef struct TabQuery {
    struct TabQuery *next;
    pid_t pid;
    CFMutableDictionaryRef wanted;
    CFMutableDictionaryRef result;
    CFRunLoopSourceRef source;
    LuaCallback callback;
    dispatch_queue_t queue;
    uint64_t cursor;
    uint32_t raise, shown;
    atomic_bool cancelled;
    CFStringRef title;
} TabQuery;
static TabQuery *queries;
static os_unfair_lock queriesLock = OS_UNFAIR_LOCK_INIT;
static atomic_bool cancelling;

static void pushDictionary(lua_State *L, CFDictionaryRef dict) {
    if (!dict) {
        lua_newtable(L);
        return;
    }
    CFIndex count = CFDictionaryGetCount(dict);
    lua_createtable(L, 0, (int)count);
    if (count <= 0) return;
    const void *stackKeys[64];
    const void *stackVals[64];
    const void **keys = count <= 64 ? stackKeys : calloc((size_t)count, sizeof(void *));
    const void **values = count <= 64 ? stackVals : calloc((size_t)count, sizeof(void *));
    if (!keys || !values) {
        if (keys != stackKeys) free(keys);
        if (values != stackVals) free(values);
        return;
    }
    CFDictionaryGetKeysAndValues(dict, keys, values);
    for (CFIndex i = 0; i < count; i++) {
        int64_t key = 0;
        CFNumberGetValue(keys[i], kCFNumberSInt64Type, &key);
        if (CFGetTypeID(values[i]) == CFDictionaryGetTypeID()) pushDictionary(L, values[i]);
        else pushString(L, values[i]);
        lua_rawseti(L, -2, key);
    }
    if (keys != stackKeys) free(keys);
    if (values != stackVals) free(values);
}

static CFMutableDictionaryRef dictionary(void) {
    return CFDictionaryCreateMutable(NULL, 0, &kCFTypeDictionaryKeyCallBacks,
        &kCFTypeDictionaryValueCallBacks);
}

static void put(CFMutableDictionaryRef dict, int64_t id, CFTypeRef value) {
    CFNumberRef key = CFNumberCreate(NULL, kCFNumberSInt64Type, &id);
    CFDictionarySetValue(dict, key, value);
    CFRelease(key);
}

// All cache users run on the owning app's serial worker. The dictionary
// itself is shared by app queues, so retain elements while holding its lock.
// Keyed by packed ((uint64_t)pid << 32) | wid directly to avoid CFString allocs.
_Static_assert(sizeof(uintptr_t) >= sizeof(uint64_t), "64-bit pointer required for packed tab cache key");
static CFMutableDictionaryRef cachedWindows;
static os_unfair_lock cacheLock = OS_UNFAIR_LOCK_INIT;
static dispatch_queue_t snapshotQueue = NULL;

static const void *cacheKey(pid_t pid, uint32_t wid) {
    uint64_t packed = ((uint64_t)(uint32_t)pid << 32) | (uint64_t)wid;
    return (const void *)(uintptr_t)packed;
}

void tabsRemember(pid_t pid, uint32_t wid, AXUIElementRef element) {
    if (!wid) return;
    const void *key = cacheKey(pid, wid);
    os_unfair_lock_lock(&cacheLock);
    if (!cachedWindows) cachedWindows = CFDictionaryCreateMutable(NULL, 0, NULL, &kCFTypeDictionaryValueCallBacks);
    if (CFDictionaryGetCount(cachedWindows) >= 512) CFDictionaryRemoveAllValues(cachedWindows);
    if (element) CFDictionarySetValue(cachedWindows, key, element);
    else CFDictionaryRemoveValue(cachedWindows, key);
    os_unfair_lock_unlock(&cacheLock);
}

static AXUIElementRef cachedWindow(pid_t pid, uint32_t wid) {
    if (!wid) return NULL;
    const void *key = cacheKey(pid, wid);
    os_unfair_lock_lock(&cacheLock);
    AXUIElementRef win = cachedWindows ? (AXUIElementRef)CFDictionaryGetValue(cachedWindows, key) : NULL;
    if (win) CFRetain(win);
    os_unfair_lock_unlock(&cacheLock);
    return win;
}

static void freeQuery(TabQuery *q) {
    CFRunLoopSourceInvalidate(q->source);
    CFRelease(q->source);
    luaCallbackClear(&q->callback);
    if (q->wanted) CFRelease(q->wanted);
    if (q->result) CFRelease(q->result);
    if (q->title) CFRelease(q->title);
    if (q->queue) dispatch_release(q->queue);
    free(q);
}

static void queryDone(void *context) {
    TabQuery *q = context;
    os_unfair_lock_lock(&queriesLock);
    TabQuery **link = &queries;
    while (*link && *link != q) link = &(*link)->next;
    if (*link) *link = q->next;
    os_unfair_lock_unlock(&queriesLock);
    LuaCallback cb = q->callback;
    q->callback = (LuaCallback)LUA_CALLBACK_NONE;
    if (luaCallbackPush(&cb)) {
        // Release the one-shot registry ref before calling into Lua so a
        // synchronous reload inside the callback cannot unref a closed state.
        lua_State *L = cb.L;
        luaCallbackClear(&cb);
        LuaCallback call = { L, LUA_NOREF };
        if (q->result) pushDictionary(L, q->result);
        else lua_pushnil(L);
        luaCallbackCall(&call, 1);
    } else {
        luaCallbackClear(&cb);
    }
    freeQuery(q);
}

void tabsCancelApp(pid_t pid) {
    os_unfair_lock_lock(&queriesLock);
    for (TabQuery *q = queries; q; q = q->next)
        if (q->pid == pid) atomic_store(&q->cancelled, true);
    os_unfair_lock_unlock(&queriesLock);
}

void tabsCancel(void) {
    atomic_store(&cancelling, true);
}

static void closeListConnection(void);

// After the workers have drained (frames.c's l_gc).
void tabsStop(void) {
    if (snapshotQueue) {
        dispatch_sync(snapshotQueue, ^{});
        dispatch_release(snapshotQueue);
        snapshotQueue = NULL;
    }
    closeListConnection();
    os_unfair_lock_lock(&cacheLock);
    if (cachedWindows) CFRelease(cachedWindows);
    cachedWindows = NULL;
    os_unfair_lock_unlock(&cacheLock);
    os_unfair_lock_lock(&queriesLock);
    TabQuery *list = queries;
    queries = NULL;
    os_unfair_lock_unlock(&queriesLock);
    while (list) {
        TabQuery *q = list;
        list = q->next;
        freeQuery(q);
    }
}

static void finishQuery(TabQuery *q) {
    CFRunLoopSourceSignal(q->source);
    CFRunLoopWakeUp(CFRunLoopGetMain());
}

static TabQuery *newQuery(lua_State *L, pid_t pid, int callback, dispatch_queue_t queueOverride) {
    if (callback) luaL_checktype(L, callback, LUA_TFUNCTION);
    TabQuery *q = calloc(1, sizeof(*q));
    q->pid = pid;
    atomic_init(&q->cancelled, false);
    q->callback = (LuaCallback)LUA_CALLBACK_NONE;
    if (callback) luaCallbackSet(&q->callback, L, callback);
    q->queue = queueOverride ? queueOverride : framesWorker(pid);
    if (q->queue) dispatch_retain(q->queue);
    CFRunLoopSourceContext context = {0};
    context.info = q;
    context.perform = queryDone;
    q->source = CFRunLoopSourceCreate(NULL, 0, &context);
    CFRunLoopAddSource(CFRunLoopGetMain(), q->source, kCFRunLoopCommonModes);
    os_unfair_lock_lock(&queriesLock);
    q->next = queries;
    queries = q;
    os_unfair_lock_unlock(&queriesLock);
    return q;
}

static void scanWindows(void *context) {
    TabQuery *q = context;
    if (atomic_load(&cancelling) || atomic_load(&q->cancelled)) { finishQuery(q); return; }
    if (!q->result) {
        q->result = dictionary();
        AXUIElementRef cached = q->raise ? cachedWindow(q->pid, q->raise) : NULL;
        if (cached) {
            AXUIElementSetMessagingTimeout(cached, 0.05);
            bool ok = AXUIElementPerformAction(cached, kAXRaiseAction) == kAXErrorSuccess;
            AXUIElementSetMessagingTimeout(cached, 1.0);
            CFRelease(cached);
            if (ok) { finishQuery(q); return; }
            tabsRemember(q->pid, q->raise, NULL);
        }
    }
    // Yield between small chunks so drag-end waits and reload cannot sit
    // behind a full token sweep. The complete range is still searched.
    double end = CFAbsoluteTimeGetCurrent() + 0.01;
    CFIndex remaining = CFDictionaryGetCount(q->wanted) - CFDictionaryGetCount(q->result);
    while (q->cursor <= 0x7fff && remaining && !atomic_load(&cancelling) && !atomic_load(&q->cancelled)
           && CFAbsoluteTimeGetCurrent() < end) {
        AXUIElementRef el = remoteWindow(q->pid, q->cursor++);
        if (!el) continue;
        AXUIElementSetMessagingTimeout(el, 0.01);
        CGWindowID wid = 0;
        if (_AXUIElementGetWindow(el, &wid) == kAXErrorSuccess && wid) {
            int64_t id = wid;
            CFNumberRef key = CFNumberCreate(NULL, kCFNumberSInt64Type, &id);
            if (CFDictionaryContainsKey(q->wanted, key)
                && !CFDictionaryContainsKey(q->result, key)
                && equalsAttribute(el, kAXRoleAttribute, kAXWindowRole)
                && equalsAttribute(el, kAXSubroleAttribute, kAXStandardWindowSubrole)) {
                CFTypeRef title = attribute(el, kAXTitleAttribute);
                CFDictionarySetValue(q->result, key, title ? title : CFSTR(""));
                if (title) CFRelease(title);
                AXUIElementSetMessagingTimeout(el, 1.0);
                tabsRemember(q->pid, wid, el);
                remaining--;
                if (q->raise == wid) {
                    AXUIElementSetMessagingTimeout(el, 0.05);
                    if (AXUIElementPerformAction(el, kAXRaiseAction) != kAXErrorSuccess)
                        tabsSelect(q->pid, q->shown, q->title);
                    AXUIElementSetMessagingTimeout(el, 1.0);
                }
            }
            CFRelease(key);
        }
        CFRelease(el);
    }
    if (remaining && q->cursor <= 0x7fff && !atomic_load(&cancelling) && !atomic_load(&q->cancelled)) {
        dispatch_async_f(q->queue, q, scanWindows);
        return;
    }
    if (remaining && q->raise && !atomic_load(&cancelling) && !atomic_load(&q->cancelled)) tabsSelect(q->pid, q->shown, q->title);
    finishQuery(q);
}

static int l_tabWindows(lua_State *L) {
    pid_t pid = (pid_t)luaL_checkinteger(L, 1);
    luaL_checktype(L, 2, LUA_TTABLE);
    luaL_checktype(L, 3, LUA_TFUNCTION);
    // Validate keys before allocating a TabQuery so a Lua error cannot leak it.
    lua_pushnil(L);
    while (lua_next(L, 2)) {
        luaL_checkinteger(L, -2);
        lua_pop(L, 1);
    }
    // Cancel any overlapping non-raise scan for the same app so remote token
    // sweeps do not pile up on the app's serial queue.
    os_unfair_lock_lock(&queriesLock);
    for (TabQuery *old = queries; old; old = old->next)
        if (old->pid == pid && !old->raise) atomic_store(&old->cancelled, true);
    os_unfair_lock_unlock(&queriesLock);
    TabQuery *q = newQuery(L, pid, 3, NULL);
    q->wanted = dictionary();
    lua_pushnil(L);
    while (lua_next(L, 2)) {
        put(q->wanted, lua_tointeger(L, -2), kCFBooleanTrue);
        lua_pop(L, 1);
    }
    if (q->queue) dispatch_async_f(q->queue, q, scanWindows);
    else finishQuery(q);
    return 0;
}

// Every window, listed over a connection of tabs' own (listCid) that draws
// nothing. A window-list call first waits for its connection's last
// CoreAnimation transaction to reach WindowServer, holding that
// connection's lock meanwhile: CGWindowListCopyWindowInfo, on Hammerspoon's
// main connection, waited up to half a second while switching quickly,
// and held up the main thread's drawing (and every hotkey) with it.
// SLSGetWindowList doesn't wait; the query for the windows' details waits
// only on listCid, which has nothing to wait for. Without these calls,
// CGWindowList.
static CGError (*newConnection)(int, int *);
static CGError (*releaseConnection)(int);
static CGError (*eventPort)(int, mach_port_t *);
static CGEventRef (*nextEvent)(int);
static CGError (*windowCount)(int, int, int *);
static CGError (*windowList)(int, int, int, uint32_t *, int *);
static CFTypeRef (*queryWindows)(int, CFArrayRef, uint32_t);
static CFTypeRef (*queryResultWindows)(CFTypeRef);
static bool (*iteratorAdvance)(CFTypeRef);
static uint32_t (*iteratorWindowID)(CFTypeRef);
static int (*iteratorPID)(CFTypeRef);
static int (*iteratorLevel)(CFTypeRef);
static uint32_t (*iteratorAttributes)(CFTypeRef);
#define LISTED_ON_SCREEN 0x2 // in iteratorAttributes, as kCGWindowIsOnscreen

static int listCid = 0;
// WindowServer sends every connection events; one left unread fills up
// until WindowServer times out on it, stalling the screen. listCid's are
// read and dropped here.
static dispatch_queue_t listDrainQueue = NULL;
static dispatch_source_t listDrain = NULL;
static mach_port_t listDrainPort = MACH_PORT_NULL;

static void drainListEvents(void *unused) {
    (void)unused;
    struct {
        mach_msg_header_t header;
        char body[4096];
    } message;
    for (;;) {
        mach_msg_return_t r = mach_msg(&message.header, MACH_RCV_MSG | MACH_RCV_TIMEOUT, 0, sizeof(message),
            listDrainPort, 0, MACH_PORT_NULL);
        if (r == MACH_MSG_SUCCESS) mach_msg_destroy(&message.header);
        else if (r != MACH_RCV_TOO_LARGE) break;
    }
    CGEventRef event;
    while ((event = nextEvent(listCid))) CFRelease(event);
}

static void openListConnection(void) {
    closeListConnection();
    newConnection = dlsym(RTLD_DEFAULT, "SLSNewConnection");
    releaseConnection = dlsym(RTLD_DEFAULT, "SLSReleaseConnection");
    eventPort = dlsym(RTLD_DEFAULT, "SLSGetEventPort");
    nextEvent = dlsym(RTLD_DEFAULT, "SLEventCreateNextEvent");
    windowCount = dlsym(RTLD_DEFAULT, "SLSGetWindowCount");
    windowList = dlsym(RTLD_DEFAULT, "SLSGetWindowList");
    queryWindows = dlsym(RTLD_DEFAULT, "SLSWindowQueryWindows");
    queryResultWindows = dlsym(RTLD_DEFAULT, "SLSWindowQueryResultCopyWindows");
    iteratorAdvance = dlsym(RTLD_DEFAULT, "SLSWindowIteratorAdvance");
    iteratorWindowID = dlsym(RTLD_DEFAULT, "SLSWindowIteratorGetWindowID");
    iteratorPID = dlsym(RTLD_DEFAULT, "SLSWindowIteratorGetPID");
    iteratorLevel = dlsym(RTLD_DEFAULT, "SLSWindowIteratorGetLevel");
    iteratorAttributes = dlsym(RTLD_DEFAULT, "SLSWindowIteratorGetAttributes");
    listCid = 0;
    if (!(newConnection && releaseConnection && eventPort && nextEvent && windowCount && windowList && queryWindows
            && queryResultWindows && iteratorAdvance && iteratorWindowID && iteratorPID && iteratorLevel
            && iteratorAttributes)) {
        return;
    }
    if (newConnection(0, &listCid) != kCGErrorSuccess) {
        listCid = 0;
        return;
    }
    listDrainQueue = dispatch_queue_create("hyprspoon.tabs.listDrain", DISPATCH_QUEUE_SERIAL);
    listDrainPort = MACH_PORT_NULL;
    if (eventPort(listCid, &listDrainPort) == kCGErrorSuccess && listDrainPort != MACH_PORT_NULL) {
        listDrain = dispatch_source_create(DISPATCH_SOURCE_TYPE_MACH_RECV, listDrainPort, 0, listDrainQueue);
        dispatch_source_set_event_handler_f(listDrain, drainListEvents);
        dispatch_resume(listDrain);
        dispatch_async_f(listDrainQueue, NULL, drainListEvents);
    } else {
        // Never leave an undrained WindowServer connection open.
        dispatch_release(listDrainQueue);
        listDrainQueue = NULL;
        releaseConnection(listCid);
        listCid = 0;
    }
}

static void closeListConnection(void) {
    if (listDrain) {
        dispatch_semaphore_t done = dispatch_semaphore_create(0);
        dispatch_source_set_cancel_handler(listDrain, ^{ dispatch_semaphore_signal(done); });
        dispatch_source_cancel(listDrain);
        dispatch_semaphore_wait(done, DISPATCH_TIME_FOREVER);
        dispatch_release(done);
        dispatch_release(listDrain);
        listDrain = NULL;
    }
    if (listDrainQueue) {
        dispatch_sync(listDrainQueue, ^{}); // nothing of it left running
        dispatch_release(listDrainQueue);
        listDrainQueue = NULL;
    }
    if (listCid) releaseConnection(listCid);
    listCid = 0;
}

// Window `wid` of app `owner`, at `layer`, goes into `result` as shown, a
// background tab, on another Space (other) or unknown. Only normal-layer
// windows (layer == 0) participate in tiling/tabs; skipping menus, tooltips,
// overlays and status items avoids spurious snapshot diffs and retiles.
static void classify(CFMutableDictionaryRef result, int owner, uint32_t wid, int layer, bool on) {
    if (layer != 0) return;
    CFStringRef state;
    if (on) {
        state = CFSTR("shown");
    } else {
        int cid = listCid ? listCid : mainConnection();
        CFArrayRef ids = slWindowList(wid);
        CFArrayRef spaces = windowSpaces(cid, 7, ids);
        CFRelease(ids);
        // A destroyed or unqueryable window is uncertain, not closed.
        state = CFSTR("unknown");
        if (spaces) {
            state = CFArrayGetCount(spaces) == 0 ? CFSTR("tab") : CFSTR("other");
            CFRelease(spaces);
        }
    }
    int64_t pid = owner;
    CFNumberRef key = CFNumberCreate(NULL, kCFNumberSInt64Type, &pid);
    CFMutableDictionaryRef states = (CFMutableDictionaryRef)CFDictionaryGetValue(result, key);
    if (!states) {
        states = dictionary();
        CFDictionarySetValue(result, key, states);
        CFRelease(states);
    }
    put(states, wid, state);
    CFRelease(key);
}

// From listCid: false if it couldn't list.
static bool snapshotListed(CFMutableDictionaryRef result) {
    int count = 0;
    if (windowCount(listCid, 0, &count) != kCGErrorSuccess || count <= 0) return false;
    count += 64; // windows made between the two calls
    uint32_t *wids = malloc(sizeof(uint32_t) * (size_t)count);
    if (!wids) return false;
    int got = 0;
    if (windowList(listCid, 0, count, wids, &got) != kCGErrorSuccess || got <= 0) {
        free(wids);
        return false;
    }
    CFMutableArrayRef list = CFArrayCreateMutable(NULL, got, &kCFTypeArrayCallBacks);
    for (int i = 0; i < got; i++) {
        CFNumberRef n = CFNumberCreate(NULL, kCFNumberSInt32Type, &wids[i]);
        CFArrayAppendValue(list, n);
        CFRelease(n);
    }
    free(wids);
    CFTypeRef query = queryWindows(listCid, list, 0);
    CFRelease(list);
    CFTypeRef iterator = query ? queryResultWindows(query) : NULL;
    if (!iterator) {
        if (query) CFRelease(query);
        return false;
    }
    while (iteratorAdvance(iterator)) {
        int owner = iteratorPID(iterator);
        // WindowServer's own windows (CGWindowList gives its process).
        if (owner <= 0) continue;
        classify(result, owner, iteratorWindowID(iterator), iteratorLevel(iterator),
            (iteratorAttributes(iterator) & LISTED_ON_SCREEN) != 0);
    }
    CFRelease(iterator);
    CFRelease(query);
    return true;
}

// One snapshot for all apps. It runs on a worker; the main thread only
// consumes the completed dictionary. Off-screen Space lookups happen once.
static CFMutableDictionaryRef snapshot(void) {
    if (!windowSpaces || !mainConnection) return NULL;
    CFMutableDictionaryRef result = dictionary();
    if (listCid && snapshotListed(result)) return result;
    CFArrayRef list = CGWindowListCopyWindowInfo(kCGWindowListOptionAll, kCGNullWindowID);
    if (!list) {
        CFRelease(result);
        return NULL;
    }
    for (CFIndex i = 0; i < CFArrayGetCount(list); i++) {
        CFDictionaryRef row = CFArrayGetValueAtIndex(list, i);
        int owner = 0, layer = -1;
        uint32_t wid = 0;
        CFNumberRef n = CFDictionaryGetValue(row, kCGWindowOwnerPID);
        if (n) CFNumberGetValue(n, kCFNumberIntType, &owner);
        if (owner <= 0) continue;
        n = CFDictionaryGetValue(row, kCGWindowLayer);
        if (n) CFNumberGetValue(n, kCFNumberIntType, &layer);
        n = CFDictionaryGetValue(row, kCGWindowNumber);
        if (n) CFNumberGetValue(n, kCFNumberSInt32Type, &wid);
        CFBooleanRef on = CFDictionaryGetValue(row, kCGWindowIsOnscreen);
        classify(result, owner, wid, layer, on && CFBooleanGetValue(on));
    }
    CFRelease(list);
    return result;
}

static void readSnapshot(void *context) {
    TabQuery *q = context;
    if (!atomic_load(&cancelling) && !atomic_load(&q->cancelled)) q->result = snapshot();
    finishQuery(q);
}

static int l_tabSnapshot(lua_State *L) {
    if (!snapshotQueue) snapshotQueue = dispatch_queue_create("hyprspoon.tabs.snapshot", DISPATCH_QUEUE_SERIAL);
    TabQuery *q = newQuery(L, 0, 1, snapshotQueue);
    if (q->queue) dispatch_async_f(q->queue, q, readSnapshot);
    else finishQuery(q);
    return 0;
}

// Compatibility for older callers; discovery uses the shared async query.
static int l_tabState(lua_State *L) {
    int64_t pid = luaL_checkinteger(L, 1);
    CFMutableDictionaryRef all = snapshot();
    if (!all) { lua_pushnil(L); return 1; }
    CFNumberRef key = CFNumberCreate(NULL, kCFNumberSInt64Type, &pid);
    pushDictionary(L, CFDictionaryGetValue(all, key));
    CFRelease(key);
    CFRelease(all);
    return 1;
}

// Native window tab bars are direct window children. Document tab strips
// and nested NSTabViews must not trigger remote-token repair scans.
static AXUIElementRef tabGroup(AXUIElementRef win) {
    if (!equalsAttribute(win, kAXSubroleAttribute, kAXStandardWindowSubrole)) return NULL;
    CFArrayRef children = attribute(win, kAXChildrenAttribute);
    if (!children || CFGetTypeID(children) != CFArrayGetTypeID()) {
        if (children) CFRelease(children);
        return NULL;
    }
    AXUIElementRef group = NULL;
    double end = CFAbsoluteTimeGetCurrent() + 0.1;
    for (CFIndex i = 0; i < CFArrayGetCount(children) && !group && CFAbsoluteTimeGetCurrent() < end; i++) {
        AXUIElementRef child = (AXUIElementRef)CFArrayGetValueAtIndex(children, i);
        if (!equalsAttribute(child, kAXRoleAttribute, CFSTR("AXTabGroup"))) continue;
        CFArrayRef buttons = attribute(child, CFSTR("AXTabs"));
        bool native = buttons && CFGetTypeID(buttons) == CFArrayGetTypeID() && CFArrayGetCount(buttons) > 0;
        for (CFIndex j = 0; native && j < CFArrayGetCount(buttons); j++) {
            AXUIElementRef button = (AXUIElementRef)CFArrayGetValueAtIndex(buttons, j);
            native = CFAbsoluteTimeGetCurrent() < end && equalsAttribute(button, kAXSubroleAttribute, CFSTR("AXTabButton"));
        }
        if (native) group = CFRetain(child);
        if (buttons) CFRelease(buttons);
    }
    CFRelease(children);
    return group;
}

static AXUIElementRef groupFor(pid_t pid, uint32_t wid) {
    AXUIElementRef app = AXUIElementCreateApplication(pid);
    AXUIElementSetMessagingTimeout(app, 0.1);
    CFArrayRef windows = arrayAttribute(app, kAXWindowsAttribute);
    AXUIElementRef group = NULL;
    if (windows) {
        double end = CFAbsoluteTimeGetCurrent() + 0.1;
        for (CFIndex i = 0; i < CFArrayGetCount(windows) && !group && CFAbsoluteTimeGetCurrent() < end; i++) {
            AXUIElementRef win = (AXUIElementRef)CFArrayGetValueAtIndex(windows, i);
            AXUIElementSetMessagingTimeout(win, 0.05);
            CGWindowID id = 0;
            if (_AXUIElementGetWindow(win, &id) == kAXErrorSuccess && id == wid) group = tabGroup(win);
        }
        CFRelease(windows);
    }
    CFRelease(app);
    return group;
}

bool tabsSelect(pid_t pid, uint32_t shown, CFStringRef title) {
    AXUIElementRef group = groupFor(pid, shown);
    CFArrayRef tabs = group ? arrayAttribute(group, CFSTR("AXTabs")) : NULL;
    bool ok = false;
    if (tabs) {
        CFIndex count = CFArrayGetCount(tabs), match = -1;
        int matches = 0;
        CFIndex checked = 0;
        double end = CFAbsoluteTimeGetCurrent() + 0.1;
        for (CFIndex i = 0; i < count && CFAbsoluteTimeGetCurrent() < end; i++) {
            checked++;
            AXUIElementRef button = (AXUIElementRef)CFArrayGetValueAtIndex(tabs, i);
            if (title && CFStringGetLength(title) && equalsAttribute(button, kAXTitleAttribute, title)) {
                match = i;
                matches++;
            }
        }
        // Member order is not AX tab-bar order; duplicate titles must fail safely.
        if (matches != 1 || checked != count) match = -1;
        if (match >= 0) ok = AXUIElementPerformAction((AXUIElementRef)CFArrayGetValueAtIndex(tabs, match),
            kAXPressAction) == kAXErrorSuccess;
        CFRelease(tabs);
    }
    if (group) CFRelease(group);
    return ok;
}

static int l_tabShow(lua_State *L) {
    pid_t pid = (pid_t)luaL_checkinteger(L, 1);
    uint32_t wid = (uint32_t)luaL_checkinteger(L, 2);
    uint32_t shown = (uint32_t)luaL_checkinteger(L, 3);
    CFStringRef title = CFStringCreateWithCString(NULL, luaL_optstring(L, 4, ""), kCFStringEncodingUTF8);
    // Only tabShow (a known background member) can request remote lookup.
    // Ordinary closed-window/other-Space frame misses never scan tokens.
    os_unfair_lock_lock(&queriesLock);
    for (TabQuery *old = queries; old; old = old->next)
        if (old->pid == pid && old->raise) atomic_store(&old->cancelled, true);
    os_unfair_lock_unlock(&queriesLock);
    TabQuery *q = newQuery(L, pid, 0, NULL);
    q->wanted = dictionary();
    put(q->wanted, wid, kCFBooleanTrue);
    q->raise = wid;
    q->shown = shown;
    q->title = title;
    if (q->queue) dispatch_async_f(q->queue, q, scanWindows);
    else finishQuery(q);
    return 0;
}

static int l_tabButtons(lua_State *L) {
    pid_t pid = (pid_t)luaL_checkinteger(L, 1);
    uint32_t wid = (uint32_t)luaL_checkinteger(L, 2);
    int delta = (int)luaL_optinteger(L, 3, 0);
    AXUIElementRef group = groupFor(pid, wid);
    CFArrayRef tabs = group ? arrayAttribute(group, CFSTR("AXTabs")) : NULL;
    lua_newtable(L);
    if (tabs) {
        CFIndex count = CFArrayGetCount(tabs), selected = -1, checked = 0;
        double end = CFAbsoluteTimeGetCurrent() + 0.1;
        for (CFIndex i = 0; i < count && CFAbsoluteTimeGetCurrent() < end; i++) {
            checked++;
            AXUIElementRef button = (AXUIElementRef)CFArrayGetValueAtIndex(tabs, i);
            CFTypeRef title = attribute(button, kAXTitleAttribute);
            pushString(L, title);
            lua_rawseti(L, -2, i + 1);
            if (title) CFRelease(title);
            CFTypeRef value = attribute(button, kAXValueAttribute);
            int v = 0;
            if (value && CFGetTypeID(value) == CFNumberGetTypeID()) CFNumberGetValue(value, kCFNumberIntType, &v);
            if (value == kCFBooleanTrue || v == 1) selected = i;
            if (value) CFRelease(value);
        }
        if (checked != count) { lua_pop(L, 1); lua_newtable(L); }
        if (delta && checked == count && count && selected >= 0) {
            CFIndex next = (selected + (delta > 0 ? 1 : count - 1)) % count;
            AXUIElementPerformAction((AXUIElementRef)CFArrayGetValueAtIndex(tabs, next), kAXPressAction);
        }
        CFRelease(tabs);
    }
    if (group) CFRelease(group);
    return 1;
}

void tabsRegister(lua_State *L) {
    atomic_store(&cancelling, false);
    slOpen();
    mainConnection = dlsym(RTLD_DEFAULT, "SLSMainConnectionID");
    windowSpaces = dlsym(RTLD_DEFAULT, "SLSCopySpacesForWindows");
    remoteElement = dlsym(RTLD_DEFAULT, "_AXUIElementCreateWithRemoteToken");
    openListConnection();
    lua_pushcfunction(L, l_tabShow); lua_setfield(L, -2, "tabShow");
    lua_pushcfunction(L, l_tabSnapshot); lua_setfield(L, -2, "tabSnapshot");
    lua_pushcfunction(L, l_tabState); lua_setfield(L, -2, "tabState");
    lua_pushcfunction(L, l_tabWindows); lua_setfield(L, -2, "tabWindows");
    lua_pushcfunction(L, l_tabButtons); lua_setfield(L, -2, "tabButtons");
}
