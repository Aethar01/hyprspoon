// hyprspoon/native/border.m: Rings around windows, drawn by WindowServer.
//
// Loaded by hyprspoon/border.lua as hyprspoon.native.border (build: make -C hyprspoon/native).
//
// Lua functions: set(ids, opacityByID), focus(id, duration), active(), bar(id, spec), title(id, n, text),
// overview(on), watch(ids), previewer(), style(options), stop(),
// mask(optionsOrFalse), remask(). mask returns whether masking is enabled
// (macOS 13+); remask waits for a fresh snapshot and full mask recomputation
// for benchmarks. Without this module, border.lua draws no rings.
//
// Rings on full-screen Spaces (Split View too) are hidden, even before Lua
// knows the target is full screen. If SLSSpaceGetType is unavailable, only
// targets that fill a display are hidden here; Lua also filters full screen.
//
// Every window hyprspoon/border.lua lists gets a ring: the focused window's in the
// active colour, the rest in the inactive one, blending between the two as
// focus moves. Each ring is a window of our own (see Ring), ordered just
// above the window it surrounds, at its level. WindowServer tells us when a
// window moves or resizes, and when any window is restacked, and the rings
// follow straight away, never waiting on a poll, a debounce or Lua.
//
// Each ring's window shows a CoreAnimation layer: a border with the
// window's corner radius, which WindowServer draws, resizes and fades
// itself. Nothing is drawn here: a fade is one animation handed over, where
// redrawing the ring for each of its frames cost Hammerspoon about 100ms of
// CPU per focus change (measured), and a resize is a new layer size. The
// price: WindowServer draws such a window above the normal windows whatever
// its place in the stacking, so a ring shows over windows that cover its
// own (which also shows where windows are while rearranging), unless
// masked (see Masks).
//
// The rings are moved on a queue of their own, through a WindowServer
// connection of their own (as JankyBorders does), so none of it holds up
// Hammerspoon's main thread, where Lua and the event taps run.
// Notifications only note which windows changed; a burst of them becomes
// one update at the latest bounds.
//
// Group bars (bar()) are drawn in the ring's window too, above its target:
// tabs whose shown one takes the ring's colour, fading with it in the same
// animation, and following the window as the ring does. Lua keeps an
// invisible hs.canvas under each for clicks (see groupbar.lua).
//
// Experimental (experimental.borderMask in hyprspoon/state.lua): each
// ring's layer gets a mask cutting out the windows above its own (see
// Masks), from one snapshot of the windows on screen per update.
//
// SkyLight's window calls are private (the same ones JankyBorders uses).
// They are looked up when the module loads, which fails with an error
// rather than crashing if a macOS update removes one.

#import <Foundation/Foundation.h>
#import <QuartzCore/QuartzCore.h>
#import <CoreText/CoreText.h>
#include <dispatch/dispatch.h>
#include <dlfcn.h>
#include <mach/mach.h>
#include <math.h>
#include <os/lock.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdlib.h>
#include <libproc.h>
#include <pthread.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

#include "lauxlib.h"
#include "lua.h"
#include "preview.h"
#include "luacall.h"
#include "skylight.h"

// CoreAnimation's link to a WindowServer window (private).
@interface CAContext : NSObject
+ (instancetype)contextWithCGSConnection:(uint32_t)cid options:(NSDictionary *)options;
@property (retain) CALayer *layer;
@end

// ---------------------------------------------------------------------------
// SkyLight
// ---------------------------------------------------------------------------

#define SL_FUNCS(X)                                                                    \
    X(int, SLSMainConnectionID, (void))                                                \
    X(CGError, SLSNewConnection, (int, int *))                                         \
    X(CGError, SLSReleaseConnection, (int))                                            \
    X(CGError, SLSGetEventPort, (int, mach_port_t *))                                  \
    X(CGEventRef, SLEventCreateNextEvent, (int))                                       \
    X(CGError, SLSRegisterNotifyProc, (void *, uint32_t, void *))                      \
    X(CGError, SLSRemoveNotifyProc, (void *, uint32_t, void *))                        \
    X(CGError, SLSRegisterConnectionNotifyProc, (int, void *, uint32_t, void *))       \
    X(CGError, SLSRemoveConnectionNotifyProc, (int, void *, uint32_t, void *))         \
    X(CGError, SLSRequestNotificationsForWindows, (int, uint32_t *, int))              \
    X(CGError, SLSNewWindowWithOpaqueShapeAndContext, (int, int, CFTypeRef, CFTypeRef,  \
                                                       int, uint64_t *, float, float,  \
                                                       int, uint32_t *, void *))       \
    X(CGError, SLSReleaseWindow, (int, uint32_t))                                      \
    X(CGError, SLSSetWindowTags, (int, uint32_t, uint64_t *, int))                     \
    X(CGError, SLSSetWindowShape, (int, uint32_t, float, float, CFTypeRef))            \
    X(CGError, SLSSetWindowResolution, (int, uint32_t, double))                        \
    X(CGError, SLSSetWindowOpacity, (int, uint32_t, bool))                             \
    X(CGError, SLSGetWindowBounds, (int, uint32_t, CGRect *))                          \
    X(CGError, SLSGetWindowLevel, (int, uint32_t, int64_t *))                          \
    X(CGError, CGSNewRegionWithRect, (CGRect *, CFTypeRef *))                          \
    X(CGError, SLSWindowSetShadowProperties, (uint32_t, CFDictionaryRef))              \
    X(CGError, SLSWindowFreezeWithOptions, (int, uint32_t, CFTypeRef))                 \
    X(CGError, SLSWindowThaw, (int, uint32_t))                                         \
    X(CGError, SLSDisableUpdate, (int))                                                \
    X(CGError, SLSReenableUpdate, (int))                                               \
    X(CFArrayRef, SLSCopySpacesForWindows, (int, int, CFArrayRef))                     \
    X(CGError, SLSMoveWindowsToManagedSpace, (int, CFArrayRef, uint64_t))              \
    X(CFTypeRef, SLSTransactionCreate, (int))                                          \
    X(CGError, SLSTransactionMoveWindowWithGroup, (CFTypeRef, uint32_t, CGPoint))      \
    X(CGError, SLSTransactionOrderWindow, (CFTypeRef, uint32_t, int, uint32_t))        \
    X(CGError, SLSTransactionSetWindowLevel, (CFTypeRef, uint32_t, int))               \
    X(CGError, SLSTransactionSetWindowTransform, (CFTypeRef, uint32_t, int, int,       \
                                                  CGAffineTransform))                  \
    X(CGError, SLSTransactionCommit, (CFTypeRef, int))

SL_FUNCS(SL_DECLARE)

// Optional: each window's corner radius (macOS 26 and later). Without it
// the configured radius is used.
static CFTypeRef (*SLSWindowQueryWindows)(int, CFArrayRef, uint32_t);
static CFTypeRef (*SLSWindowQueryResultCopyWindows)(CFTypeRef);
static bool (*SLSWindowIteratorAdvance)(CFTypeRef);
static CFArrayRef (*SLSWindowIteratorGetCornerRadii)(CFTypeRef);

// Optional: each window's details, for listing the windows on screen
// without the main connection (see listCid). Without them, CGWindowList.
static uint32_t (*SLSWindowIteratorGetWindowID)(CFTypeRef);
static int (*SLSWindowIteratorGetPID)(CFTypeRef);
static int (*SLSWindowIteratorGetLevel)(CFTypeRef);
static float (*SLSWindowIteratorGetAlpha)(CFTypeRef);
static CGRect (*SLSWindowIteratorGetBounds)(CFTypeRef);

// Optional: a Space's type (4 is full screen, Split View too). Without it
// only fillsDisplay() tells full-screen windows.
static int (*SLSSpaceGetType)(int, uint64_t);

static const char *loadSymbols(void) {
    slOpen();
    SL_FUNCS(SL_LOAD)
    SLSWindowQueryWindows = dlsym(RTLD_DEFAULT, "SLSWindowQueryWindows");
    SLSWindowQueryResultCopyWindows = dlsym(RTLD_DEFAULT, "SLSWindowQueryResultCopyWindows");
    SLSWindowIteratorAdvance = dlsym(RTLD_DEFAULT, "SLSWindowIteratorAdvance");
    SLSWindowIteratorGetCornerRadii = dlsym(RTLD_DEFAULT, "SLSWindowIteratorGetCornerRadii");
    SLSWindowIteratorGetWindowID = dlsym(RTLD_DEFAULT, "SLSWindowIteratorGetWindowID");
    SLSWindowIteratorGetPID = dlsym(RTLD_DEFAULT, "SLSWindowIteratorGetPID");
    SLSWindowIteratorGetLevel = dlsym(RTLD_DEFAULT, "SLSWindowIteratorGetLevel");
    SLSWindowIteratorGetAlpha = dlsym(RTLD_DEFAULT, "SLSWindowIteratorGetAlpha");
    SLSWindowIteratorGetBounds = dlsym(RTLD_DEFAULT, "SLSWindowIteratorGetBounds");
    SLSSpaceGetType = dlsym(RTLD_DEFAULT, "SLSSpaceGetType");
    return NULL;
}

static bool canListWindows(void) {
    return SLSWindowQueryWindows && SLSWindowQueryResultCopyWindows && SLSWindowIteratorAdvance
        && SLSWindowIteratorGetWindowID && SLSWindowIteratorGetPID && SLSWindowIteratorGetLevel
        && SLSWindowIteratorGetAlpha && SLSWindowIteratorGetBounds;
}

enum { ORDER_OUT = 0, ORDER_ABOVE = 1 };

// ---------------------------------------------------------------------------
// Rings
// ---------------------------------------------------------------------------

typedef struct {
    uint32_t wid;    // our window
    CAContext *context;
    CALayer *root;   // the window's content, its origin top-left
    CALayer *content; // everything drawn, masked as one (see Masks)
    CALayer *layer;  // the ring: a border around the target's outline
    CALayer *bar;    // the group bar's tabs, clipped to the bar (see Bars)
    NSMutableArray *tabLayers, *labels; // the bar's tab and title layers
    CALayer *shownFill; // the tab in the ring's colour, fading with it
    CAShapeLayer *barMask; // with `under`, cuts the target and ring out of the bar
    CGPoint margin;  // where the target's top-left sits in the window
    CGPoint origin;  // the window's top-left on screen
    bool dirty;      // the bar changed: lay out again
    uint32_t target; // the window it surrounds; 0 when free
    CGRect bounds;   // the target's bounds it was last placed for
    bool drawn;      // laid out for bounds.size
    CGSize canvas;   // the window's size, the ring drawn in its top-left corner
    bool hidden;     // its target's app is hidden
    bool fills;      // its target fills a display (native full screen)
    bool fullSpace;  // its target is on a full-screen Space (Split View too)
    bool shown;      // ordered in
    CGFloat radius;  // the target's corner radius
    bool resizing;   // hidden while the system resizes its target (see catchUp)
    bool previewing; // drawn around `preview` (a drag's frame), not the target
    CGRect preview;
    CALayer *mask;   // its mask's layers (see Masks), made when first needed
    uint64_t maskKey; // what the mask was last worked out from; 0 for none
    // How active it looks, 0 to 1, going from `from` to `to` over
    // `duration` from `start` (see mixAt).
    float from, to;
    double start, duration;
    // The same for the group bar's shown tab, which has a fade of its own
    // (group.bar.fade); it always heads where the ring does.
    float tabFrom;
    double tabStart, tabDuration;
} Ring;

#define MAX_RINGS 128
static Ring rings[MAX_RINGS];
static int ringCount = 0;
static uint32_t active = 0; // the focused window, ringed or not
static bool overview = false; // Mission Control or Exposé is up: no rings

// Everything above, and the ring windows, belong to `queue` (and its own
// connection, drawCid). Hammerspoon's main connection (mainCid) is only for
// asking WindowServer for notifications, from the main thread.
//
// Window lists come from a third connection, listCid, that draws nothing.
// Every window-list call (CGWindowList* too) first waits for its
// connection's last CoreAnimation transaction to reach WindowServer,
// holding that connection's lock meanwhile: up to half a second when
// WindowServer is busy, as when switching workspaces quickly. On the main
// connection, CGWindowListCopyWindowInfo's, that held up the main thread's
// own drawing (and with it every hotkey) for that long; on drawCid it
// would hold up the rings. listCid has no transactions to wait for.
static dispatch_queue_t queue = NULL;
static int drawCid = 0, mainCid = 0, listCid = 0;

// WindowServer sends every connection events, and one that leaves them
// unread fills up until WindowServer times out on it, which stalls the
// screen. Nothing else reads drawCid's or listCid's, so they're read and
// dropped here.
typedef struct {
    int *cid;
    mach_port_t port;
    dispatch_source_t source;
} Drain;
static Drain drains[2] = { { &drawCid, MACH_PORT_NULL, NULL }, { &listCid, MACH_PORT_NULL, NULL } };

static void drainEvents(void *context) {
    Drain *d = context;
    // The port's messages only say events are waiting; one left on the
    // port fires the source again at once, so take them off first.
    struct {
        mach_msg_header_t header;
        char body[4096];
    } message;
    for (;;) {
        mach_msg_return_t r = mach_msg(&message.header, MACH_RCV_MSG | MACH_RCV_TIMEOUT, 0, sizeof(message),
            d->port, 0, MACH_PORT_NULL);
        if (r == MACH_MSG_SUCCESS) mach_msg_destroy(&message.header);
        else if (r != MACH_RCV_TOO_LARGE) break;
    }
    CGEventRef event;
    while ((event = SLEventCreateNextEvent(*d->cid))) CFRelease(event);
}

static void startDrain(Drain *d) {
    d->port = MACH_PORT_NULL;
    if (SLSGetEventPort(*d->cid, &d->port) != kCGErrorSuccess || d->port == MACH_PORT_NULL) return;
    d->source = dispatch_source_create(DISPATCH_SOURCE_TYPE_MACH_RECV, d->port, 0, queue);
    dispatch_set_context(d->source, d);
    dispatch_source_set_event_handler_f(d->source, drainEvents);
    dispatch_resume(d->source);
    dispatch_async_f(queue, d, drainEvents);
}

static void stopDrain(Drain *d) {
    if (!d->source) return;
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    dispatch_source_set_cancel_handler(d->source, ^{ dispatch_semaphore_signal(done); });
    dispatch_source_cancel(d->source);
    dispatch_semaphore_wait(done, DISPATCH_TIME_FOREVER);
    dispatch_release(done);
    dispatch_release(d->source);
    d->source = NULL;
}

// A window on screen, as the window lists give it.
typedef struct {
    uint32_t wid;
    int32_t pid, level;
    double alpha;
    CGRect bounds;
} Listed;

static bool listedNumber(CFDictionaryRef info, CFStringRef key, CFNumberType type, void *out) {
    CFNumberRef n = CFDictionaryGetValue(info, key);
    return n && CFNumberGetValue(n, type, out);
}

// Calls `each` with the windows on screen, front to back, leaving out the
// desktop's (as kCGWindowListExcludeDesktopElements), until it returns
// false. False if there was no list. From listCid when it's there.
static bool listWindows(bool (*each)(const Listed *, void *), void *context) {
    if (listCid) {
        CFTypeRef query = SLSWindowQueryWindows(listCid, NULL, 0);
        CFTypeRef iterator = query ? SLSWindowQueryResultCopyWindows(query) : NULL;
        if (!iterator) {
            if (query) CFRelease(query);
            return false;
        }
        while (SLSWindowIteratorAdvance(iterator)) {
            Listed w = { SLSWindowIteratorGetWindowID(iterator), SLSWindowIteratorGetPID(iterator),
                SLSWindowIteratorGetLevel(iterator), SLSWindowIteratorGetAlpha(iterator),
                SLSWindowIteratorGetBounds(iterator) };
            // The desktop's windows sit at the bottom, just above the
            // lowest level; what's listed after them is behind it.
            if (w.level < kCGBackstopMenuLevel) break;
            if (!each(&w, context)) break;
        }
        CFRelease(iterator);
        CFRelease(query);
        return true;
    }
    CFArrayRef list = CGWindowListCopyWindowInfo(
        kCGWindowListOptionOnScreenOnly | kCGWindowListExcludeDesktopElements, kCGNullWindowID);
    if (!list) return false;
    for (CFIndex i = 0; i < CFArrayGetCount(list); i++) {
        CFDictionaryRef info = CFArrayGetValueAtIndex(list, i);
        Listed w = { 0, 0, 0, 1, CGRectZero };
        int32_t wid = 0;
        CFDictionaryRef b = CFDictionaryGetValue(info, kCGWindowBounds);
        if (!listedNumber(info, kCGWindowNumber, kCFNumberSInt32Type, &wid) || !b
            || !CGRectMakeWithDictionaryRepresentation(b, &w.bounds)) {
            continue;
        }
        w.wid = (uint32_t)wid;
        listedNumber(info, kCGWindowOwnerPID, kCFNumberSInt32Type, &w.pid);
        listedNumber(info, kCGWindowLayer, kCFNumberSInt32Type, &w.level);
        listedNumber(info, kCGWindowAlpha, kCFNumberDoubleType, &w.alpha);
        if (!each(&w, context)) break;
    }
    CFRelease(list);
    return true;
}

typedef struct {
    CGFloat active[4], inactive[4];
    CGFloat width, radius, resolution;
} RingStyle;

static RingStyle style = { { 0.42, 0.6, 0.73, 1 }, { 0.35, 0.35, 0.35, 0.67 }, 3, 12, 1 };

static double now(void) {
    return (double)clock_gettime_nsec_np(CLOCK_UPTIME_RAW) * 1e-9;
}

static Ring *ringFor(uint32_t target) {
    if (!target) return NULL;
    for (int i = 0; i < ringCount; i++) {
        if (rings[i].target == target) return &rings[i];
    }
    return NULL;
}

// Room around the target for the ring, and a point to spare.
static CGFloat padding(void) {
    return style.width + 1;
}

// The ring's colour `mix` of the way from inactive to active, as sRGBA.
static void mixColor(float mix, CGFloat c[4]) {
    for (int i = 0; i < 4; i++) c[i] = style.inactive[i] + (style.active[i] - style.inactive[i]) * mix;
}

// The same, as a CGColor (retained).
static CGColorRef colorAt(float mix) {
    CGFloat c[4];
    mixColor(mix, c);
    return CGColorCreateSRGB(c[0], c[1], c[2], c[3]);
}

// How active the ring looks at time `t`.
static float mixAt(Ring *ring, double t) {
    double p = ring->duration > 0 ? (t - ring->start) / ring->duration : 1;
    if (p < 0) p = 0;
    return p >= 1 ? ring->to : ring->from + (ring->to - ring->from) * (float)p;
}

// How active the group bar's shown tab looks at time `t`.
static float tabMixAt(Ring *ring, double t) {
    double p = ring->tabDuration > 0 ? (t - ring->tabStart) / ring->tabDuration : 1;
    if (p < 0) p = 0;
    return p >= 1 ? ring->to : ring->tabFrom + (ring->to - ring->tabFrom) * (float)p;
}

// Changes to layers outside a transaction would wait for a run loop this
// queue doesn't have, and would animate.
// Strings for objects that can outlive this library: a reload unloads it
// while CoreAnimation still holds finished fades, and releasing one then
// read its key path from the unloaded image's constant strings (the crash
// that came with reloads). So they're made at load, on the heap.
static NSString *borderColorKey = nil, *backgroundColorKey = nil, *fadeKey = nil;

static void beginChanges(void) {
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
}

static void commitChanges(void) {
    [CATransaction commit];
    [CATransaction flush];
}

// ---------------------------------------------------------------------------
// Bars
// ---------------------------------------------------------------------------
//
// A group's bar, keyed by the window on show, which may have no ring yet:
// the ring picks it up when it's made. Lengths are points; `above` is how
// far the bar reaches above the target, `overlap` how far over it.

typedef struct {
    uint32_t target; // 0 when free
    CGFloat above, overlap, outset, inset, gap, radius, drop, padding, offset;
    bool tabs;
    bool under;      // the overlap looks to sit behind the target and its ring
    CGRect hit;      // the click canvas's screen frame (see isBarCanvas)
    CGFloat text[4];
    // Tab colours, each the ring's unless given (hasActive, hasInactive).
    CGFloat active[4], inactive[4];
    bool hasActive, hasInactive;
    CTFontRef font;  // retained
    NSMutableArray *titles; // retained
    int shown;       // the tab on show, from 0
} Bar;

#define MAX_BARS MAX_RINGS
static Bar bars[MAX_BARS];

static Bar *barFor(uint32_t target) {
    if (!target) return NULL;
    for (int i = 0; i < MAX_BARS; i++) {
        if (bars[i].target == target) return &bars[i];
    }
    return NULL;
}

static void freeBar(Bar *bar) {
    if (bar->font) CFRelease(bar->font);
    [bar->titles release];
    memset(bar, 0, sizeof(*bar));
}

// The bar's rectangle in the target's coordinates (its top-left at 0, 0).
static CGRect barRect(const Bar *bar, CGSize target) {
    CGFloat h = bar->tabs ? bar->above + bar->overlap : fmax(1, bar->above - style.width - bar->offset);
    return CGRectMake(-bar->outset, -bar->above, target.width + 2 * bar->outset, h);
}

// A tab's colour `mix` of the way from inactive to active (retained): the
// bar's own colours where given, else the ring's.
static CGColorRef tabColorAt(const Bar *bar, float mix) {
    const CGFloat *a = bar && bar->hasActive ? bar->active : style.active;
    const CGFloat *b = bar && bar->hasInactive ? bar->inactive : style.inactive;
    CGFloat c[4];
    for (int i = 0; i < 4; i++) c[i] = b[i] + (a[i] - b[i]) * mix;
    return CGColorCreateSRGB(c[0], c[1], c[2], c[3]);
}

// Room around the target: the ring's, and the bar's above and to the sides.
static CGPoint marginFor(Ring *ring) {
    CGFloat pad = padding();
    Bar *bar = barFor(ring->target);
    if (!bar) return CGPointMake(pad, pad);
    return CGPointMake(fmax(pad, bar->outset), fmax(pad, bar->above));
}

// The bar's tabs and titles for the target's current size (inside a
// transaction). The shown tab is in the ring's colour; any fade under way
// carries on, as only its model value is set here.
static void trimBarLayers(Ring *ring, int keep) {
    while ((int)ring->tabLayers.count > keep) {
        CALayer *fill = ring->tabLayers.lastObject;
        [fill removeAllAnimations];
        [fill removeFromSuperlayer];
        [ring->tabLayers removeLastObject];
        CATextLayer *label = ring->labels.lastObject;
        [label removeAllAnimations];
        [label removeFromSuperlayer];
        [ring->labels removeLastObject];
    }
}

static void layoutBar(Ring *ring) {
    Bar *bar = barFor(ring->target);
    int count = bar ? (int)bar->titles.count : 0;
    ring->bar.hidden = count == 0;
    if (!count) {
        ring->shownFill = nil;
        ring->bar.mask = nil;
        trimBarLayers(ring, 0);
        return;
    }
    while ((int)ring->tabLayers.count < count) {
        CALayer *fill = [CALayer layer];
        fill.cornerCurve = kCACornerCurveCircular;
        CATextLayer *label = [CATextLayer layer];
        label.alignmentMode = kCAAlignmentCenter;
        label.truncationMode = kCATruncationEnd;
        [ring->tabLayers addObject:fill];
        [ring->labels addObject:label];
        [ring->bar addSublayer:fill];
        [ring->bar addSublayer:label];
    }
    trimBarLayers(ring, count);
    for (int i = 0; i < count; i++) {
        ((CALayer *)ring->tabLayers[i]).hidden = NO;
        ((CALayer *)ring->labels[i]).hidden = NO;
    }
    CGRect area = barRect(bar, ring->bounds.size);
    ring->bar.frame = CGRectOffset(area, ring->margin.x, ring->margin.y);
    CGFloat barH = area.size.height, total = area.size.width;
    CGFloat inset = fmin(bar->inset, total / 4), span = total - 2 * inset;
    CGFloat lineH = bar->font ? CTFontGetAscent(bar->font) + CTFontGetDescent(bar->font) + CTFontGetLeading(bar->font) : 14;
    CGColorRef inactive = tabColorAt(bar, 0), text = CGColorCreateSRGB(bar->text[0], bar->text[1], bar->text[2], bar->text[3]);
    CGColorRef current = tabColorAt(bar, ring->to);
    ring->shownFill = nil;
    for (int i = 0; i < count; i++) {
        CGFloat x = inset + span * i / count, w = inset + span * (i + 1) / count - x;
        bool shown = i == bar->shown;
        CGFloat gap = fmin(bar->gap, fmin(w / 4, barH / 4));
        CGFloat radius = fmin(bar->radius, barH / 2);
        CGFloat top = bar->tabs ? (shown ? 0 : fmin(bar->drop, barH / 2)) : gap / 2;
        // Tabs reach past the bar's bottom by their radius, clipped there:
        // rounded on top only.
        CGFloat h = bar->tabs ? barH - top + radius : barH - gap;
        CGFloat left = i == 0 ? 0 : gap / 2, right = i == count - 1 ? 0 : gap / 2;
        CALayer *fill = ring->tabLayers[i];
        fill.frame = CGRectMake(x + left, top, w - left - right, h);
        fill.cornerRadius = radius;
        if (shown) {
            fill.backgroundColor = current;
            ring->shownFill = fill;
        } else {
            [fill removeAllAnimations];
            fill.backgroundColor = inactive;
        }
        CGFloat visible = bar->tabs ? bar->above - top : barH;
        CGFloat pad = fmin(bar->padding, w / 2);
        CATextLayer *label = ring->labels[i];
        label.frame = CGRectMake(x + pad, fmax(0, top + (visible - lineH) / 2), fmax(0, w - 2 * pad), lineH);
        // Each of these redraws the text when set, so only when changed.
        if (![label.string isEqual:bar->titles[i]]) label.string = bar->titles[i];
        if (bar->font && label.font != (CFTypeRef)bar->font) {
            label.font = bar->font;
            label.fontSize = CTFontGetSize(bar->font);
        }
        if (!label.foregroundColor || !CGColorEqualToColor(label.foregroundColor, text)) label.foregroundColor = text;
        if (label.contentsScale != style.resolution) label.contentsScale = style.resolution;
    }
    CGColorRelease(inactive);
    CGColorRelease(text);
    CGColorRelease(current);
    // Everything here draws above the target, so `under` cuts the target's
    // outline grown by the ring out of the bar: its corners and ring then
    // show over the tabs, which fill in only around them.
    if (bar->under) {
        if (!ring->barMask) ring->barMask = [[CAShapeLayer alloc] init];
        CGFloat w = style.width;
        CGSize size = ring->bounds.size;
        CGRect hole = CGRectMake(bar->outset - w, bar->above - w, size.width + 2 * w, size.height + 2 * w);
        CGFloat r = fmax(0, fmin(ring->radius + w, fmin(hole.size.width, hole.size.height) / 2));
        CGMutablePathRef path = CGPathCreateMutable();
        CGPathAddRect(path, NULL, ring->bar.bounds);
        CGPathAddRoundedRect(path, NULL, hole, r, r);
        ring->barMask.frame = ring->bar.bounds;
        ring->barMask.path = path;
        ring->barMask.fillRule = kCAFillRuleEvenOdd;
        ring->barMask.fillColor = CGColorGetConstantColor(kCGColorBlack);
        CGPathRelease(path);
        ring->bar.mask = ring->barMask;
    } else {
        ring->bar.mask = nil;
    }
}

// See Masks.
static bool snapshotTaken;
static void maskRing(Ring *ring);
static bool seenLevel(uint32_t wid, int64_t *level);

// The ring around the target's outline: inside, the target's corner
// radius; outside, that grown by the width, and the bar above. The target
// sits `margin` in from the window's top-left corner.
static void layout(Ring *ring) {
    CGFloat w = style.width;
    CGPoint m = ring->margin;
    beginChanges();
    ring->root.frame = (CGRect){ CGPointZero, ring->canvas };
    ring->content.frame = ring->root.bounds;
    ring->layer.frame = CGRectMake(m.x - w, m.y - w, ring->bounds.size.width + 2 * w, ring->bounds.size.height + 2 * w);
    ring->layer.borderWidth = w;
    ring->layer.cornerRadius = ring->radius + w;
    layoutBar(ring);
    // Its mask changes with it, in the same transaction.
    if (snapshotTaken) maskRing(ring);
    commitChanges();
}

// The window's corner radius as WindowServer has it, so the ring's inside
// follows the window's corners exactly; else the configured radius.
// Queried on listCid when available so it never waits behind drawCid's CA
// transactions.
static CGFloat cornerRadius(uint32_t wid) {
    CGFloat radius = 0;
    if (SLSWindowQueryWindows && SLSWindowQueryResultCopyWindows && SLSWindowIteratorAdvance
        && SLSWindowIteratorGetCornerRadii) {
        int queryCid = listCid ? listCid : drawCid;
        CFArrayRef list = slWindowList(wid);
        CFTypeRef query = SLSWindowQueryWindows(queryCid, list, 0);
        CFTypeRef iterator = query ? SLSWindowQueryResultCopyWindows(query) : NULL;
        if (iterator && SLSWindowIteratorAdvance(iterator)) {
            CFArrayRef radii = SLSWindowIteratorGetCornerRadii(iterator);
            if (radii && CFArrayGetCount(radii) > 0) {
                double value = 0;
                CFNumberGetValue(CFArrayGetValueAtIndex(radii, 0), kCFNumberDoubleType, &value);
                radius = value;
            }
            if (radii) CFRelease(radii);
        }
        if (iterator) CFRelease(iterator);
        if (query) CFRelease(query);
        CFRelease(list);
    }
    return radius > 0 ? radius : style.radius;
}

// Keeps the ring on the Space its target is on, noting whether that is a
// full-screen Space. Looked up when the ring is made and when its target
// may have changed Space (see place), never on every Space change.
static void joinTargetSpace(Ring *ring) {
    CFArrayRef targets = slWindowList(ring->target);
    CFArrayRef spaces = SLSCopySpacesForWindows(drawCid, 0x7, targets);
    CFRelease(targets);
    if (!spaces) return;
    if (CFArrayGetCount(spaces) > 0) {
        uint64_t sid = 0;
        CFNumberGetValue(CFArrayGetValueAtIndex(spaces, 0), kCFNumberSInt64Type, &sid);
        if (sid) {
            CFArrayRef ours = slWindowList(ring->wid);
            SLSMoveWindowsToManagedSpace(drawCid, ours, sid);
            CFRelease(ours);
            ring->fullSpace = SLSSpaceGetType && SLSSpaceGetType(drawCid, sid) == 4;
        }
    }
    CFRelease(spaces);
}

// The ring's window, showing its layers, kept out of window lists and
// Mission Control and never taking the mouse (as JankyBorders). False if
// WindowServer won't make one.
static bool makeWindow(Ring *ring) {
    CGRect frame = { CGPointZero, { 1, 1 } }, none = CGRectZero;
    CFTypeRef region = NULL, opaque = NULL;
    CGSNewRegionWithRect(&frame, &region);
    CGSNewRegionWithRect(&none, &opaque);
    beginChanges();
    CAContext *context = [[CAContext contextWithCGSConnection:(uint32_t)drawCid options:@{}] retain];
    CALayer *root = [[CALayer alloc] init];
    root.geometryFlipped = YES;
    CALayer *content = [[CALayer alloc] init];
    [root addSublayer:content];
    CALayer *layer = [[CALayer alloc] init];
    layer.cornerCurve = kCACornerCurveCircular;
    CGColorRef color = colorAt(0);
    layer.borderColor = color;
    CGColorRelease(color);
    [content addSublayer:layer];
    CALayer *bar = [[CALayer alloc] init];
    bar.masksToBounds = YES;
    bar.hidden = YES;
    [content addSublayer:bar];
    context.layer = root;
    commitChanges();
    uint64_t tags = (1ULL << 1) | (1ULL << 9);
    uint32_t wid = 0;
    // Type 3 is a window whose content is a CoreAnimation context.
    if (region && opaque) {
        SLSNewWindowWithOpaqueShapeAndContext(drawCid, 3, region, opaque, 13, &tags, -9999, -9999, 64, &wid, context);
    }
    if (region) CFRelease(region);
    if (opaque) CFRelease(opaque);
    if (!wid) {
        beginChanges();
        context.layer = nil;
        commitChanges();
        if ([context respondsToSelector:@selector(invalidate)]) {
            [context performSelector:@selector(invalidate)];
        }
        [bar release];
        [layer release];
        [content release];
        [root release];
        [context release];
        return false;
    }
    SLSSetWindowResolution(drawCid, wid, style.resolution);
    SLSSetWindowTags(drawCid, wid, &tags, 64);
    SLSSetWindowOpacity(drawCid, wid, false);
    CFIndex density = 0;
    CFNumberRef value = CFNumberCreate(NULL, kCFNumberCFIndexType, &density);
    CFStringRef key = CFStringCreateWithCString(NULL, "com.apple.WindowShadowDensity", kCFStringEncodingUTF8);
    const void *keys[] = { key };
    const void *values[] = { value };
    CFDictionaryRef shadow = CFDictionaryCreate(NULL, keys, values, 1,
        &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    SLSWindowSetShadowProperties(wid, shadow);
    CFRelease(shadow);
    CFRelease(key);
    CFRelease(value);
    ring->wid = wid;
    ring->context = context;
    ring->root = root;
    ring->content = content;
    ring->layer = layer;
    ring->bar = bar;
    ring->tabLayers = [[NSMutableArray alloc] init];
    ring->labels = [[NSMutableArray alloc] init];
    return true;
}

// Native full screen: the window covers its display, with nowhere to draw.
// Not so in Split View or below a camera housing: the ring's Space tells
// those (fullSpace). Active display bounds are cached briefly on the border
// queue to avoid querying CoreGraphics on every move/resize frame.
static CGRect cachedDisplayBounds[16];
static uint32_t cachedDisplayCount = 0;
static double cachedDisplayAt = -10.0;

static void refreshDisplayBounds(void) {
    double t = now();
    if (t - cachedDisplayAt < 1.0 && cachedDisplayCount > 0) return;
    CGDirectDisplayID displays[16];
    uint32_t count = 0;
    if (CGGetActiveDisplayList(16, displays, &count) != kCGErrorSuccess) return;
    for (uint32_t i = 0; i < count; i++) cachedDisplayBounds[i] = CGDisplayBounds(displays[i]);
    cachedDisplayCount = count;
    cachedDisplayAt = t;
}

static bool fillsDisplay(CGRect bounds) {
    refreshDisplayBounds();
    CGRect integral = CGRectIntegral(bounds);
    for (uint32_t i = 0; i < cachedDisplayCount; i++) {
        if (CGRectEqualToRect(integral, cachedDisplayBounds[i])) return true;
    }
    return false;
}

static void order(CFTypeRef t, Ring *ring) {
    bool show = !overview && !ring->hidden && !ring->fills && !ring->fullSpace && !ring->resizing;
    if (show) {
        int64_t level = 0;
        if (!seenLevel(ring->target, &level)) SLSGetWindowLevel(drawCid, ring->target, &level);
        SLSTransactionSetWindowLevel(t, ring->wid, (int)level);
        SLSTransactionOrderWindow(t, ring->wid, ORDER_ABOVE, ring->target);
    } else if (ring->shown) {
        SLSTransactionOrderWindow(t, ring->wid, ORDER_OUT, 0);
    }
    ring->shown = show;
}

// The ring's window is sized in steps, with room to spare: a window that
// resizes then mostly only resizes the layer, in a window that keeps its size.
// Reshaping a window on every frame of a resize makes WindowServer time out
// (thousands of times a minute, measured), hitching the whole screen.
#define STEP 200

static CGFloat stepUp(CGFloat length) {
    return (floor(length / STEP) + 2) * STEP;
}

// Puts the ring around its target's current bounds. `restack` also orders
// it just above the target, at the target's level. False if the target has
// no bounds (it has gone).
static bool place(Ring *ring, bool restack) {
    CGRect bounds = ring->preview;
    if (!ring->previewing && SLSGetWindowBounds(drawCid, ring->target, &bounds) != kCGErrorSuccess) return false;
    CGPoint margin = marginFor(ring);
    CGFloat pad = padding();
    CGRect frame = CGRectMake(bounds.origin.x - margin.x, bounds.origin.y - margin.y,
        bounds.size.width + 2 * margin.x, bounds.size.height + margin.y + pad);
    bool resize = !ring->drawn || ring->dirty || !CGSizeEqualToSize(bounds.size, ring->bounds.size)
        || !CGPointEqualToPoint(margin, ring->margin);
    ring->dirty = false;
    ring->margin = margin;
    ring->origin = frame.origin;
    // A new size for the window when the ring outgrows it, or it has grown
    // far bigger than the ring.
    CGSize need = frame.size, have = ring->canvas;
    bool reshape = !ring->drawn || need.width > have.width || need.height > have.height
        || have.width > need.width + 3 * STEP || have.height > need.height + 3 * STEP;
    bool fills = fillsDisplay(bounds);
    if (fills != ring->fills) restack = true;
    // Going in or out of full screen moves the target to another Space,
    // before Lua hears of it: follow it there.
    if (ring->drawn && !ring->previewing && (fills != ring->fills || ring->fullSpace)) {
        bool was = ring->fullSpace;
        joinTargetSpace(ring);
        if (ring->fullSpace != was) restack = true;
    }
    ring->fills = fills;
    ring->bounds = bounds;

    // A reshape, its new layout and the move go to the screen together:
    // without SLSDisableUpdate around them WindowServer times out part-way
    // through (51 timeouts in 150 resizes, measured, against 2 with it) and
    // can show the reshaped window before the ring is laid out in it.
    if (reshape) {
        SLSDisableUpdate(drawCid);
        ring->canvas = CGSizeMake(stepUp(need.width), stepUp(need.height));
        CGRect shape = { CGPointZero, ring->canvas };
        CFTypeRef region = NULL;
        CGSNewRegionWithRect(&shape, &region);
        SLSWindowFreezeWithOptions(drawCid, ring->wid, NULL);
        if (region) {
            SLSSetWindowShape(drawCid, ring->wid, frame.origin.x, frame.origin.y, region);
            CFRelease(region);
        }
        layout(ring);
        SLSWindowThaw(drawCid, ring->wid);
    } else if (resize) {
        layout(ring);
    }
    ring->drawn = true;

    CFTypeRef t = SLSTransactionCreate(drawCid);
    if (t) {
        SLSTransactionMoveWindowWithGroup(t, ring->wid, frame.origin);
        if (reshape) {
            CGAffineTransform transform = CGAffineTransformIdentity;
            transform.tx = -frame.origin.x;
            transform.ty = -frame.origin.y;
            SLSTransactionSetWindowTransform(t, ring->wid, 0, 0, transform);
        }
        if (restack) order(t, ring);
        SLSTransactionCommit(t, 0);
        CFRelease(t);
    }
    if (reshape) SLSReenableUpdate(drawCid);
    return true;
}

// Every ring back directly above its window, in one transaction.
static void restackAll(void) {
    CFTypeRef t = SLSTransactionCreate(drawCid);
    if (!t) return;
    for (int i = 0; i < ringCount; i++) {
        if (rings[i].target) order(t, &rings[i]);
    }
    SLSTransactionCommit(t, 0);
    CFRelease(t);
}

#define IDLE_RING_POOL 8

static void releaseRingWindow(Ring *ring) {
    SLSReleaseWindow(drawCid, ring->wid);
    if ([ring->context respondsToSelector:@selector(invalidate)]) {
        [ring->context performSelector:@selector(invalidate)];
    }
    [ring->mask release];
    [ring->tabLayers release];
    [ring->barMask release];
    [ring->labels release];
    [ring->bar release];
    [ring->layer release];
    [ring->content release];
    [ring->root release];
    [ring->context release];
}

static void freeRing(Ring *ring) {
    if (ring->shown) {
        CFTypeRef t = SLSTransactionCreate(drawCid);
        if (t) {
            SLSTransactionOrderWindow(t, ring->wid, ORDER_OUT, 0);
            SLSTransactionCommit(t, 0);
            CFRelease(t);
        }
    }
    if (ring->tabLayers.count > 0 || ring->content.mask || ring->bar.mask) {
        beginChanges();
        ring->content.mask = nil;
        ring->bar.mask = nil;
        ring->bar.hidden = YES;
        ring->shownFill = nil;
        trimBarLayers(ring, 0);
        commitChanges();
    }
    if (ring->mask) {
        [ring->mask release];
        ring->mask = nil;
    }
    if (ring->barMask) {
        [ring->barMask release];
        ring->barMask = nil;
    }
    ring->maskKey = 0;
    ring->target = 0;
    ring->shown = false;
    ring->previewing = false;
    ring->resizing = false;
}

// Releases excess idle WindowServer ring windows beyond IDLE_RING_POOL and
// compacts rings[] so ringCount shrinks back down after peak window counts.
static void trimIdleRings(void) {
    int idle = 0;
    for (int i = 0; i < ringCount; i++) {
        if (!rings[i].target) idle++;
    }
    if (idle <= IDLE_RING_POOL) return;
    int toDrop = idle - IDLE_RING_POOL;
    bool drop[MAX_RINGS] = { false };
    for (int i = ringCount - 1; i >= 0 && toDrop > 0; i--) {
        if (!rings[i].target) {
            drop[i] = true;
            toDrop--;
        }
    }
    beginChanges();
    for (int i = 0; i < ringCount; i++) {
        if (!drop[i]) continue;
        [rings[i].layer removeAllAnimations];
        for (CALayer *fill in rings[i].tabLayers) [fill removeAllAnimations];
        rings[i].content.mask = nil;
        [rings[i].content removeFromSuperlayer];
        rings[i].context.layer = nil;
    }
    commitChanges();
    int write = 0;
    for (int i = 0; i < ringCount; i++) {
        if (drop[i]) {
            releaseRingWindow(&rings[i]);
        } else {
            if (write != i) rings[write] = rings[i];
            write++;
        }
    }
    ringCount = write;
}

static Ring *newRing(uint32_t target) {
    Ring *ring = NULL;
    for (int i = 0; i < ringCount; i++) {
        if (!rings[i].target) {
            ring = &rings[i];
            break;
        }
    }
    if (!ring) {
        if (ringCount == MAX_RINGS) return NULL;
        Ring made;
        memset(&made, 0, sizeof(made));
        if (!makeWindow(&made)) return NULL;
        ring = &rings[ringCount++];
        *ring = made;
    }
    ring->target = target;
    ring->hidden = ring->fills = ring->fullSpace = ring->shown = ring->previewing = ring->resizing = false;
    ring->drawn = false;
    ring->from = ring->to = ring->tabFrom = target == active ? 1 : 0;
    ring->duration = ring->tabDuration = 0;
    beginChanges();
    CGColorRef color = colorAt(ring->to);
    [ring->layer removeAllAnimations];
    for (CALayer *fill in ring->tabLayers) [fill removeAllAnimations];
    ring->layer.borderColor = color;
    CGColorRelease(color);
    ring->content.mask = nil;
    ring->maskKey = 0;
    commitChanges();
    ring->radius = cornerRadius(target);
    joinTargetSpace(ring);
    if (!place(ring, true)) {
        freeRing(ring);
        return NULL;
    }
    return ring;
}

// ---------------------------------------------------------------------------
// Masks (experimental)
// ---------------------------------------------------------------------------
//
// With experimental.borderMask, each ring's layer gets a mask: its outline
// minus the outlines of the windows stacked above its target, so a ring
// no longer shows over a float, a panel or Spotlight covering its window.
// The rings stay CoreAnimation windows; only the mask changes.
//
// Each update reads the windows on screen once, front to back (the
// snapshot), and works out every ring's mask from it: everything before a
// ring's target in the snapshot is above it. A ring under a see-through
// window shows through it, dimmed: the mask is a layer of shapes, the
// uncovered parts at full alpha and each part under see-through windows at
// the product of how much shows through each.
//
// WindowServer only reports the windows asked about (see skylight.h), so
// with masks on every window in the snapshot is asked about too, and any
// window coming or going is a cue to update. Off, none of this runs: no
// snapshot, no notifications beyond the managed windows'.
//
// Limits: 256 eligible windows per snapshot, 32 overlapping occluders per
// ring and 16 transparency regions. A target missing from a truncated
// snapshot gets a fully hidden ring; excess occluders or region splits
// are skipped. Above-normal-level windows covering a display are skipped
// regardless of owner, as are Hammerspoon overlays and screen-saver levels.

static struct {
    bool on;
    bool showDrags;     // drags = "show": no masks while a drag is under way
    bool suspended;     // showDrags, and a drag is under way
} masks;

typedef struct {
    uint32_t wid;
    CGRect bounds;
    int32_t level;
    CGFloat alpha;
} Seen;

#define MAX_SEEN 256
static Seen seen[MAX_SEEN]; // front to back
static int seenCount = 0;
static bool snapshotTruncated = false;
static bool snapshotTaken = false; // `seen` is this update's

// Rules' `opacity` for windows that have one (Util.rulesFor), from set().
#define MAX_OPACITIES MAX_RINGS
static struct { uint32_t wid; CGFloat opacity; } opacities[MAX_OPACITIES];
static int opacityCount = 0;

// Corner radii of windows without rings, asked once each (ring-buffer eviction).
#define MAX_RADII 256
static struct { uint32_t wid; CGFloat radius; } radii[MAX_RADII];
static int radiusCount = 0;
static int radiusCursor = 0;

static CGFloat radiusOf(uint32_t wid) {
    Ring *ring = ringFor(wid);
    if (ring) return ring->radius;
    for (int i = 0; i < radiusCount; i++) {
        if (radii[i].wid == wid) return radii[i].radius;
    }
    int slot = radiusCount < MAX_RADII ? radiusCount++ : radiusCursor;
    if (radiusCount == MAX_RADII) radiusCursor = (radiusCursor + 1) % MAX_RADII;
    radii[slot].wid = wid;
    radii[slot].radius = cornerRadius(wid);
    return radii[slot].radius;
}

static bool isRingWindow(uint32_t wid) {
    for (int i = 0; i < ringCount; i++) {
        if (rings[i].wid == wid) return true;
    }
    return false;
}

// One of Hammerspoon's windows at a bar's click canvas frame, as Lua gave
// it: the invisible hs.canvas taking the bar's clicks (see groupbar.lua),
// which covers nothing. Matched by that frame, not the bar's position from
// its ring: while a group switches, the ring still has the window's parked
// bounds, and the canvas would mask the bar out.
static bool isBarCanvas(CGRect bounds) {
    for (int i = 0; i < MAX_BARS; i++) {
        if (!bars[i].target || CGRectIsEmpty(bars[i].hit)) continue;
        if (CGRectContainsRect(CGRectInset(bars[i].hit, -2, -2), bounds)) return true;
    }
    return false;
}

typedef struct {
    CGRect displayBounds[16];
    uint32_t displayCount;
    pid_t self;
} SnapshotScan;

static bool snapshotWindow(const Listed *w, void *context) {
    SnapshotScan *scan = context;
    if (w->alpha <= 0 || w->level >= kCGScreenSaverWindowLevel) return true;
    if (w->pid == scan->self && (w->level > 0 || isRingWindow(w->wid) || isBarCanvas(w->bounds))) return true;
    for (uint32_t d = 0; d < scan->displayCount && w->level > 0; d++) {
        if (CGRectContainsRect(w->bounds, scan->displayBounds[d])) return true;
    }
    if (seenCount == MAX_SEEN) {
        snapshotTruncated = true;
        return false;
    }
    seen[seenCount++] = (Seen){ w->wid, w->bounds, w->level, w->alpha };
    return true;
}

// The windows on screen, front to back, leaving out what covers nothing:
// the rings, Hammerspoon's own overlays (highlights, the HUD), invisible
// windows, the cursor's, and the windows the Dock and Notification Centre
// keep over whole displays (as hover.c).
static void takeSnapshot(void) {
    snapshotTaken = true;
    snapshotTruncated = false;
    seenCount = 0;
    SnapshotScan scan = { .self = getpid() };
    CGDirectDisplayID displays[16];
    if (CGGetActiveDisplayList(16, displays, &scan.displayCount) != kCGErrorSuccess) {
        scan.displayCount = 0;
    } else {
        for (uint32_t d = 0; d < scan.displayCount; d++) {
            scan.displayBounds[d] = CGDisplayBounds(displays[d]);
        }
        // Keep fillsDisplay()'s cache fresh for free.
        memcpy(cachedDisplayBounds, scan.displayBounds, sizeof(CGRect) * scan.displayCount);
        cachedDisplayCount = scan.displayCount;
        cachedDisplayAt = now();
    }
    listWindows(snapshotWindow, &scan);
}

// The window's level from this update's snapshot, saving a call per ring.
static bool seenLevel(uint32_t wid, int64_t *level) {
    if (!snapshotTaken) return false;
    for (int i = 0; i < seenCount; i++) {
        if (seen[i].wid == wid) {
            *level = seen[i].level;
            return true;
        }
    }
    return false;
}

// How much of a ring shows under the window: 0 if it's opaque. A rule's
// `opacity` wins over what the window reports.
static CGFloat showsThrough(const Seen *window) {
    for (int i = 0; i < opacityCount; i++) {
        if (opacities[i].wid == window->wid) return fmin(fmax(1 - opacities[i].opacity, 0), 1);
    }
    // Content that's see-through with the window's alpha at 1 (a terminal
    // background) can't be told from outside the app: SLSGetWindowOpacity
    // only answers for our own windows (#1). It counts as opaque.
    return window->alpha < 1 ? 1 - window->alpha : 0;
}

// A window above a ring's target, in the ring layer's coordinates.
typedef struct {
    CGRect rect;
    CGFloat radius;
    CGFloat shows; // how much of the ring shows under it
} Cover;

#define MAX_COVERS 32

// The windows above the ring's target that overlap the ring.
static int coversOf(Ring *ring, Cover *covers) {
    CGRect area = { ring->origin, ring->canvas };
    int target = -1;
    for (int i = 0; i < seenCount; i++) {
        if (seen[i].wid == ring->target) {
            target = i;
            break;
        }
    }
    // A target beyond the fixed snapshot limit has unknown occluders.
    // Hide its whole ring until it is in the snapshot, rather than draw
    // over windows that may cover it.
    if (target < 0 && snapshotTruncated) {
        covers[0] = (Cover){ (CGRect){ CGPointZero, area.size }, 0, 0 };
        return 1;
    }
    int count = 0;
    for (int i = 0; i < target && count < MAX_COVERS; i++) {
        CGRect rect = seen[i].bounds;
        // A window being dragged covers its drag's frame (as its ring does).
        Ring *other = ringFor(seen[i].wid);
        if (other && other->previewing) rect = other->preview;
        if (!CGRectIntersectsRect(rect, area)) continue;
        CGFloat shows = showsThrough(&seen[i]);
        if (shows >= 1) continue;
        covers[count++] = (Cover){ CGRectOffset(rect, -area.origin.x, -area.origin.y), radiusOf(seen[i].wid), shows };
    }
    return count;
}

static void hashBytes(uint64_t *h, const void *data, size_t len) {
    const unsigned char *p = (const unsigned char *)data;
    for (size_t i = 0; i < len; i++) *h = (*h ^ p[i]) * 1099511628211ULL;
}

// A key for what the mask is worked out from, to skip working out the
// same one again (most rings, most updates). Never 0.
static uint64_t maskKey(Ring *ring, const Cover *covers, int count) {
    uint64_t h = 1469598103934665603ULL;
    CGFloat vals[6] = {
        ring->margin.x, ring->margin.y,
        ring->bounds.size.width, ring->bounds.size.height,
        ring->canvas.width, ring->canvas.height,
    };
    hashBytes(&h, vals, sizeof(vals));
    for (int i = 0; i < count; i++) {
        CGFloat cv[6] = {
            covers[i].rect.origin.x, covers[i].rect.origin.y,
            covers[i].rect.size.width, covers[i].rect.size.height,
            covers[i].radius, covers[i].shows,
        };
        hashBytes(&h, cv, sizeof(cv));
    }
    return h ? h : 1;
}

static void addOutline(CGMutablePathRef path, const Cover *cover) {
    CGFloat r = fmax(0, fmin(cover->radius, fmin(cover->rect.size.width, cover->rect.size.height) / 2));
    CGPathAddRoundedRect(path, NULL, cover->rect, r, r);
}

static bool pathEmpty(CGPathRef path) {
    return !path || CGRectIsEmpty(CGPathGetPathBoundingBox(path));
}

// A part of the ring's layer, and how much of the ring shows there.
typedef struct {
    CGPathRef path;
    CGFloat shows;
} Piece;

#define MAX_PIECES 16

// The parts of `size` left uncovered or under see-through windows only
// (the caller releases them). Outlines are filled non-zero, so where
// windows overlap they still cover once: even-odd would show the ring
// again.
static int pieces(CGSize size, const Cover *covers, int count, Piece *out) API_AVAILABLE(macos(13.0)) {
    CGMutablePathRef opaque = CGPathCreateMutable();
    bool anyOpaque = false;
    for (int i = 0; i < count; i++) {
        if (covers[i].shows > 0) continue;
        addOutline(opaque, &covers[i]);
        anyOpaque = true;
    }
    CGPathRef whole = CGPathCreateWithRect((CGRect){ CGPointZero, size }, NULL);
    int n = 0;
    out[n++] = (Piece){ anyOpaque ? CGPathCreateCopyBySubtractingPath(whole, opaque, false) : CGPathRetain(whole), 1 };
    CGPathRelease(whole);
    CGPathRelease(opaque);
    // Each see-through window splits the parts it overlaps, so where
    // several overlap their shares multiply.
    for (int i = 0; i < count; i++) {
        if (covers[i].shows <= 0) continue;
        CGMutablePathRef outline = CGPathCreateMutable();
        addOutline(outline, &covers[i]);
        for (int j = 0, before = n; j < before && n < MAX_PIECES; j++) {
            if (pathEmpty(out[j].path)) continue;
            CGPathRef under = CGPathCreateCopyByIntersectingPath(out[j].path, outline, false);
            if (pathEmpty(under)) {
                CGPathRelease(under);
                continue;
            }
            CGPathRef rest = CGPathCreateCopyBySubtractingPath(out[j].path, outline, false);
            CGPathRelease(out[j].path);
            out[j].path = rest;
            out[n++] = (Piece){ under, out[j].shows * covers[i].shows };
        }
        CGPathRelease(outline);
    }
    return n;
}

// Gives the ring the mask for this update's snapshot (inside a transaction).
static void maskRing(Ring *ring) {
    Cover covers[MAX_COVERS];
    int count = ring->shown && !masks.suspended ? coversOf(ring, covers) : 0;
    uint64_t key = count ? maskKey(ring, covers, count) : 0;
    if (key == ring->maskKey) return;
    ring->maskKey = key;
    if (!count) {
        ring->content.mask = nil;
        return;
    }
    if (@available(macOS 13.0, *)) {
        Piece parts[MAX_PIECES];
        CGSize size = ring->canvas;
        int n = pieces(size, covers, count, parts);
        if (!ring->mask) ring->mask = [[CALayer alloc] init];
        ring->mask.frame = (CGRect){ CGPointZero, size };
        NSArray *old = ring->mask.sublayers;
        NSMutableArray *shapes = [NSMutableArray arrayWithCapacity:n];
        for (int i = 0; i < n; i++) {
            if (!pathEmpty(parts[i].path) && parts[i].shows > 0) {
                CAShapeLayer *shape = shapes.count < old.count ? old[shapes.count] : [CAShapeLayer layer];
                shape.frame = ring->mask.bounds;
                shape.path = parts[i].path;
                shape.fillColor = CGColorGetConstantColor(kCGColorBlack);
                shape.opacity = (float)parts[i].shows;
                [shapes addObject:shape];
            }
            CGPathRelease(parts[i].path);
        }
        // None at all: the ring is covered whole.
        ring->mask.sublayers = shapes;
        ring->content.mask = ring->mask;
    }
}

static bool pathOperations(void) {
    if (@available(macOS 13.0, *)) return true;
    return false;
}

static bool dragUnderWay(void) {
    for (int i = 0; i < ringCount; i++) {
        if (rings[i].target && rings[i].previewing) return true;
    }
    return false;
}

// Every ring's mask, in one transaction.
static void maskAll(void) {
    beginChanges();
    for (int i = 0; i < ringCount; i++) {
        if (rings[i].target) maskRing(&rings[i]);
    }
    commitChanges();
}

static void dropMasks(void) {
    beginChanges();
    for (int i = 0; i < ringCount; i++) {
        rings[i].content.mask = nil;
        rings[i].maskKey = 0;
    }
    commitChanges();
}

// The windows asked about: the managed ones from Lua (main thread), and
// with masks on, the rest of those on screen, from the snapshot (`extra`,
// under watchLock). `watchAsk` asks again on the main thread when `extra`
// changes; it exists only while masks are on.
#define MAX_WATCHED 512
static uint32_t managed[MAX_WATCHED];
static int managedCount = 0;
static os_unfair_lock watchLock = OS_UNFAIR_LOCK_INIT;
static uint32_t extra[MAX_SEEN];
static int extraCount = 0;
static dispatch_source_t watchAsk = NULL;
static uint32_t asked[MAX_SEEN]; // the queue's last `extra`, sorted
static int askedCount = 0;

static void requestWatch(void) {
    uint32_t wids[MAX_WATCHED + MAX_SEEN];
    int count = managedCount;
    memcpy(wids, managed, sizeof(uint32_t) * count);
    if (watchAsk) {
        os_unfair_lock_lock(&watchLock);
        for (int i = 0; i < extraCount; i++) {
            bool listed = false;
            for (int j = 0; j < managedCount && !listed; j++) listed = managed[j] == extra[i];
            if (!listed) wids[count++] = extra[i];
        }
        os_unfair_lock_unlock(&watchLock);
    }
    SLSRequestNotificationsForWindows(mainCid, wids, count);
}

static void onWatchAsk(void *unused) {
    (void)unused;
    requestWatch();
}

// Main thread, once masks are off on the queue (which then leaves it be).
// Cancelled on the main queue, its handler can't run after.
static void stopWatchAsk(void) {
    if (!watchAsk) return;
    dispatch_source_cancel(watchAsk);
    dispatch_release(watchAsk);
    watchAsk = NULL;
}

static int compareWids(const void *a, const void *b) {
    uint32_t x = *(const uint32_t *)a, y = *(const uint32_t *)b;
    return x < y ? -1 : x > y;
}

// After a snapshot: asks about windows that came on screen.
static void watchSeen(void) {
    uint32_t wids[MAX_SEEN];
    for (int i = 0; i < seenCount; i++) wids[i] = seen[i].wid;
    qsort(wids, seenCount, sizeof(uint32_t), compareWids);
    if (seenCount == askedCount && memcmp(wids, asked, sizeof(uint32_t) * seenCount) == 0) return;
    memcpy(asked, wids, sizeof(uint32_t) * seenCount);
    askedCount = seenCount;
    os_unfair_lock_lock(&watchLock);
    memcpy(extra, wids, sizeof(uint32_t) * seenCount);
    extraCount = seenCount;
    os_unfair_lock_unlock(&watchLock);
    if (watchAsk) dispatch_source_merge_data(watchAsk, 1);
}

// Around each update on the queue: the snapshot before its changes, and
// every ring's mask for where things ended up after. Nothing with masks off.
static void beginMasking(void) {
    if (!masks.on) return;
    masks.suspended = masks.showDrags && dragUnderWay();
    takeSnapshot();
}

static void finishMasking(void) {
    if (!masks.on) return;
    if (!snapshotTaken) takeSnapshot();
    masks.suspended = masks.showDrags && dragUnderWay();
    maskAll();
    watchSeen();
    snapshotTaken = false;
}

// ---------------------------------------------------------------------------
// System resizes
// ---------------------------------------------------------------------------
//
// A ring following a window the system is resizing (its edge or corner
// dragged) makes WindowServer time out on every frame, hitching the whole
// screen; JankyBorders' border does the same. So the ring is hidden while
// the button is down, and drawn at the window's final size once it's up.
// Our own drags don't count: their ring follows the drag's frames instead.

static dispatch_source_t releaseCheck = NULL;
static bool releaseCheckRunning = false;

static bool buttonHeld(void) {
    return CGEventSourceButtonState(kCGEventSourceStateCombinedSessionState, kCGMouseButtonLeft)
        || CGEventSourceButtonState(kCGEventSourceStateCombinedSessionState, kCGMouseButtonRight);
}

static void checkRelease(void *unused) {
    (void)unused;
    if (buttonHeld()) return;
    dispatch_suspend(releaseCheck);
    releaseCheckRunning = false;
    beginMasking();
    for (int i = 0; i < ringCount; i++) {
        Ring *ring = &rings[i];
        if (!ring->target || !ring->resizing) continue;
        ring->resizing = false;
        place(ring, true);
    }
    finishMasking();
}

// The target of `ring` changed size: true if the system is resizing it
// (the ring is then hidden until the button comes up).
static bool systemResizing(Ring *ring) {
    if (ring->resizing) return true;
    if (!buttonHeld()) return false;
    CGRect bounds;
    if (SLSGetWindowBounds(drawCid, ring->target, &bounds) != kCGErrorSuccess
        || CGSizeEqualToSize(bounds.size, ring->bounds.size)) {
        return false;
    }
    ring->resizing = true;
    CFTypeRef t = SLSTransactionCreate(drawCid);
    if (t) {
        order(t, ring);
        SLSTransactionCommit(t, 0);
        CFRelease(t);
    }
    if (!releaseCheck) {
        releaseCheck = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, queue);
        dispatch_source_set_timer(releaseCheck, DISPATCH_TIME_NOW, NSEC_PER_SEC / 33, NSEC_PER_SEC / 200);
        dispatch_source_set_event_handler_f(releaseCheck, checkRelease);
    }
    if (!releaseCheckRunning) {
        dispatch_resume(releaseCheck);
        releaseCheckRunning = true;
    }
    return true;
}

// ---------------------------------------------------------------------------
// Mission Control and Exposé
// ---------------------------------------------------------------------------

// Rings drawn by CoreAnimation show above everything, so they'd hang over
// Mission Control's and Exposé's thumbnails. Neither says when it's up (the
// Dock's accessibility notifications for it no longer come on macOS 27,
// where the WindowManager process draws it), but it's the only thing that
// puts WindowManager windows above level 14. Windows coming and
// going are the cue to look (one WindowServer query, ~0.2ms): every 0.1s
// for half a second after, since its windows are made before they're
// shown, and while it's up, since they're put away rather than closed.

static dispatch_source_t overviewCheck = NULL;
static bool overviewCheckRunning = false;
static atomic_bool overviewCheckQueued = false;
static int overviewFollowUps = 0; // checks left after the last cue

static pid_t cachedWmPid = 0;
static pid_t nonWmPids[16];
static int nonWmCursor = 0;

static bool isWindowManagerPid(pid_t pid) {
    if (pid <= 0) return false;
    if (pid == cachedWmPid) return true;
    for (int i = 0; i < 16; i++) {
        if (nonWmPids[i] == pid) return false;
    }
    char name[32];
    if (proc_name(pid, name, sizeof(name)) > 0 && strcmp(name, "WindowManager") == 0) {
        cachedWmPid = pid;
        return true;
    }
    nonWmPids[nonWmCursor] = pid;
    nonWmCursor = (nonWmCursor + 1) % 16;
    return false;
}

static bool findOverview(const Listed *w, void *context) {
    // 19 for Exposé and Mission Control, 17 for Mission Control's
    // thumbnails; its 14 backdrop lingers a second or two after it.
    if (w->level <= 14 || w->alpha <= 0) return true;
    if (!isWindowManagerPid(w->pid)) return true;
    *(bool *)context = true;
    return false;
}

static bool overviewShowing(void) {
    bool found = false;
    listWindows(findOverview, &found);
    return found;
}

static void checkOverview(void *unused) {
    (void)unused;
    if (atomic_exchange(&overviewCheckQueued, false)) overviewFollowUps = 5;
    else if (overviewFollowUps > 0) overviewFollowUps--;
    bool showing = overviewShowing();
    bool keepLooking = showing || overviewFollowUps > 0;
    if (keepLooking && !overviewCheckRunning) {
        if (!overviewCheck) {
            overviewCheck = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, queue);
            dispatch_source_set_timer(overviewCheck, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC / 10),
                NSEC_PER_SEC / 10, NSEC_PER_SEC / 100);
            dispatch_source_set_event_handler_f(overviewCheck, checkOverview);
        }
        dispatch_resume(overviewCheck);
        overviewCheckRunning = true;
    } else if (!keepLooking && overviewCheckRunning) {
        dispatch_suspend(overviewCheck);
        overviewCheckRunning = false;
    }
    if (showing == overview) return;
    overview = showing;
    beginMasking();
    // Back from it, each ring goes where its window is now.
    if (!showing) {
        for (int i = 0; i < ringCount; i++) {
            if (rings[i].target) place(&rings[i], false);
        }
    }
    restackAll();
    finishMasking();
}

static void noteCovering(void);

// A window was created or destroyed anywhere (main thread).
static void onWindowCreatedOrDestroyed(uint32_t event, void *data, size_t length, int cid) {
    (void)event;
    (void)data;
    (void)length;
    (void)cid;
    if (!pthread_main_np()) return;
    if (queue && !atomic_exchange(&overviewCheckQueued, true)) dispatch_async_f(queue, NULL, checkOverview);
    // It may cover a ring, or uncover one (watchAsk exists only with masks on).
    if (watchAsk) noteCovering();
}

// ---------------------------------------------------------------------------
// Blending between the colours
// ---------------------------------------------------------------------------

// Fades are stepped at this rate rather than drawn at the display's: each
// frame is a composite of the screen for WindowServer, and a smooth fade at
// 120Hz cost it about twice the CPU (measured).
#define FADE_RATE 60

// `steps` colours from `from` to `to` for a stepped fade: `color(mix)`
// gives each (retained).
static NSArray *fadeSteps(float from, float to, int steps, CGColorRef (^color)(float)) {
    NSMutableArray *values = [NSMutableArray arrayWithCapacity:steps];
    for (int i = 1; i <= steps; i++) {
        CGColorRef c = color(i == steps ? to : from + (to - from) * (float)i / steps);
        [values addObject:(id)c];
        CGColorRelease(c);
    }
    return values;
}

static void addFade(CALayer *layer, NSString *keyPath, NSArray *values, double duration) {
    CAKeyframeAnimation *fade = [CAKeyframeAnimation animationWithKeyPath:keyPath];
    fade.values = values;
    fade.calculationMode = kCAAnimationDiscrete;
    fade.duration = duration;
    [layer addAnimation:fade forKey:fadeKey];
}

// Fades the ring from how it looks now to `to` over `duration` seconds,
// and the group bar's shown tab, between its own colours, over
// `tabDuration`, in the same transaction.
static void blend(Ring *ring, float to, double duration, double tabDuration) {
    if (!ring) return;
    double t = now();
    float from = mixAt(ring, t), tabFrom = tabMixAt(ring, t);
    if (from == to && tabFrom == to && ring->to == to) return;
    ring->from = from;
    ring->tabFrom = tabFrom;
    ring->to = to;
    ring->start = ring->tabStart = t;
    ring->duration = duration;
    ring->tabDuration = tabDuration;
    beginChanges();
    [ring->layer removeAllAnimations];
    CGColorRef end = colorAt(to);
    ring->layer.borderColor = end;
    CGColorRelease(end);
    int steps = (int)ceil(duration * FADE_RATE);
    if (steps > 1) addFade(ring->layer, borderColorKey, fadeSteps(from, to, steps, ^(float mix) {
        return colorAt(mix);
    }), duration);
    CALayer *tab = ring->shownFill;
    Bar *bar = tab ? barFor(ring->target) : NULL;
    if (tab) {
        [tab removeAllAnimations];
        CGColorRef tabEnd = tabColorAt(bar, to);
        tab.backgroundColor = tabEnd;
        CGColorRelease(tabEnd);
        int tabSteps = (int)ceil(tabDuration * FADE_RATE);
        if (tabSteps > 1) addFade(tab, backgroundColorKey, fadeSteps(tabFrom, to, tabSteps, ^(float mix) {
            return tabColorAt(bar, mix);
        }), tabDuration);
    }
    commitChanges();
}

// ---------------------------------------------------------------------------
// WindowServer notifications
// ---------------------------------------------------------------------------

// Hide, unhide and close, on the queue, in the order they came.
static void handleEvent(uint32_t event, uint32_t wid) {
    Ring *ring = ringFor(wid);
    if (!ring) return;
    switch (event) {
    case SL_EVENT_WINDOW_HIDE:
        ring->hidden = true;
        place(ring, true);
        break;
    case SL_EVENT_WINDOW_UNHIDE:
        ring->hidden = false;
        place(ring, true);
        break;
    case SL_EVENT_WINDOW_CLOSE: {
        freeRing(ring);
        Bar *bar = barFor(wid);
        if (bar) freeBar(bar);
        trimIdleRings();
        break;
    }
    }
}

// What changed since the queue last looked, noted from the main thread (or
// drag.c's tap thread for previews). `notedLock` also guards `queue`
// against teardown so off-main previewRing() cannot dispatch to a freed queue.
#define MAX_NOTED 256
#define MAX_PREVIEWS 16
typedef struct {
    bool on;
    uint32_t wid;
    CGRect frame;
} PreviewNote;
static os_unfair_lock notedLock = OS_UNFAIR_LOCK_INIT;
static struct {
    uint32_t moved[MAX_NOTED]; // moved or resized, each once
    int movedCount;
    struct { uint32_t event, wid; } other[MAX_NOTED]; // hide, unhide, close
    int otherCount;
    bool restack;  // a window was restacked or changed level
    PreviewNote previews[MAX_PREVIEWS]; // latest per window
    int previewCount;
    bool queued;   // catchUp is on the queue
} noted;

static void catchUp(void *unused) {
    (void)unused;
    os_unfair_lock_lock(&notedLock);
    uint32_t moved[MAX_NOTED];
    struct { uint32_t event, wid; } other[MAX_NOTED];
    PreviewNote previews[MAX_PREVIEWS];
    int movedCount = noted.movedCount, otherCount = noted.otherCount, previewCount = noted.previewCount;
    bool restack = noted.restack;
    memcpy(moved, noted.moved, sizeof(uint32_t) * movedCount);
    memcpy(other, noted.other, sizeof(other[0]) * otherCount);
    memcpy(previews, noted.previews, sizeof(PreviewNote) * previewCount);
    noted.movedCount = noted.otherCount = noted.previewCount = 0;
    noted.restack = noted.queued = false;
    os_unfair_lock_unlock(&notedLock);

    // Whatever changed, any ring's mask may have: one snapshot for the
    // burst. Moves of windows without rings count only for this.
    beginMasking();
    for (int i = 0; i < otherCount; i++) handleEvent(other[i].event, other[i].wid);
    for (int i = 0; i < previewCount; i++) {
        Ring *ring = ringFor(previews[i].wid);
        if (ring) {
            ring->previewing = previews[i].on;
            ring->preview = previews[i].frame;
            place(ring, false);
        }
    }
    for (int i = 0; i < movedCount; i++) {
        Ring *ring = ringFor(moved[i]);
        // A previewing ring stays on the drag's frame.
        if (!ring || ring->previewing || systemResizing(ring)) continue;
        place(ring, false);
    }
    // Any window restacked may have landed between a ring and its window.
    if (restack) {
        restackAll();
    }
    finishMasking();
}

// A window came or went: an update for the masks alone.
static void noteCovering(void) {
    os_unfair_lock_lock(&notedLock);
    dispatch_queue_t q = queue;
    if (q && !noted.queued) {
        noted.queued = true;
        dispatch_async_f(q, NULL, catchUp);
    }
    os_unfair_lock_unlock(&notedLock);
}

// The RingPreview handed to drag.c (see preview.h).
static void previewRing(uint32_t wid, const CGRect *frame) {
    os_unfair_lock_lock(&notedLock);
    dispatch_queue_t q = queue;
    if (q) {
        int slot = -1;
        for (int i = 0; i < noted.previewCount; i++) {
            if (noted.previews[i].wid == wid) {
                slot = i;
                break;
            }
        }
        if (slot < 0 && noted.previewCount < MAX_PREVIEWS) slot = noted.previewCount++;
        if (slot >= 0) {
            noted.previews[slot].on = frame != NULL;
            noted.previews[slot].wid = wid;
            noted.previews[slot].frame = frame ? *frame : CGRectZero;
        }
        if (!noted.queued) {
            noted.queued = true;
            dispatch_async_f(q, NULL, catchUp);
        }
    }
    os_unfair_lock_unlock(&notedLock);
}

static void onWindowEvent(uint32_t event, void *data, size_t length, void *context) {
    (void)context;
    if (!data || length < sizeof(uint32_t)) return;
    uint32_t wid = *(uint32_t *)data;
    os_unfair_lock_lock(&notedLock);
    dispatch_queue_t q = queue;
    if (q) {
        if (event == SL_EVENT_WINDOW_REORDER || event == SL_EVENT_WINDOW_LEVEL) {
            noted.restack = true;
        } else if (event == SL_EVENT_WINDOW_MOVE || event == SL_EVENT_WINDOW_RESIZE) {
            bool listed = false;
            for (int i = 0; i < noted.movedCount; i++) {
                if (noted.moved[i] == wid) {
                    listed = true;
                    break;
                }
            }
            if (!listed && noted.movedCount < MAX_NOTED) noted.moved[noted.movedCount++] = wid;
        } else if (noted.otherCount < MAX_NOTED) {
            noted.other[noted.otherCount].event = event;
            noted.other[noted.otherCount].wid = wid;
            noted.otherCount++;
        }
        if (!noted.queued) {
            noted.queued = true;
            dispatch_async_f(q, NULL, catchUp);
        }
    }
    os_unfair_lock_unlock(&notedLock);
}

// Registered while a Lua state has the module loaded: Lua unloads the
// library when the state closes (reload), and SkyLight must not call into
// it after that.
static const uint32_t events[] = { SL_EVENT_WINDOW_CLOSE, SL_EVENT_WINDOW_MOVE, SL_EVENT_WINDOW_RESIZE,
    SL_EVENT_WINDOW_REORDER, SL_EVENT_WINDOW_LEVEL, SL_EVENT_WINDOW_UNHIDE, SL_EVENT_WINDOW_HIDE };
#define EVENT_COUNT (sizeof(events) / sizeof(events[0]))

// Only what was registered may be removed: SkyLight aborts otherwise.
static const uint32_t connectionEvents[] = { SL_EVENT_WINDOW_CREATE, SL_EVENT_WINDOW_DESTROY };
#define CONNECTION_EVENT_COUNT (sizeof(connectionEvents) / sizeof(connectionEvents[0]))
static bool notifyRegistered[EVENT_COUNT];
static bool connectionRegistered[CONNECTION_EVENT_COUNT];

static void registerEvents(bool on) {
    for (size_t i = 0; i < EVENT_COUNT; i++) {
        if (on && !notifyRegistered[i]) {
            notifyRegistered[i] = SLSRegisterNotifyProc((void *)onWindowEvent, events[i], NULL) == kCGErrorSuccess;
        } else if (!on && notifyRegistered[i]) {
            SLSRemoveNotifyProc((void *)onWindowEvent, events[i], NULL);
            notifyRegistered[i] = false;
        }
    }
    for (size_t i = 0; i < CONNECTION_EVENT_COUNT; i++) {
        if (on && !connectionRegistered[i]) {
            connectionRegistered[i] = SLSRegisterConnectionNotifyProc(mainCid, (void *)onWindowCreatedOrDestroyed,
                connectionEvents[i], NULL) == kCGErrorSuccess;
        } else if (!on && connectionRegistered[i]) {
            SLSRemoveConnectionNotifyProc(mainCid, (void *)onWindowCreatedOrDestroyed, connectionEvents[i], NULL);
            connectionRegistered[i] = false;
        }
    }
}


// ---------------------------------------------------------------------------
// Lua API
// ---------------------------------------------------------------------------

// The focused window as last told by Lua, for active() (main thread).
static uint32_t activeAsked = 0;

// set({wid, ...}, {[wid] = opacity} or nil): ring exactly these windows.
// The second lists the windows with an `opacity` rule, for the masks.
static int l_set(lua_State *L) {
    luaL_checktype(L, 1, LUA_TTABLE);
    registerEvents(true);
    int n = (int)luaL_len(L, 1);
    if (n > MAX_RINGS) n = MAX_RINGS;
    uint32_t *wids = calloc(n > 0 ? n : 1, sizeof(uint32_t));
    int count = 0;
    for (int i = 1; i <= n; i++) {
        lua_rawgeti(L, 1, i);
        uint32_t wid = (uint32_t)lua_tointeger(L, -1);
        lua_pop(L, 1);
        if (wid) wids[count++] = wid;
    }
    bool rules = lua_istable(L, 2);
    __typeof__(opacities[0]) *given = NULL;
    int givenCount = 0;
    if (rules) {
        given = calloc(MAX_OPACITIES, sizeof(given[0]));
        lua_pushnil(L);
        while (lua_next(L, 2)) {
            if (givenCount < MAX_OPACITIES && lua_isinteger(L, -2) && lua_isnumber(L, -1)) {
                given[givenCount].wid = (uint32_t)lua_tointeger(L, -2);
                given[givenCount].opacity = lua_tonumber(L, -1);
                givenCount++;
            }
            lua_pop(L, 1);
        }
    }
    dispatch_async(queue, ^{
        if (rules) {
            memcpy(opacities, given, sizeof(given[0]) * givenCount);
            opacityCount = givenCount;
            free(given);
        }
        beginMasking();
        bool keep[MAX_RINGS] = { false };
        for (int i = 0; i < count; i++) {
            Ring *ring = ringFor(wids[i]);
            if (!ring) ring = newRing(wids[i]);
            if (ring) keep[ring - rings] = true;
        }
        for (int i = 0; i < ringCount; i++) {
            if (rings[i].target && !keep[i]) freeRing(&rings[i]);
        }
        trimIdleRings();
        finishMasking();
        free(wids);
    });
    return 0;
}

// focus(wid or nil, duration, tabDuration): blend the focused window's ring
// to the active colour and the previous one's back, over `duration`
// seconds; their group bars' shown tabs over `tabDuration` (by default
// `duration`).
static int l_focus(lua_State *L) {
    uint32_t wid = (uint32_t)luaL_optinteger(L, 1, 0);
    double requested = luaL_optnumber(L, 2, 0);
    double requestedTab = luaL_optnumber(L, 3, requested);
    activeAsked = wid;
    dispatch_async(queue, ^{
        if (wid == active) return;
        double duration = requested, tabDuration = requestedTab;
        Ring *previous = ringFor(active);
        Ring *next = ringFor(wid);
        // A native tab taking over its window's place: no blend.
        if (previous && next && CGRectEqualToRect(previous->bounds, next->bounds)) duration = tabDuration = 0;
        active = wid;
        blend(previous, 0, duration, tabDuration);
        blend(next, 1, duration, tabDuration);
    });
    return 0;
}

// previewer(): the function a drag calls with its frames (see preview.h),
// as a light userdata for frames.dragBegin.
static int l_previewer(lua_State *L) {
    lua_pushlightuserdata(L, (void *)previewRing);
    return 1;
}

// watch({wid, ...}): the windows to hear about (see skylight.h). Restacks of
// any of them may put it between a ring and its window. With masks on, the
// rest of the windows on screen are asked about too.
static int l_watch(lua_State *L) {
    luaL_checktype(L, 1, LUA_TTABLE);
    registerEvents(true);
    managedCount = luaWindowIds(L, 1, managed, MAX_WATCHED);
    requestWatch();
    return 0;
}

// mask{ drags = "mask" | "show" } or mask(false):
// turns the masks (experimental.borderMask) on or off. Returns whether
// they're on: they need macOS 13's path operations.
static int l_mask(lua_State *L) {
    bool on = lua_toboolean(L, 1);
    bool showDrags = false;
    if (lua_istable(L, 1)) {
        lua_getfield(L, 1, "drags");
        showDrags = strcmp(luaL_optstring(L, -1, "mask"), "show") == 0;
        lua_pop(L, 1);
    }
    on = on && pathOperations();
    if (on && !watchAsk) {
        watchAsk = dispatch_source_create(DISPATCH_SOURCE_TYPE_DATA_OR, 0, 0, dispatch_get_main_queue());
        dispatch_source_set_event_handler_f(watchAsk, onWatchAsk);
        dispatch_resume(watchAsk);
    }
    dispatch_sync(queue, ^{
        masks.on = on;
        masks.showDrags = showDrags;
        askedCount = 0;
        if (on) finishMasking();
        else dropMasks();
    });
    // Off: back to asking about the managed windows only. The queue no
    // longer touches watchAsk.
    if (!on) {
        stopWatchAsk();
        os_unfair_lock_lock(&watchLock);
        extraCount = 0;
        os_unfair_lock_unlock(&watchLock);
        requestWatch();
    }
    lua_pushboolean(L, on);
    return 1;
}

// remask(): works every ring's mask out afresh from a new snapshot, as
// after a burst of changes, and waits for it (tests/performance.lua times
// it).
static int l_remask(lua_State *L) {
    (void)L;
    dispatch_sync(queue, ^{
        if (!masks.on) return;
        for (int i = 0; i < ringCount; i++) rings[i].maskKey = UINT64_MAX;
        finishMasking();
    });
    return 0;
}

// overview(): whether Mission Control or Exposé is taken to be up (the
// rings hidden), and whether WindowServer reports windows coming and going.
static int l_overview(lua_State *L) {
    __block bool up = false;
    dispatch_sync(queue, ^{ up = overview; });
    lua_pushboolean(L, up);
    lua_pushboolean(L, connectionRegistered[0] && connectionRegistered[1]);
    return 2;
}

// active(): the focused window, or nil.
static int l_active(lua_State *L) {
    if (activeAsked) lua_pushinteger(L, activeAsked);
    else lua_pushnil(L);
    return 1;
}

// bar(wid, spec or nil): the group bar above window `wid`, or none. spec =
// { titles = {...}, shown = n (from 1), above =, overlap =, outset =,
// inset =, gap =, radius =, drop =, padding =, offset =, tabs = bool,
// under = bool (the overlap shows only around the target's corners),
// font = name or nil (the menu-bar font), size =, text = {r, g, b, a},
// active = {r, g, b, a} or nil, inactive = ... (nil: the ring's),
// hit = {x, y, w, h}: the click canvas's screen frame }.
static CGFloat field(lua_State *L, const char *key, CGFloat fallback) {
    lua_getfield(L, 2, key);
    CGFloat v = luaL_optnumber(L, -1, fallback);
    lua_pop(L, 1);
    return v;
}

// spec[key] as {r, g, b, a} into `out`; false if it isn't given.
static bool readRGBA(lua_State *L, const char *key, CGFloat *out) {
    bool given = lua_getfield(L, 2, key) == LUA_TTABLE;
    for (int i = 0; given && i < 4; i++) {
        lua_rawgeti(L, -1, i + 1);
        out[i] = luaL_optnumber(L, -1, i == 3 ? 1 : 0);
        lua_pop(L, 1);
    }
    lua_pop(L, 1);
    return given;
}

static int l_bar(lua_State *L) {
    uint32_t wid = (uint32_t)luaL_checkinteger(L, 1);
    if (!wid) return 0;
    __block Bar next;
    memset(&next, 0, sizeof(next));
    bool on = lua_istable(L, 2);
    if (on) {
        next.target = wid;
        next.above = fmax(0, field(L, "above", 0));
        next.overlap = fmax(0, field(L, "overlap", 0));
        next.outset = fmax(0, field(L, "outset", 0));
        next.inset = fmax(0, field(L, "inset", 0));
        next.gap = fmax(0, field(L, "gap", 0));
        next.radius = fmax(0, field(L, "radius", 0));
        next.drop = fmax(0, field(L, "drop", 0));
        next.padding = fmax(0, field(L, "padding", 0));
        next.offset = fmax(0, field(L, "offset", 0));
        next.shown = (int)field(L, "shown", 1) - 1;
        lua_getfield(L, 2, "tabs");
        next.tabs = lua_toboolean(L, -1);
        lua_pop(L, 1);
        lua_getfield(L, 2, "under");
        next.under = lua_toboolean(L, -1);
        lua_pop(L, 1);
        CGFloat size = fmax(1, field(L, "size", 12));
        next.text[0] = next.text[1] = next.text[2] = next.text[3] = 1;
        if (lua_getfield(L, 2, "text") == LUA_TTABLE) {
            for (int i = 0; i < 4; i++) {
                lua_rawgeti(L, -1, i + 1);
                next.text[i] = luaL_optnumber(L, -1, 1);
                lua_pop(L, 1);
            }
        }
        lua_pop(L, 1);
        if (lua_getfield(L, 2, "hit") == LUA_TTABLE) {
            CGFloat r[4] = { 0 };
            for (int i = 0; i < 4; i++) {
                lua_rawgeti(L, -1, i + 1);
                r[i] = luaL_optnumber(L, -1, 0);
                lua_pop(L, 1);
            }
            next.hit = CGRectMake(r[0], r[1], r[2], r[3]);
        }
        lua_pop(L, 1);
        next.hasActive = readRGBA(L, "active", next.active);
        next.hasInactive = readRGBA(L, "inactive", next.inactive);
        // Allocate CoreText/Foundation objects after all Lua checks so a
        // Lua error cannot longjmp past their release.
        int titleCount = 0;
        if (lua_getfield(L, 2, "titles") == LUA_TTABLE) titleCount = (int)luaL_len(L, -1);
        lua_pop(L, 1);
        lua_getfield(L, 2, "font");
        const char *name = lua_tostring(L, -1);
        if (name) {
            CFStringRef font = CFStringCreateWithCString(NULL, name, kCFStringEncodingUTF8);
            if (font) {
                next.font = CTFontCreateWithName(font, size, NULL);
                CFRelease(font);
            }
        }
        if (!next.font) next.font = CTFontCreateUIFontForLanguage(kCTFontUIFontMenuItem, size, NULL);
        lua_pop(L, 1);
        NSMutableArray *titles = [[NSMutableArray alloc] init];
        if (lua_getfield(L, 2, "titles") == LUA_TTABLE) {
            for (int i = 1; i <= titleCount; i++) {
                lua_rawgeti(L, -1, i);
                const char *title = lua_tostring(L, -1);
                [titles addObject:[NSString stringWithUTF8String:title ? title : ""] ?: @""];
                lua_pop(L, 1);
            }
        }
        lua_pop(L, 1);
        next.titles = titles;
    }
    dispatch_async(queue, ^{
        Bar *bar = barFor(wid);
        if (bar) freeBar(bar);
        if (on) {
            for (int i = 0; i < MAX_BARS && !bar; i++) {
                if (!bars[i].target) bar = &bars[i];
            }
            if (bar) *bar = next;
            else freeBar(&next);
        }
        Ring *ring = ringFor(wid);
        if (ring) {
            ring->dirty = true;
            beginMasking();
            place(ring, false);
            finishMasking();
        }
    });
    return 0;
}

// flashError(wid): briefly shakes and flashes window `wid`'s ring red to
// signal a refused layout action (min-size / overlap rollback).
static int l_flashError(lua_State *L) {
    uint32_t wid = (uint32_t)luaL_checkinteger(L, 1);
    if (!wid || !queue) return 0;
    dispatch_async(queue, ^{
        Ring *ring = ringFor(wid);
        if (!ring || !ring->layer) return;
        CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
        CGFloat errRGBA[4] = { 0.95, 0.28, 0.28, 1.0 };
        CGColorRef red = CGColorCreate(cs, errRGBA);
        CGColorSpaceRelease(cs);

        beginChanges();
        CAKeyframeAnimation *shake = [CAKeyframeAnimation animationWithKeyPath:@"transform.translation.x"];
        shake.values = @[ @0.0, @(-8.0), @8.0, @(-5.0), @5.0, @(-2.0), @0.0 ];
        shake.duration = 0.34;
        shake.removedOnCompletion = YES;
        [ring->layer addAnimation:shake forKey:@"errorShake"];

        CAKeyframeAnimation *flash = [CAKeyframeAnimation animationWithKeyPath:@"borderColor"];
        CGColorRef base = ring->layer.borderColor;
        if (base) {
            flash.values = @[ (id)red, (id)red, (id)base ];
            flash.keyTimes = @[ @0.0, @0.65, @1.0 ];
            flash.duration = 0.48;
            flash.removedOnCompletion = YES;
            [ring->layer addAnimation:flash forKey:@"errorFlash"];
        }
        commitChanges();
        CGColorRelease(red);
    });
    return 0;
}

// title(wid, n, text): tab n's title (from 1) in window `wid`'s bar. Only
// that title is redrawn: no layout, no window changes, no mask snapshot.
static int l_title(lua_State *L) {
    uint32_t wid = (uint32_t)luaL_checkinteger(L, 1);
    int index = (int)luaL_checkinteger(L, 2) - 1;
    NSString *text = [[NSString alloc] initWithUTF8String:luaL_checkstring(L, 3)];
    if (!text) text = [@"" retain];
    dispatch_async(queue, ^{
        Bar *bar = barFor(wid);
        if (bar && index >= 0 && index < (int)bar->titles.count) {
            bar->titles[index] = text;
            Ring *ring = ringFor(wid);
            if (ring && index < (int)ring->labels.count) {
                beginChanges();
                ((CATextLayer *)ring->labels[index]).string = text;
                commitChanges();
            }
        }
        [text release];
    });
    return 0;
}

// The layers are taken apart in a transaction of their own, flushed,
// before anything is released: released mid-fade, outside a transaction,
// CoreAnimation kept their animations listed, and the next commit (the
// reloaded config's first rings) crashed on them (4 crash reports in a day of reloads).
static void releaseAll(void) {
    if (ringCount == 0) return;
    beginChanges();
    for (int i = 0; i < ringCount; i++) {
        [rings[i].layer removeAllAnimations];
        for (CALayer *fill in rings[i].tabLayers) [fill removeAllAnimations];
        rings[i].content.mask = nil;
        [rings[i].content removeFromSuperlayer];
        rings[i].context.layer = nil;
    }
    commitChanges();
    for (int i = 0; i < ringCount; i++) {
        freeRing(&rings[i]);
        releaseRingWindow(&rings[i]);
    }
    ringCount = 0;
}

static void readColor(lua_State *L, const char *key, CGFloat *out) {
    if (lua_getfield(L, 1, key) == LUA_TTABLE) {
        for (int i = 0; i < 4; i++) {
            lua_rawgeti(L, -1, i + 1);
            out[i] = luaL_optnumber(L, -1, i == 3 ? 1 : 0);
            lua_pop(L, 1);
        }
    }
    lua_pop(L, 1);
}

// style{ active = {r, g, b, a}, inactive = {r, g, b, a}, width =, radius =,
// resolution = }: drops the rings, for set() to draw them again.
static int l_style(lua_State *L) {
    luaL_checktype(L, 1, LUA_TTABLE);
    __block RingStyle next = style;
    readColor(L, "active", next.active);
    readColor(L, "inactive", next.inactive);
    lua_getfield(L, 1, "width");
    next.width = fmax(0, luaL_optnumber(L, -1, next.width));
    lua_getfield(L, 1, "radius");
    next.radius = fmax(0, luaL_optnumber(L, -1, next.radius));
    lua_getfield(L, 1, "resolution");
    next.resolution = fmax(1, luaL_optnumber(L, -1, next.resolution));
    lua_pop(L, 3);
    dispatch_sync(queue, ^{
        releaseAll();
        style = next;
    });
    return 0;
}

static int l_stop(lua_State *L) {
    (void)L;
    registerEvents(false);
    activeAsked = 0;
    managedCount = 0;
    os_unfair_lock_lock(&watchLock);
    extraCount = 0;
    os_unfair_lock_unlock(&watchLock);
    os_unfair_lock_lock(&notedLock);
    noted.movedCount = noted.otherCount = noted.previewCount = 0;
    noted.restack = false;
    os_unfair_lock_unlock(&notedLock);
    atomic_store(&overviewCheckQueued, false);
    dispatch_sync(queue, ^{
        if (overviewCheck && overviewCheckRunning) {
            dispatch_suspend(overviewCheck);
            overviewCheckRunning = false;
        }
        overviewFollowUps = 0;
        overview = false;
        masks.on = false;
        if (releaseCheck && releaseCheckRunning) {
            dispatch_suspend(releaseCheck);
            releaseCheckRunning = false;
        }
        releaseAll();
        for (int i = 0; i < MAX_BARS; i++) freeBar(&bars[i]);
        active = 0;
        opacityCount = radiusCount = radiusCursor = askedCount = seenCount = 0;
        snapshotTaken = snapshotTruncated = false;
    });
    stopWatchAsk();
    return 0;
}

// Collected with the Lua state (reload, quit), before Lua unloads the
// library: nothing may call into it afterwards, so the queue is drained.
static int l_gc(lua_State *L) {
    (void)L;
    registerEvents(false);
    // Clear `queue` under notedLock before draining so off-main previewRing()
    // cannot dispatch into a released queue during teardown.
    os_unfair_lock_lock(&notedLock);
    dispatch_queue_t q = queue;
    queue = NULL;
    noted.movedCount = noted.otherCount = noted.previewCount = 0;
    noted.restack = noted.queued = false;
    os_unfair_lock_unlock(&notedLock);
    if (q) {
        dispatch_sync(q, ^{
            if (overviewCheck) {
                dispatch_source_cancel(overviewCheck);
                if (!overviewCheckRunning) dispatch_resume(overviewCheck);
                dispatch_release(overviewCheck);
                overviewCheck = NULL;
                overviewCheckRunning = false;
            }
            overview = false;
            masks.on = false;
            if (releaseCheck) {
                dispatch_source_cancel(releaseCheck);
                if (!releaseCheckRunning) dispatch_resume(releaseCheck);
                dispatch_release(releaseCheck);
                releaseCheck = NULL;
                releaseCheckRunning = false;
            }
            releaseAll();
            for (int i = 0; i < MAX_BARS; i++) freeBar(&bars[i]);
        });
        // Cancel Mach port drains outside `q` so their cancel handlers run
        // on `q` and finish before SLSReleaseConnection closes the ports.
        stopDrain(&drains[0]);
        stopDrain(&drains[1]);
        dispatch_sync(q, ^{});
        dispatch_release(q);
    }
    stopWatchAsk(); // after masks.on went false on the queue
    SLSReleaseConnection(drawCid);
    if (listCid) SLSReleaseConnection(listCid);
    listCid = 0;
    return 0;
}

int luaopen_hyprspoon_native_border(lua_State *L) {
    const char *missing = loadSymbols();
    if (missing) return luaL_error(L, "hyprspoon.native.border: SkyLight has no %s", missing);

    if (!borderColorKey) {
        borderColorKey = [[NSString alloc] initWithUTF8String:"borderColor"];
        backgroundColorKey = [[NSString alloc] initWithUTF8String:"backgroundColor"];
        fadeKey = [[NSString alloc] initWithUTF8String:"fade"];
    }
    mainCid = SLSMainConnectionID();
    if (SLSNewConnection(0, &drawCid) != kCGErrorSuccess) return luaL_error(L, "hyprspoon.native.border: no WindowServer connection");
    // Each block drains its own autorelease pool (CoreAnimation's objects).
    queue = dispatch_queue_create("hyprspoon.border",
        dispatch_queue_attr_make_with_autorelease_frequency(DISPATCH_QUEUE_SERIAL, DISPATCH_AUTORELEASE_FREQUENCY_WORK_ITEM));
    startDrain(&drains[0]);
    // Without its query calls, window lists fall back to CGWindowList on
    // the main connection (see listCid).
    if (canListWindows() && SLSNewConnection(0, &listCid) == kCGErrorSuccess) startDrain(&drains[1]);
    else listCid = 0;
    ringCount = 0;
    active = activeAsked = 0;
    noted.movedCount = noted.otherCount = noted.previewCount = 0;
    noted.restack = noted.queued = false;
    memset(&masks, 0, sizeof(masks));
    snapshotTruncated = false;
    snapshotTaken = false;
    seenCount = opacityCount = radiusCount = radiusCursor = managedCount = extraCount = askedCount = 0;
    cachedDisplayCount = 0;
    cachedDisplayAt = -10.0;
    cachedWmPid = 0;
    memset(nonWmPids, 0, sizeof(nonWmPids));
    nonWmCursor = 0;
    registerEvents(true);

    static const luaL_Reg funcs[] = {
        { "set", l_set },
        { "focus", l_focus },
        { "active", l_active },
        { "bar", l_bar },
        { "title", l_title },
        { "flashError", l_flashError },
        { "overview", l_overview },
        { "watch", l_watch },
        { "previewer", l_previewer },
        { "mask", l_mask },
        { "remask", l_remask },
        { "style", l_style },
        { "stop", l_stop },
        { NULL, NULL },
    };
    luaL_newlib(L, funcs);

    // A sentinel whose finalizer cleans up with the state.
    lua_newuserdata(L, 1);
    lua_newtable(L);
    lua_pushcfunction(L, l_gc);
    lua_setfield(L, -2, "__gc");
    lua_setmetatable(L, -2);
    lua_setfield(L, -2, "_sentinel");
    return 1;
}
