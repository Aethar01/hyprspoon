// hyprspoon/native/standin.m: Floating window stand-in panels & zero-blink
// press tap (keeps floating windows visually on top of tiles without raising
// them on every focus change or stealing keyboard focus).
//
// Loaded by hyprspoon/standin.lua as hyprspoon.native.standin
// (build: make -C hyprspoon/native).
//
// Each managed floater that overlaps a tile gets a borderless non-activating
// floating NSPanel ordered in once at alpha 0 and toggled by alpha.
// - With Screen Recording granted, a dedicated background queue captures the
//   floater via SLSHWCaptureWindowList (capturing cleanly even when buried
//   behind tiles, without a persistent ScreenCaptureKit recording badge).
// - Without Screen Recording (or before the first capture lands), the panel
//   renders a clean frosted card with the app's icon, name, and window title.
// - Higher-stacked floaters cut out lower stand-ins via a CAShapeLayer even-odd
//   mask; clicks inside cut regions pass through to the window in front.
// - An active CGEventTap on a dedicated thread intercepts leftMouseDown over
//   tile-overlap zones and sets SLSSetWindowAlpha(..., 1.0) on warm stand-in
//   panels BEFORE passing the click to the tile's app (zero blink).
// - Clicking/scrolling on a shown stand-in notifies Lua (onTouch) to focus and
//   raise the real floater, confirm it is on top, hide the stand-in, and
//   re-post the event via repostClick().
//
// Compiled without ARC (matching border.m, slide.m, overview.m).

#import <AppKit/AppKit.h>
#import <CoreGraphics/CoreGraphics.h>
#import <CoreText/CoreText.h>
#import <Foundation/Foundation.h>
#import <QuartzCore/QuartzCore.h>
#include <dispatch/dispatch.h>
#include <dlfcn.h>
#include <mach/mach.h>
#include <math.h>
#include <os/lock.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#include "lauxlib.h"
#include "lua.h"
#include "luacall.h"
#include "skylight.h"

// Modules stay loaded over a reload (luaKeepLoaded), so a rebuilt one sits
// beside the old one: its classes need names of their own.
#ifdef HS_BUILD
#define HS_JOIN2(a, b) a##_##b
#define HS_JOIN(a, b) HS_JOIN2(a, b)
#define HSStandInView HS_JOIN(HSStandInViewBuild, HS_BUILD)
#define HSStandInPanel HS_JOIN(HSStandInPanelBuild, HS_BUILD)
#endif

// ---------------------------------------------------------------------------
// SkyLight dynamic symbols
// ---------------------------------------------------------------------------

static int (*sSLSMainConnectionID)(void) = NULL;
static CGError (*sSLSSetWindowAlpha)(int, uint32_t, float) = NULL;
static CFArrayRef (*sSLSHWCaptureWindowList)(int, uint32_t *, int, uint32_t) = NULL;
static CFTypeRef (*sSLSWindowQueryWindows)(int, CFArrayRef, uint32_t) = NULL;
static CFTypeRef (*sSLSWindowQueryResultCopyWindows)(CFTypeRef) = NULL;
static bool (*sSLSWindowIteratorAdvance)(CFTypeRef) = NULL;
static CFArrayRef (*sSLSWindowIteratorGetCornerRadii)(CFTypeRef) = NULL;
static CGError (*sSLSNewConnection)(int, int *) = NULL;
static CGError (*sSLSReleaseConnection)(int) = NULL;
static CGError (*sSLSGetEventPort)(int, mach_port_t *) = NULL;
static CGEventRef (*sSLEventCreateNextEvent)(int) = NULL;
static uint32_t (*sSLSWindowIteratorGetWindowID)(CFTypeRef) = NULL;
static int (*sSLSWindowIteratorGetPID)(CFTypeRef) = NULL;
static int (*sSLSWindowIteratorGetLevel)(CFTypeRef) = NULL;
static float (*sSLSWindowIteratorGetAlpha)(CFTypeRef) = NULL;
static CGRect (*sSLSWindowIteratorGetBounds)(CFTypeRef) = NULL;

static bool sSLLoaded = false;
static int sMainCid = 0;

static void ensureSkyLight(void) {
    if (sSLLoaded) return;
    sSLLoaded = true;
    slOpen();
    sSLSMainConnectionID = dlsym(RTLD_DEFAULT, "SLSMainConnectionID");
    sSLSSetWindowAlpha = dlsym(RTLD_DEFAULT, "SLSSetWindowAlpha");
    sSLSHWCaptureWindowList = dlsym(RTLD_DEFAULT, "SLSHWCaptureWindowList");
    sSLSWindowQueryWindows = dlsym(RTLD_DEFAULT, "SLSWindowQueryWindows");
    sSLSWindowQueryResultCopyWindows = dlsym(RTLD_DEFAULT, "SLSWindowQueryResultCopyWindows");
    sSLSWindowIteratorAdvance = dlsym(RTLD_DEFAULT, "SLSWindowIteratorAdvance");
    sSLSWindowIteratorGetCornerRadii = dlsym(RTLD_DEFAULT, "SLSWindowIteratorGetCornerRadii");
    sSLSNewConnection = dlsym(RTLD_DEFAULT, "SLSNewConnection");
    sSLSReleaseConnection = dlsym(RTLD_DEFAULT, "SLSReleaseConnection");
    sSLSGetEventPort = dlsym(RTLD_DEFAULT, "SLSGetEventPort");
    sSLEventCreateNextEvent = dlsym(RTLD_DEFAULT, "SLEventCreateNextEvent");
    sSLSWindowIteratorGetWindowID = dlsym(RTLD_DEFAULT, "SLSWindowIteratorGetWindowID");
    sSLSWindowIteratorGetPID = dlsym(RTLD_DEFAULT, "SLSWindowIteratorGetPID");
    sSLSWindowIteratorGetLevel = dlsym(RTLD_DEFAULT, "SLSWindowIteratorGetLevel");
    sSLSWindowIteratorGetAlpha = dlsym(RTLD_DEFAULT, "SLSWindowIteratorGetAlpha");
    sSLSWindowIteratorGetBounds = dlsym(RTLD_DEFAULT, "SLSWindowIteratorGetBounds");
    if (sSLSMainConnectionID) sMainCid = sSLSMainConnectionID();
}

static CGFloat primaryScreenHeight(void) {
    NSArray<NSScreen *> *screens = [NSScreen screens];
    if (screens.count == 0) return 0;
    return screens[0].frame.size.height;
}

static NSRect cgToAppKitRect(CGRect cg) {
    CGFloat h = primaryScreenHeight();
    return NSMakeRect(cg.origin.x, h - (cg.origin.y + cg.size.height), cg.size.width, cg.size.height);
}

static CGPoint appKitEventToCG(NSEvent *event, NSWindow *win) {
    NSPoint loc = event.locationInWindow;
    NSRect winFrame = win.frame;
    CGFloat screenX = winFrame.origin.x + loc.x;
    CGFloat screenY = winFrame.origin.y + loc.y;
    return CGPointMake(screenX, primaryScreenHeight() - screenY);
}

static CGFloat windowCornerRadius(uint32_t wid, CGFloat fallback) {
    ensureSkyLight();
    if (!sMainCid || !sSLSWindowQueryWindows || !sSLSWindowQueryResultCopyWindows
        || !sSLSWindowIteratorAdvance || !sSLSWindowIteratorGetCornerRadii || !wid) {
        return fallback;
    }
    CFArrayRef list = slWindowList(wid);
    CFTypeRef query = sSLSWindowQueryWindows(sMainCid, list, 0);
    CFRelease(list);
    if (!query) return fallback;
    CFTypeRef iter = sSLSWindowQueryResultCopyWindows(query);
    CFRelease(query);
    if (!iter) return fallback;
    CGFloat r = fallback;
    if (sSLSWindowIteratorAdvance(iter)) {
        CFArrayRef radii = sSLSWindowIteratorGetCornerRadii(iter);
        if (radii && CFArrayGetCount(radii) > 0) {
            CFNumberRef n = (CFNumberRef)CFArrayGetValueAtIndex(radii, 0);
            double v = 0;
            if (n && CFNumberGetValue(n, kCFNumberDoubleType, &v) && isfinite(v) && v >= 0) {
                r = (CGFloat)v;
            }
        }
    }
    CFRelease(iter);
    return r;
}

// ---------------------------------------------------------------------------
// Lua callbacks (main thread only)
// ---------------------------------------------------------------------------

static LuaCallback gOnTouch = LUA_CALLBACK_NONE;
static LuaCallback gOnPress = LUA_CALLBACK_NONE;
static atomic_bool gStopping = false;
// Goes up with every stop: blocks still waiting on the main queue belong to
// the run that queued them, and do nothing in a later one.
static atomic_uint gRun = 0;
static const int64_t STANDIN_EVENT_MARKER = 0x48535449; // 'HSTI'

// ---------------------------------------------------------------------------
// Cuts & StandInView / StandInPanel
// ---------------------------------------------------------------------------

typedef struct {
    CGRect rect; // global CG coordinates
    bool rounded;
} CutRect;

#define MAX_CUTS 32

@interface HSStandInView : NSView {
@public
    uint32_t _wid;
    CGRect _cgFrame;
    CGFloat _cornerRadius;
    CALayer *_contentLayer;
    CALayer *_imageLayer;
    CALayer *_cardLayer;
    CALayer *_iconLayer;
    CATextLayer *_appLabel;
    CATextLayer *_titleLabel;
    CAShapeLayer *_maskLayer;
    bool _hasPicture;
    bool _liveMode;
    int _cutCount;
    CutRect _cuts[MAX_CUTS];
}
- (void)configureCardWithApp:(NSString *)appName title:(NSString *)title icon:(NSImage *)icon accent:(const CGFloat[4])accent;
- (void)setLiveMode:(bool)live;
- (void)setImage:(CGImageRef)image;
- (void)applyCuts:(const CutRect *)cuts count:(int)count cornerRadius:(CGFloat)radius;
- (bool)isPointCutCG:(CGPoint)pt;
@end

@implementation HSStandInView

- (instancetype)initWithFrame:(NSRect)frame wid:(uint32_t)wid {
    self = [super initWithFrame:frame];
    if (!self) return nil;
    _wid = wid;
    _cornerRadius = 12.0;
    self.wantsLayer = YES;
    self.layer = [CALayer layer];
    self.layer.masksToBounds = NO;

    _contentLayer = [[CALayer layer] retain];
    _contentLayer.frame = self.bounds;
    _contentLayer.autoresizingMask = kCALayerWidthSizable | kCALayerHeightSizable;
    _contentLayer.cornerRadius = _cornerRadius;
    _contentLayer.masksToBounds = YES;
    [self.layer addSublayer:_contentLayer];

    _cardLayer = [[CALayer layer] retain];
    _cardLayer.frame = self.bounds;
    _cardLayer.autoresizingMask = kCALayerWidthSizable | kCALayerHeightSizable;
    CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGFloat bg[4] = { 0.14, 0.15, 0.18, 0.94 };
    CGColorRef bgColor = CGColorCreate(cs, bg);
    _cardLayer.backgroundColor = bgColor;
    CGColorRelease(bgColor);
    CGFloat border[4] = { 0.42, 0.60, 0.73, 0.85 };
    CGColorRef bColor = CGColorCreate(cs, border);
    _cardLayer.borderColor = bColor;
    _cardLayer.borderWidth = 1.5;
    _cardLayer.cornerRadius = _cornerRadius;
    CGColorRelease(bColor);
    CGColorSpaceRelease(cs);
    [_contentLayer addSublayer:_cardLayer];

    _iconLayer = [[CALayer layer] retain];
    _iconLayer.contentsGravity = kCAGravityResizeAspect;
    [_cardLayer addSublayer:_iconLayer];

    _appLabel = [[CATextLayer layer] retain];
    _appLabel.alignmentMode = kCAAlignmentCenter;
    _appLabel.truncationMode = kCATruncationEnd;
    _appLabel.fontSize = 14.0;
    _appLabel.contentsScale = NSScreen.mainScreen ? NSScreen.mainScreen.backingScaleFactor : 2.0;
    [_cardLayer addSublayer:_appLabel];

    _titleLabel = [[CATextLayer layer] retain];
    _titleLabel.alignmentMode = kCAAlignmentCenter;
    _titleLabel.truncationMode = kCATruncationEnd;
    _titleLabel.fontSize = 12.0;
    _titleLabel.contentsScale = _appLabel.contentsScale;
    [_cardLayer addSublayer:_titleLabel];

    _imageLayer = [[CALayer layer] retain];
    _imageLayer.frame = self.bounds;
    _imageLayer.autoresizingMask = kCALayerWidthSizable | kCALayerHeightSizable;
    _imageLayer.contentsGravity = kCAGravityResize;
    _imageLayer.hidden = YES;
    [_contentLayer addSublayer:_imageLayer];

    return self;
}

- (void)dealloc {
    [_maskLayer release];
    [_imageLayer release];
    [_titleLabel release];
    [_appLabel release];
    [_iconLayer release];
    [_cardLayer release];
    [_contentLayer release];
    [super dealloc];
}

- (void)layout {
    [super layout];
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    CGRect b = self.bounds;
    _contentLayer.frame = b;
    _cardLayer.frame = b;
    _imageLayer.frame = b;
    _contentLayer.cornerRadius = _cornerRadius;
    _cardLayer.cornerRadius = _cornerRadius;

    CGFloat iconSize = fmin(56.0, fmin(b.size.width * 0.3, b.size.height * 0.35));
    iconSize = fmax(24.0, iconSize);
    CGFloat cx = b.size.width * 0.5;
    CGFloat cy = b.size.height * 0.5;
    _iconLayer.frame = CGRectMake(cx - iconSize * 0.5, cy + 6.0, iconSize, iconSize);
    CGFloat textW = fmax(40.0, b.size.width - 24.0);
    _appLabel.frame = CGRectMake(12.0, cy - 18.0, textW, 20.0);
    _titleLabel.frame = CGRectMake(12.0, cy - 38.0, textW, 18.0);
    [CATransaction commit];
}

- (void)configureCardWithApp:(NSString *)appName title:(NSString *)title icon:(NSImage *)icon accent:(const CGFloat[4])accent {
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    if (accent) {
        CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
        CGColorRef c = CGColorCreate(cs, accent);
        _cardLayer.borderColor = c;
        CGColorRelease(c);
        CGColorSpaceRelease(cs);
    }
    CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGFloat white[4] = { 0.95, 0.96, 0.98, 0.95 };
    CGFloat muted[4] = { 0.72, 0.75, 0.80, 0.85 };
    CGColorRef wc = CGColorCreate(cs, white);
    CGColorRef mc = CGColorCreate(cs, muted);
    _appLabel.foregroundColor = wc;
    _titleLabel.foregroundColor = mc;
    CGColorRelease(wc);
    CGColorRelease(mc);
    CGColorSpaceRelease(cs);

    _appLabel.string = appName ?: @"";
    _titleLabel.string = (title && title.length > 0 && ![title isEqualToString:appName]) ? title : @"";
    if (icon) {
        CGImageRef cgIcon = [icon CGImageForProposedRect:NULL context:nil hints:nil];
        _iconLayer.contents = (id)cgIcon;
    } else {
        _iconLayer.contents = nil;
    }
    [self setNeedsLayout:YES];
    [CATransaction commit];
}

- (void)setLiveMode:(bool)live {
    _liveMode = live;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    bool showPic = _liveMode && _hasPicture;
    _imageLayer.hidden = !showPic;
    _cardLayer.hidden = showPic;
    [CATransaction commit];
}

- (void)setImage:(CGImageRef)image {
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    if (image) {
        _imageLayer.contents = (id)image;
        _hasPicture = true;
    } else {
        _imageLayer.contents = nil;
        _hasPicture = false;
    }
    bool showPic = _liveMode && _hasPicture;
    _imageLayer.hidden = !showPic;
    _cardLayer.hidden = showPic;
    [CATransaction commit];
}

- (void)applyCuts:(const CutRect *)cuts count:(int)count cornerRadius:(CGFloat)radius {
    if (count > MAX_CUTS) count = MAX_CUTS;
    _cutCount = count;
    if (count > 0 && cuts) memcpy(_cuts, cuts, sizeof(CutRect) * (size_t)count);

    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    if (count <= 0) {
        _contentLayer.mask = nil;
    } else {
        CGRect bounds = self.bounds;
        CGMutablePathRef path = CGPathCreateMutable();
        CGPathAddRect(path, NULL, bounds);
        for (int i = 0; i < count; i++) {
            // Convert global CG rect to layer-local AppKit (y-up) rect.
            CGRect cr = _cuts[i].rect;
            CGFloat lx = cr.origin.x - _cgFrame.origin.x;
            CGFloat lyFromTop = cr.origin.y - _cgFrame.origin.y;
            CGFloat ly = bounds.size.height - (lyFromTop + cr.size.height);
            CGRect local = CGRectMake(lx, ly, cr.size.width, cr.size.height);
            CGRect clipped = CGRectIntersection(bounds, local);
            if (CGRectIsEmpty(clipped)) continue;
            if (_cuts[i].rounded && radius > 0) {
                CGFloat r = fmin(radius, fmin(local.size.width * 0.5, local.size.height * 0.5));
                CGPathAddRoundedRect(path, NULL, local, r, r);
            } else {
                CGPathAddRect(path, NULL, local);
            }
        }
        if (!_maskLayer) {
            _maskLayer = [[CAShapeLayer layer] retain];
            _maskLayer.fillRule = kCAFillRuleEvenOdd;
        }
        _maskLayer.frame = bounds;
        _maskLayer.path = path;
        CGPathRelease(path);
        _contentLayer.mask = _maskLayer;
    }
    [CATransaction commit];
}

- (bool)isPointCutCG:(CGPoint)pt {
    for (int i = 0; i < _cutCount; i++) {
        if (CGRectContainsPoint(_cuts[i].rect, pt)) return true;
    }
    return false;
}

- (NSView *)hitTest:(NSPoint)point {
    if (self.window.alphaValue <= 0.01) return nil;
    NSRect wf = self.window.frame;
    CGPoint cg = CGPointMake(wf.origin.x + point.x, primaryScreenHeight() - (wf.origin.y + point.y));
    if ([self isPointCutCG:cg]) return nil;
    return [super hitTest:point];
}

- (void)emitTouch:(const char *)kind event:(NSEvent *)event {
    CGPoint cg = appKitEventToCG(event, self.window);
    if ([self isPointCutCG:cg]) return;
    if (luaCallbackPush(&gOnTouch)) {
        lua_pushinteger(gOnTouch.L, (lua_Integer)_wid);
        lua_pushstring(gOnTouch.L, kind);
        lua_pushnumber(gOnTouch.L, cg.x);
        lua_pushnumber(gOnTouch.L, cg.y);
        luaCallbackCall(&gOnTouch, 4);
    }
}

- (void)mouseDown:(NSEvent *)event {
    [self emitTouch:"click" event:event];
}

- (void)rightMouseDown:(NSEvent *)event {
    [self emitTouch:"rightClick" event:event];
}

- (void)scrollWheel:(NSEvent *)event {
    [self emitTouch:"scroll" event:event];
}

@end

@interface HSStandInPanel : NSPanel
@end

@implementation HSStandInPanel
- (BOOL)canBecomeKeyWindow { return NO; }
- (BOOL)canBecomeMainWindow { return NO; }
@end

// ---------------------------------------------------------------------------
// Entry registry (main thread) + background capture queue
// ---------------------------------------------------------------------------

typedef struct {
    uint32_t wid;
    pid_t pid;
    uint32_t panelWid;
    HSStandInPanel *panel;
    HSStandInView *view;
    CGRect cgFrame;
    bool shown;
    bool live;
    bool streaming;
    uint64_t captureGen;
} Entry;

#define MAX_ENTRIES 64
static Entry gEntries[MAX_ENTRIES];
static int gEntryCount = 0;

static dispatch_queue_t gCaptureQueue = NULL;
static dispatch_source_t gCaptureTimer = NULL;
static bool gCaptureTimerRunning = false;

static Entry *findEntry(uint32_t wid) {
    for (int i = 0; i < gEntryCount; i++) {
        if (gEntries[i].wid == wid) return &gEntries[i];
    }
    return NULL;
}

static void captureOneAsync(uint32_t wid, uint64_t gen) {
    ensureSkyLight();
    if (!gCaptureQueue || !sMainCid || !sSLSHWCaptureWindowList || atomic_load(&gStopping)) return;
    if (!CGPreflightScreenCaptureAccess()) return;
    unsigned run = atomic_load(&gRun);
    dispatch_async(gCaptureQueue, ^{
        if (atomic_load(&gStopping)) return;
        uint32_t id = wid;
        // 1 << 9 = nominal resolution; 0 = native Retina crispness for static floaters.
        CFArrayRef arr = sSLSHWCaptureWindowList(sMainCid, &id, 1, 0);
        CGImageRef img = NULL;
        if (arr && CFArrayGetCount(arr) > 0) {
            img = (CGImageRef)CFRetain(CFArrayGetValueAtIndex(arr, 0));
        }
        if (arr) CFRelease(arr);
        if (!img) return;
        dispatch_async(dispatch_get_main_queue(), ^{
            if (!atomic_load(&gStopping) && atomic_load(&gRun) == run) {
                Entry *e = findEntry(wid);
                if (e && e->captureGen == gen && e->view) {
                    [e->view setImage:img];
                }
            }
            CGImageRelease(img);
        });
    });
}

static void syncCaptureTimer(void) {
    bool anyStreaming = false;
    for (int i = 0; i < gEntryCount; i++) {
        if (gEntries[i].streaming) { anyStreaming = true; break; }
    }
    if (anyStreaming && !gCaptureTimer && !atomic_load(&gStopping)) {
        gCaptureTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
        // Refresh warm/shown stand-in pictures at ~3 Hz (very low CPU, keeps
        // covered floaters fresh without ScreenCaptureKit's recording badge).
        dispatch_source_set_timer(gCaptureTimer,
            dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.33 * NSEC_PER_SEC)),
            (uint64_t)(0.33 * NSEC_PER_SEC),
            (uint64_t)(0.05 * NSEC_PER_SEC));
        dispatch_source_set_event_handler(gCaptureTimer, ^{
            if (atomic_load(&gStopping)) return;
            for (int i = 0; i < gEntryCount; i++) {
                if (gEntries[i].streaming) {
                    captureOneAsync(gEntries[i].wid, gEntries[i].captureGen);
                }
            }
        });
        dispatch_resume(gCaptureTimer);
        gCaptureTimerRunning = true;
    } else if (!anyStreaming && gCaptureTimer) {
        dispatch_source_cancel(gCaptureTimer);
        if (!gCaptureTimerRunning) dispatch_resume(gCaptureTimer);
        dispatch_release(gCaptureTimer);
        gCaptureTimer = NULL;
        gCaptureTimerRunning = false;
    }
}

static void destroyEntryAt(int idx) {
    Entry *e = &gEntries[idx];
    e->captureGen++;
    e->streaming = false;
    if (e->panel) {
        [e->panel orderOut:nil];
        [e->panel release];
        e->panel = nil;
    }
    if (e->view) {
        [e->view release];
        e->view = nil;
    }
    gEntries[idx] = gEntries[--gEntryCount];
    syncCaptureTimer();
}

// ---------------------------------------------------------------------------
// Dedicated-thread active press tap (zero-blink stand-in reveal on tile click)
// ---------------------------------------------------------------------------

typedef struct {
    uint32_t floaterWid;
    uint32_t panelWid;
} ZonePanel;

typedef struct {
    uint32_t tileID;
    CGRect tileFrame;
    int panelCount;
    ZonePanel panels[16];
} PressZone;

#define MAX_ZONES 64
static os_unfair_lock gZonesLock = OS_UNFAIR_LOCK_INIT;
static PressZone gZones[MAX_ZONES];
static int gZoneCount = 0;
static uint32_t gFloaterIDs[MAX_ENTRIES];
static int gFloaterIDCount = 0;

static pthread_t gTapThread;
static bool gTapThreadRunning = false;
static CFRunLoopRef gTapLoop = NULL;
static CFMachPortRef gTapPort = NULL;
static CFRunLoopSourceRef gTapSource = NULL;
static atomic_bool gTapQuit = false;

static bool isKnownFloaterLocked(uint32_t wid) {
    for (int i = 0; i < gFloaterIDCount; i++) {
        if (gFloaterIDs[i] == wid) return true;
    }
    return false;
}

// ---------------------------------------------------------------------------
// Which window a press lands on
// ---------------------------------------------------------------------------
//
// The tap holds the click up until its callback returns, and a window list
// can take half a second while WindowServer is busy (see listCid in
// border.m). So it's asked for on a queue, over a connection of our own with
// no CoreAnimation transactions to wait for, and the tap waits PRESS_WAIT at
// most: past that the click goes on as if nothing covered the tile, and the
// stand-in shows a moment later, from the focus change.

#define PRESS_WAIT 0.025

typedef struct {
    CGPoint point;
    uint32_t hit;                      // topmost window under the point, not ours
    uint32_t floaters[MAX_ENTRIES];    // managed floaters on screen
    int floaterCount;
    dispatch_semaphore_t done;
    atomic_int holders;                // the tap and the queue: the last frees it
} Press;

static dispatch_queue_t gListQueue = NULL; // owns gListCid's calls and its drain
static int gListCid = 0;
static dispatch_source_t gListDrain = NULL;
static mach_port_t gListPort = MACH_PORT_NULL;

// Unread events would fill the connection up until WindowServer stalls on it.
static void drainList(void *unused) {
    (void)unused;
    struct {
        mach_msg_header_t header;
        char body[4096];
    } message;
    for (;;) {
        mach_msg_return_t r = mach_msg(&message.header, MACH_RCV_MSG | MACH_RCV_TIMEOUT, 0, sizeof(message),
            gListPort, 0, MACH_PORT_NULL);
        if (r == MACH_MSG_SUCCESS) mach_msg_destroy(&message.header);
        else if (r != MACH_RCV_TOO_LARGE) break;
    }
    CGEventRef event;
    while ((event = sSLEventCreateNextEvent(gListCid))) CFRelease(event);
}

static void openList(void) {
    ensureSkyLight();
    if (gListQueue) return;
    gListQueue = dispatch_queue_create("hyprspoon.standin.list",
        dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, 0));
    if (!(sSLSNewConnection && sSLSReleaseConnection && sSLSGetEventPort && sSLEventCreateNextEvent
            && sSLSWindowQueryWindows && sSLSWindowQueryResultCopyWindows && sSLSWindowIteratorAdvance
            && sSLSWindowIteratorGetWindowID && sSLSWindowIteratorGetPID && sSLSWindowIteratorGetLevel
            && sSLSWindowIteratorGetAlpha && sSLSWindowIteratorGetBounds)) {
        return; // CGWindowList instead
    }
    if (sSLSNewConnection(0, &gListCid) != kCGErrorSuccess) {
        gListCid = 0;
        return;
    }
    gListPort = MACH_PORT_NULL;
    if (sSLSGetEventPort(gListCid, &gListPort) != kCGErrorSuccess || gListPort == MACH_PORT_NULL) {
        sSLSReleaseConnection(gListCid);
        gListCid = 0;
        return;
    }
    gListDrain = dispatch_source_create(DISPATCH_SOURCE_TYPE_MACH_RECV, gListPort, 0, gListQueue);
    dispatch_source_set_event_handler_f(gListDrain, drainList);
    dispatch_resume(gListDrain);
    dispatch_async_f(gListQueue, NULL, drainList);
}

// After the tap's thread has gone: nothing asks any more.
static void closeList(void) {
    if (gListDrain) {
        dispatch_semaphore_t done = dispatch_semaphore_create(0);
        dispatch_source_set_cancel_handler(gListDrain, ^{ dispatch_semaphore_signal(done); });
        dispatch_source_cancel(gListDrain);
        dispatch_semaphore_wait(done, DISPATCH_TIME_FOREVER);
        dispatch_release(done);
        dispatch_release(gListDrain);
        gListDrain = NULL;
    }
    if (gListQueue) {
        dispatch_sync(gListQueue, ^{});
        dispatch_release(gListQueue);
        gListQueue = NULL;
    }
    if (gListCid) sSLSReleaseConnection(gListCid);
    gListCid = 0;
}

static void dropPress(Press *p) {
    if (atomic_fetch_sub(&p->holders, 1) != 1) return;
    dispatch_release(p->done);
    free(p);
}

// One window of the list, front to back.
static void pressWindow(Press *p, pid_t self, uint32_t wid, pid_t pid, int level, double alpha, CGRect bounds) {
    if (!wid || alpha <= 0.01) return;
    if (p->floaterCount < MAX_ENTRIES) {
        os_unfair_lock_lock(&gZonesLock);
        bool known = isKnownFloaterLocked(wid);
        os_unfair_lock_unlock(&gZonesLock);
        if (known) p->floaters[p->floaterCount++] = wid;
    }
    if (!p->hit && pid != self && level >= 0 && level <= 8 && CGRectContainsPoint(bounds, p->point)) {
        p->hit = wid;
    }
}

static void findPress(void *context) {
    Press *p = context;
    pid_t self = getpid();
    if (gListCid) {
        CFTypeRef query = sSLSWindowQueryWindows(gListCid, NULL, 0);
        CFTypeRef it = query ? sSLSWindowQueryResultCopyWindows(query) : NULL;
        while (it && sSLSWindowIteratorAdvance(it)) {
            int level = sSLSWindowIteratorGetLevel(it);
            if (level < kCGBackstopMenuLevel) break; // the desktop's, behind everything
            pressWindow(p, self, sSLSWindowIteratorGetWindowID(it), sSLSWindowIteratorGetPID(it), level,
                sSLSWindowIteratorGetAlpha(it), sSLSWindowIteratorGetBounds(it));
        }
        if (it) CFRelease(it);
        if (query) CFRelease(query);
    } else {
        CFArrayRef list = CGWindowListCopyWindowInfo(
            kCGWindowListOptionOnScreenOnly | kCGWindowListExcludeDesktopElements, kCGNullWindowID);
        for (CFIndex i = 0; list && i < CFArrayGetCount(list); i++) {
            CFDictionaryRef info = CFArrayGetValueAtIndex(list, i);
            int32_t wid = 0, pid = 0, level = 0;
            double alpha = 1;
            CGRect bounds;
            CFNumberRef n = CFDictionaryGetValue(info, kCGWindowNumber);
            if (n) CFNumberGetValue(n, kCFNumberSInt32Type, &wid);
            if ((n = CFDictionaryGetValue(info, kCGWindowOwnerPID))) CFNumberGetValue(n, kCFNumberSInt32Type, &pid);
            if ((n = CFDictionaryGetValue(info, kCGWindowLayer))) CFNumberGetValue(n, kCFNumberSInt32Type, &level);
            if ((n = CFDictionaryGetValue(info, kCGWindowAlpha))) CFNumberGetValue(n, kCFNumberDoubleType, &alpha);
            CFDictionaryRef b = CFDictionaryGetValue(info, kCGWindowBounds);
            if (!b || !CGRectMakeWithDictionaryRepresentation(b, &bounds)) continue;
            pressWindow(p, self, (uint32_t)wid, pid, level, alpha, bounds);
        }
        if (list) CFRelease(list);
    }
    dispatch_semaphore_signal(p->done);
    dropPress(p);
}

static CGEventRef pressTapCallback(CGEventTapProxy proxy, CGEventType type, CGEventRef event, void *ctx) {
    (void)proxy;
    (void)ctx;
    if (type == kCGEventTapDisabledByTimeout || type == kCGEventTapDisabledByUserInput) {
        if (gTapPort && !atomic_load(&gTapQuit)) CGEventTapEnable(gTapPort, true);
        return event;
    }
    if (type != kCGEventLeftMouseDown) return event;
    // Ignore our own re-posted hand-off clicks.
    if (CGEventGetIntegerValueField(event, kCGEventSourceUserData) == STANDIN_EVENT_MARKER) {
        return event;
    }

    CGPoint pt = CGEventGetLocation(event);

    // Fast path: check under lock whether `pt` falls inside any tile zone.
    PressZone matched[8];
    int matchCount = 0;
    os_unfair_lock_lock(&gZonesLock);
    for (int i = 0; i < gZoneCount && matchCount < 8; i++) {
        if (CGRectContainsPoint(gZones[i].tileFrame, pt)) {
            matched[matchCount++] = gZones[i];
        }
    }
    os_unfair_lock_unlock(&gZonesLock);
    if (matchCount == 0) return event;

    // Confirm the click lands on the matched tile, not on a floater or menu
    // above it.
    if (!gListQueue) return event;
    Press *press = calloc(1, sizeof(Press));
    if (!press) return event;
    press->point = pt;
    press->done = dispatch_semaphore_create(0);
    atomic_init(&press->holders, 2);
    dispatch_async_f(gListQueue, press, findPress);
    bool answered = dispatch_semaphore_wait(press->done,
        dispatch_time(DISPATCH_TIME_NOW, (int64_t)(PRESS_WAIT * NSEC_PER_SEC))) == 0;
    uint32_t hitWid = answered ? press->hit : 0;
    int onScreenCount = answered ? press->floaterCount : 0;
    uint32_t onScreenFloaters[MAX_ENTRIES];
    memcpy(onScreenFloaters, press->floaters, sizeof(uint32_t) * (size_t)onScreenCount);
    dropPress(press);

    if (!hitWid) return event;

    PressZone *zone = NULL;
    for (int i = 0; i < matchCount; i++) {
        if (matched[i].tileID == hitWid) { zone = &matched[i]; break; }
    }
    if (!zone) return event;

    // Raise every warm panel for still-on-screen floaters in this zone right
    // now via WindowServer BEFORE returning the click to the tile's app.
    uint32_t raisedFloaters[16];
    uint32_t raisedPanels[16];
    int raisedCount = 0;
    ensureSkyLight();
    for (int i = 0; i < zone->panelCount && raisedCount < 16; i++) {
        uint32_t fw = zone->panels[i].floaterWid;
        uint32_t pw = zone->panels[i].panelWid;
        bool onScreen = false;
        for (int j = 0; j < onScreenCount; j++) {
            if (onScreenFloaters[j] == fw) { onScreen = true; break; }
        }
        if (!onScreen || !pw) continue;
        if (sMainCid && sSLSSetWindowAlpha) {
            sSLSSetWindowAlpha(sMainCid, pw, 1.0f);
        }
        raisedFloaters[raisedCount] = fw;
        raisedPanels[raisedCount] = pw;
        raisedCount++;
    }

    if (raisedCount > 0) {
        uint32_t tid = zone->tileID;
        uint32_t *fCopy = malloc(sizeof(uint32_t) * (size_t)raisedCount);
        uint32_t *pCopy = malloc(sizeof(uint32_t) * (size_t)raisedCount);
        if (fCopy && pCopy) {
            memcpy(fCopy, raisedFloaters, sizeof(uint32_t) * (size_t)raisedCount);
            memcpy(pCopy, raisedPanels, sizeof(uint32_t) * (size_t)raisedCount);
            unsigned run = atomic_load(&gRun);
            dispatch_async(dispatch_get_main_queue(), ^{
                if (!atomic_load(&gStopping) && atomic_load(&gRun) == run && luaCallbackPush(&gOnPress)) {
                    lua_pushinteger(gOnPress.L, (lua_Integer)tid);
                    lua_createtable(gOnPress.L, raisedCount, 0);
                    for (int i = 0; i < raisedCount; i++) {
                        lua_pushinteger(gOnPress.L, (lua_Integer)fCopy[i]);
                        lua_rawseti(gOnPress.L, -2, i + 1);
                    }
                    lua_createtable(gOnPress.L, raisedCount, 0);
                    for (int i = 0; i < raisedCount; i++) {
                        lua_pushinteger(gOnPress.L, (lua_Integer)pCopy[i]);
                        lua_rawseti(gOnPress.L, -2, i + 1);
                    }
                    luaCallbackCall(&gOnPress, 3);
                }
                free(fCopy);
                free(pCopy);
            });
        } else {
            free(fCopy);
            free(pCopy);
        }
    }

    return event;
}

static void *tapThreadMain(void *ctx) {
    dispatch_semaphore_t ready = (dispatch_semaphore_t)ctx;
    pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);
    gTapLoop = (CFRunLoopRef)CFRetain(CFRunLoopGetCurrent());
    CGEventMask mask = CGEventMaskBit(kCGEventLeftMouseDown);
    gTapPort = CGEventTapCreate(kCGSessionEventTap, kCGHeadInsertEventTap,
        kCGEventTapOptionDefault, mask, pressTapCallback, NULL);
    if (gTapPort) {
        gTapSource = CFMachPortCreateRunLoopSource(NULL, gTapPort, 0);
        CFRunLoopAddSource(gTapLoop, gTapSource, kCFRunLoopCommonModes);
        CGEventTapEnable(gTapPort, true);
    }
    dispatch_semaphore_signal(ready);
    if (gTapPort) {
        while (!atomic_load(&gTapQuit)) {
            CFRunLoopRunInMode(kCFRunLoopDefaultMode, 1.0, false);
        }
        CGEventTapEnable(gTapPort, false);
        CFRunLoopRemoveSource(gTapLoop, gTapSource, kCFRunLoopCommonModes);
        CFMachPortInvalidate(gTapPort);
        CFRelease(gTapSource);
        CFRelease(gTapPort);
        gTapSource = NULL;
        gTapPort = NULL;
    }
    CFRelease(gTapLoop);
    gTapLoop = NULL;
    return NULL;
}

static void startPressTap(void) {
    if (gTapThreadRunning) return;
    atomic_store(&gTapQuit, false);
    dispatch_semaphore_t ready = dispatch_semaphore_create(0);
    if (pthread_create(&gTapThread, NULL, tapThreadMain, ready) == 0) {
        dispatch_semaphore_wait(ready, DISPATCH_TIME_FOREVER);
        gTapThreadRunning = true;
    }
    dispatch_release(ready);
}

static void stopPressTap(void) {
    if (!gTapThreadRunning) return;
    atomic_store(&gTapQuit, true);
    if (gTapLoop) CFRunLoopStop(gTapLoop);
    pthread_join(gTapThread, NULL);
    gTapThreadRunning = false;
}

// ---------------------------------------------------------------------------
// Lua API
// ---------------------------------------------------------------------------

static int l_start(lua_State *L) {
    atomic_store(&gStopping, false);
    if (!gCaptureQueue) {
        dispatch_queue_attr_t attr = dispatch_queue_attr_make_with_qos_class(
            DISPATCH_QUEUE_SERIAL, QOS_CLASS_UTILITY, 0);
        gCaptureQueue = dispatch_queue_create("hyprspoon.standin.capture", attr);
    }
    if (lua_istable(L, 1)) {
        lua_getfield(L, 1, "onTouch");
        luaCallbackSet(&gOnTouch, L, -1);
        lua_pop(L, 1);
        lua_getfield(L, 1, "onPress");
        luaCallbackSet(&gOnPress, L, -1);
        lua_pop(L, 1);
    }
    openList();
    startPressTap();
    return 0;
}

static int l_hasCapture(lua_State *L) {
    lua_pushboolean(L, CGPreflightScreenCaptureAccess());
    return 1;
}

// ensure({ id=, pid=, x=, y=, w=, h=, app=, title=, radius=, accent={r,g,b,a} }) -> panelWindowNumber
static int l_ensure(lua_State *L) {
    luaL_checktype(L, 1, LUA_TTABLE);
    lua_getfield(L, 1, "id");
    uint32_t wid = (uint32_t)luaL_checkinteger(L, -1);
    lua_pop(L, 1);
    lua_getfield(L, 1, "pid");
    pid_t pid = (pid_t)luaL_optinteger(L, -1, 0);
    lua_pop(L, 1);
    lua_getfield(L, 1, "x"); CGFloat x = luaL_checknumber(L, -1); lua_pop(L, 1);
    lua_getfield(L, 1, "y"); CGFloat y = luaL_checknumber(L, -1); lua_pop(L, 1);
    lua_getfield(L, 1, "w"); CGFloat w = luaL_checknumber(L, -1); lua_pop(L, 1);
    lua_getfield(L, 1, "h"); CGFloat h = luaL_checknumber(L, -1); lua_pop(L, 1);
    lua_getfield(L, 1, "radius"); CGFloat fallbackR = luaL_optnumber(L, -1, 12.0); lua_pop(L, 1);

    const char *appCStr = NULL;
    const char *titleCStr = NULL;
    lua_getfield(L, 1, "app");
    if (lua_isstring(L, -1)) appCStr = lua_tostring(L, -1);
    NSString *appName = appCStr ? [NSString stringWithUTF8String:appCStr] : nil;
    lua_pop(L, 1);
    lua_getfield(L, 1, "title");
    if (lua_isstring(L, -1)) titleCStr = lua_tostring(L, -1);
    NSString *title = titleCStr ? [NSString stringWithUTF8String:titleCStr] : nil;
    lua_pop(L, 1);

    CGFloat accent[4] = { 0.42, 0.60, 0.73, 0.9 };
    bool hasAccent = false;
    if (lua_getfield(L, 1, "accent") == LUA_TTABLE) {
        hasAccent = true;
        for (int i = 0; i < 4; i++) {
            lua_rawgeti(L, -1, i + 1);
            accent[i] = luaL_optnumber(L, -1, i == 3 ? 1.0 : 0.5);
            lua_pop(L, 1);
        }
    }
    lua_pop(L, 1);

    CGRect cgFrame = CGRectMake(x, y, fmax(1.0, w), fmax(1.0, h));
    NSRect nsFrame = cgToAppKitRect(cgFrame);

    Entry *e = findEntry(wid);
    if (!e) {
        if (gEntryCount >= MAX_ENTRIES) {
            lua_pushnil(L);
            return 1;
        }
        e = &gEntries[gEntryCount++];
        memset(e, 0, sizeof(*e));
        e->wid = wid;
        e->pid = pid;
        e->cgFrame = cgFrame;
        e->captureGen = 1;

        HSStandInView *view = [[HSStandInView alloc] initWithFrame:NSMakeRect(0, 0, nsFrame.size.width, nsFrame.size.height) wid:wid];
        view->_cgFrame = cgFrame;
        view->_cornerRadius = windowCornerRadius(wid, fallbackR);

        HSStandInPanel *panel = [[HSStandInPanel alloc]
            initWithContentRect:nsFrame
                      styleMask:NSWindowStyleMaskBorderless | NSWindowStyleMaskNonactivatingPanel
                        backing:NSBackingStoreBuffered
                          defer:NO];
        panel.opaque = NO;
        panel.backgroundColor = [NSColor clearColor];
        panel.hasShadow = YES;
        panel.level = NSFloatingWindowLevel;
        panel.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces | NSWindowCollectionBehaviorFullScreenAuxiliary | NSWindowCollectionBehaviorIgnoresCycle;
        panel.hidesOnDeactivate = NO;
        panel.releasedWhenClosed = NO;
        panel.contentView = view;
        panel.alphaValue = 0.0;
        panel.ignoresMouseEvents = YES;
        [panel orderFrontRegardless];

        e->panel = panel;
        e->view = view;
        e->panelWid = (uint32_t)panel.windowNumber;
    } else {
        e->pid = pid ? pid : e->pid;
        if (!CGRectEqualToRect(e->cgFrame, cgFrame)) {
            e->cgFrame = cgFrame;
            e->view->_cgFrame = cgFrame;
            [e->panel setFrame:nsFrame display:YES];
        }
    }

    NSRunningApplication *app = e->pid > 0 ? [NSRunningApplication runningApplicationWithProcessIdentifier:e->pid] : nil;
    if (!appName && app) appName = app.localizedName;
    [e->view configureCardWithApp:appName title:title icon:app.icon accent:hasAccent ? accent : NULL];

    lua_pushinteger(L, (lua_Integer)e->panelWid);
    return 1;
}

// show(wid, live)
static int l_show(lua_State *L) {
    uint32_t wid = (uint32_t)luaL_checkinteger(L, 1);
    bool live = lua_toboolean(L, 2);
    Entry *e = findEntry(wid);
    if (!e || !e->panel) return 0;
    e->live = live;
    [e->view setLiveMode:live];
    e->shown = true;
    e->panel.ignoresMouseEvents = NO;
    e->panel.alphaValue = 1.0;
    [e->panel orderFrontRegardless];
    [CATransaction flush];
    if (live && !e->view->_hasPicture) {
        captureOneAsync(wid, e->captureGen);
    }
    return 0;
}

// hide(wid)
static int l_hide(lua_State *L) {
    uint32_t wid = (uint32_t)luaL_checkinteger(L, 1);
    Entry *e = findEntry(wid);
    if (!e || !e->panel) return 0;
    e->shown = false;
    e->panel.alphaValue = 0.0;
    e->panel.ignoresMouseEvents = YES;
    [CATransaction flush];
    return 0;
}

// setStream(wid, on): enables/disables warm background WindowServer capture.
static int l_setStream(lua_State *L) {
    uint32_t wid = (uint32_t)luaL_checkinteger(L, 1);
    bool on = lua_toboolean(L, 2);
    Entry *e = findEntry(wid);
    if (!e) return 0;
    bool was = e->streaming;
    e->streaming = on;
    if (on && !was) {
        captureOneAsync(wid, e->captureGen);
    }
    syncCaptureTimer();
    return 0;
}

// hasPicture(wid) -> bool
static int l_hasPicture(lua_State *L) {
    uint32_t wid = (uint32_t)luaL_checkinteger(L, 1);
    Entry *e = findEntry(wid);
    lua_pushboolean(L, e && e->view && e->view->_hasPicture);
    return 1;
}

// applyCuts(wid, cuts, radius): cuts = { {x=, y=, w=, h=, rounded=}, ... }
static int l_applyCuts(lua_State *L) {
    uint32_t wid = (uint32_t)luaL_checkinteger(L, 1);
    Entry *e = findEntry(wid);
    if (!e || !e->view) return 0;
    CutRect cuts[MAX_CUTS];
    int count = 0;
    if (lua_istable(L, 2)) {
        lua_Integer n = luaL_len(L, 2);
        for (lua_Integer i = 1; i <= n && count < MAX_CUTS; i++) {
            lua_rawgeti(L, 2, i);
            if (lua_istable(L, -1)) {
                lua_getfield(L, -1, "x"); CGFloat x = luaL_optnumber(L, -1, 0); lua_pop(L, 1);
                lua_getfield(L, -1, "y"); CGFloat y = luaL_optnumber(L, -1, 0); lua_pop(L, 1);
                lua_getfield(L, -1, "w"); CGFloat w = luaL_optnumber(L, -1, 0); lua_pop(L, 1);
                lua_getfield(L, -1, "h"); CGFloat h = luaL_optnumber(L, -1, 0); lua_pop(L, 1);
                lua_getfield(L, -1, "rounded"); bool rnd = lua_toboolean(L, -1); lua_pop(L, 1);
                if (w > 0 && h > 0) {
                    cuts[count++] = (CutRect){ CGRectMake(x, y, w, h), rnd };
                }
            }
            lua_pop(L, 1);
        }
    }
    CGFloat radius = luaL_optnumber(L, 3, e->view->_cornerRadius);
    [e->view applyCuts:cuts count:count cornerRadius:radius];
    [e->panel invalidateShadow];
    return 0;
}

// setZones(zones, floaterIDs): updates the press tap's tile-overlap zones.
static int l_setZones(lua_State *L) {
    PressZone nextZones[MAX_ZONES];
    int nextZoneCount = 0;
    uint32_t nextFloaters[MAX_ENTRIES];
    int nextFloaterCount = 0;

    if (lua_istable(L, 1)) {
        lua_Integer n = luaL_len(L, 1);
        for (lua_Integer i = 1; i <= n && nextZoneCount < MAX_ZONES; i++) {
            lua_rawgeti(L, 1, i);
            if (lua_istable(L, -1)) {
                PressZone z;
                memset(&z, 0, sizeof(z));
                lua_getfield(L, -1, "tileID"); z.tileID = (uint32_t)luaL_optinteger(L, -1, 0); lua_pop(L, 1);
                lua_getfield(L, -1, "x"); CGFloat x = luaL_optnumber(L, -1, 0); lua_pop(L, 1);
                lua_getfield(L, -1, "y"); CGFloat y = luaL_optnumber(L, -1, 0); lua_pop(L, 1);
                lua_getfield(L, -1, "w"); CGFloat w = luaL_optnumber(L, -1, 0); lua_pop(L, 1);
                lua_getfield(L, -1, "h"); CGFloat h = luaL_optnumber(L, -1, 0); lua_pop(L, 1);
                z.tileFrame = CGRectMake(x, y, w, h);
                if (lua_getfield(L, -1, "panels") == LUA_TTABLE) {
                    lua_Integer pn = luaL_len(L, -1);
                    for (lua_Integer j = 1; j <= pn && z.panelCount < 16; j++) {
                        lua_rawgeti(L, -1, j);
                        if (lua_istable(L, -1)) {
                            lua_getfield(L, -1, "wid"); uint32_t fw = (uint32_t)luaL_optinteger(L, -1, 0); lua_pop(L, 1);
                            lua_getfield(L, -1, "panel"); uint32_t pw = (uint32_t)luaL_optinteger(L, -1, 0); lua_pop(L, 1);
                            if (fw && pw) z.panels[z.panelCount++] = (ZonePanel){ fw, pw };
                        }
                        lua_pop(L, 1);
                    }
                }
                lua_pop(L, 1);
                if (z.tileID && z.panelCount > 0) nextZones[nextZoneCount++] = z;
            }
            lua_pop(L, 1);
        }
    }

    if (lua_istable(L, 2)) {
        lua_Integer n = luaL_len(L, 2);
        for (lua_Integer i = 1; i <= n && nextFloaterCount < MAX_ENTRIES; i++) {
            lua_rawgeti(L, 2, i);
            uint32_t fid = (uint32_t)lua_tointeger(L, -1);
            lua_pop(L, 1);
            if (fid) nextFloaters[nextFloaterCount++] = fid;
        }
    }

    os_unfair_lock_lock(&gZonesLock);
    gZoneCount = nextZoneCount;
    if (nextZoneCount > 0) memcpy(gZones, nextZones, sizeof(PressZone) * (size_t)nextZoneCount);
    gFloaterIDCount = nextFloaterCount;
    if (nextFloaterCount > 0) memcpy(gFloaterIDs, nextFloaters, sizeof(uint32_t) * (size_t)nextFloaterCount);
    os_unfair_lock_unlock(&gZonesLock);
    return 0;
}

// setPanelAlpha(panelWid, alpha): fixes WindowServer alpha if the press tap
// raised a panel whose guess turned out wrong.
static int l_setPanelAlpha(lua_State *L) {
    uint32_t pwid = (uint32_t)luaL_checkinteger(L, 1);
    float alpha = (float)luaL_checknumber(L, 2);
    ensureSkyLight();
    if (sMainCid && sSLSSetWindowAlpha && pwid) {
        sSLSSetWindowAlpha(sMainCid, pwid, alpha);
    }
    return 0;
}

// repostClick(kind, x, y): passes the user's touch onto the real floater.
static int l_repostClick(lua_State *L) {
    const char *kind = luaL_checkstring(L, 1);
    CGPoint pt = CGPointMake(luaL_checknumber(L, 2), luaL_checknumber(L, 3));
    CGEventSourceRef src = CGEventSourceCreate(kCGEventSourceStateHIDSystemState);
    if (strcmp(kind, "click") == 0) {
        CGEventRef down = CGEventCreateMouseEvent(src, kCGEventLeftMouseDown, pt, kCGMouseButtonLeft);
        CGEventRef up = CGEventCreateMouseEvent(src, kCGEventLeftMouseUp, pt, kCGMouseButtonLeft);
        if (down) {
            CGEventSetIntegerValueField(down, kCGEventSourceUserData, STANDIN_EVENT_MARKER);
            CGEventPost(kCGHIDEventTap, down);
            CFRelease(down);
        }
        if (up) {
            CGEventSetIntegerValueField(up, kCGEventSourceUserData, STANDIN_EVENT_MARKER);
            CGEventPost(kCGHIDEventTap, up);
            CFRelease(up);
        }
    } else if (strcmp(kind, "rightClick") == 0) {
        CGEventRef down = CGEventCreateMouseEvent(src, kCGEventRightMouseDown, pt, kCGMouseButtonRight);
        CGEventRef up = CGEventCreateMouseEvent(src, kCGEventRightMouseUp, pt, kCGMouseButtonRight);
        if (down) {
            CGEventSetIntegerValueField(down, kCGEventSourceUserData, STANDIN_EVENT_MARKER);
            CGEventPost(kCGHIDEventTap, down);
            CFRelease(down);
        }
        if (up) {
            CGEventSetIntegerValueField(up, kCGEventSourceUserData, STANDIN_EVENT_MARKER);
            CGEventPost(kCGHIDEventTap, up);
            CFRelease(up);
        }
    }
    if (src) CFRelease(src);
    return 0;
}

static int l_panelNumbers(lua_State *L) {
    lua_createtable(L, 0, gEntryCount);
    for (int i = 0; i < gEntryCount; i++) {
        lua_pushinteger(L, (lua_Integer)gEntries[i].panelWid);
        lua_rawseti(L, -2, (lua_Integer)gEntries[i].wid);
    }
    return 1;
}

static int l_forget(lua_State *L) {
    uint32_t wid = (uint32_t)luaL_checkinteger(L, 1);
    for (int i = 0; i < gEntryCount; i++) {
        if (gEntries[i].wid == wid) {
            destroyEntryAt(i);
            break;
        }
    }
    return 0;
}

static int l_hideAll(lua_State *L) {
    (void)L;
    for (int i = 0; i < gEntryCount; i++) {
        if (gEntries[i].panel) {
            gEntries[i].shown = false;
            gEntries[i].panel.alphaValue = 0.0;
            gEntries[i].panel.ignoresMouseEvents = YES;
        }
    }
    [CATransaction flush];
    return 0;
}

static void stopAll(void) {
    atomic_store(&gStopping, true);
    atomic_fetch_add(&gRun, 1);
    stopPressTap();
    closeList();
    os_unfair_lock_lock(&gZonesLock);
    gZoneCount = 0;
    gFloaterIDCount = 0;
    os_unfair_lock_unlock(&gZonesLock);
    while (gEntryCount > 0) destroyEntryAt(0);
    if (gCaptureTimer) {
        dispatch_source_cancel(gCaptureTimer);
        if (!gCaptureTimerRunning) dispatch_resume(gCaptureTimer);
        dispatch_release(gCaptureTimer);
        gCaptureTimer = NULL;
        gCaptureTimerRunning = false;
    }
    if (gCaptureQueue) {
        dispatch_sync(gCaptureQueue, ^{});
    }
}

static int l_stop(lua_State *L) {
    (void)L;
    stopAll();
    luaCallbackClear(&gOnTouch);
    luaCallbackClear(&gOnPress);
    return 0;
}

static int l_gc(lua_State *L) {
    (void)L;
    stopAll();
    luaCallbackClear(&gOnTouch);
    luaCallbackClear(&gOnPress);
    if (gCaptureQueue) {
        dispatch_release(gCaptureQueue);
        gCaptureQueue = NULL;
    }
    return 0;
}

int luaopen_hyprspoon_native_standin(lua_State *L) {
    luaKeepLoaded((const void *)luaopen_hyprspoon_native_standin);
    atomic_store(&gStopping, false);
    ensureSkyLight();

    static const luaL_Reg funcs[] = {
        { "start", l_start },
        { "hasCapture", l_hasCapture },
        { "ensure", l_ensure },
        { "show", l_show },
        { "hide", l_hide },
        { "setStream", l_setStream },
        { "hasPicture", l_hasPicture },
        { "applyCuts", l_applyCuts },
        { "setZones", l_setZones },
        { "setPanelAlpha", l_setPanelAlpha },
        { "repostClick", l_repostClick },
        { "panelNumbers", l_panelNumbers },
        { "forget", l_forget },
        { "hideAll", l_hideAll },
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
