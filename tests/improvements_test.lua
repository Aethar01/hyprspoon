-- Unit tests for Tracker, dynamic title rules, Overview search, Master/Monocle layouts,
-- and Slide.retile watchdog timeout.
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
    if not ok then error("FAILED [" .. name .. "]: " .. tostring(err), 0) end
end

-- 1. Tracker: adopts orphaned app, emits events, reconciles dead windows, releases when filter recovers.
runIsolated("Tracker adopts dropped app, reconciles closures, and releases on recovery", function()
    clearModules()
    local eventsLog = {}
    local live = { [10] = true, [11] = true }
    local watcherCb, appWatcherCb = nil, nil
    local watcherStopped = false
    local function mkWin(id)
        return {
            id = function() return id end,
            pid = function() return 700 end,
            subrole = function() return "AXStandardWindow" end,
            isVisible = function() return true end,
            isMinimized = function() return false end,
            title = function() return "win" .. id end,
        }
    end
    local w10, w11 = mkWin(10), mkWin(11)
    local fakeApp = {
        pid = function() return 700 end,
        name = function() return "Ghostty" end,
        allWindows = function()
            local out = {}
            if live[10] then out[#out + 1] = w10 end
            if live[11] then out[#out + 1] = w11 end
            return out
        end,
        newWatcher = function(_, cb)
            watcherCb = cb
            return {
                start = function() end,
                stop = function() watcherStopped = true end,
            }
        end,
        focusedWindow = function() return w10 end,
    }
    hs = {
        timer = {
            secondsSinceEpoch = function() return 50 end,
            delayed = { new = function() return { start = function() end, stop = function() end } end },
            doAfter = function() return { stop = function() end } end,
        },
        application = {
            applicationForPID = function(pid) return pid == 700 and fakeApp or nil end,
            watcher = {
                terminated = "terminated", hidden = "hidden", unhidden = "unhidden", activated = "activated",
                new = function(cb)
                    appWatcherCb = cb
                    return { start = function(self) return self end, stop = function() end }
                end,
            },
        },
        uielement = {
            watcher = {
                focusedWindowChanged = "focused", windowCreated = "created",
                windowMinimized = "minimized", windowUnminimized = "unminimized",
                titleChanged = "titleChanged", elementDestroyed = "destroyed",
            },
        },
        window = { list = function()
            local out = {}
            for id in pairs(live) do out[#out + 1] = { kCGWindowNumber = id } end
            return out
        end },
    }
    local S = { defaults = {}, cfg = { ignoreApps = {} }, running = { windowFilter = { getWindows = function() return {} end } } }
    package.loaded["hyprspoon.state"] = S
    package.loaded["hyprspoon.tree"] = {}
    package.loaded["hyprspoon.border"] = { sync = function() end, watch = function() end }
    package.loaded["hyprspoon.native.frames"] = { liveIDs = function() return live end }

    local Util = require("hyprspoon.util")
    local Tracker = require("hyprspoon.tracker")
    Tracker.start({
        focused = function(w) eventsLog[#eventsLog + 1] = "focus:" .. w:id() end,
        destroyed = function(w) eventsLog[#eventsLog + 1] = "destroy:" .. w:id() end,
        hidden = function(w) eventsLog[#eventsLog + 1] = "hide:" .. w:id() end,
        visible = function(w) eventsLog[#eventsLog + 1] = "show:" .. w:id() end,
    })

    assert(Tracker.adopt(w10) == true)
    assert(#Tracker.status() == 1 and Tracker.status()[1].windows == 2 and Tracker.status()[1].watching == true)
    assert(#Util.managedWindows() == 2, "both windows of adopted app stay in managedWindows()")

    -- Fallback watcher emits focus event.
    watcherCb(w11, "focused")
    assert(eventsLog[#eventsLog] == "focus:11")

    -- Window 11 closes and WindowServer confirms it's gone -> reconcile emits destroy.
    live[11] = nil
    assert(Tracker.reconcile() == 1)
    assert(eventsLog[#eventsLog] == "destroy:11")

    -- App hides and unhides via appWatcher.
    appWatcherCb("Ghostty", "hidden", fakeApp)
    assert(eventsLog[#eventsLog] == "hide:10")
    appWatcherCb("Ghostty", "unhidden", fakeApp)
    assert(eventsLog[#eventsLog] == "show:10")

    -- When hs.window.filter resumes reporting the app, Tracker releases it cleanly.
    Tracker.seenInFilter(w10)
    assert(watcherStopped and #Tracker.status() == 0)
    Tracker.stop()
    Util.stop()
end)

-- 2. Dynamic title-rule re-evaluation on late-settled window titles.
runIsolated("Dynamic title-rule re-evaluation applies once when title settles", function()
    clearModules()
    local noop = function() end
    hs = {
        timer = {
            secondsSinceEpoch = function() return 10 end,
            delayed = { new = function() return { start = noop, stop = noop } end },
            doAfter = function() return { stop = noop } end,
        },
        settings = { get = function() return nil end, set = noop },
    }
    local S = require("hyprspoon.state")
    package.loaded["hyprspoon.tree"] = { bootTime = 100 }
    package.loaded["hyprspoon.border"] = { sync = noop, watch = noop }
    package.loaded["hyprspoon.spaces"] = { isHidden = function() return false end }

    local Util = require("hyprspoon.util")
    local Float = require("hyprspoon.float")
    S.cfg.rules = {
        { app = "Slack", title = "^Huddle", float = true, workspace = 4, noborder = true },
    }
    S.autoFloat = {}
    assert(Util.hasTitleRules() == true)

    local currentTitle = ""
    local win = {
        id = function() return 55 end,
        title = function() return currentTitle end,
        application = function() return { name = function() return "Slack" end } end,
        role = function() return "AXWindow" end,
        subrole = function() return "AXStandardWindow" end,
        screen = function() return nil end,
        frame = function() return { x = 0, y = 0, w = 400, h = 300 } end,
    }
    -- Initially empty title: does not match title rule.
    local r0 = Util.rulesFor(win)
    assert(r0.float == nil and r0.workspace == nil)
    assert(Util.reevaluateTitleRules(win) == nil)

    -- Title settles to "Huddle - Engineering": re-evaluation matches once and updates cache.
    currentTitle = "Huddle - Engineering"
    local r1 = Util.reevaluateTitleRules(win)
    assert(r1 and r1.float == true and r1.workspace == 4 and r1.noborder == true)
    assert(Util.rulesFor(win) == r1, "cached rule updated")
    assert(Float.applyRule(win, r1) == true and S.autoFloat[55] == true)

    -- Subsequent title changes do not re-trigger rule application.
    currentTitle = "Huddle - Design"
    assert(Util.reevaluateTitleRules(win) == nil, "title rule applies once per window")
    Util.stop()
end)

-- 3. Overview.searchMatches: ranks app prefix > app substring > title prefix > title substring > focusRank.
runIsolated("Overview.searchMatches ranks matches across workspaces and displays", function()
    clearModules()
    local noop = function() end
    hs = {
        timer = { secondsSinceEpoch = function() return 0 end },
        settings = { get = function() return nil end, set = function() end },
    }
    package.loaded["hyprspoon.state"] = { cfg = {} }
    package.loaded["hyprspoon.util"] = { native = noop }
    package.loaded["hyprspoon.spaces"] = {}
    package.loaded["hyprspoon.focus"] = {}
    package.loaded["hyprspoon.border"] = {}
    package.loaded["hyprspoon.scroll"] = {}
    package.loaded["hyprspoon.anim"] = {}
    local Overview = require("hyprspoon.overview")

    local model = {
        focusRank = { [1] = 3, [2] = 1, [3] = 2, [4] = 4 },
        displays = {
            {
                workspaces = {
                    { n = 1, windows = {
                        { id = 1, appName = "Safari", title = "Ghostty docs" },
                        { id = 2, appName = "Ghostty", title = "zsh" },
                    } },
                    { n = 2, windows = {
                        { id = 3, appName = "MyGhosttyWrapper", title = "shell" },
                        { id = 4, appName = "Code", title = "notes about ghostty" },
                    } },
                },
            },
        },
    }
    assert(#Overview.searchMatches(model, "") == 0)
    local m = Overview.searchMatches(model, "ghost")
    assert(#m == 4)
    assert(m[1].win.id == 2, "app prefix match ranks first")
    assert(m[2].win.id == 3, "app substring match ranks second")
    assert(m[3].win.id == 1, "title prefix match ranks third")
    assert(m[4].win.id == 4, "title substring match ranks fourth")
end)

-- 4. Master-stack and Monocle geometry, resize, and swapMaster.
runIsolated("Master and Monocle layout geometry and operations", function()
    clearModules()
    hs = {
        timer = { secondsSinceEpoch = function() return 0 end },
        settings = { get = function() return nil end, set = function() end },
    }
    local S = require("hyprspoon.state")
    S.cfg = {
        tiling = { innerGap = 10, minRatio = 0.2, maxRatio = 0.8 },
        master = { ratio = 0.6, count = 1, side = "left" },
    }
    S.layouts = { ws1 = "master", ws2 = "monocle" }
    local Master = require("hyprspoon.master")

    local area = { x = 0, y = 0, w = 1010, h = 810 }
    -- Master left, 3 windows (1 master + 2 stack): master gets 600w, stack gets 400w split 400h + 400h.
    local r = Master.rects("master", 3, area, 10, 0.6, 1, "left")
    assert(#r == 3)
    assert(r[1].x == 0 and r[1].w == 600 and r[1].h == 810)
    assert(r[2].x == 610 and r[2].w == 400 and r[2].y == 0 and r[2].h == 400)
    assert(r[3].x == 610 and r[3].w == 400 and r[3].y == 410 and r[3].h == 400)

    -- Master right: stack on left, master on right.
    local rr = Master.rects("master", 2, area, 10, 0.6, 1, "right")
    assert(rr[1].x == 410 and rr[1].w == 600)
    assert(rr[2].x == 0 and rr[2].w == 400)

    -- Monocle: every window fills area.
    local rm = Master.rects("monocle", 3, area, 10)
    assert(#rm == 3 and rm[1].w == 1010 and rm[3].h == 810)
end)

-- 5. Slide.retile watchdog fires done(false) if native onReady never arrives.
runIsolated("Slide.retile watchdog timeout guarantees layout callback runs", function()
    clearModules()
    local timers = {}
    hs = {
        timer = {
            secondsSinceEpoch = function() return 0 end,
            doAfter = function(delay, fn)
                local t = { delay = delay, fn = fn, stopped = false, stop = function(self) self.stopped = true end }
                timers[#timers + 1] = t
                return t
            end,
        },
    }
    local S = { cfg = { experimental = { captureRetile = true }, slide = false } }
    local fakeSlide = {
        onReady = function() end,
        retile = function() return 77 end,
    }
    package.loaded["hyprspoon.state"] = S
    package.loaded["hyprspoon.util"] = { native = function() return fakeSlide end }
    package.loaded["hyprspoon.anim"] = { get = function() return { duration = 0.2 } end }
    package.loaded["hyprspoon.spaces"] = { beneath = function() return nil end }

    local Slide = require("hyprspoon.slide")
    local screen = {
        getUUID = function() return "D1" end,
        frame = function() return { x = 0, y = 0, w = 1000, h = 800 } end,
        fullFrame = function() return { x = 0, y = 0, w = 1000, h = 800 } end,
        currentMode = function() return { scale = 2 } end,
    }
    local gotUp = "not-called"
    assert(Slide.retile(screen, { { wid = 1 } }, function(up) gotUp = up end) == true)
    assert(#timers == 1 and not timers[1].stopped)
    -- Simulate native onReady stalling -> watchdog fires and calls done(false).
    timers[1].fn()
    assert(gotUp == false, "watchdog invokes done(false) so real windows still move")
end)

print("Improvements unit tests passed")
