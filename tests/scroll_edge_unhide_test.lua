-- Run with: lua tests/scroll_edge_unhide_test.lua
-- Unit tests for:
--   1. Border accent staying active when focusing an away scrolling column.
--   2. Ffm screen-edge focus for full-screen scrolling columns (including
--      anti-runaway latching and floating-window precedence).
--   3. Staggered hybrid-hide unhide waiting for all apps on a scrolling
--      workspace before tiling/focusing (preventing column pruning and
--      centerSingle snap-move/snap-back).

package.path = "./?.lua;" .. package.path

local function clearHyprspoon()
    for name in pairs(package.loaded) do
        if name == "hyprspoon" or name:match("^hyprspoon%.") then
            package.loaded[name] = nil
        end
    end
end

local function runIsolated(fn)
    local savedHs = hs
    clearHyprspoon()
    local ok, err = pcall(fn)
    clearHyprspoon()
    hs = savedHs
    if not ok then error(err, 0) end
end

-- 1. Border.focused keeps active accent when focusing a scrolled-away column.
runIsolated(function()
    local noop = function() end
    local focusCalls = {}
    local activeID = nil
    local nativeBorder = {
        style = noop,
        set = noop,
        watch = noop,
        stop = noop,
        active = function() return activeID end,
        focus = function(id)
            activeID = id
            focusCalls[#focusCalls + 1] = id or false
        end,
    }

    hs = {
        settings = { get = function() return nil end, set = noop },
        timer = {
            delayed = { new = function() return { start = noop, stop = noop } end },
            secondsSinceEpoch = function() return 100 end,
        },
        screen = { allScreens = function() return {} end },
        drawing = { color = { asRGB = function() return { red = 0.4, green = 0.6, blue = 0.7, alpha = 1 } end } },
    }

    local S = require("hyprspoon.state")
    S.cfg = {
        border = { active = "#6c99ba", inactive = "#595959", width = 3, radius = 12, fade = 0.1 },
        group = {},
        experimental = {},
    }
    S.fullscreen = {}

    package.loaded["hyprspoon.util"] = {
        native = function(name) return name == "border" and nativeBorder or nil end,
        managedWindows = function() return {} end,
        rulesFor = function() return {} end,
        focusedWindow = function() return nil end,
    }
    package.loaded["hyprspoon.spaces"] = { isHidden = function(id) return id == 99 end }
    package.loaded["hyprspoon.tree"] = {
        behindMaximized = function() return false end,
        filling = function() return false end,
    }
    package.loaded["hyprspoon.scroll"] = { isAway = function(id) return id == 20 end }

    local restyleCalls = {}
    package.loaded["hyprspoon.slide"] = {
        restyleRings = function(id, act, inact)
            restyleCalls[#restyleCalls + 1] = { id = id, act = act, inact = inact }
        end,
    }

    local Border = require("hyprspoon.border")
    Border.start()

    local win20 = { id = function() return 20 end }
    local win99 = { id = function() return 99 end }

    Border.focused(win20)
    assert(activeID == 20, "focusing a scrolled-away window must keep active border ID, got " .. tostring(activeID))
    assert(focusCalls[#focusCalls] == 20, "native.focus should be called with 20, not nil")
    assert(#restyleCalls == 1 and restyleCalls[1].id == 20 and restyleCalls[1].act ~= nil and restyleCalls[1].inact ~= nil,
        "Border.focused should restyle active captureRetile overlay rings immediately")

    Border.focused(win99)
    assert(activeID == nil, "focusing a workspace-hidden window still hides the border")
    assert(#restyleCalls == 2 and restyleCalls[2].id == nil,
        "losing focus should clear active ring accent on captureRetile overlay")
end)

-- 2. Ffm screen-edge focus triggers Scroll.focusEdge, latches until pointer leaves,
--    and yields to floating windows covering the edge.
runIsolated(function()
    local noop = function() end
    local pointer = { x = 500, y = 400 }
    local ffmTimerStarted = false
    local edgeFocused = {}

    hs = {
        settings = { get = function() return nil end, set = noop },
        timer = {
            secondsSinceEpoch = function() return 100 end,
            delayed = { new = function(_, fn) return { start = function() ffmTimerStarted = true end, stop = noop, fire = fn } end },
            doAfter = function() return { stop = noop } end,
        },
        mouse = { absolutePosition = function() return pointer end },
        eventtap = { event = { properties = { eventSourceUserData = "ud" } } },
        caffeinate = { sessionProperties = function() return {} end, watcher = {} },
    }

    local S = require("hyprspoon.state")
    S.cfg = { focusFollowsMouse = true }
    S.running = { ffmTimer = { start = function() ffmTimerStarted = true end, stop = noop } }
    S.autoFloat = { [2] = true }

    local Util = {
        WARP_MOUSE_EVENT = 0x425350,
        FFM_SNAPSHOT_TTL = 1.0,
        pidByID = { [1] = 10, [2] = 20 },
        windowKinds = {},
        pointInFrame = function(p, f)
            return p.x >= f.x and p.x < f.x + f.w and p.y >= f.y and p.y < f.y + f.h
        end,
    }
    package.loaded["hyprspoon.util"] = Util
    package.loaded["hyprspoon.spaces"] = { pointerOverNothing = noop }
    package.loaded["hyprspoon.scroll"] = {
        pointerMayFocus = function() return true end,
        focusEdge = function(key, side)
            edgeFocused[#edgeFocused + 1] = key .. ":" .. side
            return true
        end,
    }

    local edgeRect = { x = 997, y = 30, w = 4, h = 770 }
    local floatRect = { x = 900, y = 30, w = 100, h = 200 }
    local tileWin = { id = function() return 1 end, pid = function() return 10 end }
    local floatWin = { id = function() return 2 end, pid = function() return 20 end }
    local floatVisible = false

    local Focus = {
        snapshotEntryAt = function(p)
            if floatVisible and Util.pointInFrame(p, floatRect) then
                return { id = 2, win = floatWin, frame = floatRect }
            end
            return { id = 1, win = tileWin, frame = { x = 15, y = 30, w = 970, h = 770 } }
        end,
        snapshotEdgeAt = function(p)
            if floatVisible and Util.pointInFrame(p, floatRect) then return nil end
            if Util.pointInFrame(p, edgeRect) then
                return { key = "ws1", side = "right", edgeKey = "ws1:right", frame = edgeRect }
            end
            return nil
        end,
        request = noop,
        invalidateWindowCache = noop,
    }
    package.loaded["hyprspoon.focus"] = Focus
    S.ffmSnapshot = { entries = {}, unmanaged = {}, edges = { { key = "ws1", side = "right", edgeKey = "ws1:right", frame = edgeRect } } }
    S.ffmFocusedID = 1

    local Ffm = require("hyprspoon.ffm")

    local function moveEvent(x, y)
        pointer = { x = x, y = y }
        return {
            getProperty = function() return 0 end,
            location = function() return pointer end,
        }
    end

    -- Move to right edge -> schedules timer -> fires focusEdge.
    ffmTimerStarted = false
    Ffm.onMouseMoved(moveEvent(999, 400))
    assert(ffmTimerStarted, "entering right screen edge should arm hover timer")
    Ffm.ffmFocusPending()
    assert(#edgeFocused == 1 and edgeFocused[1] == "ws1:right", "should focus right column")

    -- Wiggling along the same edge must not re-trigger / chain-scroll.
    ffmTimerStarted = false
    Ffm.onMouseMoved(moveEvent(999, 410))
    assert(not ffmTimerStarted, "staying on same edge must not re-trigger")

    -- Leaving the edge clears the latch; returning triggers again.
    Ffm.onMouseMoved(moveEvent(500, 400))
    ffmTimerStarted = false
    Ffm.onMouseMoved(moveEvent(999, 400))
    assert(ffmTimerStarted, "re-entering edge after leaving should re-arm timer")
    Ffm.ffmFocusPending()
    assert(#edgeFocused == 2 and edgeFocused[2] == "ws1:right", "second edge visit focuses again")

    -- Floating window covering the edge takes precedence over edge focus.
    Ffm.onMouseMoved(moveEvent(500, 400))
    floatVisible = true
    ffmTimerStarted = false
    Ffm.onMouseMoved(moveEvent(999, 100))
    Ffm.ffmFocusPending()
    assert(#edgeFocused == 2, "floating window over edge must not trigger column edge focus")
end)

-- 3. Hybrid-hide unhide notifies Discover.noteUnhidden (clearing stale "other"
--    tabSnapshot states) and preserves still-unhiding windows in Spaces.isUnhiding
--    so Layout.reconcileTree never prunes/reorders/resizes scrolling columns.
runIsolated(function()
    local noop = function() end
    local clock = 100
    local hiddenState = { [10] = false, [20] = false, [30] = false }
    local unhideCalls, hideCalls = {}, {}
    local focusedIDs = {}
    local noteUnhiddenCalls = {}
    local invalidated = {}
    local scrollUnhid = {}

    local function makeWin(id, pid)
        return {
            id = function() return id end,
            pid = function() return pid end,
            frame = function() return { x = 0, y = 0, w = 500, h = 700 } end,
            screen = function() return nil end,
            application = function() return { bundleID = function() return "app." .. pid end } end,
            title = function() return "w" .. id end,
        }
    end
    local win1 = makeWin(1, 10) -- ws1: half-column
    local win2 = makeWin(2, 20) -- ws1: focused column
    local win3 = makeWin(3, 30) -- ws2: window on workspace 2

    local scr = {
        getUUID = function() return "A" end,
        id = function() return 1 end,
        name = function() return "Built-in" end,
        fullFrame = function() return { x = 0, y = 0, w = 1000, h = 800 } end,
        frame = function() return { x = 0, y = 25, w = 1000, h = 775 } end,
    }

    hs = {
        settings = { get = function() return nil end, set = noop },
        timer = {
            secondsSinceEpoch = function() return clock end,
            doAfter = function(_, fn) return { stop = noop, fn = fn } end,
        },
        screen = { allScreens = function() return { scr } end, primaryScreen = function() return scr end },
        mouse = { getCurrentScreen = function() return scr end },
        window = { list = function() return { { kCGWindowNumber = 1 }, { kCGWindowNumber = 2 }, { kCGWindowNumber = 3 } } end },
        application = {
            applicationForPID = function(pid)
                return {
                    hide = function()
                        hiddenState[pid] = true
                        hideCalls[#hideCalls + 1] = pid
                    end,
                    unhide = function()
                        unhideCalls[#unhideCalls + 1] = pid
                    end,
                }
            end,
        },
        focus = noop,
    }

    local S = require("hyprspoon.state")
    S.cfg = {
        hideStrategy = "hybrid",
        unhidePolicy = "switchToWorkspace",
        namedWorkspaces = {},
        displays = {},
    }
    S.tilingEnabled = true
    S.trees, S.maximized, S.filled, S.untiled, S.layouts = {}, {}, {}, {}, {}
    S.applied = { [1] = "r1", [2] = "r2", [3] = "r3" }
    S.windowInfo, S.fullscreen, S.offSpace = {}, {}, {}
    S.settleUntil = 0

    local Util = {
        focusHistory = { 2, 1 },
        pidByID = { [1] = 10, [2] = 20, [3] = 30 },
        winByID = { [1] = win1, [2] = win2, [3] = win3 },
        managedWindows = function()
            local out = {}
            if not hiddenState[10] then out[#out + 1] = win1 end
            if not hiddenState[20] then out[#out + 1] = win2 end
            if not hiddenState[30] then out[#out + 1] = win3 end
            return out
        end,
        native = function() return nil end,
        rulesFor = function() return {} end,
        forgetManagedWindows = noop,
        pointInFrame = function(p, f)
            return p.x >= f.x and p.x < f.x + f.w and p.y >= f.y and p.y < f.y + f.h
        end,
        dlog = noop,
    }
    package.loaded["hyprspoon.util"] = Util
    package.loaded["hyprspoon.tree"] = {
        bootTime = 1000,
        setOf = function() return nil end,
        membersOf = function() return {} end,
        rectFor = function() return nil end,
        treeContains = function() return true end,
    }
    package.loaded["hyprspoon.focus"] = {
        invalidateWindowCache = noop,
        noteFocus = noop,
        focus = function(w) focusedIDs[#focusedIDs + 1] = w:id() end,
    }
    package.loaded["hyprspoon.discover"] = {
        cancelLayoutCheck = noop,
        forget = noop,
        noteUnhidden = function(pid) noteUnhiddenCalls[pid] = (noteUnhiddenCalls[pid] or 0) + 1 end,
        windowInfoFor = function() return { uuid = "A", full = false } end,
    }
    package.loaded["hyprspoon.layout"] = {
        BSP_SETTLE = 0.25,
        tileNow = noop,
        scheduleRetile = noop,
        invalidate = function(key) invalidated[key] = true end,
    }
    package.loaded["hyprspoon.bar"] = { update = noop }
    package.loaded["hyprspoon.hud"] = { update = noop, switched = noop }
    package.loaded["hyprspoon.border"] = { forget = noop, sync = noop }
    package.loaded["hyprspoon.restore"] = { savedActive = function() return {} end, match = function() return nil end, forget = noop }
    package.loaded["hyprspoon.slide"] = {
        switch = function() return true end,
        hideScratchpad = function() return false end,
        forgetWindow = noop,
    }
    package.loaded["hyprspoon.hooks"] = { fire = noop }
    package.loaded["hyprspoon.scroll"] = {
        isAway = function() return false end,
        markUnparked = function(id) scrollUnhid[id] = true end,
    }

    local Spaces = require("hyprspoon.spaces")
    -- Claim win1 and win2 on ws1, then switch to ws2 and claim win3 there.
    Spaces.claim(win1, "A")
    Spaces.claim(win2, "A")
    Spaces.gotoWorkspace(2)
    assert(hiddenState[10] and hiddenState[20], "both ws1 apps should hybrid-hide when switching to ws2")
    Spaces.claim(win3, "A")

    -- Switch back to ws1: both pid 10 and pid 20 enter unhidingPids and notify Discover.
    noteUnhiddenCalls = {}
    scrollUnhid = {}
    Spaces.gotoWorkspace(1)
    assert(Spaces.isUnhiding(1) == true and Spaces.isUnhiding(2) == true, "both ws1 windows are unhiding")
    assert(noteUnhiddenCalls[10] == 1 and noteUnhiddenCalls[20] == 1, "Discover.noteUnhidden called for unhidden PIDs")
    assert(scrollUnhid[1] and scrollUnhid[2], "Scroll.markUnparked notified for unhiding windows")

    -- App 10 finishes unhiding first: win1 clears unhiding while win2 stays protected by isUnhiding.
    hiddenState[10] = false
    invalidated = {}
    assert(Spaces.consumeUnhiding(win1) == true, "consumeUnhiding returns true on windowVisible")
    assert(noteUnhiddenCalls[10] == 2, "consumeUnhiding refreshes Discover.noteUnhidden")
    assert(S.applied[1] == nil and invalidated["ws1"], "consumeUnhiding clears applied/signature so clamped hanging windows snap back")
    assert(Spaces.isUnhiding(1) == false and Spaces.isUnhiding(2) == true, "win2 stays protected until pid 20 unhides")

    -- App 20 finishes unhiding second.
    hiddenState[20] = false
    assert(Spaces.consumeUnhiding(win2) == true, "consumeUnhiding returns true for pid 20")
    assert(Spaces.isUnhiding(2) == false, "win2 no longer unhiding")
end)

-- 4. Discover keeps a just-unhidden window even when tabSnapshot still holds
--    a stale "other" state from while the app was hidden.
runIsolated(function()
    local noop = function() end
    local clock = 100
    local snapCb = nil
    local win = {
        id = function() return 83914 end,
        pid = function() return 86972 end,
        isStandard = function() return true end,
        isVisible = function() return true end,
        isMinimized = function() return false end,
        isFullScreen = function() return false end,
        title = function() return "Outlook" end,
        frame = function() return { x = 15, y = 40, w = 880, h = 700 } end,
        screen = function() return { getUUID = function() return "A" end } end,
    }
    hs = {
        settings = { get = function() return nil end, set = noop },
        timer = { secondsSinceEpoch = function() return clock end, doAfter = function() return { stop = noop } end },
        screen = { allScreens = function() return { { getUUID = function() return "A" end, fullFrame = function() return { x = 0, y = 0, w = 1800, h = 1000 } end } } end },
        application = {
            applicationForPID = function(pid)
                if pid ~= 86972 then return nil end
                return { name = function() return "Microsoft Outlook" end, allWindows = function() return { win } end }
            end,
        },
    }
    local S = require("hyprspoon.state")
    S.cfg = { ignoreApps = {} }
    S.tilingEnabled = true
    S.setsAway = {}
    local framesStub = {
        tabSnapshot = function(cb) snapCb = cb end,
        liveIDs = function() return { [83914] = true } end,
        bounds = function() return { [83914] = { x = 15, y = 40, w = 880, h = 700 } } end,
        tabButtons = function() return {} end,
    }
    package.loaded["hyprspoon.util"] = {
        managedWindows = function() return { win } end,
        native = function(n) return n == "frames" and framesStub or nil end,
        isPictureInPicture = function() return false end,
        windowKind = function() return "standard" end,
        forgetManagedWindows = noop,
        pidByID = { [83914] = 86972 },
        winByID = { [83914] = win },
    }
    package.loaded["hyprspoon.tree"] = {
        setOf = function() return nil end,
        findByID = function() return nil end,
        rectFor = function() return nil end,
        registerKind = noop,
    }
    package.loaded["hyprspoon.tabs"] = {
        detect = function() return {} end,
        assign = function() return {} end,
        strays = function() return {} end,
        background = function() return {} end,
    }
    package.loaded["hyprspoon.float"] = { shouldFloat = function() return false end }
    package.loaded["hyprspoon.spaces"] = {
        isHidden = function() return false end,
        claim = function(_, uuid) return uuid end,
        nativeMember = noop,
    }
    package.loaded["hyprspoon.border"] = { sync = noop }
    package.loaded["hyprspoon.scroll"] = { awayUUID = function() return nil end }
    package.loaded["hyprspoon.layout"] = { scheduleRetile = noop, snapshotChanged = noop }

    local Discover = require("hyprspoon.discover")
    -- Prime a stale "other" snapshot (as captured while Outlook was hybrid-hidden).
    Discover.observe()
    assert(snapCb ~= nil, "tabSnapshot requested")
    snapCb({ [86972] = { [83914] = "other" } })

    -- Without noteUnhidden, stale "other" suppresses the window.
    local byScreen = Discover.windowsByScreen()
    assert(not byScreen["A"] or #byScreen["A"] == 0, "stale 'other' suppresses window before noteUnhidden")

    -- After noteUnhidden, even if an in-flight pre-unhide snapshot delivers "other" again,
    -- Discover keeps the live unhidden window so reconcileTree never prunes/reorders it.
    Discover.noteUnhidden(86972)
    snapCb({ [86972] = { [83914] = "other" } })
    byScreen = Discover.windowsByScreen()
    assert(byScreen["A"] and #byScreen["A"] == 1 and byScreen["A"][1]:id() == 83914,
        "just-unhidden window must not be dropped by stale 'other' snapshot")
end)

print("Scroll edge, border accent, and staggered unhide tests passed")
