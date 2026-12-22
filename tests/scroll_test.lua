-- Run with: lua tests/scroll_test.lua
-- Unit tests for hyprspoon/scroll.lua (the scrolling columns):
-- columns in the tree, the strip and viewport maths (niri's), where columns
-- go on a display, arrange's slides and parks, and the column actions, with
-- stand-ins for Hammerspoon and the modules around it.
package.path = "./?.lua;" .. package.path

local clock = 1000
local timers = {}
hs = {
    timer = {
        secondsSinceEpoch = function() return clock end,
        doAfter = function(delay, fn)
            local t = { delay = delay, fn = fn, stopped = false }
            function t:stop() self.stopped = true end
            timers[#timers + 1] = t
            return t
        end,
    },
    geometry = { rect = function(x, y, w, h) return { x = x, y = y, w = w, h = h } end },
}

local function screen(uuid, x)
    local f = { x = x, y = 0, w = 1000, h = 800 }
    return { getUUID = function() return uuid end, fullFrame = function() return f end, frame = function() return f end }
end
local screens = { screen("A", 0) }
hs.screen = { allScreens = function() return screens end }

-- Stand-ins. Workspace "ws1"'s tree is S.trees.ws1.
local S = {
    cfg = { tiling = { innerGap = 10 }, minWidth = 240, minHeight = 140,
        layout = "scrolling", scrolling = { duration = 0.2 } },
    tilingEnabled = true, settleUntil = 0, applied = {}, trees = {},
}
package.loaded["hyprspoon.state"] = S
local moves, applied, forgotten = {}, {}, {}
local Util = { focusHistory = {}, winByID = {} }
local macFocused = nil
function Util.focusedWindow() return macFocused end
function Util.setFrame(win, rect, duration, from)
    moves[#moves + 1] = { id = win:id(), rect = rect, duration = duration, from = from }
end
function Util.warpToWindow() end
package.loaded["hyprspoon.util"] = Util

local Scroll
local function leaves()
    local out = {}
    for _, col in ipairs(Scroll.columns(S.trees.ws1)) do
        for _, l in ipairs(col) do out[#out + 1] = l end
    end
    return out
end
package.loaded["hyprspoon.tree"] = {
    leaf = function(id) return { windowID = id } end,
    findByID = function(id)
        for _, l in ipairs(leaves()) do if l.windowID == id then return {}, l, "ws1" end end
    end,
    keyUUID = function() return "A" end,
    keyForScreen = function() return "ws1" end,
    saveTrees = function() end,
}
package.loaded["hyprspoon.spaces"] = {
    layoutScale = function() return nil end,
    label = function(n) return tostring(n) end,
    uuidForKey = function() return "A" end,
    parkPoint = function(_, size) return { x = 999, y = 799 } end,
    isHidden = function() return false end,
}
local retiles = 0
local focused = {}
-- experimental.captureRetile: while `captureOn`, passes that animate are
-- taken over, their plan kept in `captured` with the windows' move.
local captureOn, captured = false, nil
package.loaded["hyprspoon.layout"] = {
    captureRetile = function(_, _, _, animates, makePlan, apply)
        if not captureOn or not animates then return false end
        captured = { plan = makePlan(), apply = apply }
        return true
    end,
    BSP_SETTLE = 0.35,
    applyTree = function(leaf, rect, _, _, opts)
        leaf.rect, leaf.windowRect = rect, rect
        applied[#applied + 1] = { id = leaf.windowID, rect = rect, opts = opts }
    end,
    tileNow = function() retiles = retiles + 1 end,
    scheduleRetile = function() end,
}
package.loaded["hyprspoon.border"] = {
    forget = function(id) forgotten[#forgotten + 1] = id end,
    sync = function() end,
    focusing = function() end,
}
package.loaded["hyprspoon.discover"] = { cancelLayoutCheck = function() end }
package.loaded["hyprspoon.focus"] = { focus = function(w) focused[#focused + 1] = w:id() end }

Scroll = require("hyprspoon.scroll")

-- ---------------------------------------------------------------------------
-- Columns in the tree
-- ---------------------------------------------------------------------------

local function L(id) return { windowID = id } end
local function shape(tree)
    local out = {}
    for _, col in ipairs(Scroll.columns(tree)) do
        local ids = {}
        for _, l in ipairs(col) do ids[#ids + 1] = l.windowID end
        out[#out + 1] = table.concat(ids, "+")
    end
    return table.concat(out, ",")
end

local t = Scroll.build({ { L(1) }, { L(2), L(3), width = 0.7 }, { L(4) } })
assert(shape(t) == "1,2+3,4", "columns round trip, got " .. shape(t))
assert(Scroll.columns(t)[2].width == 0.7, "a column keeps its width")
assert(t.split == "vertical" and t.ratio == 1 / 3, "even columns for BSP")
-- A BSP tree: vertical splits separate columns, horizontal ones stack.
t = { split = "vertical", a = L(1), b = { split = "horizontal", a = L(2), b = L(3) } }
assert(shape(t) == "1,2+3", "BSP tree read as columns, got " .. shape(t))
t = { split = "horizontal", a = { split = "vertical", a = L(1), b = L(2) }, b = L(3) }
assert(shape(t) == "1,2,3", "a horizontal split over columns is no column, got " .. shape(t))
t = Scroll.build({ { L(1) }, { L(2), L(3) } })
assert(shape(Scroll.insert(t, 1, 9, "right")) == "1,9,2+3", "a new column right of the focused one")
t = Scroll.build({ { L(1) }, { L(2), L(3) } })
assert(shape(Scroll.insert(t, 2, 9, "right")) == "1,2+3,9", "right of its whole column")
t = Scroll.build({ { L(1) }, { L(2), L(3) } })
assert(shape(Scroll.insert(t, 2, 9, "left")) == "1,9,2+3", "preselected left")
t = Scroll.build({ { L(1) }, { L(2), L(3) } })
assert(shape(Scroll.insert(t, 2, 9, "bottom")) == "1,2+9+3", "preselected down: into the column")

-- ---------------------------------------------------------------------------
-- Geometry
-- ---------------------------------------------------------------------------

local starts, total = Scroll.strip({ 100, 200, 300 }, 10)
assert(starts[1] == 0 and starts[2] == 110 and starts[3] == 320 and total == 620, "strip")

local widths = { 400, 400, 400, 400 }
starts = Scroll.strip(widths, 10) -- 0, 410, 820, 1230
assert(Scroll.viewport(starts, widths, 1000, 0, 1) == 0, "first column already in view")
assert(Scroll.viewport(starts, widths, 1000, 0, 3) == 220, "scrolls just enough to show the third")
assert(Scroll.viewport(starts, widths, 1000, 220, 2) == 220, "the second is still in view")
assert(Scroll.viewport(starts, widths, 1000, 630, 1) == 0, "back to the first")
assert(Scroll.viewport(starts, widths, 1000, 300, 2) == 300, "on show: the view doesn't move")
assert(Scroll.viewport(starts, widths, 1000, 500, 2) == 410, "nearer its start: left aligned")
assert(Scroll.viewport(starts, widths, 1000, 0, 1, "always") == -300, "centred, even the first")
assert(Scroll.viewport(starts, widths, 1000, 0, 3, true) == 520, "true is always")
-- on-overflow: centred only when it and the column focused before don't fit.
assert(Scroll.viewport(starts, widths, 1000, 0, 3, "on-overflow", 2) == 220, "fits beside 2: just shown")
local wide = { 600, 600, 600 }
local ws = Scroll.strip(wide, 10)
assert(Scroll.viewport(ws, wide, 1000, 0, 2, "on-overflow", 1) == 610 + 300 - 500, "doesn't fit: centred")
assert(Scroll.viewport({ 0, 1210 }, { 1200, 1200 }, 1000, 0, 2) == 1210,
    "a column wider than the view shows its start")

-- Widths count the gaps: two halves (three thirds) fit exactly.
assert(Scroll.px(0.5, 980, 10) == 485 and Scroll.px(1, 980, 10) == 980, "px")
assert(math.abs(Scroll.share(485, 980, 10) - 0.5) < 1e-9, "share")
local w = Scroll.widths({}, 1, 0.5, 980, 10, false)
assert(w[1] == 485, "niri: a column keeps its width, alone too")
w = Scroll.widths({}, 1, 0.5, 980, 10, true)
assert(w[1] == 980, "fill: one column fills the area")
w = Scroll.widths({}, 2, 1 / 3, 980, 10, true)
assert(w[1] == 485 and w[2] == 485, "two share it")
w = Scroll.widths({}, 3, 1 / 3, 980, 10, true)
assert(w[1] + w[2] + w[3] + 20 == 980, "three thirds fit exactly")
w = Scroll.widths({}, 3, 0.5, 980, 10, true)
assert(w[1] == 485 and w[3] == 485, "too many to fit: their width, scrolling")
w = Scroll.widths({ 0.7 }, 2, 0.5, 980, 10, true)
assert(w[1] == 683 and w[2] == 980 - 683 - 10, "the others fill around a width of its own")
w = Scroll.widths({ 0.9 }, 2, 0.5, 980, 10, true, 240)
assert(w[2] == 485, "too little left to fill: their width, scrolling")

-- Heights: shared evenly, or a share of their own.
local h = Scroll.heights({}, 2, 780, 10)
assert(h[1] == 385 and h[2] == 385, "two share the column")
h = Scroll.heights({}, 3, 780, 10)
assert(h[1] + h[2] + h[3] + 20 == 780, "three fill it exactly")
h = Scroll.heights({ 0.75 }, 2, 780, 10)
assert(h[1] == 583 and h[2] == 780 - 583 - 10, "one of its own, the other the rest")
h = Scroll.heights({ 0.95 }, 2, 780, 10, 140)
assert(h[2] >= 140 and h[1] + h[2] + 10 == 780, "never less than the least for the rest")
h = Scroll.heights({ 0.25, 0.25 }, 2, 780, 10)
assert(h[1] + h[2] + 10 == 780, "all of their own: scaled to fill")

local sf = { x = 0, y = 0, w = 1000, h = 800 }
local right = { { x = 1000, y = 0, w = 1000, h = 800 } }
assert(Scroll.classify({ x = 10, y = 10, w = 400, h = 700 }, sf, {}) == "show", "in view")
assert(Scroll.classify({ x = 800, y = 10, w = 400, h = 700 }, sf, {}) == "hang", "over the free edge")
assert(Scroll.classify({ x = 800, y = 10, w = 400, h = 700 }, sf, right) == "right",
    "not over the edge with a display beyond")
assert(Scroll.classify({ x = -300, y = 10, w = 400, h = 700 }, sf, right) == "hang", "the other edge is free")
assert(Scroll.classify({ x = 1100, y = 10, w = 400, h = 700 }, sf, {}) == "right", "out of sight right")
assert(Scroll.classify({ x = -500, y = 10, w = 400, h = 700 }, sf, {}) == "left", "out of sight left")
local inner = { x = 15, y = 15, w = 970, h = 770 }
assert(Scroll.classify({ x = 995, y = 15, w = 970, h = 770 }, sf, {}, inner) == "right",
    "a full-width column's neighbour, only into the outer gap, doesn't hang")
assert(Scroll.classify({ x = 900, y = 15, w = 970, h = 770 }, sf, {}, inner) == "hang", "into the area, it does")
local e = Scroll.edgeRect({ x = 1100, y = 10, w = 400, h = 700 }, "right", sf)
assert(e.x == 999 and e.y == 10 and e.w == 400, "a point of it left on show at the right")
e = Scroll.edgeRect({ x = -500, y = 10, w = 400, h = 700 }, "left", sf)
assert(e.x == -399, "a point of it left on show at the left")

-- ---------------------------------------------------------------------------
-- Arranging
-- ---------------------------------------------------------------------------

local function win(id)
    local w = { id = function() return id end }
    Util.winByID[id] = w
    return w
end
local byID = {}
local cols = {}
for id = 1, 5 do
    cols[id] = { L(id) }
    byID[id] = win(id)
end
S.trees.ws1 = Scroll.build(cols)
-- Tiling area 980 wide (outer gap 10): columns of 485, starting 495 apart.
local area = { x = 10, y = 10, w = 980, h = 780 }
local function arrange()
    moves, applied, forgotten = {}, {}, {}
    Scroll.arrange("ws1", S.trees.ws1, area, screens[1], byID, nil)
end
local function appliedIDs()
    local out = {}
    for _, a in ipairs(applied) do out[#out + 1] = a.id end
    return table.concat(out, ",")
end
local function rectOf(id)
    for _, a in ipairs(applied) do if a.id == id then return a.rect end end
end
local function focus(id)
    Util.focusHistory = { id }
    Scroll.reveal(id)
    arrange()
end

Util.focusHistory = { 1 }
arrange()
-- 1 and 2 fit; 3 starts at 1000 (off), so 3..5 are away to the right.
assert(appliedIDs() == "1,2", "the first two columns on show, got " .. appliedIDs())
assert(Scroll.isAway(3) and Scroll.isAway(4) and Scroll.isAway(5) and not Scroll.isAway(1), "the rest away")
assert(Scroll.awayUUID(4) == "A", "away windows stay on their display")
assert(#moves == 3 and moves[1].rect.x == 999 and moves[1].duration == 0.2, "slid to the right edge")
assert(leaves()[4].rect.x == 10 + 1485, "away columns keep their place on the strip")
assert(#timers == 3, "parked once the slide is over")
for _, tm in ipairs(timers) do tm.fn() end
timers = {}
assert(#moves == 6 and moves[4].rect.x == 999 and moves[4].rect.y == 799 and moves[4].rect.w == 485,
    "parked in the corner at the column's size")

-- Focus moves to 3: scrolled just far enough, 1 slides out, 3 slides in.
focus(3)
assert(retiles == 1, "focus on a column out of sight retiles")
assert(appliedIDs() == "2,3", "2 and 3 on show, got " .. appliedIDs())
local three = applied[2]
assert(three.opts.dx and three.rect.x + three.opts.dx == 999, "3 slides in from the right edge")
assert(not Scroll.isAway(3) and Scroll.isAway(1), "1 went away")
assert(moves[1].id == 1 and moves[1].rect.x == -484, "1 slides out at the left")
assert(Scroll.signature("ws1") == "|scroll 495", "scrolled just far enough to show 3")

-- Focus on a column already in view doesn't retile.
Scroll.reveal(2)
Util.focusHistory = { 2 }
assert(retiles == 1, "already in view")
arrange()
assert(Scroll.signature("ws1") == "|scroll 495", "and the view stays")

-- A column partly in view hangs over the edge.
S.cfg.scrolling.center = "always"
focus(3)
assert(appliedIDs() == "2,3,4", "centred, 2 and 4 hang over the edges, got " .. appliedIDs())
S.cfg.scrolling.center = nil
focus(4)
focus(1)
assert(Scroll.signature("ws1") == "|scroll 0", "back to the first")
-- Focus follows mouse doesn't centre: 2 is on show, so nothing moves.
S.cfg.scrolling.center = "always"
S.ffmFocus = { id = 2, time = clock }
focus(2)
assert(Scroll.signature("ws1") == "|scroll 0", "the pointer's focus isn't centred")
S.ffmFocus = nil
focus(1)
assert(Scroll.signature("ws1") ~= "|scroll 0", "the keyboard's is")
S.cfg.scrolling.center = nil
focus(4)
focus(1)
assert(Scroll.signature("ws1") == "|scroll 0", "back to the first")

-- ---------------------------------------------------------------------------
-- New windows and closing them (activate_prev_column_on_removal)
-- ---------------------------------------------------------------------------

-- Opened from 2: a column right of it, focused, scrolled to.
focus(2)
S.trees.ws1 = Scroll.insert(S.trees.ws1, 2, 6, "right")
byID[6] = win(6)
macFocused = byID[6]
arrange()
assert(shape(S.trees.ws1) == "1,2,6,3,4,5", "6 right of 2")
assert(rectOf(6) and rectOf(6).x == 10 + 495, "6 on show, at the right")
assert(Scroll.signature("ws1") == "|scroll 495", "scrolled just enough")
macFocused = nil
Util.focusHistory = { 6, 2 }
-- Closed again: focus goes back to 2, and the view as it was.
local valid = { [1] = true, [2] = true, [3] = true, [4] = true, [5] = true }
assert(Scroll.afterClose("ws1", S.trees.ws1, 6, valid) == 2, "back to the column it opened from")
S.trees.ws1 = Scroll.build((function()
    local c = Scroll.columns(S.trees.ws1)
    table.remove(c, 3)
    return c
end)())
Util.focusHistory = { 2 }
arrange()
assert(Scroll.signature("ws1") == "|scroll 0", "the view back as it was")

-- Otherwise the column to the right takes focus, the last one's left.
focus(3)
assert(Scroll.afterClose("ws1", S.trees.ws1, 3, valid) == 4, "the column to the right")
assert(Scroll.afterClose("ws1", S.trees.ws1, 5, valid) == 4, "the last: its left")

-- A column closing left of the focused one doesn't move it on screen.
focus(4)
local before = rectOf(4).x
local c = Scroll.columns(S.trees.ws1)
local one = table.remove(c, 1)
S.trees.ws1 = Scroll.build(c)
arrange()
assert(rectOf(4).x == before, "4 stays put")
table.insert(c, 1, one)
S.trees.ws1 = Scroll.build(c)
focus(1)

-- ---------------------------------------------------------------------------
-- Actions
-- ---------------------------------------------------------------------------

-- consume-or-expel: 2 joins 1's column, then leaves it again.
Scroll.consumeOrExpel(byID[2], "left")
assert(shape(S.trees.ws1) == "1+2,3,4,5", "consumed, got " .. shape(S.trees.ws1))
arrange()
assert(rectOf(1).h == 385 and rectOf(2).y == 10 + 385 + 10, "sharing the column's height")
assert(rectOf(1).x == rectOf(2).x and rectOf(2).w == 485, "one column")
-- focus up and down within it, left and right to the column's last focused.
focused = {}
assert(Scroll.focus(byID[2], "up") and focused[1] == 1, "focus up in the column")
assert(not Scroll.focus(byID[1], "up"), "nothing above: falls through")
Util.focusHistory = { 3, 2, 1 }
assert(Scroll.focus(byID[3], "left") and focused[2] == 2, "left: the column's window focused last")
-- move-window-down and up.
Scroll.move(byID[1], "down")
assert(shape(S.trees.ws1) == "2+1,3,4,5", "moved down its column")
Scroll.swap(byID[1], "up")
assert(shape(S.trees.ws1) == "1+2,3,4,5", "and back up")
-- Resize the height within the column.
focus(2)
Scroll.resize(leaves()[2], "ws1", 0, 25)
arrange()
assert(rectOf(2).h > rectOf(1).h, "taller by a quarter")
Scroll.consumeOrExpel(byID[2], "right")
assert(shape(S.trees.ws1) == "1,2,3,4,5", "expelled to the right, got " .. shape(S.trees.ws1))
assert(leaves()[2].windowHeight == nil, "its own height gone with the column")
-- consume-window-into-column / expel-window-from-column.
Scroll.consume(byID[1])
assert(shape(S.trees.ws1) == "1+2,3,4,5", "consume-window-into-column")
Scroll.expel(byID[1])
assert(shape(S.trees.ws1) == "2,1,3,4,5", "expel-window-from-column")
Scroll.move(byID[1], "left")
assert(shape(S.trees.ws1) == "1,2,3,4,5", "move-column-left")
assert(not Scroll.move(byID[1], "left"), "the first column: falls through")
Scroll.moveToEnd(byID[1], true)
assert(shape(S.trees.ws1) == "2,3,4,5,1", "move-column-to-last")
Scroll.moveToEnd(byID[1], false)
assert(shape(S.trees.ws1) == "1,2,3,4,5", "move-column-to-first")
-- moveConsumes: move goes into the column beside, then out the far side.
S.cfg.scrolling.moveConsumes = true
Scroll.move(byID[2], "left")
assert(shape(S.trees.ws1) == "1+2,3,4,5", "moved into 1's column, got " .. shape(S.trees.ws1))
Scroll.move(byID[2], "left")
assert(shape(S.trees.ws1) == "2,1,3,4,5", "and out of it to the left, got " .. shape(S.trees.ws1))
Scroll.move(byID[2], "right")
Scroll.move(byID[2], "right")
assert(shape(S.trees.ws1) == "1,2,3,4,5", "and back, got " .. shape(S.trees.ws1))
S.cfg.scrolling.moveConsumes = nil
-- swap-window: the windows trade columns, the columns keep their widths.
Scroll.cycleWidth(byID[1])
focus(1)
Scroll.swap(byID[1], "right")
assert(shape(S.trees.ws1) == "2,1,3,4,5", "swap-window-right")
assert(Scroll.columns(S.trees.ws1)[1].width == 2 / 3, "the first column kept its width")
Scroll.swap(byID[1], "left")
for _, l in ipairs(leaves()) do l.columnWidth = nil end

-- A window remembers its own column's width while in another column.
Util.focusHistory = { 2 }
focus(2)
leaves()[2].columnWidth = 1 / 3
Scroll.consumeOrExpel(byID[2], "left")
assert(Scroll.columns(S.trees.ws1)[1].width == nil, "joined 1's column, at its width")
Scroll.consumeOrExpel(byID[2], "right")
assert(shape(S.trees.ws1) == "1,2,3,4,5" and Scroll.columns(S.trees.ws1)[2].width == 1 / 3,
    "back out at its own third")
Scroll.consume(byID[1])
Scroll.expel(byID[2])
assert(shape(S.trees.ws1) == "1,2,3,4,5" and Scroll.columns(S.trees.ws1)[2].width == 1 / 3,
    "consume and expel too")
leaves()[2].columnWidth = nil

-- move-column, whatever move does.
S.cfg.scrolling.moveConsumes = true
Scroll.moveColumn(byID[1], "right")
assert(shape(S.trees.ws1) == "2,1,3,4,5", "move-column-right")
Scroll.moveColumn(byID[1], "left")
S.cfg.scrolling.moveConsumes = nil

-- Past the ends: on to the display that way, or with edgeToDisplay off,
-- nothing (niri).
assert(Scroll.focus(byID[1], "left") == false and Scroll.move(byID[1], "left") == false, "to the display")
S.cfg.scrolling.edgeToDisplay = false
focused = {}
assert(Scroll.focus(byID[1], "left") == true and #focused == 0, "niri: nothing")
assert(Scroll.move(byID[1], "left") == true and Scroll.focus(byID[1], "up") == true, "niri: nothing")
assert(shape(S.trees.ws1) == "1,2,3,4,5", "and nothing moved")
S.cfg.scrolling.edgeToDisplay = nil

-- Inserting beside a window: columns in columns, BSP elsewhere.
assert(shape(Scroll.insertBeside("ws1", Scroll.build({ { L(1) } }), 1, 9, "top")) == "9+1", "into the column")

-- Widths: presets, niri's "+10%", full width, edges.
focus(1)
Scroll.cycleWidth(byID[1])
assert(leaves()[1].columnWidth == 2 / 3, "a half to two thirds")
arrange()
Scroll.cycleWidth(byID[1])
assert(leaves()[1].columnWidth == 1 / 3, "wraps round to a third")
arrange()
Scroll.cycleWidth(byID[1], true)
assert(leaves()[1].columnWidth == 2 / 3, "back: wraps round to two thirds")
arrange()
Scroll.resize(leaves()[1], "ws1", -10, 0)
assert(math.abs(leaves()[1].columnWidth - (Scroll.share(Scroll.px(2 / 3, 980, 10), 980, 10) - 0.1)) < 1e-9,
    "-10% of the area")
arrange()
assert(Scroll.adopt(leaves()[1], "ws1", { w = 700, h = 780 }), "its edges dragged")
assert(Scroll.px(leaves()[1].columnWidth, 980, 10) == 700, "to 700")
arrange()
assert(not Scroll.adopt(leaves()[1], "ws1", { w = 702, h = 780 }), "a nudge isn't a resize")
Scroll.resize(leaves()[1], "ws1", -90, 0)
assert(Scroll.px(leaves()[1].columnWidth, 980, 10) == 240, "never narrower than minWidth")
assert(Scroll.toggleFullWidth(byID[1]), "maximize-column")
arrange()
assert(rectOf(1).w == 980 and appliedIDs() == "1", "full width, alone in view")
Scroll.toggleFullWidth(byID[1])
arrange()
assert(rectOf(1).w == 240, "back to its width")
-- expand-column-to-available-width: 1 (240) and 2 (485) in view.
Scroll.expand(byID[1])
arrange()
assert(rectOf(1).w == 980 - 485 - 10 and rectOf(2).x + rectOf(2).w == 990, "fills what 2 leaves")
for _, l in ipairs(leaves()) do l.columnWidth = nil end
arrange()

-- always-center-single-column.
do
    local saved = S.trees.ws1
    S.trees.ws1 = Scroll.build({ { L(1) } })
    S.cfg.scrolling.centerSingle = true
    focus(1)
    assert(math.abs(rectOf(1).x - (10 + (980 - 485) / 2)) <= 1, "one column: centred")
    S.cfg.scrolling.centerSingle = nil
    S.trees.ws1 = saved
    focus(1)
    focus(4)
    focus(1)
end

-- Focus follows mouse scrolls at most ffmMaxScroll.
assert(Scroll.pointerMayFocus(4), "no limit")
S.cfg.scrolling.ffmMaxScroll = 0
assert(Scroll.pointerMayFocus(2) and not Scroll.pointerMayFocus(3), "0: only columns in view")
S.cfg.scrolling.ffmMaxScroll = nil

-- center-visible-columns: 1 and 2 in view, centred together.
Scroll.centerVisible(byID[1])
arrange()
assert(math.abs(rectOf(1).x - 10) <= 1, "already filling the view: no move")

-- A swipe pans the view, then settles on a column, which takes focus.
focus(1)
local key, x0 = Scroll.panBegin({})
assert(key == "ws1" and x0 == 0, "panning ws1")
Scroll.panTo(key, x0, 0.4) -- 0.4 of the trackpad, span 0.5: 0.8 of the view
applied = {}
for _, tm in ipairs(timers) do tm.fn() end
timers = {}
assert(rectOf(2) and rectOf(2).x == 10 + 495 - 784 and applied[1].opts.duration == 0, "follows the fingers")
focused = {}
Scroll.panEnd(key, 0)
assert(focused[1] == 3, "settles on the nearest column, 3, and focuses it")
Util.focusHistory = { 3 }
arrange()
assert(Scroll.signature("ws1") == "|scroll 990",
    "with an edge at the view's, got " .. Scroll.signature("ws1"))
focus(1)

-- Option and two fingers pan the columns; a mouse wheel steps.
hs.mouse = { getCurrentScreen = function() return {} end }
hs.eventtap = { event = { properties = {
    scrollWheelEventScrollPhase = "phase", scrollWheelEventMomentumPhase = "momentum",
    scrollWheelEventPointDeltaAxis1 = "dy", scrollWheelEventPointDeltaAxis2 = "dx",
    scrollWheelEventIsContinuous = "continuous",
} } }
local function scrollEvent(t)
    local props = { phase = t.phase or 0, momentum = t.momentum or 0, dy = t.dy or 0, dx = t.dx or 0,
        continuous = t.continuous == false and 0 or 1 }
    return {
        getProperty = function(_, k) return props[k] end,
        getFlags = function() return t.flags or { alt = true } end,
    }
end
focus(1)
assert(Scroll.onScrollWheel(scrollEvent({ phase = 1, dx = -10, flags = {} })) == false,
    "without Option: the app's")
assert(Scroll.onScrollWheel(scrollEvent({ phase = 1, dx = -10, flags = { alt = true, cmd = true } })) == false,
    "other modifiers too")
assert(Scroll.onScrollWheel(scrollEvent({ phase = 1, dx = -100 })) == true, "Option: ours")
Scroll.onScrollWheel(scrollEvent({ phase = 2, dx = -400 }))
applied = {}
for _, tm in ipairs(timers) do tm.fn() end
timers = {}
assert(Scroll.signature("ws1") == "|scroll 500", "fingers left 500 points: the view 500 right, got "
    .. Scroll.signature("ws1"))
assert(Scroll.onScrollWheel(scrollEvent({ phase = 4, flags = {} })) == true, "the lift is ours, Option or not")
focused = {}
for _, tm in ipairs(timers) do tm.fn() end
timers = {}
assert(focused[1] == 2 or focused[1] == 3, "settled on a column and focused it")
assert(Scroll.onScrollWheel(scrollEvent({ momentum = 2, dx = -50, flags = {} })) == false,
    "coasting after: not ours once settled")
focus(1)
focused = {}
Scroll.onScrollWheel(scrollEvent({ continuous = false, dy = -1 }))
for _, tm in ipairs(timers) do tm.fn() end
timers = {}
assert(focused[1] == 2, "a wheel step down: the next column")
focus(1)

-- center-column.
focus(2)
Scroll.center(byID[2])
arrange()
assert(math.abs(rectOf(2).x - (10 + (980 - 485) / 2)) <= 1, "centred")
focus(1)

-- A new window focused before it was in the tree (so reveal couldn't find
-- it), or before macOS said so: shown all the same.
assert(Scroll.isAway(4), "4 out of sight")
c = Scroll.columns(S.trees.ws1)
c[#c + 1] = { L(6) }
S.trees.ws1 = Scroll.build(c)
byID[6] = win(6)
macFocused = byID[6]
arrange()
assert(not Scroll.isAway(6) and Scroll.isAway(1), "laid out before its focus event: scrolled to")
macFocused = nil
c = Scroll.columns(S.trees.ws1)
table.remove(c)
S.trees.ws1 = Scroll.build(c)

-- A window that's closed is forgotten.
focus(1)
c = Scroll.columns(S.trees.ws1)
table.remove(c)
S.trees.ws1 = Scroll.build(c)
arrange()
assert(not Scroll.isAway(5), "gone from the tree, gone from away")

-- peek: the columns beside a full-width one show at the sides.
S.cfg.scrolling.peek = 50
focus(2)
Scroll.toggleFullWidth(byID[2])
arrange()
assert(rectOf(2).x == 60 and rectOf(2).w == 880, "full width within the peek, got " .. rectOf(2).x)
assert(rectOf(1) and rectOf(1).x + rectOf(1).w == 50, "1 shows at the left")
assert(rectOf(3) and rectOf(3).x == 950, "3 shows at the right")
Scroll.toggleFullWidth(byID[2])
S.cfg.scrolling.peek = nil

-- With experimental.captureRetile, pictures scroll and the windows move
-- once they're up: 1 goes off the left on its strip place, 3 comes in from
-- where it was on the strip, out of sight.
do
    local fresh = {}
    for id = 1, 5 do fresh[id] = { L(id) } end
    S.trees.ws1 = Scroll.build(fresh)
end
focus(1)
for _, tm in ipairs(timers) do tm.fn() end
timers = {}
captureOn = true
focus(3)
assert(#moves == 0, "nothing moves before the pictures are up")
local plan = {}
for _, p in ipairs(captured.plan) do plan[p.id] = p end
assert(not plan[1].away and plan[1].to.x == -485, "1's picture goes to its place on the strip")
assert(plan[3].away and plan[3].to.x == 505 and plan[3].from.x == 1000, "3 comes in from out of sight")
assert(plan[4].away and plan[4].to.x == 1000, "4 stays out of sight")
moves, applied = {}, {}
captured.apply(true)
assert(Scroll.isAway(1) and not Scroll.isAway(3), "then 1 is away and 3 back")
assert(#timers == 0 and moves[1].id == 1 and moves[1].duration == 0 and moves[1].rect.y == 799,
    "1 parked at once")
assert(appliedIDs() == "2,3" and applied[2].opts.duration == 0 and not applied[2].opts.dx,
    "2 and 3 put in place at once")
captureOn, captured = false, nil

-- Snapping, and a display beyond the edge: straight to the corner.
S.instantLayout = true
screens[2] = screen("B", 1000)
focus(1)
for _, m in ipairs(moves) do
    assert(m.duration == 0 and m.rect.x == 999 and m.rect.y == 799, "parked at once")
end
S.instantLayout = nil
screens[2] = nil

-- ---------------------------------------------------------------------------
-- In-scrolling fullscreen (niri's fullscreen-window)
-- ---------------------------------------------------------------------------

do
    local fresh = {}
    for id = 1, 4 do fresh[id] = { L(id) } end
    S.trees.ws1 = Scroll.build(fresh)
    S.cfg.scrolling.peek = nil
    focus(1)
    for _, tm in ipairs(timers) do tm.fn() end
    timers = {}

    -- Fullscreen column 1 fills the whole display (no outerGap, no peek).
    assert(Scroll.toggleFullScreen(byID[1]), "fullscreen-window")
    arrange()
    local r1 = rectOf(1)
    assert(r1 and r1.x == 0 and r1.y == 0 and r1.w == 1000 and r1.h == 800,
        "1 fills display frame, got " .. (r1 and string.format("%d,%d %dx%d", r1.x, r1.y, r1.w, r1.h) or "nil"))
    assert(appliedIDs() == "1", "1 alone in view while fullscreen, got " .. appliedIDs())
    assert(Scroll.isAway(2) and Scroll.isAway(3), "neighbours parked while 1 is fullscreen")
    assert(Scroll.isFilling(1) and not Scroll.isFilling(2), "isFilling reports only fullscreen column")

    -- Focusing right shows column 2 while keeping column 1 fullscreen!
    focused = {}
    assert(Scroll.focus(byID[1], "right") and focused[1] == 2, "focus right from fullscreen")
    Util.focusHistory = { 2, 1 }
    arrange()
    assert(leaves()[1].fullScreen == true, "1 stays fullscreen when focusing right")
    assert(Scroll.isFilling(1) and not Scroll.isFilling(2), "1 is still filling")
    local r2 = rectOf(2)
    r1 = rectOf(1)
    assert(r2 and r2.x == 505 and r2.y == 10 and r2.w == 485 and r2.h == 780,
        "2 on show at right half, got " .. (r2 and string.format("%d,%d %dx%d", r2.x, r2.y, r2.w, r2.h) or "nil"))
    assert(r1 and r1.x == -505 and r1.y == 0 and r1.w == 1000 and r1.h == 800,
        "1 keeps fullscreen size hanging left, got " .. (r1 and string.format("%d,%d %dx%d", r1.x, r1.y, r1.w, r1.h) or "nil"))

    -- Focusing right again moves 1 completely off-screen, still fullscreen.
    Scroll.focus(byID[2], "right")
    Util.focusHistory = { 3, 2, 1 }
    arrange()
    assert(Scroll.isAway(1) and appliedIDs() == "2,3", "1 away, 2 and 3 in view, got " .. appliedIDs())
    assert(leaves()[1].fullScreen == true, "1 still fullscreen while away")

    -- Focusing back left to 2 then 1 restores 1 to full display!
    Scroll.focus(byID[3], "left")
    Util.focusHistory = { 2, 3, 1 }
    arrange()
    Scroll.focus(byID[2], "left")
    Util.focusHistory = { 1, 2, 3 }
    arrange()
    r1 = rectOf(1)
    assert(r1 and r1.x == 0 and r1.y == 0 and r1.w == 1000 and r1.h == 800 and appliedIDs() == "1",
        "back to 1: still fullscreen on the whole display")

    -- Multiple fullscreen columns side by side: switching between them keeps both fullscreen.
    Scroll.focus(byID[1], "right")
    Util.focusHistory = { 2, 1 }
    arrange()
    assert(Scroll.toggleFullScreen(byID[2]), "2 fullscreen too")
    arrange()
    assert(appliedIDs() == "2" and rectOf(2).x == 0 and rectOf(2).w == 1000, "2 fills display")
    assert(Scroll.isAway(1) and Scroll.isAway(3), "both neighbours parked")
    assert(Scroll.isFilling(1) and Scroll.isFilling(2), "both 1 and 2 remain fullscreen")
    Scroll.focus(byID[2], "left")
    Util.focusHistory = { 1, 2 }
    arrange()
    assert(appliedIDs() == "1" and rectOf(1).x == 0 and rectOf(1).w == 1000 and Scroll.isAway(2),
        "back to 1 fullscreen, 2 parked")

    -- Fullscreen ignores peek struts too; scrolling away restores peek.
    S.cfg.scrolling.peek = 50
    arrange()
    r1 = rectOf(1)
    assert(r1 and r1.x == 0 and r1.w == 1000 and appliedIDs() == "1", "fullscreen covers peek")
    S.cfg.scrolling.peek = nil

    -- toggleFullWidth on a fullscreen column switches to full-width inside gaps.
    assert(Scroll.toggleFullWidth(byID[1]), "switch fullscreen -> maximize-column")
    arrange()
    assert(not leaves()[1].fullScreen and leaves()[1].fullWidth == true, "now fullWidth, not fullScreen")
    assert(not Scroll.isFilling(1), "no longer filling")
    r1 = rectOf(1)
    assert(r1 and r1.x == 10 and r1.y == 10 and r1.w == 980 and r1.h == 780, "maximized inside outer gaps")
    Scroll.toggleFullWidth(byID[1])
    Scroll.toggleFullScreen(byID[2])
    arrange()
    assert(not Scroll.isFilling(1) and not Scroll.isFilling(2), "both back to normal")

    -- Adopt and resize ignore an actively fullscreen column.
    focus(1)
    Scroll.toggleFullScreen(byID[1])
    arrange()
    assert(not Scroll.adopt(leaves()[1], "ws1", { w = 700, h = 780 }), "fullscreen column ignores adopt")
    Scroll.resize(leaves()[1], "ws1", -10, 0)
    assert(leaves()[1].columnWidth == nil and leaves()[1].fullScreen == true, "fullscreen column ignores resize")
    Scroll.toggleFullScreen(byID[1])
    arrange()

    -- Stacked column [1, 2] with 1 fullscreen: 2 parks immediately; focus right
    -- keeps 1 fullscreen; focus down reveals [1, 2] stacked normally.
    S.trees.ws1 = Scroll.build({ { L(1), L(2) }, { L(3) } })
    focus(1)
    Scroll.toggleFullScreen(byID[1])
    arrange()
    assert(appliedIDs() == "1" and rectOf(1).w == 1000 and rectOf(1).h == 800, "1 fills display in stacked col")
    assert(Scroll.isAway(2) and Scroll.isFilling(1), "covered sibling 2 parked away")
    Scroll.focus(byID[1], "right")
    Util.focusHistory = { 3, 1, 2 }
    arrange()
    assert(Scroll.isFilling(1) and Scroll.isAway(2), "scrolling right keeps 1 fullscreen and 2 parked")
    Scroll.focus(byID[3], "left")
    Util.focusHistory = { 1, 3, 2 }
    arrange()
    assert(appliedIDs() == "1" and Scroll.isFilling(1), "back left returns to 1 fullscreen")
    Scroll.focus(byID[1], "down")
    Util.focusHistory = { 2, 1, 3 }
    arrange()
    assert(not Scroll.isFilling(1) and not Scroll.isAway(2), "focus down shows stacked column")
    assert(rectOf(1).h == 385 and rectOf(2).h == 385, "both stacked windows share height")
end

-- ---------------------------------------------------------------------------
-- Workspace switch re-parking (away windows never stay misplaced on screen)
-- ---------------------------------------------------------------------------

do
    S.trees.ws1 = Scroll.build({ { L(1) }, { L(2) }, { L(3) }, { L(4) } })
    focus(1)
    for _, tm in ipairs(timers) do tm.fn() end
    timers = {}
    assert(Scroll.isAway(3) and Scroll.isAway(4), "3 and 4 parked")

    -- Normally, already-parked away windows are skipped (no redundant moves).
    arrange()
    assert(#moves == 0, "no redundant moves while parked")

    -- onWorkspaceShow clears parked status and snaps away windows straight to
    -- the corner on the next arrange (no slide to edge, no timers).
    Scroll.onWorkspaceShow("ws1")
    timers = {}
    arrange()
    assert(#moves == 2 and #timers == 0, "re-parked both away windows immediately on workspace show")
    for _, m in ipairs(moves) do
        assert(m.duration == 0 and m.rect.x == 999 and m.rect.y == 799, "snapped straight to corner")
    end

    -- markUnparked forces a single away window to re-park on next arrange.
    Scroll.markUnparked(3)
    arrange()
    assert(#moves == 1 and moves[1].id == 3 and moves[1].duration == 0 and moves[1].rect.x == 999,
        "markUnparked re-parks window 3")

    -- repark re-parks an away window if macOS/its app moved it out of the corner.
    local frame3 = { x = 30, y = 30, w = 485, h = 780 }
    byID[3].frame = function() return frame3 end
    moves = {}
    Scroll.repark(byID[3])
    assert(#moves == 1 and moves[1].id == 3 and moves[1].rect.x == 999 and moves[1].rect.y == 799,
        "repark moves clamped window back to corner")
    frame3 = { x = 999, y = 799, w = 485, h = 780 }
    moves = {}
    Scroll.repark(byID[3])
    assert(#moves == 0, "repark skips window already in corner")
end

-- captureRetile scrolling right from a fullscreen column: the incoming column
-- stays away while capture is pending, and Border.focused is re-confirmed once
-- it's placed.
do
    local Border = package.loaded["hyprspoon.border"]
    local borderFocused = {}
    Border.focused = function(w) borderFocused[#borderFocused + 1] = w:id() end
    S.trees.ws1 = Scroll.build({ { L(1) }, { L(2) }, { L(3) } })
    focus(1)
    Scroll.toggleFullScreen(byID[1])
    arrange()
    for _, tm in ipairs(timers) do tm.fn() end
    timers = {}
    assert(Scroll.isAway(2), "2 starts away")

    captureOn = true
    S.ffmFocusedID = 2
    Util.focusHistory = { 2, 1 }
    Scroll.reveal(2)
    arrange()
    assert(Scroll.isAway(2), "2 stays away while captureRetile is pending")
    borderFocused = {}
    captured.apply(true)
    assert(not Scroll.isAway(2), "2 is back once placed")
    assert(borderFocused[#borderFocused] == 2, "Border.focused re-confirmed for incoming focused window")
    captureOn, captured = false, nil
    S.ffmFocusedID = nil
    Border.focused = nil
end

-- Trailing empty space clamping: deleting the last column (or shrinking it)
-- pulls the strip back so no empty space is left to the right while earlier
-- columns are hidden to the left.
do
    S.trees.ws1 = Scroll.build({ { L(1) }, { L(2) }, { L(3) } })
    focus(1)
    focus(3) -- view.x = 495 (showing 2 on left, 3 on right; 1 away left)
    assert(Scroll.signature("ws1") == "|scroll 495", "3rd column at right, got " .. Scroll.signature("ws1"))
    -- Delete column 3 (without openedFrom restore): view must pull back to 0
    -- so column 1 returns on the left and column 2 moves to the right half!
    local c = Scroll.columns(S.trees.ws1)
    table.remove(c, 3)
    S.trees.ws1 = Scroll.build(c)
    Util.focusHistory = { 2, 1 }
    arrange()
    assert(Scroll.signature("ws1") == "|scroll 0", "clamped to eliminate empty space right, got " .. Scroll.signature("ws1"))
    assert(appliedIDs() == "1,2" and rectOf(1).x == 10 and rectOf(2).x == 505,
        "1 returns on left, 2 moves to right half")

    -- Same with 4 columns -> delete 4th: view clamps from 990 to 495 (2 on left, 3 on right).
    S.trees.ws1 = Scroll.build({ { L(1) }, { L(2) }, { L(3) }, { L(4) } })
    focus(1)
    focus(4)
    assert(Scroll.signature("ws1") == "|scroll 990", "4th column at right")
    c = Scroll.columns(S.trees.ws1)
    table.remove(c, 4)
    S.trees.ws1 = Scroll.build(c)
    Util.focusHistory = { 3, 2, 1 }
    arrange()
    assert(Scroll.signature("ws1") == "|scroll 495", "4->3 clamps to 495, got " .. Scroll.signature("ws1"))
    assert(appliedIDs() == "2,3" and rectOf(2).x == 10 and rectOf(3).x == 505, "2 on left, 3 on right")

    -- Explicit center-column on column 1 is NOT overridden by clamping.
    focus(1)
    Scroll.center(byID[1])
    arrange()
    assert(rectOf(1).x > 100, "explicit center on first column is preserved")
end

-- Hanging detection: a partially off-edge column reports isHanging == true.
do
    S.trees.ws1 = Scroll.build({ { L(1) }, { L(2) }, { L(3) } })
    focus(1)
    Scroll.toggleFullScreen(byID[1])
    arrange()
    assert(not Scroll.isHanging(1), "fullscreen column wholly on display is not hanging")
    Scroll.focus(byID[1], "right")
    Util.focusHistory = { 2, 1 }
    arrange()
    assert(Scroll.isHanging(1) and not Scroll.isHanging(2), "fullscreen column hanging left reports isHanging")
    Scroll.toggleFullScreen(byID[1])
    arrange()
    assert(not Scroll.isHanging(1), "back wholly on display: not hanging")
end

-- Direct column jumps, moveColumnToIndex, and resetWindowHeight.
do
    S.trees.ws1 = Scroll.build({ { L(1), L(2) }, { L(3) }, { L(4) } })
    focus(1)
    Scroll.resize(leaves()[1], "ws1", 0, 20)
    arrange()
    assert(leaves()[1].windowHeight ~= nil, "custom height set")
    Scroll.resetWindowHeight(byID[1])
    arrange()
    assert(leaves()[1].windowHeight == nil and rectOf(1).h == 385 and rectOf(2).h == 385,
        "resetWindowHeight restores even heights")

    focused = {}
    Scroll.focusColumn(byID[1], 3)
    assert(focused[1] == 4, "focusColumn(3) jumps to column 3")
    Util.focusHistory = { 4, 1 }
    Scroll.moveColumnToIndex(byID[4], 1)
    assert(shape(S.trees.ws1) == "4,1+2,3", "moveColumnToIndex(1) moves column to index 1, got " .. shape(S.trees.ws1))
end

-- Screen-edge trigger zones for full-screen / full-width scrolling columns.
do
    local fresh = {}
    for id = 1, 3 do fresh[id] = { L(id) } end
    S.trees.ws1 = Scroll.build(fresh)
    S.maximized, S.filled = {}, {}
    local warped = 0
    local prevWarp = Util.warpToWindow
    Util.warpToWindow = function() warped = warped + 1 end

    -- Half-width columns (not full width): no edge zones.
    focus(1)
    assert(#Scroll.edgeZones() == 0, "half-width columns produce no edge zones")

    -- Full-width column 1 (toggleFullWidth): right edge only.
    Scroll.toggleFullWidth(byID[1])
    arrange()
    local zones = Scroll.edgeZones()
    assert(#zones == 1 and zones[1].side == "right" and zones[1].key == "ws1",
        "full-width first column exposes right edge only")
    focused = {}
    assert(Scroll.focusEdge("ws1", "right") == true, "focusEdge right focuses next column")
    assert(focused[1] == 2 and warped == 0, "focusEdge focuses col 2 without warping cursor")
    arrange()

    -- Column 2 with columnWidth = 1 (preset 1.0): both left and right edges.
    leaves()[2].columnWidth = 1
    focus(2)
    zones = Scroll.edgeZones()
    assert(#zones == 2 and zones[1].side == "left" and zones[2].side == "right",
        "middle full-width column exposes left and right edges")
    assert(Scroll.focusEdge("ws1", "left") == true and focused[#focused] == 1, "focusEdge left focuses col 1")
    arrange()

    -- Last column full width: left edge only.
    leaves()[3].columnWidth = 1
    focus(3)
    zones = Scroll.edgeZones()
    assert(#zones == 1 and zones[1].side == "left", "last full-width column exposes left edge only")
    assert(Scroll.focusEdge("ws1", "right") == false, "no column to the right of last column")

    -- With peek > gap, adjacent columns hang in view (not away), so no edge zones.
    S.cfg.scrolling.peek = 50
    focus(2)
    assert(#Scroll.edgeZones() == 0, "peek shows neighbours directly, so no edge zones")
    S.cfg.scrolling.peek = nil

    -- A full-screen window exposes both edges whatever its column's width, and stays full screen when left.
    leaves()[1].fullWidth, leaves()[2].columnWidth, leaves()[3].columnWidth = nil, nil, nil
    focus(2)
    Scroll.toggleFullScreen(byID[2])
    arrange()
    zones = Scroll.edgeZones()
    assert(#zones == 2, "full-screen window exposes both edges")
    assert(Scroll.focusEdge("ws1", "right") == true and focused[#focused] == 3, "focusEdge goes to col 3")
    assert(leaves()[2].fullScreen == true, "col 2 stays full screen after focusEdge")

    Util.warpToWindow = prevWarp
end

-- Expelling a window from a full-width column anchors the view to the source
-- column and scrolls just enough to show the expelled column (keeping the
-- source column partially visible on the left, not empty space on the right).
do
    S.trees.ws1 = Scroll.build({ { L(1), L(2), width = 1 } })
    leaves()[2].solo = { width = 0.5 }
    focus(2)
    assert(Scroll.signature("ws1") == "|scroll 0", "stacked full-width column starts at offset 0")
    Scroll.consumeOrExpel(byID[2], "right")
    arrange()
    assert(shape(S.trees.ws1) == "1,2", "expelled into its own column to the right")
    -- Area 980, gap 10: col 1 = 980 (start 0), col 2 = 485 (start 990).
    -- Minimal scroll to show col 2 is 990 + 485 - 980 = 495 (col 1 hanging left, col 2 on right).
    assert(Scroll.signature("ws1") == "|scroll 495",
        "expel scrolls just enough to reveal expelled column, got " .. Scroll.signature("ws1"))
    assert(rectOf(1) and rectOf(1).x == 10 - 495 and rectOf(2) and rectOf(2).x == 10 + 990 - 495,
        "source column stays half-visible on left while expelled column fills right")
end

-- Sizing a full-screen column takes it out of full screen.
do
    S.trees.ws1 = Scroll.build({ { L(1) }, { L(2) } })
    focus(1)
    Scroll.toggleFullScreen(byID[1])
    arrange()
    Scroll.cycleWidth(byID[1])
    arrange()
    assert(not leaves()[1].fullScreen and not Scroll.isFilling(1), "cycling the width leaves full screen")
end

-- Viewport offset persistence across live reload (stop + re-require).
do
    local store = {}
    hs.settings = {
        get = function(k) return store[k] end,
        set = function(k, v) store[k] = v end,
    }
    package.loaded["hyprspoon.tree"].bootTime = 123456
    S.trees.ws1 = Scroll.build({ { L(1) }, { L(2) }, { L(3) }, { L(4) } })
    focus(1)
    focus(4)
    assert(Scroll.viewOffset("ws1") == 990, "scrolled to 990 before reload")
    Scroll.stop()
    package.loaded["hyprspoon.scroll"] = nil
    Scroll = require("hyprspoon.scroll")
    assert(Scroll.viewOffset("ws1") == 990, "viewOffset restored across live reload")
    hs.settings = nil
    package.loaded["hyprspoon.tree"].bootTime = nil
end

print("Scroll tests passed")
