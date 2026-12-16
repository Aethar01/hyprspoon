-- tests/observer_test.lua: Unit tests for the native observer Lua adapter.

package.path = "./?.lua;" .. package.path

local function noop() end
local mockWindows = {
    [101] = {
        id = function() return 101 end,
        pid = function() return 10 end,
        application = function() return { name = function() return "Ghostty" end } end,
        title = function() return "~/Projects" end,
        subrole = function() return "AXStandardWindow" end,
    },
    [102] = {
        id = function() return 102 end,
        pid = function() return 20 end,
        application = function() return { name = function() return "IgnoredApp" end } end,
        title = function() return "Overlay" end,
        subrole = function() return "AXStandardWindow" end,
    },
}

hs = {
    settings = { get = function() return nil end, set = noop },
    window = { get = function(id) return mockWindows[id] end },
}
package.loaded["hyprspoon.util"] = {
    winByID = {},
    isPictureInPicture = function() return false end,
    windowKind = function() return "standard" end,
}

local Observer = require("hyprspoon.observer")

local function assertEq(actual, expected, msg)
    if actual ~= expected then
        error((msg or "assertion failed") .. ": expected " .. tostring(expected) .. ", got " .. tostring(actual))
    end
end

local nativeCallback = nil
local stopped = false
local mockNative = {
    start = function(cb)
        nativeCallback = cb
        return true
    end,
    stop = function() stopped = true end,
    list = function() return { 101, 102 } end,
    rescan = noop,
}

local filter = Observer.new({ "IgnoredApp" }, mockNative)
assert(filter ~= nil, "Observer.new should return filter")

local events = {}
filter:subscribe({ "windowCreated", "windowDestroyed", "windowFocused", "windowUnfocused", "windowsChanged" }, function(win, app, ev)
    events[#events + 1] = { id = win and win:id(), app = app, ev = ev }
end)

-- getWindows excludes IgnoredApp.
local wins = filter:getWindows()
assertEq(#wins, 1, "ignored app filtered from getWindows")
assertEq(wins[1]:id(), 101, "Ghostty returned")
assertEq(filter:isWindowAllowed(mockWindows[101]), true, "Ghostty allowed")
assertEq(filter:isWindowAllowed(mockWindows[102]), false, "IgnoredApp rejected")

-- Created event dispatches windowCreated + windowsChanged.
nativeCallback("created", 101, 10, "Ghostty")
assertEq(#events, 2, "created fires windowCreated + windowsChanged")
assertEq(events[1].ev, "windowCreated", "first event is windowCreated")
assertEq(events[2].ev, "windowsChanged", "second event is windowsChanged")

-- Ignored app events are dropped silently.
nativeCallback("created", 102, 20, "IgnoredApp")
assertEq(#events, 2, "ignored app events dropped")

-- Focus + destroy dispatch cleanly.
nativeCallback("focused", 101, 10, "Ghostty")
assertEq(events[3].ev, "windowFocused", "focused emitted")

nativeCallback("destroyed", 101, 10, "Ghostty")
assertEq(events[4].ev, "windowDestroyed", "destroyed emitted")
assertEq(events[4].id, 101, "destroyed retains wid")

filter:unsubscribeAll()
assertEq(stopped, true, "unsubscribeAll stops native observer")

print("Observer adapter tests passed")
