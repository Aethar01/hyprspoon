-- hyprspoon/spaces.lua: Numbered workspaces, kept by the window manager itself.

local M = {}
package.loaded["hyprspoon.spaces"] = M

local S = require("hyprspoon.state")
local Util = require("hyprspoon.util")
local Tree = require("hyprspoon.tree")
local Focus = require("hyprspoon.focus")
local Discover = require("hyprspoon.discover")
local Layout = require("hyprspoon.layout")
local Bar = require("hyprspoon.bar")
local Hud = require("hyprspoon.hud")
local Border = require("hyprspoon.border")
local Restore = require("hyprspoon.restore")
local Slide = require("hyprspoon.slide")
local Hooks = require("hyprspoon.hooks")

-- ---------------------------------------------------------------------------
-- Workspaces
-- ---------------------------------------------------------------------------
--
-- Workspaces are ours rather than macOS Spaces. Every window stays on the
-- one Desktop each display has; switching workspace parks the windows of the
-- workspace being left in a corner of its display (macOS keeps a sliver of
-- each on screen) and brings back the new one's. Nothing waits on Mission
-- Control or the Space switch animation, and moving a window between
-- workspaces is bookkeeping.
--
-- Like Hyprland's: numbered, created on first use, and forgotten once empty
-- and no longer showing. Each display shows one workspace; going to one
-- showing on another display moves the pointer there.
--
-- S.cfg.displays gives displays their workspaces, like Hyprland's
-- workspace rules: those live on that display while it's connected. Every
-- other numbered workspace, and those of displays not connected, live on
-- the primary display. A display not in S.cfg.displays other than the
-- primary (a projector, an AirPlay screen) gets one workspace of its own,
-- unnumbered and shown by the display's name; numbered workspaces don't go
-- there. When that display goes, its windows join the workspace showing
-- on the primary display.
--
-- Windows join the workspace showing on their display when they first
-- appear, and the one on their new display when they change display. They
-- leave theirs when minimized or made full screen, and join the one showing
-- when they come back.
--
-- Pinned windows (Hyprland's pin) are never parked: their workspace is
-- whichever one their display shows, so they stay on screen through every
-- switch. They float, and stay pinned while minimized.
--
-- Use one macOS Desktop per display: the window filter only sees the
-- current Desktop's windows.
--
-- Besides 1 to 10 there are named workspaces (S.cfg.namedWorkspaces):
-- scratchpads, like Hyprland's special workspaces. One shows on the
-- pointer's display, over its numbered workspace rather than in its place,
-- laid out in S.cfg.scratchpadScale of the area, and goes when toggled
-- again, when the display switches workspace, or when a window beneath it
-- gets focus (a click, Cmd-Tab): macOS would raise that window over it. The windows
-- beneath stay where they are but count as hidden while it shows: they
-- aren't laid out, ringed, or focused by the pointer.

-- Window IDs are only meaningful within one boot, so the saved state is
-- discarded after a restart (see Tree.bootTime).
local STATE_KEY = "hyprspoon.workspaces"

-- Named workspaces (S.cfg.namedWorkspaces, e.g. "A") are numbered 101 on,
-- after the numbered ones, and shown by name. A display's own workspace
-- (one not in S.cfg.displays) is numbered -1, -2, ... and shown by the
-- display's name.
local NAMED_BASE = 100

-- A workspace number from a number or a name; nil if it's neither.
local function number(n)
    if type(n) == "string" then
        for i, name in ipairs(S.cfg.namedWorkspaces or {}) do
            if name:lower() == n:lower() then return NAMED_BASE + i end
        end
    end
    return math.tointeger(n)
end

local active = {} -- screen UUID -> workspace number it shows
local home = {}   -- workspace number -> screen UUID it lives on
local of = {}     -- window id -> workspace number
local parked = {} -- window id -> its frame before it was parked
local info = {}   -- window id -> { app = bundle id, title = } for hyprspoon/restore.lua
local pins = {}   -- window id -> until when its workspace ignores its display
local pinned = {} -- window id -> true for a window pinned to every workspace of its display
local under = {}  -- screen UUID -> numbered workspace beneath the named one it shows
local hiddenApps = {} -- pid -> true for apps hidden by hybrid workspace hiding
local unhidingPids = {} -- pid -> timestamp when sync() requested app:unhide()
local recentlyUnhid = {} -- pid -> timestamp when windowVisible cleared unhidingPids
local pendingUnhideFocus = nil -- { ws = n, warp = bool, at = ts, target = id } while waiting on async unhide
local pendingUnhideTimer = nil
local unhideWatcher = nil
local unhideSwitchTimers = {} -- pid -> timer deferring workspace switch on external unhide
local suppressSwitchForPid = {} -- pid -> timestamp until which focusedParked ignores pid
local parkHiddenWindowsOfPid -- forward declaration for M.place / M.focusedParked

local function focusClaimedWindow(win)
    if not win then return end
    if Focus and Focus.focus then
        Focus.focus(win)
    elseif win.focus then
        win:focus()
    end
end

local function claimExternalUnhide(pid, newWin)
    if unhideSwitchTimers[pid] then
        unhideSwitchTimers[pid]:stop()
        unhideSwitchTimers[pid] = nil
    end
    suppressSwitchForPid[pid] = hs.timer.secondsSinceEpoch() + 0.6
    if parkHiddenWindowsOfPid then parkHiddenWindowsOfPid(pid) end
    if newWin then focusClaimedWindow(newWin) end
end

local function isUnhiding(id)
    local pid = id and Util.pidByID and Util.pidByID[id]
    local at = pid and unhidingPids[pid]
    if not at then return false end
    if hs.timer.secondsSinceEpoch() - at > 0.6 then
        unhidingPids[pid] = nil
        return false
    end
    return true
end

-- Derived by refresh() from the above and the connected displays.
local connected = {} -- screen UUID -> hs.screen
local shown = {}     -- workspace number -> UUID of the display showing it
local behind = {}    -- workspace number -> true while a scratchpad covers it
local primaryUUID = nil
local pinnedTo = {}  -- workspace number -> UUID of the connected display S.cfg.displays gives it
local declared = {}  -- screen UUID -> its workspaces from S.cfg.displays, in order

-- When we last switched, and when a window last went away: macOS focusing a
-- parked window just after either is its own pick, not the user's.
local lastSwitch = 0
S.lastGoneTime = 0

-- A display focused with nothing on it (an empty workspace), until a
-- window takes focus. New windows open there, as Hyprland opens them on
-- the focused monitor.
local focusedEmpty = nil

-- The workspace the pointer's display showed before the last switch, for
-- going back to it, and the last numbered one left, for going back from a
-- named one (however many named ones were visited in between).
local previous = nil
local lastNumbered = nil

-- hs.reload() is how this config reloads; anything else ending Hammerspoon
-- brings the parked windows back (see unparkAll).
local reloading = false
do
    local reload = hs.reload
    hs.reload = function(...)
        reloading = true
        return reload(...)
    end
end

-- Saving rewrites the preferences file, so it's debounced (and flushed on
-- reload and quit).
local saveTimer = nil

local function saveNow()
    if saveTimer then saveTimer:stop() saveTimer = nil end
    local focusSnap = {}
    for i = 1, math.min(#(Util.focusHistory or {}), 20) do
        local fid = math.tointeger(Util.focusHistory[i])
        if fid then focusSnap[#focusSnap + 1] = fid end
    end
    local out = { boot = Tree.bootTime, active = {}, under = {}, home = {}, of = {}, parked = {}, info = {},
        pinned = {}, hiddenApps = {}, previous = previous, lastNumbered = lastNumbered,
        focusHistory = focusSnap }
    for uuid, n in pairs(active) do out.active[uuid] = n end
    for uuid, n in pairs(under) do out.under[uuid] = n end
    for n, uuid in pairs(home) do out.home[tostring(n)] = uuid end
    for id, n in pairs(of) do
        out.of[tostring(id)] = n
        out.info[tostring(id)] = info[id]
    end
    for id, f in pairs(parked) do out.parked[tostring(id)] = f end
    for id in pairs(pinned) do out.pinned[tostring(id)] = true end
    for pid in pairs(hiddenApps) do out.hiddenApps[tostring(pid)] = true end
    hs.settings.set(STATE_KEY, out)
end

-- Every change to the workspaces is saved, so this is also where the menu
-- bar, badges and hooks hear about them.
local function save()
    if saveTimer then saveTimer:stop() end
    saveTimer = hs.timer.doAfter(1, saveNow)
    Bar.update()
    Hud.update()
    Hooks.fire("workspace")
end

local function loadState()
    active, under, home, of, parked, pins, pinned, info, hiddenApps = {}, {}, {}, {}, {}, {}, {}, {}, {}
    local saved = hs.settings.get(STATE_KEY)
    if type(saved) ~= "table" or type(saved.boot) ~= "number"
       or math.abs(saved.boot - Tree.bootTime) >= 120 then
        -- After a restart each display shows the workspace it showed before.
        for uuid, n in pairs(Restore.savedActive()) do
            active[uuid], home[tonumber(n)] = tonumber(n), uuid
        end
        return
    end
    for id, d in pairs(saved.info or {}) do info[tonumber(id)] = d end
    for uuid, n in pairs(saved.active or {}) do active[uuid] = tonumber(n) end
    for uuid, n in pairs(saved.under or {}) do under[uuid] = tonumber(n) end
    for n, uuid in pairs(saved.home or {}) do home[tonumber(n)] = uuid end
    for id, n in pairs(saved.of or {}) do of[tonumber(id)] = tonumber(n) end
    for id, f in pairs(saved.parked or {}) do
        parked[tonumber(id)] = { x = f.x, y = f.y, w = f.w, h = f.h }
    end
    for id in pairs(saved.pinned or {}) do pinned[tonumber(id)] = true end
    for pid in pairs(saved.hiddenApps or {}) do hiddenApps[tonumber(pid)] = true end
    previous = tonumber(saved.previous)
    lastNumbered = tonumber(saved.lastNumbered)
    if type(saved.focusHistory) == "table" and Util.focusHistory and #Util.focusHistory == 0 then
        for _, fid in ipairs(saved.focusHistory) do
            local n = math.tointeger(fid)
            if n then Util.focusHistory[#Util.focusHistory + 1] = n end
        end
    end
end

-- The primary display first, then the others left-to-right/top-to-bottom,
-- so a fresh start numbers the primary display's workspace 1.
local function orderedScreens()
    local primary = hs.screen.primaryScreen()
    local result, rest = {}, {}
    if primary then result[1] = primary end
    for _, screen in ipairs(hs.screen.allScreens()) do
        if not primary or screen:id() ~= primary:id() then rest[#rest + 1] = screen end
    end
    table.sort(rest, function(a, b)
        local af, bf = a:fullFrame(), b:fullFrame()
        if af.x == bf.x then return af.y < bf.y end
        return af.x < bf.x
    end)
    for _, screen in ipairs(rest) do result[#result + 1] = screen end
    return result
end

-- The display a workspace shows on: its own, or the primary display while
-- its own is disconnected.
local function displayOf(n)
    local uuid = n and home[n]
    if uuid and connected[uuid] then return uuid end
    return primaryUUID
end

-- The display a workspace not showing belongs on: the one S.cfg.displays
-- gives it, a display's own workspace's display, else the primary display.
local function homeFor(n)
    if n < 0 and connected[home[n]] then return home[n] end
    return pinnedTo[n] or primaryUUID
end

-- Reads S.cfg.displays (display name or UUID -> workspace numbers) for the
-- connected displays. A number given to two displays goes to the first.
local function readDisplays(screens)
    pinnedTo, declared = {}, {}
    local cfg = S.cfg.displays or {}
    for _, screen in ipairs(screens) do
        local uuid = screen:getUUID()
        local list = cfg[uuid] or cfg[screen:name() or ""]
        if type(list) == "table" then
            declared[uuid] = {}
            for _, n in ipairs(list) do
                n = math.tointeger(n)
                if n and n >= 1 and n <= NAMED_BASE and not pinnedTo[n] then
                    pinnedTo[n] = uuid
                    table.insert(declared[uuid], n)
                end
            end
        end
    end
end

-- A new numbered workspace for display `uuid`: the lowest number neither
-- in use nor given to another display.
local function freeWorkspace(uuid)
    local n = 1
    while home[n] or (pinnedTo[n] and pinnedTo[n] ~= uuid) do n = n + 1 end
    return n
end

-- What display `uuid` shows when what it showed can't stay: the first of
-- its workspaces in S.cfg.displays not showing elsewhere, else another of
-- its own, else a new one. A display other than the primary that isn't in
-- S.cfg.displays gets one of its own, unnumbered.
local function pickFor(uuid)
    local taken = {}
    for other, m in pairs(active) do
        if home[m] == other then taken[m] = true end
    end
    for _, n in ipairs(declared[uuid] or {}) do
        if not taken[n] then return n end
    end
    local best = nil
    for n, h in pairs(home) do
        if h == uuid and n <= NAMED_BASE and not taken[n] and (not best or n < best) then best = n end
    end
    if best then return best end
    if uuid == primaryUUID or declared[uuid] then return freeWorkspace(uuid) end
    local n = -1
    while home[n] do n = n - 1 end
    return n
end

local function forgetWorkspace(n)
    local key = "ws" .. n
    home[n] = nil
    Slide.forget(n)
    S.trees[key] = nil
    S.maximized[key] = nil
    if S.filled then S.filled[key] = nil end
    S.untiled[key] = nil
    if S.layouts then S.layouts[key] = nil end
    local Scroll = package.loaded["hyprspoon.scroll"]
    if Scroll and Scroll.forgetWorkspace then Scroll.forgetWorkspace(key) end
    local Master = package.loaded["hyprspoon.master"]
    if Master and Master.forgetWorkspace then Master.forgetWorkspace(key) end
end

local function refresh()
    connected = {}
    local screens = orderedScreens()
    primaryUUID = screens[1] and screens[1]:getUUID()
    for _, screen in ipairs(screens) do connected[screen:getUUID()] = screen end
    readDisplays(screens)

    -- One showing on another display than the one it's given to (which
    -- just connected) goes on showing there.
    local moves = {}
    for uuid, n in pairs(active) do
        local to = connected[uuid] and pinnedTo[n]
        if to and to ~= uuid then moves[to] = n end
    end
    for to, n in pairs(moves) do active[to], under[to] = n, nil end

    -- Numbered workspaces go where they belong: to the display
    -- S.cfg.displays gives them, else (unless showing) to the primary
    -- display. Scratchpads come to the pointer wherever they live.
    if primaryUUID then
        for n, uuid in pairs(home) do
            if n >= 1 and n <= NAMED_BASE then
                local showing = connected[uuid] and (active[uuid] == n or under[uuid] == n)
                home[n] = pinnedTo[n] or (showing and uuid) or primaryUUID
            end
        end
    end

    -- Every display shows a workspace of its own. The one a display showed
    -- may have gone elsewhere while it was disconnected.
    for _, screen in ipairs(screens) do
        local uuid = screen:getUUID()
        local n = active[uuid]
        if not n or home[n] ~= uuid then
            n = pickFor(uuid)
            active[uuid], home[n] = n, uuid
        end
    end

    -- A display's own workspace whose display has gone: its windows, which
    -- macOS brings to the primary display, join the workspace showing there.
    local into = primaryUUID and (under[primaryUUID] or active[primaryUUID])
    local merged = false
    if into then
        for n, uuid in pairs(home) do
            if n < 0 and not connected[uuid] then
                for id, m in pairs(of) do
                    if m == n then of[id], merged = into, true end
                end
                if active[uuid] == n then active[uuid] = nil end
                if under[uuid] == n then under[uuid] = nil end
                forgetWorkspace(n)
            end
        end
    end

    shown, behind = {}, {}
    for uuid, n in pairs(active) do
        if connected[uuid] and displayOf(n) == uuid then shown[n] = uuid end
    end
    for uuid, n in pairs(under) do
        if connected[uuid] and displayOf(n) == uuid and active[uuid] ~= n and shown[active[uuid]] == uuid then
            shown[n], behind[n] = uuid, true
        end
    end
    if merged then save() end
end

local function pointerUUID()
    local screen = hs.mouse.getCurrentScreen()
    return screen and screen:getUUID() or primaryUUID
end

-- True for a window parked on a workspace that isn't showing, or beneath
-- a scratchpad.
local function groupHidden(id)
    local leaf = Tree.setOf and Tree.setOf(id)
    if not leaf or leaf.kind ~= "group" or leaf.windowID == id then return false end
    -- A native unit has one on-screen tab; its other tabs must reach discovery
    -- so an app tab switch can hand the tile over without parking the unit.
    for _, tab in ipairs(Tree.tabsOf(leaf, leaf.windowID) or {}) do
        if tab == id then return false end
    end
    return true
end

local function isHidden(id)
    if groupHidden(id) then return true end
    local n = id and of[id]
    return n ~= nil and (shown[n] == nil or behind[n] == true)
end

-- A pinned window's workspace: the one its display shows now, rather than
-- one that has gone out of sight.
local function follow(id)
    local n = of[id]
    if pinned[id] and isHidden(id) and active[displayOf(n)] then
        n = active[displayOf(n)]
        of[id] = n
        save()
    end
    return n
end

-- Workspaces that are empty and not showing anywhere are forgotten, so the
-- number is free to be created afresh on another display.
local function forgetEmpty()
    local used = {}
    for _, n in pairs(of) do used[n] = true end
    for _, n in pairs(active) do used[n] = true end
    for _, n in pairs(under) do used[n] = true end
    for n in pairs(home) do
        if not used[n] then forgetWorkspace(n) end
    end
end

-- ---------------------------------------------------------------------------
-- Parking
-- ---------------------------------------------------------------------------

-- The bottom-right corner of the display, or the bottom-left when less of
-- the window would reach onto the displays beside or below it from there.
-- macOS pulls the window back up far enough to keep its title bar's height
-- on screen.
local function parkPoint(uuid, size)
    local f = connected[uuid]:fullFrame()
    local corners = {
        { x = f.x + f.w - 1, y = f.y + f.h - 1 },
        { x = f.x - size.w + 1, y = f.y + f.h - 1 },
    }
    local best, bestOverlap = nil, nil
    for _, p in ipairs(corners) do
        local overlap = 0
        -- macOS pulls a parked window upward enough to keep its title bar on
        -- screen (~60px); include that band when measuring overlap onto adjacent displays.
        local py = p.y - 60
        local ph = size.h + 60
        for other, screen in pairs(connected) do
            local o = screen:fullFrame()
            if other ~= uuid then
                local w = math.min(p.x + size.w, o.x + o.w) - math.max(p.x, o.x)
                local h = math.min(py + ph, o.y + o.h) - math.max(py, o.y)
                if w > 0 and h > 0 then overlap = overlap + w * h end
            end
        end
        if not bestOverlap or overlap < bestOverlap then best, bestOverlap = p, overlap end
    end
    return best
end

-- Whether a frame is already in the corner (macOS clamps upward for the title
-- bar and Dock, and inward if the Dock sits on the parked side).
local function inCorner(frame, point, uuid)
    local screen = connected[uuid]
    local f = screen:fullFrame()
    local sf = screen.frame and screen:frame() or f
    local bottom = math.min(f.y + f.h, sf.y + sf.h)
    if frame.y <= bottom - 120 then return false end
    if math.abs(frame.x - point.x) <= 2 then return true end
    -- Dock on the right or left can clamp the parked window against sf's edge.
    local parkedRight = point.x >= f.x + f.w / 2
    if parkedRight then return frame.x >= sf.x + sf.w - 4 end
    return (frame.x + frame.w) <= sf.x + 4
end

local function settle()
    S.settleUntil = math.max(S.settleUntil, hs.timer.secondsSinceEpoch() + Layout.BSP_SETTLE)
end

-- Defined with the window events below; sync uses it after pruning dead IDs.
local hideEmptyScratchpads

-- The filter and winByID can retain AX objects for absorbed windows. Using
-- one of those objects can select a background tab, even just to park it.
local function nativeBackground(id)
    if (S.nativeBackground or {})[id] then return true end
    local leaf = Tree.setOf(id)
    if not leaf or leaf.kind ~= "native" or leaf.windowID == id then return false end
    -- A torn-off tab is on show independently before layout splits it out.
    for _, w in ipairs(S.nativeShown or {}) do if w.id == id then return false end end
    return true
end

-- A native full-screen window is on a Space of its own: it can't be moved,
-- and belongs to no workspace until it's back.
local function onOwnSpace(id)
    return id ~= nil and S.fullscreen ~= nil and S.fullscreen[id] == true
end

local function forgetScroll(id)
    local Scroll = package.loaded["hyprspoon.scroll"]
    if Scroll and Scroll.forget then Scroll.forget(id) end
end

-- Moves a window into its workspace's corner, remembering where it was the
-- first time. Its tile is the frame when it has one (no accessibility read).
-- Parking and unparking go through Util.setFrame like tiling does, so they
-- replace a tiling animation still running (or queued for a busy app)
-- instead of being undone by it when switching back and forth quickly.
local function park(win, n)
    local id = win and win:id()
    if not id then return end
    if nativeBackground(id) then parked[id] = nil return end
    local uuid = displayOf(n)
    if not (uuid and connected[uuid]) then return end
    local frame = parked[id]
    if not frame then
        local f = Tree.rectFor(id) or win:frame()
        if not f then return end
        frame = { x = f.x, y = f.y, w = f.w, h = f.h }
        parked[id] = frame
    end
    Discover.cancelLayoutCheck(id)
    S.applied[id] = nil
    S.windowInfo[id] = nil
    settle()
    Border.forget(id)
    local p = parkPoint(uuid, frame)
    Util.setFrame(win, { x = p.x, y = p.y, w = frame.w, h = frame.h }, 0)
end

-- Puts a parked window back. Tiles on an active, tiled workspace are left to
-- the retile that follows (with that workspace's signature invalidated so
-- the retile never skips placing it); anything else returns to its frame,
-- centred on its display if that frame is on a display that has gone.
local function unpark(win)
    local id = win and win:id()
    if not id then return end
    if nativeBackground(id) then parked[id] = nil return end
    local frame = parked[id]
    parked[id] = nil
    Discover.cancelLayoutCheck(id)
    Border.sync()
    S.applied[id] = nil
    S.windowInfo[id] = nil
    if not frame then return end
    local n = of[id]
    local uuid = n and shown[n]
    local key = n and ("ws" .. tostring(n))
    local inOwnTree = false
    if key and S.trees and S.trees[key] and Tree.treeContains then
        inOwnTree = Tree.treeContains(S.trees[key], id)
    elseif Tree.findByID then
        local path, _, foundKey = Tree.findByID(id)
        inOwnTree = path ~= nil and (foundKey == nil or foundKey == key)
    end
    local Scroll = package.loaded["hyprspoon.scroll"]
    local scrollAway = Scroll and Scroll.isAway and Scroll.isAway(id)
    if scrollAway and Scroll.markUnparked then Scroll.markUnparked(id) end
    -- Not classified yet just after a reload: a float the user made then
    -- still has a tile kept, but no layout will place it.
    local floats = S.tilingEnabled and S.autoFloat[id]
    local Float = package.loaded["hyprspoon.float"]
    if floats == nil and Float and Float.shouldFloat then floats = Float.shouldFloat(win) end
    if S.tilingEnabled and not floats and uuid and key
       and not (S.untiled and S.untiled[key])
       and (scrollAway or (not behind[n] and active[uuid] == n and inOwnTree
           and not (Layout.isHeld and Layout.isHeld()))) then
        if Layout.invalidate then Layout.invalidate(key) end
        return
    end

    local screen = uuid and connected[uuid]
    if screen and Util.pointInFrame then
        local sf = screen:frame()
        if not Util.pointInFrame({ x = frame.x + frame.w / 2, y = frame.y + frame.h / 2 }, sf) then
            frame.x = sf.x + (sf.w - frame.w) / 2
            frame.y = sf.y + (sf.h - frame.h) / 2
        end
    end
    settle()
    Util.setFrame(win, frame, 0)
end

-- Queries WindowServer window IDs across all Spaces and hidden apps via
-- frames.liveIDs() (bare uint32 IDs, no CFDictionary/AX overhead). Falls back
-- to hs.window.list(true) only when the native query is unavailable or fails,
-- returning nil if any tracked ID is off-screen so uncertain IDs are kept.
local function liveIDs(ids, others)
    local frames = Util.native("frames")
    if frames and frames.liveIDs then
        local live = frames.liveIDs()
        if live then return live end
    end
    local live = {}
    for _, w in ipairs(hs.window.list(true) or {}) do
        if w.kCGWindowNumber then live[w.kCGWindowNumber] = true end
    end
    for _, tracked in ipairs({ ids, others }) do
        for id in pairs(tracked) do
            if not live[id] then return nil end
        end
    end
    return live
end

-- Pure hybrid hide/park classifier (unit-tested in tests/hybrid_hide_test.lua):
-- Decides which PIDs can be cleanly hidden via `app:hide()` (all their tracked
-- windows are on hidden workspaces and none are pinned/groupHidden/forcePark)
-- versus which individual windows must be corner-parked.
local function classifyHide(records, strategy)
    local hidePIDs, parkIDs = {}, {}
    if strategy ~= "hybrid" then
        for _, r in ipairs(records) do
            if r.hidden then parkIDs[r.id] = true end
        end
        return hidePIDs, parkIDs
    end

    local hasVisible, forceParkPID, candidatePID = {}, {}, {}
    for _, r in ipairs(records) do
        local pid = r.pid
        if pid and pid > 0 then
            if not r.hidden or r.pinned then
                hasVisible[pid] = true
            elseif r.forcePark or r.groupHidden then
                forceParkPID[pid] = true
            else
                candidatePID[pid] = true
            end
        end
    end

    for pid in pairs(candidatePID) do
        if not hasVisible[pid] and not forceParkPID[pid] then
            hidePIDs[pid] = true
        end
    end

    for _, r in ipairs(records) do
        if r.hidden and not (r.pid and hidePIDs[r.pid]) then
            parkIDs[r.id] = true
        end
    end
    return hidePIDs, parkIDs
end

local function setAppHidden(pid, hidden)
    if not (pid and pid > 0 and hs and hs.application and hs.application.applicationForPID) then
        return false
    end
    local app = hs.application.applicationForPID(pid)
    if not app then return false end
    local ok = pcall(function()
        if hidden then app:hide() else app:unhide() end
    end)
    return ok
end

local function unhideAllApps()
    for pid in pairs(hiddenApps) do
        setAppHidden(pid, false)
    end
    hiddenApps = {}
end

-- Parks or hybrid-hides the windows of workspaces not showing and brings back
-- the rest. Parked windows stay put unless `force` (displays changed).
local function sync(force, keepScratchpads)
    -- A missed window-filter event can leave a dead window ID in `of` or
    -- `parked`, keeping its workspace alive. Reconcile those IDs against
    -- WindowServer whenever workspace state is synced.
    local live, stale = liveIDs(of, parked), {}
    if live then
        for id in pairs(of) do
            if not live[id] then stale[id] = true end
        end
        for id in pairs(parked) do
            if not live[id] then stale[id] = true end
        end
        for id in pairs(pinned) do
            if not live[id] then stale[id] = true end
        end
    end
    if next(stale) then
        for id in pairs(stale) do
            of[id], parked[id], pins[id], pinned[id], info[id] = nil, nil, nil, nil, nil
            for key, maxID in pairs(S.maximized) do
                if maxID == id then
                    S.maximized[key] = nil
                    if S.filled then S.filled[key] = nil end
                end
            end
            if Discover.forget then Discover.forget(id) end
            forgetScroll(id)
            if Slide.forgetWindow then Slide.forgetWindow(id) end
            if Border.forget then Border.forget(id) end
        end
        if Util.pruneDead then Util.pruneDead(live) end
        local Float = package.loaded["hyprspoon.float"]
        if Float and Float.pruneFloats then Float.pruneFloats(live) end
        if not keepScratchpads then hideEmptyScratchpads() end
    end

    -- Every pinned window, not just those listed: a hidden app's too.
    for id in pairs(pinned) do follow(id) end

    -- Gather live window objects + hybrid classification records.
    local winById = {}
    for _, win in ipairs(Util.managedWindows()) do
        local id = win:id()
        if id then winById[id] = win end
    end
    for id in pairs(of) do
        if not winById[id] and not nativeBackground(id) then
            local w = Util.winByID and Util.winByID[id]
            if w and w:id() == id then winById[id] = w end
        end
    end

    local strategy = (S.cfg and S.cfg.hideStrategy) or "park"
    local Scroll = package.loaded["hyprspoon.scroll"]
    local records = {}
    for id, n in pairs(of) do
        if not nativeBackground(id) then
            local win = winById[id]
            local pid = (Util.pidByID and Util.pidByID[id]) or (win and win.pid and win:pid()) or nil
            if pid and Util.pidByID and not Util.pidByID[id] then Util.pidByID[id] = pid end
            local gHidden = groupHidden(id)
            local isVis = shown[n] ~= nil and not gHidden
            local rule = win and Util.rulesFor and Util.rulesFor(win, true) or nil
            local scrollOffEdge = Scroll and ((Scroll.isAway and Scroll.isAway(id))
                or (Scroll.isHanging and Scroll.isHanging(id))) or false
            records[#records + 1] = {
                id = id,
                pid = pid,
                workspace = n,
                hidden = not isVis,
                pinned = pinned[id] == true,
                groupHidden = gHidden,
                -- Never transition an already corner-parked or hanging off-edge
                -- window straight into app:hide() while hidden: macOS clamps
                -- offscreen hidden windows onto the display on unhide.
                forcePark = (rule and rule.park == true) or (parked[id] ~= nil) or scrollOffEdge,
            }
        end
    end

    local desiredHidePIDs, desiredParkIDs = classifyHide(records, strategy)

    local changed = 0 -- windows parked, brought back or unhidden

    -- Step A: Unhide apps that now have visible windows BEFORE unparking/tiling.
    local unhidAny = false
    local unhidPids = {}
    local nowUnhide = hs.timer.secondsSinceEpoch()
    local Scroll = package.loaded["hyprspoon.scroll"]
    for pid in pairs(hiddenApps) do
        if not desiredHidePIDs[pid] then
            if setAppHidden(pid, false) then
                unhidingPids[pid] = nowUnhide
                recentlyUnhid[pid] = nil
            end
            hiddenApps[pid] = nil
            unhidPids[pid] = true
            unhidAny = true
            changed = changed + 1
            if Discover.noteUnhidden then Discover.noteUnhidden(pid) end
            if Scroll and Scroll.markUnparked then
                for id in pairs(of) do
                    if (Util.pidByID and Util.pidByID[id]) == pid then Scroll.markUnparked(id) end
                end
            end
        end
    end
    for pid, at in pairs(unhidingPids) do
        if nowUnhide - at > 0.6 then unhidingPids[pid] = nil end
    end
    for pid, at in pairs(recentlyUnhid) do
        if nowUnhide - at > 0.6 then recentlyUnhid[pid] = nil end
    end
    if unhidAny then
        -- macOS can clamp off-screen / hanging frames on unhide, so drop cached
        -- applied keys for every window of an unhidden app.
        for id in pairs(of) do
            local pid = Util.pidByID and Util.pidByID[id]
            if pid and unhidPids[pid] then
                S.applied[id] = nil
                S.windowInfo[id] = nil
            end
        end
        -- Refresh managed cache since unhidden apps rejoin window lists.
        if Util.forgetManagedWindows then Util.forgetManagedWindows() end
    end

    -- Step B: Unpark windows that are visible or moving to app-hide, and park the rest.
    for id, win in pairs(winById) do
        local n = of[id]
        if n then
            if desiredParkIDs[id] then
                if force or not parked[id] then
                    if not parked[id] then changed = changed + 1 end
                    park(win, n)
                end
            else
                if parked[id] then
                    changed = changed + 1
                    unpark(win)
                end
                -- If this window belongs to an app we're about to hide, drop its border cleanly.
                local pid = (Util.pidByID and Util.pidByID[id]) or (win.pid and win:pid())
                if pid and desiredHidePIDs[pid] and Border.forget then
                    Border.forget(id)
                end
            end
        end
    end

    -- Step C: Hide newly-hidden single-workspace apps (non-focused PIDs first,
    -- focused PID last) and extend bounce suppression so macOS hide-cascade
    -- activation never pulls us back to the workspace we just left.
    local focusedID = Util.focusHistory and Util.focusHistory[1]
    local focusedPID = focusedID and Util.pidByID and Util.pidByID[focusedID]
    local toHide = {}
    for pid in pairs(desiredHidePIDs) do
        if not hiddenApps[pid] then toHide[#toHide + 1] = pid end
    end
    if #toHide > 0 then
        table.sort(toHide, function(a, b)
            if a == focusedPID then return false end
            if b == focusedPID then return true end
            return a < b
        end)
        local now = hs.timer.secondsSinceEpoch()
        lastSwitch = math.max(lastSwitch, now)
        S.settleUntil = math.max(S.settleUntil or 0, now + 0.45)
        for _, pid in ipairs(toHide) do
            if setAppHidden(pid, true) then
                hiddenApps[pid] = true
            end
        end
    end

    forgetEmpty()
    Focus.invalidateWindowCache()
    save()
    return changed
end

-- ---------------------------------------------------------------------------
-- Membership
-- ---------------------------------------------------------------------------

-- The rest of window `id`'s set goes where it goes: to workspace `n`, and
-- a parked one to that workspace's corner when that's on another display.
-- Native tabs get bookkeeping only; their app moves them with the shown
-- window. Group members keep their independent parking behaviour.
local function bringMembers(id, n)
    local leaf, key = Tree.setOf(id)
    -- Sync can forget an emptied source workspace before discovery runs.
    -- Detach its set now, while membership and the selected member still exist.
    if leaf and key and key ~= "ws" .. tostring(n) then
        S.trees[key] = Tree.removeID(S.trees[key], leaf.windowID)
    end
    if leaf and leaf.kind == "native" then
        -- Native tabs move only through their shown window. Give even
        -- never-shown members the workspace and discard old parking state.
        for _, m in ipairs(leaf.members) do
            of[m] = n
            forgetScroll(m)
            if m ~= leaf.windowID then parked[m], pins[m] = nil, nil end
        end
        return
    end
    for _, m in ipairs(Tree.membersOf(id)) do
        local was = of[m]
        if m ~= id and was ~= nil and was ~= n then
            of[m] = n
            forgetScroll(m)
            if parked[m] and displayOf(was) ~= displayOf(n) then
                local win = Util.windowFor(m)
                if win then park(win, n) end
            end
        end
    end
end

-- The display a visible window is laid out on, after giving it a workspace:
-- the one showing on its display `uuid` if it has none yet, or if it has
-- since moved to that display. A window we've just sent to another
-- display keeps its workspace while it gets there.
local ruleSwitchTimer = nil

local function claim(win, uuid)
    local id = win and win:id()
    if not id then return nil end
    if nativeBackground(id) then return nil end
    local n = of[id]
    if not connected[uuid] or not active[uuid] then refresh() end
    -- A rule's workspace (see S.cfg.rules), else the one it had before a
    -- restart (see hyprspoon/restore.lua), the first time it's seen.
    if not info[id] then
        local app = win:application()
        info[id] = { app = app and app:bundleID() }
    end
    local rule, wanted = nil, nil
    -- A surviving pin rejoins its display without reapplying its first rule.
    if not n and not pinned[id] then
        rule = Util.rulesFor(win)
        if rule.pin then pinned[id] = true end
        wanted = number(rule.workspace)
        if not wanted then
            wanted = Restore.match(win, info[id].app)
                or (connected[focusedEmpty] and active[focusedEmpty]) or nil
            rule = { silent = true }
        end
        -- A pinned window goes to a workspace only where one is showing.
        if pinned[id] and wanted and not shown[wanted] then wanted = nil end
    end
    if wanted and wanted ~= 0 and wanted ~= active[uuid] then
        of[id] = wanted
        forgetScroll(id)
        if focusedEmpty and active[focusedEmpty] == wanted then focusedEmpty = nil end
        if not home[wanted] then home[wanted] = homeFor(wanted) end
        local to = shown[wanted]
        if to and to ~= uuid then
            pins[id] = hs.timer.secondsSinceEpoch() + 1
            S.windowInfo[id] = nil
            win:moveToScreen(connected[to], false, true, 0)
        elseif not to then
            park(win, wanted)
        end
        if not rule.silent then
            S.spaceFocusWin = win
            if ruleSwitchTimer then ruleSwitchTimer:stop() end
            local target = wanted
            ruleSwitchTimer = hs.timer.doAfter(0, function()
                ruleSwitchTimer = nil
                M.gotoWorkspace(target)
            end)
        end
        save()
        return not behind[wanted] and to or nil
    end
    local now = hs.timer.secondsSinceEpoch()
    if pins[id] and pins[id] < now then pins[id] = nil end
    if not n or (shown[n] ~= uuid and not pins[id]) then
        local was = n
        n = active[uuid]
        of[id] = n
        if was and was ~= n then forgetScroll(id) end
        if uuid == focusedEmpty then focusedEmpty = nil end
        -- Moved to another display: its set comes along.
        if was then bringMembers(id, n) end
        save()
    end
    return not behind[n] and shown[n] or nil
end

-- Claims every visible window still without a workspace, so a switch leaves
-- them behind on the workspace they appeared on (with tiling off, nothing
-- else claims them).
local function claimAll()
    for _, win in ipairs(Util.managedWindows()) do
        if not isHidden(win:id()) then
            local info = Discover.windowInfoFor(win)
            if info.uuid and not info.full then claim(win, info.uuid) end
        end
    end
end

-- Windows `a` and `b` trade workspaces (they're trading places across
-- displays), each keeping its new one while it gets there.
function M.exchange(a, b)
    local until_ = hs.timer.secondsSinceEpoch() + 1
    local na, nb = of[a], of[b]
    of[a], of[b] = nb, na
    forgetScroll(a)
    forgetScroll(b)
    pins[a], pins[b] = until_, until_
    S.windowInfo[a], S.windowInfo[b] = nil, nil
    if nb then bringMembers(a, nb) end
    if na then bringMembers(b, na) end
    save()
end

-- ---------------------------------------------------------------------------
-- Switching
-- ---------------------------------------------------------------------------

local function stopPendingUnhideFocus()
    pendingUnhideFocus = nil
    if pendingUnhideTimer then
        pendingUnhideTimer:stop()
        pendingUnhideTimer = nil
    end
end

-- Focus a window of workspace `n`: one just sent there, else the one used
-- last, else any, never `skip`. An empty workspace leaves nothing of the
-- old one focused (keys would go to a parked window), so Hammerspoon takes
-- focus.
local function focusWorkspace(n, warp, skip)
    local sent = S.spaceFocusWin
    S.spaceFocusWin = nil
    local managedByID = nil
    local function isManaged(id)
        if not managedByID then
            managedByID = {}
            for _, w in ipairs(Util.managedWindows()) do
                local wid = w:id()
                if wid then managedByID[wid] = w end
            end
        end
        return managedByID[id]
    end
    local target = nil
    local waitingTarget = nil
    local sentID = sent and sent:id()
    if sentID and of[sentID] == n and not groupHidden(sentID) and not nativeBackground(sentID) then
        local visible = isManaged(sentID)
        if visible then
            target = visible
        elseif isUnhiding(sentID) then
            waitingTarget = sentID
        else
            target = sent
        end
    end
    if not target and not waitingTarget then
        for _, fid in ipairs(Util.focusHistory) do
            if of[fid] == n and not groupHidden(fid) and not nativeBackground(fid) and fid ~= skip then
                local visible = isManaged(fid)
                if visible then
                    target = visible
                    break
                elseif isUnhiding(fid) then
                    waitingTarget = fid
                    break
                else
                    local win = Util.winByID[fid]
                    if win and win:id() == fid then
                        target = win
                        break
                    end
                end
            end
        end
    end
    if not target and not waitingTarget then
        local Scroll = package.loaded["hyprspoon.scroll"]
        local fallback
        for _, win in ipairs(Util.managedWindows()) do
            local wid = win:id()
            if of[wid] == n and not groupHidden(wid) and not nativeBackground(wid)
               and wid ~= skip then
                if not (Scroll and Scroll.isAway and Scroll.isAway(wid)) then
                    target = win break
                end
                fallback = fallback or win
            end
        end
        if not target and fallback then
            local hasUnhiding = false
            for id, ws in pairs(of) do
                if ws == n and id ~= skip and not groupHidden(id) and not nativeBackground(id)
                   and isUnhiding(id) then
                    hasUnhiding = true
                    break
                end
            end
            if not hasUnhiding then target = fallback end
        end
    end

    if target then
        stopPendingUnhideFocus()
        focusedEmpty = nil
        Focus.focus(target)
        if warp then Util.warpToWindow(target) end
    else
        -- If a window of workspace `n` belongs to an app we just unhid, macOS
        -- finishes unhiding asynchronously (~50-100ms). Defer focusing until
        -- its windowVisible event arrives rather than focusing another window
        -- or Hammerspoon.
        local now = hs.timer.secondsSinceEpoch()
        local waitingUnhide = waitingTarget ~= nil
        if not waitingUnhide then
            for id, ws in pairs(of) do
                if ws == n and id ~= skip and not groupHidden(id) and not nativeBackground(id)
                   and isUnhiding(id) then
                    waitingUnhide = true
                    break
                end
            end
        end
        if waitingUnhide then
            stopPendingUnhideFocus()
            pendingUnhideFocus = { ws = n, warp = warp == true, at = now, target = waitingTarget }
            if hs and hs.timer and hs.timer.doAfter then
                pendingUnhideTimer = hs.timer.doAfter(0.65, function()
                    pendingUnhideTimer = nil
                    local p = pendingUnhideFocus
                    if p and p.ws == n and shown[n] then
                        pendingUnhideFocus = nil
                        focusWorkspace(n, p.warp)
                    end
                end)
            end
            return
        end
        stopPendingUnhideFocus()
        S.intent = nil
        hs.focus()
        focusedEmpty = shown[n]
        -- Nothing of ours has focus now: the pointer going back onto the
        -- window that had it focuses it again.
        S.ffmFocusedID, S.ffmLastWindow = nil, nil
        Hooks.fire("focus")
        local screen = connected[shown[n]]
        if warp and screen then
            local f = screen:frame()
            hs.mouse.absolutePosition({ x = f.x + f.w / 2, y = f.y + f.h / 2 })
        end
    end
end

-- Called from init.lua when `windowVisible` arrives. Returns true if `win`
-- belongs to an app we just unhid for a currently shown workspace so the
-- caller can snap-tile it immediately beneath the workspace slide overlay
-- (instead of waiting for BSP_RETILE_DELAY or starting a second Slide.retile).
function M.consumeUnhiding(win)
    local id = win and win:id()
    local pid = (id and Util.pidByID and Util.pidByID[id]) or (win and win.pid and win:pid())
    if not (id and pid) then return false end
    local now = hs.timer.secondsSinceEpoch()
    local at = unhidingPids[pid]
    if at then
        unhidingPids[pid] = nil
        if now - at > 0.6 then return false end
        recentlyUnhid[pid] = now
    else
        local recent = recentlyUnhid[pid]
        if not recent or now - recent > 0.15 then return false end
    end
    if Discover.noteUnhidden then Discover.noteUnhidden(pid) end
    local n = of[id]
    if not (n and shown[n] and not groupHidden(id)) then return false end
    S.applied[id] = nil
    S.windowInfo[id] = nil
    local Scroll = package.loaded["hyprspoon.scroll"]
    if Scroll and Scroll.markUnparked then Scroll.markUnparked(id) end
    if Layout.invalidate then Layout.invalidate("ws" .. tostring(n)) end
    local p = pendingUnhideFocus
    if p and p.ws == n and (now - p.at) <= 0.6 and (not p.target or p.target == id) then
        local warp = p.warp
        stopPendingUnhideFocus()
        focusWorkspace(n, warp)
    end
    return true
end

-- The windows of workspace `n` that slide with it: only visible windows on
-- the current Space, not pinned, group-hidden, scrolled-away, or off-Space
-- ones (an off-Space full-screen window captures as a full-display black box).
-- Also includes windows of hybrid-hidden apps on workspace `n` so Slide.switch
-- matches its cached picture (`kept[uuid][n]`) and slides it in smoothly.
local function windowsOf(n)
    local Scroll = package.loaded["hyprspoon.scroll"]
    local ids, seen = {}, {}
    for _, win in ipairs(Util.managedWindows()) do
        local id = win:id()
        if id and of[id] == n and not pinned[id] and not nativeBackground(id)
           and not groupHidden(id) and not (S.fullscreen and S.fullscreen[id])
           and not (S.offSpace and S.offSpace[id])
           and not (Scroll and Scroll.isAway and Scroll.isAway(id)) then
            ids[#ids + 1] = id
            seen[id] = true
        end
    end
    if next(hiddenApps) then
        for id, ws in pairs(of) do
            if ws == n and not seen[id] and not pinned[id] and not nativeBackground(id)
               and not groupHidden(id) and not (S.fullscreen and S.fullscreen[id])
               and not (S.offSpace and S.offSpace[id])
               and not (Scroll and Scroll.isAway and Scroll.isAway(id)) then
                local pid = Util.pidByID and Util.pidByID[id]
                if pid and hiddenApps[pid] then
                    ids[#ids + 1] = id
                    seen[id] = true
                end
            end
        end
    end
    return ids
end

-- Lays out with tiles going straight into place when `slid`: easing them
-- out of the corner under a slide only shows beneath the picture, or gets
-- captured mid-way if the workspace (or scratchpad) is left again straight
-- after, so it slides back in later with windows out of place.
local function tileUnder(slid)
    local prev = S.instantLayout
    S.instantLayout = prev or slid or nil
    Layout.tileNow()
    S.instantLayout = prev
end

-- Puts away the scratchpad showing on display `uuid`, back to the
-- workspace beneath it (its windows are already in place); with `slide`,
-- sliding it down. True if it slid.
local function hideScratchpad(uuid, slide)
    local base = under[uuid]
    if not base then return false end
    local slid = slide and Slide.hideScratchpad(connected[uuid], active[uuid], windowsOf(active[uuid])) or false
    under[uuid] = nil
    active[uuid] = base
    refresh()
    lastSwitch = hs.timer.secondsSinceEpoch()
    sync(false)
    return slid
end

-- Shows scratchpad `n` over the workspace showing on display `uuid` (or
-- in place of another scratchpad), its windows raised above it. One
-- showing on another display comes away from it.
local function showScratchpad(n, uuid)
    for other, m in pairs(active) do
        if m == n and other ~= uuid then hideScratchpad(other) end
    end
    local slid = false
    if active[uuid] ~= n then
        -- From another display's corner: its windows keep the scratchpad
        -- while they're laid out here (unpark centres the floats).
        if home[n] and home[n] ~= uuid then
            local until_ = hs.timer.secondsSinceEpoch() + 1
            for id, m in pairs(of) do
                if m == n then
                    pins[id] = until_
                    S.windowInfo[id], S.applied[id] = nil, nil
                end
            end
        end
        local base = under[uuid] or (active[uuid] and active[uuid] <= NAMED_BASE and active[uuid]) or nil
        if base then slid = Slide.showScratchpad(connected[uuid], n, windowsOf(n), windowsOf(base)) end
        under[uuid] = base
        active[uuid] = n
        home[n] = uuid
        refresh()
        lastSwitch = hs.timer.secondsSinceEpoch()
        sync(false, true)
        local Scroll = package.loaded["hyprspoon.scroll"]
        if Scroll and Scroll.onWorkspaceShow then Scroll.onWorkspaceShow("ws" .. tostring(n)) end
    end
    tileUnder(slid)
    -- A maximized (or full-screen) window covers the rest: it alone is
    -- raised, and focused. Otherwise least recently used first, so the one
    -- used last ends on top. After focusing: a raise only goes above the
    -- windows of the app in front when it's that app's own.
    local wins, rank = {}, {}
    local top = S.maximized["ws" .. n]
    for _, win in ipairs(Util.managedWindows()) do
        local id = win:id()
        if id and of[id] == n and not nativeBackground(id) and not groupHidden(id)
           and (not top or id == top) then
            wins[#wins + 1] = win
        end
    end
    for i, id in ipairs(Util.focusHistory) do rank[id] = rank[id] or i end
    table.sort(wins, function(a, b) return (rank[a:id()] or math.huge) > (rank[b:id()] or math.huge) end)
    if top and #wins == 1 and not S.spaceFocusWin then S.spaceFocusWin = wins[1] end
    focusWorkspace(n, uuid ~= pointerUUID())
    for _, win in ipairs(wins) do
        if Util.raiseWindow then Util.raiseWindow(win) else win:raise() end
    end
    Hud.switched(uuid)
end

-- Show workspace `n` on display `uuid` and focus it.
local function switchTo(n, uuid)
    if n > NAMED_BASE then return showScratchpad(n, uuid) end
    local pointer = pointerUUID()
    local current = under[pointer] or active[pointer]
    if current and current ~= n then
        previous = current
        if previous <= NAMED_BASE then lastNumbered = previous end
    end
    -- Hyprland's hide_special_on_workspace_change.
    hideScratchpad(uuid)
    local slid = false
    if active[uuid] ~= n then
        local left = active[uuid]
        slid = Slide.switch(connected[uuid], left, n, left and windowsOf(left) or {}, windowsOf(n),
            (left and n < left) and -1 or 1)
        active[uuid] = n
        home[n] = uuid
        refresh()
        lastSwitch = hs.timer.secondsSinceEpoch()
        sync(false)
        local Scroll = package.loaded["hyprspoon.scroll"]
        if Scroll and Scroll.onWorkspaceShow then Scroll.onWorkspaceShow("ws" .. tostring(n)) end
    end
    -- Not just changed screens: a workspace coming back has the same
    -- windows as when it was last laid out, but they're all parked.
    tileUnder(slid)
    focusWorkspace(n, uuid ~= pointer)
    Hud.switched(uuid)
end

-- Where workspace `n` would show: where it's showing, else where it
-- belongs.
local function targetDisplay(n)
    return shown[n] or homeFor(n)
end

function M.gotoWorkspace(n)
    n = number(n)
    if not n then return end
    refresh()
    claimAll()
    -- Scratchpads come to the pointer, like Hyprland's special workspaces.
    local uuid = n > NAMED_BASE and pointerUUID() or targetDisplay(n)
    if active[uuid] == n and not under[uuid] and uuid == pointerUUID() then
        S.spaceFocusWin = nil
        return
    end
    switchTo(n, uuid)
end

-- The display the pointer is on, its numbered workspace, and the one
-- `delta` along from it (no wrap-around: nil past either end).
local function neighbor(delta)
    refresh()
    local uuid = pointerUUID()
    local list = {}
    for n in pairs(home) do
        if displayOf(n) == uuid and n <= NAMED_BASE then list[#list + 1] = n end
    end
    table.sort(list)
    local current = under[uuid] or active[uuid]
    for i, n in ipairs(list) do
        if n == current then return uuid, current, list[i + delta] end
    end
    return uuid, current, nil
end

-- Previous/next workspace on the display the pointer is on.
function M.gotoWorkspaceRelative(delta)
    local _, _, target = neighbor(delta)
    if target then M.gotoWorkspace(target) end
end

-- For a swipe towards the workspace `delta` along on the pointer's
-- display: that display, its workspace, the one along, and each one's
-- windows; nil past either end.
function M.neighbor(delta)
    local uuid, from, to = neighbor(delta)
    if not to then return nil end
    claimAll()
    return connected[uuid], from, to, windowsOf(from), windowsOf(to)
end

-- Move the focused window to a workspace and follow it there, like
-- Hyprland's movetoworkspace (not movetoworkspacesilent).
function M.moveToWorkspace(n)
    n = number(n)
    if not n then return end
    local win = Focus.currentWindow()
    if not win then return end
    refresh()
    claimAll()

    local id = win:id()
    if not id or of[id] == n then return end
    local from = (of[id] and shown[of[id]]) or pointerUUID()
    local to = n > NAMED_BASE and from or targetDisplay(n)
    -- Set home before bringMembers so parked members know the target display.
    if not home[n] and to then home[n] = to end
    of[id] = n
    forgetScroll(id)
    bringMembers(id, n)
    save()
    if to ~= from then
        pins[id] = hs.timer.secondsSinceEpoch() + 1
        S.windowInfo[id] = nil
        settle()
        win:moveToScreen(connected[to], false, true, 0)
    end
    S.spaceFocusWin = win
    switchTo(n, to)
end

-- Move the focused window to a workspace without following it, like
-- Hyprland's movetoworkspacesilent: focus stays on the workspace showing.
function M.moveToWorkspaceSilent(n)
    n = number(n)
    if not n then return end
    local win = Focus.currentWindow()
    if not win then return end
    refresh()
    claimAll()

    local id = win:id()
    if not id or onOwnSpace(id) then return end
    local current = of[id]
    if current == n then return end
    local from = (current and shown[current]) or pointerUUID()
    if not home[n] then home[n] = homeFor(n) end
    of[id] = n
    forgetScroll(id)
    bringMembers(id, n)
    if shown[n] then
        if shown[n] ~= from then
            pins[id] = hs.timer.secondsSinceEpoch() + 1
            S.windowInfo[id] = nil
            settle()
            win:moveToScreen(connected[shown[n]], false, true, 0)
        end
    else
        -- Pinned, it would come straight back.
        pinned[id] = nil
        park(win, n)
    end
    save()
    Layout.tileNow()
    focusWorkspace(current or active[from], false, id)
    hideEmptyScratchpads()
end

-- Workspace `n` (a number or a name) if the pointer's display isn't
-- showing it, else back. A scratchpad goes back to the workspace beneath
-- it, or comes to the pointer's display from another.
function M.toggleWorkspace(n)
    n = number(n)
    if not n then return end
    refresh()
    local at = shown[n]
    if n > NAMED_BASE and at == pointerUUID() and active[at] == n and under[at] then
        tileUnder(hideScratchpad(at, true))
        focusWorkspace(active[at], at ~= pointerUUID())
        Hud.switched(at)
        return
    end
    local back = n > NAMED_BASE and lastNumbered or previous
    if active[pointerUUID()] == n and back then
        M.gotoWorkspace(back)
    else
        M.gotoWorkspace(n)
    end
end

-- The name a workspace is shown by.
function M.label(n)
    if n < 0 then
        local screen = connected[home[n]]
        return screen and screen:name() or "?"
    end
    local name = n > NAMED_BASE and (S.cfg.namedWorkspaces or {})[n - NAMED_BASE]
    return name or tostring(n)
end

-- The order workspaces are listed in: by number, displays' own last.
function M.before(a, b)
    if (a < 0) ~= (b < 0) then return b < 0 end
    return math.abs(a) < math.abs(b)
end

-- Back to the workspace shown before the last switch.
function M.gotoPreviousWorkspace()
    if previous then M.gotoWorkspace(previous) end
end

-- The displays left to right (then top to bottom), and where `uuid` is
-- among them.
local function displaysInOrder(uuid)
    local list = {}
    for _, screen in pairs(connected) do list[#list + 1] = screen end
    table.sort(list, function(a, b)
        local af, bf = a:fullFrame(), b:fullFrame()
        if af.x == bf.x then return af.y < bf.y end
        return af.x < bf.x
    end)
    local at = 1
    for i, screen in ipairs(list) do
        list[i] = screen:getUUID()
        if list[i] == uuid then at = i end
    end
    return list, at
end

-- The display of the focused window (else the pointer's), and the one
-- `delta` places from it left to right, wrapping around; nil for that with
-- one display.
local function displayStep(delta)
    refresh()
    local win = Focus.currentWindow()
    local n = win and of[win:id()]
    local from = (n and shown[n]) or pointerUUID()
    local list, at = displaysInOrder(from)
    if #list < 2 then return from, nil end
    return from, list[(at - 1 + delta) % #list + 1]
end

-- Focus the display `delta` places along (Hyprland's focusmonitor): its
-- workspace's last used window, or the middle of an empty one.
function M.focusDisplay(delta)
    local _, to = displayStep(delta)
    if to then focusWorkspace(active[to], true) end
end

-- The display beside display `uuid` in `direction` ("left", "right", "up",
-- "down"): the nearest one past that edge, then the one most in line.
local function displayToward(uuid, direction)
    local f = connected[uuid]:fullFrame()
    local cx, cy = f.x + f.w / 2, f.y + f.h / 2
    local best, bestKey = nil, nil
    for other, screen in pairs(connected) do
        if other ~= uuid then
            local o = screen:fullFrame()
            local gap, offset
            if direction == "left" then gap = f.x - (o.x + o.w)
            elseif direction == "right" then gap = o.x - (f.x + f.w)
            elseif direction == "up" then gap = f.y - (o.y + o.h)
            else gap = o.y - (f.y + f.h) end
            if direction == "left" or direction == "right" then
                offset = math.abs(o.y + o.h / 2 - cy)
            else
                offset = math.abs(o.x + o.w / 2 - cx)
            end
            local key = math.max(gap, 0) * 1e6 + offset
            if gap >= -1 and (not bestKey or key < bestKey) then best, bestKey = other, key end
        end
    end
    return best
end

function M.displayToward(uuid, direction)
    refresh()
    return connected[uuid] and displayToward(uuid, direction) or nil
end

-- Focus the display beside the focused one (else the pointer's) in
-- `direction`, like Hyprland's movefocus past the last window: its
-- workspace's last used window, or the display itself when that's empty.
-- False if there's no display that way.
function M.focusDisplayToward(direction)
    refresh()
    local win = Focus.currentWindow()
    local n = win and of[win:id()]
    local from = (n and shown[n]) or pointerUUID()
    local to = from and connected[from] and displayToward(from, direction)
    if not to then return false end
    focusWorkspace(active[to], true)
    return true
end

-- The pointer is over no window at `point`: a display showing an empty
-- workspace takes focus as the pointer comes onto it (Hyprland focuses the
-- monitor under the pointer).
function M.pointerOverNothing(point)
    -- Not over the menu bar: that shows the menus of the app in front.
    local uuid = nil
    for id, screen in pairs(connected) do
        if Util.pointInFrame(point, screen:frame()) then uuid = id break end
    end
    local n = uuid and active[uuid]
    if not n or focusedEmpty == uuid or M.hasWindows(n) then return end
    focusWorkspace(n, false)
end

-- A window took focus: the empty display that had it doesn't any more. A
-- new window that has no workspace yet is still on its way there.
function M.windowFocused(id)
    if of[id] ~= nil then focusedEmpty = nil end
end

-- Send the focused window to the workspace showing on the display `delta`
-- places along, and follow it.
function M.moveToDisplay(delta)
    local _, to = displayStep(delta)
    if to then M.moveToWorkspace(active[to]) end
end

-- Move the workspace showing on the focused display to the display `delta`
-- places along (Hyprland's movecurrentworkspacetomonitor), windows and
-- all. The display left behind shows another of its workspaces, or a new
-- one; the one it goes to keeps its own for later. Workspaces S.cfg.displays
-- gives a display, and displays' own, stay put.
function M.moveWorkspaceToDisplay(delta)
    local from, to = displayStep(delta)
    if not to then return end
    local n = under[from] or active[from]
    if n < 0 or pinnedTo[n] then return end
    hideScratchpad(from)
    hideScratchpad(to)
    claimAll()
    n = active[from]
    local replacement = nil
    for m, uuid in pairs(home) do
        if uuid == from and m ~= n and m <= NAMED_BASE and not shown[m]
           and (not replacement or m < replacement) then
            replacement = m
        end
    end
    home[n], active[to], active[from] = to, n, replacement
    refresh()

    local until_ = hs.timer.secondsSinceEpoch() + 1
    settle()
    for _, win in ipairs(Util.managedWindows()) do
        local id = win:id()
        if of[id] == n and not nativeBackground(id) then
            pins[id] = until_
            S.windowInfo[id], S.applied[id] = nil, nil
            if groupHidden(id) then park(win, n)
            else win:moveToScreen(connected[to], false, true, 0) end
        end
    end
    lastSwitch = hs.timer.secondsSinceEpoch()
    sync(false)
    local Scroll = package.loaded["hyprspoon.scroll"]
    if Scroll and Scroll.onWorkspaceShow then
        Scroll.onWorkspaceShow("ws" .. tostring(n))
        if replacement then Scroll.onWorkspaceShow("ws" .. tostring(replacement)) end
    end
    Layout.scheduleRetile(true)
    focusWorkspace(n, true)
    Hud.switched(to)
    Hud.switched(from)
end

-- ---------------------------------------------------------------------------
-- Events
-- ---------------------------------------------------------------------------

-- A window became visible, or moved on its own: parked windows go (back)
-- into their corner, ones that are showing come out of it. `force` re-parks
-- a window that is already parked (an app moved it back into view).
function M.place(win, force)
    local id = win and win:id()
    if id and nativeBackground(id) then parked[id] = nil return end
    local n = id and follow(id)
    if not n then
        -- If this brand-new window belongs to an app that just externally
        -- unhid from another workspace, claim it immediately instead of
        -- waiting out the unhide fallback timer.
        if id then
            local pid = (Util.pidByID and Util.pidByID[id]) or (win.pid and win:pid())
            if pid and unhideSwitchTimers[pid] then
                claimExternalUnhide(pid, win)
            end
        end
        -- A pin returning from minimize or full screen rejoins its display.
        -- With tiling off nothing else claims a new window straight away;
        -- one a rule sends to a workspace shouldn't wait for a switch.
        if id and (pinned[id] or (not S.tilingEnabled and Util.rulesFor(win).workspace)) then
            local screen = win:screen()
            if screen then claim(win, screen:getUUID()) end
        end
        return
    end
    if shown[n] and not groupHidden(id) then
        if parked[id] then unpark(win) end
    elseif not parked[id] then
        local pid = (Util.pidByID and Util.pidByID[id]) or (win.pid and win:pid())
        -- Don't corner-park a window whose app is intentionally hidden by
        -- hybrid app-hiding (e.g. a transient visibility event mid-hide).
        if not (pid and hiddenApps[pid]) then
            park(win, n)
            save()
        end
    elseif force then
        -- Our own parking echoes back as moves too.
        local f = win:frame()
        local uuid = displayOf(n)
        if f and uuid and connected[uuid] and not inCorner(f, parkPoint(uuid, f), uuid) then park(win, n) end
    end
end

-- macOS focused a parked window. The user picked it (Cmd-Tab, the Dock, a
-- notification), so go to its workspace. Straight after a window went away
-- or we switched it's macOS choosing a replacement, so focus stays on the
-- workspace showing.
function M.focusedParked(win)
    local id = win and win:id()
    if not id then return end
    local now = hs.timer.secondsSinceEpoch()
    local pid = (Util.pidByID and Util.pidByID[id]) or (win.pid and win:pid())
    if pid and (unhideSwitchTimers[pid] or (suppressSwitchForPid[pid] or 0) > now) then
        return
    end
    local going = Focus.goneBefore(win)
    if going or now - lastSwitch < 0.5 or now - S.lastGoneTime < 1 then
        local n = active[pointerUUID()]
        if n then focusWorkspace(n, false, going) end
        return
    end
    -- If this app just opened a brand-new window (not yet in `of`, or already
    -- claimed on a shown workspace), macOS briefly focusing its old parked
    -- window must not yank us away from the current workspace.
    if pid then
        local app = win.application and win:application()
        local appWins = app and app.allWindows and app:allWindows() or {}
        for _, aw in ipairs(appWins) do
            local aid = aw and aw.id and aw:id()
            if aid and aid ~= id and (not of[aid] or shown[of[aid]])
               and (not aw.isStandard or aw:isStandard()) then
                suppressSwitchForPid[pid] = now + 0.6
                if of[id] and not shown[of[id]] and not parked[id] then
                    park(win, of[id])
                    save()
                end
                focusClaimedWindow(aw)
                return
            end
        end
    end
    local leaf, key
    if Tree.setOf then leaf, key = Tree.setOf(id) end
    if leaf and leaf.kind == "group" then
        Layout.showMember(leaf, id, key)
        -- gotoWorkspace does nothing when this workspace already shows.
        -- Clear parking before the immediate pass places the selected tile.
        if not isHidden(id) then
            unpark(win)
            Layout.tileNow(false)
        end
    end
    local n = of[id]
    -- Beneath a scratchpad: that goes.
    for uuid, base in pairs(under) do
        if base == n and behind[n] then
            S.spaceFocusWin = win
            tileUnder(hideScratchpad(uuid, true))
            focusWorkspace(n, false)
            Hud.switched(uuid)
            return
        end
    end
    -- Already showing on the pointer's display (e.g., a hidden group member
    -- on the active workspace): gotoWorkspace would return early and leave
    -- S.spaceFocusWin dangling without noting focus.
    local ptr = pointerUUID()
    if n and active[ptr] == n and not under[ptr] then
        if Focus.noteFocus then Focus.noteFocus(win) end
        return
    end
    S.spaceFocusWin = win
    M.gotoWorkspace(n)
end

-- Where a parked window goes back to (tiling turned off while it was parked).
function M.setParkedFrame(id, frame)
    if not parked[id] then return end
    parked[id] = { x = frame.x, y = frame.y, w = frame.w, h = frame.h }
    save()
end

-- A scratchpad showing without windows goes, like Hyprland's.
function hideEmptyScratchpads()
    for uuid, base in pairs(under) do
        local n = active[uuid]
        local empty = true
        for id, m in pairs(of) do
            if m == n and not pinned[id] then empty = false break end
        end
        if empty then
            hideScratchpad(uuid)
            Layout.tileNow()
            focusWorkspace(base, false)
            Hud.switched(uuid)
        end
    end
end

-- A group whose shown window has gone shows its next one, which has been
-- parked behind it. The layout sees to those in its trees (reconcileTree);
-- a floating group, one in no tree at the moment and one beneath a
-- scratchpad, which isn't laid out until it's on top, are left to us.
local function showPromoted()
    local out = {}
    for id in pairs(parked) do
        local set, key = Tree.setOf(id)
        local n = of[id]
        if set and n and shown[n] and not groupHidden(id) and (S.autoFloat[id] or not key or behind[n]) then
            local tile = key and set.windowRect
            if tile then parked[id] = { x = tile.x, y = tile.y, w = tile.w, h = tile.h } end
            out[#out + 1] = id
        end
    end
    for _, id in ipairs(out) do
        local win = Util.windowFor(id)
        if win then unpark(win) end
    end
end

-- A window closed, or left for a full-screen Space or the Dock. It stays
-- pinned (pruned in sync once it's gone for good).
function M.forget(id)
    if not id then return end
    local had = of[id] ~= nil or parked[id] ~= nil
    local n = of[id]
    -- On show, the retile hands a set's tile on to its next window. Nothing
    -- lays a hidden workspace out, and its set must not go on being shown by
    -- a window that's gone: the others would count as behind it for good.
    if n and (shown[n] == nil or behind[n]) then
        local set, key = Tree.setOf(id)
        if set and key then Tree.removeMember(set, id) end
    end
    of[id], parked[id], pins[id], info[id] = nil, nil, nil, nil
    if not had then return end
    save()
    hideEmptyScratchpads()
    showPromoted()
end

-- Displays came or went: workspaces of a missing display move to the
-- primary one, and every parked window goes to its (possibly new) corner.
-- Keep slide pictures when a follow-up screen timer sees the same displays.
local lastScreenSig = nil

local function screenSignature()
    local parts = {}
    for _, screen in ipairs(orderedScreens()) do
        local f = screen:fullFrame()
        parts[#parts + 1] = string.format("%s:%.0f,%.0f,%.0f,%.0f",
            tostring(screen:getUUID()), f.x, f.y, f.w, f.h)
    end
    return table.concat(parts, "|")
end

function M.screensChanged()
    local sig = screenSignature()
    if sig ~= lastScreenSig then
        lastScreenSig = sig
        Slide.reset()
    end
    refresh()
    sync(true)
    local Scroll = package.loaded["hyprspoon.scroll"]
    if Scroll and Scroll.onWorkspaceShow then
        for _, n in pairs(active) do
            Scroll.onWorkspaceShow("ws" .. tostring(n))
        end
    end
end

-- The tree key of the workspace showing on a display, and back.
function M.keyForUUID(uuid)
    if not uuid then return nil end
    if not connected[uuid] or not active[uuid] then refresh() end
    local n = active[uuid]
    return n and ("ws" .. tostring(n)) or nil
end

-- The share of the area a workspace's tiles are laid out in: less than
-- the whole for a scratchpad, so the workspace beneath shows around it.
function M.layoutScale(key)
    local n = key and tonumber(key:match("^ws(%-?%d+)$"))
    if n and n > NAMED_BASE then return S.cfg.scratchpadScale end
    return nil
end

function M.uuidForKey(key)
    local n = key and tonumber(key:match("^ws(%-?%d+)$"))
    return n and displayOf(n)
end

-- Background native tabs have no hs.window. Keep their workspace and
-- restart identity without trying to park, focus or resize them.
function M.nativeMember(id, shownID, app, title)
    local previous = of[id]
    -- A reloaded set knows IDs before it has AX titles for background tabs.
    title = title or (info[id] and info[id].title)
    parked[id], pins[id] = nil, nil
    if shownID and of[shownID] then
        -- The set's current workspace wins over a background tab's saved
        -- or stale assignment, including after a move and a reload.
        of[id] = of[shownID]
    end
    if of[id] and info[id] and info[id].app == app and info[id].title == title then
        if of[id] ~= previous then save() end
        return
    end
    if not info[id] then
        local proxy = { id = function() return id end, title = function() return title end }
        local restored = Restore.match(proxy, app)
        of[id] = of[shownID] or restored
    elseif not of[id] then
        of[id] = of[shownID]
    end
    info[id] = { app = app, title = title }
    save()
end

-- Notes every window's title for matching windows after a restart (see
-- hyprspoon/restore.lua). Accessibility calls, so only on the way out.
function M.rememberTitles()
    for _, win in ipairs(Util.managedWindows()) do
        local id = win:id()
        if id and of[id] then
            if not info[id] then
                local app = win:application()
                info[id] = { app = app and app:bundleID() }
            end
            info[id].title = win:title()
        end
    end
    saveNow()
end

-- Brings every parked window back where it was, keeping the workspaces so
-- the next start parks them again. For quitting: nothing would be left to
-- bring them back.
function M.unparkAll()
    if reloading then return end
    unhideAllApps()
    if next(parked) == nil then
        saveNow()
        return
    end
    -- Windows of hidden apps aren't in the filter's list.
    for _, win in ipairs(hs.window.allWindows()) do
        local f = win:id() and parked[win:id()]
        if f then win:setFrame(f, 0) end
    end
    parked = {}
    saveNow()
end

-- For spoon.hyprspoon:rescue(): brings back every parked window, this
-- run's and, from the saved state, those of an earlier run this boot that
-- crashed, then forgets the workspaces so nothing parks them again (each
-- window joins the workspace showing on its display). A frame on a
-- display that has gone is centred on the primary one. Windows hs.window
-- can't reach (on another Space) stay saved as parked, for another go from
-- there. Returns how many came back and how many are still parked.
function M.rescue()
    if saveTimer then saveTimer:stop() saveTimer = nil end
    local frames = {}
    local saved = hs.settings.get(STATE_KEY)
    if type(saved) == "table" and type(saved.boot) == "number"
       and math.abs(saved.boot - Tree.bootTime) < 120 then
        if type(saved.parked) == "table" then
            for id, f in pairs(saved.parked) do frames[tonumber(id)] = f end
        end
        if type(saved.hiddenApps) == "table" then
            for pid in pairs(saved.hiddenApps) do hiddenApps[tonumber(pid)] = true end
        end
    end
    unhideAllApps()
    for id, f in pairs(parked) do frames[id] = f end
    local live = liveIDs(frames)
    if live then
        for id in pairs(frames) do
            if not live[id] then frames[id] = nil end
        end
    end

    local screens, primary = hs.screen.allScreens() or {}, hs.screen.primaryScreen()
    local back = 0
    -- Windows of hidden apps aren't in the filter's list (nor is there
    -- one when hyprspoon isn't running).
    for _, win in ipairs(hs.window.allWindows()) do
        local id = win:id()
        local f = id and frames[id]
        if f then
            local frame = { x = f.x, y = f.y, w = f.w, h = f.h }
            local centre = { x = frame.x + frame.w / 2, y = frame.y + frame.h / 2 }
            local onScreen = false
            for _, screen in ipairs(screens) do
                if Util.pointInFrame(centre, screen:frame()) then onScreen = true break end
            end
            if not onScreen and primary then
                local sf = primary:frame()
                frame.x = sf.x + (sf.w - frame.w) / 2
                frame.y = sf.y + (sf.h - frame.h) / 2
            end
            win:setFrame(frame, 0)
            frames[id] = nil
            back = back + 1
        end
    end

    local missing = 0
    for _ in pairs(frames) do missing = missing + 1 end
    active, under, home, of, pins, pinned, info, parked = {}, {}, {}, {}, {}, {}, {}, frames
    previous, lastNumbered, focusedEmpty = nil, nil, nil
    saveNow()
    Restore.forget()
    return back, missing
end

-- The workspaces in use, by number: { n =, display = UUID showing it or
-- nil } for each.
function M.workspaces()
    local list = {}
    for n in pairs(home) do list[#list + 1] = { n = n, display = shown[n] } end
    table.sort(list, function(a, b) return M.before(a.n, b.n) end)
    return list
end

-- For hyprspoon/overview.lua: each workspace in use, by number, as { n =,
-- display = UUID it shows on, showing =, windows = { { id =, win =,
-- frame = } } }, tiles first, then floats, each with where it is or (when
-- parked) where it goes back to.
function M.overview()
    refresh()
    local byN, list = {}, {}
    for n in pairs(home) do
        byN[n] = { n = n, display = displayOf(n), showing = shown[n] ~= nil, windows = {} }
        list[#list + 1] = byN[n]
    end
    local floats = {}
    for _, win in ipairs(Util.managedWindows()) do
        local id = win:id()
        -- A background native tab has no window on screen of its own: its
        -- set shows as the tab in front, like a group's hidden members.
        local ws = of[id] and not nativeBackground(id) and byN[of[id]]
        if ws and not groupHidden(id) then
            local frame = Tree.rectFor(id) or parked[id]
            if not frame then
                local f = win:frame()
                frame = { x = f.x, y = f.y, w = f.w, h = f.h }
            end
            local entry = { id = id, win = win, frame = frame }
            if S.autoFloat[id] then floats[#floats + 1] = { ws, entry } else table.insert(ws.windows, entry) end
        end
    end
    for _, f in ipairs(floats) do table.insert(f[1].windows, f[2]) end
    table.sort(list, function(a, b) return M.before(a.n, b.n) end)
    return list
end

-- The connected displays, the primary first and then left to right, as
-- { uuid =, screen =, n = the workspace it shows }.
function M.displays()
    refresh()
    local list = {}
    for _, screen in ipairs(orderedScreens()) do
        local uuid = screen:getUUID()
        list[#list + 1] = { uuid = uuid, screen = screen, n = active[uuid] }
    end
    return list
end

-- The workspace with focus: the empty one whose display took focus, else
-- the focused window `win`'s, else the one showing on its display (an app
-- we don't track) or the pointer's.
function M.focusedWorkspace(win)
    if focusedEmpty and connected[focusedEmpty] and active[focusedEmpty] then
        return active[focusedEmpty]
    end
    local n = win and of[win:id()]
    if n and shown[n] and not behind[n] then return n end
    local screen = win and win:screen()
    return active[screen and screen:getUUID() or pointerUUID()]
end

function M.isScratchpad(n)
    return n > NAMED_BASE
end

-- The windows of the workspace a scratchpad showing on display `uuid`
-- covers (they show around it), or nil when no scratchpad is showing there.
function M.beneath(uuid)
    local n, base = active[uuid], under[uuid]
    if not (n and n > NAMED_BASE and base) then return nil end
    return windowsOf(base)
end

-- Pins window `win` to every workspace of its display, or unpins it.
function M.setPinned(win, pin)
    local id = win:id()
    if not id or (pinned[id] == true) == pin then return end
    pinned[id] = pin or nil
    follow(id)
    save()
end

function M.isPinned(id)
    return pinned[id] == true
end

-- The workspace window `id` belongs to, or nil if it has none yet.
function M.workspaceOf(id)
    return of[id]
end

-- Windows `ids` joined a set on tree `key`'s workspace (a drop into a group
-- on another display): they belong to that workspace from now on. The set
-- puts them on its display; the pin keeps a discovery pass that still sees
-- them on the old one from claiming them (and the set) back.
function M.adopt(ids, key)
    local n = key and tonumber(key:match("^ws(%-?%d+)$"))
    if not n then return end
    local now = hs.timer.secondsSinceEpoch()
    for _, id in ipairs(ids) do
        of[id], pins[id] = n, now + 1
        forgetScroll(id)
        S.windowInfo[id] = nil
    end
    save()
end

function M.hasWindows(n)
    for _, m in pairs(of) do
        if m == n then return true end
    end
    return false
end

-- Next free numbered workspace on display `uuid` for the niri-style overview's
-- trailing empty workspace slot; nil if the display already ends in an empty
-- numbered workspace or doesn't own numbered workspaces.
function M.nextEmptyWorkspace(uuid)
    refresh()
    if not uuid or not connected[uuid] then return nil end
    local numbered = {}
    for n in pairs(home) do
        if n >= 1 and n <= NAMED_BASE and displayOf(n) == uuid then
            numbered[#numbered + 1] = n
        end
    end
    table.sort(numbered)
    if #numbered > 0 and not M.hasWindows(numbered[#numbered]) then return nil end
    if declared[uuid] then
        for _, n in ipairs(declared[uuid]) do
            if not home[n] then return n end
        end
        return nil
    end
    if uuid == primaryUUID then
        local n = freeWorkspace(uuid)
        if n <= 10 then return n end
    end
    return nil
end

-- Moves a specific window `win` (visible or parked) to workspace `n` without
-- switching workspaces or playing a slide (used by overview drag-and-drop).
function M.sendWindowToWorkspace(win, n)
    n = number(n)
    if not n or not win then return false end
    local id = win:id()
    if not id or onOwnSpace(id) then return false end
    refresh()
    local current = of[id]
    if current == n then return false end
    -- One not on a workspace yet may be on any display.
    local screen = not current and win:screen()
    local from = (current and displayOf(current)) or (screen and screen:getUUID()) or pointerUUID()
    if not home[n] then home[n] = homeFor(n) end
    local targetUUID = displayOf(n)
    of[id] = n
    forgetScroll(id)
    local set = Tree.setOf(id)
    local front = set and set.windowID
    bringMembers(id, n)
    if current then
        local oldKey = "ws" .. tostring(current)
        if S.trees and S.trees[oldKey] and Tree.removeID then
            S.trees[oldKey] = Tree.removeID(S.trees[oldKey], id)
            S.keyIndex = {}
        end
        if S.maximized and S.maximized[oldKey] == id then
            S.maximized[oldKey] = nil
            if S.filled then S.filled[oldKey] = nil end
        end
    end
    if shown[n] then
        if shown[n] ~= from and connected[shown[n]] then
            pins[id] = hs.timer.secondsSinceEpoch() + 1
            S.windowInfo[id] = nil
            settle()
            win:moveToScreen(connected[shown[n]], false, true, 0)
        end
        if parked[id] then unpark(win) end
        -- Its set comes along, showing another of the windows.
        if front and front ~= id and of[front] == n and parked[front] then
            local shownWin = Util.windowFor(front)
            if shownWin then unpark(shownWin) end
        end
    else
        pinned[id] = nil
        park(win, n)
        -- If sent to a hidden workspace on another display, centre its stored
        -- frame on that display so the overview renders it cleanly there.
        if targetUUID and connected[targetUUID] and parked[id] then
            local sf = connected[targetUUID]:frame()
            local pf = parked[id]
            if not Util.pointInFrame({ x = pf.x + pf.w / 2, y = pf.y + pf.h / 2 }, sf) then
                parked[id] = {
                    x = sf.x + math.max(0, (sf.w - pf.w) / 2),
                    y = sf.y + math.max(0, (sf.h - pf.h) / 2),
                    w = math.min(pf.w, sf.w),
                    h = math.min(pf.h, sf.h),
                }
            end
        end
    end
    forgetEmpty()
    if Tree.saveTrees then Tree.saveTrees() end
    save()
    local prevInstant = S.instantLayout
    S.instantLayout = true
    Layout.tileNow()
    S.instantLayout = prevInstant
    hideEmptyScratchpads()
    return true
end

-- Applies a late-matched title rule's `pin` / `workspace` fields to a live window.
function M.applyRule(win, rule)
    local id = win and win:id()
    if not id or not rule then return false end
    local changed = false
    if rule.pin and not pinned[id] then
        M.setPinned(win, true)
        changed = true
    end
    local wanted = number(rule.workspace)
    if wanted and wanted ~= 0 and of[id] ~= wanted and not (pinned[id] and not shown[wanted]) then
        refresh()
        if not home[wanted] then home[wanted] = homeFor(wanted) end
        local from = of[id] and displayOf(of[id])
        of[id] = wanted
        forgetScroll(id)
        bringMembers(id, wanted)
        local to = shown[wanted]
        if to and to ~= from and connected[to] then
            pins[id] = hs.timer.secondsSinceEpoch() + 1
            S.windowInfo[id] = nil
            win:moveToScreen(connected[to], false, true, 0)
        elseif not to then
            park(win, wanted)
        end
        if not rule.silent then
            S.spaceFocusWin = win
            if ruleSwitchTimer then ruleSwitchTimer:stop() end
            local target = wanted
            ruleSwitchTimer = hs.timer.doAfter(0, function()
                ruleSwitchTimer = nil
                M.gotoWorkspace(target)
            end)
        end
        save()
        changed = true
    end
    return changed
end

-- Puts every window back where its workspace has it. Returns how many were
-- somewhere else; above 0, the caller should retile.
function M.reconcile()
    refresh()
    local changed = sync(true)
    local Scroll = package.loaded["hyprspoon.scroll"]
    if Scroll and Scroll.onWorkspaceShow then
        for _, n in pairs(active) do
            changed = changed + (Scroll.onWorkspaceShow("ws" .. tostring(n)) or 0)
        end
    end
    return changed
end

-- Windows on show by our account that WindowServer has in a parking corner:
-- a move that was lost, or an app that put its window back there.
local function misplaced()
    local frames = Util.native and Util.native("frames")
    if not (frames and frames.bounds) then return {} end
    local Scroll = package.loaded["hyprspoon.scroll"]
    local ids, uuids = {}, {}
    for id, n in pairs(of) do
        local uuid = shown[n]
        if uuid and connected[uuid] and not parked[id] and not groupHidden(id) and not nativeBackground(id)
           and not (S.fullscreen and S.fullscreen[id]) and not (S.offSpace and S.offSpace[id])
           and not (Scroll and Scroll.isAway and Scroll.isAway(id)) then
            ids[#ids + 1], uuids[id] = id, uuid
        end
    end
    local out = {}
    for id, f in pairs(#ids > 0 and frames.bounds(ids) or {}) do
        if inCorner(f, parkPoint(uuids[id], f), uuids[id]) then out[#out + 1] = id end
    end
    table.sort(out)
    return out
end

-- Brings windows misplaced() found back: tiles by the caller's retile (or
-- straight to their tiles beneath a scratchpad, where none goes), others to
-- the middle of their display.
function M.bringIntoView(ids)
    for _, id in ipairs(ids) do
        local n = of[id]
        local screen = n and shown[n] and connected[shown[n]]
        S.applied[id], S.windowInfo[id] = nil, nil
        local tiled = S.tilingEnabled and not S.autoFloat[id] and Tree.findByID(id) ~= nil
            and not (S.untiled and S.untiled["ws" .. tostring(n)])
        local win = Util.winByID[id]
        if screen and not (tiled and not behind[n]) and win and win:id() == id then
            local f, sf = win:frame(), screen:frame()
            local tile = tiled and Tree.rectFor(id)
            if tile then
                f = { x = tile.x, y = tile.y, w = tile.w, h = tile.h }
            elseif f then
                f = { x = sf.x + (sf.w - f.w) / 2, y = sf.y + (sf.h - f.h) / 2, w = f.w, h = f.h }
            end
            if f then
                settle()
                Util.setFrame(win, f, 0)
            end
        end
    end
end

-- A tab behind the one its set shows has no window of its own on screen.
local function backgroundTab(id)
    if nativeBackground(id) then return true end
    local set = Tree.setOf(id)
    if not set or set.windowID == id then return false end
    for _, tab in ipairs(Tree.tabsOf(set, set.windowID) or {}) do
        if tab == id then return true end
    end
    return false
end

-- Diagnostic snapshot for spoon.hyprspoon:doctor().
function M.diagnostics()
    local stranded, parkedCount, wsCount = {}, 0, 0
    for _ in pairs(home) do wsCount = wsCount + 1 end
    for id in pairs(parked) do
        parkedCount = parkedCount + 1
        local n = of[id]
        if n and shown[n] and not groupHidden(id) and not backgroundTab(id) and not onOwnSpace(id) then
            stranded[#stranded + 1] = id
        end
    end
    table.sort(stranded)
    return {
        strandedParked = stranded,
        misplaced = misplaced(),
        parkedCount = parkedCount,
        workspaceCount = wsCount,
    }
end

function M.allTrackedIDs()
    local ids = {}
    for id in pairs(of) do ids[#ids + 1] = id end
    table.sort(ids)
    return ids
end

function M.currentWorkspace()
    local scr = hs and hs.mouse and hs.mouse.getCurrentScreen and hs.mouse.getCurrentScreen()
        or (hs and hs.screen and hs.screen.primaryScreen and hs.screen.primaryScreen())
    local uuid = scr and scr.getUUID and scr:getUUID()
    return uuid and active[uuid] or nil
end

-- Pure helper: decides whether an external app unhide should switch to the
-- app's hidden workspace ("switch") or stay on the current workspace and park
-- its old hidden windows ("stayAndPark") because a brand-new window appeared.
local function decideExternalUnhide(beforeIDs, currentAppWindowIDs, ofMap, shownMap)
    for _, wid in ipairs(currentAppWindowIDs or {}) do
        if wid and (not beforeIDs[wid] or (ofMap[wid] and shownMap[ofMap[wid]])) then
            return "stayAndPark"
        end
    end
    for wid, ws in pairs(ofMap or {}) do
        if not beforeIDs[wid] and shownMap[ws] then
            -- Handled via currentAppWindowIDs when pid matches; keep pure check simple.
        end
    end
    return "switch"
end

M._decideExternalUnhide = decideExternalUnhide

parkHiddenWindowsOfPid = function(pid)
    local parkedAny = false
    for id, n in pairs(of) do
        local wPid = Util.pidByID and Util.pidByID[id]
        if wPid == pid and (not shown[n] or behind[n]) and not pinned[id] and not parked[id] then
            local win = (Util.winByID and Util.winByID[id]) or (Util.windowFor and Util.windowFor(id))
            if win and (not win.id or win:id() == id) then
                park(win, n)
                parkedAny = true
            end
        end
    end
    if parkedAny then save() end
end

function M.start()
    lastScreenSig = screenSignature()
    refresh()
    sync(false)
    if hs and hs.application and hs.application.watcher and not unhideWatcher then
        unhideWatcher = hs.application.watcher.new(function(_, event, app)
            if event ~= hs.application.watcher.unhidden or not app then return end
            local pid = app:pid()
            if not (pid and hiddenApps[pid]) then return end
            -- Ignore unhides triggered during our own switch settle window.
            if hs.timer.secondsSinceEpoch() < (lastSwitch + 0.45) then return end
            hiddenApps[pid] = nil

            -- Snapshot this app's known window IDs before checking whether a new
            -- window caused the unhide (e.g. Option+Return / AppleScript new
            -- window / open -a while the app was hidden on another workspace).
            local beforeIDs = {}
            for id in pairs(of) do
                if (Util.pidByID and Util.pidByID[id]) == pid then
                    beforeIDs[id] = true
                end
            end

            local function resolveUnhide()
                unhideSwitchTimers[pid] = nil
                local appWinIDs, newWin = {}, nil
                local appWins = app.allWindows and app:allWindows() or {}
                for _, aw in ipairs(appWins) do
                    local aid = aw and aw.id and aw:id()
                    if aid and (not aw.isStandard or aw:isStandard()) then
                        appWinIDs[#appWinIDs + 1] = aid
                        if not beforeIDs[aid] or (of[aid] and shown[of[aid]]) then
                            newWin = newWin or aw
                        end
                    end
                end
                local decision = decideExternalUnhide(beforeIDs, appWinIDs, of, shown)
                if decision == "stayAndPark" then
                    claimExternalUnhide(pid, newWin)
                    return
                end

                local policy = (S.cfg and S.cfg.unhidePolicy) or "switchToWorkspace"
                if policy == "rehide" then
                    setAppHidden(pid, true)
                    hiddenApps[pid] = true
                    return
                end
                -- Switch to the MRU workspace holding a window of this app.
                local targetWS = nil
                for _, id in ipairs(Util.focusHistory or {}) do
                    if (Util.pidByID and Util.pidByID[id]) == pid and of[id] then
                        targetWS = of[id]
                        break
                    end
                end
                if not targetWS then
                    for id, n in pairs(of) do
                        if (Util.pidByID and Util.pidByID[id]) == pid then
                            targetWS = n
                            break
                        end
                    end
                end
                if targetWS and not shown[targetWS] then
                    M.gotoWorkspace(targetWS)
                end
            end

            if unhideSwitchTimers[pid] then unhideSwitchTimers[pid]:stop() end
            unhideSwitchTimers[pid] = hs.timer.doAfter(0.08, resolveUnhide)
        end):start()
    end
end

-- Flushes a pending save (reload, shutdown).
function M.stop()
    lastScreenSig = nil
    S.spaceFocusWin = nil
    unhidingPids = {}
    recentlyUnhid = {}
    stopPendingUnhideFocus()
    suppressSwitchForPid = {}
    for pid, t in pairs(unhideSwitchTimers) do
        if t then t:stop() end
        unhideSwitchTimers[pid] = nil
    end
    if unhideWatcher then unhideWatcher:stop() unhideWatcher = nil end
    if ruleSwitchTimer then ruleSwitchTimer:stop() ruleSwitchTimer = nil end
    if saveTimer or next(active) then saveNow() end
end

M.classifyHide = classifyHide

M.park = function(win, n, force)
    local id = win and win:id()
    if id and n and (force or not parked[id]) then park(win, n) save() end
end
M.unpark = function(win)
    -- A user can select a group member from the Dock on a workspace that
    -- is still hidden. Its workspace switch will unpark it after refresh.
    local id = win and win:id()
    if id and not isHidden(id) then unpark(win) end
end
M.isHidden = isHidden
M.isUnhiding = isUnhiding
-- Where a window `size` big is parked on display `uuid` (hyprspoon/scroll.lua
-- parks columns scrolled out of sight there too), or nil if it's not connected.
M.parkPoint = function(uuid, size)
    return connected[uuid] and parkPoint(uuid, size) or nil
end
M.isInCorner = function(frame, point, uuid)
    return connected[uuid] and inCorner(frame, point, uuid) or false
end
M.claim = claim
M.displayOf = displayOf

-- Loaded with the module rather than in start(): if start() fails partway,
-- the window events it already subscribed to still claim windows and save,
-- and doing that over empty state would put every window on one workspace
-- and overwrite the saved one.
loadState()

return M
