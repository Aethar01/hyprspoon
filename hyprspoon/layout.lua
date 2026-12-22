-- hyprspoon/layout.lua: Laying the BSP trees out onto windows, and scheduling retiles.

local M = {}
package.loaded["hyprspoon.layout"] = M

local S = require("hyprspoon.state")
local Errors = require("hyprspoon.errors")
local Util = require("hyprspoon.util")
local Tree = require("hyprspoon.tree")
local Tabs = require("hyprspoon.tabs")
local Float = require("hyprspoon.float")
local Focus = require("hyprspoon.focus")
local Discover = require("hyprspoon.discover")
local Spaces = require("hyprspoon.spaces")
local Border = require("hyprspoon.border")
local Drop = require("hyprspoon.drop")
local Restore = require("hyprspoon.restore")
local Hooks = require("hyprspoon.hooks")
local Groupbar = require("hyprspoon.groupbar")
local Scroll = require("hyprspoon.scroll")
local Master = require("hyprspoon.master")
local Anim = require("hyprspoon.anim")
local Fit = require("hyprspoon.fit")

-- ---------------------------------------------------------------------------
-- BSP tiling: layout
-- ---------------------------------------------------------------------------
-- Moves we caused ourselves fire windowMoved shortly after; see
-- Resize.onWindowMoved.
local BSP_SETTLE = 0.35

-- Pre-tiling frames of windows, restored when tiling is turned off.
S.floatingFrames = {}
-- True while a layout is being applied, so its moves aren't taken as the user's.
S.applyingLayout = false

-- Where a new window goes relative to a tile: split top/bottom unless the
-- width exceeds 1.5 times the height. The pointer's position along that axis picks the
-- side; in the middle third (or outside the tile) it's right/bottom.
local function splitSide(rect, point)
    local horizontal = rect.w > 1.5 * rect.h
    local t = horizontal and (point.x - rect.x) / rect.w
                         or (point.y - rect.y) / rect.h
    if Util.pointInFrame(point, rect) then
        if t < 1 / 3 then return horizontal and "left" or "top" end
    end
    return horizontal and "right" or "bottom"
end

-- When a window goes away, focus returns to its sibling in the tree: the
-- tile it was split from, or the most recently used surviving window in that
-- subtree. Climbs to the parent's sibling if a whole subtree is gone too.
-- Returns that window's id.
local function siblingToFocus(tree, windowID, valid)
    local path = Tree.ancestors(tree, windowID)
    for _, step in ipairs(path or {}) do
        local sibling = step.node[step.branch == "a" and "b" or "a"]
        local ids = Tree.collectIDs(sibling)
        for _, fid in ipairs(Util.focusHistory) do
            if ids[fid] and valid[fid] then return fid end
        end
        for fid in pairs(ids) do
            if valid[fid] then return fid end
        end
    end
end

-- macOS focused `win` as the focused window `goneID` closed or minimized,
-- before telling us it went: hand focus to its tree sibling now instead of
-- after the retile (which holds back in case the close was a tab swap). Not
-- when `win` is a native tab taking over the same tile. True if focus moved.
-- When it was the shown window of a set, the retile shows the next member
-- in its tile and focuses that instead.
local function handFocusBack(goneID, win)
    local path, leaf, key = Tree.findByID(goneID)
    if not path or S.autoFloat[goneID] then return false end
    if leaf.members and #leaf.members > 1 then return false end
    local gonePid = Util.pidByID[goneID]
    if leaf.rect and gonePid and win:pid() == gonePid then
        local f = win:frame()
        if f and Tabs.centredIn(f, leaf.rect) then return false end
    end
    local tree = S.trees[key]
    local valid = {}
    for id in pairs(Tree.shownIDs(tree)) do
        local w = Util.winByID[id]
        if id ~= goneID and w and w:id() == id then valid[id] = true end
    end
    local pick = Scroll.afterClose(key, tree, goneID, valid) or siblingToFocus(tree, goneID, valid)
    if not pick or pick == win:id() then return false end
    Util.dlog("focused %s closing -> refocus %s", tostring(goneID), tostring(pick))
    Focus.focus(Util.winByID[pick])
    return true
end

-- Whether a window that has just vanished was the one we consider focused.
-- Judged from our own focus record, not macOS's current focus: if macOS has
-- already moved focus elsewhere in the last moment (stealing it on close),
-- the vanished window is the one before that.
local BSP_STEAL_WINDOW = 0.5
local function wasFocused(windowID)
    if Util.focusHistory[1] == windowID then return true end
    local stolen = Util.focusHistory[1]
    return Util.focusHistory[2] == windowID and stolen ~= nil
        and hs.timer.secondsSinceEpoch() - (Util.focusTimes[stolen] or 0) < BSP_STEAL_WINDOW
end

-- What each screen last laid out (window IDs + screen frame). Retiles caused
-- by window set changes are skipped for screens whose signature is unchanged.
local signatures = {}
local retileAfterPass = nil

local function invalidate(key)
    if key then signatures[key] = nil else signatures = {} end
end

-- Running while a window moves into or out of a full-screen Space: no
-- passes until macOS reports the Space change (see holdForSpaceMove).
local spaceMoveTimer = nil

local function isHeld()
    return spaceMoveTimer ~= nil
end

local pendingRefocus = nil -- window id to focus once the next retile is done
local refocusTimer = nil

-- Window id -> { key =, seq =, slot = (Tree.slotOf) }: where a window that
-- went full screen or to another Space sat, to go back to on its return.
S.slots = {}
local slotSeq = 0

local function rememberSlot(key, tree, id)
    local slot = Tree.slotOf(tree, id)
    slotSeq = slotSeq + 1
    S.slots[id] = slot and { key = key, seq = slotSeq, slot = slot } or nil
end

-- Where the next new window goes, chosen ahead (like bspwm's preselection):
-- { id = tiled window, side = "left"/"right"/"top"/"bottom", key = its
-- tree }, shown by a highlight over that half of the tile until used.
S.presel = nil
local preselCanvas = nil

-- Shows the preselection where its tile is now, or drops it once its
-- window has left the tree or the workspace isn't showing.
local function showPresel()
    local p = S.presel
    local _, leaf, key
    if p then _, leaf, key = Tree.findByID(p.id) end
    if p and (key ~= p.key or not leaf.rect or Spaces.isHidden(p.id)) then
        S.presel, p = nil, nil
    end
    if not p then
        if preselCanvas then preselCanvas:delete() preselCanvas = nil end
        return
    end
    local rect = Drop.sideRect(leaf.fullRect or leaf.rect, p.side)
    if preselCanvas then preselCanvas:frame(rect) else preselCanvas = Drop.highlight(rect) end
    preselCanvas:show()
end

-- Windows a pseudo rule (see S.cfg.rules) has been applied to.
local pseudoRuled = {}

-- How long a set's tile is kept for its shown window while that's open but
-- not on show (see reconcileTree) before the set leaves the layout: time
-- for an app to bring out the tab it switched to. Nothing waits on it.
local SET_WAIT = 1
local waitingSince = setmetatable({}, { __mode = "k" }) -- set leaf -> when its wait began
local waitTimer = nil

-- Window `to` takes over `from`'s place in the focus order (the same tile
-- showing another window), without being listed twice.
local function passFocus(from, to, focused)
    Util.focusTimes[to] = Util.focusTimes[from]
    -- Only inherit actual focus when the app switched its own tabs.
    -- Group selection requests focus afterwards and still needs the old ID.
    if focused and S.ffmFocusedID == from then S.ffmFocusedID = to end
    local history = Util.focusHistory
    local fromAt, toAt = nil, nil
    for i, fid in ipairs(history) do
        if fid == from and not fromAt then fromAt = i end
        if fid == to and not toAt then toAt = i end
    end
    if not fromAt then return end
    if toAt and toAt < fromAt then
        -- Focused since: it keeps its later place.
        table.remove(history, fromAt)
    else
        history[fromAt] = to
        if toAt then table.remove(history, toAt) end
    end
end

-- The tile of set `leaf` shows member `id` from now on (in tree `key`, nil
-- while the set is away). The tree and a maximized tile follow (see
-- Tree.setShown), the tile's place in the focus order passes to `id`, the
-- active ring goes over without a fade, and the kind's `show` handler makes
-- it so on screen (see Tree.registerKind). The tile is laid out by the
-- retile that follows.
local function showMember(leaf, id, key)
    local from = Tree.setShown(leaf, id)
    if from == id then return end
    Util.dlog("set %s -> %s", tostring(from), tostring(id))
    passFocus(from, id, leaf.kind == "native")
    Discover.cancelLayoutCheck(id)
    S.applied[id] = nil
    if key then signatures[key] = nil end
    Border.handOver(from, id)
    -- The group bar goes to the new window before the windows swap, and
    -- its ring is made at once rather than on the next sync, so the old
    -- ring and bar go as the new ones come: no frame without a bar.
    Groupbar.handOver(from, id)
    local handler = Tree.kinds[leaf.kind]
    if handler and handler.show then handler.show(leaf, key, from, id) end
    Border.syncNow()
end

local function reconcileTree(key, windows)
    local valid = {}
    local byID = {}

    for _, win in ipairs(windows) do
        local id = win:id()
        valid[id] = true
        byID[id] = win
        Util.winByID[id] = win
        Util.pidByID[id] = win:pid()

        if not S.floatingFrames[id] then
            S.floatingFrames[id] = win:frame()
        end
    end

    -- Windows in the tree that are no longer present: if one was focused,
    -- remember its surviving sibling so the retile can hand focus back.
    local previous = S.trees[key]

    -- Every window still open: seen in this pass (on show, parked, on
    -- another display) or skipped as a background tab.
    local open = {}
    for id in pairs(S.openIDs or {}) do open[id] = true end
    for _, win in ipairs(S.ghosts or {}) do open[win:id()] = true end
    local function away(id) return S.fullscreen[id] or S.offSpace[id] end

    -- Sets: a member on show here is the one its tile shows (the app
    -- switched tabs, or a group brought it out). Before the native tab
    -- handoff below, so a known member wins over a guess from frames.
    local rank = {}
    for i, fid in ipairs(Util.focusHistory) do rank[fid] = rank[fid] or i end
    local sets = {}
    for _, leaf in ipairs(Tree.leaves(previous)) do
        -- AXWindows can lag WindowServer at the first switch. Reserve the
        -- plain tile as a native set until its new shown member arrives.
        if not leaf.members and (S.nativeBackground or {})[leaf.windowID] and not valid[leaf.windowID] then
            leaf.members, leaf.kind = { leaf.windowID }, "native"
        end
        if leaf.members then sets[#sets + 1] = leaf end
    end
    local refocusSet = nil
    for _, leaf in ipairs(sets) do
        local old = leaf.windowID
        local pick = Tree.memberOnShow(leaf, valid, rank)
        if leaf.kind == "native" and leaf.rect then
            -- A torn-off selected tab cascades away. The member still at
            -- the tile keeps it, even if the torn-off one retains focus.
            for _, id in ipairs(leaf.members) do
                if valid[id] and Tabs.centredIn(byID[id]:frame(), leaf.rect) then pick = id break end
            end
        end
        if pick and pick ~= old then
            if not open[old] and not away(old) and wasFocused(old) then refocusSet = pick end
            showMember(leaf, pick, key)
        end
    end

    -- Switching, opening or closing a native tab swaps which window id is the
    -- live one, in the same place. A window that vanished and a new window of
    -- the same app now centred inside its tile are the same tile: hand it
    -- over (and its focus) instead of splitting a new one in.
    local before = Tree.collectIDs(previous)
    local beforeIDs = {}
    for _, leaf in ipairs(Tree.leaves(previous)) do beforeIDs[#beforeIDs + 1] = leaf.windowID end
    if S.cfg.debug then
        local removed, added = {}, {}
        for id in pairs(before) do if not valid[id] then removed[#removed + 1] = id end end
        for id in pairs(valid) do if not before[id] then added[#added + 1] = id end end
        if #removed > 0 or #added > 0 or #S.ghosts > 0 then
            Util.dlog("reconcile %s removed=%s added=%s ghosts=%s focus=%s",
                key:sub(-6), Util.idList(removed), Util.idList(added),
                Util.idList(S.ghosts, function(w) return w:id() end),
                Util.idList(Util.focusHistory):sub(1, 40))
        end
    end
    for _, oldID in ipairs(beforeIDs) do
        if not valid[oldID] then
            local _, leaf = Tree.ancestors(previous, oldID)
            local candidates = {}
            if leaf and leaf.rect then
                for _, win in ipairs(windows) do
                    candidates[#candidates + 1] = { id = win:id(), pid = win:pid(), win = win }
                end
                for _, win in ipairs(S.ghosts) do
                    candidates[#candidates + 1] = { id = win:id(), pid = win:pid(), win = win }
                end
            end
            local successor = Tabs.successor(Util.pidByID[oldID], leaf and leaf.rect, candidates, before,
                function(c) return c.win:frame() end,
                function(c, f)
                    Util.dlog("candidate %s for %s: frame=%d,%d,%d,%d rect=%d,%d,%d,%d", tostring(c.id),
                        tostring(oldID), f.x, f.y, f.w, f.h,
                        leaf.rect.x, leaf.rect.y, leaf.rect.w, leaf.rect.h)
                end)
            if successor then
                local newID, win = successor.id, successor.win
                Util.dlog("handoff %s -> %s", tostring(oldID), tostring(newID))
                valid[newID] = true
                byID[newID] = win
                Util.winByID[newID] = win
                Util.pidByID[newID] = win:pid()
                if leaf.members or open[oldID] then
                    -- In a set the new tab joins it as the old one's tab,
                    -- and the old one leaves only if it closed.
                    Tree.addTab(leaf, newID, oldID)
                    showMember(leaf, newID, key)
                    if not open[oldID] then
                        Tree.removeMember(leaf, oldID)
                        before[oldID] = nil
                    end
                else
                    Tree.replaceID(leaf, oldID, newID)
                    passFocus(oldID, newID, true)
                    before[oldID] = nil
                end
                before[newID] = true
            end
        end
    end

    -- A set's shown window closed: the next member still open takes over
    -- its tile, which stays where it is, and its focus.
    for _, leaf in ipairs(sets) do
        local old = leaf.windowID
        if not valid[old] and not open[old] and not away(old) then
            local nextID = Tree.memberAfter(leaf, old, 1, function(id) return open[id] end)
            if nextID then
                if wasFocused(old) then refocusSet = nextID end
                showMember(leaf, nextID, key)
                Tree.removeMember(leaf, old)
                before[old] = nil
            else
                -- Nothing left to show: a maximized tile kept for the
                -- next member (see init.lua's windowDestroyed) isn't.
                for k, maxID in pairs(S.maximized) do
                    if maxID == old then S.maximized[k], S.filled[k] = nil, nil end
                end
            end
        end
    end

    -- A set whose shown window is open but not on show here yet (a
    -- background tab the app is about to show, a member its group is
    -- bringing out) keeps its tile for up to SET_WAIT, with a pass at the
    -- end of it. One whose window has gone elsewhere (floated, or claimed
    -- by another workspace) leaves with its set below.
    local waiting = {}
    local now = hs.timer.secondsSinceEpoch()
    for _, leaf in ipairs(sets) do
        local id = leaf.windowID
        local inPlace = false
        if not valid[id] and open[id] and not away(id) and not S.autoFloat[id] then
            local n = Spaces.workspaceOf(id)
            inPlace = n == nil or "ws" .. tostring(n) == key
        end
        waitingSince[leaf] = inPlace and (waitingSince[leaf] or now) or nil
        if inPlace and now - waitingSince[leaf] < SET_WAIT then
            waiting[id] = true
            signatures[key] = nil
            if not waitTimer then
                waitTimer = hs.timer.doAfter(SET_WAIT, function()
                    waitTimer = nil
                    M.tileNow(true)
                end)
            end
        end
    end

    -- Windows whose app was just unhidden by hybrid workspace hiding reappear
    -- asynchronously (~50-100ms): keep their leaves in the tree (preserving
    -- column order, widths, and fullscreen state) until they arrive or expire.
    for _, leaf in ipairs(Tree.leaves(previous)) do
        local id = leaf.windowID
        if not valid[id] and not waiting[id] and not away(id) and not S.autoFloat[id]
           and Spaces.isUnhiding and Spaces.isUnhiding(id) then
            waiting[id] = true
            signatures[key] = nil
            if not waitTimer then
                waitTimer = hs.timer.doAfter(0.65, function()
                    waitTimer = nil
                    M.tileNow(true)
                end)
            end
        end
    end

    -- Members other than the shown one found on show: the kind decides
    -- (see Tree.registerKind). Ones it lets go are tiled as new windows.
    -- Strays (torn-off tabs) are let go: they don't join a focused group.
    local letGo = {}
    for _, leaf in ipairs(sets) do
        local strays = {}
        for _, id in ipairs(leaf.members or {}) do
            if id ~= leaf.windowID and valid[id] then strays[#strays + 1] = id letGo[id] = true end
        end
        local handler = #strays > 0 and Tree.kinds[leaf.kind]
        if handler and handler.strays then handler.strays(leaf, key, strays) end
    end

    -- Windows that left the tree but are still open keep focus.
    for id in pairs(before) do
        if not valid[id] and not waiting[id] and not S.autoFloat[id] and not S.openIDs[id]
           and wasFocused(id) then
            pendingRefocus = Scroll.afterClose(key, previous, id, valid)
                or siblingToFocus(previous, id, valid) or pendingRefocus
            Util.dlog("closed focused %s -> refocus %s", tostring(id), tostring(pendingRefocus))
            break
        end
    end
    pendingRefocus = refocusSet or pendingRefocus

    -- Windows leaving for another macOS Space (full screen) remember their
    -- slots, taken out one at a time after the closed ones so that putting
    -- them back in reverse undoes it. A set goes with its shown window,
    -- every member kept until then.
    local awayIDs = {}
    for _, leaf in ipairs(Tree.leaves(previous)) do
        local id = leaf.windowID
        if not valid[id] and away(id) then awayIDs[#awayIDs + 1] = id end
    end
    local keep = valid
    if #awayIDs > 0 or next(waiting) then
        table.sort(awayIDs)
        keep = {}
        for id in pairs(valid) do keep[id] = true end
        for id in pairs(waiting) do keep[id] = true end
        for _, id in ipairs(awayIDs) do
            local _, leaf = Tree.ancestors(previous, id)
            for _, m in ipairs(leaf.members or { id }) do keep[m] = true end
        end
    end
    previous = Tree.prune(previous, keep, open)
    for _, id in ipairs(awayIDs) do
        rememberSlot(key, previous, id)
        previous = Tree.removeID(previous, id)
    end

    local tree = Restore.rebuild(key, previous, valid)
    -- Park restored members before this pass places any windows.
    for _, leaf in ipairs(Tree.leaves(tree)) do
        local handler = Tree.kinds[leaf.kind]
        if leaf.kind == "group" and handler and handler.strays then
            handler.strays(leaf, key, {})
            -- A close can unpark its replacement during this very pass.
            byID[leaf.windowID] = byID[leaf.windowID] or Util.windowFor(leaf.windowID)
        end
    end
    local present = Tree.collectIDs(tree)
    -- A window going in can bring its whole set back (see Tree.leaf).
    local function nowPresent(id)
        local _, leaf = Tree.ancestors(tree, id)
        for _, m in ipairs(leaf and leaf.members or { id }) do present[m] = true end
    end

    -- Windows back from another Space return to their slots, latest first.
    local returning = {}
    for _, win in ipairs(windows) do
        local id = win:id()
        local s = S.slots[id]
        if s and not present[id] then
            S.slots[id] = nil
            if s.key == key then returning[#returning + 1] = { id = id, seq = s.seq, slot = s.slot } end
        end
    end
    table.sort(returning, function(a, b) return a.seq > b.seq end)
    for _, r in ipairs(returning) do
        local inserted
        tree, inserted = Tree.insertSlot(tree, r.id, r.slot)
        if inserted then nowPresent(r.id) end
    end

    local newcomers = {}
    for _, win in ipairs(windows) do
        local id = win:id()

        if not present[id] then
            newcomers[id] = true
            -- A window arriving from another display or workspace leaves
            -- that tree (only its own workspace's pass lists it).
            for otherKey, other in pairs(S.trees) do
                if otherKey ~= key and Tree.treeContains(other, id) then
                    S.trees[otherKey] = Tree.removeID(other, id)
                    signatures[otherKey] = nil
                end
            end

            -- A pseudo rule pseudotiles a window the first time it goes
            -- into a tree, at the size it opened with (its leaf takes it
            -- from pseudoAway).
            if not pseudoRuled[id] and Util.rulesFor(win).pseudo then
                pseudoRuled[id] = true
                local f = S.floatingFrames[id]
                S.pseudoAway[id] = S.pseudoAway[id] or { w = f.w, h = f.h }
            end

            if not tree then
                tree = Tree.leaf(id)
            else
                -- A new window is usually focused before we retile, so walk
                -- the focus history for the most recent window already tiled.
                local target = S.nativeTornBeside and S.nativeTornBeside[id]
                if S.nativeTornBeside then S.nativeTornBeside[id] = nil end
                if target and not Tree.treeContains(tree, target) then target = nil end

                for _, fid in ipairs(Util.focusHistory) do
                    if not target and fid ~= id and Tree.treeContains(tree, fid) then
                        target = fid
                        break
                    end
                end

                target = target or Tree.rightmostLeafID(tree)

                -- Split the previously focused tile along its longer axis;
                -- the mouse picks which side the new window goes on. A
                -- preselection decides both instead, once.
                local inserted = false
                local p = S.presel
                local scrolling = Scroll.enabled(key)
                if p and p.key == key and Tree.treeContains(tree, p.id) then
                    S.presel = nil
                    if scrolling then
                        tree, inserted = Scroll.insert(tree, p.id, id, p.side)
                    else
                        tree, inserted = Tree.insertBeside(tree, p.id, id, p.side)
                    end
                end
                local _, targetLeaf = Tree.ancestors(tree, target)
                -- A window opened while a group was focused joins that group.
                if not inserted and not letGo[id] and targetLeaf and targetLeaf.kind == "group" then
                    Tree.addMember(targetLeaf, id, "group")
                    showMember(targetLeaf, id, key)
                    inserted = true
                end
                -- Columns: a new column right of the focused one, like niri.
                if not inserted and scrolling then
                    tree, inserted = Scroll.insert(tree, target, id, "right")
                end
                if not inserted and targetLeaf and targetLeaf.rect then
                    tree, inserted = Tree.insertBeside(tree, target, id,
                        splitSide(targetLeaf.rect, hs.mouse.absolutePosition()))
                end

                if not inserted then
                    tree, inserted = Tree.insertAt(tree, target, id, 0)
                end

                -- Defensive fallback; target should always be in the tree.
                if not inserted then
                    local fallback = Tree.rightmostLeafID(tree)
                    tree = select(1, Tree.insertAt(tree, fallback, id, 0))
                end
            end

            nowPresent(id)
        end
    end

    S.trees[key] = tree
    S.keyIndex = {}
    return tree, byID, newcomers
end

local function inset(rect, amount)
    return hs.geometry.rect(
        rect.x + amount,
        rect.y + amount,
        math.max(1, rect.w - amount * 2),
        math.max(1, rect.h - amount * 2)
    )
end

local function framesMatch(a, b)
    return math.abs(a.x - b.x) <= 1 and math.abs(a.y - b.y) <= 1
        and math.abs(a.w - b.w) <= 1 and math.abs(a.h - b.h) <= 1
end

-- Where window `win` (`id`) is: WindowServer's word, else its app's.
local function boundsOf(win, id)
    local frames = Util.native and Util.native("frames")
    local wsBounds = frames and frames.bounds and frames.bounds({ id })
    return (wsBounds and wsBounds[id]) or win:frame()
end

local function bundleOf(win)
    local app = win and win.application and win:application()
    local bid = app and app.bundleID and app:bundleID()
    return (bid and bid ~= "") and bid or nil
end

-- Per-workspace verification generation & active timer (replaces per-window
-- blind retries with transactional readback, min-size learning, adjusted
-- retries, and rollback/auto-float recovery).
local passGen = {}     -- key -> monotonic generation
local passTimers = {}  -- key -> active hs.timer
local activeTx = nil   -- current user mutation transaction during tileNow

local function cancelPassVerify(key)
    if not key then return end
    passGen[key] = (passGen[key] or 0) + 1
    if passTimers[key] then
        passTimers[key]:stop()
        passTimers[key] = nil
    end
end

local function cancelAllPassVerify()
    for k, t in pairs(passTimers) do
        if t then t:stop() end
        passGen[k] = (passGen[k] or 0) + 1
    end
    passTimers = {}
end

local function plainRect(r)
    return r and { x = r.x, y = r.y, w = r.w, h = r.h } or nil
end

local function readActualFrames(ids, byID)
    local out = {}
    if #ids == 0 then return out end
    local frames = Util.native and Util.native("frames")
    local wsBounds = frames and frames.bounds and frames.bounds(ids) or nil
    for _, id in ipairs(ids) do
        local f = (wsBounds and wsBounds[id]) or nil
        if not f then
            local win = (byID and byID[id]) or Util.winByID[id]
            if win and win.id and win:id() == id and win.frame then
                f = win:frame()
            end
        end
        if f and (f.w or 0) > 0 and (f.h or 0) > 0 then
            out[id] = { x = f.x, y = f.y, w = f.w, h = f.h }
        end
    end
    return out
end

-- Floats windows that `LayoutFit` dropped on an automatic pass (no manual
-- override persisted, so a wider display can tile them again). Off-screen or
-- parked windows are centred on `screen` at their own size; on-screen ones
-- float in place.
local function floatDropped(dropIDs, byID, screen)
    if not dropIDs or #dropIDs == 0 then return end
    local sf = screen and screen:frame()
    for _, did in ipairs(dropIDs) do
        S.autoFloat[did] = true
        S.applied[did] = nil
        Discover.cancelLayoutCheck(did)
        local win = (byID and byID[did]) or Util.winByID[did]
        if win and win.id and win:id() == did and sf then
            local f = win:frame()
            if f and f.w > 0 and f.h > 0 then
                local ox = math.min(f.x + f.w, sf.x + sf.w) - math.max(f.x, sf.x)
                local oy = math.min(f.y + f.h, sf.y + sf.h) - math.max(f.y, sf.y)
                local visibleArea = (ox > 0 and oy > 0) and (ox * oy) or 0
                if visibleArea < (f.w * f.h) * 0.5 then
                    local w = math.min(f.w, sf.w)
                    local h = math.min(f.h, sf.h)
                    local cx = sf.x + (sf.w - w) / 2
                    local cy = sf.y + (sf.h - h) / 2
                    Util.setFrame(win, { x = cx, y = cy, w = w, h = h }, 0)
                end
            end
            byID[did] = nil
        end
    end
    if Border.sync then Border.sync() end
    if Float.raiseFloating then Float.raiseFloating() end
end

local tileNow -- forward declaration

-- Restores trees and pre-mutation frames after a refused user action and
-- signals the refusal visually via Border.flashError.
local function rollbackTransaction(tx, conflictID, reason)
    if not tx then return end
    for k, snap in pairs(tx.snapshots or {}) do
        cancelPassVerify(k)
        S.trees[k] = Tree.clone(snap)
        signatures[k] = nil
    end
    S.keyIndex = {}
    if tx.onRollback then
        pcall(tx.onRollback)
    end
    S.settleUntil = hs.timer.secondsSinceEpoch() + BSP_SETTLE
    for id, f in pairs(tx.beforeFrames or {}) do
        S.applied[id] = nil
        local win = Util.winByID[id] or (Util.windowFor and Util.windowFor(id))
        if win and win.id and win:id() == id then
            Util.setFrame(win, f, 0)
        end
    end
    Tree.saveTrees()
    Focus.invalidateWindowCache()
    Groupbar.update()
    if Border.flashError then
        Border.flashError(conflictID or tx.focusID, reason)
    end
    Util.dlog("rolled back user mutation: conflict=%s reason=%s", tostring(conflictID), tostring(reason))
end

-- Runs a bounded verification readback for a laid-out workspace pass, learning
-- observed min-sizes/fixed-sizes, retrying once with adjusted ratios when
-- needed, rolling back user mutations on refusal, or auto-floating unplaceable
-- windows on automatic passes.
local function scheduleVerifyPass(key, screen, usableFrame, targets, byID, tx, animating, adjusted)
    if not key or not targets or #targets == 0 then return end
    cancelPassVerify(key)
    local gen = passGen[key]
    local started = hs.timer.secondsSinceEpoch()
    local delays = { 0.15 + (animating or 0), 0.35, 0.7 }
    local targetIDs = {}
    for i, t in ipairs(targets) do targetIDs[i] = t.id end

    -- Track pending check entries in Discover.layoutChecks so external callers
    -- (like applyTree's unchanged-target shortcut or cancelLayoutCheck) stay in sync.
    local pending = {
        key = key,
        gen = gen,
        started = started,
        timer = { stop = function() cancelPassVerify(key) end },
    }
    for _, t in ipairs(targets) do
        Discover.layoutChecks[t.id] = { key = t.rectKey, started = started, timer = pending.timer }
    end

    local function clearChecks()
        for _, t in ipairs(targets) do
            local cur = Discover.layoutChecks[t.id]
            if cur and cur.started == started then Discover.layoutChecks[t.id] = nil end
        end
    end

    local function check(step)
        passTimers[key] = hs.timer.doAfter(delays[step], function()
            if passGen[key] ~= gen then return end
            passTimers[key] = nil
            if not S.tilingEnabled or not S.running.windowFilter
               or S.dragState or (hs.mouse and hs.mouse.getButtons and hs.mouse.getButtons().left)
               or (S.lastMouseTime or 0) > started then
                clearChecks()
                return
            end

            -- Filter to still-live, non-floating, on-screen tiled targets whose
            -- tree leaf still expects the target rect.
            local liveTargets, liveIDs = {}, {}
            for _, t in ipairs(targets) do
                local win = byID[t.id] or Util.winByID[t.id]
                local _, leaf, lkey = Tree.findByID(t.id)
                if win and win.id and win:id() == t.id and not S.autoFloat[t.id]
                   and not Spaces.isHidden(t.id) and not S.fullscreen[t.id]
                   and lkey == key and leaf and leaf.rect
                   and framesMatch(leaf.windowRect or leaf.fullRect or leaf.pseudoRect or leaf.rect, t.rect) then
                    liveTargets[#liveTargets + 1] = t
                    liveIDs[#liveIDs + 1] = t.id
                end
            end
            if #liveTargets == 0 then
                clearChecks()
                return
            end

            local actual = readActualFrames(liveIDs, byID)
            local gap = (S.cfg and S.cfg.tiling and S.cfg.tiling.innerGap) or 5
            local v = Fit.validateFrames(liveTargets, actual, usableFrame, gap)

            if v.accepted then
                for _, t in ipairs(liveTargets) do
                    S.applied[t.id] = t.rectKey
                    local win = byID[t.id] or Util.winByID[t.id]
                    if actual[t.id] then
                        Fit.recordAccepted(t.id, bundleOf(win), actual[t.id])
                    end
                end
                clearChecks()
                return
            end

            -- On step 1, give slow apps a nudge + second settle sample before
            -- declaring a hard refusal (apps often report intermediate frames).
            if step < #delays then
                local nudged = false
                for _, t in ipairs(liveTargets) do
                    local ref = v.refusals[t.id]
                    if ref then
                        local win = byID[t.id] or Util.winByID[t.id]
                        if win and win.isVisible and win:isVisible()
                           and not (win.isFullScreen and win:isFullScreen())
                           and not Util.isPictureInPicture(win) then
                            Util.setFrame(win, t.rect, 0)
                            nudged = true
                        end
                    end
                end
                if nudged then
                    S.settleUntil = hs.timer.secondsSinceEpoch() + BSP_SETTLE
                    Focus.invalidateWindowCache()
                end
                check(step + 1)
                return
            end

            -- Final settle step failed: learn real floors from WindowServer readback.
            clearChecks()
            local learned = false
            local fixedDrops = {}
            for id, ref in pairs(v.refusals) do
                local win = byID[id] or Util.winByID[id]
                local bid = bundleOf(win)
                if Fit.recordRefusal(id, bid, ref.actual, ref.target, ref.before) then
                    learned = true
                end
                if win and Fit.isFixedSize(win, ref.actual) then
                    fixedDrops[#fixedDrops + 1] = id
                end
            end

            local isUser = tx and tx.policy == "user"
            local tree = S.trees[key]

            -- If we learned a new floor and haven't tried an adjusted pass yet,
            -- re-judge with the new floor (resizes stop smoothly at the real min).
            if not adjusted and learned and tree and screen then
                local skipIDs, groupInsets = {}, {}
                local maxID = S.maximized[key]
                if maxID then skipIDs[maxID] = true end
                for _, l in ipairs(Tree.leaves(tree)) do
                    if l.pseudo then skipIDs[l.windowID] = true end
                    if l.groupInset and l.groupInset > 0 then groupInsets[l.windowID] = l.groupInset end
                end
                local focusedID = Util.focusHistory and Util.focusHistory[1] or nil
                local verdict = Fit.judge({
                    tree = tree,
                    rect = usableFrame,
                    policy = isUser and "user" or "automatic",
                    protectedIDs = focusedID and { [focusedID] = true } or {},
                    skipIDs = skipIDs,
                    groupInsets = groupInsets,
                })
                if verdict.status == "fits" or verdict.status == "reshaped" then
                    S.trees[key] = verdict.tree
                    S.keyIndex = {}
                    signatures[key] = nil
                    for _, t in ipairs(liveTargets) do S.applied[t.id] = nil end
                    tileNow(false, screen:getUUID(), tx and {
                        policy = tx.policy,
                        keys = tx.keys,
                        snapshots = tx.snapshots,
                        beforeFrames = tx.beforeFrames,
                        focusID = tx.focusID,
                        onRollback = tx.onRollback,
                        adjusted = true,
                    } or { policy = "automatic", adjusted = true })
                    return
                elseif not isUser and verdict.status == "cannotFit" and verdict.drop and #verdict.drop > 0 then
                    floatDropped(verdict.drop, byID, screen)
                    S.trees[key] = verdict.rest
                    S.keyIndex = {}
                    signatures[key] = nil
                    tileNow(false, screen:getUUID(), { policy = "automatic", adjusted = true })
                    return
                end
            end

            if isUser then
                rollbackTransaction(tx, v.conflict, v.reason)
                return
            end

            -- Automatic pass that still has fixed-size or overlapping windows:
            -- auto-float the conflicting window(s) rather than leaving overlaps.
            if #fixedDrops > 0 and tree and #Tree.leaves(tree) > 1 then
                floatDropped(fixedDrops, byID, screen)
                for _, did in ipairs(fixedDrops) do
                    S.trees[key] = Tree.removeID(S.trees[key], did)
                end
                S.keyIndex = {}
                signatures[key] = nil
                tileNow(false, screen and screen:getUUID(), { policy = "automatic", adjusted = true })
                return
            end
            if #v.overlaps > 0 and tree and #Tree.leaves(tree) > 1 then
                local dropID = v.conflict or v.overlaps[1][2]
                if dropID then
                    floatDropped({ dropID }, byID, screen)
                    S.trees[key] = Tree.removeID(S.trees[key], dropID)
                    S.keyIndex = {}
                    signatures[key] = nil
                    tileNow(false, screen and screen:getUUID(), { policy = "automatic", adjusted = true })
                    return
                end
            end
            Util.dlog("frame did not settle for %s (%s)", tostring(v.conflict), tostring(v.reason))
        end)
    end
    check(1)
end

-- Standalone per-window verification fallback for non-BSP layouts (scrolling,
-- master, monocle) when calling applyTree directly.
local function verifySingleWindow(win, rect, rectKey, animating)
    local id = win:id()
    Discover.cancelLayoutCheck(id)
    local pending = { key = rectKey, started = hs.timer.secondsSinceEpoch() }
    Discover.layoutChecks[id] = pending
    local delays = { 0.15 + (animating or 0), 0.35, 0.7 }
    local function check(step)
        pending.timer = hs.timer.doAfter(delays[step], function()
            if Discover.layoutChecks[id] ~= pending then return end
            local _, leaf, key = Tree.findByID(id)
            if not S.tilingEnabled or not S.running.windowFilter or win:id() ~= id
               or S.autoFloat[id] or S.dragState or (hs.mouse and hs.mouse.getButtons and hs.mouse.getButtons().left)
               or (S.lastMouseTime or 0) > pending.started
               or not leaf or not leaf.rect
               or not framesMatch(leaf.windowRect or leaf.fullRect or leaf.pseudoRect or leaf.rect, rect) then
                Discover.layoutChecks[id] = nil
                return
            end
            local frames = Util.native and Util.native("frames")
            local wsBounds = frames and frames.bounds and frames.bounds({ id })
            local curFrame = (wsBounds and wsBounds[id]) or win:frame()
            if curFrame and framesMatch(curFrame, rect) then
                S.applied[id] = rectKey
                Discover.layoutChecks[id] = nil
                Fit.recordAccepted(id, bundleOf(win), curFrame)
            elseif step < #delays then
                local screen = win:screen()
                if not screen or key ~= Tree.keyForScreen(screen)
                   or not win:isVisible() or win:isFullScreen() or Util.isPictureInPicture(win) then
                    Discover.layoutChecks[id] = nil
                    return
                end
                S.settleUntil = hs.timer.secondsSinceEpoch() + BSP_SETTLE
                Util.setFrame(win, rect, 0)
                Focus.invalidateWindowCache()
                check(step + 1)
            else
                if curFrame then
                    Fit.recordRefusal(id, bundleOf(win), curFrame, rect, nil)
                end
                Discover.layoutChecks[id] = nil
                Util.dlog("frame did not settle for %s after retries", tostring(id))
            end
        end)
    end
    check(1)
end

local snapNew = {} -- window id -> true for brand-new windows that should snap into their tile

local function markNewWindow(id)
    if id then snapNew[id] = true end
end

-- `full` is { id =, rect = } for the workspace's maximized window: it gets
-- the whole area, while its tile (`rect`) is kept for navigation and for
-- coming back to. A pseudotiled window gets its own size, centred in its
-- tile. `opts` (hyprspoon/scroll.lua) can set `duration` in place of the
-- animation option, and `dx`: start that far along from the tile and ease in.
-- `bounds` is an optional WindowServer {[id] = rect} map to avoid per-window AX frame reads.
local function applyTree(node, rect, byID, full, opts, bounds, collected)
    if not node then return end

    -- Remembered so resizing knows each split's and tile's size.
    node.rect = rect

    if Tree.isLeaf(node) then
        node.fullRect, node.pseudoRect = nil, nil
        if full and full.id == node.windowID then
            node.fullRect = full.rect
            rect = full.rect
        elseif node.pseudo then
            local p = Tree.pseudoRect(rect, node.pseudo)
            rect = hs.geometry.rect(p.x, p.y, p.w, p.h)
            node.pseudoRect = rect
        end
        Groupbar.prepare(node, rect)
        if node.kind == "group" and (node.groupInset or 0) > 0 then
            local height = math.min(node.groupInset, math.max(0, rect.h - 1))
            rect = hs.geometry.rect(rect.x, rect.y + height, rect.w, rect.h - height)
        end
        -- Resize adoption compares with the content frame, including a bar.
        node.windowRect = rect
        local win = byID[node.windowID]
        if win then
            local id = node.windowID
            local rectKey = string.format("%.0f,%.0f,%.0f,%.0f", rect.x, rect.y, rect.w, rect.h)
            local before = (bounds and bounds[id]) or nil
            if S.applied[id] == rectKey then
                if collected then
                    collected[#collected + 1] = {
                        id = id,
                        rect = plainRect(rect),
                        rectKey = rectKey,
                        before = plainRect(before),
                        pseudo = node.pseudo ~= nil or (full and full.id == id) == true,
                        moved = false,
                        duration = 0,
                    }
                end
                return
            end
            local pending = Discover.layoutChecks[id]
            if pending and pending.key == rectKey and not S.instantLayout
               and S.lastMouseTime <= pending.started and not collected then
                return
            end
            Discover.cancelLayoutCheck(id)
            local native = Util.native("frames")
            -- setFrame is several accessibility calls and fires windowMoved,
            -- so leave windows that are already in place alone. A scroll
            -- (`opts`) with native frames leaves even that to the app's
            -- queue, so the main thread never waits on a busy app for it.
            local moved, resized = true, false
            if not (opts and native) then
                local f = before or win:frame()
                before = before or f
                if f then
                    moved = math.abs(f.x - rect.x) > 1 or math.abs(f.y - rect.y) > 1
                    resized = math.abs(f.w - rect.w) > 1 or math.abs(f.h - rect.h) > 1
                end
            end
            -- setFrame is size, position, size; one call is enough when only
            -- one of them changes. Only setFrame animates. hyprspoon.native.frames
            -- makes the same choice itself, off the main thread.
            local duration = opts and opts.duration or Anim.windowDuration()
            if S.dragState or S.instantLayout or hs.mouse.getButtons().left
               or (snapNew[id] and not (opts and opts.dx)) then
                duration = 0
            end
            snapNew[id] = nil
            if opts and opts.dx and duration > 0 then
                moved = true
                Util.setFrame(win, rect, duration,
                    { x = rect.x + opts.dx, y = rect.y, w = rect.w, h = rect.h })
            elseif native and (moved or resized) then
                Util.setFrame(win, rect, duration)
            elseif duration > 0 and (moved or resized) then
                win:setFrame(rect, duration)
            elseif moved and resized then
                win:setFrame(rect, 0)
            elseif moved then
                win:setTopLeft(rect)
            elseif resized then
                win:setSize(rect)
            end
            if collected then
                if moved or resized then S.applied[id] = nil else S.applied[id] = rectKey end
                collected[#collected + 1] = {
                    id = id,
                    rect = plainRect(rect),
                    rectKey = rectKey,
                    before = plainRect(before),
                    pseudo = node.pseudo ~= nil or (full and full.id == id) == true,
                    moved = moved or resized,
                    duration = native and duration or 0,
                }
            elseif moved or resized then
                S.applied[id] = nil
                verifySingleWindow(win, hs.geometry.copy(rect), rectKey, native and duration or 0)
            else
                S.applied[id] = rectKey
            end
        end
        return
    end

    local gap = S.cfg.tiling.innerGap
    local ratio = math.max(S.cfg.tiling.minRatio,
        math.min(S.cfg.tiling.maxRatio, node.ratio or 0.5))
    node.ratio = ratio

    if node.split == "vertical" then
        local g = math.min(gap, math.max(0, rect.w - 2))
        local usable = math.max(1, rect.w - g)
        local first = usable > 1 and math.max(1, math.min(usable - 1, math.floor(usable * ratio))) or 1

        local aRect = hs.geometry.rect(rect.x, rect.y, first, rect.h)
        local bRect = hs.geometry.rect(
            rect.x + first + g,
            rect.y,
            math.max(1, usable - first),
            rect.h
        )

        applyTree(node.a, aRect, byID, full, opts, bounds, collected)
        applyTree(node.b, bRect, byID, full, opts, bounds, collected)
    else
        local g = math.min(gap, math.max(0, rect.h - 2))
        local usable = math.max(1, rect.h - g)
        local first = usable > 1 and math.max(1, math.min(usable - 1, math.floor(usable * ratio))) or 1

        local aRect = hs.geometry.rect(rect.x, rect.y, rect.w, first)
        local bRect = hs.geometry.rect(
            rect.x,
            rect.y + first + g,
            rect.w,
            math.max(1, usable - first)
        )

        applyTree(node.a, aRect, byID, full, opts, bounds, collected)
        applyTree(node.b, bRect, byID, full, opts, bounds, collected)
    end
end

-- Works out every tile's rect in `rect` without moving any window.
local function layOut(tree, rect)
    applyTree(tree, rect, {})
end

-- Per workspace, the windows its last pass tiled (experimental.captureRetile):
-- one not among them is new there, and fades in at its tile rather than
-- gliding from where it opened.
local captureTiled = {}

-- Per workspace, the latest pass (a counter), so only its windows move once
-- its pictures are up, and when its retile was asked for: while one may
-- still be on show, every pass goes to it, so its tiles glide on to where
-- this one puts them even if the windows themselves are there already.
local retileSerial, retileAt = {}, {}
local RETILE_SHOWN_FOR = 0.6

local function overlapsRect(a, b)
    return a.x < b.x + b.w and a.x + a.w > b.x and a.y < b.y + b.h and a.y + a.h > b.y
end

local function plain(r)
    return { x = r.x, y = r.y, w = r.w, h = r.h }
end

-- experimental.captureRetile, for every layout: when a pass on `screen`
-- moves tiles of workspace `key`, pictures of them glide there instead of
-- the windows easing. `plan` lists the workspace's tiles, each { id =,
-- win =, to = the window's new frame }, and for a window out of sight
-- (scrolled away and parked) `away = true` with `from`, where its picture
-- starts: it has none to take, so it glides in with the one kept as it
-- went, or pops in once its window is there. `byID` is the workspace's
-- windows, `animates` whether the pass would animate at all, and
-- `makePlan()` returns `plan` (only called when pictures are on). The
-- capture runs off the main thread;
-- `apply(up)` moves the windows when it's done (at once if `up`, else as
-- without pictures), unless a later pass has come since. True if it took
-- the pass over; false to apply it as usual.
local function captureRetile(key, screen, byID, animates, makePlan, apply)
    local before = captureTiled[key]
    local nextTiled = {}
    for id in pairs(byID) do nextTiled[id] = true end
    -- Preserve already-tiled IDs still kept in this workspace's tree (e.g.
    -- waiting on async hybrid unhide or set handoff) or remembered in slots
    -- while off-Space, so they don't replay the pop-in animation on return.
    if before and S.trees[key] then
        for id in pairs(Tree.collectIDs(S.trees[key])) do
            if before[id] then nextTiled[id] = true end
        end
    end
    if before and S.slots then
        for id, s in pairs(S.slots) do
            if s.key == key and before[id] then nextTiled[id] = true end
        end
    end
    captureTiled[key] = nextTiled
    -- Any pass supersedes the ones still waiting for their pictures.
    local serial = (retileSerial[key] or 0) + 1
    retileSerial[key] = serial
    if not (S.cfg.experimental or {}).captureRetile or not animates or S.dragState
       or S.instantLayout or hs.mouse.getButtons().left then
        return false
    end
    local plan = makePlan()
    local sf = screen:frame()
    local now = hs.timer.secondsSinceEpoch()
    local tiles, moved = {}, now - (retileAt[key] or 0) < RETILE_SHOWN_FOR
    local ids = {}
    for i, p in ipairs(plan) do ids[i] = p.id end
    -- Where the windows are, from WindowServer: asking each app (win:frame())
    -- held every key up by a round trip per tile.
    local Slide = require("hyprspoon.slide")
    local bounds = Slide.bounds(ids) or {}
    for _, p in ipairs(plan) do
        local win, to = p.win, p.to
        if win and to then
            if p.away then
                -- Out of sight: only coming into view moves anything.
                if overlapsRect(to, sf) then moved = true end
                tiles[#tiles + 1] = {
                    wid = p.id,
                    from = plain(p.from or to),
                    to = plain(to),
                    away = true,
                    ring = Border.ringFor(win, true),
                }
            else
                local f = bounds[p.id] or win:frame()
                -- Only windows on show: a parked one has no picture to take.
                if overlapsRect(f, sf) then
                    -- After a reload nothing counts as new; a brand-new window
                    -- (`snapNew[id]`) still pops in cleanly even on an empty workspace.
                    -- A window completing a hybrid workspace-switch unhide is never new.
                    local unhiding = Spaces.isUnhiding and Spaces.isUnhiding(p.id)
                    local new = not unhiding and ((before ~= nil and not before[p.id]) or snapNew[p.id] == true)
                    if new or not framesMatch(f, to) then moved = true end
                    tiles[#tiles + 1] = {
                        wid = p.id,
                        from = plain(f),
                        to = plain(to),
                        appear = new,
                        -- The overlay hides the real ring: drawn with the picture.
                        ring = Border.ringFor(win),
                    }
                end
            end
        end
    end
    if not moved then return false end
    local started = Slide.retile(screen, tiles, function(up)
        if retileSerial[key] ~= serial then return end
        local was = S.applyingLayout
        S.applyingLayout = true
        local ok, err = xpcall(apply, debug.traceback, up)
        S.applyingLayout = was
        if not ok then Errors.note("a retile", err) end
        Focus.invalidateWindowCache()
    end)
    if started then retileAt[key] = now end
    return started
end

-- The tiles on show on `screen`, where they are now: { id =, win =, frame =,
-- key = }, or nil where they can't stand in for the display (a maximized window,
-- a scratchpad over a workspace, tiling off).
local function tilesOnShow(screen)
    if not S.tilingEnabled or not S.running.windowFilter then return nil end
    local key, uuid = Tree.keyForScreen(screen), screen:getUUID()
    if not key or S.untiled[key] or S.maximized[key] or not S.trees[key] then return nil end
    if Spaces.beneath and Spaces.beneath(uuid) then return nil end
    local ids = {}
    for _, leaf in ipairs(Tree.leaves(S.trees[key])) do
        local id = leaf.windowID
        if not Spaces.isHidden(id) and not S.fullscreen[id] and not S.offSpace[id] and not S.autoFloat[id] then
            ids[#ids + 1] = id
        end
    end
    if #ids == 0 then return nil end
    local bounds = require("hyprspoon.slide").bounds(ids) or {}
    -- Not a parked window's last sliver (offFrame in native/slide.m).
    local sf, out = inset(screen:frame(), 8), {}
    for _, id in ipairs(ids) do
        local f, win = bounds[id], Util.winByID[id]
        if f and win and overlapsRect(f, sf) then out[#out + 1] = { id = id, win = win, frame = f, key = key } end
    end
    return #out > 0 and out or nil
end

-- The display of the window last focused, if it's tiled.
local function focusedUUID()
    local _, _, key = Tree.findByID(Util.focusHistory[1])
    return key and Tree.keyUUID(key) or nil
end

-- experimental.captureRetile.cover: covers new window `win` where its app
-- opened it with pictures of the tiles, taken beforehand, until the retile that
-- places it carries them on. Only one that will be tiled here.
local function coverNew(win)
    local opt = (S.cfg.experimental or {}).captureRetile
    if type(opt) ~= "table" or not opt.cover or Anim.windowDuration() <= 0 then return false end
    if S.dragState or S.instantLayout or S.overviewOpen or spaceMoveTimer or hs.mouse.getButtons().left then return false end
    local id = win:id()
    if not id or Tree.findByID(id) or Spaces.isHidden(id) or Util.windowKind(win) ~= "standard" then return false end
    local rule = Util.rulesFor(win)
    if rule.workspace or rule.float or rule.pin or Float.shouldFloat(win) then return false end
    local f = boundsOf(win, id)
    if not f then return false end
    local x, y = f.x + f.w / 2, f.y + f.h / 2
    for _, screen in ipairs(hs.screen.allScreens()) do
        local ff = screen:fullFrame()
        if x >= ff.x and x < ff.x + ff.w and y >= ff.y and y < ff.y + ff.h then
            local tiles = {}
            for i, t in ipairs(tilesOnShow(screen) or {}) do
                tiles[i] = { wid = t.id, from = plain(t.frame), to = plain(t.frame), ring = Border.ringFor(t.win) }
            end
            return #tiles > 0 and require("hyprspoon.slide").cover(screen, tiles) or false
        end
    end
    return false
end

-- A BSP pass: `tree` in `area` (see captureRetile).
local function captureTree(key, screen, tree, area, byID, full)
    return captureRetile(key, screen, byID, Anim.windowDuration() > 0, function()
        -- Every tile's rect, without moving a window.
        applyTree(tree, area, {}, full)
        local plan = {}
        for _, leaf in ipairs(Tree.leaves(tree)) do
            plan[#plan + 1] = { id = leaf.windowID, win = byID[leaf.windowID], to = leaf.windowRect }
        end
        return plan
    end, function(up)
        applyTree(tree, area, byID, full, up and { duration = 0 } or nil)
    end)
end

-- `onlyScreenUUID` limits the pass to one screen (resizes, swaps and split
-- flips only ever affect the layout of the window's own screen).
-- `tx` is an optional transaction table for verified user mutations (rollback
-- on refusal) or adjusted retries.
tileNow = function(onlyIfChanged, onlyScreenUUID, tx)
    if not S.tilingEnabled or not S.running.windowFilter or spaceMoveTimer then
        return
    end
    if S.applyingLayout then
        -- A layout request arriving mid-pass (e.g. from a synchronous event or
        -- workspace switch) must not be dropped silently; run it right after.
        if retileAfterPass then
            retileAfterPass.onlyIfChanged = retileAfterPass.onlyIfChanged and (onlyIfChanged == true)
            if retileAfterPass.onlyScreenUUID ~= onlyScreenUUID then
                retileAfterPass.onlyScreenUUID = nil
            end
            if tx then retileAfterPass.tx = tx end
        else
            retileAfterPass = { onlyIfChanged = onlyIfChanged == true, onlyScreenUUID = onlyScreenUUID, tx = tx }
        end
        return
    end

    S.applyingLayout = true
    local prevTx = activeTx
    activeTx = tx
    local changed = false
    local rolledBack = false

    -- An error mid-pass must not leave applyingLayout set, or every later
    -- retile would be skipped. Run guarded, report, and force the next pass.
    local function pass()
    local byScreen = Discover.windowsByScreen(onlyScreenUUID)

    for _, screen in ipairs(hs.screen.allScreens()) do
        local uuid = screen:getUUID()
        if onlyScreenUUID and uuid ~= onlyScreenUUID then goto nextScreen end
        local windows = byScreen[uuid] or {}
        local key = Tree.keyForScreen(screen)
        if not key or S.untiled[key] then goto nextScreen end
        if #windows == 0 then
            -- Never keep a stale signature or pending verification for an
            -- emptied workspace: if the same window returns later (from
            -- minimize, hide, or unpark), tileNow(true) must lay it out again.
            signatures[key] = nil
            cancelPassVerify(key)
            for id in pairs(Tree.collectIDs(S.trees[key])) do
                Discover.cancelLayoutCheck(id)
            end
            -- If a solo group's shown member closed, its surviving members are
            -- parked (groupHidden) and excluded from `windows`. Run the pass so
            -- reconcileTree promotes and unparks the next member.
            local promote = false
            for _, leaf in ipairs(Tree.leaves(S.trees[key])) do
                if leaf.kind == "group" and leaf.members and #leaf.members > 1 then
                    local id = leaf.windowID
                    if not S.openIDs[id] and not S.fullscreen[id] and not S.offSpace[id] then
                        for _, m in ipairs(leaf.members) do
                            if m ~= id and S.openIDs[m] then promote = true break end
                        end
                    end
                end
                if promote then break end
            end
            if not promote then goto nextScreen end
        end

        local usableFrame = inset(screen:frame(), S.cfg.tiling.outerGap)
        local scale = Spaces.layoutScale(key)
        if scale and scale > 0 and scale < 1 then
            usableFrame = hs.geometry.rect(
                usableFrame.x + usableFrame.w * (1 - scale) / 2,
                usableFrame.y + usableFrame.h * (1 - scale) / 2,
                usableFrame.w * scale,
                usableFrame.h * scale)
        end

        local ids = {}
        for i, win in ipairs(windows) do ids[i] = win:id() end
        local scrolling = Scroll.enabled(key)
        local masterMode = not scrolling and Master.mode(key) or nil
        local base = key .. "|" .. table.concat(ids, ",") .. "|"
            .. string.format("%.0f,%.0f,%.0f,%.0f",
                usableFrame.x, usableFrame.y, usableFrame.w, usableFrame.h)
        local signature = base .. (scrolling and Scroll.signature(key) or (masterMode and Master.signature(key) or ""))

        if not (onlyIfChanged and signatures[key] == signature) then
            changed = true
            signatures[key] = signature
            local tree, byID, newcomers = reconcileTree(key, windows)
            -- The maximized window left the tree (moved, floated). One not
            -- seen at all may only not be found yet (an app after a
            -- reload); a closed one is forgotten as it closes.
            local maxID = S.maximized[key]
            if maxID and not byID[maxID] and S.openIDs[maxID] and not Tree.treeContains(tree, maxID) then
                S.maximized[key], S.filled[key], maxID = nil, nil, nil
                Border.sync()
            end
            local fullRect = S.filled[key] and screen:frame() or usableFrame
            local full = maxID and { id = maxID, rect = fullRect } or nil
            if scrolling then
                Scroll.arrange(key, tree, usableFrame, screen, byID, full)
                -- As scrolled to: new windows can move the view.
                signatures[key] = base .. Scroll.signature(key)
            elseif masterMode then
                Master.arrange(key, tree, usableFrame, screen, byID, full)
            else
                -- Prime min-size / declared constraints and judge BSP fit before writing.
                Fit.prime(windows)
                local keyTx = (tx and tx.keys and tx.keys[key]) and tx or nil
                local policy = (keyTx and keyTx.policy) or (tx and tx.policy) or "automatic"
                if tree then
                    local skipIDs, groupInsets = {}, {}
                    if maxID then skipIDs[maxID] = true end
                    for _, l in ipairs(Tree.leaves(tree)) do
                        if l.pseudo then skipIDs[l.windowID] = true end
                        Groupbar.prepare(l, usableFrame)
                        if l.kind == "group" and (l.groupInset or 0) > 0 then
                            groupInsets[l.windowID] = l.groupInset
                        end
                    end
                    local focusedID = Util.focusHistory and Util.focusHistory[1] or nil
                    local verdict = Fit.judge({
                        tree = tree,
                        rect = usableFrame,
                        policy = policy,
                        protectedIDs = focusedID and { [focusedID] = true } or {},
                        newcomerIDs = newcomers or {},
                        skipIDs = skipIDs,
                        groupInsets = groupInsets,
                    })
                    if verdict.status == "refused" and keyTx then
                        rollbackTransaction(keyTx, verdict.conflict, verdict.reason)
                        rolledBack = true
                        return
                    elseif verdict.status == "cannotFit" then
                        if verdict.drop and #verdict.drop > 0 then
                            floatDropped(verdict.drop, byID, screen)
                        end
                        tree = verdict.rest
                        S.trees[key] = tree
                        S.keyIndex = {}
                    elseif verdict.tree and verdict.tree ~= tree then
                        tree = verdict.tree
                        S.trees[key] = tree
                        S.keyIndex = {}
                    end
                end

                if not captureTree(key, screen, tree, usableFrame, byID, full) then
                    local nativeFrames = Util.native("frames")
                    local bounds = nativeFrames and nativeFrames.bounds and nativeFrames.bounds(ids) or nil
                    local collected = {}
                    applyTree(tree, usableFrame, byID, full, nil, bounds, collected)
                    local anyMoved, maxAnim = false, 0
                    for _, t in ipairs(collected) do
                        if t.moved then anyMoved = true end
                        if (t.duration or 0) > maxAnim then maxAnim = t.duration end
                    end
                    if anyMoved or (keyTx and #collected > 0) then
                        scheduleVerifyPass(key, screen, plainRect(usableFrame), collected, byID,
                            keyTx or tx, maxAnim, tx and tx.adjusted == true)
                    else
                        cancelPassVerify(key)
                    end
                end
            end
        end
        ::nextScreen::
    end
    end

    local ok, err = xpcall(pass, debug.traceback)
    if not ok then
        Errors.note("a tiling pass", err)
        signatures = {}
    end

    activeTx = prevTx
    S.applyingLayout = false
    if rolledBack then return false end
    if S.presel or preselCanvas then showPresel() end
    if changed or not ok then
        Tree.saveTrees()
        Float.raiseFloating()
        -- Each animation step fires windowMoved too.
        S.settleUntil = hs.timer.secondsSinceEpoch() + BSP_SETTLE
            + (S.instantLayout and 0 or Anim.windowDuration())
        Focus.invalidateWindowCache()
        Groupbar.update()
    end
    if changed then Hooks.fire("layout") end

    -- A closed window hands focus back to its tree sibling without moving
    -- the pointer. Re-check in case macOS focuses its own pick late.
    local pick = pendingRefocus
    pendingRefocus = nil
    if pick then
        local function refocus()
            if not S.running.windowFilter or Spaces.isHidden(pick) then return end
            local win = Util.winByID[pick]
            if not win or win:id() ~= pick then return end
            local cur = Util.focusedWindow()
            if not cur or cur:id() ~= pick then Focus.focus(win) else Focus.noteFocus(win) end
        end
        refocus()
        if refocusTimer then refocusTimer:stop() end
        refocusTimer = hs.timer.doAfter(0.1, function()
            refocusTimer = nil
            refocus()
        end)
    end

    local again = retileAfterPass
    retileAfterPass = nil
    if again then
        tileNow(again.onlyIfChanged, again.onlyScreenUUID, again.tx)
    end
    return true
end

-- Executes a user-initiated BSP mutation inside a rollback transaction:
-- snapshots the affected tree(s) and current window frames, runs `mutateFn()`,
-- and runs a user-policy verified layout pass that rolls back + shakes on
-- min-size or overlap refusal.
local function runUserMutation(keys, mutateFn, opts)
    opts = opts or {}
    local keySet, snapshots, allIDs, seen = {}, {}, {}, {}
    local onlyUUID = opts.onlyScreenUUID
    local keyCount = 0
    for _, k in ipairs(keys or {}) do
        if k and not keySet[k] then
            keySet[k] = true
            keyCount = keyCount + 1
            if S.trees[k] then
                snapshots[k] = Tree.clone(S.trees[k])
                for id in pairs(Tree.shownIDs(S.trees[k])) do
                    if not seen[id] then
                        seen[id] = true
                        allIDs[#allIDs + 1] = id
                    end
                end
            end
        end
    end
    for _, extraID in ipairs(opts.extraIDs or {}) do
        if extraID and not seen[extraID] then
            seen[extraID] = true
            allIDs[#allIDs + 1] = extraID
        end
    end
    local beforeFrames = readActualFrames(allIDs, Util.winByID)
    if mutateFn() == false then return false end
    local tx = {
        policy = "user",
        keys = keySet,
        snapshots = snapshots,
        beforeFrames = beforeFrames,
        focusID = opts.focusID,
        onRollback = opts.onRollback,
    }
    if onlyUUID == nil and keyCount == 1 then
        for k in pairs(keySet) do onlyUUID = Tree.keyUUID(k) end
    end
    return tileNow(false, onlyUUID or nil, tx)
end

local BSP_RETILE_DELAY = 0.06

-- A window that opens exactly over another of its app's windows may be a new
-- native tab, which the app's window list only settles on a moment later.
-- Anything else can be placed the moment it appears.
local function mayBeTab(win)
    local id, pid = win:id(), win:pid()
    if not id or not pid then return false end
    local f = boundsOf(win, id)
    if not f then return false end
    for _, other in ipairs(Util.managedWindows()) do
        local oid = other:id()
        local opid = oid and (Util.pidByID[oid] or other:pid())
        if opid == pid and oid ~= id then
            local of = Tree.rectFor(oid) or other:frame()
            if of and framesMatch(of, f) then return true end
        end
    end
    return false
end

local BSP_TAB_SETTLE = 0.15

local retileTimer = nil
local retilePending = false
local retileForce = false
local retileHold = false

local function retileFlush()
    retileTimer = nil
    retileHold = false
    if not retilePending then return end
    local force = retileForce
    retilePending, retileForce = false, false
    tileNow(not force)
end

-- `force` drops the unchanged-screen shortcut (Space/display changes, where
-- the same windows may need re-laying out).
--
-- Events are normally coalesced behind a short delay. With `immediate`
-- (windows going away, and new windows that can't be native tabs) the first
-- event retiles straight away and any burst after it is coalesced.
local retileDue = 0

-- `delay` holds the retile back for events whose follow-ups arrive a moment
-- later (a tab swap announces the old tab leaving before the new one
-- appears). A pending retile is never brought forward by a later request.
local function scheduleRetile(force, immediate, delay)
    if not S.tilingEnabled then return end

    if force then
        cancelAllPassVerify()
        for id in pairs(Discover.layoutChecks) do Discover.cancelLayoutCheck(id) end
        signatures = {}
        S.windowInfo = {}
        S.applied = {}
    end

    local now = hs.timer.secondsSinceEpoch()
    local due = now + (delay or BSP_RETILE_DELAY)
    if delay then retileHold = true end

    if immediate and not force and not retileTimer then
        tileNow(true)
        if retileTimer then
            retileTimer:stop()
            if retileDue > due then due = retileDue end
        end
    else
        retilePending = true
        retileForce = retileForce or force or false
        if retileTimer then
            retileTimer:stop()
            if retileDue > due then due = retileDue end
        end
    end

    retileDue = due
    retileTimer = hs.timer.doAfter(math.max(0, due - now), retileFlush)
end

-- The Space showing changed: the filter has caught up with every window.
-- Windows WindowServer has just created (hyprspoon.native.events), of ours
-- and not maybe native tabs: id -> { pid =, at = }. Discovery tiles a new
-- window only once the native-tab snapshot shows it, and the window filter
-- takes it in as allowed, as a Space switch does too: both retile behind
-- the usual delay, while the window sits where the app opened it.
local justCreated = {}
local recentCreated = {} -- window id -> timestamp from SL_EVENT_WINDOW_CREATE
local CREATED_FOR = 1

local function flushRetile()
    if not (retileTimer and retilePending) then return end
    retileTimer:stop()
    retileTimer = nil
    retileHold = false
    retileFlush()
end

-- True when WindowServer recently reported SL_EVENT_WINDOW_CREATE for `id`,
-- distinguishing a brand-new window arriving via windowAllowed/windowVisible
-- from an existing window arriving on a Space switch.
local function wasRecentlyCreated(id)
    local at = id and recentCreated[id]
    if not at then return false end
    local now = hs.timer.secondsSinceEpoch()
    if now - at > CREATED_FOR then
        recentCreated[id] = nil
        return false
    end
    return true
end

-- Flushes a coalescing retile immediately for a confirmed new non-tab window
-- (even if an earlier focus/close already armed retileTimer), without breaking
-- an active tab-swap hold.
local function windowArrivedNow(win)
    if not win or retileHold then return end
    local id = win:id()
    if id then
        justCreated[id] = { pid = win:pid(), at = hs.timer.secondsSinceEpoch() }
    end
    flushRetile()
end

-- A new window that may be a native tab (mayBeTab) waits behind the usual
-- delay. Some apps (Ghostty) open a window right over their last one and only
-- then cascade it, so it can look like one for its first few milliseconds: look
-- again until the retile, and place it as soon as it has been cascaded: the same
-- size, moved sideways (all it can do at the top of the display). Not once
-- mayBeTab says no: a tab taking over has the old one leave from under it, and
-- must go on waiting for the handoff.
local TAB_LOOK_AGAIN = 0.005
local tabWatches = {} -- window id -> timer

local function stopTabWatch(id)
    if tabWatches[id] then tabWatches[id]:stop() end
    tabWatches[id] = nil
end

local function watchMaybeTab(win)
    local id = win and win:id()
    if not id then return end
    stopTabWatch(id)
    local from = boundsOf(win, id)
    if not from then return end
    local function look()
        tabWatches[id] = nil
        if not (retileTimer and retilePending) or retileHold or win:id() ~= id then return end
        local f = boundsOf(win, id)
        if f and math.abs(f.x - from.x) > 1
           and math.abs(f.w - from.w) <= 1 and math.abs(f.h - from.h) <= 1 then
            coverNew(win)
            windowArrivedNow(win)
        else
            tabWatches[id] = hs.timer.doAfter(TAB_LOOK_AGAIN, look)
        end
    end
    tabWatches[id] = hs.timer.doAfter(TAB_LOOK_AGAIN, look)
end

-- Any window being created (menus, tooltips) lands here, so recording its
-- timestamp is O(1) with no AX calls; only a pending retile looks it up now.
local function windowCreated(id)
    if not id then return end
    local now = hs.timer.secondsSinceEpoch()
    recentCreated[id] = now
    for rid, at in pairs(recentCreated) do
        if now - at > CREATED_FOR then recentCreated[rid] = nil end
    end
    if not (retileTimer and retilePending) then return end
    local win = Util.windowFor(id)
    if not win or mayBeTab(win) then return end
    snapNew[id] = true
    justCreated[id] = { pid = win:pid(), at = now }
    flushRetile()
end

-- Window `win` was destroyed. Its first event, leaving the Space, held the
-- retile back for a tab swap's new tab, and later requests never bring it
-- forward: a window with no tabs beside it has none coming, so the tiles
-- left close up now instead of a fifth of a second later.
local function windowGone(win)
    if not win then return end
    local id = win:id()
    local set = id and Tree.setOf(id)
    if (set and #set.members > 1) or Discover.nativePeer(win) then return end
    flushRetile()
end

-- The native-tab snapshot changed (`snapshot`: pid -> { id -> state }) and
-- asked for a retile: done now if it shows a window just created.
local function snapshotChanged(snapshot)
    local now, shown = hs.timer.secondsSinceEpoch(), false
    for id, c in pairs(justCreated) do
        if now - c.at > CREATED_FOR then
            justCreated[id] = nil
        elseif snapshot[c.pid] and snapshot[c.pid][id] == "shown" then
            justCreated[id], shown = nil, true
        end
    end
    if shown then flushRetile() end
end

local function spaceChanged()
    if spaceMoveTimer then spaceMoveTimer:stop() spaceMoveTimer = nil end
    scheduleRetile(true)
end

-- A window is going into or out of full screen. The filter moves the other
-- windows across one app at a time (over half a second apart), and a pass
-- in between would drop the ones not yet across from their layouts, so
-- hold passes until the Space has changed. Behind the system's animation,
-- so nothing on screen waits.
local SPACE_MOVE_MAX = 2
local function holdForSpaceMove()
    if spaceMoveTimer then spaceMoveTimer:stop() end
    spaceMoveTimer = hs.timer.doAfter(SPACE_MOVE_MAX, spaceChanged)
end

-- Takes a window going full screen out of its layout, remembering its
-- slot. The other tiles stay put: they aren't on the full-screen Space, so
-- nothing lays them out again before it comes back.
local function setAside(id)
    local _, _, key = Tree.findByID(id)
    if not key then return end
    rememberSlot(key, S.trees[key], id)
    S.trees[key] = Tree.removeID(S.trees[key], id)
    S.keyIndex = {}
    signatures[key] = nil
    Tree.saveTrees()
end

-- Apps update their window lists a little after the events that announce a
-- change (notably native tabs opening and closing), so look again shortly
-- after windows come or go. Skipped by the signature check when nothing
-- changed.
S.recheckTimer = nil
local function scheduleRecheck(step)
    if not S.tilingEnabled then return end
    step = step or 1
    local delays = { 0.2, 0.4, 0.8 }
    if S.recheckTimer then S.recheckTimer:stop() end
    S.recheckTimer = hs.timer.doAfter(delays[step], function()
        S.recheckTimer = nil
        tileNow(true)
        -- A slow app can still be absent at the first check.
        if step < #delays then scheduleRecheck(step + 1) end
    end)
end

-- Every window with a remembered frame was tiled, so winByID holds it; that
-- avoids hs.window.allWindows(), which asks every running app over AX.
-- Parked windows stay parked and get the frame once their workspace shows.
local function restoreFloatingFrames()
    Scroll.bringBack()
    for id, frame in pairs(S.floatingFrames) do
        local win = Util.winByID[id]
        if Spaces.isHidden(id) then
            Spaces.setParkedFrame(id, frame)
        elseif win and win:id() == id and win:isStandard() and not Util.isPictureInPicture(win) then
            win:setFrame(frame, 0)
        end
    end

    S.floatingFrames = {}
    S.applied = {}
    Groupbar.update()
end

-- The tree path and leaf for a tiled window, or nil if it isn't tiled.
local function locate(win)
    if not S.tilingEnabled or not win or S.autoFloat[win:id()] then return nil end
    local path, leaf, key = Tree.findByID(win:id())
    if not path then return nil end
    return path, leaf, key
end

-- Fill the workspace's tiling area with tiled window `win`, over the other
-- tiles, or put it back in its tile. False if it isn't tiled.
-- With `fill`, over the whole display rather than inside the outer gaps.
-- Asking for the other kind switches to it.
local function toggleMaximized(win, fill)
    local id = win:id()
    local _, _, key = locate(win)
    if not key then return false end
    fill = fill or nil
    if S.maximized[key] == id and S.filled[key] == fill then
        S.maximized[key], S.filled[key] = nil, nil
    else
        S.maximized[key], S.filled[key] = id, fill
    end
    Border.sync()
    tileNow(false, Tree.keyUUID(key))
    -- Above the tiles of its own app too.
    if S.maximized[key] then Util.focusWindow(win, true) end
    Focus.invalidateWindowCache()
    return true
end

-- Focus went to `id`: another tile of a workspace with a maximized window
-- puts that window back in its tile, so the focused one can be seen.
-- Scrolling columns keep full screen per window instead (`leaf.fullScreen`,
-- see hyprspoon/scroll.lua).
local function focused(id)
    Scroll.reveal(id)
    local Slide = package.loaded["hyprspoon.slide"]
    if Slide and Slide.warmSoon then Slide.warmSoon() end
    if not S.tilingEnabled or not id or next(S.maximized) == nil or S.autoFloat[id] then return end
    local _, _, key = Tree.findByID(id)
    if not key then return end
    local maxID = S.maximized[key]
    if not maxID or maxID == id then return end
    S.maximized[key], S.filled[key] = nil, nil
    Border.sync()
    tileNow(false, Tree.keyUUID(key))
end

-- Turns tiling off or back on for one workspace. Its windows go back to
-- the frames they had before they were tiled, and its tree is kept for
-- when tiling comes back.
local function toggleWorkspaceTiling(key)
    if S.untiled[key] then
        S.untiled[key] = nil
        S.keyIndex = {}
        scheduleRetile(true)
        return true
    end
    S.untiled[key] = true
    if S.presel and S.presel.key == key then
        S.presel = nil
        showPresel()
    end
    Scroll.bringBack(key)
    Groupbar.update()
    S.maximized[key], S.filled[key] = nil, nil
    S.keyIndex = {}
    signatures[key] = nil
    for id in pairs(Tree.collectIDs(S.trees[key])) do
        Discover.cancelLayoutCheck(id)
        local win, frame = Util.winByID[id], S.floatingFrames[id]
        S.floatingFrames[id], S.applied[id] = nil, nil
        if frame then
            if Spaces.isHidden(id) then
                if Spaces.setParkedFrame then Spaces.setParkedFrame(id, frame) end
            elseif win and win:id() == id then
                S.settleUntil = hs.timer.secondsSinceEpoch() + BSP_SETTLE + Anim.windowDuration()
                Util.setFrame(win, frame, Anim.windowDuration())
            end
        end
    end
    Tree.saveTrees()
    Border.sync()
    Focus.invalidateWindowCache()
    return false
end

-- Preselect `side` of tiled window `win` for the next new window, or
-- cancel the preselection if it's already that.
local function preselect(win, side)
    local _, _, key = locate(win)
    if not key then return end
    local p = S.presel
    if p and p.id == win:id() and p.side == side then
        S.presel = nil
    else
        S.presel = { id = win:id(), side = side, key = key }
    end
    showPresel()
end

-- Cancels the pending retile and recheck (reload, shutdown).
local function stop()
    cancelAllPassVerify()
    Scroll.stop()
    if Master.stop then Master.stop() end
    S.presel = nil
    showPresel()
    if retileTimer then retileTimer:stop() end
    if refocusTimer then refocusTimer:stop() refocusTimer = nil end
    if waitTimer then waitTimer:stop() waitTimer = nil end
    if spaceMoveTimer then spaceMoveTimer:stop() spaceMoveTimer = nil end
    if S.recheckTimer then S.recheckTimer:stop() S.recheckTimer = nil end
    retileTimer, retilePending, retileForce, retileHold = nil, false, false, false
    retileAfterPass = nil
    signatures = {}
    pseudoRuled = {}
    justCreated = {}
    recentCreated = {}
    for id in pairs(tabWatches) do stopTabWatch(id) end
    snapNew = {}
    captureTiled = {}
    retileSerial = {}
    retileAt = {}
end

local function forget(id)
    if id then
        pseudoRuled[id] = nil
        justCreated[id] = nil
        recentCreated[id] = nil
        stopTabWatch(id)
        snapNew[id] = nil
        Fit.forget(id)
    end
end

M.stop = stop
M.forget = forget
M.invalidate = invalidate
M.isHeld = isHeld
M.tileNow = tileNow
M.runUserMutation = runUserMutation
M.layOut = layOut
M.applyTree = applyTree
M.captureRetile = captureRetile
M.mayBeTab = mayBeTab
M.handFocusBack = handFocusBack
M.BSP_TAB_SETTLE = BSP_TAB_SETTLE
M.BSP_SETTLE = BSP_SETTLE
M.scheduleRetile = scheduleRetile
M.windowCreated = windowCreated
M.wasRecentlyCreated = wasRecentlyCreated
M.markNewWindow = markNewWindow
M.windowArrivedNow = windowArrivedNow
M.watchMaybeTab = watchMaybeTab
M.coverNew = coverNew
M.tilesOnShow = tilesOnShow
M.focusedUUID = focusedUUID
M.snapshotChanged = snapshotChanged
M.windowGone = windowGone
M.scheduleRecheck = scheduleRecheck
M.spaceChanged = spaceChanged
M.holdForSpaceMove = holdForSpaceMove
M.setAside = setAside
M.restoreFloatingFrames = restoreFloatingFrames
M.locate = locate
M.toggleMaximized = toggleMaximized
M.focused = focused
M.preselect = preselect
M.showMember = showMember
M.toggleWorkspaceTiling = toggleWorkspaceTiling

return M
