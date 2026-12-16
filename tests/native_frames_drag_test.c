// Unit tests for drag.c lift/park/unlift state machine and frameAt geometry.
#include <ApplicationServices/ApplicationServices.h>
#include <CoreGraphics/CoreGraphics.h>
#include <assert.h>
#include <math.h>
#include <stdio.h>
#include <string.h>

#include "../hyprspoon/native/frames.h"

static int setCalls = 0;
static uint32_t lastSetWid = 0;
static CGRect lastSetTarget;
static int clearSoleCalls = 0;
static uint32_t lastClearedWid = 0;
static int waitCalls = 0;

void framesSet(pid_t pid, uint32_t wid, CGRect target, double duration, bool sole) {
    (void)pid;
    (void)duration;
    (void)sole;
    setCalls++;
    lastSetWid = wid;
    lastSetTarget = target;
}

void framesClearSole(uint32_t wid) {
    clearSoleCalls++;
    lastClearedWid = wid;
}

void framesWait(pid_t pid) {
    (void)pid;
    waitCalls++;
}

void framesRaise(pid_t pid, uint32_t wid) {
    (void)pid;
    (void)wid;
}

void framesShowTab(pid_t pid, uint32_t wid, uint32_t shown, CFStringRef title) {
    (void)pid;
    (void)wid;
    (void)shown;
    (void)title;
}

dispatch_queue_t framesWorker(pid_t pid) {
    (void)pid;
    return NULL;
}

#include "../hyprspoon/native/drag.c"

static int previewCalls = 0;
static uint32_t previewWid = 0;
static CGRect previewRect;
static void testPreview(uint32_t wid, const CGRect *r) {
    previewCalls++;
    previewWid = wid;
    if (r) previewRect = *r;
}

int main(void) {
    // 1. claimLift rejects mismatched serials and accepts matching LIFT_WAITING.
    liftState = LIFT_WAITING;
    liftSerial = 7;
    liftPid = 1234;
    liftWid = 42;
    liftPark = CGRectMake(1439, 899, 600, 400);
    liftLast = CGRectMake(100, 100, 600, 400);
    liftScale = 0.9;
    liftPreview = testPreview;

    assert(!claimLift(6));
    assert(liftState == LIFT_WAITING && setCalls == 0);

    assert(claimLift(7));
    assert(liftState == LIFT_TAKEN);
    assert(setCalls == 1 && lastSetWid == 42 && lastSetTarget.origin.x == 1439);
    assert(previewCalls == 1 && previewWid == 42 && fabs(previewRect.size.width - 540) < 0.01);

    // Duplicate claim fails once LIFT_TAKEN.
    assert(!claimLift(7));

    // 2. unlift(frame, false) moves window back and clears sole.
    CGRect back = CGRectMake(200, 150, 600, 400);
    assert(unlift(&back, false));
    assert(liftState == LIFT_NONE);
    assert(setCalls == 2 && lastSetTarget.origin.x == 200 && lastSetTarget.origin.y == 150);
    assert(clearSoleCalls == 1 && lastClearedWid == 42);

    // 3. unlift(NULL, true) (discard) clears state & sole WITHOUT moving window.
    liftState = LIFT_TAKEN;
    liftKept = true;
    liftWid = 99;
    liftLast = CGRectMake(50, 50, 500, 300);
    setCalls = 0;
    clearSoleCalls = 0;
    assert(unlift(NULL, true));
    assert(liftState == LIFT_NONE && !liftKept);
    assert(setCalls == 0);
    assert(clearSoleCalls == 1 && lastClearedWid == 99);

    // 4. frameAt move & resize clamping.
    memset(&drag, 0, sizeof(drag));
    drag.move = true;
    drag.frame = CGRectMake(100, 200, 500, 400);
    drag.start = CGPointMake(150, 250);
    CGRect moved = frameAt(CGPointMake(200, 310));
    assert(moved.origin.x == 150 && moved.origin.y == 260 && moved.size.width == 500);

    drag.move = false;
    drag.xBranch = 'b';
    drag.yBranch = 'a';
    drag.minW = 240;
    drag.minH = 140;
    CGRect resized = frameAt(CGPointMake(550, -50)); // shrink beyond minW and minH
    assert(resized.size.width == 240 && resized.origin.x == 100 + (500 - 240));
    assert(resized.size.height == 140 && resized.origin.y == 200);

    printf("Native drag tests passed\n");
    return 0;
}
