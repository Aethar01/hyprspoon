-- hyprspoon/ffm.lua: Focus follows mouse.

local M = {}
package.loaded["hyprspoon.ffm"] = M

local S = require("hyprspoon.state")
local Util = require("hyprspoon.util")
local Focus = require("hyprspoon.focus")
local Spaces = require("hyprspoon.spaces")
local Scroll = require("hyprspoon.scroll")

-- ---------------------------------------------------------------------------
-- Focus follows mouse
-- ---------------------------------------------------------------------------
--
-- Focus changes as soon as the pointer crosses into another standard window.
-- The last hovered window is remembered so ordinary movement inside one
-- window doesn't repeatedly walk the full window list or call :focus().
-- With hyprspoon.native.hover that happens outside Lua: its tap resolves the
-- window under the pointer from the snapshot (handed over as Focus builds
-- it) and calls onPointer only when that window changes.

-- The window the pointer is waiting to focus; one reusable delayed timer
-- (restarted on each crossing) rather than a new timer per crossing.
local ffmPending = nil
-- Edge zone ("ws<n>:left" | "ws<n>:right") already triggered without the
-- pointer leaving it, so resting on a screen edge never chains through columns.
local edgeTriggered = nil

-- Set while the screen is locked: the pointer still moves under the lock
-- screen, and focusing windows behind it leaves our record of focus wrong.
local locked = false

local hover = nil -- hyprspoon.native.hover, once started

-- True while the session is behind the lock screen (or another user's).
-- Asked of the system rather than tracked from events: after sleeping while
-- locked the unlock notification isn't reliably delivered, and a missed one
-- would leave hover focus paused for good.
local function sessionLocked()
    local props = hs.caffeinate.sessionProperties()
    if not props then return false end
    return props.CGSSessionScreenIsLocked == true or props.kCGSSessionOnConsoleKey == false
end

-- macOS restores focus as it likes on unlock, often without a focus event
-- for the window we last recorded. A stale record makes hover skip the
-- window that really needs focus, so read the real one back. After a wake
-- apps are reactivated and windows moved back onto displays for seconds
-- afterwards, so look again a few times.
local resyncTimers = {}

local function stopResync()
    for _, t in ipairs(resyncTimers) do t:stop() end
    resyncTimers = {}
end

local function resyncFocus()
    local actual = Util.focusedWindow()
    S.ffmFocusedID = actual and actual:id() or nil
    S.ffmLastWindow = nil
    Focus.invalidateWindowCache()
end

local function reconcileAfterWake(forceRetile)
    if locked or not S.running.windowFilter then return end
    local fixed = 0
    local Tracker = package.loaded["hyprspoon.tracker"]
    if Tracker and Tracker.reconcile then fixed = fixed + (Tracker.reconcile() or 0) end
    if Spaces.reconcile then fixed = fixed + (Spaces.reconcile() or 0) end
    if forceRetile or fixed > 0 then
        local Layout = package.loaded["hyprspoon.layout"]
        if Layout and Layout.scheduleRetile then Layout.scheduleRetile(true) end
    end
end

local function unlock()
    locked = false
    if hover then hover.forget() end
    stopResync()
    for i, delay in ipairs({ 0.5, 1.5, 3 }) do
        resyncTimers[i] = hs.timer.doAfter(delay, resyncFocus)
    end
    resyncTimers[#resyncTimers + 1] = hs.timer.doAfter(0.6, function() reconcileAfterWake(true) end)
    resyncTimers[#resyncTimers + 1] = hs.timer.doAfter(2.0, function() reconcileAfterWake(false) end)
end

-- Whether the pointer is over a menu or popup rather than the window
-- `entry` under it: a context menu reaching past its window, a menu bar
-- menu, a dropdown or anything else kept above the windows, or a window
-- the focused app drew that we don't manage (its own popups). Focusing the
-- window underneath would close it. Asked of WindowServer only as focus is
-- about to change, and only with hyprspoon.native.hover.
local function overPopup(point, entry)
    if not hover then return false end
    local id, pid, layer = hover.topAt(point.x, point.y)
    if not id or (entry and id == entry.id) or Util.windowKinds[id] == "standard"
       or Util.windowKinds[id] == "subwindow" then
        return false
    end
    if layer > 0 then return true end
    local focusedPid = S.ffmFocusedID and Util.pidByID[S.ffmFocusedID]
    return focusedPid ~= nil and pid == focusedPid
end

local function ffmFocusPending()
    local entry = ffmPending
    ffmPending = nil
    if not entry or S.dragState or S.barDragging or S.overviewOpen or locked then return end
    local point = hs.mouse.absolutePosition()
    -- Screen edge of a full-screen scrolling column: focus that side's next column.
    if entry.edge then
        if overPopup(point, nil) then
            edgeTriggered = nil
            if hover then hover.forget() end
            return
        end
        if not Util.pointInFrame(point, entry.edge.frame) then return end
        local curEdge = Focus.snapshotEdgeAt and Focus.snapshotEdgeAt(point)
        if not curEdge or curEdge.edgeKey ~= entry.edge.edgeKey then return end
        edgeTriggered = entry.edge.edgeKey
        S.intent = nil
        Scroll.focusEdge(entry.edge.key, entry.edge.side)
        return
    end
    -- Over no window: a display with nothing on it takes focus, unless a
    -- menu bar dropdown or popup is open under the pointer.
    if entry.nothing then
        if overPopup(point, nil) then
            S.ffmLastWindow = nil
            if hover then hover.forget() end
            return
        end
        if not Focus.snapshotEntryAt(point) then Spaces.pointerOverNothing(point) end
        return
    end
    if not Util.pointInFrame(point, entry.frame) then return end
    -- By id: the snapshot may have been rebuilt since.
    local under = Focus.snapshotEntryAt(point)
    if not under or under.id ~= entry.id then return end
    if S.ffmFocusedID ~= entry.id and overPopup(point, entry) then
        -- Report the next move even over the same window: once the menu
        -- has gone, it focuses as usual.
        S.ffmLastWindow = nil
        hover.forget()
        return
    end
    if S.ffmFocusedID ~= entry.id and Scroll.pointerMayFocus(entry.id) then
        -- The pointer is the user's say: it overrides any request of ours.
        S.intent = nil
        -- Scrolling columns don't centre on what the pointer focuses.
        S.ffmFocus = { id = entry.id, time = hs.timer.secondsSinceEpoch() }
        Focus.request(entry.win)
    end
end

local NOTHING = { nothing = true }
local overNothing = false

-- The pointer is at `point`, over a window other than last time (or we
-- can't tell: no snapshot). `resolved` may supply an already-computed entry.
local function onPointer(point, resolved, hasResolved)
    if not S.cfg.focusFollowsMouse or S.dragState or S.barDragging or S.overviewOpen then return end
    -- The pointer moving is the surest sign the lock screen has gone, even
    -- when no unlock notification came.
    if locked then
        if sessionLocked() then return end
        unlock()
    end

    local edge = Focus.snapshotEdgeAt and Focus.snapshotEdgeAt(point) or nil
    if edge then
        overNothing = false
        S.ffmLastWindow = nil
        if edgeTriggered ~= edge.edgeKey then
            ffmPending = { edge = edge }
            S.running.ffmTimer:start()
        end
        return
    end
    edgeTriggered = nil

    local entry = hasResolved and resolved or Focus.snapshotEntryAt(point)
    S.ffmLastWindow = entry
    if entry then
        overNothing = false
        if S.ffmFocusedID ~= entry.id then
            -- Only focus once the pointer has settled, so skimming across
            -- windows doesn't flicker focus through each of them.
            ffmPending = entry
            S.running.ffmTimer:start()
        else
            ffmPending = nil
        end
    elseif not overNothing then
        overNothing = true
        ffmPending = NOTHING
        S.running.ffmTimer:start()
    end
end

-- Every pointer movement, without hyprspoon.native.hover.
local function onMouseMoved(event)
    -- Keyboard warps already chose their target; the hover notification must
    -- not start a competing focus-follows-mouse request.
    if event:getProperty(hs.eventtap.event.properties.eventSourceUserData) == Util.WARP_MOUSE_EVENT then
        return false
    end
    if not S.cfg.focusFollowsMouse or S.dragState then
        return false
    end

    local point = event:location()

    -- Fast path: still inside the same window (no accessibility calls).
    local entry, hasResolved = nil, false
    if not locked and S.ffmSnapshot then
        local edge = Focus.snapshotEdgeAt and Focus.snapshotEdgeAt(point) or nil
        if edge then
            if edgeTriggered == edge.edgeKey then return false end
            onPointer(point, nil, false)
            return false
        end
        edgeTriggered = nil
        entry = Focus.snapshotEntryAt(point)
        hasResolved = true
        if entry and entry == S.ffmLastWindow then return false end
        if not entry and overNothing then return false end
    end

    onPointer(point, entry, hasResolved)
    return false
end

-- The snapshot Focus just built, for hyprspoon.native.hover to look windows up in.
-- Not while locked: every movement must reach onPointer then.
local function snapshotBuilt(entries, unmanaged, edges)
    if not hover or locked then return end
    local list = {}
    for i, entry in ipairs(entries) do
        local f = entry.frame
        list[i] = {
            id = entry.id,
            pid = Util.pidByID[entry.id] or entry.win:pid(),
            floating = S.autoFloat[entry.id] == true,
            frame = { x = f.x, y = f.y, w = f.w, h = f.h },
        }
    end
    local frames = {}
    for i, f in ipairs(unmanaged or {}) do frames[i] = { x = f.x, y = f.y, w = f.w, h = f.h } end
    local edgeFrames = {}
    for i, e in ipairs(edges or {}) do
        local f = e.frame
        edgeFrames[i] = { x = f.x, y = f.y, w = f.w, h = f.h }
    end
    hover.snapshot(list, frames, Util.FFM_SNAPSHOT_TTL, edgeFrames)
end

-- The snapshot is out of date.
local function snapshotDropped()
    overNothing = false
    if hover then hover.invalidate() end
end

-- Watches the pointer: natively if hyprspoon.native.hover is built, else with an
-- event tap calling onMouseMoved. Skipped when focusFollowsMouse is off so
-- ordinary pointer movement never crosses into Lua for nothing.
local function start()
    if not S.cfg.focusFollowsMouse then return end
    local native = Util.native("hover")
    if native and native.start(function(x, y) onPointer({ x = x, y = y }) end, Util.WARP_MOUSE_EVENT) then
        hover = native
        return
    end
    if Util.disableFeature then
        local reason = native and "event tap could not start"
            or (Util.nativeError and Util.nativeError("hover")) or "unavailable"
        Util.disableFeature("nativeHover", reason, "using Lua event tap fallback")
    end
    S.running.moveTap = hs.eventtap.new({ hs.eventtap.event.types.mouseMoved }, onMouseMoved):start()
end

local function onSessionEvent(event)
    local w = hs.caffeinate.watcher
    if event == w.screensDidLock or event == w.sessionDidResignActive
       or event == w.systemWillSleep or event == w.screensDidSleep then
        locked = true
        snapshotDropped()
        ffmPending = nil
        edgeTriggered = nil
        stopResync()
        if S.dragState then
            local Mouse = package.loaded["hyprspoon.mouse"]
            if Mouse and Mouse.stop then Mouse.stop() end
        end
    elseif event == w.screensDidUnlock or event == w.sessionDidBecomeActive
       or event == w.systemDidWake or event == w.screensDidWake then
        -- Waking shows the lock screen first; stay paused until it's gone.
        if not sessionLocked() then unlock() end
    end
end

-- Forgets the window waiting for the hover timer (reload, shutdown).
local function stop()
    ffmPending = nil
    edgeTriggered = nil
    overNothing = false
    locked = false
    stopResync()
    if hover then hover.stop() end
    hover = nil
end

M.start = start
M.stop = stop
M.snapshotBuilt = snapshotBuilt
M.snapshotDropped = snapshotDropped
M.onSessionEvent = onSessionEvent
M.ffmFocusPending = ffmFocusPending
M.onMouseMoved = onMouseMoved

return M
