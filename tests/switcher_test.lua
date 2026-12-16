-- tests/switcher_test.lua: Unit tests for zero-zoom fuzzy window switcher ranking.

package.path = "./?.lua;" .. package.path

local Switcher = require("hyprspoon.switcher")

local function assertEq(actual, expected, msg)
    if actual ~= expected then
        error((msg or "assertion failed") .. ": expected " .. tostring(expected) .. ", got " .. tostring(actual))
    end
end

local candidates = {
    { id = 1, app = "Ghostty", title = "~/Projects/hyprspoon", workspaceLabel = "1", focusRank = 3 },
    { id = 2, app = "Zen", title = "GitHub — Pull Requests", workspaceLabel = "1", focusRank = 1 },
    { id = 3, app = "Microsoft Outlook", title = "Inbox — Ghostty alert", workspaceLabel = "2", focusRank = 2 },
    { id = 4, app = "WhatsApp", title = "Chat with Mum", workspaceLabel = "3", focusRank = 4 },
    { id = 5, app = "T3 Code (Beta)", title = "switcher.lua", workspaceLabel = "1", focusRank = 5 },
}

-- Empty query orders by focus MRU (lowest focusRank first).
local mru = Switcher.rank(candidates, "")
assertEq(mru[1].id, 2, "MRU first")
assertEq(mru[2].id, 3, "MRU second")
assertEq(mru[3].id, 1, "MRU third")

-- App prefix beats title substring ("gh" -> Ghostty before Outlook's "Ghostty alert" and Zen's "GitHub").
local gh = Switcher.rank(candidates, "gh")
assertEq(gh[1].id, 1, "app prefix 'Ghostty' should rank #1 for 'gh'")

-- App substring ("out" -> Outlook).
local out = Switcher.rank(candidates, "out")
assertEq(#out, 1, "only Outlook matches 'out'")
assertEq(out[1].id, 3, "Outlook matched")

-- Title prefix ("swi" -> T3 Code) beats fuzzy subsequence ("What[s]App ... [wi]th Mum").
local swi = Switcher.rank(candidates, "swi")
assertEq(swi[1].id, 5, "T3 Code title prefix ranks #1 for 'swi'")

-- Fuzzy subsequence across app + title ("zpr" -> Zen Pull Requests).
local zpr = Switcher.rank(candidates, "zpr")
assertEq(zpr[1].id, 2, "fuzzy subsequence 'zpr' matches Zen Pull Requests")

-- Non-matching query returns empty list.
local none = Switcher.rank(candidates, "zzzzzz")
assertEq(#none, 0, "unmatched query returns empty")

-- Row stepping for Cmd+J / Cmd+K navigation (1-indexed, clamped like clipboard chooser).
assertEq(Switcher._nextRow(1, 5, 1), 2, "Cmd+J moves down 1 -> 2")
assertEq(Switcher._nextRow(5, 5, 1), 5, "Cmd+J clamps at bottom")
assertEq(Switcher._nextRow(2, 5, -1), 1, "Cmd+K moves up 2 -> 1")
assertEq(Switcher._nextRow(1, 5, -1), 1, "Cmd+K clamps at top")
assertEq(Switcher._nextRow(0, 5, 1), 2, "unselected row steps from 1 -> 2")
assertEq(Switcher._nextRow(1, 0, 1), 0, "empty list returns 0")

print("Switcher tests passed")
