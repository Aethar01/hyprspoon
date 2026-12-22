-- Regression tests for windows randomly staying hidden, parked, or failing to appear.
package.path = "./?.lua;" .. package.path

local function clearModules()
    for name in pairs(package.loaded) do
        if name == "init" or name == "hyprspoon" or name:match("^hyprspoon%.") then
            package.loaded[name] = nil
        end
    end
end

local function runIsolated(name, fn)
    local savedHs = hs
    local ok, err = xpcall(fn, debug.traceback)
    hs = savedHs
    clearModules()
    if not ok then
        error("FAILED [" .. name .. "]: " .. tostring(err), 0)
    end
end

-- 1. Util.windowKind: transient AX failures (nil/empty subrole or nil windowElement)
--    back off and retry once the backoff expires instead of permanently caching "ignored".
runIsolated("windowKind transient AX failure retries and expires managedCache", function()
    clearModules()
    local clock = 100
    local scheduled = {}
    hs = {
        timer = {
            secondsSinceEpoch = function() return clock end,
            delayed = { new = function() return { start = function() end, stop = function() end } end },
            doAfter = function(delay, fn)
                local t = { delay = delay, fn = fn, stopped = false, stop = function(self) self.stopped = true end }
                scheduled[#scheduled + 1] = t
                return t
            end,
        },
        axuielement = { windowElement = function() return nil end },
    }
    local subroles = { [1] = nil, [2] = "AXDialog", [3] = "AXDialog" }
    local axAttrs = { [2] = nil, [3] = { AXModal = false } }
    hs.axuielement.windowElement = function(w)
        local a = axAttrs[w:id()]
        if not a then return nil end
        return { attributeValue = function(_, attr) return a[attr] end }
    end
    local function mkWin(id)
        return {
            id = function() return id end,
            subrole = function() return subroles[id] end,
            pid = function() return 100 + id end,
        }
    end
    local w1, w2, w3 = mkWin(1), mkWin(2), mkWin(3)
    local S = { defaults = {}, running = { windowFilter = { getWindows = function() return { w1, w2, w3 } end } } }
    package.loaded["hyprspoon.state"] = S
    package.loaded["hyprspoon.tree"] = {}
    package.loaded["hyprspoon.border"] = { sync = function() end, watch = function() end }

    local Util = require("hyprspoon.util")
    -- Initial pass: w1 has nil subrole, w2 has nil ax, w3 is a verified helper.
    local list = Util.managedWindows()
    assert(#list == 0, "transiently unreadable windows and helpers are initially skipped")
    assert(Util.windowKinds[1] == nil, "nil subrole must not permanently cache ignored")
    assert(Util.windowKinds[2] == nil, "nil AX element must not permanently cache ignored")
    assert(Util.windowKinds[3] == "ignored", "readable helper without buttons is cached as ignored")

    -- Before backoff expires, managedCache returns cached empty list without retrying.
    subroles[1] = "AXStandardWindow"
    axAttrs[2] = { AXCloseButton = {} }
    clock = 101
    assert(#Util.managedWindows() == 0, "backoff holds during WINDOW_KIND_BACKOFF")

    -- Once backoff expires, managedCache expires automatically and both windows appear.
    clock = 103
    list = Util.managedWindows()
    assert(#list == 2, "w1 and w2 recover automatically once backoff expires, got " .. #list)
    assert(Util.windowKinds[1] == "standard" and Util.windowKinds[2] == "subwindow")
    assert(Util.windowKinds[3] == "ignored", "verified helper stays ignored")
    Util.stop()
end)

-- 2. Util.retainWindow keeps a live window visible in managedWindows() when
--    hs.window.filter falsely drops it, and clears once the filter reports it
--    again or WindowServer confirms it closed.
runIsolated("retainWindow preserves live window dropped by windowFilter", function()
    clearModules()
    local live = { [10] = true }
    hs = {
        timer = {
            secondsSinceEpoch = function() return 100 end,
            delayed = { new = function() return { start = function() end, stop = function() end } end },
            doAfter = function() return { stop = function() end } end,
        },
        window = { list = function()
            local out = {}
            for id in pairs(live) do out[#out + 1] = { kCGWindowNumber = id } end
            return out
        end },
    }
    local filterWins = {}
    local S = {
        defaults = {}, fullscreen = {}, offSpace = {},
        running = { windowFilter = { getWindows = function() return filterWins end } },
    }
    package.loaded["hyprspoon.state"] = S
    package.loaded["hyprspoon.tree"] = {}
    package.loaded["hyprspoon.border"] = { sync = function() end, watch = function() end }
    package.loaded["hyprspoon.native.frames"] = { liveIDs = function() return live end }

    local Util = require("hyprspoon.util")
    local w10 = {
        id = function() return 10 end,
        pid = function() return 500 end,
        subrole = function() return "AXStandardWindow" end,
        isVisible = function() return true end,
        isMinimized = function() return false end,
    }
    Util.retainWindow(w10)
    local got = Util.managedWindows()
    assert(#got == 1 and got[1]:id() == 10, "retained live window stays in managedWindows()")

    -- Once WindowServer reports it closed, it drops out.
    live[10] = nil
    Util.forgetManagedWindows()
    got = Util.managedWindows()
    assert(#got == 0, "closed retained window is dropped once WindowServer confirms")
    Util.stop()
end)

-- 3. Discover: queued snapshot requests are never dropped while in-flight, and
--    live filter windows with states[id] == nil (e.g. layer != 0 dialogs/panels
--    or brand-new windows before snapshot arrival) are preserved.
runIsolated("Discover queues follow-up snapshots and preserves layer!=0 / new windows", function()
    clearModules()
    local clock = 1000
    local callbacks = {}
    local snapshotData = { [100] = { [1] = "shown" } }
    local live = { [1] = true, [2] = true, [3] = false }
    local function mkWin(id)
        return {
            id = function() return id end,
            pid = function() return 100 end,
            title = function() return "w" .. id end,
            isStandard = function() return id ~= 2 end,
            isVisible = function() return true end,
            isMinimized = function() return false end,
            isFullScreen = function() return false end,
            screen = function() return { getUUID = function() return "D1" end } end,
            frame = function() return { x = 0, y = 0, w = 400, h = 300 } end,
        }
    end
    local w1, w2, w3 = mkWin(1), mkWin(2), mkWin(3)
    local filterList = { w1 }
    local S = { cfg = { ignoreApps = {} }, trees = {}, offSpace = {}, setsAway = {}, autoFloat = {}, applied = {} }
    local native = {
        tabSnapshot = function(cb) callbacks[#callbacks + 1] = cb end,
        tabButtons = function() return {} end,
    }
    local Tree = {
        kinds = {}, findByID = function() end, saveTrees = function() end,
        rectFor = function() end, setOf = function() end, registerKind = function() end,
    }
    package.loaded["hyprspoon.state"] = S
    package.loaded["hyprspoon.tree"] = Tree
    package.loaded["hyprspoon.util"] = {
        winByID = {}, forgetManagedWindows = function() end,
        native = function() return native end,
        managedWindows = function() return filterList end,
        isPictureInPicture = function() return false end,
        windowKind = function() return "standard" end,
        isWindowAlive = function(id) return live[id] == true end,
    }
    package.loaded["hyprspoon.float"] = { shouldFloat = function() return false end }
    package.loaded["hyprspoon.spaces"] = {
        isHidden = function() return false end,
        claim = function() return "D1" end,
        nativeMember = function() end,
    }
    package.loaded["hyprspoon.border"] = { sync = function() end, syncNow = function() end }
    package.loaded["hyprspoon.scroll"] = { awayUUID = function() return nil end }
    package.loaded["hyprspoon.layout"] = { scheduleRetile = function() end, snapshotChanged = function() end }
    hs = {
        application = { applicationForPID = function()
            return { name = function() return "App" end, allWindows = function() return { w1 } end }
        end },
        timer = {
            secondsSinceEpoch = function() return clock end,
            doAfter = function() return { stop = function() end } end,
        },
    }

    local Discover = require("hyprspoon.discover")
    -- Start first snapshot (in flight).
    Discover.observe()
    assert(#callbacks == 1)
    -- Request another snapshot while the first is still pending.
    Discover.observe()
    assert(#callbacks == 1, "does not overlap concurrent tabSnapshot calls")
    -- Complete first snapshot: queued follow-up must immediately fire.
    callbacks[1](snapshotData)
    assert(#callbacks == 2, "queued follow-up snapshot fires when in-flight completes")
    callbacks[2](snapshotData)

    -- Now filter reports w1 (in snapshot), w2 (layer!=0 / new, alive in WindowServer,
    -- absent from snapshot), and w3 (stale dead window lagging in filter).
    filterList = { w1, w2, w3 }
    local byScreen = Discover.windowsByScreen()
    local got = {}
    for _, w in ipairs(byScreen.D1 or {}) do got[w:id()] = true end
    assert(got[1] == true, "normal shown window kept")
    assert(got[2] == true, "live layer!=0 or new window with states[id]==nil must not be dropped")
    assert(got[3] == nil, "dead window lagging in filter is still excluded")
    Discover.stop()
end)

-- 4. Spaces.unpark:
--    - Invalidates Layout signature when deferring a tiled window on its active workspace.
--    - Directly moves the window when behind a scratchpad, on an untiled workspace, or when Layout.isHeld().
--    - sync() unparks live windows from Util.winByID even if managedWindows() transiently missed them.
--    - claim() does not return a display UUID when target workspace is covered by a scratchpad.
--    - sendWindowToWorkspace() clears Scroll.away via Scroll.forget.
runIsolated("Spaces unpark, sync fallback, scratchpad claim, and scroll cleanup", function()
    clearModules()
    local noop = function() end
    local moved = {}
    local invalidated = {}
    local scrollForgotten = {}
    local held = false
    local D1 = {
        getUUID = function() return "D1" end,
        name = function() return "Main" end,
        id = function() return 1 end,
        frame = function() return { x = 0, y = 25, w = 1440, h = 875 } end,
        fullFrame = function() return { x = 0, y = 0, w = 1440, h = 900 } end,
    }
    hs = {
        settings = { get = function() return nil end, set = noop },
        screen = { primaryScreen = function() return D1 end, allScreens = function() return { D1 } end },
        mouse = { getCurrentScreen = function() return D1 end, absolutePosition = noop },
        timer = {
            secondsSinceEpoch = function() return 100 end,
            doAfter = function() return { stop = noop } end,
        },
        window = { list = function() return { { kCGWindowNumber = 10 }, { kCGWindowNumber = 11 }, { kCGWindowNumber = 12 } } end },
        focus = noop,
        reload = noop,
    }
    local function mkWin(id)
        local f = { x = 100, y = 100, w = 600, h = 400 }
        return {
            id = function() return id end,
            title = function() return "w" .. id end,
            application = function() return { bundleID = function() return "com.test" end } end,
            frame = function() return { x = f.x, y = f.y, w = f.w, h = f.h } end,
            screen = function() return D1 end,
            raise = noop,
            moveToScreen = noop,
        }
    end
    local w10, w11, w12 = mkWin(10), mkWin(11), mkWin(12)
    local managed = { w10, w11 }
    local S = require("hyprspoon.state")
    S.cfg = { namedWorkspaces = { "S" }, displays = {} }
    S.trees = { ws1 = { windowID = 10 }, ws2 = { windowID = 11 } }
    S.maximized, S.filled, S.untiled, S.windowInfo, S.applied, S.autoFloat = {}, {}, {}, {}, {}, {}
    S.tilingEnabled = true
    S.settleUntil = 0

    local Util = {
        focusHistory = {}, winByID = { [10] = w10, [11] = w11, [12] = w12 },
        native = noop,
        managedWindows = function() return managed end,
        rulesFor = function(w) return w:id() == 12 and { workspace = 1, silent = true } or {} end,
        setFrame = function(w, rect) moved[w:id()] = rect end,
        pointInFrame = function(p, r) return p.x >= r.x and p.x < r.x + r.w and p.y >= r.y and p.y < r.y + r.h end,
    }
    package.loaded["hyprspoon.util"] = Util
    package.loaded["hyprspoon.tree"] = {
        bootTime = 1000, rectFor = noop, setOf = noop,
        membersOf = function(id) return { id } end,
        treeContains = function(tree, id) return tree and tree.windowID == id end,
        removeID = function(tree, id) return tree and tree.windowID == id and nil or tree end,
        saveTrees = noop,
    }
    package.loaded["hyprspoon.focus"] = { invalidateWindowCache = noop, focus = noop, currentWindow = noop }
    package.loaded["hyprspoon.discover"] = { cancelLayoutCheck = noop, windowInfoFor = function() return { uuid = "D1" } end }
    package.loaded["hyprspoon.layout"] = {
        tileNow = noop, scheduleRetile = noop, BSP_SETTLE = 0,
        invalidate = function(key) invalidated[key] = (invalidated[key] or 0) + 1 end,
        isHeld = function() return held end,
    }
    package.loaded["hyprspoon.bar"] = { update = noop }
    package.loaded["hyprspoon.hud"] = { update = noop, switched = noop }
    package.loaded["hyprspoon.border"] = { forget = noop, sync = noop, syncNow = noop }
    package.loaded["hyprspoon.restore"] = { savedActive = function() return {} end, match = noop }
    package.loaded["hyprspoon.slide"] = { reset = noop, forget = noop, switch = noop, showScratchpad = noop, hideScratchpad = noop }
    package.loaded["hyprspoon.hooks"] = { fire = noop }
    package.loaded["hyprspoon.scroll"] = { forget = function(id) scrollForgotten[id] = true end }

    local Spaces = require("hyprspoon.spaces")
    Spaces.start()
    Spaces.claim(w10, "D1")
    Spaces.gotoWorkspace(2)
    assert(moved[10] and moved[10].x > 1400, "w10 parked when leaving ws1")

    -- Simulate managedWindows transiently dropping w10 during switch back to ws1.
    managed = { w11 }
    moved[10] = nil
    invalidated.ws1 = 0
    Spaces.gotoWorkspace(1)
    assert(invalidated.ws1 == 1, "unpark on active tiled ws invalidates ws1 signature even via winByID fallback")

    -- When Layout.isHeld() is true, unpark must restore the frame directly rather
    -- than leaving the window stranded in the corner.
    Spaces.gotoWorkspace(2)
    moved[10] = nil
    held = true
    Spaces.gotoWorkspace(1)
    assert(moved[10] and moved[10].x == 100 and moved[10].y == 100,
        "unpark restores frame directly when Layout is held for a Space move")
    held = false

    -- While scratchpad S covers ws1, claiming a new window assigned to ws1 must
    -- return nil so it is not tiled into the scratchpad's tree.
    Spaces.gotoWorkspace("S")
    local claimedUUID = Spaces.claim(w12, "D1")
    assert(claimedUUID == nil, "window claimed to workspace behind scratchpad must not join scratchpad layout")

    -- Moving a window between workspaces forgets any stale Scroll.away state.
    Spaces.sendWindowToWorkspace(w10, 2)
    assert(scrollForgotten[10] == true, "sendWindowToWorkspace clears Scroll.away state")
    Spaces.stop()
end)

-- 5. Layout.tileNow:
--    - Clears stale screen signature when a workspace becomes empty so a returning window is laid out.
--    - Promotes and unparks a surviving group member when the solo group's shown window closes.
--    - Re-runs a tileNow() call that arrived while S.applyingLayout was true instead of dropping it.
runIsolated("Layout empty signature clear, solo group promotion, and re-entrant tileNow", function()
    clearModules()
    local noop = function() end
    local D1 = {
        getUUID = function() return "D1" end,
        frame = function() return { x = 0, y = 0, w = 1000, h = 800 } end,
    }
    local frames = {}
    local function mkWin(id)
        frames[id] = { x = 999, y = 799, w = 500, h = 400 }
        return {
            id = function() return id end,
            pid = function() return 200 end,
            frame = function() local f = frames[id] return { x = f.x, y = f.y, w = f.w, h = f.h } end,
            setFrame = function(_, r) frames[id] = { x = r.x, y = r.y, w = r.w, h = r.h } end,
            setTopLeft = function(_, p) frames[id].x, frames[id].y = p.x, p.y end,
            setSize = function(_, s) frames[id].w, frames[id].h = s.w, s.h end,
            isVisible = function() return true end,
            isFullScreen = function() return false end,
            screen = function() return D1 end,
        }
    end
    local w1, w2 = mkWin(1), mkWin(2)
    hs = {
        screen = { allScreens = function() return { D1 } end },
        geometry = {
            rect = function(x, y, w, h) return { x = x, y = y, w = w, h = h } end,
            copy = function(r) return { x = r.x, y = r.y, w = r.w, h = r.h } end,
        },
        mouse = { getButtons = function() return {} end, absolutePosition = function() return { x = 0, y = 0 } end },
        timer = {
            secondsSinceEpoch = function() return 100 end,
            doAfter = function() return { stop = noop } end,
        },
        settings = { get = function() return nil end, set = noop },
        execute = function() return "" end,
        json = { encode = function() return "{}" end },
    }
    local S = require("hyprspoon.state")
    S.cfg = {
        debug = false,
        tiling = { innerGap = 0, outerGap = 0, minRatio = 0.2, maxRatio = 0.8 },
        animations = { windows = { duration = 0 } },
    }
    S.tilingEnabled = true
    S.running = { windowFilter = {} }
    S.autoFloat, S.fullscreen, S.offSpace, S.applied, S.windowInfo = {}, {}, {}, {}, {}
    S.openIDs, S.ghosts = {}, {}
    S.settleUntil, S.lastMouseTime = 0, 0

    local Util = {
        winByID = { [1] = w1, [2] = w2 },
        pidByID = { [1] = 200, [2] = 200 },
        focusHistory = { 1 },
        focusTimes = {},
        native = noop,
        dlog = noop,
        pointInFrame = function() return false end,
        windowFor = function(id) return id == 1 and w1 or id == 2 and w2 or nil end,
        setFrame = function(w, r) w:setFrame(r, 0) end,
        focusedWindow = function() return nil end,
        isPictureInPicture = function() return false end,
        rulesFor = function() return {} end,
    }
    package.loaded["hyprspoon.util"] = Util
    package.loaded["hyprspoon.border"] = { sync = noop, syncNow = noop, handOver = noop, forget = noop, focused = noop }
    package.loaded["hyprspoon.groupbar"] = { prepare = noop, update = noop, handOver = noop }
    package.loaded["hyprspoon.focus"] = { invalidateWindowCache = noop, focus = noop, noteFocus = noop }
    package.loaded["hyprspoon.float"] = { raiseFloating = noop }
    package.loaded["hyprspoon.drop"] = { sideRect = function(r) return r end }
    package.loaded["hyprspoon.restore"] = { rebuild = function(_, tree) return tree end }
    package.loaded["hyprspoon.hooks"] = { fire = noop }
    package.loaded["hyprspoon.scroll"] = { enabled = function() return false end, afterClose = noop, bringBack = noop, stop = noop }
    package.loaded["hyprspoon.anim"] = { windowDuration = function() return 0 end }

    local byScreen = { D1 = { w1 } }
    local discoverCalls = 0
    local triggerReentrant = false
    local layoutChecks = {}
    package.loaded["hyprspoon.discover"] = {
        layoutChecks = layoutChecks,
        cancelLayoutCheck = function(id) layoutChecks[id] = nil end,
        windowsByScreen = function()
            discoverCalls = discoverCalls + 1
            if triggerReentrant then
                triggerReentrant = false
                require("hyprspoon.layout").tileNow(false)
            end
            return byScreen
        end,
    }
    local unparked = {}
    package.loaded["hyprspoon.spaces"] = {
        keyForUUID = function() return "ws1" end,
        uuidForKey = function() return "D1" end,
        layoutScale = function() return nil end,
        workspaceOf = function() return 1 end,
        isHidden = function() return false end,
        unpark = function(w) unparked[w:id()] = true end,
        park = noop,
    }

    local Tree = require("hyprspoon.tree")
    local Layout = require("hyprspoon.layout")
    local promoted = nil
    Tree.registerKind("group", {
        show = function(_, _, from, to)
            promoted = { from = from, to = to }
            unparked[to] = true
        end,
        strays = noop,
    })

    -- First pass tiles w1.
    S.openIDs = { [1] = true }
    Layout.tileNow(true)
    assert(frames[1].x == 0 and frames[1].w == 1000, "w1 tiled full screen")

    -- Workspace becomes temporarily empty, and w1 moves off to corner.
    byScreen = { D1 = {} }
    S.openIDs = {}
    Layout.tileNow(true)
    frames[1] = { x = 999, y = 799, w = 500, h = 400 }
    S.applied[1] = nil

    -- w1 returns: stale signature must have been cleared so tileNow(true) re-tiles it!
    byScreen = { D1 = { w1 } }
    S.openIDs = { [1] = true }
    Layout.tileNow(true)
    assert(frames[1].x == 0 and frames[1].w == 1000, "returning window is tiled after workspace was empty")

    -- Solo group {1, 2}: w1 closes while w2 is parked (groupHidden -> not in byScreen.D1, only in S.openIDs).
    S.trees.ws1 = { windowID = 1, members = { 1, 2 }, kind = "group",
        rect = { x = 0, y = 0, w = 1000, h = 800 }, windowRect = { x = 0, y = 0, w = 1000, h = 800 } }
    S.keyIndex = {}
    byScreen = { D1 = {} }
    S.openIDs = { [2] = true }
    Layout.tileNow(true)
    assert(promoted and promoted.from == 1 and promoted.to == 2 and unparked[2],
        "closing shown member of a solo group promotes and unparks its surviving member")
    assert(frames[2].x == 0 and frames[2].w == 1000, "promoted solo group member is placed into the tile")

    -- Re-entrant tileNow() called while S.applyingLayout is true runs right after.
    discoverCalls = 0
    triggerReentrant = true
    byScreen = { D1 = { w2 } }
    S.openIDs = { [2] = true }
    Layout.tileNow(false)
    assert(discoverCalls == 2, "re-entrant tileNow() is queued and runs after the current pass")
    Layout.stop()
end)

-- 6. Mouse: Slide.home discards drag lift without moving a window whose workspace
--    became hidden mid-glide, and a missed mouse-up recovers cleanly on next click.
runIsolated("Mouse drag-home hidden guard and stuck-drag recovery", function()
    clearModules()
    local noop = function() end
    local hidden = false
    local unparkArgs, landed, cancelled, finished, retiled = {}, 0, 0, 0, 0
    local homeCb = nil
    local buttons = { left = false, right = false }
    hs = {
        eventtap = {
            event = { types = { leftMouseDown = 1, leftMouseUp = 2, leftMouseDragged = 3, rightMouseDown = 4, rightMouseUp = 5, rightMouseDragged = 6 } },
            new = function() return { start = function(self) return self end, stop = noop } end,
        },
        mouse = { getButtons = function() return buttons end },
        timer = { secondsSinceEpoch = function() return 100 end, doAfter = function() return { stop = noop } end },
        processInfo = { processID = 1 },
    }
    local S = {
        cfg = { mouse = { move = { "alt" }, resize = { "alt", "shift" } }, minWidth = 100, minHeight = 100 },
        running = {}, windowInfo = {}, applied = {}, settleUntil = 0,
    }
    local framesMod = {
        dragBegin = function() return true end,
        dragEnd = function() return nil, { x = 0, y = 0, w = 400, h = 300 } end,
        dragUnpark = function(discard) unparkArgs[#unparkArgs + 1] = discard == true end,
    }
    local win = {
        id = function() return 42 end, pid = function() return 999 end,
        frame = function() return { x = 0, y = 0, w = 400, h = 300 } end,
        screen = function() return { getUUID = function() return "D1" end, currentMode = function() return { freq = 60 } end } end,
    }
    package.loaded["hyprspoon.state"] = S
    package.loaded["hyprspoon.util"] = {
        native = function(n) return n == "frames" and framesMod or nil end,
        focusWindow = noop,
    }
    package.loaded["hyprspoon.focus"] = { windowUnderPoint = function() return win end }
    package.loaded["hyprspoon.resize"] = { beginResize = noop, resizeBranches = function() return nil, nil end }
    package.loaded["hyprspoon.drop"] = {
        beginDrag = noop, preview = noop, wouldStay = function() return true end,
        finishDrag = function() finished = finished + 1 return true end,
        cancelDrag = function() cancelled = cancelled + 1 end,
    }
    package.loaded["hyprspoon.border"] = { previewer = noop }
    package.loaded["hyprspoon.discover"] = { windowInfoFor = function() return {} end }
    package.loaded["hyprspoon.spaces"] = {
        parkPoint = function() return { x = 1439, y = 899 } end,
        isHidden = function() return hidden end,
    }
    package.loaded["hyprspoon.slide"] = {
        lifter = function() return {}, 0.95 end,
        cancelHome = function() return false end,
        home = function(_, cb) homeCb = cb end,
        land = function() landed = landed + 1 end,
    }
    package.loaded["hyprspoon.layout"] = { scheduleRetile = function() retiled = retiled + 1 end }

    local Mouse = require("hyprspoon.mouse")
    local function ev(t, mods)
        return {
            getType = function() return t end,
            getFlags = function() return { containExactly = function(_, want) return mods and want and mods[1] == want[1] and #mods == #want end } end,
            location = function() return { x = 50, y = 50 } end,
        }
    end

    -- Start lifted drag, drop in place -> Slide.home pending; workspace switches before home finishes.
    assert(Mouse.onMouseEvent(ev(1, { "alt" })) == true)
    assert(Mouse.onMouseEvent(ev(2, { "alt" })) == true)
    assert(homeCb ~= nil)
    hidden = true
    homeCb()
    assert(#unparkArgs == 1 and unparkArgs[1] == true, "hidden workspace discards drag lift without moving window")
    assert(finished == 0 and cancelled == 1 and landed == 1, "drop cancelled and overlay landed cleanly")

    -- Simulate a stuck drag (missed leftMouseUp) followed by a normal click.
    hidden = false
    assert(Mouse.onMouseEvent(ev(1, { "alt" })) == true)
    assert(S.dragState ~= nil)
    buttons.left = false
    Mouse.onMouseEvent(ev(1, {}))
    assert(S.dragState == nil and retiled == 1, "stuck drag recovers cleanly on next press when button is not held")
end)

-- 7. Group.show on a hidden workspace must not move the newly selected member
--    onto the active screen before the workspace switch runs.
runIsolated("Group.show does not move member onto screen while workspace is hidden", function()
    clearModules()
    local noop = function() end
    local moved = {}
    local w1 = { id = function() return 1 end }
    local w2 = { id = function() return 2 end }
    local S = { trees = {}, untiled = {}, keyIndex = {} }
    package.loaded["hyprspoon.state"] = S
    package.loaded["hyprspoon.tree"] = {
        tabsOf = function() return nil end,
        registerKind = noop,
    }
    package.loaded["hyprspoon.util"] = {
        windowFor = function(id) return id == 1 and w1 or id == 2 and w2 or nil end,
        setFrame = function(w, r) moved[w:id()] = r end,
    }
    package.loaded["hyprspoon.spaces"] = {
        isHidden = function() return true end,
        unpark = noop,
        park = noop,
        workspaceOf = function() return 2 end,
    }
    package.loaded["hyprspoon.layout"] = {}
    package.loaded["hyprspoon.focus"] = { invalidateWindowCache = noop }
    package.loaded["hyprspoon.scroll"] = {}

    local Group = require("hyprspoon.group")
    local leaf = { windowID = 2, members = { 1, 2 }, kind = "group",
        windowRect = { x = 0, y = 0, w = 800, h = 600 } }
    Group.show(leaf, "ws2", 1, 2)
    assert(moved[2] == nil, "hidden workspace group switch must not call setFrame prematurely")
end)

-- 8. Discover.forget + markDirty(win, true) evicts closed window immediately
--    from appCache, S.nativeShown, eventWindows, and snapshot so the immediate
--    retile closes up the layout with zero delay.
runIsolated("Discover.forget evicts closed window immediately from caches and snapshot", function()
    clearModules()
    local clock = 1000
    local screen = { getUUID = function() return "D1" end }
    local function mkWin(id)
        return {
            id = function() return id end,
            pid = function() return 200 end,
            title = function() return "w" .. id end,
            isStandard = function() return true end,
            isVisible = function() return true end,
            isMinimized = function() return false end,
            isFullScreen = function() return false end,
            screen = function() return screen end,
            frame = function() return { x = 0, y = 0, w = 500, h = 400 } end,
        }
    end
    local w1, w2 = mkWin(1), mkWin(2)
    local filterList = { w1, w2 }
    local appList = { w1, w2 }
    local S = { cfg = { ignoreApps = {} }, trees = {}, offSpace = {}, setsAway = {}, autoFloat = {}, applied = {}, windowInfo = {}, fullscreen = {} }
    local snapshotCb = nil
    local native = {
        tabSnapshot = function(cb) snapshotCb = cb end,
        tabButtons = function() return {} end,
    }
    package.loaded["hyprspoon.state"] = S
    package.loaded["hyprspoon.tree"] = {
        setOf = function() return nil end,
        nativeTabsEnabled = function() return true end,
        has = function() return false end,
        active = function() return nil end,
        rectFor = function() return nil end,
        findByID = function() return nil end,
        registerKind = function() end,
    }
    package.loaded["hyprspoon.util"] = {
        dlog = function() end,
        managedWindows = function() return filterList end,
        forgetManagedWindows = function() end,
        native = function() return native end,
        pidByID = { [1] = 200, [2] = 200 },
        windowKind = function() return "standard" end,
        isPictureInPicture = function() return false end,
        isWindowAlive = function() return true end,
    }
    package.loaded["hyprspoon.spaces"] = {
        isHidden = function() return false end,
        claim = function() return "D1" end,
        nativeMember = function() end,
    }
    package.loaded["hyprspoon.float"] = { shouldFloat = function() return false end }
    package.loaded["hyprspoon.scroll"] = { awayUUID = function() return nil end }
    package.loaded["hyprspoon.border"] = { sync = function() end, syncNow = function() end }
    package.loaded["hyprspoon.layout"] = { scheduleRetile = function() end, snapshotChanged = function() end }
    hs = {
        timer = { secondsSinceEpoch = function() return clock end },
        application = { applicationForPID = function() return { name = function() return "Ghostty" end, allWindows = function() return appList end } end },
    }
    local Discover = require("hyprspoon.discover")
    -- Populate appCache, S.nativeShown, and snapshot with both windows.
    Discover.windowsByScreen()
    snapshotCb({ [200] = { [1] = "shown", [2] = "shown" } })
    local byScreen = Discover.windowsByScreen()
    assert(#byScreen["D1"] == 2)
    assert(#S.nativeShown == 2)

    -- Window 2 closes: filter drops it, completeDestroy calls forget(2) + markDirty(w2, true).
    -- Even before a new async tabSnapshot arrives and within BSP_APP_CACHE_TTL,
    -- windowsByScreen() must NOT re-include w2.
    filterList = { w1 }
    appList = { w1 }
    Discover.forget(2)
    Discover.markDirty(w2, true)
    assert(#S.nativeShown == 1 and S.nativeShown[1].id == 1, "S.nativeShown evicted w2 immediately")
    byScreen = Discover.windowsByScreen()
    assert(#byScreen["D1"] == 1 and byScreen["D1"][1]:id() == 1, "closed window must not linger in appCache/eventWindows/snapshot")
end)

-- 9. New-window flash reduction: windowCreated records recentCreated even with
--    no pending retile, new windows snap at duration=0 while siblings animate,
--    and windowArrivedNow flushes coalescing timers (not tab-settle holds).
runIsolated("New window snaps immediately even when SL_EVENT_WINDOW_CREATE precedes windowAllowed", function()
    clearModules()
    local noop = function() end
    local clock = 100
    local setFrameCalls = {}
    local timers = {}
    hs = {
        timer = {
            secondsSinceEpoch = function() return clock end,
            doAfter = function(delay, fn)
                local t = { delay = delay, fn = fn, stopped = false, stop = function(self) self.stopped = true end }
                timers[#timers + 1] = t
                return t
            end,
        },
        geometry = {
            rect = function(x, y, w, h) return { x = x, y = y, w = w, h = h } end,
            copy = function(r) return { x = r.x, y = r.y, w = r.w, h = r.h } end,
        },
        mouse = { getButtons = function() return { left = false } end },
        screen = { allScreens = function() return {} end },
    }
    local S = {
        tilingEnabled = true,
        running = { windowFilter = true },
        cfg = { tiling = { innerGap = 0, outerGap = 0, minRatio = 0.1, maxRatio = 0.9 } },
        applied = {}, windowInfo = {}, trees = {}, untiled = {}, maximized = {}, filled = {},
        autoFloat = {}, fullscreen = {}, offSpace = {}, slots = {}, lastMouseTime = 0,
    }
    package.loaded["hyprspoon.state"] = S
    package.loaded["hyprspoon.tree"] = {
        isLeaf = function(n) return n.windowID ~= nil end,
        leaves = function() return {} end,
        pseudoRect = function(r) return r end,
    }
    package.loaded["hyprspoon.util"] = {
        native = function() return { set = noop } end,
        setFrame = function(w, _, dur) setFrameCalls[w:id()] = dur end,
        dlog = noop,
        windowFor = function() return nil end,
    }
    package.loaded["hyprspoon.discover"] = {
        layoutChecks = {},
        cancelLayoutCheck = noop,
        windowsByScreen = function() return {} end,
    }
    package.loaded["hyprspoon.spaces"] = { isHidden = function() return false end, workspaceOf = function() return 1 end }
    package.loaded["hyprspoon.focus"] = { invalidateWindowCache = noop }
    package.loaded["hyprspoon.float"] = { isFloating = function() return false end }
    package.loaded["hyprspoon.border"] = { sync = noop, syncNow = noop }
    package.loaded["hyprspoon.groupbar"] = { prepare = noop, update = noop }
    package.loaded["hyprspoon.scroll"] = { stop = noop }
    package.loaded["hyprspoon.master"] = { stop = noop }
    package.loaded["hyprspoon.layouts"] = { get = function() return "bsp" end }
    package.loaded["hyprspoon.anim"] = { windowDuration = function() return 0.2 end }
    package.loaded["hyprspoon.restore"] = { save = noop }
    package.loaded["hyprspoon.drop"] = { highlight = noop }

    local Layout = require("hyprspoon.layout")
    -- SL_EVENT_WINDOW_CREATE arrives before any retileTimer exists.
    Layout.windowCreated(2)
    assert(Layout.wasRecentlyCreated(2) == true, "recentCreated recorded even without pending retile")
    clock = 102
    assert(Layout.wasRecentlyCreated(2) == false, "recentCreated expires after CREATED_FOR")

    -- New window (id=2) snaps at duration=0 while existing sibling (id=1) animates at 0.2.
    Layout.markNewWindow(2)
    local w1 = { id = function() return 1 end, frame = function() return { x = 0, y = 0, w = 1000, h = 800 } end }
    local w2 = { id = function() return 2 end, frame = function() return { x = 50, y = 50, w = 400, h = 300 } end }
    local root = {
        split = "vertical", ratio = 0.5,
        a = { windowID = 1 },
        b = { windowID = 2 },
    }
    Layout.applyTree(root, { x = 0, y = 0, w = 1000, h = 800 }, { [1] = w1, [2] = w2 })
    assert(setFrameCalls[1] == 0.2, "existing sibling still animates")
    assert(setFrameCalls[2] == 0, "brand-new window snaps directly into tile with duration=0")

    -- windowArrivedNow flushes an ordinary coalescing retile timer, but respects a tab-settle hold.
    local flushed = 0
    package.loaded["hyprspoon.discover"].windowsByScreen = function() flushed = flushed + 1 return {} end
    Layout.scheduleRetile(false, false) -- ordinary 60ms coalescing timer
    Layout.windowArrivedNow({ id = function() return 2 end, pid = function() return 10 end })
    assert(flushed == 1, "windowArrivedNow flushes ordinary coalescing timer immediately")

    Layout.scheduleRetile(false, false, Layout.BSP_TAB_SETTLE) -- tab-settle hold
    Layout.windowArrivedNow({ id = function() return 3 end, pid = function() return 10 end })
    assert(flushed == 1, "windowArrivedNow does not break an active tab-settle hold")
    Layout.stop()

    -- Ghostty opens a window right over its last one, then cascades it: taken
    -- for a tab at first, it's placed as soon as it moves off. A tab stays put.
    local Util = package.loaded["hyprspoon.util"]
    local over = { x = 10, y = 10, w = 500, h = 400 }
    local frame = over
    local old = { id = function() return 5 end, pid = function() return 20 end, frame = function() return over end }
    local fresh = { id = function() return 6 end, pid = function() return 20 end, frame = function() return frame end }
    Util.native, Util.pidByID = function() return nil end, {}
    package.loaded["hyprspoon.tree"].rectFor = function() return nil end
    Util.managedWindows = function() return { old, fresh } end
    local function look()
        local t = timers[#timers]
        assert(t.delay < 0.02 and not t.stopped, "looks again within a frame or so")
        t.fn()
    end
    flushed = 0
    assert(Layout.mayBeTab(fresh), "right over a window of its app: may be a tab")
    Layout.scheduleRetile(false, false)
    Layout.watchMaybeTab(fresh)
    look()
    assert(flushed == 0, "still over it: goes on waiting")
    -- The old tab leaving from under a new one doesn't make it a window.
    Util.managedWindows = function() return { fresh } end
    assert(not Layout.mayBeTab(fresh))
    look()
    frame = { x = 10, y = 10, w = 500, h = 430 } -- a tab bar's height
    look()
    frame = { x = 10, y = 40, w = 500, h = 400 }
    look()
    assert(flushed == 0, "a tab swap goes on waiting for the handoff")
    Util.managedWindows = function() return { old, fresh } end
    frame = { x = 40, y = 10, w = 500, h = 400 } -- the display's top allows no more
    look()
    assert(flushed == 1, "cascaded: placed at once")

    frame = over
    Layout.scheduleRetile(false, false, Layout.BSP_TAB_SETTLE)
    Layout.watchMaybeTab(fresh)
    frame = { x = 40, y = 40, w = 500, h = 400 }
    look()
    assert(flushed == 1, "a tab-settle hold isn't broken")

    Layout.watchMaybeTab(fresh)
    local watch = timers[#timers]
    Layout.forget(6)
    assert(watch.stopped, "a closed window isn't watched")
    Layout.stop()
end)

print("Window visibility regression tests passed")
