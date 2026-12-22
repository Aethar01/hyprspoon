// hyprspoon/native/frames.c: Moving and resizing other apps' windows off the main
// thread.
//
// Loaded through Util.setFrame, Util.focusWindow and hyprspoon/mouse.lua as
// hyprspoon.native.frames (build: make -C hyprspoon/native). spaces.lua also
// uses it to confirm which saved windows still exist.
//
// Lua functions: set(pid, wid, x, y, w, h, duration[, fx, fy, fw, fh]),
// stats(reset), liveIDs(),
// tabSnapshot(callback), tabWindows(pid, wanted, callback),
// tabButtons(pid, wid, delta), tabShow(...)
// (tabs.c), focus(pid, wid, raise) (focus.c), dragBegin(options) and dragEnd(x, y)
// (drag.c). liveIDs() returns a set {[windowID] = true} across all Spaces
// and hidden apps, or nil if the query fails. It uses no accessibility calls.
// Without this module, frame changes, focus and drags run through Lua and
// Hammerspoon. Workspace sync keeps uncertain IDs rather than treating
// off-screen windows as closed; an old module without liveIDs does too.
//
// Moving another app's window is a set of accessibility calls that wait for
// that app to answer, so a busy or hung app stalls whoever asks, and
// Hammerspoon asks from its main thread, where Lua, hotkeys and every event
// tap run. Here each app gets a serial queue of its own: a slow app only
// holds up its own windows. Animations step on that queue too, eased like
// hs.window's (quadOut) and paced by the clock rather than Lua timers.
//
// Requests for a window coalesce: one still waiting is replaced by the next,
// and an animation still running stops for it, so an app that can't keep up
// skips to the latest frame instead of falling behind. An app's windows
// animate together, a step of each per frame: one at a time, a retile
// moved a terminal's other windows first and the focused one last.

#include <dispatch/dispatch.h>
#include <errno.h>
#include <math.h>
#include <os/lock.h>
#include <signal.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

#include "frames.h"
#include "luacall.h"
#include "skylight.h"

extern AXError _AXUIElementGetWindow(AXUIElementRef, CGWindowID *);
static int (*slMainConnection)(void) = NULL;
static CGError (*slGetWindowBounds)(int, uint32_t, CGRect *) = NULL;
static CFTypeRef (*slWindowQueryWindows)(int, CFArrayRef, int) = NULL;
static CFTypeRef (*slWindowQueryResultCopyWindows)(CFTypeRef) = NULL;
static bool (*slWindowIteratorAdvance)(CFTypeRef) = NULL;
static void (*slWindowIteratorGetConstraints)(CFTypeRef, CGSize *, CGSize *, CGSize *) = NULL;

static double now(void) {
    return (double)clock_gettime_nsec_np(CLOCK_UPTIME_RAW) * 1e-9;
}

static bool rectFinite(CGRect r) {
    return isfinite(r.origin.x) && isfinite(r.origin.y) && isfinite(r.size.width) && isfinite(r.size.height);
}

// ---------------------------------------------------------------------------
// Requests
// ---------------------------------------------------------------------------

// The latest request for a window, shared between the main thread (which
// makes them) and the app's queue (which carries them out).
typedef struct {
    uint32_t wid;
    pid_t pid;
    CGRect target;
    double duration;
    uint64_t generation; // bumped by each request
    bool pending;        // not yet taken up by the app's loop
    bool animating;      // actively easing in appLoop
    bool sole;           // see framesSet
    CGRect given;        // the frame last applied
    bool haveGiven;
    CGRect from;         // where an animation starts, if not where it is
    bool haveFrom;
} Request;

#define MAX_REQUESTS 512
static Request requests[MAX_REQUESTS];
static int requestCount = 0;
static int evictCursor = 0;
static os_unfair_lock requestsLock = OS_UNFAIR_LOCK_INIT;

// Set while Lua closes: runs return at once so the queues drain.
static atomic_bool stopping = false;

// With requestsLock held: drops an idle, non-sole request slot so requestCount
// stays proportional to active moves/animations instead of saturating at 512.
static void maybeRemoveRequestLocked(Request *r) {
    if (!r || r->pending || r->animating || r->sole) return;
    int idx = (int)(r - requests);
    if (idx < 0 || idx >= requestCount) return;
    requests[idx] = requests[--requestCount];
    if (requestCount > 0) evictCursor %= requestCount;
    else evictCursor = 0;
}

// With requestsLock held.
static Request *requestFor(uint32_t wid, bool create) {
    for (int i = 0; i < requestCount; i++) {
        if (requests[i].wid == wid) return &requests[i];
    }
    if (!create) return NULL;
    if (requestCount < MAX_REQUESTS) {
        Request *r = &requests[requestCount++];
        memset(r, 0, sizeof(*r));
        r->wid = wid;
        return r;
    }
    // Full: take over an idle slot round-robin, avoiding active animations and drags.
    for (int pass = 0; pass < 2; pass++) {
        for (int n = 0; n < requestCount; n++) {
            int i = (evictCursor + n) % requestCount;
            if (requests[i].pending || requests[i].animating) continue;
            if (pass == 0 && requests[i].sole) continue;
            evictCursor = (i + 1) % requestCount;
            memset(&requests[i], 0, sizeof(requests[i]));
            requests[i].wid = wid;
            return &requests[i];
        }
    }
    return NULL;
}

void framesClearSole(uint32_t wid) {
    if (!wid) return;
    os_unfair_lock_lock(&requestsLock);
    Request *r = requestFor(wid, false);
    if (r) {
        r->sole = false;
        maybeRemoveRequestLocked(r);
    }
    os_unfair_lock_unlock(&requestsLock);
}

static uint64_t generationOf(uint32_t wid) {
    os_unfair_lock_lock(&requestsLock);
    Request *r = requestFor(wid, false);
    uint64_t g = r ? r->generation : 0;
    os_unfair_lock_unlock(&requestsLock);
    return g;
}

// ---------------------------------------------------------------------------
// Apps
// ---------------------------------------------------------------------------

typedef struct {
    pid_t pid;
    dispatch_queue_t queue;
    // Used on the queue only.
    AXUIElementRef element;
    CFMutableDictionaryRef windows; // window id (CFNumber) -> AXUIElementRef
    // Under requestsLock: the window to raise (only the latest raise asked
    // for runs, see framesRaise), and whether the app's loop is on its queue.
    uint32_t raise;
    bool raiseQueued;
    uint32_t tabShown;
    CFStringRef tabTitle;
    bool running;
    // Under requestsLock: animation frames stepped, how many started late
    // (the app answered slower than the frame rate), and the time spent
    // in accessibility calls per frame (see stats()).
    uint64_t steps, late;
    double stepTotal, stepWorst;
} App;

#define MAX_APPS 256
static App *apps[MAX_APPS]; // guarded by appsLock (always acquired before requestsLock)
static int appCount = 0;
static os_unfair_lock appsLock = OS_UNFAIR_LOCK_INIT;
static dispatch_queue_t reapQueue = NULL;

static void releaseApp(void *context) {
    App *app = context;
    if (app->windows) CFRelease(app->windows);
    if (app->element) CFRelease(app->element);
    if (app->tabTitle) CFRelease(app->tabTitle);
    app->windows = NULL;
    app->element = NULL;
}

static void drained(void *context) { (void)context; }

static void drop(App *app) {
    tabsCancelApp(app->pid);
    // A running scan can enqueue one final chunk behind this first barrier
    // while cancellation arrives. The second barrier drains that chunk too.
    dispatch_sync_f(app->queue, NULL, drained);
    dispatch_sync_f(app->queue, app, releaseApp);
    dispatch_release(app->queue);
    free(app);
}

static void dropAsync(void *context) {
    drop((App *)context);
}

// Reaps dead Apps asynchronously so callers (including the drag event tap)
// never block on dispatch_sync_f.
static void reapDead(App **dead, int count) {
    for (int i = 0; i < count; i++) {
        if (reapQueue) dispatch_async_f(reapQueue, dead[i], dropAsync);
        else drop(dead[i]);
    }
}

// With appsLock held. Reaps any exited Apps into `dead` (caller drops them
// after releasing appsLock) so dead queues and AX refs don't accumulate.
static App *appForLocked(pid_t pid, bool create, App **dead, int *deadCount) {
    if (deadCount) *deadCount = 0;
    // Hammerspoon's own windows (the Console) never: accessibility calls to
    // our own process run AppKit in place, and AppKit off the main thread
    // crashes. Lua moves them through hs.window instead.
    if (pid <= 0 || pid == getpid() || atomic_load(&stopping)) return NULL;
    for (int i = 0; i < appCount; i++) {
        if (apps[i]->pid == pid) return apps[i];
    }
    if (!create) return NULL;
    if (dead && deadCount) {
        for (int i = 0; i < appCount; ) {
            if (kill(apps[i]->pid, 0) != 0 && errno == ESRCH) {
                dead[(*deadCount)++] = apps[i];
                apps[i] = apps[--appCount];
            } else {
                i++;
            }
        }
    }
    if (appCount >= MAX_APPS) return NULL;
    App *app = calloc(1, sizeof(App));
    if (!app) return NULL;
    app->pid = pid;
    char label[64];
    snprintf(label, sizeof(label), "hyprspoon.frames.%d", pid);
    app->queue = dispatch_queue_create(label, DISPATCH_QUEUE_SERIAL);
    apps[appCount++] = app;
    return app;
}

dispatch_queue_t framesWorker(pid_t pid) {
    App *dead[MAX_APPS];
    int deadCount = 0;
    os_unfair_lock_lock(&appsLock);
    App *app = appForLocked(pid, true, dead, &deadCount);
    dispatch_queue_t q = app ? app->queue : NULL;
    os_unfair_lock_unlock(&appsLock);
    if (deadCount) reapDead(dead, deadCount);
    return q;
}

// ---------------------------------------------------------------------------
// Accessibility, on the app's queue
// ---------------------------------------------------------------------------

// The window's element, from the app's window list (read again when the
// window isn't in what was read last). Keyed directly by (uintptr_t)wid to
// avoid per-lookup CFNumber allocations.
static AXUIElementRef windowElement(App *app, uint32_t wid) {
    if (!wid) return NULL;
    if (!app->element) {
        app->element = AXUIElementCreateApplication(app->pid);
        AXUIElementSetMessagingTimeout(app->element, 1.0);
        app->windows = CFDictionaryCreateMutable(NULL, 0, NULL, &kCFTypeDictionaryValueCallBacks);
    }
    const void *key = (const void *)(uintptr_t)wid;
    AXUIElementRef win = (AXUIElementRef)CFDictionaryGetValue(app->windows, key);
    if (!win) {
        CFArrayRef list = NULL;
        if (AXUIElementCopyAttributeValue(app->element, kAXWindowsAttribute, (CFTypeRef *)&list)
                == kAXErrorSuccess && list) {
            CFDictionaryRemoveAllValues(app->windows);
            for (CFIndex i = 0; i < CFArrayGetCount(list); i++) {
                AXUIElementRef w = (AXUIElementRef)CFArrayGetValueAtIndex(list, i);
                CGWindowID id = 0;
                if (_AXUIElementGetWindow(w, &id) == kAXErrorSuccess && id) {
                    AXUIElementSetMessagingTimeout(w, 1.0);
                    tabsRemember(app->pid, id, w);
                    CFDictionarySetValue(app->windows, (const void *)(uintptr_t)id, w);
                }
            }
            CFRelease(list);
            win = (AXUIElementRef)CFDictionaryGetValue(app->windows, key);
        }
    }
    return win;
}

static void forgetWindow(App *app, uint32_t wid) {
    if (!wid || !app->windows) return;
    CFDictionaryRemoveValue(app->windows, (const void *)(uintptr_t)wid);
}

static bool readFrame(AXUIElementRef win, CGRect *out) {
    CFTypeRef pos = NULL, size = NULL;
    bool ok = AXUIElementCopyAttributeValue(win, kAXPositionAttribute, &pos) == kAXErrorSuccess
        && AXUIElementCopyAttributeValue(win, kAXSizeAttribute, &size) == kAXErrorSuccess
        && AXValueGetValue(pos, kAXValueTypeCGPoint, &out->origin)
        && AXValueGetValue(size, kAXValueTypeCGSize, &out->size);
    if (pos) CFRelease(pos);
    if (size) CFRelease(size);
    return ok;
}

static AXError setPosition(AXUIElementRef win, CGPoint p) {
    AXValueRef v = AXValueCreate(kAXValueTypeCGPoint, &p);
    AXError err = AXUIElementSetAttributeValue(win, kAXPositionAttribute, v);
    CFRelease(v);
    return err;
}

static AXError setSize(AXUIElementRef win, CGSize s) {
    AXValueRef v = AXValueCreate(kAXValueTypeCGSize, &s);
    AXError err = AXUIElementSetAttributeValue(win, kAXSizeAttribute, v);
    CFRelease(v);
    return err;
}

static bool near(CGFloat a, CGFloat b) {
    return fabs(a - b) <= 1;
}

// Size, position, size (the second size for a window the first couldn't
// fully take where it was); only the one call when only one changed.
// Returns false if the cached AXUIElementRef was invalid.
static bool applyFrame(AXUIElementRef win, CGRect f, CGRect from) {
    bool moved = !near(f.origin.x, from.origin.x) || !near(f.origin.y, from.origin.y);
    bool resized = !near(f.size.width, from.size.width) || !near(f.size.height, from.size.height);
    AXError err = kAXErrorSuccess;
    if (moved && resized) {
        err = setSize(win, f.size);
        if (err != kAXErrorInvalidUIElement) err = setPosition(win, f.origin);
        if (err != kAXErrorInvalidUIElement) err = setSize(win, f.size);
    } else if (moved) {
        err = setPosition(win, f.origin);
    } else if (resized) {
        err = setSize(win, f.size);
    }
    return err != kAXErrorInvalidUIElement;
}

static bool applyFrameForce(AXUIElementRef win, CGRect f) {
    AXError err = setSize(win, f.size);
    if (err != kAXErrorInvalidUIElement) err = setPosition(win, f.origin);
    if (err != kAXErrorInvalidUIElement) err = setSize(win, f.size);
    return err != kAXErrorInvalidUIElement;
}

// A window easing towards its target, in its app's loop.
typedef struct {
    uint32_t wid;
    AXUIElementRef win; // retained: the app's window table may drop it
    CGRect from, target;
    double start, duration;
    uint64_t generation;
    bool moves, resizes;
} Animation;

// A request taken up by the app's loop.
typedef struct {
    uint32_t wid;
    CGRect target, given, from;
    double duration;
    uint64_t generation;
    bool known, haveFrom;
} Taken;

#define MAX_ANIMATIONS 64

static void setAnimating(uint32_t wid, uint64_t generation, bool on) {
    os_unfair_lock_lock(&requestsLock);
    Request *r = requestFor(wid, false);
    if (r && r->generation == generation) {
        r->animating = on;
        if (!on) maybeRemoveRequestLocked(r);
    }
    os_unfair_lock_unlock(&requestsLock);
}

static void releaseRequest(uint32_t wid, uint64_t generation) {
    os_unfair_lock_lock(&requestsLock);
    Request *r = requestFor(wid, false);
    if (r && r->generation == generation) maybeRemoveRequestLocked(r);
    os_unfair_lock_unlock(&requestsLock);
}

static void removeAnimation(Animation *anims, int *count, int i) {
    setAnimating(anims[i].wid, anims[i].generation, false);
    CFRelease(anims[i].win);
    anims[i] = anims[--*count];
}

static bool enhancedOff(App *app) {
    // With this on (VoiceOver, some automation tools), apps animate every
    // frame change themselves.
    CFTypeRef enhanced = NULL;
    bool restore = AXUIElementCopyAttributeValue(app->element, CFSTR("AXEnhancedUserInterface"), &enhanced)
            == kAXErrorSuccess && enhanced == kCFBooleanTrue;
    if (enhanced) CFRelease(enhanced);
    if (restore) AXUIElementSetAttributeValue(app->element, CFSTR("AXEnhancedUserInterface"), kCFBooleanFalse);
    return restore;
}

static void noteGiven(uint32_t wid, uint64_t generation, CGRect target) {
    os_unfair_lock_lock(&requestsLock);
    Request *r = requestFor(wid, false);
    if (r && r->generation == generation) {
        r->given = target;
        r->haveGiven = true;
        maybeRemoveRequestLocked(r);
    }
    os_unfair_lock_unlock(&requestsLock);
}

// An app's queue runs this while it has anything to do: it takes up new
// requests and raises, and steps every animation of the app's windows
// each frame, until all are done.
static void appLoop(void *context) {
    App *app = context;
    Animation anims[MAX_ANIMATIONS];
    int animCount = 0;
    Taken taken[MAX_ANIMATIONS];
    bool restore = false, checkedEnhanced = false;
    const double step = 1.0 / 60;
    double tick = now();

    for (;;) {
        int takenCount = 0;
        os_unfair_lock_lock(&requestsLock);
        bool stop = atomic_load(&stopping);
        for (int i = 0; i < requestCount && takenCount < MAX_ANIMATIONS && !stop; i++) {
            Request *r = &requests[i];
            if (!r->pending || r->pid != app->pid) continue;
            r->pending = false;
            taken[takenCount++] = (Taken){ r->wid, r->target, r->given, r->from, r->duration,
                r->generation, r->sole && r->haveGiven && r->duration <= 0, r->haveFrom };
        }
        bool raise = app->raiseQueued && !stop;
        uint32_t raiseWid = app->raise;
        app->raiseQueued = false;
        uint32_t tabShown = app->tabShown;
        CFStringRef tabTitle = app->tabTitle;
        app->tabTitle = NULL;
        app->tabShown = 0;
        if (stop || (takenCount == 0 && animCount == 0 && !raise)) {
            app->running = false;
            os_unfair_lock_unlock(&requestsLock);
            if (tabTitle) CFRelease(tabTitle);
            break;
        }
        os_unfair_lock_unlock(&requestsLock);

        if (raise) {
            AXUIElementRef win = windowElement(app, raiseWid);
            AXError result = win ? AXUIElementPerformAction(win, kAXRaiseAction) : kAXErrorFailure;
            if (win && result != kAXErrorSuccess) forgetWindow(app, raiseWid);
            if (result != kAXErrorSuccess && tabShown) tabsSelect(app->pid, tabShown, tabTitle);
        }

        if (tabTitle) CFRelease(tabTitle);

        for (int i = 0; i < takenCount; i++) {
            Taken *t = &taken[i];
            // A newer request for a window mid-animation takes over from
            // wherever the window is now.
            for (int j = 0; j < animCount; j++) {
                if (anims[j].wid == t->wid) removeAnimation(anims, &animCount, j--);
            }
            AXUIElementRef win = windowElement(app, t->wid);
            if (!win) {
                releaseRequest(t->wid, t->generation);
                continue;
            }
            if (!checkedEnhanced) {
                restore = enhancedOff(app);
                checkedEnhanced = true;
            }
            CGRect from = t->given;
            bool haveFrom = true;
            if (t->haveFrom) {
                // Starts from a frame of its own: put it there first.
                from = t->from;
                if (!applyFrameForce(win, from)) {
                    forgetWindow(app, t->wid);
                    win = windowElement(app, t->wid);
                    if (!win) {
                        releaseRequest(t->wid, t->generation);
                        continue;
                    }
                    applyFrameForce(win, from);
                }
            } else if (!t->known && !readFrame(win, &from)) {
                // Cached AXUIElementRef may be stale: refresh once before
                // giving up, and still apply the target frame rather than
                // silently dropping a park/unpark/tile request.
                forgetWindow(app, t->wid);
                win = windowElement(app, t->wid);
                if (!win) {
                    releaseRequest(t->wid, t->generation);
                    continue;
                }
                haveFrom = readFrame(win, &from);
            }
            if (!haveFrom) {
                applyFrameForce(win, t->target);
                noteGiven(t->wid, t->generation, t->target);
                continue;
            }
            bool moves = !near(from.origin.x, t->target.origin.x) || !near(from.origin.y, t->target.origin.y);
            bool resizes = !near(from.size.width, t->target.size.width) || !near(from.size.height, t->target.size.height);
            if (t->duration > 0 && (moves || resizes) && animCount < MAX_ANIMATIONS) {
                if (animCount == 0) tick = now();
                CFRetain(win);
                setAnimating(t->wid, t->generation, true);
                anims[animCount++] = (Animation){ t->wid, win, from, t->target, now(), t->duration,
                    t->generation, moves, resizes };
            } else {
                if (!applyFrame(win, t->target, from)) {
                    forgetWindow(app, t->wid);
                    win = windowElement(app, t->wid);
                    if (win) applyFrameForce(win, t->target);
                }
                noteGiven(t->wid, t->generation, t->target);
            }
        }

        double t = now();
        bool stepped = animCount > 0;
        for (int i = 0; i < animCount; i++) {
            Animation *a = &anims[i];
            // Replaced: the new request is taken up on the next pass.
            if (generationOf(a->wid) != a->generation) {
                removeAnimation(anims, &animCount, i--);
                continue;
            }
            double p = (t - a->start) / a->duration;
            if (p < 0) p = 0;
            if (p >= 1) {
                // The steps went through every intermediate frame: finish
                // with the final frame.
                applyFrame(a->win, a->target, a->from);
                noteGiven(a->wid, a->generation, a->target);
                removeAnimation(anims, &animCount, i--);
                continue;
            }
            double e = 1 - (1 - p) * (1 - p);
            if (a->moves) {
                CGPoint origin = {
                    a->from.origin.x + (a->target.origin.x - a->from.origin.x) * e,
                    a->from.origin.y + (a->target.origin.y - a->from.origin.y) * e,
                };
                setPosition(a->win, origin);
            }
            if (a->resizes) {
                CGSize size = {
                    a->from.size.width + (a->target.size.width - a->from.size.width) * e,
                    a->from.size.height + (a->target.size.height - a->from.size.height) * e,
                };
                setSize(a->win, size);
            }
        }

        double done = now();
        if (stepped) {
            double spent = done - t;
            os_unfair_lock_lock(&requestsLock);
            app->steps++;
            app->stepTotal += spent;
            if (spent > app->stepWorst) app->stepWorst = spent;
            if (animCount > 0 && tick + step - done <= 0) app->late++;
            os_unfair_lock_unlock(&requestsLock);
        }

        if (animCount > 0) {
            tick += step;
            double wait = tick - done;
            if (wait > step) wait = step;
            if (wait > 0) usleep((useconds_t)(wait * 1e6));
            else tick = now(); // the app is slower than the frame rate
        }
    }

    while (animCount > 0) removeAnimation(anims, &animCount, 0);
    if (restore) AXUIElementSetAttributeValue(app->element, CFSTR("AXEnhancedUserInterface"), kCFBooleanTrue);
}

// With requestsLock held: true if the app's loop must be put on its queue.
static bool wake(App *app) {
    if (app->running) return false;
    app->running = true;
    return true;
}

static void request(pid_t pid, uint32_t wid, CGRect target, double duration, bool sole,
        const CGRect *from) {
    if (!rectFinite(target)) return;
    if (from && !rectFinite(*from)) from = NULL;
    if (!isfinite(duration) || duration < 0) duration = 0;
    App *dead[MAX_APPS];
    int deadCount = 0;
    os_unfair_lock_lock(&appsLock);
    App *app = appForLocked(pid, true, dead, &deadCount);
    if (app) {
        os_unfair_lock_lock(&requestsLock);
        Request *r = requestFor(wid, true);
        bool start = false;
        if (r) {
            r->pid = pid;
            r->target = target;
            r->duration = duration;
            r->sole = sole;
            r->haveFrom = from != NULL;
            if (from) r->from = *from;
            r->generation++;
            r->pending = true;
            // Any in-flight animation for the old generation will stop without
            // clearing animating on the new generation, so reset it here.
            r->animating = false;
            start = wake(app);
        }
        os_unfair_lock_unlock(&requestsLock);
        if (start) dispatch_async_f(app->queue, app, appLoop);
    }
    os_unfair_lock_unlock(&appsLock);
    if (deadCount) reapDead(dead, deadCount);
}

void framesSet(pid_t pid, uint32_t wid, CGRect target, double duration, bool sole) {
    request(pid, wid, target, duration, sole, NULL);
}

// Raising waits for the app, which can take a busy app (a terminal
// mid-render) hundreds of milliseconds each: a raise per focus change as
// the pointer sweeps back and forth queued faster than Ghostty answered
// (7s of every 20 measured), and every other accessibility call to it,
// Hammerspoon's main thread's included, waited behind them. So a raise
// still waiting is replaced by the next one for the same app.
void framesShowTab(pid_t pid, uint32_t wid, uint32_t shown, CFStringRef title) {
    App *dead[MAX_APPS];
    int deadCount = 0;
    os_unfair_lock_lock(&appsLock);
    App *app = appForLocked(pid, true, dead, &deadCount);
    if (app) {
        os_unfair_lock_lock(&requestsLock);
        app->raise = wid;
        if (app->tabTitle) CFRelease(app->tabTitle);
        app->tabTitle = title ? CFRetain(title) : NULL;
        app->tabShown = shown;
        app->raiseQueued = true;
        bool start = wake(app);
        os_unfair_lock_unlock(&requestsLock);
        if (start) dispatch_async_f(app->queue, app, appLoop);
    }
    os_unfair_lock_unlock(&appsLock);
    if (deadCount) reapDead(dead, deadCount);
}

void framesRaise(pid_t pid, uint32_t wid) {
    framesShowTab(pid, wid, 0, NULL);
}

static void nothing(void *context) {
    (void)context;
}

void framesWait(pid_t pid) {
    os_unfair_lock_lock(&appsLock);
    App *app = appForLocked(pid, false, NULL, NULL);
    dispatch_queue_t q = app ? app->queue : NULL;
    if (q) dispatch_retain(q);
    os_unfair_lock_unlock(&appsLock);
    if (q) {
        dispatch_sync_f(q, NULL, nothing);
        dispatch_release(q);
    }
}

// ---------------------------------------------------------------------------
// Lua API
// ---------------------------------------------------------------------------

// Includes windows on other Spaces and of hidden apps. An on-screen list
// cannot tell whether a missing window has closed.
static int l_liveIDs(lua_State *L) {
    CFArrayRef list = CGWindowListCreate(kCGWindowListOptionAll, kCGNullWindowID);
    if (!list) {
        lua_pushnil(L);
        return 1;
    }
    CFIndex n = CFArrayGetCount(list);
    lua_createtable(L, 0, (int)n);
    for (CFIndex i = 0; i < n; i++) {
        CGWindowID wid = (CGWindowID)(uintptr_t)CFArrayGetValueAtIndex(list, i);
        lua_pushboolean(L, true);
        lua_rawseti(L, -2, (lua_Integer)wid);
    }
    CFRelease(list);
    return 1;
}

// raise(pid, wid): raises `wid` on its app's serial queue without blocking
// the main thread. Returns true if queued.
static int l_raise(lua_State *L) {
    pid_t pid = (pid_t)luaL_checkinteger(L, 1);
    uint32_t wid = (uint32_t)luaL_checkinteger(L, 2);
    if (pid <= 0 || pid == getpid() || !wid || atomic_load(&stopping)) {
        lua_pushboolean(L, false);
        return 1;
    }
    framesRaise(pid, wid);
    lua_pushboolean(L, true);
    return 1;
}

// bounds({wid, ...}): {[wid] = {x =, y =, w =, h =}} from WindowServer
// without asking any app over AX. Returns nil if SkyLight symbols are absent.
static int l_bounds(lua_State *L) {
    luaL_checktype(L, 1, LUA_TTABLE);
    if (!slMainConnection || !slGetWindowBounds) {
        lua_pushnil(L);
        return 1;
    }
    int connection = slMainConnection();
    lua_Integer n = luaL_len(L, 1);
    lua_createtable(L, 0, (int)(n > 0 ? n : 0));
    for (lua_Integer i = 1; i <= n; i++) {
        lua_rawgeti(L, 1, i);
        uint32_t wid = (uint32_t)lua_tointeger(L, -1);
        lua_pop(L, 1);
        if (!wid) continue;
        CGRect b;
        if (slGetWindowBounds(connection, wid, &b) != kCGErrorSuccess) continue;
        lua_createtable(L, 0, 4);
        lua_pushnumber(L, b.origin.x);
        lua_setfield(L, -2, "x");
        lua_pushnumber(L, b.origin.y);
        lua_setfield(L, -2, "y");
        lua_pushnumber(L, b.size.width);
        lua_setfield(L, -2, "w");
        lua_pushnumber(L, b.size.height);
        lua_setfield(L, -2, "h");
        lua_rawseti(L, -2, (lua_Integer)wid);
    }
    return 1;
}

// constraints({wid, ...}): {[wid] = {minW=, minH=, maxW=, maxH=, prefW=, prefH=, fixed=}}
// from WindowServer's declared size limits (SLSWindowIteratorGetConstraints).
// Returns nil if SkyLight constraint symbols are absent.
static int l_constraints(lua_State *L) {
    luaL_checktype(L, 1, LUA_TTABLE);
    if (!slMainConnection || !slWindowQueryWindows || !slWindowQueryResultCopyWindows
        || !slWindowIteratorAdvance || !slWindowIteratorGetConstraints) {
        lua_pushnil(L);
        return 1;
    }
    int connection = slMainConnection();
    lua_Integer n = luaL_len(L, 1);
    lua_createtable(L, 0, (int)(n > 0 ? n : 0));
    for (lua_Integer i = 1; i <= n; i++) {
        lua_rawgeti(L, 1, i);
        uint32_t wid = (uint32_t)lua_tointeger(L, -1);
        lua_pop(L, 1);
        if (!wid) continue;
        CFArrayRef ids = slWindowList(wid);
        CFTypeRef query = slWindowQueryWindows(connection, ids, 1);
        CFRelease(ids);
        if (!query) continue;
        CFTypeRef iter = slWindowQueryResultCopyWindows(query);
        CFRelease(query);
        if (!iter) continue;
        if (slWindowIteratorAdvance(iter)) {
            CGSize minS = CGSizeZero, maxS = CGSizeZero, prefS = CGSizeZero;
            slWindowIteratorGetConstraints(iter, &minS, &maxS, &prefS);
            bool minOk = isfinite(minS.width) && isfinite(minS.height);
            bool maxOk = isfinite(maxS.width) && isfinite(maxS.height);
            bool prefOk = isfinite(prefS.width) && isfinite(prefS.height);
            if (minOk) {
                bool fixed = maxOk && minS.width > 1 && minS.height > 1
                    && fabs(maxS.width - minS.width) < 1.0
                    && fabs(maxS.height - minS.height) < 1.0;
                lua_createtable(L, 0, 7);
                lua_pushnumber(L, minS.width);
                lua_setfield(L, -2, "minW");
                lua_pushnumber(L, minS.height);
                lua_setfield(L, -2, "minH");
                lua_pushnumber(L, maxOk ? maxS.width : 0);
                lua_setfield(L, -2, "maxW");
                lua_pushnumber(L, maxOk ? maxS.height : 0);
                lua_setfield(L, -2, "maxH");
                lua_pushnumber(L, prefOk ? prefS.width : 0);
                lua_setfield(L, -2, "prefW");
                lua_pushnumber(L, prefOk ? prefS.height : 0);
                lua_setfield(L, -2, "prefH");
                lua_pushboolean(L, fixed);
                lua_setfield(L, -2, "fixed");
                lua_rawseti(L, -2, (lua_Integer)wid);
            }
        }
        CFRelease(iter);
    }
    return 1;
}

// stacking(): front-to-back array of on-screen windows from WindowServer
// ({ { id=, pid=, layer=, x=, y=, w=, h=, alpha= }, ... }). Zero AX calls.
static int l_stacking(lua_State *L) {
    CFArrayRef list = CGWindowListCopyWindowInfo(
        kCGWindowListOptionOnScreenOnly | kCGWindowListExcludeDesktopElements,
        kCGNullWindowID);
    if (!list) {
        lua_pushnil(L);
        return 1;
    }
    CFIndex n = CFArrayGetCount(list);
    lua_createtable(L, (int)n, 0);
    int out = 0;
    for (CFIndex i = 0; i < n; i++) {
        CFDictionaryRef info = (CFDictionaryRef)CFArrayGetValueAtIndex(list, i);
        if (!info || CFGetTypeID(info) != CFDictionaryGetTypeID()) continue;
        uint32_t wid = 0;
        int32_t pid = 0, layer = 0;
        double alpha = 1.0;
        CFNumberRef nWid = (CFNumberRef)CFDictionaryGetValue(info, kCGWindowNumber);
        CFNumberRef nPid = (CFNumberRef)CFDictionaryGetValue(info, kCGWindowOwnerPID);
        CFNumberRef nLayer = (CFNumberRef)CFDictionaryGetValue(info, kCGWindowLayer);
        CFNumberRef nAlpha = (CFNumberRef)CFDictionaryGetValue(info, kCGWindowAlpha);
        CFDictionaryRef bDict = (CFDictionaryRef)CFDictionaryGetValue(info, kCGWindowBounds);
        if (!nWid || !CFNumberGetValue(nWid, kCFNumberSInt32Type, &wid) || !wid) continue;
        if (nPid) CFNumberGetValue(nPid, kCFNumberSInt32Type, &pid);
        if (nLayer) CFNumberGetValue(nLayer, kCFNumberSInt32Type, &layer);
        if (nAlpha) CFNumberGetValue(nAlpha, kCFNumberDoubleType, &alpha);
        CGRect b = CGRectZero;
        if (!bDict || !CGRectMakeWithDictionaryRepresentation(bDict, &b)) continue;
        if (!rectFinite(b) || b.size.width <= 0 || b.size.height <= 0) continue;
        lua_createtable(L, 0, 8);
        lua_pushinteger(L, (lua_Integer)wid);
        lua_setfield(L, -2, "id");
        lua_pushinteger(L, (lua_Integer)pid);
        lua_setfield(L, -2, "pid");
        lua_pushinteger(L, (lua_Integer)layer);
        lua_setfield(L, -2, "layer");
        lua_pushnumber(L, b.origin.x);
        lua_setfield(L, -2, "x");
        lua_pushnumber(L, b.origin.y);
        lua_setfield(L, -2, "y");
        lua_pushnumber(L, b.size.width);
        lua_setfield(L, -2, "w");
        lua_pushnumber(L, b.size.height);
        lua_setfield(L, -2, "h");
        lua_pushnumber(L, alpha);
        lua_setfield(L, -2, "alpha");
        lua_rawseti(L, -2, ++out);
    }
    CFRelease(list);
    return 1;
}

// set(pid, wid, x, y, w, h, duration[, fx, fy, fw, fh]): with the last
// four, the window is put at that frame first and eases from there.
static int l_set(lua_State *L) {
    pid_t pid = (pid_t)luaL_checkinteger(L, 1);
    uint32_t wid = (uint32_t)luaL_checkinteger(L, 2);
    CGRect f = { { luaL_checknumber(L, 3), luaL_checknumber(L, 4) },
                 { luaL_checknumber(L, 5), luaL_checknumber(L, 6) } };
    double duration = luaL_optnumber(L, 7, 0);
    if (lua_isnoneornil(L, 8)) {
        request(pid, wid, f, duration, false, NULL);
    } else {
        CGRect from = { { luaL_checknumber(L, 8), luaL_checknumber(L, 9) },
                        { luaL_checknumber(L, 10), luaL_checknumber(L, 11) } };
        request(pid, wid, f, duration, false, &from);
    }
    return 0;
}

// stats(reset): how smoothly animations have stepped, per app, since the
// last reset: { [pid] = { steps =, late =, avgMs =, worstMs = } }. A step
// is one frame of every animation the app has running; late ones took
// longer than a 60Hz frame, so the next was skipped.
static int l_stats(lua_State *L) {
    bool reset = lua_toboolean(L, 1);
    struct {
        pid_t pid;
        uint64_t steps, late;
        double total, worst;
    } snap[MAX_APPS];
    int count = 0;
    os_unfair_lock_lock(&appsLock);
    os_unfair_lock_lock(&requestsLock);
    for (int i = 0; i < appCount; i++) {
        App *app = apps[i];
        if (app->steps > 0) {
            snap[count].pid = app->pid;
            snap[count].steps = app->steps;
            snap[count].late = app->late;
            snap[count].total = app->stepTotal;
            snap[count].worst = app->stepWorst;
            count++;
        }
        if (reset) {
            app->steps = app->late = 0;
            app->stepTotal = app->stepWorst = 0;
        }
    }
    os_unfair_lock_unlock(&requestsLock);
    os_unfair_lock_unlock(&appsLock);
    lua_newtable(L);
    for (int i = 0; i < count; i++) {
        lua_newtable(L);
        lua_pushinteger(L, (lua_Integer)snap[i].steps);
        lua_setfield(L, -2, "steps");
        lua_pushinteger(L, (lua_Integer)snap[i].late);
        lua_setfield(L, -2, "late");
        lua_pushnumber(L, snap[i].total * 1000 / (double)snap[i].steps);
        lua_setfield(L, -2, "avgMs");
        lua_pushnumber(L, snap[i].worst * 1000);
        lua_setfield(L, -2, "worstMs");
        lua_rawseti(L, -2, snap[i].pid);
    }
    return 1;
}

// Collected with the Lua state (reload, quit), before Lua unloads the
// library: the queues are drained first, so nothing still runs in it.
static int l_gc(lua_State *L) {
    (void)L;
    dragStop();
    atomic_store(&stopping, true);
    tabsCancel();
    App *list[MAX_APPS];
    os_unfair_lock_lock(&appsLock);
    int n = appCount;
    memcpy(list, apps, sizeof(App *) * (size_t)n);
    appCount = 0;
    os_unfair_lock_unlock(&appsLock);
    for (int i = 0; i < n; i++) drop(list[i]);
    if (reapQueue) {
        dispatch_sync_f(reapQueue, NULL, drained);
        dispatch_release(reapQueue);
        reapQueue = NULL;
    }
    tabsStop();
    os_unfair_lock_lock(&requestsLock);
    requestCount = 0;
    evictCursor = 0;
    os_unfair_lock_unlock(&requestsLock);
    return 0;
}

int luaopen_hyprspoon_native_frames(lua_State *L) {
    luaKeepLoaded((const void *)luaopen_hyprspoon_native_frames);
    atomic_store(&stopping, false);
    appCount = 0;
    requestCount = 0;
    evictCursor = 0;
    if (!reapQueue) {
        dispatch_queue_attr_t attr = dispatch_queue_attr_make_with_qos_class(
            DISPATCH_QUEUE_SERIAL, QOS_CLASS_UTILITY, 0);
        reapQueue = dispatch_queue_create("hyprspoon.frames.reap", attr);
    }

    slOpen();
    slMainConnection = dlsym(RTLD_DEFAULT, "SLSMainConnectionID");
    slGetWindowBounds = dlsym(RTLD_DEFAULT, "SLSGetWindowBounds");
    slWindowQueryWindows = dlsym(RTLD_DEFAULT, "SLSWindowQueryWindows");
    slWindowQueryResultCopyWindows = dlsym(RTLD_DEFAULT, "SLSWindowQueryResultCopyWindows");
    slWindowIteratorAdvance = dlsym(RTLD_DEFAULT, "SLSWindowIteratorAdvance");
    slWindowIteratorGetConstraints = dlsym(RTLD_DEFAULT, "SLSWindowIteratorGetConstraints");

    static const luaL_Reg funcs[] = {
        { "liveIDs", l_liveIDs },
        { "bounds", l_bounds },
        { "constraints", l_constraints },
        { "stacking", l_stacking },
        { "raise", l_raise },
        { "set", l_set },
        { "stats", l_stats },
        { NULL, NULL },
    };
    luaL_newlib(L, funcs);
    dragRegister(L);
    focusRegister(L);
    tabsRegister(L);

    lua_newuserdata(L, 1);
    lua_newtable(L);
    lua_pushcfunction(L, l_gc);
    lua_setfield(L, -2, "__gc");
    lua_setmetatable(L, -2);
    lua_setfield(L, -2, "_sentinel");
    return 1;
}
