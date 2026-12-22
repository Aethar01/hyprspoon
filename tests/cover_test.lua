-- experimental.captureRetile.cover: a new window is covered as it arrives by
-- pictures of the tiles taken beforehand (hyprspoon/slide.lua, layout.lua).
package.path = "./?.lua;" .. package.path

local noop = function() end
local clock = 100
local timers, tap = {}, nil
local buttons = {}
local function timer(delay, fn)
    local t = { delay = delay, fn = fn, running = false }
    function t:start() self.running = true return self end
    function t:stop() self.running = false return self end
    timers[#timers + 1] = t
    return t
end
local screen = {
    frame = function() return { x = 0, y = 25, w = 1000, h = 775 } end,
    fullFrame = function() return { x = 0, y = 0, w = 1000, h = 800 } end,
    getUUID = function() return "D1" end,
}
hs = {
    timer = {
        secondsSinceEpoch = function() return clock end,
        doAfter = function(d, fn) return timer(d, fn):start() end,
        delayed = { new = timer },
    },
    geometry = { rect = function(x, y, w, h) return { x = x, y = y, w = w, h = h } end },
    mouse = { getButtons = function() return buttons end },
    screen = { allScreens = function() return { screen } end },
    eventtap = {
        event = { types = { flagsChanged = 12 } },
        new = function(_, fn)
            tap = { fn = fn, start = function(self) self.on = true return self end, stop = function(self) self.on = false end }
            return tap
        end,
    },
}

local S = {
    tilingEnabled = true, running = { windowFilter = true },
    cfg = {
        tiling = { innerGap = 0, outerGap = 0, minRatio = 0.1, maxRatio = 0.9 },
        experimental = { captureRetile = { cover = true } },
    },
    trees = { ws1 = {} }, applied = {}, windowInfo = {}, untiled = {}, maximized = {}, filled = {},
    autoFloat = {}, fullscreen = {}, offSpace = {}, slots = {}, lastMouseTime = 0,
}
local bounds = {
    [1] = { x = 0, y = 25, w = 500, h = 775 },
    [2] = { x = 500, y = 25, w = 500, h = 775 },
    [3] = { x = 999, y = 799, w = 500, h = 775 }, -- parked
    [9] = { x = 100, y = 60, w = 400, h = 300 },
}
local function window(id) return { id = function() return id end, pid = function() return 7 end } end
local kinds, rules, floats, tiled = {}, {}, {}, { [1] = true, [2] = true, [3] = true }
local warmed, retiles, changed = {}, {}, nil
local slideModule = {
    onChange = function(fn) changed = fn end,
    onReady = noop, forget = noop, stop = noop,
    bounds = function(ids)
        local out = {}
        for _, id in ipairs(ids) do out[id] = bounds[id] end
        return out
    end,
    warm = function(uuid, ids) warmed[#warmed + 1] = uuid and { uuid = uuid, ids = ids } or "cooled" end,
    retile = function(t) retiles[#retiles + 1] = t return #retiles end,
}
package.loaded["hyprspoon.state"] = S
package.loaded["hyprspoon.util"] = {
    native = function(name) return name == "slide" and slideModule or { bounds = slideModule.bounds } end,
    winByID = { [1] = window(1), [2] = window(2), [3] = window(3) },
    pidByID = {}, focusHistory = { 2 }, dlog = noop,
    windowKind = function(win) return kinds[win:id()] or "standard" end,
    rulesFor = function(win) return rules[win:id()] or {} end,
}
package.loaded["hyprspoon.tree"] = {
    keyForScreen = function() return "ws1" end,
    keyUUID = function() return "D1" end,
    leaves = function() return { { windowID = 1 }, { windowID = 2 }, { windowID = 3 } } end,
    findByID = function(id) if tiled[id] then return {}, {}, "ws1" end end,
}
package.loaded["hyprspoon.spaces"] = { isHidden = function() return false end, beneath = function() return S.beneath end }
package.loaded["hyprspoon.float"] = { shouldFloat = function(win) return floats[win:id()] == true end }
package.loaded["hyprspoon.border"] = { ringFor = function() return { width = 3 } end }
package.loaded["hyprspoon.anim"] = { windowDuration = function() return 0.2 end, get = function() return {} end }
package.loaded["hyprspoon.scroll"] = { reveal = noop, stop = noop }
package.loaded["hyprspoon.groupbar"] = { suspend = noop }
for _, name in ipairs({ "tabs", "focus", "discover", "drop", "restore", "hooks", "master", "fit" }) do
    package.loaded["hyprspoon." .. name] = {}
end

local Slide = require("hyprspoon.slide")
local Layout = require("hyprspoon.layout")

-- Only what's on show can be pictured: a parked tile can't.
local shown = Layout.tilesOnShow(screen)
assert(#shown == 2 and shown[1].id == 1 and shown[2].id == 2, "the tiles on show")

-- Taken once things are still after starting, a retile and a focus change.
Slide.start()
assert(tap and tap.on, "listens for modifiers")
local soon = timers[1]
assert(soon.running and soon.delay < 1 and #warmed == 0, "waits for things to settle")
soon.fn()
assert(#warmed == 1 and warmed[1].uuid == "D1" and #warmed[1].ids == 2)
soon.running = false
changed(true)
assert(not soon.running, "not as an overlay goes up")
changed(false)
assert(soon.running, "again as it comes down")
soon.running = false
Layout.focused(1)
assert(soon.running, "again as focus moves")

-- Taken as a modifier goes down, off the tap, and not over and over.
local function flags(f) tap.fn({ getFlags = function() return f end }) end
local function runLast() local t = timers[#timers] if t.running then t.running = false t.fn() end end
clock = 110
local before = #warmed
flags({ alt = true })
assert(#warmed == before, "the key doesn't wait for it")
runLast()
assert(#warmed == before + 1, "taken as Option goes down")
flags({ alt = true, shift = true })
flags({})
clock = 110.1
flags({ cmd = true })
runLast()
assert(#warmed == before + 1, "once, while the last is fresh")
clock = 111
flags({ shift = true })
runLast()
assert(#warmed == before + 1, "Shift is only typing")

-- A new window that will be tiled is covered: every tile stays where it is.
local new = window(9)
assert(Layout.coverNew(new) == true)
local t = retiles[#retiles]
assert(t.cover == true and #t.tiles == 2, "the tiles on show, without the new window")
for _, tile in ipairs(t.tiles) do
    assert(tile.from.x == tile.to.x and tile.from.w == tile.to.w and not tile.appear and tile.ring)
end

-- Any other is left alone.
local count = #retiles
local function refused(why, set, unset)
    set()
    assert(Layout.coverNew(new) == false and #retiles == count, why)
    unset()
end
refused("a dialog", function() kinds[9] = "subwindow" end, function() kinds[9] = nil end)
refused("a float", function() floats[9] = true end, function() floats[9] = nil end)
refused("sent elsewhere by a rule", function() rules[9] = { workspace = 4 } end, function() rules[9] = nil end)
refused("tiled already", function() tiled[9] = true end, function() tiled[9] = nil end)
refused("a button held", function() buttons = { left = true } end, function() buttons = {} end)
refused("over a scratchpad", function() S.beneath = { 1 } end, function() S.beneath = nil end)
refused("a maximized window", function() S.maximized.ws1 = 1 end, function() S.maximized.ws1 = nil end)
refused("off", function() S.cfg.experimental.captureRetile = true end,
    function() S.cfg.experimental.captureRetile = { cover = true } end)
assert(Layout.coverNew(new) == true, "and covered again")

-- An ordinary retile isn't a cover.
Slide.retile(screen, t.tiles, noop)
assert(retiles[#retiles].cover == false)

-- Off, nothing is captured or listened for.
Slide.stop()
assert(not tap.on, "stops listening")
S.cfg.experimental.captureRetile = true
tap, count = nil, #warmed
Slide.start()
Slide.warmNow()
Slide.warmSoon()
assert(tap == nil and #warmed == count, "nothing taken while off")
Slide.stop()

print("Cover tests passed")
