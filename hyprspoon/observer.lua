-- hyprspoon/observer.lua: Drop-in hs.window.filter adapter backed by the native
-- C/Objective-C observer (hyprspoon.native.observer).
--
-- Eliminates hs.window.filter's main-thread AX stalls and transient
-- NSRunningApplication window-drop bugs while keeping 100% API compatibility
-- with every hyprspoon module (subscribe, unsubscribeAll, getWindows,
-- isWindowAllowed).

local M = {}
package.loaded["hyprspoon.observer"] = M

local Util = require("hyprspoon.util")

local EVENT_MAP = {
    allowed = "windowAllowed",
    created = "windowCreated",
    destroyed = "windowDestroyed",
    focused = "windowFocused",
    unfocused = "windowUnfocused",
    minimized = "windowMinimized",
    unminimized = "windowUnminimized",
    hidden = "windowHidden",
    visible = "windowVisible",
    fullscreened = "windowFullscreened",
    unfullscreened = "windowUnfullscreened",
    inCurrentSpace = "windowInCurrentSpace",
    notInCurrentSpace = "windowNotInCurrentSpace",
    titleChanged = "windowTitleChanged",
    moved = "windowMoved",
}

local CHANGE_EVENTS = {
    allowed = true,
    created = true,
    destroyed = true,
    minimized = true,
    unminimized = true,
    hidden = true,
    visible = true,
    fullscreened = true,
    unfullscreened = true,
    inCurrentSpace = true,
    notInCurrentSpace = true,
}

local function makeDeadStub(wid, pid, appName)
    return {
        id = function() return wid end,
        pid = function() return pid end,
        application = function()
            return {
                name = function() return appName or "" end,
                pid = function() return pid end,
            }
        end,
        title = function() return "" end,
        subrole = function() return "" end,
        isFullScreen = function() return false end,
    }
end

-- Creates a new native-backed filter object, or returns nil if observer.so is
-- unavailable so init.lua falls back seamlessly to hs.window.filter.
function M.new(ignoreApps, nativeOverride)
    local native = nativeOverride or (Util.native and Util.native("observer"))
    if not native or type(native.start) ~= "function" then
        return nil
    end

    local ignored = {}
    for _, name in ipairs(ignoreApps or {}) do
        ignored[name] = true
    end

    local listeners = {} -- eventName -> { fn, ... }
    local winCache = {}  -- wid -> hs.window
    local lastFocused = nil
    local lastFocusedID = nil
    local started = false

    local function dispatch(eventName, win, appName)
        local list = listeners[eventName]
        if not list then return end
        for i = 1, #list do
            list[i](win, appName, eventName)
        end
    end

    local function resolveWindow(wid, pid, appName, allowStub)
        if not wid or wid == 0 then return nil end
        local cached = winCache[wid]
        if cached then
            local ok, cid = pcall(cached.id, cached)
            if ok and cid == wid then return cached end
            winCache[wid] = nil
        end
        if Util.winByID and Util.winByID[wid] then
            local w = Util.winByID[wid]
            local ok, cid = pcall(w.id, w)
            if ok and cid == wid then
                winCache[wid] = w
                return w
            end
        end
        -- Fast O(app windows) lookup (~0.4ms) instead of hs.window.get(wid) (~31ms full-system scan).
        if pid and pid > 0 and hs and hs.application and hs.application.applicationForPID then
            local okApp, app = pcall(hs.application.applicationForPID, pid)
            if okApp and app and app.allWindows then
                local okWins, wins = pcall(app.allWindows, app)
                if okWins and wins then
                    for i = 1, #wins do
                        local w = wins[i]
                        local okId, cid = pcall(w.id, w)
                        if okId and cid == wid then
                            winCache[wid] = w
                            if Util.winByID then Util.winByID[wid] = w end
                            if Util.pidByID then Util.pidByID[wid] = pid end
                            return w
                        end
                    end
                end
            end
        end
        if hs and hs.window and hs.window.get then
            local ok, w = pcall(hs.window.get, wid)
            if ok and w and w:id() == wid then
                winCache[wid] = w
                if Util.winByID then Util.winByID[wid] = w end
                if pid and pid > 0 and Util.pidByID then Util.pidByID[wid] = pid end
                return w
            end
        end
        if allowStub then
            return makeDeadStub(wid, pid, appName)
        end
        return nil
    end

    local function onNativeEvent(kind, wid, pid, appName)
        if appName and ignored[appName] then return end
        local eventName = EVENT_MAP[kind]
        if not eventName then return end

        if kind == "destroyed" then
            local w = winCache[wid] or (Util.winByID and Util.winByID[wid]) or makeDeadStub(wid, pid, appName)
            winCache[wid] = nil
            if lastFocusedID == wid then lastFocused, lastFocusedID = nil, nil end
            dispatch(eventName, w, appName)
            dispatch("windowsChanged", w, appName)
            return
        end

        if kind == "unfocused" then
            local w = winCache[wid] or (Util.winByID and Util.winByID[wid]) or lastFocused
            if lastFocusedID == wid then lastFocused, lastFocusedID = nil, nil end
            if w then dispatch("windowUnfocused", w, appName) end
            return
        end

        local win = resolveWindow(wid, pid, appName, false)
        if not win then return end

        if kind == "focused" then
            if lastFocused and lastFocusedID and lastFocusedID ~= wid then
                dispatch("windowUnfocused", lastFocused, appName)
            end
            lastFocused = win
            lastFocusedID = wid
        end

        dispatch(eventName, win, appName)
        if CHANGE_EVENTS[kind] then
            dispatch("windowsChanged", win, appName)
        end
    end

    local filter = {}

    function filter:subscribe(events, fn)
        if type(fn) ~= "function" then return self end
        if type(events) == "string" then
            listeners[events] = listeners[events] or {}
            listeners[events][#listeners[events] + 1] = fn
        elseif type(events) == "table" then
            for _, ev in ipairs(events) do
                if type(ev) == "string" then
                    listeners[ev] = listeners[ev] or {}
                    listeners[ev][#listeners[ev] + 1] = fn
                end
            end
        end
        return self
    end

    function filter:unsubscribeAll()
        listeners = {}
        winCache = {}
        lastFocused = nil
        lastFocusedID = nil
        if started then
            started = false
            pcall(native.stop)
        end
    end

    function filter:getWindows()
        local ids = native.list and native.list() or {}
        local out = {}
        local seen = {}
        for i = 1, #ids do
            local wid = ids[i]
            if wid and not seen[wid] then
                seen[wid] = true
                local w = winCache[wid]
                if not w then
                    w = resolveWindow(wid, 0, "", false)
                    if w then
                        local app = w.application and w:application()
                        local name = app and app.name and app:name() or ""
                        if ignored[name] or (Util.isPictureInPicture and Util.isPictureInPicture(w)) then
                            winCache[wid] = nil
                            w = nil
                        end
                    end
                end
                if w then out[#out + 1] = w end
            end
        end
        return out
    end

    function filter:isWindowAllowed(win)
        if not win then return false end
        local id = win:id()
        if not id then return false end
        local app = win.application and win:application()
        local name = app and app.name and app:name() or ""
        if ignored[name] then return false end
        if Util.isPictureInPicture and Util.isPictureInPicture(win) then return false end
        if Util.windowKind and Util.windowKind(win) == "ignored" then return false end
        return true
    end

    function filter:rescan(pid)
        if native.rescan then native.rescan(pid) end
    end

    local ok = native.start(onNativeEvent, ignoreApps or {})
    if not ok then return nil end
    started = true
    return filter
end

return M
