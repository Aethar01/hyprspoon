-- hyprspoon/tracker.lua: Self-healing fallback window tracker.
--
-- When hs.window.filter falsely destroys a running app (e.g. a transient
-- NSRunningApplication lookup failure inside getWindows()), the filter stops
-- observing that app until it relaunches. This module seamlessly adopts any
-- orphaned PID with a direct hs.uielement.watcher + hs.application.watcher so
-- focus, creation, minimization, hide/unhide, title changes, and closure keep
-- working without requiring hs.reload(). Healthy apps pay zero overhead.

local M = {}
package.loaded["hyprspoon.tracker"] = M

local S = require("hyprspoon.state")
local Util = require("hyprspoon.util")

local adopted = {} -- pid -> { pid =, appName =, watcher =, since =, windows = { [id] = win } }
local appWatcher = nil
local handlers = nil

local function stopEntry(entry)
    if entry and entry.watcher then
        pcall(function() entry.watcher:stop() end)
        entry.watcher = nil
    end
end

local function emit(name, win, appName, event)
    local fn = handlers and handlers[name]
    if fn then pcall(fn, win, appName, event) end
end

local function isIgnoredApp(name)
    for _, n in ipairs((S.cfg and S.cfg.ignoreApps) or {}) do
        if n == name then return true end
    end
    return false
end

local function adoptAppWindows(entry, app)
    local ok, list = pcall(function() return app:allWindows() end)
    if not ok or type(list) ~= "table" then return end
    for _, w in ipairs(list) do
        local id = w and w:id()
        if id and not Util.isPictureInPicture(w)
           and (not w.isVisible or w:isVisible())
           and not (w.isMinimized and w:isMinimized())
           and Util.windowKind(w) ~= "ignored" then
            entry.windows[id] = w
            Util.retainWindow(w)
        end
    end
end

local function attachWatcher(entry, app)
    if entry.watcher or not (app and app.newWatcher and hs and hs.uielement and hs.uielement.watcher) then
        return
    end
    local W = hs.uielement.watcher
    local ok, watcher = pcall(function()
        return app:newWatcher(function(el, event)
            if not adopted[entry.pid] then return end
            local win = el and el.id and el or nil
            if event == W.focusedWindowChanged then
                if win and win:id() then
                    entry.windows[win:id()] = win
                    Util.retainWindow(win)
                    emit("focused", win, entry.appName, event)
                end
            elseif event == W.windowCreated then
                if win and win:id() and not Util.isPictureInPicture(win) then
                    entry.windows[win:id()] = win
                    Util.retainWindow(win)
                    emit("created", win, entry.appName, event)
                end
            elseif event == W.windowMinimized then
                if win and win:id() then
                    entry.windows[win:id()] = nil
                    Util.unretainWindow(win:id())
                    emit("minimized", win, entry.appName, event)
                end
            elseif event == W.windowUnminimized then
                if win and win:id() then
                    entry.windows[win:id()] = win
                    Util.retainWindow(win)
                    emit("unminimized", win, entry.appName, event)
                end
            elseif event == W.titleChanged then
                if win and win:id() then
                    emit("titleChanged", win, entry.appName, event)
                end
            elseif event == W.elementDestroyed then
                local id = win and win:id()
                if id and entry.windows[id] then
                    local ok, sr = pcall(function() return win.subrole and win:subrole() end)
                    local axGone = not ok or not sr or sr == ""
                    if axGone or not Util.isWindowAlive(id) then
                        entry.windows[id] = nil
                        Util.unretainWindow(id)
                        emit("destroyed", win, entry.appName, event)
                    end
                else
                    -- elementDestroyed often arrives on an already-invalid element;
                    -- reconcile this PID's tracked windows against WindowServer.
                    M.reconcile(entry.pid)
                end
            end
        end)
    end)
    if not ok or not watcher then return end
    local events = {}
    for _, ev in ipairs({
        W.focusedWindowChanged,
        W.windowCreated,
        W.windowMinimized,
        W.windowUnminimized,
        W.titleChanged,
        W.elementDestroyed,
    }) do
        if ev then events[#events + 1] = ev end
    end
    if #events > 0 then
        local started = pcall(function() watcher:start(events) end)
        if started then entry.watcher = watcher end
    end
end

-- Releases a PID once hs.window.filter resumes reporting it or the app exits.
function M.release(pid)
    local entry = pid and adopted[pid]
    if not entry then return end
    stopEntry(entry)
    adopted[pid] = nil
end

-- Adopts a live window's app after hs.window.filter falsely emitted
-- windowDestroyed while WindowServer still reports the window alive.
function M.adopt(win)
    if not win then return false end
    local id = win:id()
    local pid = (id and Util.pidByID and Util.pidByID[id]) or (win.pid and win:pid())
    if not id or not pid then return false end
    local app = hs and hs.application and hs.application.applicationForPID
        and hs.application.applicationForPID(pid)
    local appName = app and app:name() or ""
    if appName ~= "" and isIgnoredApp(appName) then return false end

    local entry = adopted[pid]
    if not entry then
        entry = {
            pid = pid,
            appName = appName,
            watcher = nil,
            since = hs and hs.timer and hs.timer.secondsSinceEpoch and hs.timer.secondsSinceEpoch() or 0,
            windows = {},
        }
        adopted[pid] = entry
    elseif entry.appName == "" and appName ~= "" then
        entry.appName = appName
    end

    entry.windows[id] = win
    Util.retainWindow(win)
    if app then
        adoptAppWindows(entry, app)
        attachWatcher(entry, app)
    end
    return true
end

-- Called when hs.window.filter reports an arriving window again: if the filter
-- is healthy for this PID, drop the fallback watcher.
function M.seenInFilter(win)
    local id = win and win:id()
    local pid = (id and Util.pidByID and Util.pidByID[id]) or (win and win.pid and win:pid())
    if pid and adopted[pid] then
        M.release(pid)
    end
end

-- Verifies adopted apps and windows against WindowServer. Drops any windows
-- that closed cleanly and releases exited apps.
function M.reconcile(onlyPid)
    if next(adopted) == nil then return 0 end
    local live = nil
    local frames = Util.native and Util.native("frames")
    if frames and frames.liveIDs then live = frames.liveIDs() end
    local function alive(id)
        if live then return live[id] == true end
        return Util.isWindowAlive and Util.isWindowAlive(id) or false
    end

    local closed = 0
    local pids = {}
    if onlyPid then
        if adopted[onlyPid] then pids[1] = onlyPid end
    else
        for pid in pairs(adopted) do pids[#pids + 1] = pid end
    end
    for _, pid in ipairs(pids) do
        local entry = adopted[pid]
        if entry then
            local app = hs and hs.application and hs.application.applicationForPID
                and hs.application.applicationForPID(pid)
            if app and not entry.watcher then attachWatcher(entry, app) end
            for id, win in pairs(entry.windows) do
                if not alive(id) then
                    entry.windows[id] = nil
                    Util.unretainWindow(id)
                    emit("destroyed", win, entry.appName, "windowDestroyed")
                    closed = closed + 1
                end
            end
            if not app and next(entry.windows) == nil then
                M.release(pid)
            end
        end
    end
    return closed
end

function M.status()
    local list = {}
    for pid, entry in pairs(adopted) do
        local count = 0
        for _ in pairs(entry.windows) do count = count + 1 end
        list[#list + 1] = {
            pid = pid,
            app = entry.appName,
            windows = count,
            watching = entry.watcher ~= nil,
            since = entry.since,
        }
    end
    table.sort(list, function(a, b) return a.pid < b.pid end)
    return list
end

function M.start(cb)
    M.stop()
    handlers = cb or {}
    if hs and hs.application and hs.application.watcher then
        local AW = hs.application.watcher
        appWatcher = AW.new(function(appName, event, app)
            local pid = app and app:pid()
            local entry = pid and adopted[pid]
            if not entry then return end
            if event == AW.terminated then
                for id, win in pairs(entry.windows) do
                    entry.windows[id] = nil
                    Util.unretainWindow(id)
                    emit("destroyed", win, appName or entry.appName, "windowDestroyed")
                end
                M.release(pid)
            elseif event == AW.hidden then
                for id, win in pairs(entry.windows) do
                    Util.unretainWindow(id)
                    emit("hidden", win, appName or entry.appName, "windowHidden")
                end
            elseif event == AW.unhidden then
                adoptAppWindows(entry, app)
                for _, win in pairs(entry.windows) do
                    emit("visible", win, appName or entry.appName, "windowVisible")
                end
            elseif event == AW.activated then
                if not entry.watcher then attachWatcher(entry, app) end
                local ok, focused = pcall(function() return app:focusedWindow() end)
                if ok and focused and focused:id() then
                    entry.windows[focused:id()] = focused
                    Util.retainWindow(focused)
                    emit("focused", focused, appName or entry.appName, "windowFocused")
                end
            end
        end):start()
    end
end

function M.stop()
    if appWatcher then
        pcall(function() appWatcher:stop() end)
        appWatcher = nil
    end
    for _, entry in pairs(adopted) do stopEntry(entry) end
    adopted = {}
    handlers = nil
end

return M
