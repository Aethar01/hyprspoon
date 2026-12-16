// Unit tests for frames.c request table coalescing, cleanup, eviction, and limits.
#include <ApplicationServices/ApplicationServices.h>
#include <CoreGraphics/CoreGraphics.h>
#include <assert.h>
#include <stdio.h>

#include "../hyprspoon/native/frames.h"

// Stubs for sibling translation units in frames.so.
void dragRegister(lua_State *L) { (void)L; }
void dragStop(void) {}
void focusRegister(lua_State *L) { (void)L; }
void tabsRegister(lua_State *L) { (void)L; }
void tabsCancel(void) {}
void tabsCancelApp(pid_t pid) { (void)pid; }
void tabsStop(void) {}
void tabsRemember(pid_t pid, uint32_t wid, AXUIElementRef element) { (void)pid; (void)wid; (void)element; }
bool tabsSelect(pid_t pid, uint32_t shown, CFStringRef title) { (void)pid; (void)shown; (void)title; return false; }

#include "../hyprspoon/native/frames.c"

int main(void) {
    assert(MAX_APPS >= 256);

    // 1. Request creation, lookup, and idle cleanup via maybeRemoveRequestLocked.
    os_unfair_lock_lock(&requestsLock);
    Request *r1 = requestFor(101, true);
    assert(r1 != NULL && requestCount == 1);
    r1->pending = true;
    r1->generation = 1;
    maybeRemoveRequestLocked(r1);
    assert(requestCount == 1); // pending request must stay

    r1->pending = false;
    r1->animating = true;
    maybeRemoveRequestLocked(r1);
    assert(requestCount == 1); // animating request must stay

    r1->animating = false;
    r1->sole = true;
    maybeRemoveRequestLocked(r1);
    assert(requestCount == 1); // sole (drag) request must stay
    os_unfair_lock_unlock(&requestsLock);

    // framesClearSole clears sole and reaps the idle slot.
    framesClearSole(101);
    os_unfair_lock_lock(&requestsLock);
    assert(requestCount == 0 && requestFor(101, false) == NULL);

    // 2. Eviction when table is full skips pending/animating and prefers non-sole idle slots.
    for (uint32_t i = 1; i <= MAX_REQUESTS; i++) {
        Request *r = requestFor(i, true);
        assert(r != NULL);
        r->sole = (i != 10); // only wid 10 is non-sole idle
        r->pending = (i <= 5);
        r->animating = (i > 5 && i <= 9);
    }
    assert(requestCount == MAX_REQUESTS);
    Request *evicted = requestFor(9999, true);
    assert(evicted != NULL && evicted->wid == 9999);
    assert(requestFor(10, false) == NULL); // wid 10 was chosen over sole & active slots
    assert(requestFor(1, false) != NULL && requestFor(6, false) != NULL);

    // Reset.
    requestCount = 0;
    evictCursor = 0;
    os_unfair_lock_unlock(&requestsLock);

    // 3. rectFinite rejects NaN/Inf.
    assert(rectFinite(CGRectMake(0, 0, 100, 100)));
    assert(!rectFinite(CGRectMake(NAN, 0, 100, 100)));
    assert(!rectFinite(CGRectMake(0, INFINITY, 100, 100)));

    printf("Native frames tests passed\n");
    return 0;
}
