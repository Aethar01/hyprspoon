-- Stateful end-to-end invariant simulator: drives real Tree, Spaces, Layout,
-- Discover, Scroll, Group, Master, and Float together across 300 deterministic
-- adversarial operations (workspace switches, scratchpads, floats, groups,
-- layout switches, bogus windowDestroyed, display disconnects, wake reconciles,
-- full screen, reloads, moves that get lost and errors thrown mid-pass) and
-- checks core visibility/parking invariants after every single step.
-- SIM_SEED=n runs another sequence: `for i in $(seq 200); do SIM_SEED=$i lua ...`.
package.path = "./?.lua;" .. package.path

local noop = function() end
local clock = 1000
local timers = {}

local function runTimers()
    local batch = timers
    timers = {}
    for _, t in ipairs(batch) do
        if not t.stopped then t.fn() end
    end
end

-- Two simulated displays (D2 can be disconnected/reconnected mid-run).
local D1 = {
    getUUID = function() return "D1" end,
    name = function() return "Primary" end,
    id = function() return 1 end,
    frame = function() return { x = 0, y = 25, w = 1440, h = 875 } end,
    fullFrame = function() return { x = 0, y = 0, w = 1440, h = 900 } end,
}
local D2 = {
    getUUID = function() return "D2" end,
    name = function() return "External" end,
    id = function() return 2 end,
    frame = function() return { x = 1440, y = 25, w = 1440, h = 875 } end,
    fullFrame = function() return { x = 1440, y = 0, w = 1440, h = 900 } end,
}
local d2Connected = true
local pointerScreen = D1
local function activeScreens()
    return d2Connected and { D1, D2 } or { D1 }
end

-- Simulated WindowServer + window objects.
local liveWins = {} -- id -> win obj
local filterDropped = {} -- id -> true (simulates bogus windowFilter drop)
local winFrames = {} -- id -> { x, y, w, h }
local winScreen = {} -- id -> screen
local focusedID = nil
local nextWinID = 100
local fullScreen = {} -- id -> true on a Space of its own

local function screenForFrame(f)
    local cx = f.x + f.w / 2
    if d2Connected and cx >= 1440 then return D2 end
    return D1
end

local function createWin(screen)
    nextWinID = nextWinID + 1
    local id = nextWinID
    local sf = screen:frame()
    winFrames[id] = { x = sf.x + 100, y = sf.y + 100, w = 600, h = 400 }
    winScreen[id] = screen
    local w = {
        id = function() return id end,
        pid = function() return 2000 + (id % 5) end,
        title = function() return "Win " .. id end,
        subrole = function() return "AXStandardWindow" end,
        role = function() return "AXWindow" end,
        isStandard = function() return true end,
        isVisible = function() return true end,
        isMinimized = function() return false end,
        isFullScreen = function() return fullScreen[id] == true end,
        application = function() return { selectMenuItem = function() return true end, name = function() return "App" .. (id % 5) end, bundleID = function() return "com.app." .. (id % 5) end } end,
        frame = function()
            local f = winFrames[id]
            return f and { x = f.x, y = f.y, w = f.w, h = f.h } or nil
        end,
        screen = function() return winScreen[id] or D1 end,
        setFrame = function(_, r)
            winFrames[id] = { x = r.x, y = r.y, w = r.w, h = r.h }
            winScreen[id] = screenForFrame(r)
        end,
        setTopLeft = function(_, p)
            winFrames[id].x, winFrames[id].y = p.x, p.y
            winScreen[id] = screenForFrame(winFrames[id])
        end,
        setSize = function(_, s)
            winFrames[id].w, winFrames[id].h = s.w, s.h
        end,
        moveToScreen = function(_, s)
            local f = s:frame()
            winFrames[id] = { x = f.x + 50, y = f.y + 50, w = winFrames[id].w, h = winFrames[id].h }
            winScreen[id] = s
        end,
        raise = noop,
        focus = function() focusedID = id end,
    }
    liveWins[id] = w
    return w
end

-- Settings outlive a reload, as copies.
local function copy(v)
    if type(v) ~= "table" then return v end
    local out = {}
    for k, x in pairs(v) do out[k] = copy(x) end
    return out
end
local saved = {}

hs = {
    settings = {
        get = function(k) return copy(saved[k]) end,
        set = function(k, v) saved[k] = copy(v) end,
    },
    execute = function() return "sec = 1000" end,
    json = { encode = function() return "{}" end },
    screen = {
        primaryScreen = function() return D1 end,
        allScreens = activeScreens,
        find = function(uuid)
            if uuid == "D1" then return D1 end
            if uuid == "D2" and d2Connected then return D2 end
            return nil
        end,
    },
    mouse = {
        getCurrentScreen = function() return pointerScreen end,
        absolutePosition = function() return { x = 100, y = 100 } end,
        getButtons = function() return {} end,
    },
    geometry = {
        rect = function(x, y, w, h) return { x = x, y = y, w = w, h = h } end,
        copy = function(r) return { x = r.x, y = r.y, w = r.w, h = r.h } end,
    },
    timer = {
        secondsSinceEpoch = function() return clock end,
        doAfter = function(delay, fn)
            local t = { delay = delay, fn = fn, stopped = false, stop = function(self) self.stopped = true end }
            timers[#timers + 1] = t
            return t
        end,
        delayed = { new = function(_, fn) return { start = noop, stop = noop, fn = fn } end },
    },
    window = {
        focusedWindow = function() return focusedID and liveWins[focusedID] or nil end,
        list = function()
            local out = {}
            for id, w in pairs(liveWins) do
                local f = winFrames[id]
                out[#out + 1] = { kCGWindowNumber = id, kCGWindowBounds = { X = f.x, Y = f.y, Width = f.w, Height = f.h } }
            end
            return out
        end,
        allWindows = function()
            local out = {}
            for _, w in pairs(liveWins) do out[#out + 1] = w end
            return out
        end,
    },
    application = {
        frontmostApplication = function()
            local w = focusedID and liveWins[focusedID]
            return w and { pid = function() return w:pid() end } or nil
        end,
        applicationForPID = function(pid)
            local wins = {}
            for _, w in pairs(liveWins) do
                if w:pid() == pid then wins[#wins + 1] = w end
            end
            if #wins == 0 then return nil end
            return {
                pid = function() return pid end,
                name = function() return "App" .. (pid - 2000) end,
                bundleID = function() return "com.app." .. (pid - 2000) end,
                allWindows = function() return wins end,
                focusedWindow = function() return wins[1] end,
                selectMenuItem = function() return true end,
            }
        end,
    },
    axuielement = {
        windowElement = function()
            return { isAttributeSettable = function() return true end }
        end,
    },
    eventtap = {
        event = {
            types = { mouseMoved = 5 },
            properties = { eventSourceUserData = 42 },
            newMouseEvent = function() return { setProperty = function(self) return self end, post = noop } end,
        },
    },
    alert = { show = noop },
    focus = function() focusedID = nil end,
    reload = noop,
    processInfo = { processID = 1 },
}

-- Lightweight stubs for UI-only modules (bar/hud/border/slide/groupbar/hooks/ffm/drop).
package.loaded["hyprspoon.bar"] = { update = noop, stop = noop }
package.loaded["hyprspoon.hud"] = { update = noop, switched = noop, stop = noop }
local throwIn = 0 -- Border.sync calls until one throws; 0 for never
local function syncBorders()
    if throwIn == 0 then return end
    throwIn = throwIn - 1
    if throwIn == 0 then error("injected") end
end
local fakes = {}
package.loaded["hyprspoon.border"] = {
    sync = syncBorders, syncNow = noop, watch = noop, handOver = noop, forget = noop,
    focused = noop, focusing = noop, unfocused = noop, ringFor = noop, stop = noop,
}
package.loaded["hyprspoon.slide"] = {
    reset = noop, forget = noop, forgetWindow = noop, switch = function() return false end,
    showScratchpad = function() return false end, hideScratchpad = function() return false end,
    bounds = noop, stop = noop,
}
package.loaded["hyprspoon.groupbar"] = { prepare = noop, update = noop, handOver = noop, stop = noop }
package.loaded["hyprspoon.hooks"] = { fire = noop, stop = noop }
package.loaded["hyprspoon.ffm"] = { snapshotBuilt = noop, snapshotDropped = noop, stop = noop }
package.loaded["hyprspoon.drop"] = { sideRect = function(r) return r end }

-- Fake native frames providing liveIDs + bounds + raise + instant set.
local fakeNativeFrames = {
    liveIDs = function()
        local out = {}
        for id in pairs(liveWins) do out[id] = true end
        return out
    end,
    bounds = function(ids)
        local out = {}
        for _, id in ipairs(ids) do
            local f = winFrames[id]
            if f then out[id] = { x = f.x, y = f.y, w = f.w, h = f.h } end
        end
        return out
    end,
    set = function(_, id, x, y, w, h)
        if liveWins[id] then liveWins[id]:setFrame({ x = x, y = y, w = w, h = h }, 0) end
    end,
    focus = function(_, id) focusedID = id return true end,
    raise = function() return true end,
}
package.loaded["hyprspoon.native.frames"] = fakeNativeFrames

local realPrint = print
local printed = {}
print = function(line) printed[#printed + 1] = tostring(line) end

for name, mod in pairs(package.loaded) do
    if name:match("^hyprspoon%.") then fakes[name] = mod end
end

local S, Util, Tree, Float, Focus, Spaces, Scroll, Master, Discover, Layout, Group, Actions, Tracker, Health, Errors

-- Loads every module anew and starts, as Hammerspoon does after a reload.
local function load()
    for name in pairs(package.loaded) do
        if name:match("^hyprspoon%.") then package.loaded[name] = fakes[name] end
    end
    S = require("hyprspoon.state")
    S.tilingEnabled = true
    S.cfg = {
        debug = false,
        reassertFocus = false,
        minWidth = 240,
        minHeight = 140,
        namedWorkspaces = { "A" },
        scratchpadScale = 0.9,
        displays = { Primary = { 1, 2, 3 }, External = { 4, 5 } },
        tiling = { innerGap = 8, outerGap = 8, minRatio = 0.2, maxRatio = 0.8 },
        animations = { windows = { duration = 0 } },
        scrolling = { width = 0.5, duration = 0 },
        master = { ratio = 0.55, count = 1, side = "left" },
        rules = {},
        ignoreApps = {},
    }
    S.running = {
        windowFilter = {
            getWindows = function()
                local out = {}
                for id, w in pairs(liveWins) do
                    if not filterDropped[id] and not fullScreen[id] then out[#out + 1] = w end
                end
                table.sort(out, function(a, b) return a:id() < b:id() end)
                return out
            end,
        },
    }

    Util = require("hyprspoon.util")
    Tree = require("hyprspoon.tree")
    Float = require("hyprspoon.float")
    Focus = require("hyprspoon.focus")
    Spaces = require("hyprspoon.spaces")
    Scroll = require("hyprspoon.scroll")
    Master = require("hyprspoon.master")
    Discover = require("hyprspoon.discover")
    Layout = require("hyprspoon.layout")
    Group = require("hyprspoon.group")
    Actions = require("hyprspoon.actions")
    Tracker = require("hyprspoon.tracker")
    Health = require("hyprspoon.health")
    Errors = require("hyprspoon.errors")

    Spaces.start()
    Tracker.start({})
end
load()

-- Deterministic PRNG (LCG).
local seed = tonumber(os.getenv("SIM_SEED")) or 0x5EED1234
local function rand(n)
    seed = (seed * 1103515245 + 12345) % 2147483648
    return (seed % n) + 1
end

local function liveIDList()
    local ids = {}
    for id in pairs(liveWins) do ids[#ids + 1] = id end
    table.sort(ids)
    return ids
end

local function checkInvariants(step, op)
    assert(S.applyingLayout == false, string.format("step %d (%s): applyingLayout leaked true", step, op))
    assert(Util.inGetWindows() == false, string.format("step %d (%s): inGetWindows leaked true", step, op))
    local diag = Spaces.diagnostics()
    assert(#diag.strandedParked == 0,
        string.format("step %d (%s): stranded parked windows on active workspace: %s",
            step, op, table.concat(diag.strandedParked, ",")))
    -- Every visible tiled window (not hidden, not scrolled away, not floating)
    -- must lie on screen, never stuck in a parking corner.
    for id, w in pairs(liveWins) do
        if not fullScreen[id] and Spaces.workspaceOf(id) and not Spaces.isHidden(id) and not Scroll.isAway(id) and not S.autoFloat[id] then
            local f = winFrames[id]
            local uuid = Spaces.displayOf(Spaces.workspaceOf(id))
            local scr = uuid and hs.screen.find(uuid)
            if scr then
                local ff = scr:fullFrame()
                local stuckCorner = f.x >= ff.x + ff.w - 2 or (f.x + f.w) <= ff.x + 2 or f.y >= ff.y + ff.h - 2
                assert(not stuckCorner,
                    string.format("step %d (%s): visible tiled window %d stuck in corner (%.0f,%.0f,%.0f,%.0f) on %s (ws=%s)",
                        step, op, id, f.x, f.y, f.w, f.h, uuid, tostring(Spaces.workspaceOf(id))))
            end
        end
    end
end

-- Seed 4 initial windows.
for _ = 1, 4 do
    local w = createWin(D1)
    Util.forgetManagedWindows()
    Focus.noteFocus(w)
    Layout.tileNow(false)
end
checkInvariants(0, "init")

-- A minute of the health checks a running hyprspoon makes.
local function heal()
    clock = clock + 601 -- long enough since the last repair to try again
    for _ = 1, 3 do
        clock = clock + 20
        Health.check()
        clock = clock + 2
        runTimers()
    end
end

local layoutNames = { "bsp", "scrolling", "master", "monocle" }

for step = 1, 300 do
    clock = clock + 0.5
    local ids = liveIDList()
    local opIdx = rand(20)
    local op = ""

    if opIdx <= 2 and #ids < 12 then
        op = "open"
        local scr = (d2Connected and rand(2) == 2) and D2 or D1
        local w = createWin(scr)
        Util.forgetManagedWindows()
        Focus.noteFocus(w)
        Layout.tileNow(false)
    elseif opIdx == 3 and #ids > 1 then
        op = "close"
        local id = ids[rand(#ids)]
        liveWins[id] = nil
        filterDropped[id] = nil
        fullScreen[id], S.fullscreen[id], S.offSpace[id] = nil, nil, nil
        Util.unretainWindow(id)
        Util.forgetManagedWindows() -- in init.lua's order (forgetWindow)
        Tree.forget(id)
        Spaces.forget(id)
        Float.forgetFloat(id)
        Scroll.forget(id)
        Discover.forget(id)
        Util.winByID[id] = nil
        Util.forgetManagedWindows()
        Layout.tileNow(false)
    elseif opIdx == 4 and #ids > 0 then
        op = "bogusDestroy"
        local id = ids[rand(#ids)]
        filterDropped[id] = true
        Tracker.adopt(liveWins[id])
        Util.forgetManagedWindows()
        Layout.tileNow(true)
    elseif opIdx == 5 then
        op = "switchWs"
        local ws = rand(d2Connected and 5 or 3)
        pointerScreen = (ws >= 4 and d2Connected) and D2 or D1
        Spaces.gotoWorkspace(ws)
    elseif opIdx == 6 then
        op = "toggleScratchpad"
        pointerScreen = D1
        Spaces.toggleWorkspace("A")
    elseif opIdx == 7 and #ids > 0 then
        op = "toggleFloat"
        local w = liveWins[ids[rand(#ids)]]
        if not Spaces.isHidden(w:id()) then
            Focus.noteFocus(w)
            Actions.toggleFloat()
        end
    elseif opIdx == 8 and #ids > 0 then
        op = "toggleGroup"
        local w = liveWins[ids[rand(#ids)]]
        if not Spaces.isHidden(w:id()) and not S.autoFloat[w:id()] then
            Focus.noteFocus(w)
            Actions.toggleGroup()
        end
    elseif opIdx == 9 and #ids > 0 then
        op = "cycleGroup"
        local w = liveWins[ids[rand(#ids)]]
        if not Spaces.isHidden(w:id()) then
            Focus.noteFocus(w)
            Actions.groupNext()
        end
    elseif opIdx == 10 then
        op = "setLayout"
        local name = layoutNames[rand(#layoutNames)]
        Actions.setLayout(name)
    elseif opIdx == 11 and #ids > 0 then
        op = "sendWindow"
        local w = liveWins[ids[rand(#ids)]]
        local dst = rand(d2Connected and 5 or 3)
        Spaces.sendWindowToWorkspace(w, dst)
    elseif opIdx == 12 then
        op = "toggleDisplay2"
        d2Connected = not d2Connected
        if not d2Connected then
            pointerScreen = D1
            -- macOS moves a removed display's windows to one that's left.
            for id, w in pairs(liveWins) do
                if winScreen[id] == D2 then w:moveToScreen(D1) end
            end
        end
        Spaces.screensChanged()
        Layout.scheduleRetile(true)
        runTimers()
    elseif opIdx == 13 then
        op = "wakeReconcile"
        Tracker.reconcile()
        Util.forgetManagedWindows()
        Spaces.reconcile()
        Layout.tileNow(false)
    elseif opIdx == 14 and #ids > 0 then
        op = "enterFullScreen"
        local id = ids[rand(#ids)]
        if not Spaces.isHidden(id) and not fullScreen[id] and not Scroll.isAway(id) then
            fullScreen[id], S.fullscreen[id], S.offSpace[id] = true, true, true
            Util.forgetManagedWindows()
            Layout.holdForSpaceMove()
            assert(Layout.isHeld(), "passes are held while a window goes full screen")
            Layout.setAside(id)
            Spaces.forget(id)
            Scroll.forget(id)
            Layout.tileNow(false)
            runTimers() -- the Space change, and the retile it asks for
        end
    elseif opIdx == 15 then
        op = "leaveFullScreen"
        for _, id in ipairs(ids) do
            if fullScreen[id] then
                fullScreen[id], S.fullscreen[id], S.offSpace[id] = nil, nil, nil
                Util.forgetManagedWindows()
                Spaces.place(liveWins[id])
                Layout.tileNow(true)
                break
            end
        end
    elseif opIdx == 16 then
        op = "reload"
        local before = {}
        for _, id in ipairs(ids) do
            if not fullScreen[id] then before[id] = Spaces.workspaceOf(id) end
        end
        Layout.stop()
        Spaces.stop()
        Scroll.stop()
        Tracker.stop()
        Util.stop()
        Tree.stop()
        timers = {}
        filterDropped = {}
        load()
        for id in pairs(fullScreen) do S.fullscreen[id], S.offSpace[id] = true, true end
        Layout.tileNow(false)
        for id, n in pairs(before) do
            assert(Spaces.workspaceOf(id) == n, string.format("step %d (reload): window %d went from %s to %s",
                step, id, tostring(n), tostring(Spaces.workspaceOf(id))))
        end
    elseif opIdx == 17 and #ids > 0 then
        op = "lostMove"
        local id = ids[rand(#ids)]
        local n = Spaces.workspaceOf(id)
        if n and not Spaces.isHidden(id) and not Scroll.isAway(id) and not fullScreen[id] and not filterDropped[id] then
            local uuid = Spaces.displayOf(n)
            local f = uuid and hs.screen.find(uuid) and winFrames[id]
            if f then
                local p = Spaces.parkPoint(uuid, f)
                f.x, f.y = p.x, p.y
                heal()
                assert(#Spaces.diagnostics().misplaced == 0,
                    string.format("step %d (lostMove): window %d left in the corner", step, id))
            end
        end
    elseif opIdx == 18 then
        op = "errorMidPass"
        throwIn = rand(3)
        pcall(Spaces.gotoWorkspace, rand(d2Connected and 5 or 3))
        pcall(Layout.tileNow, false)
        throwIn = 0
        heal()
        Util.forgetManagedWindows()
        Layout.tileNow(false)
    else
        op = "filterRecover"
        for id in pairs(filterDropped) do
            filterDropped[id] = nil
            if liveWins[id] then Tracker.seenInFilter(liveWins[id]) end
        end
        Util.forgetManagedWindows()
        Layout.tileNow(true)
    end

    runTimers()
    checkInvariants(step, op)
end

-- Final cleanup check.
Tracker.stop()
Layout.stop()
Spaces.stop()
Util.stop()

realPrint("E2E stateful simulator tests passed (300 steps)")
