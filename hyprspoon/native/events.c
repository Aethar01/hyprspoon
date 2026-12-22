// hyprspoon/native/events.c: Window moves and resizes, as WindowServer reports them.
//
// Loaded by hyprspoon/init.lua as hyprspoon.native.events (build: make -C hyprspoon/native).
//
// Lua functions: start(onMoved), watch(ids), filter(on), mute(idOrNil),
// created(fn), stop(). filter limits delivery to watch(ids) while border masking adds
// occluders on the shared connection. Without this module, init.lua uses
// hs.window.filter move notifications, which arrive later.
//
// hs.window.filter hears of moves through accessibility notifications and
// holds each back half a second. WindowServer reports them as they happen;
// this hands them to Lua once per run loop pass, each window once however
// many moves it made in between.
//
// While a mouse button is down, though, Lua hears at most every 100ms, and
// once more when it comes up. A window being resized reports every frame,
// and WindowServer's notifications arrive on Hammerspoon's main thread,
// where Lua runs: busy with Lua on every frame, the main thread falls
// behind taking them, and the resize hitches the whole screen.

#include <dispatch/dispatch.h>
#include <pthread.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

#include "luacall.h"
#include "skylight.h"

static double monotonicNow(void) {
    return (double)clock_gettime_nsec_np(CLOCK_UPTIME_RAW) * 1e-9;
}

#define SL_FUNCS(X)                                                       \
    X(int, SLSMainConnectionID, (void))                                   \
    X(CGError, SLSRegisterNotifyProc, (void *, uint32_t, void *))         \
    X(CGError, SLSRemoveNotifyProc, (void *, uint32_t, void *))           \
    X(CGError, SLSRequestNotificationsForWindows, (int, uint32_t *, int)) \
    X(CGError, SLSRegisterConnectionNotifyProc, (int, void *, uint32_t, void *)) \
    X(CGError, SLSRemoveConnectionNotifyProc, (int, void *, uint32_t, void *))

SL_FUNCS(SL_DECLARE)

static const char *loadSymbols(void) {
    slOpen();
    SL_FUNCS(SL_LOAD)
    return NULL;
}

static int cid = 0;
static LuaCallback onMoved = LUA_CALLBACK_NONE;

// Windows moved since the last delivery.
#define MAX_PENDING 256
static uint32_t pending[MAX_PENDING];
static bool visibility[MAX_PENDING];
static int pendingCount = 0;

// Both fire on the main queue to deliver what's pending (`later` once the
// held-button wait is over); cancelled when Lua closes, so nothing runs in
// this library after it's unloaded.
static dispatch_source_t delivery = NULL;
static dispatch_source_t later = NULL;
static bool laterArmed = false;

#define HELD_INTERVAL 0.1
static double lastDelivered = 0;

static bool buttonHeld(void) {
    return CGEventSourceButtonState(kCGEventSourceStateCombinedSessionState, kCGMouseButtonLeft)
        || CGEventSourceButtonState(kCGEventSourceStateCombinedSessionState, kCGMouseButtonRight);
}

static void deliver(void *unused) {
    (void)unused;
    if (pendingCount == 0) return;
    double now = monotonicNow();
    double wait = lastDelivered + HELD_INTERVAL - now;
    if (wait > 0 && buttonHeld()) {
        if (!laterArmed) {
            if (wait > HELD_INTERVAL) wait = HELD_INTERVAL;
            dispatch_source_set_timer(later, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(wait * NSEC_PER_SEC)),
                DISPATCH_TIME_FOREVER, NSEC_PER_SEC / 1000);
            dispatch_resume(later);
            laterArmed = true;
        }
        return;
    }
    lastDelivered = now;
    uint32_t moved[MAX_PENDING];
    bool changed[MAX_PENDING];
    int count = pendingCount;
    memcpy(moved, pending, sizeof(uint32_t) * count);
    memcpy(changed, visibility, sizeof(bool) * count);
    pendingCount = 0;
    for (int i = 0; i < count; i++) {
        if (!luaCallbackPush(&onMoved)) break;
        lua_pushinteger(onMoved.L, moved[i]);
        lua_pushboolean(onMoved.L, changed[i]);
        luaCallbackCall(&onMoved, 2);
    }
}

static void deliverLater(void *unused) {
    (void)unused;
    dispatch_suspend(later);
    laterArmed = false;
    deliver(NULL);
}

// A window whose moves aren't reported for now (one being dragged: its
// every frame would otherwise reach Lua). Main thread.
static uint32_t muted = 0;

// The windows Lua asked about (main thread). WindowServer may report more:
// with experimental.borderMask, hyprspoon.native.border asks about every
// window on screen, on the same connection.
#define MAX_WATCHED 512
static uint32_t watched[MAX_WATCHED];
static int watchedCount = 0;
static bool filtering = false;

static int compareWids(const void *a, const void *b) {
    uint32_t x = *(const uint32_t *)a, y = *(const uint32_t *)b;
    return x < y ? -1 : x > y;
}

static void note(uint32_t wid, bool changed) {
    if (wid == muted) return;
    bool listed = false;
    for (int i = 0; i < pendingCount; i++) {
        if (pending[i] == wid) {
            visibility[i] |= changed;
            listed = true;
            break;
        }
    }
    if (!listed && pendingCount < MAX_PENDING) {
        pending[pendingCount] = wid;
        visibility[pendingCount++] = changed;
    }
    if (delivery) dispatch_source_merge_data(delivery, 1);
}

static void onWindowEvent(uint32_t event, void *data, size_t length, void *context) {
    (void)context;
    if (!data || length < sizeof(uint32_t)) return;
    uint32_t wid;
    memcpy(&wid, data, sizeof(uint32_t));
    // WindowServer calls from the main thread; anything else waits for it.
    if (pthread_main_np()) {
        // Only masking adds windows Lua didn't ask about. Keep this out of
        // note(): unmuting must still deliver the dragged window's last move.
        if (filtering && !bsearch(&wid, watched, watchedCount, sizeof(uint32_t), compareWids)) return;
        note(wid, event == SL_EVENT_WINDOW_HIDE || event == SL_EVENT_WINDOW_UNHIDE
            || event == SL_EVENT_WINDOW_REORDER);
    }
}

// Merging native tabs orders absorbed windows out without an AX destroy.
// Observe visibility separately so it cannot be mistaken for a user resize.
static const uint32_t events[] = { SL_EVENT_WINDOW_MOVE, SL_EVENT_WINDOW_RESIZE,
    SL_EVENT_WINDOW_HIDE, SL_EVENT_WINDOW_UNHIDE, SL_EVENT_WINDOW_REORDER };
#define EVENT_COUNT (sizeof(events) / sizeof(events[0]))

static bool registered[EVENT_COUNT];

static void registerEvents(bool on) {
    for (size_t i = 0; i < EVENT_COUNT; i++) {
        if (on && !registered[i]) {
            registered[i] = SLSRegisterNotifyProc((void *)onWindowEvent, events[i], NULL) == kCGErrorSuccess;
        } else if (!on && registered[i]) {
            SLSRemoveNotifyProc((void *)onWindowEvent, events[i], NULL);
            registered[i] = false;
        }
    }
}

// New windows, anywhere (SL_EVENT_WINDOW_CREATE): handed to Lua a run loop
// pass later, so a window the window filter has just taken in can be placed
// at once instead of behind the coalescing delay. The filter reports most
// new windows as allowed, which a Space switch also does, so it can't tell.
#define MAX_CREATED 256
static LuaCallback onCreated = LUA_CALLBACK_NONE;
static uint32_t created[MAX_CREATED];
static int createdCount = 0;
static dispatch_source_t createdDelivery = NULL;
static bool createRegistered = false;

static void deliverCreated(void *unused) {
    (void)unused;
    uint32_t list[MAX_CREATED];
    int count = createdCount;
    memcpy(list, created, sizeof(uint32_t) * count);
    createdCount = 0;
    for (int i = 0; i < count; i++) {
        if (!luaCallbackPush(&onCreated)) break;
        lua_pushinteger(onCreated.L, list[i]);
        luaCallbackCall(&onCreated, 1);
    }
}

// Carries { uint64_t space; uint32_t window; } (see skylight.h).
static void onWindowCreated(uint32_t event, void *data, size_t length, void *context, int connection) {
    (void)event;
    (void)context;
    (void)connection;
    if (!data || length < 12 || !pthread_main_np()) return;
    uint32_t wid;
    memcpy(&wid, (char *)data + 8, sizeof(uint32_t));
    if (createdCount < MAX_CREATED) created[createdCount++] = wid;
    if (createdDelivery) dispatch_source_merge_data(createdDelivery, 1);
}

// Only what was registered may be removed: SkyLight aborts otherwise.
static void registerCreated(bool on) {
    if (on == createRegistered) return;
    if (on) {
        createRegistered = SLSRegisterConnectionNotifyProc(cid, (void *)onWindowCreated,
            SL_EVENT_WINDOW_CREATE, NULL) == kCGErrorSuccess;
    } else {
        SLSRemoveConnectionNotifyProc(cid, (void *)onWindowCreated, SL_EVENT_WINDOW_CREATE, NULL);
        createRegistered = false;
    }
}

static void stopCreated(void) {
    registerCreated(false);
    if (createdDelivery) {
        dispatch_source_cancel(createdDelivery);
        dispatch_release(createdDelivery);
        createdDelivery = NULL;
    }
    luaCallbackClear(&onCreated);
    createdCount = 0;
}

static void stop(void) {
    stopCreated();
    registerEvents(false);
    if (delivery) {
        dispatch_source_cancel(delivery);
        dispatch_release(delivery);
        delivery = NULL;
    }
    if (later) {
        // Cancel before resuming so the timer cannot fire before release;
        // a suspended source cannot be released.
        dispatch_source_cancel(later);
        if (!laterArmed) dispatch_resume(later);
        dispatch_release(later);
        later = NULL;
        laterArmed = false;
    }
    luaCallbackClear(&onMoved);
    pendingCount = 0;
    watchedCount = 0;
    muted = 0;
    filtering = false;
}

// ---------------------------------------------------------------------------
// Lua API
// ---------------------------------------------------------------------------

// start(onMoved): calls onMoved(windowId, visibilityChanged) for watched windows.
static int l_start(lua_State *L) {
    luaL_checktype(L, 1, LUA_TFUNCTION);
    stop();
    luaCallbackSet(&onMoved, L, 1);
    delivery = dispatch_source_create(DISPATCH_SOURCE_TYPE_DATA_OR, 0, 0, dispatch_get_main_queue());
    dispatch_source_set_event_handler_f(delivery, deliver);
    dispatch_resume(delivery);
    later = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
    dispatch_source_set_event_handler_f(later, deliverLater);
    laterArmed = false; // made suspended
    lastDelivered = 0;
    registerEvents(true);
    return 0;
}

// watch({wid, ...}): the windows to hear about (see skylight.h).
static int l_watch(lua_State *L) {
    luaL_checktype(L, 1, LUA_TTABLE);
    watchedCount = luaWindowIds(L, 1, watched, MAX_WATCHED);
    if (filtering) qsort(watched, watchedCount, sizeof(uint32_t), compareWids);
    SLSRequestNotificationsForWindows(cid, watched, watchedCount);
    return 0;
}

// filter(on): border.lua enables this only while border.m adds windows
// for masking. All state and notifications stay on the main thread.
static int l_filter(lua_State *L) {
    filtering = lua_toboolean(L, 1);
    if (filtering) qsort(watched, watchedCount, sizeof(uint32_t), compareWids);
    return 0;
}

// mute(wid or nil): stops reporting that window's moves, until the next
// mute; then reports it once, as it is by then.
static int l_mute(lua_State *L) {
    uint32_t wid = (uint32_t)luaL_optinteger(L, 1, 0);
    uint32_t was = muted;
    muted = wid;
    if (was && was != wid) note(was, false);
    return 0;
}

// created(fn or nil): calls fn(windowId) for each window created anywhere
// (menus and tooltips too), until stop() or created(nil).
static int l_created(lua_State *L) {
    stopCreated();
    if (lua_type(L, 1) != LUA_TFUNCTION) return 0;
    luaCallbackSet(&onCreated, L, 1);
    createdDelivery = dispatch_source_create(DISPATCH_SOURCE_TYPE_DATA_OR, 0, 0, dispatch_get_main_queue());
    dispatch_source_set_event_handler_f(createdDelivery, deliverCreated);
    dispatch_resume(createdDelivery);
    registerCreated(true);
    return 0;
}

static int l_stop(lua_State *L) {
    (void)L;
    stop();
    return 0;
}

// Collected with the Lua state (reload, quit), before Lua unloads the
// library: nothing may call into it afterwards.
static int l_gc(lua_State *L) {
    (void)L;
    stop();
    return 0;
}

int luaopen_hyprspoon_native_events(lua_State *L) {
    luaKeepLoaded((const void *)luaopen_hyprspoon_native_events);
    const char *missing = loadSymbols();
    if (missing) return luaL_error(L, "hyprspoon.native.events: SkyLight has no %s", missing);
    cid = SLSMainConnectionID();
    watchedCount = 0;

    static const luaL_Reg funcs[] = {
        { "start", l_start },
        { "watch", l_watch },
        { "filter", l_filter },
        { "mute", l_mute },
        { "created", l_created },
        { "stop", l_stop },
        { NULL, NULL },
    };
    luaL_newlib(L, funcs);

    lua_newuserdata(L, 1);
    lua_newtable(L);
    lua_pushcfunction(L, l_gc);
    lua_setfield(L, -2, "__gc");
    lua_setmetatable(L, -2);
    lua_setfield(L, -2, "_sentinel");
    return 1;
}
