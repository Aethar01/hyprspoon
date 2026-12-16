// hyprspoon/native/overview.m: GPU-composited niri-style workspace overview.
//
// Compiled into hyprspoon/native/slide.so alongside slide.m so it shares
// wallpapers, workspace captures, per-window thumbnails, corner radii and
// CoreAnimation springs without duplicating WindowServer captures.
//
// Each display gets one SkyLight overlay window at OVERVIEW_LEVEL (102, matching
// hs.canvas.windowLevels.overlay) containing:
//   root
//     ├── backdropLayer   solid backdrop fading 0 -> 1 on open, 1 -> 0 on close
//     ├── stackLayer      scales 1.0 <-> zoom around the display centre
//     │     └── rowsLayer moves vertically as scrollY changes (workspace strip)
//     │           └── rowLayer[i]  (masksToBounds = NO: scrolling columns overflow)
//     │                 ├── shadowLayer     rounded workspace drop shadow
//     │                 ├── wallpaperClip   clipped wallpaper or dark surface
//     │                 ├── stripLayer      moves horizontally by -panX[i]
//     │                 │     └── window containers (capture or frosted card + ring)
//     │                 ├── wsBorderLayer   workspace outline / drop highlight
//     │                 └── labelLayer      workspace pill badge (optional)
//     └── dragLayer       floating window ghost following the pointer on drag
//
// All CALayer and SkyLight work runs on slideQueue() (serial dispatch queue).
// No ARC: every Cocoa / CoreGraphics / CoreText object is released explicitly.

#import <Foundation/Foundation.h>
#import <QuartzCore/QuartzCore.h>
#import <CoreText/CoreText.h>
#import <CoreImage/CoreImage.h>
#import <ImageIO/ImageIO.h>
#include <math.h>
#include <stdlib.h>
#include <string.h>

#include "slide_internal.h"

#define OVERVIEW_LEVEL 102
#define MAX_OVERVIEW_DISPLAYS 8
#define MAX_OVERVIEW_WS 32
#define MAX_OVERVIEW_WINS 64
#define MAX_OVERVIEW_SHELF 16
#define MAX_FLOAT_CAPTURES 8

typedef struct {
    uint32_t wid;
    CGRect frame; // global screen coordinates
    bool floating;
    bool focused;
    char app[64];
    char title[128];
} OvWinSpec;

typedef struct {
    int n;
    bool showing;
    bool empty;
    double panX;
    char label[48];
    int winCount;
    OvWinSpec wins[MAX_OVERVIEW_WINS];
} OvWsSpec;

typedef struct {
    int n;
    bool showing;
    int winCount;
    uint32_t previewWid;
    CGRect rect; // display-local card frame computed by Lua computeShelfLayout
    char label[48];
    char app[64];
} OvShelfSpec;

typedef struct {
    char monitor[MONITOR_ID_MAX];
    CGRect frame; // display fullFrame
    double scale;
    char wallpaperPath[512];
    double scrollY; // 0-based workspace index
    int activeWs;   // 0-based selected workspace index
    uint32_t selectedWin;
    uint32_t hoveredWin;
    int dropWs;     // 0-based drop target workspace index, or -1
    int hoveredShelf; // 0-based hovered shelf card index, or -1
    int dropShelf;    // 0-based drop target shelf card index, or -1
    CGRect shelfFrame; // display-local floating dock capsule frame
    int shelfCount;
    OvShelfSpec shelf[MAX_OVERVIEW_SHELF];
    int wsCount;
    OvWsSpec ws[MAX_OVERVIEW_WS];
} OvDisplaySpec;

typedef struct {
    double zoom;
    double gap;
    double radius;
    bool shadow;
    bool showLabels;
    bool captures;
    bool animate;
    bool backdropWallpaper;
    double backdropBlur;
    double backdropDim;
    CGFloat backdrop[4];
    CGFloat active[4];
    CGFloat inactive[4];
    CGFloat dropColor[4];
    Motion motion;
    int displayCount;
    OvDisplaySpec displays[MAX_OVERVIEW_DISPLAYS];
} OvOpenSpec;

// Live CoreAnimation layer state for one window inside one workspace row.
typedef struct {
    uint32_t wid;
    CALayer *container;
    CALayer *ring;
    CGRect localFrame; // relative to display origin, unscaled
    CGFloat radius;
    bool floating;
    char app[64];
    char title[128];
} OvWinView;

// Live CoreAnimation layer state for one workspace row.
typedef struct {
    int n;
    double panX;
    CALayer *rowLayer;
    CALayer *shadowLayer;
    CALayer *wallpaperClip;
    CALayer *wsBorderLayer;
    CALayer *stripLayer;
    CALayer *labelLayer;
    CALayer *labelBg;
    int winCount;
    OvWinView wins[MAX_OVERVIEW_WINS];
} OvWsView;

typedef struct {
    int n;
    bool showing;
    CALayer *cardLayer;
    CALayer *badgeBg;
} OvShelfView;

// Live CoreAnimation layer state for one display's overview window.
typedef struct {
    uint32_t wid;
    CAContext *context;
    CALayer *root;
    bool shown;
    CGRect placed;
    double placedScale;

    char monitor[MONITOR_ID_MAX];
    CGRect frame;
    double scale;
    double rowStep;
    double scrollY;
    int activeWs;
    uint32_t selectedWin;
    uint32_t hoveredWin;
    int dropWs;
    int hoveredShelf;
    int dropShelf;

    CALayer *backdropLayer;
    CALayer *stackLayer;
    CALayer *rowsLayer;
    CALayer *shelfLayer;
    CALayer *dragLayer;
    uint32_t dragWid;

    int shelfCount;
    OvShelfView shelf[MAX_OVERVIEW_SHELF];
    int wsCount;
    OvWsView ws[MAX_OVERVIEW_WS];
} OvDisplayView;

// Everything below belongs to slideQueue().
static OvDisplayView ovDisplays[MAX_OVERVIEW_DISPLAYS];
static int ovDisplayCount = 0;
static bool ovOpen = false;
static double ovZoom = 0.5;
static double ovGap = 24;
static double ovRadius = 12;
static bool ovShadow = true;
static bool ovShowLabels = true;
static CGFloat ovActiveColor[4] = { 0.42, 0.60, 0.73, 1.0 };
static CGFloat ovInactiveColor[4] = { 0.35, 0.35, 0.35, 0.67 };
static CGFloat ovDropColor[4] = { 0.35, 0.60, 1.0, 1.0 };
static Motion ovMotion = { false, 0.25, 0.6, 800, 38 };
static unsigned ovGeneration = 0;
static dispatch_source_t ovCloseTimer = NULL;
static unsigned ovClosingGen = 0;

static NSString *kScaleKey = nil;
static NSString *kPosKey = nil;
static NSString *kPosXKey = nil;
static NSString *kPosYKey = nil;
static NSString *kOpacityKey = nil;
static NSString *kCornerKey = nil;
static NSString *kShadowOpKey = nil;
static CTFontRef labelFont = NULL;
static CTFontRef appFont = NULL;
static CTFontRef titleFont = NULL;

// Cached file-loaded wallpapers (fallback when live wallpaper capture is unavailable)
// and GPU-blurred backdrop images (one per display slot, recomputed only if the
// source wallpaper or blur radius changes).
static CIContext *blurCIContext = NULL;

typedef struct {
    char monitor[MONITOR_ID_MAX];
    char path[512];
    uint64_t imageGen;
    CGImageRef image;
} FileWallEntry;

typedef struct {
    char monitor[MONITOR_ID_MAX];
    uint64_t srcGen;
    double radius;
    CGImageRef blurred;
} BlurCacheEntry;

static uint64_t nextFileWallGen = 1ULL << 48; // disjoint from slide.m's nextShotGen
static FileWallEntry fileWallCache[MAX_OVERVIEW_DISPLAYS];
static BlurCacheEntry blurCache[MAX_OVERVIEW_DISPLAYS];

static void releaseBlurContext(void) {
    if (blurCIContext) {
        [blurCIContext release];
        blurCIContext = nil;
    }
}

static void clearWallpaperCacheSlot(int i) {
    if (fileWallCache[i].image) {
        CGImageRelease(fileWallCache[i].image);
        fileWallCache[i].image = NULL;
    }
    memset(&fileWallCache[i], 0, sizeof(fileWallCache[i]));
    if (blurCache[i].blurred) {
        CGImageRelease(blurCache[i].blurred);
        blurCache[i].blurred = NULL;
    }
    memset(&blurCache[i], 0, sizeof(blurCache[i]));
}

static void clearWallpaperCaches(void) {
    for (int i = 0; i < MAX_OVERVIEW_DISPLAYS; i++) clearWallpaperCacheSlot(i);
    releaseBlurContext();
}

void overviewForget(const char *monitor) {
    if (!monitor || !monitor[0]) {
        clearWallpaperCaches();
        return;
    }
    for (int i = 0; i < MAX_OVERVIEW_DISPLAYS; i++) {
        if (strcmp(fileWallCache[i].monitor, monitor) == 0 || strcmp(blurCache[i].monitor, monitor) == 0) {
            clearWallpaperCacheSlot(i);
        }
    }
    releaseBlurContext();
}

static CGImageRef loadWallpaperFile(int slot, const char *monitor, const char *path, int maxPx, uint64_t *genOut) {
    if (genOut) *genOut = 0;
    if (!path || !path[0] || slot < 0 || slot >= MAX_OVERVIEW_DISPLAYS) return NULL;
    if (fileWallCache[slot].image && strcmp(fileWallCache[slot].path, path) == 0) {
        if (genOut) *genOut = fileWallCache[slot].imageGen;
        return fileWallCache[slot].image;
    }
    if (fileWallCache[slot].image) {
        CGImageRelease(fileWallCache[slot].image);
        fileWallCache[slot].image = NULL;
    }
    memset(&fileWallCache[slot], 0, sizeof(fileWallCache[slot]));

    NSString *nsPath = [NSString stringWithUTF8String:path];
    if (!nsPath) return NULL;
    NSURL *url = [NSURL fileURLWithPath:nsPath];
    CGImageSourceRef src = CGImageSourceCreateWithURL((CFURLRef)url, NULL);
    if (!src) return NULL;
    int px = maxPx < 1024 ? 1024 : (maxPx > 3840 ? 3840 : maxPx);
    NSDictionary *opts = @{
        (id)kCGImageSourceCreateThumbnailFromImageAlways: @YES,
        (id)kCGImageSourceCreateThumbnailWithTransform: @YES,
        (id)kCGImageSourceThumbnailMaxPixelSize: @(px),
    };
    CGImageRef img = CGImageSourceCreateThumbnailAtIndex(src, 0, (CFDictionaryRef)opts);
    if (!img) img = CGImageSourceCreateImageAtIndex(src, 0, NULL);
    CFRelease(src);
    if (!img) return NULL;

    if (monitor && monitor[0]) {
        strncpy(fileWallCache[slot].monitor, monitor, sizeof(fileWallCache[slot].monitor) - 1);
        fileWallCache[slot].monitor[sizeof(fileWallCache[slot].monitor) - 1] = '\0';
    }
    strncpy(fileWallCache[slot].path, path, sizeof(fileWallCache[slot].path) - 1);
    fileWallCache[slot].path[sizeof(fileWallCache[slot].path) - 1] = '\0';
    fileWallCache[slot].imageGen = ++nextFileWallGen;
    fileWallCache[slot].image = img;
    if (genOut) *genOut = fileWallCache[slot].imageGen;
    return img;
}

// Produces (or returns cached) a GPU-blurred CGImageRef of `src` at half-res
// with edge clamping so borders never feather to transparent.
static CGImageRef blurredWallpaperFor(int slot, const char *monitor, CGImageRef src, uint64_t srcGen, double radius) {
    if (!src || !srcGen || radius <= 0.5 || slot < 0 || slot >= MAX_OVERVIEW_DISPLAYS) return NULL;
    BlurCacheEntry *c = &blurCache[slot];
    if (c->blurred && c->srcGen == srcGen && fabs(c->radius - radius) < 0.25) {
        return c->blurred;
    }
    if (c->blurred) {
        CGImageRelease(c->blurred);
        c->blurred = NULL;
    }
    size_t sw = CGImageGetWidth(src), sh = CGImageGetHeight(src);
    if (sw < 4 || sh < 4) return NULL;

    CGFloat down = (sw > 1200 || sh > 800) ? 0.5 : 1.0;
    CIImage *input = [CIImage imageWithCGImage:src];
    if (!input) return NULL;
    if (down < 1.0) {
        input = [input imageByApplyingTransform:CGAffineTransformMakeScale(down, down)];
    }
    CGRect extent = input.extent;
    CIImage *clamped = [input imageByClampingToExtent];
    CIFilter *blur = [CIFilter filterWithName:@"CIGaussianBlur"];
    [blur setValue:clamped forKey:kCIInputImageKey];
    [blur setValue:@(radius * down) forKey:kCIInputRadiusKey];
    CIImage *output = [blur.outputImage imageByCroppingToRect:extent];
    if (!output) return NULL;

    if (!blurCIContext) {
        blurCIContext = [[CIContext contextWithOptions:@{ kCIContextUseSoftwareRenderer: @NO }] retain];
    }
    CGImageRef rendered = [blurCIContext createCGImage:output fromRect:extent];
    if (!rendered) return NULL;

    c->monitor[0] = '\0';
    if (monitor && monitor[0]) {
        strncpy(c->monitor, monitor, sizeof(c->monitor) - 1);
        c->monitor[sizeof(c->monitor) - 1] = '\0';
    }
    c->srcGen = srcGen;
    c->radius = radius;
    c->blurred = rendered;
    return rendered;
}

static CGColorRef makeColor(const CGFloat rgba[4]) {
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGColorRef c = CGColorCreate(cs, rgba);
    CGColorSpaceRelease(cs);
    return c;
}

static CGColorRef makeRGBA(CGFloat r, CGFloat g, CGFloat b, CGFloat a) {
    CGFloat vals[4] = { r, g, b, a };
    return makeColor(vals);
}

static void ensureKeysAndFonts(void) {
    if (!kScaleKey) {
        kScaleKey = [[NSString alloc] initWithUTF8String:"transform.scale"];
        kPosKey = [[NSString alloc] initWithUTF8String:"position"];
        kPosXKey = [[NSString alloc] initWithUTF8String:"position.x"];
        kPosYKey = [[NSString alloc] initWithUTF8String:"position.y"];
        kOpacityKey = [[NSString alloc] initWithUTF8String:"opacity"];
        kCornerKey = [[NSString alloc] initWithUTF8String:"cornerRadius"];
        kShadowOpKey = [[NSString alloc] initWithUTF8String:"shadowOpacity"];
    }
    if (!labelFont) {
        labelFont = CTFontCreateUIFontForLanguage(kCTFontUIFontEmphasizedSystem, 13.0, NULL);
        if (!labelFont) labelFont = CTFontCreateUIFontForLanguage(kCTFontUIFontSystem, 13.0, NULL);
    }
    if (!appFont) {
        appFont = CTFontCreateUIFontForLanguage(kCTFontUIFontEmphasizedSystem, 18.0, NULL);
        if (!appFont) appFont = CTFontCreateUIFontForLanguage(kCTFontUIFontSystem, 18.0, NULL);
    }
    if (!titleFont) {
        titleFont = CTFontCreateUIFontForLanguage(kCTFontUIFontSystem, 13.0, NULL);
    }
}

static void removeSublayersRecursive(CALayer *parent) {
    if (!parent) return;
    NSArray *subs = [[parent.sublayers copy] autorelease];
    for (CALayer *sub in subs) {
        [sub removeAllAnimations];
        removeSublayersRecursive(sub);
        [sub removeFromSuperlayer];
    }
}

static void clearDisplayLayers(OvDisplayView *d) {
    if (d->root) {
        slideBeginChanges();
        [d->root removeAllAnimations];
        removeSublayersRecursive(d->root);
        slideCommitChanges();
    }
    d->backdropLayer = nil;
    d->stackLayer = nil;
    d->rowsLayer = nil;
    d->shelfLayer = nil;
    d->dragLayer = nil;
    d->dragWid = 0;
    d->shelfCount = 0;
    memset(d->shelf, 0, sizeof(d->shelf));
    d->wsCount = 0;
    memset(d->ws, 0, sizeof(d->ws));
}

static void ovCloseFinished(void *unused) {
    (void)unused;
    if (ovClosingGen != ovGeneration) return;
    ovOpen = false;
    for (int i = 0; i < MAX_OVERVIEW_DISPLAYS; i++) {
        OvDisplayView *d = &ovDisplays[i];
        clearDisplayLayers(d);
        slideReleaseOverlay(&d->wid, &d->context, &d->root, &d->shown, &d->placed, &d->placedScale);
    }
    releaseBlurContext();
    ovDisplayCount = 0;
}

static void stopOverviewOnQueue(void) {
    ovGeneration++;
    ovClosingGen = 0;
    ovOpen = false;
    if (ovCloseTimer) {
        dispatch_source_set_timer(ovCloseTimer, DISPATCH_TIME_FOREVER, DISPATCH_TIME_FOREVER, 0);
    }
    for (int i = 0; i < MAX_OVERVIEW_DISPLAYS; i++) {
        OvDisplayView *d = &ovDisplays[i];
        clearDisplayLayers(d);
        slideReleaseOverlay(&d->wid, &d->context, &d->root, &d->shown, &d->placed, &d->placedScale);
    }
    releaseBlurContext();
    ovDisplayCount = 0;
}

// Captures currently visible windows on each display so the active workspace
// (and our persistent thumbnail cache) has crisp real-time frames.
static void captureVisibleWindows(const OvOpenSpec *spec) {
    if (!spec->captures || !slideCanCapture()) return;
    for (int di = 0; di < spec->displayCount; di++) {
        const OvDisplaySpec *ds = &spec->displays[di];
        uint32_t tileWids[MAX_OVERVIEW_WINS];
        int tileCount = 0;
        uint32_t floatWids[MAX_FLOAT_CAPTURES];
        int floatCount = 0;
        for (int wi = 0; wi < ds->wsCount; wi++) {
            const OvWsSpec *ws = &ds->ws[wi];
            if (!ws->showing) continue;
            for (int k = 0; k < ws->winCount; k++) {
                const OvWinSpec *w = &ws->wins[k];
                CGRect b;
                if (!slideWindowBounds(w->wid, &b)) continue;
                CGRect inter = CGRectIntersection(b, ds->frame);
                if (CGRectIsNull(inter) || inter.size.width < 8 || inter.size.height < 8) continue;
                if (w->floating) {
                    if (floatCount < MAX_FLOAT_CAPTURES) floatWids[floatCount++] = w->wid;
                } else {
                    if (tileCount < MAX_OVERVIEW_WINS) tileWids[tileCount++] = w->wid;
                }
            }
        }
        if (tileCount > 0) {
            CGRect area = CGRectNull;
            CGImageRef img = slideCaptureWindows(tileWids, tileCount, &area, false);
            if (img) {
                uint32_t capWids[MAX_SHOT_WINS];
                CGRect capRects[MAX_SHOT_WINS];
                int capCount = 0;
                for (int k = 0; k < tileCount; k++) {
                    CGRect b;
                    if (slideWindowBounds(tileWids[k], &b)) {
                        CGRect inter = CGRectIntersection(b, area);
                        if (!CGRectIsNull(inter) && inter.size.width >= 4 && inter.size.height >= 4) {
                            slideThumbStore(ds->monitor, tileWids[k], img, area, inter);
                            if (capCount < MAX_SHOT_WINS) {
                                capWids[capCount] = tileWids[k];
                                capRects[capCount] = inter;
                                capCount++;
                            }
                        }
                    }
                }
                // Keep slide.m's workspace picture warm when leaving via overview.
                if (floatCount == 0 && capCount > 0) {
                    for (int wi = 0; wi < ds->wsCount; wi++) {
                        if (ds->ws[wi].showing && ds->ws[wi].n != 0) {
                            slidePictureStore(ds->monitor, ds->ws[wi].n, img, area, ds->frame, capWids, capRects, capCount);
                            break;
                        }
                    }
                }
                CGImageRelease(img);
            }
        }
        for (int k = 0; k < floatCount; k++) {
            uint32_t one[1] = { floatWids[k] };
            CGRect area = CGRectNull;
            CGImageRef img = slideCaptureWindows(one, 1, &area, false);
            if (img) {
                slideThumbStore(ds->monitor, floatWids[k], img, area, area);
                if (tileCount == 0 && floatCount == 1) {
                    for (int wi = 0; wi < ds->wsCount; wi++) {
                        if (ds->ws[wi].showing && ds->ws[wi].n != 0) {
                            slidePictureStore(ds->monitor, ds->ws[wi].n, img, area, ds->frame, one, &area, 1);
                            break;
                        }
                    }
                }
                CGImageRelease(img);
            }
        }
        for (int si = 0; si < ds->shelfCount; si++) {
            const OvShelfSpec *sp = &ds->shelf[si];
            if (!sp->showing || !sp->previewWid) continue;
            uint32_t one[1] = { sp->previewWid };
            CGRect area = CGRectNull;
            CGImageRef img = slideCaptureWindows(one, 1, &area, false);
            if (img) {
                slideThumbStore(ds->monitor, sp->previewWid, img, area, area);
                CGImageRelease(img);
            }
        }
    }
}

// Builds a window content layer: real thumbnail from the cache if present,
// otherwise a dark rounded card with app name and window title.
static CALayer *makeWindowContentLayer(const char *monitor, uint32_t targetWid, CGRect sizeRect, CGFloat radius,
                                       const char *app, const char *title, double scale, double zoom,
                                       bool useCaptures) {
    CALayer *content = [CALayer layer];
    content.frame = (CGRect){ CGPointZero, sizeRect.size };
    content.masksToBounds = YES;
    content.cornerRadius = radius;
    content.cornerCurve = kCACornerCurveContinuous;

    Thumb *thumb = useCaptures ? slideThumbLookup(monitor, targetWid) : NULL;
    if (thumb && thumb->image && thumb->area.size.width > 0 && thumb->area.size.height > 0) {
        content.contents = (id)thumb->image;
        CGFloat rx = (thumb->src.origin.x - thumb->area.origin.x) / thumb->area.size.width;
        CGFloat ry = (thumb->src.origin.y - thumb->area.origin.y) / thumb->area.size.height;
        CGFloat rw = thumb->src.size.width / thumb->area.size.width;
        CGFloat rh = thumb->src.size.height / thumb->area.size.height;
        rx = fmax(0.0, fmin(1.0, rx));
        ry = fmax(0.0, fmin(1.0, ry));
        rw = fmax(0.0, fmin(1.0 - rx, rw));
        rh = fmax(0.0, fmin(1.0 - ry, rh));
        content.contentsRect = CGRectMake(rx, ry, rw, rh);
        content.contentsGravity = kCAGravityResize;
        CGColorRef bg = makeRGBA(0.12, 0.13, 0.15, 1.0);
        content.backgroundColor = bg;
        CGColorRelease(bg);
        return content;
    }

    // Fallback card when no capture is cached or captures are disabled.
    CGColorRef cardBg = makeRGBA(0.17, 0.18, 0.21, 0.96);
    CGColorRef cardStroke = makeRGBA(1.0, 1.0, 1.0, 0.18);
    content.backgroundColor = cardBg;
    content.borderColor = cardStroke;
    content.borderWidth = fmax(1.0, 1.5 / zoom);
    CGColorRelease(cardBg);
    CGColorRelease(cardStroke);

    CGFloat w = sizeRect.size.width, h = sizeRect.size.height;
    CGFloat pad = fmin(24.0 / zoom, w * 0.08);
    CGFloat invZoom = 1.0 / fmax(0.15, zoom);
    CGFloat appPt = fmin(28.0 * invZoom, fmax(14.0, h * 0.09));
    CGFloat titlePt = fmin(16.0 * invZoom, fmax(11.0, h * 0.055));

    NSString *appStr = app && app[0] ? [NSString stringWithUTF8String:app] : @"Window";
    NSString *titleStr = title && title[0] ? [NSString stringWithUTF8String:title] : @"";

    if (h > appPt * 1.4 && w > pad * 2 + 20) {
        CATextLayer *appLabel = [CATextLayer layer];
        appLabel.string = appStr;
        if (appFont) appLabel.font = appFont;
        appLabel.fontSize = appPt;
        appLabel.alignmentMode = kCAAlignmentCenter;
        appLabel.truncationMode = kCATruncationEnd;
        appLabel.contentsScale = scale * fmax(1.0, zoom);
        CGColorRef white = makeRGBA(1.0, 1.0, 1.0, 0.95);
        appLabel.foregroundColor = white;
        CGColorRelease(white);
        CGFloat lineH = appPt * 1.3;
        CGFloat y = titleStr.length > 0 ? (h - lineH - titlePt * 1.5) / 2.0 : (h - lineH) / 2.0;
        appLabel.frame = CGRectMake(pad, fmax(4.0, y), w - 2 * pad, lineH);
        [content addSublayer:appLabel];

        if (titleStr.length > 0 && h > (appPt + titlePt) * 2.2) {
            CATextLayer *tLabel = [CATextLayer layer];
            tLabel.string = titleStr;
            if (titleFont) tLabel.font = titleFont;
            tLabel.fontSize = titlePt;
            tLabel.alignmentMode = kCAAlignmentCenter;
            tLabel.truncationMode = kCATruncationEnd;
            tLabel.contentsScale = scale * fmax(1.0, zoom);
            CGColorRef muted = makeRGBA(1.0, 1.0, 1.0, 0.62);
            tLabel.foregroundColor = muted;
            CGColorRelease(muted);
            tLabel.frame = CGRectMake(pad, fmax(4.0, y + lineH + 4.0), w - 2 * pad, titlePt * 1.35);
            [content addSublayer:tLabel];
        }
    }
    return content;
}

static void updateWsStyles(OvDisplayView *d, double zoom) {
    CGColorRef activeCol = makeColor(ovActiveColor);
    CGColorRef inactiveCol = makeColor(ovInactiveColor);
    CGColorRef dropCol = makeColor(ovDropColor);
    CGColorRef subtleCol = makeRGBA(1.0, 1.0, 1.0, 0.16);
    CGColorRef pillBg = makeRGBA(0.08, 0.09, 0.11, 0.78);
    CGColorRef activePill = makeRGBA(ovActiveColor[0], ovActiveColor[1], ovActiveColor[2], 0.92);
    CGColorRef dropPill = makeRGBA(ovDropColor[0], ovDropColor[1], ovDropColor[2], 0.92);
    bool showInactive = ovInactiveColor[3] > 0.001;
    CGFloat activeW = 3.0 / zoom;
    CGFloat inactiveW = 3.0;

    for (int wi = 0; wi < d->wsCount; wi++) {
        OvWsView *ws = &d->ws[wi];
        bool isDrop = (wi == d->dropWs);
        bool isActive = (wi == d->activeWs);
        if (ws->wsBorderLayer) {
            ws->wsBorderLayer.borderColor = isDrop ? dropCol : (isActive ? activeCol : subtleCol);
            ws->wsBorderLayer.borderWidth = (isDrop ? 4.0 : (isActive ? 2.5 : 1.0)) / zoom;
        }
        if (ws->labelBg) {
            ws->labelBg.backgroundColor = isDrop ? dropPill : (isActive ? activePill : pillBg);
        }
        for (int k = 0; k < ws->winCount; k++) {
            OvWinView *wv = &ws->wins[k];
            bool lit = (wv->wid == d->hoveredWin) || (isActive && wv->wid == d->selectedWin);
            if (wv->ring) {
                CGFloat rw = lit ? activeW : inactiveW;
                wv->ring.frame = CGRectInset(CGRectMake(0, 0, wv->localFrame.size.width, wv->localFrame.size.height), -rw, -rw);
                wv->ring.cornerRadius = wv->radius + rw;
                wv->ring.borderWidth = rw;
                wv->ring.borderColor = lit ? activeCol : inactiveCol;
                wv->ring.opacity = (lit || showInactive) ? 1.0f : 0.0f;
            }
            if (wv->container) {
                wv->container.opacity = (d->dragWid && wv->wid == d->dragWid) ? 0.30f : 1.0f;
            }
        }
    }

    for (int si = 0; si < d->shelfCount; si++) {
        OvShelfView *sv = &d->shelf[si];
        bool isDrop = (si == d->dropShelf);
        bool isHover = (si == d->hoveredShelf);
        if (sv->cardLayer) {
            sv->cardLayer.borderColor = isDrop ? dropCol : ((isHover || sv->showing) ? activeCol : subtleCol);
            sv->cardLayer.borderWidth = isDrop ? 3.0 : (isHover ? 2.5 : (sv->showing ? 2.0 : 1.0));
        }
        if (sv->badgeBg) {
            sv->badgeBg.backgroundColor = isDrop ? dropPill : ((isHover || sv->showing) ? activePill : pillBg);
        }
    }

    CGColorRelease(activeCol);
    CGColorRelease(inactiveCol);
    CGColorRelease(dropCol);
    CGColorRelease(subtleCol);
    CGColorRelease(pillBg);
    CGColorRelease(activePill);
    CGColorRelease(dropPill);
}

static void buildDisplay(int idx, const OvOpenSpec *spec) {
    const OvDisplaySpec *ds = &spec->displays[idx];
    OvDisplayView *d = &ovDisplays[idx];
    if (!d->wid) {
        d->wid = slideCreateOverlay(&d->context, &d->root);
        if (!d->wid) return;
    }
    clearDisplayLayers(d);

    double fw = ds->frame.size.width;
    double fh = ds->frame.size.height;
    double zoom = spec->zoom;
    double rowStep = fh + spec->gap / zoom;
    double wsRadius = spec->radius / zoom;

    strncpy(d->monitor, ds->monitor, sizeof(d->monitor) - 1);
    d->monitor[sizeof(d->monitor) - 1] = '\0';
    d->frame = ds->frame;
    d->scale = ds->scale;
    d->rowStep = rowStep;
    d->scrollY = ds->scrollY;
    d->activeWs = ds->activeWs;
    d->selectedWin = ds->selectedWin;
    d->hoveredWin = ds->hoveredWin;
    d->dropWs = ds->dropWs;
    d->hoveredShelf = ds->hoveredShelf;
    d->dropShelf = ds->dropShelf;
    d->shelfCount = ds->shelfCount;
    d->wsCount = ds->wsCount;

    Shot *wall = (spec->captures && slideCanCapture()) ? slideWallpaper(ds->monitor, ds->frame) : NULL;
    uint64_t wallGen = wall ? wall->imageGen : 0;
    int maxWallPx = (int)(fmax(fw, fh) * fmax(1.0, ds->scale));
    CGImageRef wallImg = wall ? wall->image : loadWallpaperFile(idx, ds->monitor, ds->wallpaperPath, maxWallPx, &wallGen);
    bool wallFromShot = (wall != NULL && wall->image != NULL && !wall->fallback);
    CGRect wallRect = CGRectMake(0, 0, fw, fh);
    if (wallFromShot) {
        wallRect = wall->relative
            ? wall->bounds
            : CGRectMake(wall->bounds.origin.x - ds->frame.origin.x,
                         wall->bounds.origin.y - ds->frame.origin.y,
                         wall->bounds.size.width, wall->bounds.size.height);
    }

    slideBeginChanges();
    d->root.frame = CGRectMake(0, 0, fw, fh);
    d->root.backgroundColor = NULL;

    // 1. Backdrop layer behind everything (macOS wallpaper with optional blur
    //    and dimming scrim, or solid backdropColor).
    CALayer *backdrop = [CALayer layer];
    backdrop.frame = CGRectMake(0, 0, fw, fh);
    backdrop.masksToBounds = YES;
    CGColorRef bgColor = makeColor(spec->backdrop);
    backdrop.backgroundColor = bgColor;
    CGColorRelease(bgColor);
    if (spec->backdropWallpaper && wallImg) {
        CGImageRef bgImg = (spec->backdropBlur > 0.5)
            ? blurredWallpaperFor(idx, ds->monitor, wallImg, wallGen, spec->backdropBlur)
            : NULL;
        CALayer *wpBg = [CALayer layer];
        wpBg.frame = wallRect;
        wpBg.contents = (id)(bgImg ? bgImg : wallImg);
        wpBg.contentsGravity = wallFromShot ? kCAGravityResize : kCAGravityResizeAspectFill;
        [backdrop addSublayer:wpBg];
        if (spec->backdropDim > 0.001) {
            CALayer *scrim = [CALayer layer];
            scrim.frame = CGRectMake(0, 0, fw, fh);
            CGColorRef scrimCol = makeRGBA(0.0, 0.0, 0.0, spec->backdropDim);
            scrim.backgroundColor = scrimCol;
            CGColorRelease(scrimCol);
            [backdrop addSublayer:scrim];
        }
    }
    backdrop.opacity = 1.0f;
    [d->root addSublayer:backdrop];
    d->backdropLayer = backdrop;

    // 2. Stack layer: scales 1.0 -> zoom about the display centre.
    CALayer *stack = [CALayer layer];
    stack.bounds = CGRectMake(0, 0, fw, fh);
    stack.position = CGPointMake(fw / 2.0, fh / 2.0);
    stack.masksToBounds = NO;
    stack.transform = CATransform3DMakeScale(zoom, zoom, 1.0);
    [d->root addSublayer:stack];
    d->stackLayer = stack;

    // 3. Vertically stacked workspace rows.
    CALayer *rows = [CALayer layer];
    rows.anchorPoint = CGPointZero;
    rows.bounds = CGRectMake(0, 0, fw, fh);
    rows.position = CGPointMake(0, -ds->scrollY * rowStep);
    rows.masksToBounds = NO;
    [stack addSublayer:rows];
    d->rowsLayer = rows;

    CGColorRef activeCol = makeColor(spec->active);
    CGColorRef surfaceFill = makeRGBA(0.13, 0.14, 0.16, 0.96);
    CGColorRef emptyTint = makeRGBA(0.08, 0.09, 0.11, 0.35);
    CGColorRef blackCol = CGColorGetConstantColor(kCGColorBlack);

    for (int wi = 0; wi < ds->wsCount; wi++) {
        const OvWsSpec *ws = &ds->ws[wi];
        OvWsView *wv = &d->ws[wi];
        wv->n = ws->n;
        wv->panX = ws->panX;
        wv->winCount = ws->winCount;

        CALayer *row = [CALayer layer];
        row.anchorPoint = CGPointZero;
        row.frame = CGRectMake(0, wi * rowStep, fw, fh);
        row.masksToBounds = NO;
        [rows addSublayer:row];
        wv->rowLayer = row;

        // Workspace shadow behind the surface.
        CALayer *shadowL = [CALayer layer];
        shadowL.frame = CGRectMake(0, 0, fw, fh);
        shadowL.backgroundColor = surfaceFill;
        shadowL.cornerRadius = wsRadius;
        shadowL.cornerCurve = kCACornerCurveContinuous;
        if (spec->shadow) {
            shadowL.shadowColor = blackCol;
            shadowL.shadowOpacity = 0.55f;
            shadowL.shadowRadius = 22.0 / zoom;
            shadowL.shadowOffset = CGSizeMake(0, 8.0 / zoom);
            CGPathRef sp = CGPathCreateWithRoundedRect(CGRectMake(0, 0, fw, fh), wsRadius, wsRadius, NULL);
            shadowL.shadowPath = sp;
            CGPathRelease(sp);
        }
        [row addSublayer:shadowL];
        wv->shadowLayer = shadowL;

        // Clipped wallpaper surface (always crisp, unblurred).
        CALayer *wallClip = [CALayer layer];
        wallClip.frame = CGRectMake(0, 0, fw, fh);
        wallClip.masksToBounds = YES;
        wallClip.cornerRadius = wsRadius;
        wallClip.cornerCurve = kCACornerCurveContinuous;
        wallClip.backgroundColor = surfaceFill;
        if (wallImg) {
            CALayer *wp = [CALayer layer];
            wp.frame = wallRect;
            wp.contents = (id)wallImg;
            wp.contentsGravity = wallFromShot ? kCAGravityResize : kCAGravityResizeAspectFill;
            [wallClip addSublayer:wp];
            if (ws->empty) {
                CALayer *dim = [CALayer layer];
                dim.frame = CGRectMake(0, 0, fw, fh);
                dim.backgroundColor = emptyTint;
                [wallClip addSublayer:dim];
            }
        }
        [row addSublayer:wallClip];
        wv->wallpaperClip = wallClip;

        // Workspace border (behind scrolling windows that cross the edge,
        // or above wallpaper so the monitor frame stays clear).
        CALayer *wsBorder = [CALayer layer];
        wsBorder.frame = CGRectMake(0, 0, fw, fh);
        wsBorder.cornerRadius = wsRadius;
        wsBorder.cornerCurve = kCACornerCurveContinuous;
        [row addSublayer:wsBorder];
        wv->wsBorderLayer = wsBorder;

        // Horizontal window strip (unclipped: scrolling columns extend past workspace edges).
        CALayer *strip = [CALayer layer];
        strip.anchorPoint = CGPointZero;
        strip.bounds = CGRectMake(0, 0, fw, fh);
        strip.position = CGPointMake(-ws->panX, 0);
        strip.masksToBounds = NO;
        [row addSublayer:strip];
        wv->stripLayer = strip;

        CGFloat ringWidth = 3.0 / zoom;
        for (int k = 0; k < ws->winCount; k++) {
            const OvWinSpec *w = &ws->wins[k];
            OvWinView *winView = &wv->wins[k];
            winView->wid = w->wid;
            winView->floating = w->floating;
            strncpy(winView->app, w->app, sizeof(winView->app) - 1);
            strncpy(winView->title, w->title, sizeof(winView->title) - 1);

            CGRect local = CGRectMake(w->frame.origin.x - ds->frame.origin.x,
                                      w->frame.origin.y - ds->frame.origin.y,
                                      w->frame.size.width, w->frame.size.height);
            winView->localFrame = local;
            CGFloat winRad = slideCornerRadius(w->wid, 12.0);
            winView->radius = winRad;

            CALayer *container = [CALayer layer];
            container.frame = local;
            container.masksToBounds = NO;
            if (w->floating) {
                container.shadowColor = blackCol;
                container.shadowOpacity = 0.45f;
                container.shadowRadius = 14.0 / zoom;
                container.shadowOffset = CGSizeMake(0, 6.0 / zoom);
                CGFloat cr = fmin(winRad, fmin(local.size.width, local.size.height) * 0.5);
                CGPathRef sp = CGPathCreateWithRoundedRect(
                    CGRectMake(0, 0, local.size.width, local.size.height), cr, cr, NULL);
                container.shadowPath = sp;
                CGPathRelease(sp);
            }
            CALayer *content = makeWindowContentLayer(ds->monitor, w->wid, local, winRad, w->app, w->title,
                                                      ds->scale, zoom, spec->captures);
            [container addSublayer:content];

            CALayer *ring = [CALayer layer];
            ring.frame = CGRectInset(CGRectMake(0, 0, local.size.width, local.size.height), -ringWidth, -ringWidth);
            ring.cornerRadius = winRad + ringWidth;
            ring.cornerCurve = kCACornerCurveContinuous;
            ring.borderColor = activeCol;
            ring.borderWidth = ringWidth;
            ring.opacity = 0.0f;
            [container addSublayer:ring];

            [strip addSublayer:container];
            winView->container = container;
            winView->ring = ring;
        }

        // Workspace label pill in top-left corner of the workspace surface.
        if (spec->showLabels && ws->label[0]) {
            CGFloat inv = 1.0 / zoom;
            CGFloat pillH = 26.0 * inv;
            CGFloat fontSize = 13.0 * inv;
            NSString *lbl = [NSString stringWithUTF8String:ws->label];
            CGFloat estW = fmax(pillH, (CGFloat)lbl.length * fontSize * 0.65 + 16.0 * inv);
            CALayer *pill = [CALayer layer];
            pill.frame = CGRectMake(12.0 * inv, 12.0 * inv, estW, pillH);
            pill.cornerRadius = pillH * 0.35;
            pill.cornerCurve = kCACornerCurveContinuous;
            CGColorRef pBorder = makeRGBA(1.0, 1.0, 1.0, 0.22);
            pill.borderColor = pBorder;
            pill.borderWidth = 1.0 * inv;
            CGColorRelease(pBorder);

            CATextLayer *text = [CATextLayer layer];
            text.string = lbl;
            if (labelFont) text.font = labelFont;
            text.fontSize = fontSize;
            text.alignmentMode = kCAAlignmentCenter;
            text.truncationMode = kCATruncationEnd;
            text.contentsScale = ds->scale * fmax(1.0, zoom);
            CGColorRef white = makeRGBA(1.0, 1.0, 1.0, 0.96);
            text.foregroundColor = white;
            CGColorRelease(white);
            CGFloat th = fontSize * 1.25;
            text.frame = CGRectMake(4.0 * inv, (pillH - th) / 2.0, estW - 8.0 * inv, th);
            [pill addSublayer:text];

            [row addSublayer:pill];
            wv->labelLayer = pill;
            wv->labelBg = pill;
        }
    }

    // 4. Floating scratchpad shelf / dock at the bottom of the display (optional).
    if (ds->shelfCount > 0 && slideValidRect(ds->shelfFrame)) {
        CALayer *shelf = [CALayer layer];
        shelf.frame = ds->shelfFrame;
        shelf.cornerRadius = 18.0;
        shelf.cornerCurve = kCACornerCurveContinuous;
        CGColorRef shelfBg = makeRGBA(0.08, 0.09, 0.11, 0.82);
        CGColorRef shelfBorder = makeRGBA(1.0, 1.0, 1.0, 0.16);
        shelf.backgroundColor = shelfBg;
        shelf.borderColor = shelfBorder;
        shelf.borderWidth = 1.0;
        CGColorRelease(shelfBg);
        CGColorRelease(shelfBorder);
        if (spec->shadow) {
            shelf.shadowColor = blackCol;
            shelf.shadowOpacity = 0.50f;
            shelf.shadowRadius = 20.0;
            shelf.shadowOffset = CGSizeMake(0, 8.0);
            CGPathRef sp = CGPathCreateWithRoundedRect(shelf.bounds, 18.0, 18.0, NULL);
            shelf.shadowPath = sp;
            CGPathRelease(sp);
        }

        CGColorRef cardFilledBg = makeRGBA(0.15, 0.16, 0.19, 0.96);
        CGColorRef cardEmptyBg = makeRGBA(0.11, 0.12, 0.14, 0.72);
        CGColorRef badgeBorder = makeRGBA(1.0, 1.0, 1.0, 0.22);
        CGColorRef countBg = makeRGBA(0.06, 0.07, 0.09, 0.84);
        CGColorRef capBarBg = makeRGBA(0.05, 0.06, 0.08, 0.74);
        CGColorRef textBright = makeRGBA(1.0, 1.0, 1.0, 0.95);
        CGColorRef textMuted = makeRGBA(1.0, 1.0, 1.0, 0.45);

        for (int si = 0; si < ds->shelfCount; si++) {
            const OvShelfSpec *sp = &ds->shelf[si];
            OvShelfView *sv = &d->shelf[si];
            sv->n = sp->n;
            sv->showing = sp->showing;

            CGRect cardRect = CGRectMake(
                sp->rect.origin.x - ds->shelfFrame.origin.x,
                sp->rect.origin.y - ds->shelfFrame.origin.y,
                sp->rect.size.width,
                sp->rect.size.height);
            CGFloat cw = cardRect.size.width;
            CGFloat ch = cardRect.size.height;

            CALayer *card = [CALayer layer];
            card.frame = cardRect;
            card.cornerRadius = 12.0;
            card.cornerCurve = kCACornerCurveContinuous;
            card.masksToBounds = YES;
            card.backgroundColor = sp->winCount > 0 ? cardFilledBg : cardEmptyBg;

            Thumb *thumb = (spec->captures && sp->previewWid) ? slideThumbLookup(ds->monitor, sp->previewWid) : NULL;
            if (thumb && thumb->image && thumb->area.size.width > 0 && thumb->area.size.height > 0) {
                CALayer *thumbL = [CALayer layer];
                thumbL.frame = CGRectMake(0, 0, cw, ch);
                thumbL.contents = (id)thumb->image;
                CGFloat rx = (thumb->src.origin.x - thumb->area.origin.x) / thumb->area.size.width;
                CGFloat ry = (thumb->src.origin.y - thumb->area.origin.y) / thumb->area.size.height;
                CGFloat rw = thumb->src.size.width / thumb->area.size.width;
                CGFloat rh = thumb->src.size.height / thumb->area.size.height;
                rx = fmax(0.0, fmin(1.0, rx));
                ry = fmax(0.0, fmin(1.0, ry));
                rw = fmax(0.0, fmin(1.0 - rx, rw));
                rh = fmax(0.0, fmin(1.0 - ry, rh));
                thumbL.contentsRect = CGRectMake(rx, ry, rw, rh);
                thumbL.contentsGravity = kCAGravityResize;
                [card addSublayer:thumbL];

                if (sp->app[0]) {
                    CALayer *bar = [CALayer layer];
                    bar.frame = CGRectMake(0, ch - 20.0, cw, 20.0);
                    bar.backgroundColor = capBarBg;
                    CATextLayer *appLbl = [CATextLayer layer];
                    appLbl.string = [NSString stringWithUTF8String:sp->app];
                    if (titleFont) appLbl.font = titleFont;
                    appLbl.fontSize = 11.0;
                    appLbl.alignmentMode = kCAAlignmentCenter;
                    appLbl.truncationMode = kCATruncationEnd;
                    appLbl.contentsScale = ds->scale;
                    appLbl.foregroundColor = textBright;
                    appLbl.frame = CGRectMake(6.0, 3.0, fmax(1.0, cw - 12.0), 15.0);
                    [bar addSublayer:appLbl];
                    [card addSublayer:bar];
                }
            } else {
                CATextLayer *mid = [CATextLayer layer];
                NSString *txt = (sp->winCount > 0 && sp->app[0])
                    ? [NSString stringWithUTF8String:sp->app]
                    : @"Empty";
                mid.string = txt;
                if (sp->winCount > 0 && labelFont) mid.font = labelFont;
                else if (titleFont) mid.font = titleFont;
                mid.fontSize = sp->winCount > 0 ? 13.0 : 12.0;
                mid.alignmentMode = kCAAlignmentCenter;
                mid.truncationMode = kCATruncationEnd;
                mid.contentsScale = ds->scale;
                mid.foregroundColor = sp->winCount > 0 ? textBright : textMuted;
                mid.frame = CGRectMake(8.0, (ch - 18.0) / 2.0 + 6.0, fmax(1.0, cw - 16.0), 18.0);
                [card addSublayer:mid];
            }

            // Top-left key label pill (e.g. A, S, D).
            if (sp->label[0]) {
                NSString *lbl = [NSString stringWithUTF8String:sp->label];
                CGFloat bw = fmax(24.0, (CGFloat)lbl.length * 8.5 + 12.0);
                CALayer *badge = [CALayer layer];
                badge.frame = CGRectMake(7.0, 7.0, bw, 22.0);
                badge.cornerRadius = 7.0;
                badge.cornerCurve = kCACornerCurveContinuous;
                badge.borderColor = badgeBorder;
                badge.borderWidth = 1.0;

                CATextLayer *bt = [CATextLayer layer];
                bt.string = lbl;
                if (labelFont) bt.font = labelFont;
                bt.fontSize = 12.0;
                bt.alignmentMode = kCAAlignmentCenter;
                bt.truncationMode = kCATruncationEnd;
                bt.contentsScale = ds->scale;
                bt.foregroundColor = textBright;
                bt.frame = CGRectMake(2.0, 3.0, bw - 4.0, 16.0);
                [badge addSublayer:bt];

                [card addSublayer:badge];
                sv->badgeBg = badge;
            }

            // Top-right window count pill when multiple windows are stowed.
            if (sp->winCount > 1) {
                NSString *cntStr = [NSString stringWithFormat:@"%d", sp->winCount];
                CGFloat cntW = fmax(20.0, (CGFloat)cntStr.length * 7.5 + 10.0);
                CALayer *cnt = [CALayer layer];
                cnt.frame = CGRectMake(cw - cntW - 7.0, 7.0, cntW, 20.0);
                cnt.cornerRadius = 6.0;
                cnt.cornerCurve = kCACornerCurveContinuous;
                cnt.backgroundColor = countBg;
                cnt.borderColor = badgeBorder;
                cnt.borderWidth = 1.0;

                CATextLayer *ct = [CATextLayer layer];
                ct.string = cntStr;
                if (labelFont) ct.font = labelFont;
                ct.fontSize = 11.0;
                ct.alignmentMode = kCAAlignmentCenter;
                ct.contentsScale = ds->scale;
                ct.foregroundColor = textBright;
                ct.frame = CGRectMake(2.0, 2.5, cntW - 4.0, 15.0);
                [cnt addSublayer:ct];
                [card addSublayer:cnt];
            }

            [shelf addSublayer:card];
            sv->cardLayer = card;
        }

        CGColorRelease(cardFilledBg);
        CGColorRelease(cardEmptyBg);
        CGColorRelease(badgeBorder);
        CGColorRelease(countBg);
        CGColorRelease(capBarBg);
        CGColorRelease(textBright);
        CGColorRelease(textMuted);

        [d->root addSublayer:shelf];
        d->shelfLayer = shelf;
    }

    // 5. Drag ghost layer (hidden until drag starts).
    CALayer *drag = [CALayer layer];
    drag.hidden = YES;
    drag.opacity = 0.85f;
    drag.shadowColor = blackCol;
    drag.shadowOpacity = 0.5f;
    drag.shadowRadius = 18.0;
    drag.shadowOffset = CGSizeMake(0, 8.0);
    [d->root addSublayer:drag];
    d->dragLayer = drag;

    updateWsStyles(d, zoom);

    // Zoom-out entrance animation from 1.0 -> zoom.
    if (spec->animate && !(spec->motion.ease && spec->motion.duration <= 0)) {
        [backdrop addAnimation:slideAnimate(spec->motion, kOpacityKey, @0.0, @1.0, 0) forKey:kOpacityKey];
        [stack addAnimation:slideAnimate(spec->motion, kScaleKey, @1.0, @(zoom), 0) forKey:kScaleKey];
        if (d->shelfLayer) {
            CGFloat toY = d->shelfLayer.position.y;
            [d->shelfLayer addAnimation:slideAnimate(spec->motion, kOpacityKey, @0.0, @1.0, 0) forKey:kOpacityKey];
            [d->shelfLayer addAnimation:slideAnimate(spec->motion, kPosYKey, @(toY + 24.0), @(toY), 0) forKey:kPosYKey];
        }
        for (int wi = 0; wi < ds->wsCount; wi++) {
            OvWsView *wv = &d->ws[wi];
            if (wv->labelLayer) {
                [wv->labelLayer addAnimation:slideAnimate(spec->motion, kOpacityKey, @0.0, @1.0, 0) forKey:kOpacityKey];
            }
            if (wi == ds->activeWs) {
                if (wv->wallpaperClip) {
                    [wv->wallpaperClip addAnimation:slideAnimate(spec->motion, kCornerKey, @0.0, @(wsRadius), 0) forKey:kCornerKey];
                }
                if (wv->shadowLayer) {
                    [wv->shadowLayer addAnimation:slideAnimate(spec->motion, kCornerKey, @0.0, @(wsRadius), 0) forKey:kCornerKey];
                    if (spec->shadow) {
                        [wv->shadowLayer addAnimation:slideAnimate(spec->motion, kShadowOpKey, @0.0, @0.55, 0) forKey:kShadowOpKey];
                    }
                }
            }
        }
    }

    CGColorRelease(activeCol);
    CGColorRelease(surfaceFill);
    CGColorRelease(emptyTint);
    slideCommitChanges();

    slidePlaceOverlay(d->wid, &d->placed, &d->placedScale, ds->frame, ds->scale);
    slideOrderOverlay(d->wid, &d->shown, true, OVERVIEW_LEVEL);
}

// ---------------------------------------------------------------------------
// Lua reading helpers
// ---------------------------------------------------------------------------

static void readColorField(lua_State *L, int index, const char *key, CGFloat out[4], const CGFloat fallback[4]) {
    memcpy(out, fallback, sizeof(CGFloat) * 4);
    lua_getfield(L, index, key);
    if (lua_type(L, -1) == LUA_TTABLE) {
        for (int i = 0; i < 4; i++) {
            lua_rawgeti(L, -1, i + 1);
            double v = luaL_optnumber(L, -1, fallback[i]);
            out[i] = isfinite(v) ? fmin(1.0, fmax(0.0, v)) : fallback[i];
            lua_pop(L, 1);
        }
    }
    lua_pop(L, 1);
}

static void readStringField(lua_State *L, int index, const char *key, char *buf, size_t size) {
    buf[0] = '\0';
    lua_getfield(L, index, key);
    if (lua_type(L, -1) == LUA_TSTRING) {
        const char *s = lua_tostring(L, -1);
        if (s) {
            strncpy(buf, s, size - 1);
            buf[size - 1] = '\0';
        }
    }
    lua_pop(L, 1);
}

static bool readBoolField(lua_State *L, int index, const char *key, bool fallback) {
    lua_getfield(L, index, key);
    bool v = lua_isnil(L, -1) ? fallback : (lua_toboolean(L, -1) != 0);
    lua_pop(L, 1);
    return v;
}

// overviewOpen(spec): opens (or rebuilds in-place when animate=false) the niri
// overview on every listed display.
int l_overviewOpen(lua_State *L) {
    luaL_checktype(L, 1, LUA_TTABLE);
    OvOpenSpec *spec = calloc(1, sizeof(OvOpenSpec));
    if (!spec) {
        lua_pushboolean(L, 0);
        return 1;
    }

    double zoom = slideNumberField(L, 1, "zoom", 0.5);
    spec->zoom = isfinite(zoom) ? fmin(0.95, fmax(0.1, zoom)) : 0.5;
    double gap = slideNumberField(L, 1, "gap", 24.0);
    spec->gap = isfinite(gap) ? fmax(0.0, gap) : 24.0;
    double radius = slideNumberField(L, 1, "radius", 12.0);
    spec->radius = isfinite(radius) ? fmax(0.0, radius) : 12.0;
    spec->shadow = readBoolField(L, 1, "shadow", true);
    spec->showLabels = readBoolField(L, 1, "showLabels", true);
    spec->captures = readBoolField(L, 1, "captures", true);
    spec->animate = readBoolField(L, 1, "animate", true);
    spec->backdropWallpaper = readBoolField(L, 1, "backdropWallpaper", true);
    double bBlur = slideNumberField(L, 1, "backdropBlur", 20.0);
    spec->backdropBlur = isfinite(bBlur) ? fmin(100.0, fmax(0.0, bBlur)) : 20.0;
    double bDim = slideNumberField(L, 1, "backdropDim", 0.35);
    spec->backdropDim = isfinite(bDim) ? fmin(1.0, fmax(0.0, bDim)) : 0.35;

    const CGFloat defBg[4] = { 0.149, 0.149, 0.149, 1.0 };
    const CGFloat defActive[4] = { 0.424, 0.600, 0.729, 1.0 };
    const CGFloat defInactive[4] = { 0.349, 0.349, 0.349, 0.667 };
    const CGFloat defDrop[4] = { 0.35, 0.60, 1.0, 1.0 };
    readColorField(L, 1, "backdrop", spec->backdrop, defBg);
    readColorField(L, 1, "active", spec->active, defActive);
    readColorField(L, 1, "inactive", spec->inactive, defInactive);
    readColorField(L, 1, "dropColor", spec->dropColor, defDrop);

    lua_getfield(L, 1, "motion");
    spec->motion = slideReadMotion(L, -1, slideDefaultMotion());
    lua_pop(L, 1);

    lua_getfield(L, 1, "displays");
    if (lua_type(L, -1) == LUA_TTABLE) {
        lua_Integer dn = luaL_len(L, -1);
        for (lua_Integer di = 1; di <= dn && spec->displayCount < MAX_OVERVIEW_DISPLAYS; di++) {
            lua_rawgeti(L, -1, di);
            if (lua_type(L, -1) != LUA_TTABLE) { lua_pop(L, 1); continue; }
            OvDisplaySpec *ds = &spec->displays[spec->displayCount];
            lua_getfield(L, -1, "frame");
            ds->frame = slideReadRect(L, -1);
            lua_pop(L, 1);
            if (!slideValidRect(ds->frame)) { lua_pop(L, 1); continue; }
            double sc = slideNumberField(L, -1, "scale", 1.0);
            ds->scale = (isfinite(sc) && sc > 0) ? sc : 1.0;
            readStringField(L, -1, "uuid", ds->monitor, sizeof(ds->monitor));
            readStringField(L, -1, "wallpaperPath", ds->wallpaperPath, sizeof(ds->wallpaperPath));
            ds->scrollY = slideNumberField(L, -1, "scrollY", 1.0) - 1.0; // Lua 1-based -> C 0-based
            ds->activeWs = (int)slideNumberField(L, -1, "activeWs", 1.0) - 1;
            ds->selectedWin = (uint32_t)slideNumberField(L, -1, "selectedWin", 0);
            ds->hoveredWin = (uint32_t)slideNumberField(L, -1, "hoveredWin", 0);
            int drop = (int)slideNumberField(L, -1, "dropWs", 0);
            ds->dropWs = drop > 0 ? drop - 1 : -1;
            int hovShelf = (int)slideNumberField(L, -1, "hoveredShelf", 0);
            ds->hoveredShelf = hovShelf > 0 ? hovShelf - 1 : -1;
            int drpShelf = (int)slideNumberField(L, -1, "dropShelf", 0);
            ds->dropShelf = drpShelf > 0 ? drpShelf - 1 : -1;

            lua_getfield(L, -1, "shelfFrame");
            ds->shelfFrame = slideReadRect(L, -1);
            lua_pop(L, 1);

            lua_getfield(L, -1, "shelf");
            if (lua_type(L, -1) == LUA_TTABLE) {
                lua_Integer sn = luaL_len(L, -1);
                for (lua_Integer si = 1; si <= sn && ds->shelfCount < MAX_OVERVIEW_SHELF; si++) {
                    lua_rawgeti(L, -1, si);
                    if (lua_type(L, -1) != LUA_TTABLE) { lua_pop(L, 1); continue; }
                    OvShelfSpec *sp = &ds->shelf[ds->shelfCount];
                    sp->n = (int)slideNumberField(L, -1, "n", 0);
                    sp->showing = readBoolField(L, -1, "showing", false);
                    sp->winCount = (int)slideNumberField(L, -1, "winCount", 0);
                    sp->previewWid = (uint32_t)slideNumberField(L, -1, "previewWid", 0);
                    lua_getfield(L, -1, "rect");
                    sp->rect = slideReadRect(L, -1);
                    lua_pop(L, 1);
                    readStringField(L, -1, "label", sp->label, sizeof(sp->label));
                    readStringField(L, -1, "app", sp->app, sizeof(sp->app));
                    if (slideValidRect(sp->rect)) ds->shelfCount++;
                    lua_pop(L, 1);
                }
            }
            lua_pop(L, 1); // shelf

            lua_getfield(L, -1, "workspaces");
            if (lua_type(L, -1) == LUA_TTABLE) {
                lua_Integer wn = luaL_len(L, -1);
                for (lua_Integer wi = 1; wi <= wn && ds->wsCount < MAX_OVERVIEW_WS; wi++) {
                    lua_rawgeti(L, -1, wi);
                    if (lua_type(L, -1) != LUA_TTABLE) { lua_pop(L, 1); continue; }
                    OvWsSpec *ws = &ds->ws[ds->wsCount++];
                    ws->n = (int)slideNumberField(L, -1, "n", 0);
                    ws->showing = readBoolField(L, -1, "showing", false);
                    ws->empty = readBoolField(L, -1, "empty", false);
                    ws->panX = slideNumberField(L, -1, "panX", 0.0);
                    readStringField(L, -1, "label", ws->label, sizeof(ws->label));

                    lua_getfield(L, -1, "windows");
                    if (lua_type(L, -1) == LUA_TTABLE) {
                        lua_Integer kn = luaL_len(L, -1);
                        for (lua_Integer k = 1; k <= kn && ws->winCount < MAX_OVERVIEW_WINS; k++) {
                            lua_rawgeti(L, -1, k);
                            if (lua_type(L, -1) != LUA_TTABLE) { lua_pop(L, 1); continue; }
                            OvWinSpec *w = &ws->wins[ws->winCount];
                            w->wid = (uint32_t)slideNumberField(L, -1, "wid", 0);
                            lua_getfield(L, -1, "frame");
                            w->frame = slideReadRect(L, -1);
                            lua_pop(L, 1);
                            w->floating = readBoolField(L, -1, "floating", false);
                            w->focused = readBoolField(L, -1, "focused", false);
                            readStringField(L, -1, "app", w->app, sizeof(w->app));
                            readStringField(L, -1, "title", w->title, sizeof(w->title));
                            if (w->wid && slideValidRect(w->frame)) ws->winCount++;
                            lua_pop(L, 1);
                        }
                    }
                    lua_pop(L, 1); // windows
                    lua_pop(L, 1); // ws
                }
            }
            lua_pop(L, 1); // workspaces
            if (ds->wsCount > 0) spec->displayCount++;
            lua_pop(L, 1); // display
        }
    }
    lua_pop(L, 1); // displays

    if (spec->displayCount == 0) {
        free(spec);
        lua_pushboolean(L, 0);
        return 1;
    }

    __block bool ok = false;
    dispatch_sync(slideQueue(), ^{
        ensureKeysAndFonts();
        ovGeneration++;
        ovClosingGen = 0;
        if (ovCloseTimer) {
            dispatch_source_set_timer(ovCloseTimer, DISPATCH_TIME_FOREVER, DISPATCH_TIME_FOREVER, 0);
        }
        ovZoom = spec->zoom;
        ovGap = spec->gap;
        ovRadius = spec->radius;
        ovShadow = spec->shadow;
        ovShowLabels = spec->showLabels;
        memcpy(ovActiveColor, spec->active, sizeof(ovActiveColor));
        memcpy(ovInactiveColor, spec->inactive, sizeof(ovInactiveColor));
        memcpy(ovDropColor, spec->dropColor, sizeof(ovDropColor));
        ovMotion = spec->motion;

        captureVisibleWindows(spec);

        for (int i = spec->displayCount; i < MAX_OVERVIEW_DISPLAYS; i++) {
            OvDisplayView *d = &ovDisplays[i];
            clearDisplayLayers(d);
            slideReleaseOverlay(&d->wid, &d->context, &d->root, &d->shown, &d->placed, &d->placedScale);
            clearWallpaperCacheSlot(i);
        }
        ovDisplayCount = spec->displayCount;
        for (int i = 0; i < spec->displayCount; i++) {
            buildDisplay(i, spec);
            if (ovDisplays[i].shown) ok = true;
        }
        releaseBlurContext();
        ovOpen = ok;
    });

    free(spec);
    lua_pushboolean(L, ok);
    return 1;
}

// overviewUpdate(state): updates scrollY, per-workspace panX, activeWs,
// selectedWin, hoveredWin, dropWs on each display (animated or immediate).
typedef struct {
    bool hasScrollY;
    double scrollY;
    int activeWs;
    uint32_t selectedWin;
    uint32_t hoveredWin;
    int dropWs;
    int hoveredShelf;
    int dropShelf;
    int panCount;
    double panX[MAX_OVERVIEW_WS];
} OvDisplayUpdate;

typedef struct {
    bool animate;
    Motion motion;
    int displayCount;
    OvDisplayUpdate displays[MAX_OVERVIEW_DISPLAYS];
} OvUpdateSpec;

int l_overviewUpdate(lua_State *L) {
    luaL_checktype(L, 1, LUA_TTABLE);
    OvUpdateSpec *u = calloc(1, sizeof(OvUpdateSpec));
    if (!u) return 0;
    u->animate = readBoolField(L, 1, "animate", true);
    lua_getfield(L, 1, "motion");
    bool hasMotion = lua_type(L, -1) == LUA_TTABLE;
    if (hasMotion) u->motion = slideReadMotion(L, -1, slideDefaultMotion());
    lua_pop(L, 1);

    lua_getfield(L, 1, "displays");
    if (lua_type(L, -1) == LUA_TTABLE) {
        lua_Integer dn = luaL_len(L, -1);
        for (lua_Integer di = 1; di <= dn && u->displayCount < MAX_OVERVIEW_DISPLAYS; di++) {
            lua_rawgeti(L, -1, di);
            if (lua_type(L, -1) != LUA_TTABLE) { lua_pop(L, 1); continue; }
            OvDisplayUpdate *du = &u->displays[u->displayCount++];
            lua_getfield(L, -1, "scrollY");
            if (lua_isnumber(L, -1)) {
                du->hasScrollY = true;
                du->scrollY = lua_tonumber(L, -1) - 1.0;
            }
            lua_pop(L, 1);
            du->activeWs = (int)slideNumberField(L, -1, "activeWs", 1.0) - 1;
            du->selectedWin = (uint32_t)slideNumberField(L, -1, "selectedWin", 0);
            du->hoveredWin = (uint32_t)slideNumberField(L, -1, "hoveredWin", 0);
            int drop = (int)slideNumberField(L, -1, "dropWs", 0);
            du->dropWs = drop > 0 ? drop - 1 : -1;
            int hovShelf = (int)slideNumberField(L, -1, "hoveredShelf", 0);
            du->hoveredShelf = hovShelf > 0 ? hovShelf - 1 : -1;
            int drpShelf = (int)slideNumberField(L, -1, "dropShelf", 0);
            du->dropShelf = drpShelf > 0 ? drpShelf - 1 : -1;

            lua_getfield(L, -1, "panX");
            if (lua_type(L, -1) == LUA_TTABLE) {
                lua_Integer pn = luaL_len(L, -1);
                for (lua_Integer p = 1; p <= pn && du->panCount < MAX_OVERVIEW_WS; p++) {
                    lua_rawgeti(L, -1, p);
                    double v = luaL_optnumber(L, -1, 0.0);
                    du->panX[du->panCount++] = isfinite(v) ? v : 0.0;
                    lua_pop(L, 1);
                }
            }
            lua_pop(L, 1);
            lua_pop(L, 1);
        }
    }
    lua_pop(L, 1);

    dispatch_async(slideQueue(), ^{
        if (ovOpen) {
            Motion m = hasMotion ? u->motion : ovMotion;
            bool anim = u->animate && !(m.ease && m.duration <= 0);
            slideBeginChanges();
            for (int i = 0; i < u->displayCount && i < ovDisplayCount; i++) {
                OvDisplayView *d = &ovDisplays[i];
                const OvDisplayUpdate *du = &u->displays[i];
                if (du->hasScrollY && d->rowsLayer) {
                    CGFloat fromY = ((CALayer *)d->rowsLayer.presentationLayer ?: d->rowsLayer).position.y;
                    CGFloat toY = -du->scrollY * d->rowStep;
                    d->scrollY = du->scrollY;
                    [d->rowsLayer removeAnimationForKey:kPosYKey];
                    d->rowsLayer.position = CGPointMake(0, toY);
                    if (anim && fabs(toY - fromY) >= 0.5) {
                        [d->rowsLayer addAnimation:slideAnimate(m, kPosYKey, @(fromY), @(toY), 0) forKey:kPosYKey];
                    }
                }
                for (int wi = 0; wi < du->panCount && wi < d->wsCount; wi++) {
                    OvWsView *wv = &d->ws[wi];
                    if (!wv->stripLayer) continue;
                    CGFloat fromX = ((CALayer *)wv->stripLayer.presentationLayer ?: wv->stripLayer).position.x;
                    CGFloat toX = -du->panX[wi];
                    wv->panX = du->panX[wi];
                    [wv->stripLayer removeAnimationForKey:kPosXKey];
                    wv->stripLayer.position = CGPointMake(toX, 0);
                    if (anim && fabs(toX - fromX) >= 0.5) {
                        [wv->stripLayer addAnimation:slideAnimate(m, kPosXKey, @(fromX), @(toX), 0) forKey:kPosXKey];
                    }
                }
                bool styleChanged = (d->activeWs != du->activeWs || d->selectedWin != du->selectedWin
                    || d->hoveredWin != du->hoveredWin || d->dropWs != du->dropWs
                    || d->hoveredShelf != du->hoveredShelf || d->dropShelf != du->dropShelf);
                d->activeWs = du->activeWs;
                d->selectedWin = du->selectedWin;
                d->hoveredWin = du->hoveredWin;
                d->dropWs = du->dropWs;
                d->hoveredShelf = du->hoveredShelf;
                d->dropShelf = du->dropShelf;
                if (styleChanged) updateWsStyles(d, ovZoom);
            }
            slideCommitChanges();
        }
        free(u);
    });
    return 0;
}

// overviewDrag(specOrNil): shows/moves the floating drag ghost on the display
// holding the pointer, or hides it when spec is nil/false.
int l_overviewDrag(lua_State *L) {
    if (lua_isnoneornil(L, 1) || (lua_isboolean(L, 1) && !lua_toboolean(L, 1))) {
        dispatch_async(slideQueue(), ^{
            if (!ovOpen) return;
            slideBeginChanges();
            for (int i = 0; i < ovDisplayCount; i++) {
                OvDisplayView *d = &ovDisplays[i];
                d->dragWid = 0;
                d->dropWs = -1;
                d->dropShelf = -1;
                if (d->dragLayer) {
                    d->dragLayer.hidden = YES;
                    removeSublayersRecursive(d->dragLayer);
                }
                updateWsStyles(d, ovZoom);
            }
            slideCommitChanges();
        });
        return 0;
    }

    luaL_checktype(L, 1, LUA_TTABLE);
    int displayIdx = (int)slideNumberField(L, 1, "display", 1.0) - 1;
    uint32_t targetWid = (uint32_t)slideNumberField(L, 1, "wid", 0);
    lua_getfield(L, 1, "frame");
    CGRect frame = slideReadRect(L, -1); // display-local rect
    lua_pop(L, 1);
    int dropWs = (int)slideNumberField(L, 1, "dropWs", 0) - 1;
    int dropShelf = (int)slideNumberField(L, 1, "dropShelf", 0) - 1;
    bool useCaptures = readBoolField(L, 1, "captures", true);
    char app[64], title[128];
    readStringField(L, 1, "app", app, sizeof(app));
    readStringField(L, 1, "title", title, sizeof(title));
    NSString *appNs = [[NSString alloc] initWithUTF8String:app];
    NSString *titleNs = [[NSString alloc] initWithUTF8String:title];

    dispatch_async(slideQueue(), ^{
        if (ovOpen && slideValidRect(frame)) {
            slideBeginChanges();
            for (int i = 0; i < ovDisplayCount; i++) {
                OvDisplayView *d = &ovDisplays[i];
                bool here = (i == displayIdx);
                int nextDropWs = here ? dropWs : -1;
                int nextDropShelf = here ? dropShelf : -1;
                bool styleChanged = (d->dragWid != targetWid || d->dropWs != nextDropWs || d->dropShelf != nextDropShelf);
                d->dragWid = targetWid;
                d->dropWs = nextDropWs;
                d->dropShelf = nextDropShelf;
                if (d->dragLayer) {
                    if (!here) {
                        d->dragLayer.hidden = YES;
                    } else {
                        bool rebuild = d->dragLayer.hidden || d->dragLayer.sublayers.count == 0
                            || fabs(d->dragLayer.bounds.size.width - frame.size.width) > 1.0
                            || fabs(d->dragLayer.bounds.size.height - frame.size.height) > 1.0;
                        d->dragLayer.frame = frame;
                        d->dragLayer.hidden = NO;
                        if (rebuild) {
                            removeSublayersRecursive(d->dragLayer);
                            CGFloat r = slideCornerRadius(targetWid, 10.0) * ovZoom;
                            CALayer *card = makeWindowContentLayer(d->monitor, targetWid, frame, r,
                                [appNs UTF8String], [titleNs UTF8String], d->scale, 1.0, useCaptures);
                            CGColorRef activeCol = makeColor(ovActiveColor);
                            card.borderColor = activeCol;
                            card.borderWidth = 2.0;
                            CGColorRelease(activeCol);
                            [d->dragLayer addSublayer:card];
                            CGFloat cr = fmin(r, fmin(frame.size.width, frame.size.height) * 0.5);
                            CGPathRef sp = CGPathCreateWithRoundedRect(
                                CGRectMake(0, 0, frame.size.width, frame.size.height), cr, cr, NULL);
                            d->dragLayer.shadowPath = sp;
                            CGPathRelease(sp);
                        }
                    }
                }
                if (styleChanged) updateWsStyles(d, ovZoom);
            }
            slideCommitChanges();
        }
        [appNs release];
        [titleNs release];
    });
    return 0;
}

// overviewClose(spec): animates zoom back to 1.0 on each display's target
// workspace & horizontal panX, fades backdrop/labels out, then orders out.
// Returns the animation duration in seconds.
typedef struct {
    bool hasScrollY;
    double scrollY;
    int targetWs;
    bool hasPanX;
    double panX;
} OvCloseTarget;

typedef struct {
    Motion motion;
    int targetCount;
    OvCloseTarget targets[MAX_OVERVIEW_DISPLAYS];
} OvCloseSpec;

int l_overviewClose(lua_State *L) {
    OvCloseSpec *spec = calloc(1, sizeof(OvCloseSpec));
    if (!spec) {
        lua_pushnumber(L, 0);
        return 1;
    }
    bool hasMotion = false;
    if (lua_type(L, 1) == LUA_TTABLE) {
        lua_getfield(L, 1, "motion");
        if (lua_type(L, -1) == LUA_TTABLE) {
            hasMotion = true;
            spec->motion = slideReadMotion(L, -1, slideDefaultMotion());
        }
        lua_pop(L, 1);

        lua_getfield(L, 1, "displays");
        if (lua_type(L, -1) == LUA_TTABLE) {
            lua_Integer dn = luaL_len(L, -1);
            for (lua_Integer di = 1; di <= dn && spec->targetCount < MAX_OVERVIEW_DISPLAYS; di++) {
                lua_rawgeti(L, -1, di);
                if (lua_type(L, -1) != LUA_TTABLE) { lua_pop(L, 1); continue; }
                OvCloseTarget *t = &spec->targets[spec->targetCount++];
                lua_getfield(L, -1, "scrollY");
                if (lua_isnumber(L, -1)) {
                    t->hasScrollY = true;
                    t->scrollY = lua_tonumber(L, -1) - 1.0;
                }
                lua_pop(L, 1);
                t->targetWs = (int)slideNumberField(L, -1, "targetWs", 0) - 1;
                lua_getfield(L, -1, "panX");
                if (lua_isnumber(L, -1)) {
                    t->hasPanX = true;
                    t->panX = lua_tonumber(L, -1);
                }
                lua_pop(L, 1);
                lua_pop(L, 1);
            }
        }
        lua_pop(L, 1);
    }

    __block double duration = 0;
    dispatch_sync(slideQueue(), ^{
        if (!ovOpen) return;
        Motion m = hasMotion ? spec->motion : ovMotion;
        bool anim = !(m.ease && m.duration <= 0);
        ovGeneration++;
        unsigned gen = ovGeneration;

        if (!anim) {
            stopOverviewOnQueue();
            return;
        }

        double maxDur = 0;
        slideBeginChanges();
        for (int i = 0; i < ovDisplayCount; i++) {
            OvDisplayView *d = &ovDisplays[i];
            if (!d->stackLayer) continue;
            if (d->dragLayer) d->dragLayer.hidden = YES;

            int targetWs = d->activeWs;
            double targetScrollY = d->scrollY;
            bool hasPan = false;
            double targetPanX = 0;
            if (i < spec->targetCount) {
                if (spec->targets[i].hasScrollY) targetScrollY = spec->targets[i].scrollY;
                if (spec->targets[i].targetWs >= 0) targetWs = spec->targets[i].targetWs;
                if (spec->targets[i].hasPanX) {
                    hasPan = true;
                    targetPanX = spec->targets[i].panX;
                }
            }

            // Zoom stackLayer smoothly back to 1.0.
            CALayer *presStack = (CALayer *)d->stackLayer.presentationLayer ?: d->stackLayer;
            NSNumber *fromScale = [presStack valueForKeyPath:@"transform.scale"] ?: @(ovZoom);
            [d->stackLayer removeAnimationForKey:kScaleKey];
            d->stackLayer.transform = CATransform3DIdentity;
            CABasicAnimation *zoomAnim = slideAnimate(m, kScaleKey, fromScale, @1.0, 0);
            [d->stackLayer addAnimation:zoomAnim forKey:kScaleKey];
            maxDur = fmax(maxDur, zoomAnim.duration);

            // Pan rowsLayer to centre on the target workspace.
            if (d->rowsLayer) {
                CGFloat fromY = ((CALayer *)d->rowsLayer.presentationLayer ?: d->rowsLayer).position.y;
                CGFloat toY = -targetScrollY * d->rowStep;
                [d->rowsLayer removeAnimationForKey:kPosYKey];
                d->rowsLayer.position = CGPointMake(0, toY);
                if (fabs(toY - fromY) >= 0.5) {
                    CABasicAnimation *pa = slideAnimate(m, kPosYKey, @(fromY), @(toY), 0);
                    [d->rowsLayer addAnimation:pa forKey:kPosYKey];
                    maxDur = fmax(maxDur, pa.duration);
                }
            }

            // Fade backdrop out.
            if (d->backdropLayer) {
                CGFloat fromOp = ((CALayer *)d->backdropLayer.presentationLayer ?: d->backdropLayer).opacity;
                [d->backdropLayer removeAnimationForKey:kOpacityKey];
                d->backdropLayer.opacity = 0.0f;
                [d->backdropLayer addAnimation:slideAnimate(m, kOpacityKey, @(fromOp), @0.0, 0) forKey:kOpacityKey];
            }

            // Fade & tuck the floating scratchpad shelf out.
            if (d->shelfLayer) {
                CALayer *presShelf = (CALayer *)d->shelfLayer.presentationLayer ?: d->shelfLayer;
                CGFloat fromOp = presShelf.opacity;
                CGFloat fromY = presShelf.position.y;
                [d->shelfLayer removeAnimationForKey:kOpacityKey];
                [d->shelfLayer removeAnimationForKey:kPosYKey];
                d->shelfLayer.opacity = 0.0f;
                d->shelfLayer.position = CGPointMake(d->shelfLayer.position.x, fromY + 20.0);
                [d->shelfLayer addAnimation:slideAnimate(m, kOpacityKey, @(fromOp), @0.0, 0) forKey:kOpacityKey];
                [d->shelfLayer addAnimation:slideAnimate(m, kPosYKey, @(fromY), @(fromY + 20.0), 0) forKey:kPosYKey];
            }

            // Un-round target workspace corners & fade shadows, borders, labels, rings.
            for (int wi = 0; wi < d->wsCount; wi++) {
                OvWsView *wv = &d->ws[wi];
                if (wv->labelLayer) {
                    wv->labelLayer.opacity = 0.0f;
                    [wv->labelLayer addAnimation:slideAnimate(m, kOpacityKey, @1.0, @0.0, 0) forKey:kOpacityKey];
                }
                if (wv->wsBorderLayer) {
                    wv->wsBorderLayer.opacity = 0.0f;
                    [wv->wsBorderLayer addAnimation:slideAnimate(m, kOpacityKey, @1.0, @0.0, 0) forKey:kOpacityKey];
                }
                // Keep window rings visible throughout zoom-in; settle their
                // stroke back to 1:1 width (3pt) on the target workspace so the
                // hand-off to border.m's live rings underneath is seamless.
                for (int k = 0; k < wv->winCount; k++) {
                    OvWinView *win = &wv->wins[k];
                    if (win->ring && win->ring.opacity > 0.0f) {
                        CGFloat rw = 3.0;
                        win->ring.frame = CGRectInset(
                            CGRectMake(0, 0, win->localFrame.size.width, win->localFrame.size.height), -rw, -rw);
                        win->ring.cornerRadius = win->radius + rw;
                        win->ring.borderWidth = rw;
                    }
                }
                if (wi == targetWs) {
                    if (wv->wallpaperClip) {
                        CGFloat fromR = wv->wallpaperClip.cornerRadius;
                        wv->wallpaperClip.cornerRadius = 0;
                        [wv->wallpaperClip addAnimation:slideAnimate(m, kCornerKey, @(fromR), @0.0, 0) forKey:kCornerKey];
                    }
                    if (wv->shadowLayer) {
                        CGFloat fromR = wv->shadowLayer.cornerRadius;
                        wv->shadowLayer.cornerRadius = 0;
                        wv->shadowLayer.shadowOpacity = 0;
                        [wv->shadowLayer addAnimation:slideAnimate(m, kCornerKey, @(fromR), @0.0, 0) forKey:kCornerKey];
                        if (ovShadow) {
                            [wv->shadowLayer addAnimation:slideAnimate(m, kShadowOpKey, @0.55, @0.0, 0) forKey:kShadowOpKey];
                        }
                    }
                    if (hasPan && wv->stripLayer) {
                        CGFloat fromX = ((CALayer *)wv->stripLayer.presentationLayer ?: wv->stripLayer).position.x;
                        CGFloat toX = -targetPanX;
                        [wv->stripLayer removeAnimationForKey:kPosXKey];
                        wv->stripLayer.position = CGPointMake(toX, 0);
                        if (fabs(toX - fromX) >= 0.5) {
                            CABasicAnimation *xa = slideAnimate(m, kPosXKey, @(fromX), @(toX), 0);
                            [wv->stripLayer addAnimation:xa forKey:kPosXKey];
                            maxDur = fmax(maxDur, xa.duration);
                        }
                    }
                }
            }
        }
        slideCommitChanges();

        ovClosingGen = gen;
        duration = maxDur;
        if (ovCloseTimer) {
            dispatch_source_set_timer(ovCloseTimer,
                dispatch_time(DISPATCH_TIME_NOW, (int64_t)(fmax(0.01, maxDur) * NSEC_PER_SEC)),
                DISPATCH_TIME_FOREVER, 0);
        }
    });

    free(spec);
    lua_pushnumber(L, duration);
    return 1;
}

// overviewStop(): tears down overview overlays immediately without animation.
int l_overviewStop(lua_State *L) {
    (void)L;
    dispatch_sync(slideQueue(), ^{
        stopOverviewOnQueue();
    });
    return 0;
}

// ---------------------------------------------------------------------------
// Lifecycle (called from slide.m)
// ---------------------------------------------------------------------------

void overviewInit(void) {
    memset(ovDisplays, 0, sizeof(ovDisplays));
    ovDisplayCount = 0;
    ovOpen = false;
    ovGeneration = 0;
    ovClosingGen = 0;
    ovCloseTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, slideQueue());
    dispatch_source_set_timer(ovCloseTimer, DISPATCH_TIME_FOREVER, DISPATCH_TIME_FOREVER, 0);
    dispatch_source_set_event_handler_f(ovCloseTimer, ovCloseFinished);
    dispatch_resume(ovCloseTimer);
}

void overviewStopNow(void) {
    stopOverviewOnQueue();
}

void overviewCancelTimers(void) {
    ovGeneration++;
    ovClosingGen = 0;
    if (ovCloseTimer) {
        dispatch_source_cancel(ovCloseTimer);
        dispatch_release(ovCloseTimer);
        ovCloseTimer = NULL;
    }
}

void overviewReleaseAll(void) {
    stopOverviewOnQueue();
    clearWallpaperCaches();
    for (int i = 0; i < MAX_OVERVIEW_DISPLAYS; i++) {
        OvDisplayView *d = &ovDisplays[i];
        slideReleaseOverlay(&d->wid, &d->context, &d->root, &d->shown, &d->placed, &d->placedScale);
    }
    if (labelFont) { CFRelease(labelFont); labelFont = NULL; }
    if (appFont) { CFRelease(appFont); appFont = NULL; }
    if (titleFont) { CFRelease(titleFont); titleFont = NULL; }
}
