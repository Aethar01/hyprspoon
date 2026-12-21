-- tests/standin_test.lua: Pure planning & controller tests for floating window
-- stand-ins (hyprspoon/standin.lua) and float.lua replacement wiring.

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
                local d = { active = false }
                function d:start() self.active = true fn() end
                function d:stop() self.active = false end
                return d
            end,
        },
    },
    mouse = { getButtons = function() return {} end },
    drawing = { color = { asRGB = function() return { red = 0.4, green = 0.6, blue = 0.7, alpha = 1 } end } },
}

local function drainTimers(limit)
    local guard = 0
    while #timers > 0 and guard < (limit or 50) do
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
S.cfg = { float = { keepOnTop = true, cardOnly = false }, border = { active = "#6c99ba", radius = 12 } }
S.tilingEnabled = true
S.autoFloat = {}
S.fullscreen = {}
S.offSpace = {}
S.running = { windowFilter = true }

local stacking = {}
local nativeLog = {}
local nativeShown = {}
local nativeStreams = {}
local nativeZones = {}
local nativeCuts = {}
local nativeHasPic = {}
local nativeCallbacks = {}
local reposted = {}
local focusedIDs = {}
local raisedIDs = {}

local mockNativeStandIn = {
    start = function(cbs) nativeCallbacks = cbs end,
    hasCapture = function() return true end,
    ensure = function(spec) return 9000 + spec.id end,
    show = function(id, live)
        nativeShown[id] = true
        nativeLog[#nativeLog + 1] = { op = "show", id = id, live = live }
    end,
    hide = function(id)
        nativeShown[id] = nil
        nativeLog[#nativeLog + 1] = { op = "hide", id = id }
    end,
    setStream = function(id, on) nativeStreams[id] = on end,
    hasPicture = function(id) return nativeHasPic[id] == true end,
    applyCuts = function(id, cuts) nativeCuts[id] = cuts end,
    setZones = function(zones) nativeZones = zones end,
    setPanelAlpha = function(pnum, a) nativeLog[#nativeLog + 1] = { op = "alpha", pnum = pnum, a = a } end,
    repostClick = function(kind, x, y) reposted[#reposted + 1] = { kind = kind, x = x, y = y } end,
    forget = function(id) nativeShown[id] = nil nativeStreams[id] = nil end,
    hideAll = function() nativeShown = {} end,
    stop = function() nativeShown = {} nativeStreams = {} nativeZones = {} end,
}

local mockFrames = {
    stacking = function() return stacking end,
}

local managed = {}
local Util = {
    native = function(name)
        if name == "standin" then return mockNativeStandIn end
        if name == "frames" then return mockFrames end
        return nil
    end,
    managedWindows = function() return managed end,
    winByID = {},
    pidByID = {},
    raiseWindow = function(win) raisedIDs[#raisedIDs + 1] = win:id() end,
    windowFor = function(id) return Util.winByID[id] end,
}
package.loaded["hyprspoon.util"] = Util
package.loaded["hyprspoon.tree"] = {
    bootTime = 1000,
    findByID = function(id) return not S.autoFloat[id] and {} or nil end,
}
package.loaded["hyprspoon.spaces"] = {
    isHidden = function() return false end,
    workspaceOf = function() return 1 end,
}
package.loaded["hyprspoon.focus"] = {
    focus = function(win) focusedIDs[#focusedIDs + 1] = win:id() end,
}

local StandIn = require("hyprspoon.standin")

-- ---------------------------------------------------------------------------
-- 1. Pure planning tests
-- ---------------------------------------------------------------------------
local floaters = {
    [10] = { x = 100, y = 100, w = 300, h = 200 },
    [11] = { x = 250, y = 150, w = 300, h = 200 }, -- overlaps 10
    [12] = { x = 900, y = 100, w = 200, h = 200 }, -- disjoint from tiles
}
local tiles = {
    [1] = { x = 0, y = 0, w = 500, h = 600 }, -- overlaps 10 and 11
}

-- Stack: tile 1 in front of floater 10; floater 11 in front of tile 1; floater 12 disjoint.
local stack1 = {
    { id = 11, pid = 200, layer = 0, x = 250, y = 150, w = 300, h = 200, alpha = 1 },
    { id = 1,  pid = 100, layer = 0, x = 0,   y = 0,   w = 500, h = 600, alpha = 1 },
    { id = 10, pid = 201, layer = 0, x = 100, y = 100, w = 300, h = 200, alpha = 1 },
    { id = 12, pid = 202, layer = 0, x = 900, y = 100, w = 200, h = 200, alpha = 1 },
}

local cov = StandIn.covered(floaters, tiles, stack1)
assert(cov[10] == true, "floater 10 behind tile 1 is covered")
assert(cov[11] == nil, "floater 11 in front of tile 1 is not covered")
assert(cov[12] == nil, "disjoint floater 12 is not covered")

local risk = StandIn.atRisk(floaters, tiles, stack1)
assert(risk[10] == true and risk[11] == true, "both overlapping floaters are atRisk")
assert(risk[12] == nil, "disjoint floater is not atRisk")

-- Multi-floater occlusion cuts: floater 11 is above floater 10, so 10's stand-in gets a rounded cut for 11.
local cuts = StandIn.chromeCuts(floaters, tiles, { [10] = true }, stack1)
assert(cuts[10] and #cuts[10] == 1 and cuts[10][1].rounded == true and cuts[10][1].x == 250,
    "higher floater 11 cuts lower stand-in 10 with rounded rect")
assert(cuts[11] == nil, "frontmost floater 11 has no cuts")

-- coveredByPress detects clicking tile 1 at (20, 20) will bury floater 11 (and 10).
local press = StandIn.coveredByPress({ x = 20, y = 20 }, stack1, floaters, tiles, 9999)
assert(press and press.tile == 1 and press.floaters[11] and press.floaters[10],
    "press on tile 1 predicts covering overlapping floaters")

-- Press on floater 11 itself does not trigger tile burial.
local pressOnFloat = StandIn.coveredByPress({ x = 300, y = 200 }, stack1, floaters, tiles, 9999)
assert(pressOnFloat == nil, "press on floater itself does not bury")

-- buildPressZones maps tile 1 to warm floater panels.
local zones = StandIn.buildPressZones(floaters, tiles, { [11] = 9011 }, stack1)
assert(#zones == 1 and zones[1].tileID == 1 and zones[1].panels[1].wid == 11 and zones[1].panels[1].panel == 9011,
    "press zone carries tile rect and warm panel numbers")

-- ---------------------------------------------------------------------------
-- 2. Controller lifecycle, confirm-then-hide, and click hand-off
-- ---------------------------------------------------------------------------
local function makeWin(id, pid, rect, appName, title)
    local w = {
        id = function() return id end,
        pid = function() return pid end,
        frame = function() return rect end,
        title = function() return title or appName end,
        application = function() return { name = function() return appName end } end,
    }
    Util.winByID[id] = w
    Util.pidByID[id] = pid
    return w
end

local tileWin = makeWin(1, 100, { x = 0, y = 0, w = 500, h = 600 }, "Terminal", "zsh")
local floatWin10 = makeWin(10, 201, { x = 100, y = 100, w = 300, h = 200 }, "Calculator", "Calculator")
local floatWin11 = makeWin(11, 200, { x = 250, y = 150, w = 300, h = 200 }, "Notes", "Quick Note")
managed = { tileWin, floatWin10, floatWin11 }
S.autoFloat = { [10] = true, [11] = true }
stacking = stack1
nativeHasPic[11] = true

StandIn.start()
assert(StandIn.isShown(10) == true and nativeShown[10] == true, "covered floater 10 gets stand-in on start")
assert(StandIn.isShown(11) == false, "uncovered floater 11 stays hidden")
assert(nativeStreams[10] == true and nativeStreams[11] == true, "both overlapping floaters warm captures")
assert(#nativeZones == 1 and nativeZones[1].tileID == 1, "press tap zone armed for warm floater 11")
assert(nativeCuts[10] and #nativeCuts[10] == 1, "occlusion cut pushed to native panel")

-- Touching stand-in 10 focuses/raises real floater, waits until on top, hides, and reposts click.
-- Simulate real floater rising above tile 1 right after focus/raise.
local oldRaise = Util.raiseWindow
Util.raiseWindow = function(w)
    oldRaise(w)
    stacking = {
        { id = 10, pid = 201, layer = 0, x = 100, y = 100, w = 300, h = 200, alpha = 1 },
        { id = 11, pid = 200, layer = 0, x = 250, y = 150, w = 300, h = 200, alpha = 1 },
        { id = 1,  pid = 100, layer = 0, x = 0,   y = 0,   w = 500, h = 600, alpha = 1 },
    }
end
StandIn.onTouch(10, "click", 150, 150)
drainTimers()
assert(focusedIDs[#focusedIDs] == 10 and raisedIDs[#raisedIDs] == 10, "touch focuses and raises real floater")
assert(StandIn.isShown(10) == false, "stand-in hides once real floater is confirmed on top")
assert(#reposted == 1 and reposted[1].kind == "click" and reposted[1].x == 150, "click reposted to real floater")

-- Suspend for overview / slide hides all stand-ins and clears zones, then restores on resume.
stacking = stack1
StandIn.refreshNow()
assert(StandIn.isShown(10) == true, "stand-in back when covered again")
StandIn.suspend("overview", true)
assert(StandIn.isShown(10) == false and #nativeZones == 0, "overview suspend hides stand-ins and clears zones")
StandIn.suspend("overview", false)
assert(StandIn.isShown(10) == true, "resuming overview restores covered stand-in")

-- Float.raiseFloating delegates cleanly to StandIn (zero extra AX raise calls).
local raisesBefore = #raisedIDs
local Float = require("hyprspoon.float")
Float.raiseFloating()
assert(#raisedIDs == raisesBefore, "Float.raiseFloating uses StandIn instead of blinking AX raises")

StandIn.stop()
assert(StandIn.isShown(10) == false, "stop cleans up stand-ins")

print("StandIn tests passed")
