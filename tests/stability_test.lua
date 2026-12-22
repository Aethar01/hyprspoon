-- Run with: lua tests/stability_test.lua
-- One failure must stay one failure: errors are recorded and contained
-- (hyprspoon/errors.lua), stop() and quitting go on past a broken step,
-- repairs wait and give up (hyprspoon/health.lua), and a rebuilt native
-- module is the one loaded (hyprspoon/util.lua).
package.path = "./?.lua;" .. package.path

local noop = function() end
local realPrint = print
print = noop

local function clear()
    for name in pairs(package.loaded) do
        if name:match("^hyprspoon%.") then package.loaded[name] = nil end
    end
end

-- Errors: contained, counted, shown once; timers held until they fire.
do
    clear()
    local alerts, timers = 0, setmetatable({}, { __mode = "k" })
    hs = {
        alert = { show = function() alerts = alerts + 1 end },
        timer = { doAfter = function(_, fn)
            local t = { fn = fn, stop = function(self) self.stopped = true end }
            timers[t] = true
            return t
        end },
    }
    local Errors = require("hyprspoon.errors")
    local ok, a, b = Errors.try("fine", function(x) return x, nil end, 5)
    assert(ok and a == 5 and b == nil)
    assert(Errors.guard("fine", function() return true end)() == true, "an event tap's answer gets through")
    local bad = Errors.guard("bad", function() error("boom") end)
    assert(select("#", bad()) == 0, "a failed callback returns nothing")
    bad()
    local report = Errors.report()
    assert(report.total == 2 and alerts == 1, "both counted, shown once")
    assert(report.recent[1].where == "bad" and report.recent[1].message:find("boom"))

    local fired = 0
    Errors.after(1, "later", function() fired = fired + 1 end)
    collectgarbage() collectgarbage()
    local t = next(timers)
    assert(t, "a timer nobody keeps isn't collected")
    t.fn()
    assert(fired == 1)
    t = nil
    collectgarbage() collectgarbage()
    assert(next(timers) == nil, "and is let go once it has fired")
    local kept = Errors.after(1, "never", function() fired = fired + 1 end)
    Errors.stop()
    assert(kept.stopped, "stop() cancels it")
end

-- Every module init.lua needs, empty but for stops that are counted.
local function loadInit(broken)
    clear()
    local calls, order = {}, {}
    local function note(name)
        return function()
            calls[name] = (calls[name] or 0) + 1
            order[#order + 1] = name
            if broken[name] then error(name .. " broke") end
        end
    end
    hs = { settings = { get = noop, set = noop } }
    local modules = { "actions", "util", "tree", "float", "focus", "discover", "layout", "drop", "resize",
        "mouse", "ffm", "spaces", "swipe", "bar", "hud", "border", "slide", "overview", "hooks", "group",
        "groupbar", "scroll", "tracker", "profiles", "switcher", "observer", "fit", "standin" }
    for _, name in ipairs(modules) do package.loaded["hyprspoon." .. name] = { stop = note(name) } end
    local S = { running = {}, defaults = {}, cfg = {} }
    package.loaded["hyprspoon.state"] = S
    return dofile("init.lua"), S, calls, order
end

-- stop(): the borders, the save and the flags still get their turn.
do
    local M, S, calls = loadInit({ mouse = true, layout = true, spaces = true })
    S.applyingLayout, S.instantLayout = true, true
    M.stop()
    for _, name in ipairs({ "discover", "mouse", "layout", "spaces", "standin", "border", "hooks", "tree" }) do
        assert(calls[name] == 1, name .. " wasn't stopped")
    end
    assert(S.applyingLayout == false and S.instantLayout == nil)
    assert(require("hyprspoon.errors").report().total == 3)
end

-- Repairs: only what's still wrong a moment later, not mid-drag, and not
-- forever.
do
    clear()
    local clock, timers, repaired = 1000, {}, 0
    local buttons = {}
    hs = {
        timer = {
            secondsSinceEpoch = function() return clock end,
            doAfter = function(_, fn)
                local t = { fn = fn, stop = function(self) self.stopped = true end }
                timers[#timers + 1] = t
                return t
            end,
        },
        mouse = { getButtons = function() return buttons end },
    }
    local S = { running = { windowFilter = {} }, cfg = {}, settleUntil = 0 }
    local bad = {}
    package.loaded["hyprspoon.state"] = S
    package.loaded["hyprspoon.util"] = { forgetManagedWindows = noop }
    package.loaded["hyprspoon.layout"] = { scheduleRetile = function() repaired = repaired + 1 end }
    package.loaded["hyprspoon.tracker"] = {}
    package.loaded["hyprspoon.mouse"] = { stop = function() S.dragState = nil end }
    package.loaded["hyprspoon.spaces"] = {
        diagnostics = function()
            return { strandedParked = {}, misplaced = bad, parkedCount = 0, workspaceCount = 1 }
        end,
        reconcile = noop, bringIntoView = noop,
    }
    local Health = require("hyprspoon.health")
    assert(Health.report().healthy and not Health.check() and #timers == 0, "nothing wrong, nothing done")

    bad = { 7 }
    assert(not Health.check() and #timers == 1, "looks again before it acts")
    bad = {}
    timers[1].fn()
    assert(repaired == 0, "gone by itself")

    bad = { 7 }
    for _ = 1, 6 do
        Health.check()
        Health.check()
        clock = clock + 20
    end
    assert(repaired == 3, "a window that won't stay put is left alone, got " .. repaired)
    clock = clock + 601
    Health.check()
    Health.check()
    assert(repaired == 4, "until later")

    bad = { 8 }
    S.dragState, buttons = { button = "left" }, { left = true }
    Health.check()
    Health.check()
    assert(repaired == 4 and S.dragState, "never during a drag")
    bad, buttons = {}, {}
    Health.check()
    Health.check()
    assert(repaired == 5 and S.dragState == nil, "a drag whose release was missed is ended")

    S.applyingLayout, S.instantLayout = true, true
    Health.check()
    Health.check()
    assert(S.applyingLayout == false and S.instantLayout == nil, "flags an error left set are cleared")
end

-- Going to a hidden window from the switcher: its workspace shows, with it
-- focused.
do
    clear()
    local S = { cfg = {} }
    local went
    local win = { id = function() return 5 end }
    package.loaded["hyprspoon.state"] = S
    package.loaded["hyprspoon.util"] = { winByID = { [5] = win }, windowFor = function() return win end }
    package.loaded["hyprspoon.focus"], package.loaded["hyprspoon.layout"] = {}, {}
    package.loaded["hyprspoon.spaces"] = {
        isHidden = function() return true end,
        gotoWorkspace = function(n) went = n end,
    }
    hs = { eventtap = { checkKeyboardModifiers = function() return {} end } }
    local Switcher = require("hyprspoon.switcher")
    Switcher._activate({ wid = 5, workspace = 3 })
    assert(went == 3 and S.spaceFocusWin == win)
end

-- Native modules: a link of its own for each build, older ones removed.
do
    local source = assert(io.open("hyprspoon/util.lua")):read("a")
    local body = assert(source:match("(local function buildPath%(path, name%).-\nend\n)"))
    local files = { ["/s/native/hover.so"] = { ino = 11, modification = 5.5 } }
    local removed = {}
    local env = setmetatable({ hs = { fs = {
        attributes = function(p) return files[p] end,
        mkdir = noop,
        link = function(from, to) files[to] = files[from] return true end,
        dir = function(dir)
            local names = {}
            for p in pairs(files) do
                if p:sub(1, #dir) == dir then names[#names + 1] = p:sub(#dir + 1) end
            end
            local i = 0
            return function() i = i + 1 return names[i] end
        end,
    } }, os = { remove = function(p) removed[p] = true files[p] = nil end } }, { __index = _G })
    local buildPath = load(body .. "return buildPath", "buildPath", "t", env)()
    local first = buildPath("/s/native/hover.so", "hover")
    assert(first == "/s/native/.loaded/hover-11-5.so", first)
    assert(buildPath("/s/native/hover.so", "hover") == first, "the same build, the same link")
    files["/s/native/.loaded/slide-9-1.so"] = {}
    files["/s/native/hover.so"] = { ino = 12, modification = 9 }
    local second = buildPath("/s/native/hover.so", "hover")
    assert(second == "/s/native/.loaded/hover-12-9.so" and removed[first], "a rebuild gets its own")
    assert(files["/s/native/.loaded/slide-9-1.so"], "other modules' stay")
    env.hs.fs.link = function() return nil, "read-only" end
    files["/s/native/hover.so"] = { ino = 13, modification = 9 }
    assert(buildPath("/s/native/hover.so", "hover") == "/s/native/hover.so", "read-only: the file itself")
end

realPrint("Stability tests passed")
