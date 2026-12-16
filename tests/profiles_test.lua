-- tests/profiles_test.lua: Unit tests for monitor topology profiles.

package.path = "./?.lua;" .. package.path

hs = { settings = { get = function() end, set = function() end } }

local S = require("hyprspoon.state")
local Profiles = require("hyprspoon.profiles")

local function assertEq(actual, expected, msg)
    if actual ~= expected then
        error((msg or "assertion failed") .. ": expected " .. tostring(expected) .. ", got " .. tostring(actual))
    end
end

-- 1. Most specific profile wins when multiple match.
S.cfg = {
    displays = { ["Fallback"] = { 1, 2 } },
    tiling = { outerGap = 10, innerGap = 5 },
    layout = "bsp",
    workspaces = {},
    profiles = {
        {
            name = "laptop",
            displays = { "Built-in Retina Display" },
            outerGap = 6,
            innerGap = 4,
            layout = "scrolling",
        },
        {
            name = "docked",
            displays = { "Built-in Retina Display", "CU34B3E" },
            displayWorkspaces = {
                ["CU34B3E"] = { 1, 2, 3, 4, 5, 6, 7, 8, 9 },
                ["Built-in Retina Display"] = { 10 },
            },
            outerGap = 15,
            innerGap = 10,
            layout = "bsp",
        },
    },
}

Profiles.captureBaseline()

-- Docked: both displays present -> "docked" wins over "laptop".
local changed = Profiles.refresh({
    { name = "Built-in Retina Display", uuid = "uuid-laptop" },
    { name = "CU34B3E", uuid = "uuid-ultra" },
})
assertEq(changed, true, "docked profile should activate")
assertEq(Profiles.active(), "docked", "most specific profile should match")
assertEq(S.cfg.tiling.outerGap, 15, "docked outerGap applied")
assertEq(S.cfg.tiling.innerGap, 10, "docked innerGap applied")
assertEq(S.cfg.layout, "bsp", "docked layout applied")
assertEq(#S.cfg.displays["CU34B3E"], 9, "docked displayWorkspaces applied")

-- Calling refresh again with same displays is a no-op.
assertEq(Profiles.refresh({
    { name = "Built-in Retina Display", uuid = "uuid-laptop" },
    { name = "CU34B3E", uuid = "uuid-ultra" },
}), false, "unchanged topology should not re-trigger")

-- Undock: only laptop display -> switches to "laptop".
assertEq(Profiles.refresh({
    { name = "Built-in Retina Display", uuid = "uuid-laptop" },
}), true, "undocking should switch to laptop profile")
assertEq(Profiles.active(), "laptop", "laptop profile active")
assertEq(S.cfg.tiling.outerGap, 6, "laptop outerGap applied")
assertEq(S.cfg.layout, "scrolling", "laptop layout applied")
assertEq(S.cfg.displays["CU34B3E"], nil, "baseline displays restored before laptop overlay")

-- Unknown projector only -> reverts cleanly to baseline.
assertEq(Profiles.refresh({
    { name = "Conference Projector", uuid = "uuid-proj" },
}), true, "unmatched topology reverts to baseline")
assertEq(Profiles.active(), nil, "no profile active")
assertEq(S.cfg.tiling.outerGap, 10, "baseline outerGap restored")
assertEq(S.cfg.layout, "bsp", "baseline layout restored")

-- Manual override works and clears back to auto-matching.
assertEq(Profiles.apply("laptop"), true, "manual apply succeeds")
assertEq(Profiles.active(), "laptop", "manual laptop active")
assertEq(Profiles.apply("nonexistent"), false, "unknown profile returns false")
Profiles.apply(nil)

print("Profiles tests passed")
