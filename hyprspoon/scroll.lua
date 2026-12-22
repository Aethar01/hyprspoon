-- hyprspoon/scroll.lua: niri's scrollable tiling (issue #18). Windows go in
-- columns side by side on a strip wider than the display, scrolled so the
-- focused column is fully on show. tests/scroll_bench.lua measures how
-- smoothly it scrolls.
--
-- Turned on per workspace with `scrolling` (hyprspoon/state.lua).
-- The workspace's BSP tree holds the columns: vertical splits separate
-- columns, left to right, and the tiles under a horizontal split are one
-- column's windows, top to bottom (M.columns reads a tree that way, and
-- M.build writes columns back as one). As in niri:
--   * a new window opens as a column right of the focused one, at
--     `width` (default-column-width);
--   * columns keep their own widths, cycled through `presets` or resized,
--     and a column can be made full width (maximize-column);
--   * a column's windows share its height, unless resized;
--   * focus left/right goes to the next column's window focused last,
--     up/down within the column; swap moves whole columns left and right
--     (move-column-left/right) and windows up and down in their column;
--     move left/right takes a window into the column beside it, or out
--     of its column into a new one (consume-or-expel-window-left/right);
--   * the view scrolls just enough to show the focused column, or centres
--     it (`center`: "never", "always" or "on-overflow"), and is kept
--     relative to the focused column, so columns opening or closing to its
--     left don't move it;
--   * closing a window just opened from another column goes back there, as
--     it was; otherwise the column to its right takes focus (left at the end).
--
-- macOS won't leave a window wholly off its display, so a column scrolled
-- out of sight is parked in the display's corner like a hidden workspace's
-- windows (Spaces.parkPoint). It slides to the display's edge first and
-- comes back in from it, so the scroll looks like one; parked, it's moved
-- at its own size, so scrolling only ever moves windows (one accessibility
-- call each step) and never resizes them. A column partly in view hangs over
-- the edge, unless another display is there.
--
-- Windows scrolled out of sight ("away") are not hidden in the Spaces
-- sense: they're still discovered, on their workspace's display, so they
-- stay in the layout. Rings, group bars and focus follows mouse leave them
-- out (see M.isAway), and focusing one (directionally, Cmd-Tab, the Dock)
-- scrolls it into view.

local M = {}
package.loaded["hyprspoon.scroll"] = M

local S = require("hyprspoon.state")
local Layouts = require("hyprspoon.layouts")

-- Required on first use: the modules that ask M.isAway are loaded (alone,
-- in the unit tests) without the layout around them.
local function lazy(name)
    return setmetatable({}, { __index = function(_, k) return require("hyprspoon." .. name)[k] end })
end
local Util = lazy("util")
local Tree = lazy("tree")
local Spaces = lazy("spaces")
local Layout = lazy("layout")
local Border = lazy("border")
local Discover = lazy("discover")
local Focus = lazy("focus")

local DEFAULTS = {
    -- (`workspaces`, which of them scroll, is read by hyprspoon/layouts.lua)
    width = 0.5,                    -- a new column's share of the area (default-column-width)
    presets = { 1 / 3, 1 / 2, 2 / 3 }, -- what cycleColumnWidth goes through (preset-column-widths)
    fill = false,                   -- columns of `width` share the area while they fit
    duration = 0.2,                 -- seconds a scroll takes; 0 snaps
    center = "never",               -- "never", "always" (or true) or "on-overflow"
    peek = 0,                       -- points kept at each side for the columns beside (niri's struts)
    moveConsumes = false,           -- move left/right is consume-or-expel, not move-column (not niri's)
    edgeToDisplay = true,           -- past the first or last column, the display that way (not niri's)
    centerSingle = false,           -- a column on its own is centred (always-center-single-column)
    ffmMaxScroll = nil,             -- focus follows mouse scrolls at most this share of the view
                                    -- (niri's max-scroll-amount; 0: only columns wholly in view)
    swipe = false,                  -- fingers on the trackpad that scroll the view sideways
    swipeSpan = 0.5,                -- share of the trackpad's width that scrolls a whole view
    wheel = { "alt" },              -- modifiers that make scrolling scroll the columns
                                    -- (niri's Mod+scroll); false for none
}

-- Tree key -> { x = scroll offset in points, focusID = the window focused
-- last, pointer = it, if focus follows mouse focused it, active = the
-- window the view was kept by last time and rel, the offset from its
-- column's start, pan = the offset a swipe holds the view at, openedFrom = { id, back, rel } while a
-- window just opened beside `back` is focused; and from the last layout:
-- cols, starts, widths, viewW, areaH, known = { [window id] = true } }.
local views = {}
-- Window id -> { key =, side = "left" | "right", parked = true once in the
-- corner, uuid = display UUID it was parked on, timer = the park after its
-- slide out }.
local away = {}
-- Tree key -> true when a workspace switch just made it active, so the next
-- arrange snaps off-screen columns straight to the corner without sliding.
local switching = {}
-- Window id -> true when the column is currently hanging partly over a
-- display edge (so hybrid app-hiding force-parks it instead of calling
-- app:hide(), which would clamp it back onto the display on unhide).
local hanging = {}

local VIEWS_KEY = "hyprspoon.scrollViews"
local viewsLoaded = false

local function saveViews()
    if not (hs and hs.settings and hs.settings.set and Tree.bootTime) then return end
    local out = {}
    for key, view in pairs(views) do
        if type(view.x) == "number" then
            out[key] = {
                x = view.x,
                focusID = view.focusID,
                active = view.active,
                rel = view.rel,
            }
        end
    end
    hs.settings.set(VIEWS_KEY, { boot = Tree.bootTime, views = out })
end

local function ensureViewsLoaded()
    if viewsLoaded then return end
    viewsLoaded = true
    if not (hs and hs.settings and hs.settings.get and Tree.bootTime) then return end
    local saved = hs.settings.get(VIEWS_KEY)
    if type(saved) ~= "table" or type(saved.boot) ~= "number"
       or math.abs(saved.boot - Tree.bootTime) >= 120 then
        return
    end
    for key, v in pairs(saved.views or {}) do
        if type(v) == "table" and type(v.x) == "number" and not views[key] then
            views[key] = { x = v.x, focusID = v.focusID, active = v.active, rel = v.rel }
        end
    end
end

-- The options, or the defaults when `scrolling` is off: a workspace can
-- still be switched to columns while running (hyprspoon/layouts.lua).
local function cfg()
    local c = S.cfg and S.cfg.scrolling
    -- Where it was while it was experimental.
    if not c then c = S.cfg and S.cfg.experimental and S.cfg.experimental.scrolling end
    if not c then return {} end
    return c == true and {} or c
end

local function opt(name)
    local v = cfg()[name]
    if v == nil then return DEFAULTS[name] end
    return v
end

-- Whether workspace `key` ("ws<n>") is laid out in columns, by its layout
-- (hyprspoon/layouts.lua).
function M.enabled(key)
    return key ~= nil and Layouts.of(key) == "scrolling"
end

-- ---------------------------------------------------------------------------
-- Columns in the tree (no Hammerspoon calls; see tests/scroll_test.lua)
-- ---------------------------------------------------------------------------

local function isLeaf(node)
    return node ~= nil and node.windowID ~= nil
end

-- A tree's columns, left to right: lists of leaves, top to bottom, with
-- the column's `width` (its own share, or nil) and `full` (full width).
-- Vertical splits separate columns; a part of the tree with none is one
-- column. Computed in a single O(N) pass.
function M.columns(tree)
    local cols = {}
    local function pushCol(leaves)
        leaves.width, leaves.full = leaves[1].columnWidth, leaves[1].fullWidth
        cols[#cols + 1] = leaves
    end
    -- Returns (hasVert, leaves) where `leaves` is populated only when not hasVert.
    local function walk(node)
        if not node then return false, nil end
        if isLeaf(node) then return false, { node } end
        if node.split == "vertical" then
            local hvA, lA = walk(node.a)
            if not hvA and lA then pushCol(lA) end
            local hvB, lB = walk(node.b)
            if not hvB and lB then pushCol(lB) end
            return true, nil
        end
        local hvA, lA = walk(node.a)
        local hvB, lB = walk(node.b)
        if not hvA and not hvB then
            if lA and lB then
                for i = 1, #lB do lA[#lA + 1] = lB[i] end
                return false, lA
            end
            return false, lA or lB
        end
        if not hvA and lA then pushCol(lA) end
        if not hvB and lB then pushCol(lB) end
        return true, nil
    end
    local hv, leaves = walk(tree)
    if not hv and leaves then pushCol(leaves) end
    return cols
end

-- Columns as a tree: each column a chain of horizontal splits, the columns
-- a chain of vertical ones, all even (so turning scrolling off leaves
-- equal tiles). Every leaf takes its column's width.
function M.build(cols)
    local function chain(items, split, i)
        if i == #items then return items[i] end
        return { split = split, ratio = 1 / (#items - i + 1), a = items[i], b = chain(items, split, i + 1) }
    end
    local nodes = {}
    for _, col in ipairs(cols) do
        if #col > 0 then
            for _, leaf in ipairs(col) do
                leaf.columnWidth, leaf.fullWidth = col.width, col.full or nil
            end
            nodes[#nodes + 1] = chain(col, "horizontal", 1)
        end
    end
    if #nodes == 0 then return nil end
    return chain(nodes, "vertical", 1)
end

local function leafHas(leaf, id)
    if leaf.windowID == id then return true end
    for _, m in ipairs(leaf.members or {}) do
        if m == id then return true end
    end
    return false
end

-- The column and place in it of the leaf holding window `id` (or of `id`
-- itself, a leaf).
local function locate(cols, id)
    for ci, col in ipairs(cols) do
        for wi, leaf in ipairs(col) do
            if leaf == id or (type(id) ~= "table" and leafHas(leaf, id)) then return ci, wi end
        end
    end
end
M.locate = locate

-- Tree `tree` with window `newID` in a new leaf beside target's: as a
-- column right of its column (or left), or above or below it in its column
-- ("top", "bottom"). The new column has the default width.
function M.insert(tree, targetID, newID, side)
    local cols = M.columns(tree)
    local ci, wi = locate(cols, targetID)
    if not ci then return tree, false end
    local leaf = Tree.leaf(newID)
    leaf.windowHeight = nil
    if side == "top" or side == "bottom" then
        local col = cols[ci]
        table.insert(col, side == "top" and wi or wi + 1, leaf)
    else
        table.insert(cols, side == "left" and ci or ci + 1, { leaf })
    end
    return M.build(cols), true
end

-- ---------------------------------------------------------------------------
-- The geometry (no Hammerspoon calls; see tests/scroll_test.lua)
-- ---------------------------------------------------------------------------

-- A share `p` of an area `areaW` wide as a column's width, counting the
-- gaps like niri: columns of a half (a third...) fit it exactly.
function M.px(p, areaW, gap)
    return math.max(1, math.floor((areaW + gap) * p - gap + 0.5))
end

function M.share(w, areaW, gap)
    return (w + gap) / (areaW + gap)
end

-- Columns' widths in points, from their own shares (`own[i]`, nil for
-- one that has none and takes `base`). With `fill`, while there are no
-- more columns than fit at `base`, those without a share of their own
-- share what the others leave, if that's at least `least` points each.
function M.widths(own, n, base, areaW, gap, fill, least)
    local widths, autos, used = {}, {}, (n - 1) * gap
    for i = 1, n do
        widths[i] = M.px(own[i] or base, areaW, gap)
        if own[i] then used = used + widths[i] else autos[#autos + 1] = i end
    end
    local few = n <= math.floor((areaW + gap) / (M.px(base, areaW, gap) + gap) + 1e-9)
    if fill and few and #autos > 0 then
        local each = math.floor((areaW - used) / #autos)
        if each >= (least or 1) then
            for _, i in ipairs(autos) do widths[i] = each end
            -- Rounding left over goes to the last, so they fit exactly.
            local last = autos[#autos]
            widths[last] = widths[last] + (areaW - used - each * #autos)
        end
    end
    return widths
end

-- A column's windows' heights in points, from their own shares of the
-- column (`own[i]`, nil to share what's left evenly, as niri's auto
-- height), `n` of them in `areaH` with gaps. Windows with no share of
-- their own get at least `least` each; with none, the rest scale to fill.
function M.heights(own, n, areaH, gap, least)
    if n <= 0 then return {} end
    local avail = math.max(n, areaH - (n - 1) * gap)
    least = math.min(least or 1, math.max(1, math.floor(avail / n)))
    local hs, autos, used = {}, {}, 0
    for i = 1, n do
        if own[i] then
            hs[i] = M.px(own[i], areaH, gap)
            used = used + hs[i]
        else
            autos[#autos + 1] = i
        end
    end
    local room = avail - least * #autos
    if used > 0 and (#autos == 0 or used > room) then
        local scale = math.max(0, #autos == 0 and avail or room) / used
        used = 0
        for i = 1, n do
            if hs[i] then
                hs[i] = math.max(1, math.floor(hs[i] * scale))
                used = used + hs[i]
            end
        end
    end
    if #autos > 0 then
        local each = math.max(1, math.floor((avail - used) / #autos))
        for _, i in ipairs(autos) do hs[i] = each end
        used = used + each * #autos
    end
    hs[n] = math.max(1, hs[n] + (avail - used))
    return hs
end

-- Each column's start along the strip, and the strip's length.
function M.strip(widths, gap)
    local starts, x = {}, 0
    for i, w in ipairs(widths) do
        starts[i] = x
        x = x + w + (i < #widths and gap or 0)
    end
    return starts, x
end

-- The scroll offset that shows column `index` from `x`, the way niri does:
-- with `center` "always" (or true) it's centred; "on-overflow" centres it
-- only when it and its neighbour towards the column focused before
-- (`prev`) don't fit the view together; otherwise ("never") the view
-- moves as little as it can to show all of it, and not at all if it's
-- already on show. A column wider than the view shows its start.
function M.viewport(starts, widths, viewW, x, index, center, prev)
    if not (index and starts[index]) then return x, false end
    local s, w = starts[index], widths[index]
    local mode = center == true and "always" or center or "never"
    if mode == "on-overflow" then
        mode = "never"
        if prev and prev ~= index and starts[prev] then
            local src = prev > index and index + 1 or index - 1
            local lo = math.min(s, starts[src])
            local hi = math.max(s + w, starts[src] + widths[src])
            if hi - lo > viewW then mode = "always" end
        end
    end
    if mode == "always" then return math.floor(s + w / 2 - viewW / 2 + 0.5), true end
    if s >= x - 1 and s + w <= x + viewW + 1 then return x, false end
    if w >= viewW then return s, false end
    if math.abs(x - s) <= math.abs((x + viewW) - (s + w)) then return s, false end
    return s + w - viewW, false
end

local function overlaps(a, b)
    return a.x < b.x + b.w and a.x + a.w > b.x and a.y < b.y + b.h and a.y + a.h > b.y
end

local function overlapsAny(rect, frames)
    for _, f in ipairs(frames) do
        if overlaps(rect, f) then return true end
    end
    return false
end

-- Where a column's rect goes on display frame `sf`, with `others` the other
-- displays' frames: "show" (wholly on it), "hang" (partly, over an edge with
-- no display beyond), or the side it's away on, "left" or "right". Only a
-- column reaching into the tiling area `area` (default `sf`) hangs: one
-- just into the outer gap would be a sliver at the edge (full-width
-- columns' neighbours are).
function M.classify(rect, sf, others, area)
    area = area or sf
    local right = rect.x + rect.w
    if rect.x >= sf.x - 1 and right <= sf.x + sf.w + 1 then return "show" end
    if right > area.x and rect.x < area.x + area.w and not overlapsAny(rect, others) then
        return "hang"
    end
    return rect.x + rect.w / 2 < sf.x + sf.w / 2 and "left" or "right"
end

-- The frame just over the display's `side` edge, a point of it still on
-- show (macOS's limit), at the column's size and height.
function M.edgeRect(rect, side, sf)
    local x = side == "left" and sf.x - rect.w + 1 or sf.x + sf.w - 1
    return { x = x, y = rect.y, w = rect.w, h = rect.h }
end

-- ---------------------------------------------------------------------------
-- Laying out
-- ---------------------------------------------------------------------------

local function settle(extra)
    S.settleUntil = math.max(S.settleUntil,
        hs.timer.secondsSinceEpoch() + Layout.BSP_SETTLE + (extra or 0))
end

local function cancelPark(a)
    if a and a.timer then
        a.timer:stop()
        a.timer = nil
    end
end

local function park(win, a, id)
    if away[id] ~= a or win:id() ~= id then return end
    a.timer = nil
    local uuid = Spaces.uuidForKey(a.key)
    if not uuid then return end
    local p = Spaces.parkPoint(uuid, a.size)
    if not p then return end
    a.parked = true
    a.uuid = uuid
    settle()
    Util.setFrame(win, { x = p.x, y = p.y, w = a.size.w, h = a.size.h }, 0)
end

-- Window `id`, at `rect` on the strip, scrolled out of sight on `side`.
local function sendAway(id, win, key, rect, side, sf, others, duration)
    local a = away[id]
    if a then
        a.side, a.size = side, { w = rect.w, h = rect.h }
        -- Parked on this display or on its way; else it had no window to move
        -- last time, or the workspace just came back / moved displays.
        if (a.parked and a.uuid == Spaces.uuidForKey(key)) or a.timer or not win then return end
        return park(win, a, id)
    end
    a = { key = key, side = side, size = { w = rect.w, h = rect.h } }
    away[id] = a
    Discover.cancelLayoutCheck(id)
    S.applied[id] = nil
    Border.forget(id)
    if not win then return end
    local edge = M.edgeRect(rect, side, sf)
    if duration > 0 and not overlapsAny(edge, others) then
        settle(duration)
        Util.setFrame(win, edge, duration)
        a.timer = hs.timer.doAfter(duration + 0.05, function() park(win, a, id) end)
    else
        park(win, a, id)
    end
end

-- The window of column `col` focused last (niri's active window in a
-- column), else a fullscreen window in it, else its first. With `valid`,
-- only windows in it.
local function activeIn(col, valid)
    for _, id in ipairs(Util.focusHistory) do
        for _, leaf in ipairs(col) do
            if leafHas(leaf, id) and (not valid or valid[leaf.windowID]) then return leaf end
        end
    end
    for _, leaf in ipairs(col) do
        if leaf.fullScreen and (not valid or valid[leaf.windowID]) then return leaf end
    end
    for _, leaf in ipairs(col) do
        if not valid or valid[leaf.windowID] then return leaf end
    end
end

-- The leaf filling the whole display for column `col`, or nil. A column is
-- full screen when its active window (the focused one if it belongs to
-- `col`, else `activeIn(col)`) has `fullScreen` set.
local function fullscreenLeaf(col, focusID)
    if #col == 1 then return col[1].fullScreen and col[1] or nil end
    if focusID then
        for _, leaf in ipairs(col) do
            if leafHas(leaf, focusID) then return leaf.fullScreen and leaf or nil end
        end
    end
    local act = activeIn(col)
    return act and act.fullScreen and act or nil
end

-- The column to show and the window focused in it: a window new to the
-- layout that macOS has focused (it may be focused before it's in the tree,
-- or laid out before macOS says so), else the one focused last here.
local function focusOf(cols, view, fresh, byID)
    if fresh then
        local win = Util.focusedWindow()
        local id = win and win:id()
        local ci = id and fresh[id] and locate(cols, id)
        if ci then return ci, id end
        local hid = Util.focusHistory and Util.focusHistory[1]
        ci = hid and fresh[hid] and locate(cols, hid)
        if ci then return ci, hid end
        if view.known and Layout.wasRecentlyCreated then
            for fid in pairs(fresh) do
                if Layout.wasRecentlyCreated(fid) then
                    local fw = byID and byID[fid]
                    local silent = fw and Util.rulesFor and Util.rulesFor(fw, true).silent
                    if not silent then
                        ci = locate(cols, fid)
                        if ci then return ci, fid end
                    end
                end
            end
        end
    end
    local ci = view.focusID and locate(cols, view.focusID)
    if ci then return ci, view.focusID end
    for _, id in ipairs(Util.focusHistory) do
        ci = locate(cols, id)
        if ci then return ci, id end
    end
end

-- Where the view goes with window `focusID` (column `ci`) focused: kept
-- where it was relative to the column it was kept by last time, or for a
-- window just opened that closed, back as it was before; then scrolled to
-- show column `ci`. Also returns what to keep the view by next time.
local function placeView(view, cols, starts, widths, viewW, ci, fsLeaves, fsOffset)
    local x = view.x or 0
    local prev = view.active and locate(cols, view.active)
    local r = view.restore
    if r and r.rel and ci and locate({ cols[ci] }, r.back) then
        x = starts[ci] + r.rel
    elseif prev and view.rel then
        x = starts[prev] + view.rel
    end
    -- Focus follows mouse only scrolls as far as it must, centred or not:
    -- centring would move the window from under the pointer.
    local center = opt("center")
    if #cols == 1 and opt("centerSingle") then center = "always" end
    if view.pointer and view.pointer == view.focusID then center = "never" end
    if view.pan then return view.pan, prev end
    local centered = view.centered and view.centered == view.focusID and view.centeredCols == #cols
    if not centered then view.centered, view.centeredCols = nil, nil end
    if ci and fsLeaves and fsLeaves[ci] then
        x = starts[ci] + (fsOffset or 0)
    else
        local didCenter = false
        if ci then x, didCenter = M.viewport(starts, widths, viewW, x, ci, center, prev) end
        -- Don't leave empty trailing space past the ends of the strip when
        -- columns were closed or shrunk (unless intentionally centred).
        if not didCenter and not centered and #starts > 0 then
            local total = starts[#starts] + widths[#widths]
            local maxX = math.max(0, total - viewW)
            x = math.max(0, math.min(x, maxX))
        end
    end
    return x, prev
end

-- Lays tree `key` out in columns within `area` on `screen`, in place of
-- Layout.applyTree. `byID` and `full` are as applyTree's.
function M.arrange(key, tree, area, screen, byID, full)
    ensureViewsLoaded()
    local cols = M.columns(tree)
    local view = views[key] or { x = 0 }
    views[key] = view

    -- Migrate any workspace-level maximized/filled state into the strip.
    if S.maximized and S.maximized[key] then
        if S.filled and S.filled[key] then
            local mci, mwi = locate(cols, S.maximized[key])
            if mci then cols[mci][mwi].fullScreen = true end
        end
        S.maximized[key] = nil
        if S.filled then S.filled[key] = nil end
        full = nil
    end

    local gap = S.cfg.tiling.innerGap
    -- Columns are sized and scrolled within `view`, narrower than the area
    -- by `peek` at each side, where the columns beside it show.
    local peek = math.max(0, math.min(opt("peek"), math.floor((area.w - S.cfg.minWidth) / 2)))
    local inner = { x = area.x + peek, y = area.y, w = area.w - 2 * peek, h = area.h }
    local sf = screen:fullFrame()
    local df = screen.frame and screen:frame() or sf
    local fsOffset = inner.x - df.x

    local known, fresh = {}, nil
    for _, col in ipairs(cols) do
        for _, leaf in ipairs(col) do
            local id = leaf.windowID
            known[id] = true
            if not (view.known or {})[id] then
                fresh = fresh or {}
                fresh[id] = true
            end
        end
    end
    local ci, focusID = focusOf(cols, view, fresh, byID)

    local prevFS = view.fsLeaves
    local fsLeaves = {}
    local own = {}
    for i, col in ipairs(cols) do
        local fs = fullscreenLeaf(col, focusID)
        fsLeaves[i] = fs
        own[i] = fs and M.share(df.w, inner.w, gap) or (col.full and 1 or col.width)
    end
    local widths = M.widths(own, #cols, opt("width"), inner.w, gap, opt("fill"), S.cfg.minWidth)
    for i, fs in pairs(fsLeaves) do
        if fs then widths[i] = df.w end
    end
    local starts = M.strip(widths, gap)

    local x, prev = placeView(view, cols, starts, widths, inner.w, ci, fsLeaves, fsOffset)
    -- How far the view moves: what was out of sight comes in by as much.
    local shift = x - (view.x or x)
    -- A window opened from the column focused before, focused in a new
    -- column: closing it goes back there (activate_prev_column_on_removal).
    if focusID and fresh and fresh[focusID] and prev and ci == prev + 1 and #cols[ci] == 1 then
        view.openedFrom = { id = focusID, back = view.active, rel = view.rel }
    elseif view.openedFrom and focusID ~= view.openedFrom.id then
        view.openedFrom = nil
    end
    local r = view.restore
    if r and (not locate(cols, r.gone) or not (ci and locate({ cols[ci] }, r.back))) then
        view.restore = nil
    end
    view.x = x
    view.focusID, view.active = focusID, focusID
    view.rel = ci and x - starts[ci] or nil
    view.cols, view.starts, view.widths, view.viewW, view.areaH = cols, starts, widths, inner.w, area.h
    view.fsLeaves, view.fsOffset = fsLeaves, fsOffset
    view.known = known
    view.last = { area = area, screen = screen, byID = byID, full = full }

    local fsChanged = false
    if prevFS then
        local prevIDs, curIDs = {}, {}
        for _, l in pairs(prevFS) do prevIDs[l.windowID] = true end
        for _, l in pairs(fsLeaves) do curIDs[l.windowID] = true end
        for id in pairs(prevIDs) do if not curIDs[id] then fsChanged = true break end end
        if not fsChanged then
            for id in pairs(curIDs) do if not prevIDs[id] then fsChanged = true break end end
        end
    elseif next(fsLeaves) ~= nil then
        fsChanged = true
    end

    local others = {}
    for _, s in ipairs(hs.screen.allScreens()) do
        if s:getUUID() ~= screen:getUUID() then others[#others + 1] = s:fullFrame() end
    end
    local snap = switching[key]
    local anyUnhiding = false
    local waitingUnhide = false
    if Spaces.isUnhiding then
        for _, col in ipairs(cols) do
            for _, leaf in ipairs(col) do
                if Spaces.isUnhiding(leaf.windowID) then
                    anyUnhiding = true
                    if not byID[leaf.windowID] then waitingUnhide = true end
                end
            end
        end
    end
    if not waitingUnhide then switching[key] = nil end
    local duration = (S.instantLayout or S.dragState or view.pan or snap or anyUnhiding) and 0 or opt("duration")
    -- Every step of a scroll fires windowMoved too.
    settle(duration)

    -- Each tile: its leaf, rect on the strip, and where that is.
    local least = S.cfg.minHeight
    local tiles = {}
    local colWeights = {}
    for i, col in ipairs(cols) do
        local fs = fsLeaves[i]
        if fs then
            local colRect = hs.geometry.rect(inner.x + starts[i] - x, df.y, df.w, df.h)
            local where = M.classify(colRect, sf, others, area)
            local visible = where == "show" or where == "hang"
            local off = where == "left" and "left" or "right"
            for _, leaf in ipairs(col) do
                local show = visible and leaf == fs
                tiles[#tiles + 1] = { leaf = leaf, id = leaf.windowID, rect = colRect,
                    show = show, side = show and where or off, snap = leaf ~= fs }
            end
        else
            local colRect = hs.geometry.rect(inner.x + starts[i] - x, area.y, widths[i], area.h)
            local where = M.classify(colRect, sf, others, area)
            for k in pairs(colWeights) do colWeights[k] = nil end
            if #col > 1 then
                for j, leaf in ipairs(col) do colWeights[j] = leaf.windowHeight end
            end
            local heights = M.heights(colWeights, #col, area.h, gap, least)
            local y = area.y
            for j, leaf in ipairs(col) do
                local rect = hs.geometry.rect(colRect.x, y, colRect.w, heights[j])
                y = y + heights[j] + gap
                tiles[#tiles + 1] = { leaf = leaf, id = leaf.windowID, rect = rect,
                    show = where == "show" or where == "hang", side = where }
            end
        end
    end

    -- Moves the windows there, easing over `d` seconds.
    local function place(d)
        local seen, came, cameIDs = {}, false, nil
        for _, t in ipairs(tiles) do
            local leaf, id, rect = t.leaf, t.id, t.rect
            seen[id] = true
            hanging[id] = (t.show and t.side == "hang") or nil
            if t.show then
                local a = away[id]
                local opts = { duration = d }
                if a then
                    cancelPark(a)
                    away[id] = nil
                    came = true
                    cameIDs = cameIDs or {}
                    cameIDs[id] = true
                    local edge = M.edgeRect(rect, a.side, sf)
                    if d > 0 and not overlapsAny(edge, others) then opts.dx = edge.x - rect.x end
                end
                Layout.applyTree(leaf, rect, byID, full, opts)
            else
                -- Kept for directional focus and swaps, which go by tile rects.
                leaf.rect, leaf.windowRect, leaf.fullRect, leaf.pseudoRect = rect, rect, nil, nil
                sendAway(id, byID[id], key, rect, t.side, sf, others, t.snap and 0 or d)
            end
        end
        for id, a in pairs(away) do
            if a.key == key and not seen[id] then
                cancelPark(a)
                away[id] = nil
            end
        end
        if view.known then
            for id in pairs(hanging) do
                if not seen[id] and not view.known[id] then hanging[id] = nil end
            end
        end
        if came or fsChanged then
            Border.sync()
            local fid = S.ffmFocusedID or view.focusID
            local fwin = fid and Util.winByID[fid]
            if fwin and Border.focused and ((cameIDs and cameIDs[fid]) or fsChanged) then
                Border.focused(fwin)
            end
        end
    end

    -- With experimental.captureRetile, pictures of the columns scroll
    -- instead, those going out of sight off the display's edge, and those
    -- coming into it in from there; the windows move once they're up.
    local took = Layout.captureRetile(key, screen, byID, duration > 0, function()
        local plan = {}
        for _, t in ipairs(tiles) do
            local leaf, id, rect = t.leaf, t.id, t.rect
            if t.show then
                Layout.applyTree(leaf, rect, {}, full)
            else
                leaf.rect, leaf.windowRect, leaf.fullRect, leaf.pseudoRect = rect, rect, nil, nil
            end
            local to = leaf.windowRect or rect
            local p = { id = id, win = byID[id], to = to }
            local a = away[id]
            if a then
                -- From where it was on the strip; at least out of sight.
                local from = { x = to.x + shift, y = to.y, w = to.w, h = to.h }
                if t.show and overlaps(from, sf) then from = M.edgeRect(to, a.side, sf) end
                p.away, p.from = true, from
            end
            plan[#plan + 1] = p
        end
        return plan
    end, function(up)
        place(up and 0 or duration)
    end)
    if not took then place(duration) end
end

-- What changes the layout besides the windows and the area, for
-- tileNow's unchanged-screen shortcut.
function M.signature(key)
    ensureViewsLoaded()
    local view = views[key]
    return view and string.format("|scroll %.0f", view.x) or ""
end

local function retile(key)
    if S.applyingLayout then
        Layout.scheduleRetile(true, true)
    else
        Layout.tileNow(false, Tree.keyUUID(key))
    end
end

-- ---------------------------------------------------------------------------
-- Following focus
-- ---------------------------------------------------------------------------

-- Focus went to `id`: scroll its column into view. Returns true if it
-- triggered a retile pass.
function M.reveal(id)
    if not S.tilingEnabled or not id then return false end
    local _, _, key = Tree.findByID(id)
    if not key or not M.enabled(key) then return false end
    local view = views[key]
    if not view or not view.cols then return false end
    view.focusID = id
    local f = S.ffmFocus
    view.pointer = f and f.id == id and hs.timer.secondsSinceEpoch() - f.time < 2 and id or nil
    local ci = locate(view.cols, id)
    if ci then
        local curFS = view.fsLeaves and view.fsLeaves[ci]
        local nextFS = fullscreenLeaf(view.cols[ci], id)
        if curFS == nextFS then
            local x = placeView(view, view.cols, view.starts, view.widths, view.viewW, ci, view.fsLeaves, view.fsOffset)
            if math.abs(x - view.x) < 1 and not away[id] then
                view.active, view.rel = id, x - view.starts[ci]
                if view.openedFrom and view.openedFrom.id ~= id then view.openedFrom = nil end
                return false
            end
        end
    end
    retile(key)
    return true
end

-- Whether window `id` is scrolled out of sight (or on its way out).
function M.isAway(id)
    return away[id] ~= nil
end

-- Whether window `id` is hanging partly past a display edge.
function M.isHanging(id)
    return hanging[id] == true
end

-- Whether window `id` is filling the whole display as a fullscreen scrolling
-- column (no border ring or group bar).
function M.isFilling(id)
    if not S.tilingEnabled or not id then return false end
    local _, leaf, key = Tree.findByID(id)
    if not leaf or leaf.windowID ~= id or not leaf.fullScreen or not M.enabled(key) then
        return false
    end
    local view = views[key]
    if view and view.fsLeaves and view.cols then
        local ci = locate(view.cols, leaf)
        if ci then return view.fsLeaves[ci] == leaf end
    end
    local cols = S.trees[key] and M.columns(S.trees[key])
    local ci = cols and locate(cols, leaf)
    return ci ~= nil and fullscreenLeaf(cols[ci], view and view.focusID) == leaf
end

-- Clears parked status for an away window that Spaces unparked or unhid, so
-- the next arrange re-parks it cleanly at the display's corner.
function M.markUnparked(id)
    local a = id and away[id]
    if not a then return end
    cancelPark(a)
    a.parked = nil
end

-- Called when workspace `key` becomes active (or displays change): any
-- scrolled-away windows must be re-verified and parked immediately without
-- sliding across the screen. Returns how many there are.
function M.onWorkspaceShow(key)
    if not key then return 0 end
    local count = 0
    for _, a in pairs(away) do
        if a.key == key then
            cancelPark(a)
            a.parked = nil
            count = count + 1
        end
    end
    if M.enabled(key) and S.trees and S.trees[key] then
        switching[key] = true
    end
    return count
end

-- Re-parks a scrolled-away window if macOS or its app moved it out of the
-- corner (analogous to Spaces.place(win, true) for hidden workspaces).
function M.repark(win)
    local id = win and win:id()
    local a = id and away[id]
    if not a or not a.parked or a.timer then return end
    local uuid = Spaces.uuidForKey(a.key)
    if not uuid then return end
    local f = win:frame()
    if not f then return end
    local p = Spaces.parkPoint(uuid, a.size)
    if not p then return end
    if Spaces.isInCorner then
        if Spaces.isInCorner(f, p, uuid) then return end
    elseif math.abs(f.x - p.x) <= 4 and math.abs(f.y - p.y) <= 4 then
        return
    end
    park(win, a, id)
end

-- The display a window scrolled out of sight belongs on, whatever its
-- frame says.
function M.awayUUID(id)
    local a = away[id]
    return a and Spaces.uuidForKey(a.key)
end

-- Current horizontal scroll offset of workspace `key` ("ws<n>"), in points.
function M.viewOffset(key)
    ensureViewsLoaded()
    local view = key and views[key]
    return view and view.x or 0
end

local commit -- forward declaration for M.reorderWindow

-- Reorders the column holding `fromID` before or after the column holding
-- `targetID` (`side` "left" or "right"), used by overview drag-and-drop.
function M.reorderWindow(key, fromID, targetID, side)
    if not key or not fromID or not targetID or fromID == targetID or not M.enabled(key) then return false end
    local tree = S.trees[key]
    if not tree then return false end
    local cols = M.columns(tree)
    local fci = locate(cols, fromID)
    local tci = locate(cols, targetID)
    if not fci or not tci or fci == tci then return false end
    local col = table.remove(cols, fci)
    if fci < tci then tci = tci - 1 end
    table.insert(cols, side == "right" and (tci + 1) or tci, col)
    local prevInstant = S.instantLayout
    S.instantLayout = true
    commit(key, cols)
    S.instantLayout = prevInstant
    return true
end

-- Window `goneID`, focused, is closing (or leaving) workspace `key`, whose
-- tree was `tree`: the window to focus instead, of those in `valid`. The
-- one it was opened from, if it was just opened in a column of its own
-- (and the view goes back as it was then); else the next window in its
-- column; else the column to its right; else the one to its left.
function M.afterClose(key, tree, goneID, valid)
    if not M.enabled(key) then return nil end
    local cols = M.columns(tree)
    local ci, wi = locate(cols, goneID)
    if not ci then return nil end
    local view = views[key] or {}
    local o = view.openedFrom
    local pick
    if o and o.id == goneID and valid[o.back] then
        pick = o.back
        view.restore = { back = o.back, rel = o.rel, gone = goneID }
    else
        local col = cols[ci]
        for _, leaf in ipairs({ col[wi + 1] or false, col[wi - 1] or false }) do
            if leaf and valid[leaf.windowID] then pick = leaf.windowID break end
        end
        for _, c in ipairs({ cols[ci + 1] or false, cols[ci - 1] or false }) do
            local leaf = not pick and c and activeIn(c, valid)
            if leaf then pick = leaf.windowID end
        end
    end
    view.openedFrom = nil
    if pick and views[key] then view.focusID = pick end
    return pick
end

-- ---------------------------------------------------------------------------
-- Actions
-- ---------------------------------------------------------------------------

-- The focused window's workspace, columns, column and place in it, and leaf,
-- if it's a tile of a workspace laid out in columns.
local function context(win)
    if not win or not S.tilingEnabled then return nil end
    local id = win:id()
    local _, leaf, key = Tree.findByID(id)
    if not leaf or not M.enabled(key) then return nil end
    local cols = M.columns(S.trees[key])
    local ci, wi = locate(cols, leaf)
    if not ci then return nil end
    return key, cols, ci, wi, leaf
end

-- The columns `cols` become workspace `key`'s tree.
commit = function(key, cols)
    S.trees[key] = M.build(cols)
    S.keyIndex = {}
    Tree.saveTrees()
    Layout.tileNow(false, Tree.keyUUID(key))
end

local function focusLeaf(key, leaf, noWarp)
    local win = leaf and Util.winByID[leaf.windowID]
    if not win then return false end
    local wasAway = away[leaf.windowID] ~= nil
    local view = views[key]
    if view then
        view.focusID = leaf.windowID
        view.pointer = nil
    end
    Border.focusing(win)
    Layout.tileNow(false, Tree.keyUUID(key))
    Focus.focus(win)
    if wasAway and Util.raiseWindow then Util.raiseWindow(win) end
    if not noWarp then Util.warpToWindow(win) end
    return true
end

local STEP = { left = -1, up = -1, right = 1, down = 1 }

-- Nothing that way: false hands over to the display that way
-- (`edgeToDisplay`), true stops there, as niri does.
local function atEnd()
    return not opt("edgeToDisplay")
end

-- Window `leaf` joins a column, leaving column `from`: alone in it, it
-- remembers that column's width for when it leaves again.
local function joining(leaf, from)
    leaf.windowHeight = nil
    if leaf.fullScreen then
        leaf.fullScreen = nil
        Border.sync()
    end
    if #from == 1 then leaf.solo = { width = from.width, full = from.full } end
end

-- Window `leaf` leaves column `from` for a column of its own: at the width
-- it had before it joined, else as wide as `from`.
local function leaving(leaf, from)
    leaf.windowHeight = nil
    local solo = leaf.solo
    leaf.solo = nil
    if solo then return { leaf, width = solo.width, full = solo.full } end
    return { leaf, width = from.width, full = from.full }
end

-- focus(direction): left and right go to the column beside the focused
-- one, to its window focused last (focus-column-left/right); up and down
-- to the window above or below in the column (focus-window-up/down).
-- False when there's none that way.
function M.focus(win, direction)
    local key, cols, ci, wi = context(win)
    if not key then return false end
    local d = STEP[direction]
    local target
    if direction == "left" or direction == "right" then
        target = cols[ci + d] and activeIn(cols[ci + d])
    else
        target = cols[ci][wi + d]
    end
    if not target then return atEnd() end
    return focusLeaf(key, target)
end

-- Moves the window up or down its column (move-window-up/down).
local function moveInColumn(win, key, cols, ci, wi, d)
    local col = cols[ci]
    if not col[wi + d] then return atEnd() end
    col[wi], col[wi + d] = col[wi + d], col[wi]
    commit(key, cols)
    Focus.focus(win)
    return true
end

-- The focused column past the one beside it, "left" or "right"
-- (move-column-left/right).
function M.moveColumn(win, direction)
    local key, cols, ci = context(win)
    if not key then return false end
    local d = STEP[direction]
    if not d or direction == "up" or direction == "down" then return false end
    if not cols[ci + d] then return atEnd() end
    cols[ci], cols[ci + d] = cols[ci + d], cols[ci]
    commit(key, cols)
    Focus.focus(win)
    Util.warpToWindow(win)
    return true
end

-- move(direction): left and right move the focused column past the one
-- beside it (M.moveColumn), or with `moveConsumes` take the window into
-- that column or out of its own (M.consumeOrExpel); up and down move the
-- window within its column (move-window-up/down). False when there's
-- nothing that way, to go on to the display that way.
function M.move(win, direction)
    local key, cols, ci, wi = context(win)
    if not key then return false end
    local d = STEP[direction]
    if direction == "up" or direction == "down" then return moveInColumn(win, key, cols, ci, wi, d) end
    if opt("moveConsumes") then return M.consumeOrExpel(win, direction) end
    if not cols[ci + d] then return atEnd() end
    cols[ci], cols[ci + d] = cols[ci + d], cols[ci]
    commit(key, cols)
    Focus.focus(win)
    Util.warpToWindow(win)
    return true
end

-- swap(direction): left and right swap the window with the column
-- beside it's window focused last, the columns keeping their widths
-- (swap-window-left/right); up and down are as move.
function M.swap(win, direction)
    local key, cols, ci, wi, leaf = context(win)
    if not key then return false end
    local d = STEP[direction]
    if direction == "up" or direction == "down" then return moveInColumn(win, key, cols, ci, wi, d) end
    local other = cols[ci + d]
    if not other then return atEnd() end
    local _, owi = locate({ other }, activeIn(other))
    cols[ci][wi], other[owi] = other[owi], leaf
    leaf.windowHeight, cols[ci][wi].windowHeight = nil, nil
    commit(key, cols)
    Focus.focus(win)
    Util.warpToWindow(win)
    return true
end

-- Takes the window into the column `direction` ("left" or "right"), at its
-- bottom, or when it shares its column, out into a new column of its own
-- that way, at the width it had before it joined, else as wide as the one
-- it left (consume-or-expel-window-left/right).
function M.consumeOrExpel(win, direction)
    if not STEP[direction] then return false end
    local key, cols, ci, wi, leaf = context(win)
    if not key then return false end
    local col = cols[ci]
    if #col > 1 then
        table.remove(col, wi)
        table.insert(cols, direction == "left" and ci or ci + 1, leaving(leaf, col))
        -- Keep the viewport anchored to the column it left so M.viewport
        -- scrolls just enough to bring the expelled column into view instead
        -- of snapping the expelled column to the left edge with empty space.
        local view = views[key]
        if view and view.active == leaf.windowID and col[1] then
            view.active = col[1].windowID
        end
    else
        local target = cols[ci + STEP[direction]]
        if not target then return atEnd() end
        joining(leaf, col)
        target[#target + 1] = leaf
        table.remove(cols, ci)
    end
    commit(key, cols)
    Focus.focus(win)
    Util.warpToWindow(win)
    return true
end

-- The first window of the column to the right joins the focused column,
-- at its bottom (consume-window-into-column).
function M.consume(win)
    local key, cols, ci = context(win)
    local nextCol = key and cols[ci + 1]
    if not nextCol then return end
    joining(nextCol[1], nextCol)
    local leaf = table.remove(nextCol, 1)
    table.insert(cols[ci], leaf)
    if #nextCol == 0 then table.remove(cols, ci + 1) end
    commit(key, cols)
end

-- The focused window leaves its column for a new one to its right, as
-- wide (expel-window-from-column).
function M.expel(win)
    local key, cols, ci, wi, leaf = context(win)
    if not key or #cols[ci] < 2 then return end
    table.remove(cols[ci], wi)
    table.insert(cols, ci + 1, leaving(leaf, cols[ci]))
    local view = views[key]
    if view and view.active == leaf.windowID and cols[ci][1] then
        view.active = cols[ci][1].windowID
    end
    commit(key, cols)
    Focus.focus(win)
end

-- The first or last column takes focus (focus-column-first/last).
function M.focusEnd(win, last)
    local key, cols = context(win)
    if not key then return end
    focusLeaf(key, activeIn(cols[last and #cols or 1]))
end

-- The focused column goes first or last (move-column-to-first/last).
function M.moveToEnd(win, last)
    local key, cols, ci = context(win)
    if not key then return end
    local col = table.remove(cols, ci)
    table.insert(cols, last and #cols + 1 or 1, col)
    commit(key, cols)
    Focus.focus(win)
end

-- Focus column `index` (1-indexed, clamped to the strip).
function M.focusColumn(win, index)
    local key, cols = context(win)
    index = tonumber(index)
    if not key or not index or #cols == 0 then return end
    local target = math.max(1, math.min(#cols, math.floor(index)))
    focusLeaf(key, activeIn(cols[target]))
end

-- Move the focused column to 1-indexed position `index` (clamped).
function M.moveColumnToIndex(win, index)
    local key, cols, ci = context(win)
    index = tonumber(index)
    if not key or not index or #cols == 0 then return end
    local target = math.max(1, math.min(#cols, math.floor(index)))
    if target == ci then return end
    local col = table.remove(cols, ci)
    table.insert(cols, target, col)
    commit(key, cols)
    Focus.focus(win)
    Util.warpToWindow(win)
end

-- Resets the focused window's custom height in a stacked column back to auto
-- (niri's reset-window-height).
function M.resetWindowHeight(win)
    local key, _, _, _, leaf = context(win)
    if not key or not leaf.windowHeight then return end
    leaf.windowHeight = nil
    Tree.saveTrees()
    Layout.tileNow(false, Tree.keyUUID(key))
end

-- Centres the focused column in the view (center-column).
function M.center(win)
    local key, _, _, _, leaf = context(win)
    local view = key and views[key]
    local ci = view and view.cols and locate(view.cols, leaf)
    if not ci then return end
    if view.fsLeaves and view.fsLeaves[ci] then
        view.x = view.starts[ci] + (view.fsOffset or 0)
    else
        view.x = math.floor(view.starts[ci] + view.widths[ci] / 2 - view.viewW / 2 + 0.5)
    end
    view.active, view.rel = leaf.windowID, view.x - view.starts[ci]
    view.centered, view.centeredCols = leaf.windowID, #view.cols
    Layout.tileNow(false, Tree.keyUUID(key))
end

-- Centres the columns wholly in view, together (center-visible-columns).
function M.centerVisible(win)
    local key, _, _, _, leaf = context(win)
    local view = key and views[key]
    local ci = view and view.cols and locate(view.cols, leaf)
    if not ci then return end
    if view.fsLeaves and view.fsLeaves[ci] then
        view.x = view.starts[ci] + (view.fsOffset or 0)
    else
        local lo, hi
        for j, s in ipairs(view.starts) do
            local e = s + view.widths[j]
            if j == ci or (s >= view.x - 1 and e <= view.x + view.viewW + 1) then
                lo, hi = math.min(lo or s, s), math.max(hi or e, e)
            end
        end
        view.x = math.floor((lo + hi) / 2 - view.viewW / 2 + 0.5)
    end
    view.active, view.rel = leaf.windowID, view.x - view.starts[ci]
    view.centered, view.centeredCols = leaf.windowID, #view.cols
    Layout.tileNow(false, Tree.keyUUID(key))
end

-- Sets column `col` of workspace `key` to share `p` of the area (clamped to
-- minWidth and the whole area), not full width, and lays it out again.
local function setWidth(key, col, p)
    local view = views[key]
    if not view then return end
    local gap = S.cfg.tiling.innerGap
    local least = math.min(1, M.share(S.cfg.minWidth, view.viewW, gap))
    p = math.max(least, math.min(1, p))
    local wasFull = false
    for _, leaf in ipairs(col) do
        wasFull = wasFull or leaf.fullScreen == true
        leaf.columnWidth, leaf.fullWidth, leaf.fullScreen = p, nil, nil
    end
    if wasFull then Border.sync() end
    Tree.saveTrees()
    Layout.tileNow(false, Tree.keyUUID(key))
end

-- The share of the area column `ci` of workspace `key` has now (filled,
-- full width or not), or nil before it's been laid out.
local function shareNow(key, leaf)
    local view = views[key]
    local ci = view and view.cols and locate(view.cols, leaf)
    if not ci then return nil end
    return M.share(view.widths[ci], view.viewW, S.cfg.tiling.innerGap)
end

-- The focused column's width to the next of `presets`, or with `back` the
-- one before, wrapping round (switch-preset-column-width[-back]).
function M.cycleWidth(win, back)
    local key, cols, ci, _, leaf = context(win)
    if not key then return end
    local current = shareNow(key, leaf) or cols[ci].width or opt("width")
    local presets = opt("presets")
    if type(presets) ~= "table" or #presets == 0 then return end
    local pick = back and presets[#presets] or presets[1]
    if back then
        for i = #presets, 1, -1 do
            if presets[i] < current - 0.01 then pick = presets[i] break end
        end
    else
        for _, p in ipairs(presets) do
            if p > current + 0.01 then pick = p break end
        end
    end
    setWidth(key, cols[ci], pick)
end

-- The focused column fills the area, or goes back to its width
-- (maximize-column). Switching from full screen exits full screen into full
-- width. False if the window isn't in a column.
function M.toggleFullWidth(win)
    local key, cols, ci, _, leaf = context(win)
    if not key then return false end
    if leaf.fullScreen then
        leaf.fullScreen = nil
        for _, l in ipairs(cols[ci]) do l.fullWidth = true end
        Border.sync()
    else
        local full = not cols[ci].full
        for _, l in ipairs(cols[ci]) do l.fullWidth = full or nil end
    end
    Tree.saveTrees()
    Layout.tileNow(false, Tree.keyUUID(key))
    return true
end

-- The focused window fills the whole display on the strip (gaps and all),
-- or goes back to its column's width (niri's fullscreen-window). Scrolling
-- to another column keeps this one full screen. False if the window isn't
-- in a column.
function M.toggleFullScreen(win)
    local key, _, _, _, leaf = context(win)
    if not key then return false end
    leaf.fullScreen = (not leaf.fullScreen) or nil
    if S.maximized and S.maximized[key] then
        S.maximized[key] = nil
        if S.filled then S.filled[key] = nil end
    end
    Tree.saveTrees()
    Border.sync()
    Layout.tileNow(false, Tree.keyUUID(key))
    return true
end

-- The focused column takes the width the other columns wholly in view
-- leave (expand-column-to-available-width), and they stay in view.
function M.expand(win)
    local key, _, _, _, leaf = context(win)
    local view = key and views[key]
    local ci = view and view.cols and locate(view.cols, leaf)
    if not ci then return end
    local gap = S.cfg.tiling.innerGap
    local used, first = 0, ci
    for j, s in ipairs(view.starts) do
        local w = view.widths[j]
        if j ~= ci and s >= view.x - 1 and s + w <= view.x + view.viewW + 1 then
            used = used + w + gap
            if j < first then first = j end
        end
    end
    local w = view.viewW - used
    if w <= view.widths[ci] then return end
    view.active, view.rel = leaf.windowID, view.starts[first] - view.starts[ci]
    setWidth(key, view.cols[ci], M.share(w, view.viewW, gap))
end

-- Keyboard resize: column `leaf` of workspace `key` grows by `xPct` percent
-- of the area's width, and its window by `yPct` percent of the column's
-- height if it shares the column (niri's set-column-width "+10%" and
-- set-window-height "+10%"). Shrinks if negative.
function M.resize(leaf, key, xPct, yPct)
    local view = views[key]
    if not (view and view.cols) then return end
    local ci, wi = locate(view.cols, leaf)
    if not ci then return end
    local col = view.cols[ci]
    if view.fsLeaves and view.fsLeaves[ci] == leaf then return end
    if yPct and yPct ~= 0 and #col > 1 and leaf.rect then
        local gap = S.cfg.tiling.innerGap
        local now = M.share(leaf.rect.h, view.areaH, gap)
        local least = math.min(1, M.share(S.cfg.minHeight, view.areaH, gap))
        col[wi].windowHeight = math.max(least, math.min(1, now + yPct / 100))
        if not xPct or xPct == 0 then
            Tree.saveTrees()
            Layout.tileNow(false, Tree.keyUUID(key))
        end
    end
    if xPct and xPct ~= 0 then
        setWidth(key, col, (shareNow(key, leaf) or opt("width")) + xPct / 100)
    end
end

-- A column's window was resized by its edges or a modifier-drag to `frame`:
-- its new width becomes the column's own, and its new height its own if
-- it shares the column. False if neither changed (a move, which snaps back).
function M.adopt(leaf, key, frame)
    local view = views[key]
    if not (view and view.cols) then return false end
    local ci, wi = locate(view.cols, leaf)
    if not ci then return false end
    local gap = S.cfg.tiling.innerGap
    local col = view.cols[ci]
    if view.fsLeaves and view.fsLeaves[ci] == leaf then return false end
    local wide = math.abs(frame.w - view.widths[ci]) > 4
    local tall = #col > 1 and leaf.rect and math.abs(frame.h - leaf.rect.h) > 4
    if not wide and not tall then return false end
    if tall then
        local least = math.min(1, M.share(S.cfg.minHeight, view.areaH, gap))
        col[wi].windowHeight = math.max(least, math.min(1, M.share(frame.h, view.areaH, gap)))
    end
    if wide then
        setWidth(key, col, M.share(frame.w, view.viewW, gap))
    else
        Tree.saveTrees()
        Layout.tileNow(false, Tree.keyUUID(key))
    end
    return true
end

-- Tree.insertBeside for any workspace: in columns, beside a window means
-- a new column left or right of its column, or above or below it in it.
function M.insertBeside(key, tree, targetID, newID, side)
    if M.enabled(key) then return M.insert(tree, targetID, newID, side) end
    return Tree.insertBeside(tree, targetID, newID, side)
end

-- Whether focus follows mouse may focus window `id`: not if that would
-- scroll the view further than `ffmMaxScroll` of its width.
function M.pointerMayFocus(id)
    local most = opt("ffmMaxScroll")
    if not most or not S.tilingEnabled then return true end
    local _, _, key = Tree.findByID(id)
    local view = key and M.enabled(key) and views[key]
    local ci = view and view.cols and locate(view.cols, id)
    if not ci then return true end
    local x
    if view.fsLeaves and view.fsLeaves[ci] then
        x = view.starts[ci] + (view.fsOffset or 0)
    else
        x = M.viewport(view.starts, view.widths, view.viewW, view.x, ci, "never")
    end
    return math.abs(x - view.x) <= most * view.viewW + 1
end

local EDGE_WIDTH = 3

local function fullScreenColumn(view)
    if not view or not view.cols or #view.cols < 2 then return nil end
    local focusID = view.focusID or (Util.focusHistory and Util.focusHistory[1])
    local ci = focusID and locate(view.cols, focusID)
    if not ci then return nil end
    if view.cols[ci].full or (view.fsLeaves and view.fsLeaves[ci])
       or (view.widths and view.widths[ci] and view.viewW and view.widths[ci] >= view.viewW - 1) then
        return ci
    end
end

-- Screen-edge trigger zones for full-screen / full-width scrolling columns
-- whose adjacent column on that side is scrolled away:
-- moving the pointer to that edge focuses that side's next column.
function M.edgeZones()
    local zones = {}
    if not S.tilingEnabled or not (hs and hs.screen and hs.screen.allScreens) then return zones end
    for _, screen in ipairs(hs.screen.allScreens()) do
        local key = Tree.keyForScreen(screen)
        if key and not (S.untiled and S.untiled[key]) and M.enabled(key) then
            local view = views[key]
            local ci = fullScreenColumn(view)
            if ci then
                local full = screen.fullFrame and screen:fullFrame() or screen:frame()
                local sf = screen:frame()
                if full and sf then
                    for _, side in ipairs({ "left", "right" }) do
                        local nextCol = view.cols[ci + STEP[side]]
                        local target = nextCol and activeIn(nextCol)
                        if target and away[target.windowID] then
                            local frame = side == "left"
                                and { x = full.x - 1, y = sf.y, w = EDGE_WIDTH + 1, h = sf.h }
                                or { x = full.x + full.w - EDGE_WIDTH, y = sf.y, w = EDGE_WIDTH + 1, h = sf.h }
                            zones[#zones + 1] = {
                                key = key,
                                side = side,
                                edgeKey = key .. ":" .. side,
                                frame = frame,
                            }
                        end
                    end
                end
            end
        end
    end
    return zones
end

-- Focuses the adjacent scrolling column on `side` ("left" or "right") of
-- workspace `key` when the current column is full screen / full width.
function M.focusEdge(key, side)
    if not S.tilingEnabled or not key or not M.enabled(key) then return false end
    local d = STEP[side]
    if not d or (side ~= "left" and side ~= "right") then return false end
    local view = views[key]
    local ci = fullScreenColumn(view)
    if not ci then return false end
    local nextCol = view.cols[ci + d]
    local target = nextCol and activeIn(nextCol)
    if not target or not away[target.windowID] then return false end
    return focusLeaf(key, target, true)
end

-- ---------------------------------------------------------------------------
-- Swiping (hyprspoon/swipe.lua)
-- ---------------------------------------------------------------------------

local panTimer = nil

local function panArrange(key)
    local view = views[key]
    local last = view and view.last
    if not last or not S.trees[key] then return end
    M.arrange(key, S.trees[key], last.area, last.screen, last.byID, last.full)
end

function M.swipeSpan()
    return opt("swipeSpan")
end

-- The fingers that scroll the view, or nil.
function M.swipeFingers()
    local n = Layouts.configured("scrolling") and opt("swipe")
    return type(n) == "number" and n or nil
end

-- A swipe starts on the display `screen`: the key of its workspace if that
-- scrolls, to pan.
function M.panBegin(screen)
    if not S.tilingEnabled or not screen then return nil end
    local key = Tree.keyForScreen(screen)
    local view = key and M.enabled(key) and views[key]
    if not view or not view.cols or #view.cols == 0 then return nil end
    view.pan = view.x
    return key, view.x
end

-- Holds the view of workspace `key`, panning, at offset `x`.
local function panAt(key, x)
    local view = views[key]
    if not view or not view.pan or #view.starts == 0 then return end
    local total = view.starts[#view.starts] + view.widths[#view.widths]
    view.pan = math.floor(math.max(-view.viewW / 2, math.min(x, total - view.viewW / 2)) + 0.5)
    -- At most one layout a frame: each step moves every window in view.
    if not panTimer then
        panTimer = hs.timer.doAfter(1 / 60, function()
            panTimer = nil
            panArrange(key)
        end)
    end
end

-- The swipe has moved the fingers `dx` (fractions of the trackpad's
-- width, positive to the left) since it started at view offset `x0`.
function M.panTo(key, x0, dx)
    local view = views[key]
    local span = opt("swipeSpan")
    if not view or not view.pan or not span or span <= 0 then return end
    panAt(key, x0 + dx * view.viewW / span)
end

-- The fingers lifted, moving at `v` views a second (positive to the
-- left): the view goes on a little and settles on the nearest column
-- (centred with `center` "always", else with an edge at the view's),
-- which takes focus.
function M.panEnd(key, v)
    local view = views[key]
    if not view or not view.pan then return end
    if panTimer then panTimer:stop() panTimer = nil end
    local want = view.pan + (v or 0) * view.viewW * 0.15
    view.pan = nil
    local center = opt("center")
    local best, bestX, bestD
    for i, s in ipairs(view.starts) do
        local w = view.widths[i]
        local spots
        if view.fsLeaves and view.fsLeaves[i] then
            spots = { s + (view.fsOffset or 0) }
        elseif center == "always" or center == true then
            spots = { s + w / 2 - view.viewW / 2 }
        else
            spots = { s, s + w - view.viewW }
        end
        for _, x in ipairs(spots) do
            local d = math.abs(x - want)
            if not bestD or d < bestD then best, bestX, bestD = i, x, d end
        end
    end
    if not best then return end
    view.x = math.floor(bestX + 0.5)
    local leaf = activeIn(view.cols[best])
    view.focusID, view.active, view.rel = leaf.windowID, leaf.windowID, view.x - view.starts[best]
    view.pointer = nil
    local win = Util.winByID[leaf.windowID]
    if win then Border.focusing(win) end
    Layout.tileNow(false, Tree.keyUUID(key))
    if win then Focus.focus(win) end
end

-- ---------------------------------------------------------------------------
-- Scrolling with a modifier (niri's Mod+scroll)
-- ---------------------------------------------------------------------------

-- The scroll in progress: { key =, x =, samples = { { t, x } } }, and
-- until when a wheel step waits before the next.
local wheelPan = nil
local wheelReady = 0
local wheelTimer = nil

local function wheelMods()
    local mods = Layouts.configured("scrolling") and opt("wheel")
    return type(mods) == "table" and #mods > 0 and mods or nil
end
M.wheelMods = wheelMods

local ALL_MODS = { "cmd", "alt", "ctrl", "shift", "fn" }

local function modsHeld(flags, mods)
    if flags.containExactly then return flags:containExactly(mods) end
    for i = 1, #ALL_MODS do
        local m = ALL_MODS[i]
        local want = false
        for j = 1, #mods do
            if mods[j] == m then want = true break end
        end
        if (flags[m] and true or false) ~= want then return false end
    end
    return true
end

local function cancelWheelPan()
    local p = wheelPan
    wheelPan = nil
    if p and views[p.key] then views[p.key].pan = nil end
    if panTimer then panTimer:stop() panTimer = nil end
    if wheelTimer then wheelTimer:stop() wheelTimer = nil end
end

local function wheelSettle()
    wheelTimer = nil
    local p = wheelPan
    wheelPan = nil
    if not p then return end
    local v, s = 0, p.samples
    local last = s[#s]
    for i = #s - 1, 1, -1 do
        local dt = last.t - s[i].t
        if dt >= 0.03 or i == 1 then
            local view = views[p.key]
            if dt > 0 and view and view.viewW and view.viewW > 0 then
                v = (last.x - s[i].x) / dt / view.viewW
            end
            break
        end
    end
    M.panEnd(p.key, v)
end

-- A scroll event (hyprspoon's scrollWheel tap): with `wheel`'s modifiers
-- held over a workspace in columns, a trackpad's scroll pans the columns
-- and settles on one when the fingers lift; a mouse wheel's step focuses
-- the column beside. True to keep the event from the app beneath.
function M.onScrollWheel(e)
    if S.overviewOpen or S.dragState or not S.tilingEnabled then
        if wheelPan then cancelWheelPan() end
        return false
    end
    -- If macOS dropped a previous gesture's lift/cancel event, don't stay stuck
    -- swallowing unrelated scrolls once idle.
    local now = hs.timer.secondsSinceEpoch()
    if wheelPan and wheelPan.lastAt and now - wheelPan.lastAt > 0.75 then
        cancelWheelPan()
    end
    if not wheelPan then
        local mods = wheelMods()
        if not mods or not modsHeld(e:getFlags(), mods) then return false end
    end
    local P = hs.eventtap.event.properties
    local phase = e:getProperty(P.scrollWheelEventScrollPhase)
    local momentum = e:getProperty(P.scrollWheelEventMomentumPhase)
    if wheelPan then
        -- Coasting after the fingers lift: the settle has it.
        if momentum ~= 0 then return true end
        if phase == 4 or phase == 8 then
            if wheelTimer then wheelTimer:stop() end
            wheelTimer = hs.timer.doAfter(0, wheelSettle)
            return true
        end
    end
    local dy = e:getProperty(P.scrollWheelEventPointDeltaAxis1)
    local dx = e:getProperty(P.scrollWheelEventPointDeltaAxis2)
    local d = math.abs(dx) > math.abs(dy) and dx or dy
    if e:getProperty(P.scrollWheelEventIsContinuous) ~= 1 then
        -- A mouse wheel: a column a step.
        local screen = hs.mouse.getCurrentScreen()
        local key = screen and Tree.keyForScreen(screen)
        local view = key and M.enabled(key) and views[key]
        if not view or not view.cols then return false end
        -- Down a step is right, as niri's, natural scrolling or not (field
        -- 137, isDirectionInvertedFromDevice, says it's on).
        if e:getProperty(137) == 1 then d = -d end
        if d ~= 0 and now >= wheelReady then
            wheelReady = now + 0.12
            local ci = view.focusID and locate(view.cols, view.focusID)
            local target = ci and view.cols[ci + (d > 0 and -1 or 1)]
            if target then
                if wheelTimer then wheelTimer:stop() end
                wheelTimer = hs.timer.doAfter(0, function()
                    wheelTimer = nil
                    focusLeaf(key, activeIn(target))
                end)
            end
        end
        return true
    end
    if momentum ~= 0 then return true end
    if not wheelPan then
        if phase ~= 1 and phase ~= 2 and phase ~= 128 then return false end
        local key, x0 = M.panBegin(hs.mouse.getCurrentScreen())
        if not key then return false end
        wheelPan = { key = key, x = x0, samples = {}, lastAt = now }
    end
    local p = wheelPan
    -- The content follows the fingers (natural scrolling or not).
    p.x = p.x - d
    p.lastAt = now
    p.samples[#p.samples + 1] = { t = now, x = p.x }
    if #p.samples > 8 then table.remove(p.samples, 1) end
    panAt(p.key, p.x)
    return true
end

-- Puts every window scrolled out of sight back on its display, at its
-- column's size, centred (scrolling turned off, quitting).
function M.bringBack(onlyKey)
    for id, a in pairs(away) do
        if not onlyKey or a.key == onlyKey then
            cancelPark(a)
            away[id] = nil
            local win = Util.winByID[id]
            local uuid = Spaces.uuidForKey(a.key)
            local screen = uuid and hs.screen.find(uuid)
            if win and win:id() == id and screen and not Spaces.isHidden(id) then
                local f = screen:frame()
                local w, h = math.min(a.size.w, f.w), math.min(a.size.h, f.h)
                Util.setFrame(win, { x = f.x + (f.w - w) / 2, y = f.y + (f.h - h) / 2, w = w, h = h }, 0)
            end
        end
    end
    if not onlyKey then
        views, switching, hanging = {}, {}, {}
    else
        local view = views[onlyKey]
        if view and view.known then
            for id in pairs(view.known) do hanging[id] = nil end
        end
        views[onlyKey], switching[onlyKey] = nil, nil
    end
    Border.sync()
end

function M.forget(id)
    if not id then return end
    hanging[id] = nil
    local a = away[id]
    if a then
        cancelPark(a)
        away[id] = nil
    end
    for _, view in pairs(views) do
        if view.known then view.known[id] = nil end
        if view.last and view.last.byID then view.last.byID[id] = nil end
        if view.focusID == id then view.focusID = nil end
        if view.active == id then view.active = nil end
        if view.openedFrom and (view.openedFrom.id == id or view.openedFrom.back == id) then
            view.openedFrom = nil
        end
        if view.restore and (view.restore.gone == id or view.restore.back == id) then
            view.restore = nil
        end
    end
end

function M.forgetWorkspace(key)
    if not key then return end
    local view = views[key]
    if view and view.known then
        for id in pairs(view.known) do hanging[id] = nil end
    end
    views[key] = nil
    switching[key] = nil
    for id, a in pairs(away) do
        if a.key == key then
            cancelPark(a)
            away[id] = nil
        end
    end
end

-- Cancels pending parks and pans (reload, shutdown). Windows away stay
-- where they are; the layout after a reload carries on from there.
function M.stop()
    saveViews()
    cancelWheelPan()
    switching, hanging = {}, {}
    for _, view in pairs(views) do
        view.pan = nil
        view.last = nil
    end
    for _, a in pairs(away) do cancelPark(a) end
end

return M
