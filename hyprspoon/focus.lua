-- hyprspoon/focus.lua: Internal focus tracking and the window snapshot used for hit testing.

local M = {}
package.loaded["hyprspoon.focus"] = M

local S = require("hyprspoon.state")
local Util = require("hyprspoon.util")
local Tree = require("hyprspoon.tree")
local Spaces = require("hyprspoon.spaces")
local Border = require("hyprspoon.border")
local Ffm = require("hyprspoon.ffm")
local Layout = require("hyprspoon.layout")
local Hooks = require("hyprspoon.hooks")
local Scroll = require("hyprspoon.scroll")

-- ---------------------------------------------------------------------------
-- Internal focus
-- ---------------------------------------------------------------------------
--
-- Focus is recorded when macOS reports it *and* when we ask for it, so the
-- model is right immediately after our own actions. If macOS then moves focus
-- elsewhere within REASSERT_WINDOW of one of our requests (it does this when
-- windows close or open), the request is re-applied.

local REASSERT_WINDOW = 0.4
S.intent = nil -- { id =, time = } for our most recent focus request
S.requestedFocus = nil -- id of our latest win:focus(), until macOS confirms
local focusCheck = nil

-- A snapshot of standard, visible window frames in z-order, shared by focus
-- follows mouse (so mouse movement never makes accessibility calls), hit
-- testing and directional focus. It is dropped whenever windows move, appear,
-- disappear or change focus.
S.ffmLastWindow = nil   -- snapshot entry under the pointer
S.ffmSnapshot = nil
S.ffmFocusedID = nil    -- tracked from windowFocused, avoids an AX query

local function noteFocus(win)
    local id = win:id()
    if not id then return end
    for i = #Util.focusHistory, 1, -1 do
        if Util.focusHistory[i] == id then table.remove(Util.focusHistory, i) end
    end
    table.insert(Util.focusHistory, 1, id)
    local dropped = Util.focusHistory[21]
    Util.focusHistory[21] = nil
    if dropped then Util.focusTimes[dropped] = nil end
    Util.focusTimes[id] = hs.timer.secondsSinceEpoch()
    Util.winByID[id] = Util.winByID[id] or win
    if not Util.pidByID[id] and win.pid then Util.pidByID[id] = win:pid() end
    S.ffmFocusedID = id
    Border.focused(win)
    Layout.focused(id)
    Hooks.fire("focus")
end

-- The window focused last, if macOS focused `win` because that one is
-- closing or minimizing: it reports the next window focused before the
-- close or minimize itself, and by then a closed window has no role. Only
-- asked of the same app's windows (its pick on a close) and parked ones,
-- so focus follows mouse pays nothing for it.
local function goneBefore(win)
    local id = Util.focusHistory[1]
    local last = Util.winByID[id]
    if not last or last:id() ~= id or id == win:id() then return nil end
    if (Util.pidByID[id] or last:pid()) ~= win:pid() and not Spaces.isHidden(win:id()) then
        return nil
    end
    local role = last:role()
    if role == nil or role == "" or last:isMinimized() then return id end
end

-- Our requests that a newer one replaced before macOS confirmed them: id ->
-- when. macOS's report of each still comes, often late (focusing through
-- WindowServer doesn't wait for the app; median 70ms, up to 1.7s measured),
-- and must not take focus back from the newer request: moving the pointer
-- from A to B and back to A would otherwise leave focus and the ring on B.
local ECHO_WINDOW = 2
local superseded = {}

-- macOS's report that `id` has focus is the late echo of a request of ours
-- since replaced (each echo is expected once).
local function isEcho(id)
    local t = superseded[id]
    if not t then return false end
    superseded[id] = nil
    return hs.timer.secondsSinceEpoch() - t < ECHO_WINDOW
end

-- Whether a window of the same app is stacked above `id` and overlaps it,
-- from the last snapshot (no accessibility calls): then focusing it needs a
-- raise. Disjoint tiles never do. Without a snapshot, floats are raised and
-- tiles aren't.
local function covered(id)
    local snapshot = S.ffmSnapshot
    if not snapshot then return S.autoFloat[id] == true end
    local target
    for _, entry in ipairs(snapshot.entries) do
        if entry.id == id then target = entry.frame break end
    end
    if not target then return S.autoFloat[id] == true end
    local pid = Util.pidByID[id]
    for _, entry in ipairs(snapshot.entries) do
        if entry.id == id then return false end
        local f = entry.frame
        if (not pid or Util.pidByID[entry.id] == pid)
           and f.x < target.x + target.w and target.x < f.x + f.w
           and f.y < target.y + target.h and target.y < f.y + f.h then
            return true
        end
    end
    return false
end

-- Asks for focus on `win`, counting it focused from now on rather than from
-- macOS's report.
local function request(win)
    local id = win:id()
    if not id then return end
    local now = hs.timer.secondsSinceEpoch()
    -- Prune stale echo records whose macOS notifications were coalesced or dropped.
    for oldId, t in pairs(superseded) do
        if now - t >= ECHO_WINDOW then superseded[oldId] = nil end
    end
    local previous = S.requestedFocus
    if previous and previous ~= id then superseded[previous] = now end
    superseded[id] = nil
    -- Between two windows of the app already in front, bringing the app to
    -- the front changes nothing: only a raise makes it switch windows.
    local from = S.ffmFocusedID
    local pid = Util.pidByID[id] or (win.pid and win:pid())
    if pid then Util.pidByID[id] = pid end
    -- After reload there may be no recorded focus; a raise also switches
    -- between same-app windows before the first focus notification arrives.
    local raise = from == nil or covered(id) or (from ~= nil and from ~= id and pid ~= nil and Util.pidByID[from] == pid)
    noteFocus(win)
    S.requestedFocus = id
    Util.focusWindow(win, raise)
end

-- Focus a window on our own initiative.
local function focus(win)
    if not win then return end
    -- Nothing to defend if it's already focused (no focus event would clear
    -- the request, and it would then undo the next thing the user does).
    if S.cfg.reassertFocus and S.ffmFocusedID ~= win:id() then
        S.intent = { id = win:id(), time = hs.timer.secondsSinceEpoch() }
    end
    request(win)
    -- If macOS never reports the focus (an unresponsive app), our record would
    -- stay wrong and focus-follows-mouse would skip that window. Check once.
    if not focusCheck then
        focusCheck = hs.timer.delayed.new(0.5, function()
            if S.requestedFocus then
                local actual = Util.focusedWindow()
                S.ffmFocusedID = actual and actual:id() or nil
                S.requestedFocus = nil
            end
        end)
    end
    focusCheck:start()
end

-- Cached PiP windows on S.pipCache: pipFilter:getWindows() walks every tracked
-- app on each call, so only refresh when pipFilter reports a change.
local function invalidatePipCache()
    S.pipCache = nil
end

-- The window actions apply to: our own record of focus, falling back to
-- macOS's when an app we don't track (ignored apps) is frontmost. Never a
-- window parked on another workspace.
local function currentWindow()
    local actual
    if S.running.pipFilter then
        local pips = S.pipCache
        if pips == nil then
            pips = S.running.pipFilter:getWindows() or {}
            S.pipCache = pips
        end
        if #pips > 0 then
            actual = Util.focusedWindow()
            if Util.isPictureInPicture(actual) then return nil end
        end
    end
    local id = Util.focusHistory[1]
    local win = id and Util.winByID[id]
    if win and win:id() == id and not Spaces.isHidden(id)
       and not (S.fullscreen and S.fullscreen[id]) and not (S.offSpace and S.offSpace[id])
       and not Scroll.isAway(id) and not (win.isMinimized and win:isMinimized()) then
        local front = hs.application.frontmostApplication()
        local pid = Util.pidByID[id] or (win.pid and win:pid())
        if pid then Util.pidByID[id] = pid end
        if front and pid and front:pid() == pid then return win end
    end
    actual = actual or Util.focusedWindow()
    if actual and Spaces.isHidden(actual:id()) then return nil end
    return actual
end

-- Rebuilds the snapshot shortly after invalidations go quiet, so the next
-- mouse move doesn't pay for several accessibility calls per window.
S.ffmPrebuild = nil

local function invalidateWindowCache()
    local hadSnapshot = S.ffmSnapshot ~= nil
    S.ffmSnapshot = nil
    S.ffmLastWindow = nil
    if hadSnapshot then Ffm.snapshotDropped() end
    if S.ffmPrebuild and (hadSnapshot or not (S.ffmPrebuild.running and S.ffmPrebuild:running())) then
        S.ffmPrebuild:start()
    end
end

-- `fresh` rebuilds the snapshot even if it hasn't expired, for callers that
-- run rarely and need to be right (or run just after a Space switch).
local function windowSnapshot(fresh)
    local now = hs.timer.secondsSinceEpoch()
    if fresh or not S.ffmSnapshot or now - S.ffmSnapshot.time > Util.FFM_SNAPSHOT_TTL then
        local entries = {}
        -- PiP is an unmanaged overlay: remember its bounds solely so hover
        -- focus doesn't steal focus for the tile underneath it.
        local unmanaged = {}
        if S.running.pipFilter then
            local pips = S.pipCache
            if pips == nil then
                pips = S.running.pipFilter:getWindows() or {}
                S.pipCache = pips
            end
            for _, win in ipairs(pips) do
                local f = win:frame()
                if f then unmanaged[#unmanaged + 1] = f end
            end
        end
        -- orderedWindows() enumerates every app over AX, even though the
        -- filter already tracks our visible, standard windows. WindowServer
        -- supplies live stacking order and floating geometry in one call.
        if S.running.windowFilter then
            local byID, tileRects, seen = {}, {}, {}
            local pidMap = Util.pidByID
            local disjointTiles = true
            for _, win in ipairs(Util.managedWindows()) do
                local id = win:id()
                if id and not Spaces.isHidden(id) and not Scroll.isAway(id) then
                    byID[id] = win
                    local pid = (pidMap and pidMap[id]) or (win.pid and win:pid())
                    if pid and pidMap then pidMap[id] = pid end
                    local tile = Tree.rectFor(id)
                    if tile then tileRects[id] = tile end
                    if tile and not S.autoFloat[id] then
                        if disjointTiles then
                            for _, entry in ipairs(entries) do
                                local f = entry.frame
                                if tile.x < f.x + f.w and f.x < tile.x + tile.w
                                   and tile.y < f.y + f.h and f.y < tile.y + tile.h then
                                    disjointTiles = false
                                    break
                                end
                            end
                        end
                        entries[#entries + 1] = { win = win, id = id, pid = pid, frame = tile }
                    else
                        disjointTiles = false
                    end
                end
            end
            -- Non-overlapping tiles need no stacking-order query at all.
            if disjointTiles then
                local edges = Scroll.edgeZones and Scroll.edgeZones() or {}
                S.ffmSnapshot = { time = now, entries = entries, unmanaged = unmanaged, edges = edges }
                Ffm.snapshotBuilt(entries, unmanaged, edges)
                return entries
            end
            entries = {}
            for _, info in ipairs(hs.window.list(true) or {}) do
                local id = info.kCGWindowNumber
                local win = byID[id]
                if win then
                    local b = info.kCGWindowBounds
                    local frame = tileRects[id] or hs.geometry.rect(b.X, b.Y, b.Width, b.Height)
                    entries[#entries + 1] = { win = win, id = id, pid = pidMap and pidMap[id], frame = frame }
                    seen[id] = true
                end
            end
            -- Some accessory windows don't appear in WindowServer's list.
            for id, win in pairs(byID) do
                if S.autoFloat[id] and not seen[id] then
                    local f = win:frame()
                    if f then entries[#entries + 1] = { win = win, id = id, pid = pidMap and pidMap[id], frame = f } end
                end
            end
        end
        local edges = Scroll.edgeZones and Scroll.edgeZones() or {}
        S.ffmSnapshot = { time = now, entries = entries, unmanaged = unmanaged, edges = edges }
        Ffm.snapshotBuilt(entries, unmanaged, edges)
    end
    return S.ffmSnapshot.entries
end

S.ffmPrebuild = hs.timer.delayed.new(0.15, function()
    if S.ffmSnapshot or S.dragState or not S.cfg.focusFollowsMouse then return end
    -- Our own layout is still echoing back; wait for it to go quiet.
    if hs.timer.secondsSinceEpoch() < S.settleUntil then
        S.ffmPrebuild:start()
        return
    end
    windowSnapshot(true)
end)

-- Floats are meant to sit on top, so they win over whatever tile is actually
-- stacked above them (a buried float is still reachable). The exception is
-- a float under a window of its own app: the app ordered them (floats of the
-- focused app aren't re-raised), and the window the user sees wins.
local function snapshotEntryAt(point, fresh)
    local entries = windowSnapshot(fresh)
    for _, frame in ipairs(S.ffmSnapshot.unmanaged or {}) do
        if Util.pointInFrame(point, frame) then return nil end
    end
    local top = nil
    for _, entry in ipairs(entries) do
        if Util.pointInFrame(point, entry.frame) then top = entry break end
    end
    if not top or S.autoFloat[top.id] then return top end
    local pidMap = Util.pidByID
    local topPid = top.pid or (pidMap and pidMap[top.id]) or top.win:pid()
    for _, entry in ipairs(entries) do
        if S.autoFloat[entry.id] and Util.pointInFrame(point, entry.frame) then
            local entryPid = entry.pid or (pidMap and pidMap[entry.id]) or entry.win:pid()
            if entryPid ~= topPid then return entry end
        end
    end
    return top
end

local function snapshotEdgeAt(point, fresh)
    windowSnapshot(fresh)
    local snap = S.ffmSnapshot
    local edges = snap and snap.edges
    if not edges or #edges == 0 then return nil end
    for _, frame in ipairs(snap.unmanaged or {}) do
        if Util.pointInFrame(point, frame) then return nil end
    end
    local entry = snapshotEntryAt(point)
    if entry and S.autoFloat[entry.id] then return nil end
    for _, edge in ipairs(edges) do
        if Util.pointInFrame(point, edge.frame) then return edge end
    end
    return nil
end

local function windowUnderPoint(point, fresh)
    local entry = snapshotEntryAt(point, fresh)
    return entry and entry.win
end

-- Stops the delayed timers and clears cached references.
local function stop()
    if S.ffmPrebuild then S.ffmPrebuild:stop() end
    if focusCheck then focusCheck:stop() end
    superseded = {}
    S.pipCache = nil
    S.ffmSnapshot = nil
    S.ffmLastWindow = nil
    S.ffmFocusedID = nil
    S.intent = nil
    S.requestedFocus = nil
end

M.stop = stop
M.invalidatePipCache = invalidatePipCache
M.REASSERT_WINDOW = REASSERT_WINDOW
M.noteFocus = noteFocus
M.goneBefore = goneBefore
M.focus = focus
M.request = request
M.covered = covered
M.isEcho = isEcho
M.currentWindow = currentWindow
M.invalidateWindowCache = invalidateWindowCache
M.windowSnapshot = windowSnapshot
M.snapshotEntryAt = snapshotEntryAt
M.snapshotEdgeAt = snapshotEdgeAt
M.windowUnderPoint = windowUnderPoint

return M
