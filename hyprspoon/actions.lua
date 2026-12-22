-- hyprspoon/actions.lua: Hotkey actions: focus, swap, move, float, split, resize.

local M = {}
package.loaded["hyprspoon.actions"] = M

local S = require("hyprspoon.state")
local Errors = require("hyprspoon.errors")
local Util = require("hyprspoon.util")
local Tree = require("hyprspoon.tree")
local Float = require("hyprspoon.float")
local Focus = require("hyprspoon.focus")
local Layout = require("hyprspoon.layout")
local Anim = require("hyprspoon.anim")
local Resize = require("hyprspoon.resize")
local Spaces = require("hyprspoon.spaces")
local Scroll = require("hyprspoon.scroll")
local Master = require("hyprspoon.master")
local Layouts = require("hyprspoon.layouts")

-- ---------------------------------------------------------------------------
-- Actions (bind these to hotkeys)
-- ---------------------------------------------------------------------------

M.warpToWindow = Util.warpToWindow
M.warpToFocusedWindow = Util.warpToFocusedWindow

function M.isTiling()
    return S.tilingEnabled
end

function M.toggleTiling()
    S.tilingEnabled = not S.tilingEnabled
    hs.settings.set(S.SETTINGS_KEY, S.tilingEnabled)

    if S.tilingEnabled then
        -- Trees are kept while tiling is off, so the old layout comes back;
        -- reconciling prunes windows that closed in the meantime.
        S.floatingFrames = {}
        Layout.scheduleRetile(true)
        hs.alert.show("BSP tiling on")
    else
        Layout.restoreFloatingFrames()
        hs.alert.show("BSP tiling off")
    end
end

function M.closeWindow()
    local win = Focus.currentWindow()
    if not win then return end
    local pid = (Util.pidByID and Util.pidByID[win:id()]) or (win.pid and win:pid())
    win:close()
    -- Fast backstop for apps that close windows without firing AXUIElementDestroyed.
    local filter = S.running and S.running.windowFilter
    if pid and filter and filter.rescan then
        Errors.after(0.05, "the check after closing a window", function()
            if S.running and S.running.windowFilter == filter and filter.rescan then
                filter:rescan(pid)
            end
        end)
    end
end

-- Native macOS fullscreen (its own Space).
function M.toggleFullScreen()
    local win = Focus.currentWindow()
    if win then win:toggleFullScreen() end
end

-- Floating windows' frames from before they were maximized.
local unmaximizedFrames = {}

function M.forget(id)
    if id then unmaximizedFrames[id] = nil end
end

-- Fill the screen without creating a fullscreen Space, or go back. A tiled
-- window covers the other tiles until it's toggled back or another tile
-- takes focus (see Layout.toggleMaximized); a float fills the tiling area.
-- With `fill`, the whole display, gaps and all.
function M.toggleMaximize(fill)
    fill = fill == true
    local win = Focus.currentWindow()
    -- In scrolling workspaces, both fill (fullscreen-window) and maximize
    -- (maximize-column) live inside the strip rather than as a workspace overlay.
    if fill then
        if Scroll.toggleFullScreen(win) then return end
    else
        if Scroll.toggleFullWidth(win) then return end
    end
    if not win or Layout.toggleMaximized(win, fill) then return end

    local id, screen = win:id(), win:screen()
    if not id or not screen then return end
    local gap = S.cfg.tiling.outerGap
    local sf = screen:frame()
    local gapped = { x = sf.x + gap, y = sf.y + gap, w = sf.w - 2 * gap, h = sf.h - 2 * gap }
    local full, other = gapped, sf
    if fill then full, other = sf, gapped end
    local f = win:frame()
    if not f then return end
    local function at(r)
        return math.abs(f.x - r.x) <= 1 and math.abs(f.y - r.y) <= 1
            and math.abs(f.w - r.w) <= 1 and math.abs(f.h - r.h) <= 1
    end
    local before = unmaximizedFrames[id]
    if before and at(full) then
        unmaximizedFrames[id] = nil
        Util.setFrame(win, before, Anim.windowDuration())
    else
        -- Switching from the other kind keeps the frame to go back to.
        if not (before and at(other)) then
            unmaximizedFrames[id] = { x = f.x, y = f.y, w = f.w, h = f.h }
        end
        Util.setFrame(win, full, Anim.windowDuration())
    end
end

-- Full screen on this desktop: the window covers the whole display, with
-- no Space of its own. Again to go back.
function M.toggleFill()
    M.toggleMaximize(true)
end

local focusMethods = {
    left = "focusWindowWest",
    right = "focusWindowEast",
    up = "focusWindowNorth",
    down = "focusWindowSouth",
}

local windowListMethods = {
    left = "windowsToWest",
    right = "windowsToEast",
    up = "windowsToNorth",
    down = "windowsToSouth",
}

-- The nearest candidate strictly in a direction that overlaps the focused
-- frame `f` along the other axis. Hammerspoon's focusWindowWest etc. weigh
-- diagonal neighbours too, so "left" can land on a window above.
-- `candidates` are { win =, id =, frame = }.
local function nearestInDirection(f, selfID, candidates, direction)
    local horizontal = direction == "left" or direction == "right"
    local tol = 4
    local cx, cy = f.x + f.w / 2, f.y + f.h / 2

    local best, bestKey = nil, nil
    for _, entry in ipairs(candidates) do
        if entry.id ~= selfID then
            local o = entry.frame
            local gap, overlap, offset
            if horizontal then
                gap = direction == "left" and (f.x - (o.x + o.w)) or (o.x - (f.x + f.w))
                overlap = math.min(f.y + f.h, o.y + o.h) - math.max(f.y, o.y)
                offset = math.abs((o.y + o.h / 2) - cy)
            else
                gap = direction == "up" and (f.y - (o.y + o.h)) or (o.y - (f.y + f.h))
                overlap = math.min(f.x + f.w, o.x + o.w) - math.max(f.x, o.x)
                offset = math.abs((o.x + o.w / 2) - cx)
            end

            if gap >= -tol and overlap > tol then
                -- Closest first, then the one lined up best with the centre.
                local key = math.floor(math.max(gap, 0) / 8) * 1e6 + offset
                if not bestKey or key < bestKey then best, bestKey = entry.win, key end
            end
        end
    end
    return best
end

-- Every tile in a tree: { win =, id =, frame = }.
local function tiles(node, out)
    out = out or {}
    if not node then return out end
    if Tree.isLeaf(node) then
        local win = Util.winByID[node.windowID]
        if node.rect and win then
            out[#out + 1] = { win = win, id = node.windowID, frame = node.rect }
        end
        return out
    end
    tiles(node.a, out)
    tiles(node.b, out)
    return out
end

-- For a tiled window the neighbour comes from the tree's own tile rects (no
-- accessibility calls). Otherwise (floats, other displays) it falls back to
-- the live window snapshot.
local function neighbourInDirection(win, direction, preferHistory)
    local id = win:id()
    local path, leaf, key = Tree.findByID(S.tilingEnabled and id or nil)
    if leaf and leaf.rect then
        -- Columns go by their order, not by which section of the tree was
        -- used last.
        if preferHistory and not Scroll.enabled(key) then
            local split = (direction == "left" or direction == "right") and "vertical" or "horizontal"
            local from = (direction == "right" or direction == "down") and "a" or "b"
            -- Walk outward to the first split with a sibling in this
            -- direction. Return to the last-used leaf of that section.
            for _, step in ipairs(path) do
                if step.node.split == split and step.branch == from then
                    local sibling = step.node[from == "a" and "b" or "a"]
                    local candidates = tiles(sibling)
                    local byID = {}
                    for _, entry in ipairs(candidates) do byID[entry.id] = entry.win end
                    for _, fid in ipairs(Util.focusHistory) do
                        if byID[fid] then return byID[fid] end
                    end
                    local closest = nearestInDirection(leaf.rect, id, candidates, direction)
                    if closest then return closest end
                    if candidates[1] then return candidates[1].win end
                end
            end
        end
        local found = nearestInDirection(leaf.rect, id, tiles(S.trees[key]), direction)
        if found then return found end
    end
    -- A tile at the edge of its tree already knows its frame.
    local frame = leaf and leaf.rect or win:frame()
    return nearestInDirection(frame, id, Focus.windowSnapshot(), direction)
end

local function directionalCandidates()
    local windows = {}
    for _, entry in ipairs(Focus.windowSnapshot()) do windows[#windows + 1] = entry.win end
    return windows
end

-- Focus the nearest window in a direction ("left"/"right"/"up"/"down") and
-- warp the cursor to it. Past the last one, the display that way takes
-- focus, even with nothing on it (and from one with nothing on it).
function M.focus(direction)
    local win = Focus.currentWindow()
    if Scroll.focus(win, direction) then return end
    if Master.focus and Master.focus(win, direction) then return end
    local target = win and neighbourInDirection(win, direction, true)
    if target then
        Focus.focus(target)
        Util.warpToWindow(target)
    elseif Spaces.focusDisplayToward(direction) then
        return
    elseif win and win[focusMethods[direction]](win, directionalCandidates(), true, false) then
        -- Nothing directly beside it (e.g. another display): Hammerspoon
        -- picked. Focus change can finish one event-loop tick after the call.
        Util.warpToFocusedWindow(0.01)
    end
end

-- Swap the focused window with its neighbour in a direction. Tiled windows
-- swap places in the tree; floating windows swap frames.
function M.swap(direction)
    local win = Focus.currentWindow()
    if not win then return end
    if Scroll.swap(win, direction) then return end

    local other = neighbourInDirection(win, direction)
    if not other then
        local candidates = win[windowListMethods[direction]](win, directionalCandidates(), true, false)
        other = candidates and candidates[1]
    end
    if not other then return end

    local _, leafA, keyA = Layout.locate(win)
    local _, leafB, keyB = Layout.locate(other)
    if keyA and keyB and keyA ~= keyB then
        -- Tiles on two displays trade places, and workspaces, sets and all.
        local widA, widB = win:id(), other:id()
        local run = Layout.runUserMutation
        local swapped = run and run({ keyA, keyB }, function()
            Tree.swapLeaves(leafA, leafB)
            S.keyIndex = {}
            S.applied[widA], S.applied[widB] = nil, nil
            Spaces.exchange(widA, widB)
        end, {
            focusID = widA,
            onlyScreenUUID = false,
            onRollback = function() Spaces.exchange(widA, widB) end,
        })
        if not run then
            Tree.swapLeaves(leafA, leafB)
            S.keyIndex = {}
            S.applied[widA], S.applied[widB] = nil, nil
            Spaces.exchange(widA, widB)
            Layout.tileNow(false)
            swapped = true
        end
        if swapped ~= false then
            Focus.focus(win)
            Util.warpToWindow(win)
        end
        return
    elseif keyA or keyB then
        -- Only swap within one layout; frame swaps would be undone by the
        -- next retile.
        if keyA == keyB then
            local run = Layout.runUserMutation
            if run then
                run({ keyA }, function()
                    Tree.swapIDs(S.trees[keyA], win:id(), other:id())
                end, { focusID = win:id(), onlyScreenUUID = Tree.keyUUID(keyA) })
            else
                Tree.swapIDs(S.trees[keyA], win:id(), other:id())
                Layout.tileNow(false, Tree.keyUUID(keyA))
            end
        end
    else
        local a = win:frame()
        local b = other:frame()
        local duration = Anim.windowDuration()
        Util.setFrame(other, a, duration)
        Util.setFrame(win, b, duration)
    end

    Focus.focus(win)
end

-- The display beside `screen` in `direction`, if there is one.
local function screenToward(screen, direction)
    local uuid = Spaces.displayToward(screen:getUUID(), direction)
    for _, s in ipairs(hs.screen.allScreens()) do
        if s:getUUID() == uuid then return s end
    end
    return nil
end

-- Move the focused window in a direction, like Hyprland's movewindow in
-- its dwindle layout: a tile leaves the layout, which closes up, and goes
-- back in as if it had just opened with the pointer just past its old edge,
-- or at the near edge of the display that way when no tile is beside it.
-- It splits the tile there along that tile's longer side (as new windows
-- do), on the half the point is in. A float goes to that edge of its
-- display, and from there to the display that way.
function M.move(direction)
    local win = Focus.currentWindow()
    if not win then return end
    if Scroll.move(win, direction) then return end
    local id = win:id()

    local _, leaf, key = Layout.locate(win)
    if not leaf or not leaf.rect then
        local screen, f = win:screen(), win:frame()
        if not screen or not f then return end
        local sf = screen:frame()
        local x, y = f.x, f.y
        if direction == "left" then f.x = sf.x
        elseif direction == "right" then f.x = sf.x + sf.w - f.w
        elseif direction == "up" then f.y = sf.y
        else f.y = sf.y + sf.h - f.h end
        local other = math.abs(f.x - x) < 1 and math.abs(f.y - y) < 1 and screenToward(screen, direction)
        if other then
            if id then S.windowInfo[id], S.applied[id] = nil, nil end
            win:moveToScreen(other, false, true, 0)
            Spaces.claim(win, other:getUUID())
            Focus.focus(win)
            Util.warpToWindow(win)
            return
        end
        Util.setFrame(win, f, Anim.windowDuration())
        return
    end

    -- Hyprland's focal point: just past the window's edge (and the gap, so
    -- it's in the tile beyond, not nearer this one), on its middle.
    local r = leaf.rect
    local step = S.cfg.tiling.innerGap + 1
    local point = {
        x = direction == "left" and r.x - step or direction == "right" and r.x + r.w + step or r.x + r.w / 2,
        y = direction == "up" and r.y - step or direction == "down" and r.y + r.h + step or r.y + r.h / 2,
    }
    local screen, toKey = nil, key
    if not nearestInDirection(r, id, tiles(S.trees[key]), direction) then
        -- Nothing beside it: the display that way, coming in at its near
        -- edge level with the window. (The outer gap can be wider than the
        -- step, so the point alone may not get there.)
        local curScreen = win:screen()
        if not curScreen then return end
        screen = screenToward(curScreen, direction)
        if not screen then return end
        local o = screen:frame()
        point = {
            x = direction == "left" and o.x + o.w - 1 or direction == "right" and o.x
                or math.max(o.x, math.min(point.x, o.x + o.w - 1)),
            y = direction == "up" and o.y + o.h - 1 or direction == "down" and o.y
                or math.max(o.y, math.min(point.y, o.y + o.h - 1)),
        }
        toKey = Tree.keyForScreen(screen)
    end
    if not toKey or S.untiled[toKey] then return end

    local function applyMove()
        local area = S.trees[key].rect
        S.trees[key] = Tree.removeID(S.trees[key], id)
        if toKey == key and S.trees[key] then
            -- Where the tiles are once the layout has closed up.
            Layout.layOut(S.trees[key], area)
        end

        local tree = S.trees[toKey]
        local target = nil
        if tree then
            if toKey ~= key and Scroll.enabled(toKey) then
                -- Skip scrolled-away columns whose virtual rects can overlap the source display.
                local bestD = nil
                for _, l in ipairs(Tree.leaves(tree)) do
                    if l.rect and not Scroll.isAway(l.windowID) then
                        local tr = l.rect
                        local dx = math.max(tr.x - point.x, 0, point.x - (tr.x + tr.w))
                        local dy = math.max(tr.y - point.y, 0, point.y - (tr.y + tr.h))
                        local d = dx * dx + dy * dy
                        if not bestD or d < bestD then target, bestD = l, d end
                    end
                end
            else
                target = Tree.closestLeaf(tree, point)
            end
        end
        if target and target.rect then
            local t = target.rect
            local px = math.max(t.x, math.min(point.x, t.x + t.w))
            local py = math.max(t.y, math.min(point.y, t.y + t.h))
            -- Side by side only when it's more than 1.5 times wider than tall,
            -- as for a window that opens (Hyprland's split_width_multiplier).
            local side
            if t.w > 1.5 * t.h then
                side = px < t.x + t.w / 2 and "left" or "right"
            else
                side = py < t.y + t.h / 2 and "top" or "bottom"
            end
            S.trees[toKey] = select(1, Scroll.insertBeside(toKey, tree, target.windowID, id, side))
        elseif tree then
            S.trees[toKey] = select(1, Tree.insertAt(tree, Tree.rightmostLeafID(tree), id))
        else
            S.trees[toKey] = Tree.leaf(id)
        end
        if toKey ~= key then
            -- Park it on the other display so the retile keeps it there (and
            -- looks up which display it's on afresh).
            S.keyIndex = {}
            S.applied[id], S.windowInfo[id] = nil, nil
            win:setFrame(screen:frame(), 0)
        end
    end

    local run = Layout.runUserMutation
    local ok = true
    if run and not Scroll.enabled(toKey) then
        local keys = toKey ~= key and { key, toKey } or { key }
        ok = run(keys, applyMove, {
            focusID = id,
            onlyScreenUUID = toKey == key and Tree.keyUUID(key) or false,
        })
    else
        applyMove()
        if toKey ~= key then Layout.tileNow() else Layout.tileNow(false, Tree.keyUUID(key)) end
    end
    if ok ~= false then
        Focus.focus(win)
        Util.warpToWindow(win)
    end
end

-- Floats a tile, centred on its display, or tiles a float. A pinned
-- window that becomes a tile is unpinned: only floats are pinned. A set
-- floats and tiles as one: whichever of its windows shows is a float.
local function setFloat(win, float)
    local id = win:id()
    if not id then return end
    for _, m in ipairs(Tree.membersOf(id)) do
        local w = m == id and win or Util.windowFor(m)
        S.autoFloat[m] = float
        if float and Scroll.forget then Scroll.forget(m) end
        if w then Float.rememberFloat(w) end
    end

    if float then
        local screen, f = win:screen(), win:frame()
        if screen and f then
            local sf = screen:frame()
            win:setTopLeft({ x = sf.x + (sf.w - f.w) / 2, y = sf.y + (sf.h - f.h) / 2 })
        end
        if Util.raiseWindow then Util.raiseWindow(win) else win:raise() end
        Focus.invalidateWindowCache()
        Layout.tileNow()
    else
        local Fit = package.loaded["hyprspoon.fit"]
        if Fit and Fit.forgetFixedSize then Fit.forgetFixedSize(win) end
        Spaces.setPinned(win, false)
        Focus.invalidateWindowCache()
        local screen = win:screen()
        local key = screen and Tree.keyForScreen(screen)
        local run = Layout.runUserMutation
        if run and key and not Scroll.enabled(key) then
            local members = Tree.membersOf(id)
            run({ key }, function() end, {
                focusID = id,
                extraIDs = members,
                onlyScreenUUID = screen:getUUID(),
                onRollback = function()
                    for _, m in ipairs(members) do
                        S.autoFloat[m] = true
                        local w = m == id and win or Util.windowFor(m)
                        if w then Float.rememberFloat(w) end
                    end
                end,
            })
        else
            Layout.tileNow()
        end
    end
end

-- Scrolling columns (`scrolling`), niri's column actions. The
-- focused column's width to the next of the presets (a third, half, two
-- thirds), or with `back` the one before.
function M.cycleColumnWidth(back)
    Scroll.cycleWidth(Focus.currentWindow(), back == true)
end

-- The focused window joins the column `direction` ("left"/"right") at its
-- bottom, or if it shares its column, leaves it for a new one that way.
function M.consumeOrExpel(direction)
    Scroll.consumeOrExpel(Focus.currentWindow(), direction)
end

-- Move the focused column past the one beside it, "left" or "right",
-- whether or not moveConsumes makes move consume and expel.
function M.moveColumn(direction)
    local win = Focus.currentWindow()
    if win and Scroll.moveColumn(win, direction) == false then
        -- Past the end: on to the display that way, as move does.
        M.move(direction)
    end
end

-- Centre the columns wholly in view, together.
function M.centerVisibleColumns()
    Scroll.centerVisible(Focus.currentWindow())
end

-- The window to the right joins the focused column, at its bottom.
function M.consumeIntoColumn()
    Scroll.consume(Focus.currentWindow())
end

-- The focused window leaves its column for a new one to the right.
function M.expelFromColumn()
    Scroll.expel(Focus.currentWindow())
end

-- Centre the focused column on the display.
function M.centerColumn()
    Scroll.center(Focus.currentWindow())
end

-- The focused column takes the width the columns wholly in view leave.
function M.expandColumn()
    Scroll.expand(Focus.currentWindow())
end

-- Focus the first column, or with `last` the last.
function M.focusColumnEnd(last)
    Scroll.focusEnd(Focus.currentWindow(), last == true)
end

-- Move the focused column first, or with `last` last.
function M.moveColumnToEnd(last)
    Scroll.moveToEnd(Focus.currentWindow(), last == true)
end

-- Focus column `index` (1-indexed).
function M.focusColumn(index)
    Scroll.focusColumn(Focus.currentWindow(), index)
end

-- Move the focused column to 1-indexed position `index`.
function M.moveColumnToIndex(index)
    Scroll.moveColumnToIndex(Focus.currentWindow(), index)
end

-- Reset the focused window's custom height in its column back to auto.
function M.resetWindowHeight()
    Scroll.resetWindowHeight(Focus.currentWindow())
end

function M.swapMaster()
    Master.swapMaster(Focus.currentWindow())
end

-- Toggle floating for the focused window (overrides the automatic choice).
-- Floating windows are centred and kept above the tiles.
function M.toggleFloat()
    local win = Focus.currentWindow()
    local id = win and win:id()
    if not id or not S.tilingEnabled then return end
    Float.shouldFloat(win) -- load any saved decision before overriding it
    setFloat(win, not S.autoFloat[id])
end

-- Pin the focused window to every workspace of its display, or unpin it,
-- like Hyprland's pin. A tile floats first.
function M.togglePin()
    local win = Focus.currentWindow()
    local id = win and win:id()
    if not id then return end
    local pin = not Spaces.isPinned(id)
    if pin then
        Float.shouldFloat(win) -- load any saved decision before overriding it
        if not S.autoFloat[id] then
            -- With tiling off it's left where it is, to float once it's on.
            if S.tilingEnabled then
                setFloat(win, true)
            else
                S.autoFloat[id] = true
                Float.rememberFloat(win)
            end
        end
    end
    Spaces.setPinned(win, pin)
end

-- Cycle focus through the floating windows. Works however they're stacked
-- (even fully covered by tiles), since it goes by window rather than by
-- direction or mouse position.
function M.focusFloat()
    if not S.running.windowFilter then return end
    local floats = {}
    for _, win in ipairs(Util.managedWindows()) do
        local id = win:id()
        if S.autoFloat[id] and not Spaces.isHidden(id) then floats[#floats + 1] = win end
    end
    if #floats == 0 then return end
    table.sort(floats, function(a, b) return a:id() < b:id() end)

    local current = S.ffmFocusedID
    local target = floats[1]
    for i, win in ipairs(floats) do
        if win:id() == current then
            target = floats[i % #floats + 1]
            break
        end
    end
    Focus.focus(target)
    Util.warpToWindow(target)
end

-- Tiles holding several windows (see hyprspoon/tree.lua): these act on the
-- focused window's set through the handler its kind registered with
-- Tree.registerKind (native tabs in hyprspoon/tabs.lua, groups in
-- hyprspoon/group.lua), in a tree or floating. Nothing happens for a
-- window in no set, or a kind with no handler for it.
local function onSet(action, ...)
    local win = Focus.currentWindow()
    if not win then return end
    local leaf, key = Tree.setOf(win:id())
    if leaf and leaf.kind == "group" and not S.tilingEnabled then return end
    local handler = leaf and Tree.kinds[leaf.kind]
    if handler and handler[action] then handler[action](win, leaf, key, ...) end
end

function M.toggleGroup()
    if not S.tilingEnabled then return end
    require("hyprspoon.group").toggle(Focus.currentWindow())
end

function M.moveIntoGroup(direction)
    if not S.tilingEnabled then return end
    local win = Focus.currentWindow()
    if win then require("hyprspoon.group").join(win, neighbourInDirection(win, direction)) end
end

-- Show the next window in the focused tile's set.
function M.groupNext()
    onSet("cycle", 1)
end

-- Show the previous window in the focused tile's set.
function M.groupPrev()
    onSet("cycle", -1)
end

-- Move the focused member one place along its group's bar, "left" or
-- "right" (or a signed number of places); it stops at the ends.
function M.moveGroupMember(direction)
    local delta = direction == "left" and -1 or direction == "right" and 1 or tonumber(direction)
    if delta and delta ~= 0 then onSet("move", delta) end
end

-- Take the focused window out of its set, into a tile of its own.
function M.moveOutOfGroup()
    onSet("moveOut")
end

-- Pseudotile the focused tile, or stop: it keeps its own size (the one it
-- had before it was tiled), centred in its tile. Resizing it by its edges
-- changes that size rather than the tile.
function M.togglePseudo()
    local win = Focus.currentWindow()
    local _, leaf, key = Layout.locate(win)
    if not leaf then return end

    if leaf.pseudo then
        leaf.pseudo = nil
    else
        local f = S.floatingFrames[win:id()] or win:frame()
        if not f then return end
        leaf.pseudo = { w = f.w, h = f.h }
    end
    Layout.tileNow(false, Tree.keyUUID(key))
end

-- Flip the split containing the focused window between vertical and
-- horizontal. Deepest ancestor first, so it's the window's own sibling split.
function M.toggleSplit()
    local win = Focus.currentWindow()
    local path, _, key = Layout.locate(win)
    local parent = path and path[1] and path[1].node
    -- Columns: the splits are what make them columns, so leave them be.
    if not parent or Scroll.enabled(key) then return end

    local run = Layout.runUserMutation
    if run then
        run({ key }, function()
            parent.split = (parent.split == "vertical") and "horizontal" or "vertical"
            parent.userPin = true
        end, { focusID = win:id(), onlyScreenUUID = Tree.keyUUID(key) })
    else
        parent.split = (parent.split == "vertical") and "horizontal" or "vertical"
        parent.userPin = true
        Layout.tileNow(false, Tree.keyUUID(key))
    end
end

-- The tree key of the workspace to act on: the focused tile's, else the
-- one showing on the display under the pointer.
local function currentKey()
    local _, _, key = Layout.locate(Focus.currentWindow())
    if key then return key end
    local screen = hs.mouse.getCurrentScreen()
    return S.tilingEnabled and screen and Tree.keyForScreen(screen) or nil
end

-- Split every tile of the workspace evenly again.
function M.balance()
    local key = currentKey()
    if not key or not S.trees[key] then return end
    local run = Layout.runUserMutation
    if run and not Scroll.enabled(key) then
        local w = Focus.currentWindow()
        run({ key }, function() Tree.balance(S.trees[key]) end, {
            focusID = w and w:id() or nil,
            onlyScreenUUID = Tree.keyUUID(key),
        })
    else
        Tree.balance(S.trees[key])
        Layout.tileNow(false, Tree.keyUUID(key))
    end
end

-- Open the next new window on the focused tile's side in a direction
-- ("left"/"right"/"up"/"down"), instead of where the pointer says; the
-- same again cancels.
function M.preselect(direction)
    local win = Focus.currentWindow()
    local sides = { left = "left", right = "right", up = "top", down = "bottom" }
    if win and sides[direction] then Layout.preselect(win, sides[direction]) end
end

-- Turn the workspace's layout a quarter clockwise. In columns (which
-- don't rotate), the focused column's width to the next preset instead.
function M.rotate()
    local key = currentKey()
    if not key or not S.trees[key] then return end
    if Scroll.enabled(key) then return Scroll.cycleWidth(Focus.currentWindow()) end
    local run = Layout.runUserMutation
    if run then
        local w = Focus.currentWindow()
        run({ key }, function() Tree.rotate(S.trees[key]) end, {
            focusID = w and w:id() or nil,
            onlyScreenUUID = Tree.keyUUID(key),
        })
    else
        Tree.rotate(S.trees[key])
        Layout.tileNow(false, Tree.keyUUID(key))
    end
end

-- Mirror the workspace's layout left to right. In columns, the focused
-- column's width to the preset before instead.
function M.mirror()
    local key = currentKey()
    if not key or not S.trees[key] then return end
    if Scroll.enabled(key) then return Scroll.cycleWidth(Focus.currentWindow(), true) end
    local run = Layout.runUserMutation
    if run then
        local w = Focus.currentWindow()
        run({ key }, function() Tree.mirror(S.trees[key]) end, {
            focusID = w and w:id() or nil,
            onlyScreenUUID = Tree.keyUUID(key),
        })
    else
        Tree.mirror(S.trees[key])
        Layout.tileNow(false, Tree.keyUUID(key))
    end
end

-- Lays out the workspace `key` in layout `name` from now on, kept with the
-- workspace.
local function applyLayout(key, name)
    local before = Layouts.set(key, name)
    if not before then return end
    local label = Spaces.label(tonumber(key:match("^ws(%-?%d+)$")))
    if before ~= name then
        -- Columns scrolled out of sight are parked; they come back before
        -- the new layout places everything.
        if before == "scrolling" then Scroll.bringBack(key) end
        Tree.saveTrees()
        Layout.tileNow(false, Tree.keyUUID(key))
    end
    hs.alert.show(string.format("Workspace %s layout: %s", label, name))
end

-- The focused workspace's layout, `name` ("bsp" or "scrolling"; see
-- hyprspoon/layouts.lua) from now on. Raises an error for another name.
function M.setLayout(name)
    local known = Layouts.known(name)
    if not known then
        error(string.format("hyprspoon: unknown layout %q (have %s)", tostring(name),
            table.concat(Layouts.names, ", ")), 2)
    end
    local key = currentKey()
    if key then applyLayout(key, known) end
end

-- The focused workspace's next layout, and back to the first after the last.
function M.cycleLayout()
    local key = currentKey()
    if key then applyLayout(key, Layouts.next(key)) end
end

-- Tiling on or off for the workspace showing where the focused window (or
-- the pointer) is, leaving the other workspaces as they are.
function M.toggleWorkspaceTiling()
    if not S.tilingEnabled then return end
    local win = Focus.currentWindow()
    local screen = (win and win:screen()) or hs.mouse.getCurrentScreen()
    if not screen then return end
    local key = Tree.keyForScreen(screen)
    if not key then return end
    local on = Layout.toggleWorkspaceTiling(key)
    local label = Spaces.label(tonumber(key:match("^ws(%-?%d+)$"))) or key
    hs.alert.show(string.format("Workspace %s tiling %s", label, on and "on" or "off"))
end

-- Resize the focused window by a percentage of its own size, e.g.
-- resize(10, 0) grows width by 10%. Tiled windows move the split bordering
-- them in the key's direction instead (see Resize.resizePercent).
function M.resize(xPct, yPct)
    local win = Focus.currentWindow()
    if not win then return end

    if Resize.resizePercent(win, xPct, yPct) then return end

    local f = win:frame()
    if not f then return end
    if xPct ~= 0 then
        f.w = math.max(S.cfg.minWidth, f.w + f.w * xPct / 100)
    end
    if yPct ~= 0 then
        f.h = math.max(S.cfg.minHeight, f.h + f.h * yPct / 100)
    end

    win:setFrameInScreenBounds(f, 0)
end

return M
