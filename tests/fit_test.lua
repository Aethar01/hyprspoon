-- tests/fit_test.lua: Unit & integration tests for MinSizeMemory, LayoutFit,
-- frame readback validation, and transactional rollback / auto-float recovery.

package.path = "./?.lua;" .. package.path

local function noop() end
local timers = {}
local now = 1000

hs = {
    settings = { get = function() return nil end, set = noop },
    execute = function() return "sec = 1000" end,
    timer = {
        secondsSinceEpoch = function() return now end,
        doAfter = function(delay, fn)
            local t = { due = now + delay, fn = fn, active = true }
            t.stop = function(self) self.active = false end
            timers[#timers + 1] = t
            return t
        end,
        delayed = {
            new = function(_, fn)
                return { start = noop, stop = noop, running = function() return false end, fn = fn }
            end,
        },
    },
    geometry = {
        rect = function(x, y, w, h) return { x = x, y = y, w = w, h = h } end,
        copy = function(r) return { x = r.x, y = r.y, w = r.w, h = r.h } end,
    },
    mouse = {
        getButtons = function() return {} end,
        absolutePosition = function() return { x = 500, y = 500 } end,
    },
    alert = { show = noop },
    json = { encode = function() return "{}" end },
    screen = { allScreens = function() return {} end },
    window = { focusedWindow = function() return nil end },
}

local function drainTimers()
    local guard = 0
    while #timers > 0 and guard < 100 do
        guard = guard + 1
        table.sort(timers, function(a, b) return a.due < b.due end)
        local t = table.remove(timers, 1)
        if t.active then
            now = math.max(now, t.due)
            t.active = false
            t.fn()
        end
    end
end

local S = require("hyprspoon.state")
S.cfg = {
    tiling = { outerGap = 10, innerGap = 10, minRatio = 0.2, maxRatio = 0.8, animationDuration = 0 },
    animations = {},
    border = false,
    group = {},
}

local Util = {
    dlog = noop,
    native = function() return nil end,
    focusHistory = {},
    focusTimes = {},
    winByID = {},
    pidByID = {},
    setFrame = function(win, rect) if win.setFrame then win:setFrame(rect, 0) end end,
    isPictureInPicture = function() return false end,
    rulesFor = function() return {} end,
    pointInFrame = function(p, r) return p.x >= r.x and p.x < r.x + r.w and p.y >= r.y and p.y < r.y + r.h end,
    windowFor = function(id) return Util.winByID[id] end,
}
package.loaded["hyprspoon.util"] = Util
package.loaded["hyprspoon.spaces"] = {
    keyForUUID = function() return "ws1" end,
    workspaceKey = function() return "ws1" end,
    screenFor = function() return nil end,
    isHidden = function() return false end,
    layoutScale = function() return nil end,
}

local Tree = require("hyprspoon.tree")
local Fit = require("hyprspoon.fit")

-- ---------------------------------------------------------------------------
-- 1. MinSizeMemory: observed floors, app hints, declared caps, hysteresis, fixed
-- ---------------------------------------------------------------------------
Fit.reset()

local function makeWin(id, bid, frame)
    return {
        id = function() return id end,
        application = function() return { bundleID = function() return bid end, name = function() return bid end } end,
        frame = function() return frame end,
    }
end

-- Declared min == max marks fixed-size immediately on prime.
local fixedW = makeWin(10, "com.example.about", { x = 0, y = 0, w = 500, h = 300 })
Fit.prime({ fixedW }, { [10] = { minW = 500, minH = 300, maxW = 500, maxH = 300, fixed = true } })
assert(Fit.isFixedSize(fixedW) == true, "declared min==max must be treated as fixed-size")

-- Observed refusal raises window floor and feeds appHint for sibling windows.
local w1 = makeWin(1, "com.spotify.client", { x = 0, y = 0, w = 800, h = 600 })
local w2 = makeWin(2, "com.spotify.client", { x = 0, y = 0, w = 800, h = 600 })
assert(Fit.recordRefusal(1, "com.spotify.client",
    { x = 0, y = 0, w = 720, h = 600 },
    { x = 0, y = 0, w = 500, h = 600 },
    { x = 0, y = 0, w = 800, h = 600 }) == true, "width refusal recorded")
local f1 = Fit.floorFor(1)
assert(f1.isEvidence and f1.w == 720 and f1.h == 0 and f1.provenance == "observed", "observed per-axis floor")

-- Sibling window inherits appHint capped by its own declared minimum.
Fit.prime({ w2 }, { [2] = { minW = 480, minH = 0, maxW = 10000, maxH = 10000, fixed = false } })
local f2 = Fit.floorFor(2)
assert(f2.isEvidence and f2.w == 480 and f2.provenance == "appHint", "declared min caps borrowed appHint")

-- Accepted smaller size lowers floor only when >= LOWER_DELTA smaller.
Fit.recordAccepted(1, "com.spotify.client", { x = 0, y = 0, w = 718, h = 600 })
assert(Fit.floorFor(1).w == 720, "sub-delta accept must not lower floor")
Fit.recordAccepted(1, "com.spotify.client", { x = 0, y = 0, w = 680, h = 600 })
assert(Fit.floorFor(1).w == 680, "meaningfully smaller accept lowers floor")

-- Single-axis fixed-size detection (suspect on first, proven on second).
local ray = makeWin(30, "com.raycast.macos", { x = 0, y = 0, w = 960, h = 600 })
Fit.recordRefusal(30, "com.raycast.macos",
    { x = 0, y = 0, w = 960, h = 700 },
    { x = 0, y = 0, w = 1200, h = 700 },
    { x = 0, y = 0, w = 960, h = 600 })
assert(Fit.isFixedSize(ray) == false, "first fixed-size observation is suspect only")
Fit.recordRefusal(30, "com.raycast.macos",
    { x = 0, y = 0, w = 960, h = 700 },
    { x = 0, y = 0, w = 1200, h = 700 },
    { x = 0, y = 0, w = 960, h = 600 })
assert(Fit.isFixedSize(ray) == true, "second fixed-size observation proves fixed-size")
local ray2 = makeWin(31, "com.raycast.macos", { x = 10, y = 10, w = 960, h = 500 })
assert(Fit.isFixedSize(ray2) == true, "fixedAppHint detects new fixed window of same app")
Fit.forgetFixedSize(ray2)
assert(Fit.isFixedSize(ray2) == false, "explicit forgetFixedSize clears app hint")
do
    -- Asked of every new window before it's placed: no call to its app.
    local asked = false
    local plain = setmetatable({ frame = function() asked = true return { x = 0, y = 0, w = 500, h = 400 } end },
        { __index = ray2 })
    assert(Fit.isFixedSize(plain) == false and not asked, "no frame read for an app with no fixed-size hint")
end

-- ---------------------------------------------------------------------------
-- 2. Pure LayoutFit.judge solver
-- ---------------------------------------------------------------------------
local rect1000 = { x = 0, y = 0, w = 1010, h = 800 } -- usable 1000 with gap=10

-- Step 1: Ratios-only fit (window 1 needs 700px wide, window 2 needs 250px wide).
local tree2 = { split = "vertical", ratio = 0.5, a = { windowID = 1 }, b = { windowID = 2 } }
local v1 = Fit.judge({
    tree = tree2,
    rect = rect1000,
    gap = 10,
    minRatio = 0.2,
    maxRatio = 0.8,
    policy = "user",
    floor = function(id)
        if id == 1 then return { w = 700, h = 0, isEvidence = true } end
        if id == 2 then return { w = 250, h = 0, isEvidence = true } end
        return { w = 0, h = 0, isEvidence = false }
    end,
})
assert(v1.status == "fits", "ratios-only should fit 700+250 in 1000")
local r1 = Fit.computeRects(v1.tree, rect1000, 10, 0.2, 0.8)
assert(r1[1].w >= 700 and r1[2].w >= 250, "adjusted ratio satisfies both floors")

-- Step 2: Axis flip when side-by-side cannot fit (both need 700w x 350h in 1010x800).
local v2 = Fit.judge({
    tree = tree2,
    rect = rect1000,
    gap = 10,
    minRatio = 0.2,
    maxRatio = 0.8,
    policy = "user",
    floor = function() return { w = 700, h = 350, isEvidence = true } end,
})
assert(v2.status == "reshaped" and v2.how == "flippedAxes", "unpinned vertical split flips to horizontal")
assert(v2.tree.split == "horizontal", "flipped to horizontal")

-- User policy refuses when split is user-pinned and ratios alone cannot fit.
local pinnedTree = { split = "vertical", ratio = 0.5, userPin = true, a = { windowID = 1 }, b = { windowID = 2 } }
local v3 = Fit.judge({
    tree = pinnedTree,
    rect = rect1000,
    gap = 10,
    minRatio = 0.2,
    maxRatio = 0.8,
    policy = "user",
    floor = function() return { w = 700, h = 350, isEvidence = true } end,
})
assert(v3.status == "refused" and v3.conflict ~= nil, "user policy refuses violating user-pinned split")

-- Automatic policy breaks user pin (step 3) if needed.
local v4 = Fit.judge({
    tree = pinnedTree,
    rect = rect1000,
    gap = 10,
    minRatio = 0.2,
    maxRatio = 0.8,
    policy = "automatic",
    floor = function() return { w = 700, h = 350, isEvidence = true } end,
})
assert(v4.status == "reshaped" and v4.how == "droppedUserPins", "automatic policy flips blocking user pin")

-- Automatic policy drops newcomer first before disturbing incumbents.
local tree3 = {
    split = "vertical",
    ratio = 0.5,
    a = { windowID = 1 },
    b = { split = "vertical", ratio = 0.5, a = { windowID = 2 }, b = { windowID = 3 } },
}
local v5 = Fit.judge({
    tree = tree3,
    rect = rect1000,
    gap = 10,
    minRatio = 0.2,
    maxRatio = 0.8,
    policy = "automatic",
    newcomerIDs = { [3] = true },
    protectedIDs = { [1] = true },
    floor = function() return { w = 600, h = 380, isEvidence = true } end,
})
assert(v5.status == "cannotFit" and #v5.drop == 1 and v5.drop[1] == 3,
    "automatic policy drops unplaceable newcomer 3, keeping incumbents 1 and 2")

-- Last surviving window is never dropped even if wider than screen.
local soloTree = { windowID = 1 }
local v6 = Fit.judge({
    tree = soloTree,
    rect = { x = 0, y = 0, w = 400, h = 400 },
    gap = 10,
    minRatio = 0.2,
    maxRatio = 0.8,
    policy = "automatic",
    floor = function() return { w = 600, h = 400, isEvidence = true } end,
})
assert(v6.status == "cannotFit" and #v6.drop == 0 and v6.rest.windowID == 1,
    "lone window is never dropped")

-- ---------------------------------------------------------------------------
-- 3. Pure validateFrames: acceptance, min-size refusal, pairwise overlap
-- ---------------------------------------------------------------------------
local valOk = Fit.validateFrames(
    { { id = 1, rect = { x = 0, y = 0, w = 500, h = 800 } }, { id = 2, rect = { x = 510, y = 0, w = 500, h = 800 } } },
    { [1] = { x = 0, y = 0, w = 500, h = 800 }, [2] = { x = 510, y = 0, w = 500, h = 800 } },
    { x = 0, y = 0, w = 1010, h = 800 }, 10)
assert(valOk.accepted == true, "exact frames pass validation")

local valRefuse = Fit.validateFrames(
    { { id = 1, rect = { x = 0, y = 0, w = 400, h = 800 } }, { id = 2, rect = { x = 410, y = 0, w = 600, h = 800 } } },
    { [1] = { x = 0, y = 0, w = 550, h = 800 }, [2] = { x = 410, y = 0, w = 600, h = 800 } },
    { x = 0, y = 0, w = 1010, h = 800 }, 10)
assert(valRefuse.accepted == false, "refused min-size fails validation")
assert(valRefuse.refusals[1] and valRefuse.refusals[1].refusedW, "identifies width refusal on window 1")
assert(#valRefuse.overlaps == 1, "detects resulting pairwise overlap")

-- ---------------------------------------------------------------------------
-- 4. Integration: Layout.runUserMutation rollback + Border.flashError
-- ---------------------------------------------------------------------------
Fit.reset()
local flashed = {}
local screenObj = {
    getUUID = function() return "S1" end,
    frame = function() return { x = 0, y = 0, w = 1020, h = 820 } end,
}
hs.screen.allScreens = function() return { screenObj } end

local framesByID = {
    [101] = { x = 10, y = 10, w = 495, h = 800 },
    [102] = { x = 515, y = 10, w = 495, h = 800 },
}
-- Window 101 refuses to go below 495w (e.g., hard app minimum).
local minWByID = { [101] = 495, [102] = 495 }
local function simWin(id)
    return {
        id = function() return id end,
        pid = function() return 900 + id end,
        screen = function() return screenObj end,
        isVisible = function() return true end,
        isFullScreen = function() return false end,
        isStandard = function() return true end,
        application = function() return { bundleID = function() return "app." .. id end, name = function() return "App" .. id end } end,
        frame = function() return hs.geometry.copy(framesByID[id]) end,
        setFrame = function(_, r)
            local w = math.max(minWByID[id] or 0, r.w)
            framesByID[id] = { x = r.x, y = r.y, w = w, h = r.h }
        end,
        setTopLeft = function(_, r) framesByID[id].x, framesByID[id].y = r.x, r.y end,
        setSize = function(_, r)
            framesByID[id].w = math.max(minWByID[id] or 0, r.w)
            framesByID[id].h = r.h
        end,
    }
end
local sim1, sim2 = simWin(101), simWin(102)
Util.winByID[101], Util.winByID[102] = sim1, sim2
Util.pidByID[101], Util.pidByID[102] = 1001, 1002
Util.focusHistory = { 101, 102 }

package.loaded["hyprspoon.tabs"] = { reconcile = noop }
package.loaded["hyprspoon.float"] = { raiseFloating = noop }
package.loaded["hyprspoon.focus"] = { invalidateWindowCache = noop, noteFocus = noop, focus = noop }
package.loaded["hyprspoon.discover"] = {
    layoutChecks = {},
    cancelLayoutCheck = function(id) package.loaded["hyprspoon.discover"].layoutChecks[id] = nil end,
    windowsByScreen = function()
        local list = {}
        for _, w in ipairs({ sim1, sim2 }) do
            if not S.autoFloat[w:id()] then list[#list + 1] = w end
        end
        return { S1 = list }
    end,
}
package.loaded["hyprspoon.border"] = {
    sync = noop,
    ringFor = function() return nil end,
    flashError = function(id, msg) flashed[#flashed + 1] = { id = id, msg = msg } end,
}
package.loaded["hyprspoon.drop"] = { sideRect = function(r) return r end, highlight = function() return { show = noop, delete = noop, frame = noop } end }
package.loaded["hyprspoon.restore"] = { rebuild = function(_, prev) return prev end }
package.loaded["hyprspoon.hooks"] = { fire = noop }
package.loaded["hyprspoon.groupbar"] = { prepare = noop, update = noop }
package.loaded["hyprspoon.scroll"] = { enabled = function() return false end, afterClose = function() return nil end, stop = noop, bringBack = noop }
package.loaded["hyprspoon.master"] = { mode = function() return nil end, stop = noop }
package.loaded["hyprspoon.anim"] = { windowDuration = function() return 0 end }
package.loaded["hyprspoon.spaces"].screenFor = function() return screenObj end

S.tilingEnabled = true
S.running = { windowFilter = true }
S.autoFloat, S.applied, S.floatingFrames, S.maximized, S.filled, S.untiled, S.fullscreen, S.offSpace, S.openIDs =
    {}, {}, {}, {}, {}, {}, {}, {}, { [101] = true, [102] = true }
S.lastMouseTime = 0
S.trees = {
    ws1 = { split = "vertical", ratio = 0.5, userPin = true, a = { windowID = 101 }, b = { windowID = 102 } },
}

local Layout = require("hyprspoon.layout")
-- First settle baseline layout (both fit at 495w).
Layout.tileNow(false, "S1")
drainTimers()
assert(#flashed == 0, "baseline layout fits cleanly")

-- User tries to shrink 101 below its 495w minimum (ratio 0.3 -> 300w):
-- First attempt discovers 101's 495w floor via readback, retries adjusted ratio
-- back to ~0.5 (fits both!) without shaking; then a second attempt when 102
-- ALSO needs 600w rolls back & flashes red!
minWByID[101] = 550
minWByID[102] = 550 -- total 1100 > 1000 usable -> impossible vertically!
Layout.runUserMutation({ "ws1" }, function()
    S.trees.ws1.ratio = 0.35
end, { focusID = 101, onlyScreenUUID = "S1" })
drainTimers()
assert(#flashed >= 1, "impossible user resize rolls back and triggers Border.flashError")
assert(math.abs(S.trees.ws1.ratio - 0.5) < 0.01, "tree ratio rolled back to snapshot (0.5)")

-- Subsequent user mutation with known floors refuses at preflight immediately (0 writes)!
local preFlashes = #flashed
Layout.runUserMutation({ "ws1" }, function()
    S.trees.ws1.ratio = 0.35
end, { focusID = 101, onlyScreenUUID = "S1" })
assert(#flashed == preFlashes + 1, "known floors refuse immediately at preflight with flashError")
assert(math.abs(S.trees.ws1.ratio - 0.5) < 0.01, "preflight refusal keeps snapshot intact")

print("Fit and transactional layout tests passed")
