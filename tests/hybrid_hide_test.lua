-- tests/hybrid_hide_test.lua: Unit tests for hybrid app-hiding vs corner-parking.

package.path = "./?.lua;" .. package.path

local function noop() end
hs = {
    settings = { get = function() return nil end, set = noop },
    timer = { secondsSinceEpoch = function() return 100 end, doAfter = function() return { stop = noop } end },
    screen = { allScreens = function() return {} end, primaryScreen = function() return nil end },
    window = { allWindows = function() return {} end, list = function() return {} end },
    execute = function() return "sec = 1000" end,
    processInfo = { processID = 1 },
    shutdownCallback = nil,
}

-- Minimal stubs for spaces.lua dependencies.
package.loaded["hyprspoon.util"] = {
    managedWindows = function() return {} end,
    focusHistory = {},
    pidByID = {},
    winByID = {},
    dlog = noop,
    native = function() return nil end,
    forgetManagedWindows = noop,
}
package.loaded["hyprspoon.tree"] = { bootTime = 1000, setOf = function() return nil end, membersOf = function() return {} end, rectFor = function() return nil end }
package.loaded["hyprspoon.focus"] = { invalidateWindowCache = noop, noteFocus = noop }
package.loaded["hyprspoon.discover"] = { cancelLayoutCheck = noop, forget = noop }
package.loaded["hyprspoon.layout"] = { BSP_SETTLE = 0.25, scheduleRetile = noop }
package.loaded["hyprspoon.bar"] = { update = noop }
package.loaded["hyprspoon.hud"] = { update = noop, show = noop }
package.loaded["hyprspoon.border"] = { forget = noop, sync = noop }
package.loaded["hyprspoon.restore"] = { savedActive = function() return {} end, match = function() return nil end, forget = noop }
package.loaded["hyprspoon.slide"] = { forgetWindow = noop }
package.loaded["hyprspoon.hooks"] = { fire = noop }

local Spaces = require("hyprspoon.spaces")

local function assertEq(actual, expected, msg)
    if actual ~= expected then
        error((msg or "assertion failed") .. ": expected " .. tostring(expected) .. ", got " .. tostring(actual))
    end
end

local records = {
    -- PID 10: single window on hidden ws 2 -> should be app-hidden
    { id = 101, pid = 10, workspace = 2, hidden = true, pinned = false, groupHidden = false, forcePark = false },
    -- PID 20: split across visible ws 1 and hidden ws 2 -> hidden window must corner-park
    { id = 201, pid = 20, workspace = 1, hidden = false, pinned = false, groupHidden = false, forcePark = false },
    { id = 202, pid = 20, workspace = 2, hidden = true, pinned = false, groupHidden = false, forcePark = false },
    -- PID 30: all on hidden ws 2, but forcePark = true -> must corner-park
    { id = 301, pid = 30, workspace = 2, hidden = true, pinned = false, groupHidden = false, forcePark = true },
    -- PID 40: groupHidden member on ws 1 -> must corner-park (not app-hide!)
    { id = 401, pid = 40, workspace = 1, hidden = true, pinned = false, groupHidden = true, forcePark = false },
    -- PID 50: two windows both on hidden ws 2 & 3 -> should be app-hidden
    { id = 501, pid = 50, workspace = 2, hidden = true, pinned = false, groupHidden = false, forcePark = false },
    { id = 502, pid = 50, workspace = 3, hidden = true, pinned = false, groupHidden = false, forcePark = false },
}

-- Hybrid mode:
local hidePIDs, parkIDs = Spaces.classifyHide(records, "hybrid")
assertEq(hidePIDs[10], true, "single hidden-ws app should app-hide")
assertEq(hidePIDs[50], true, "multi-window all-hidden app should app-hide")
assertEq(hidePIDs[20], nil, "split-workspace app must not app-hide")
assertEq(hidePIDs[30], nil, "forcePark app must not app-hide")
assertEq(hidePIDs[40], nil, "groupHidden app must not app-hide")

assertEq(parkIDs[101], nil, "app-hidden window should not also park")
assertEq(parkIDs[501], nil, "app-hidden window 501 should not park")
assertEq(parkIDs[502], nil, "app-hidden window 502 should not park")
assertEq(parkIDs[201], nil, "visible window should not park")
assertEq(parkIDs[202], true, "split-workspace hidden window should corner-park")
assertEq(parkIDs[301], true, "forcePark window should corner-park")
assertEq(parkIDs[401], true, "groupHidden window should corner-park")

-- Classic park mode: zero app hides, all hidden windows corner-park.
local pHide, pPark = Spaces.classifyHide(records, "park")
assertEq(next(pHide), nil, "park strategy hides zero apps")
assertEq(pPark[101], true, "park strategy parks 101")
assertEq(pPark[202], true, "park strategy parks 202")
assertEq(pPark[501], true, "park strategy parks 501")

-- External unhide decision: stay & park old windows when a new window appears,
-- switch workspace only when no new window appeared (e.g. Cmd+Tab / Dock click).
assertEq(Spaces._decideExternalUnhide({ [101] = true }, { 101 }, { [101] = 1 }, { [2] = "S1" }),
    "switch", "Cmd+Tab/Dock unhide with only old hidden window switches workspace")
assertEq(Spaces._decideExternalUnhide({ [101] = true }, { 101, 202 }, { [101] = 1 }, { [2] = "S1" }),
    "stayAndPark", "new unclaimed window during unhide stays on current workspace")
assertEq(Spaces._decideExternalUnhide({ [101] = true }, { 101, 202 }, { [101] = 1, [202] = 2 }, { [2] = "S1" }),
    "stayAndPark", "new window already claimed on active workspace stays on current workspace")

print("Hybrid hide tests passed")
