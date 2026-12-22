-- hyprspoon/fit.lua: Min-size memory, pure BSP layout fit solver, and frame
-- readback validation.
--
-- Learns real per-window and per-app minimum sizes (and fixed-size windows)
-- from SkyLight declared constraints and layout readback refusals, judges
-- whether a BSP tree fits its rect before/after writes, minimally adjusts
-- split ratios or axes when possible, refuses invalid user mutations so they
-- roll back cleanly, and identifies the fewest windows to auto-float when no
-- automatic shape fits.

local M = {}
package.loaded["hyprspoon.fit"] = M

local S = require("hyprspoon.state")
local Util = require("hyprspoon.util")
local Tree = require("hyprspoon.tree")

-- ---------------------------------------------------------------------------
-- Constants
-- ---------------------------------------------------------------------------

local SLACK = 4            -- points of min-size refusal/fit tolerance
local TOLERANCE = 0.001    -- floating-point rounding allowance
local LOWER_DELTA = 4      -- accepted resize must be this much smaller to lower a floor
local FIXED_HINT_CAP = 64  -- max remembered per-app fixed-size hints
local EXACT_DROP_LIMIT = 8 -- exact minimal-drop subset search up to this many leaves
local EXACT_FLIP_LIMIT = 10

M.SLACK = SLACK
M.LOWER_DELTA = LOWER_DELTA

-- ---------------------------------------------------------------------------
-- MinSizeMemory
-- ---------------------------------------------------------------------------

local known = {}           -- wid -> { w =, h =, provenance = "observed"|"appHint"|"seeded" }
local appHints = {}        -- bundleID -> { w =, h = }
local carriedHintAxes = {} -- wid -> { w = bool, h = bool }
local declaredLimits = {}  -- wid -> { minW, minH, maxW, maxH, prefW, prefH, fixed }
local fixedWindows = {}    -- wid -> { bundleID =, axis = "width"|"height"|"both", length = }
local fixedSuspects = {}   -- wid -> { bundleID =, axis =, length = }
local fixedAppHints = {}   -- array of { bundleID =, axis =, length = }

local function bundleOf(win)
    if not win then return nil end
    if type(win) == "table" and win.bundleID then return win.bundleID end
    local app = win.application and win:application()
    local bid = app and app.bundleID and app:bundleID()
    if bid and bid ~= "" then return bid end
    return nil
end

local function isUsableSize(w, h)
    return (w or 0) > 1 or (h or 0) > 1
end

local function declaredMinOf(wid)
    local d = declaredLimits[wid]
    if not d then return nil end
    if (d.minW or 0) <= 1 and (d.minH or 0) <= 1 then return nil end
    return d.minW or 0, d.minH or 0
end

-- Declared minimum only ever caps a borrowed appHint (never raises a bound).
local function capHint(wid, w, h)
    local dw, dh = declaredMinOf(wid)
    if not dw then return w, h end
    local cw = (dw > 1 and w > dw) and dw or w
    local ch = (dh > 1 and h > dh) and dh or h
    return cw, ch
end

local function fixedMatches(hint, frame)
    if not hint or not frame then return false end
    if hint.axis == "width" then
        return math.abs((frame.w or 0) - hint.length) <= 1
    elseif hint.axis == "height" then
        return math.abs((frame.h or 0) - hint.length) <= 1
    end
    return false
end

local function addFixedAppHint(hint)
    if not hint or not hint.bundleID or hint.bundleID == "" then return end
    for i = #fixedAppHints, 1, -1 do
        local h = fixedAppHints[i]
        if h.bundleID == hint.bundleID and h.axis == hint.axis
           and math.abs(h.length - hint.length) <= 1 then
            table.remove(fixedAppHints, i)
        end
    end
    fixedAppHints[#fixedAppHints + 1] = {
        bundleID = hint.bundleID,
        axis = hint.axis,
        length = hint.length,
    }
    while #fixedAppHints > FIXED_HINT_CAP do
        table.remove(fixedAppHints, 1)
    end
end

-- Reads WindowServer declared constraints for `windows` (when available) and
-- primes per-window min-size entries from per-app hints.
function M.prime(windows, constraintsOverride)
    if not windows or #windows == 0 then return end
    local ids = {}
    for i, w in ipairs(windows) do
        local id = type(w) == "number" and w or (w.id and w:id())
        if id then ids[#ids + 1] = id end
    end
    local constraints = constraintsOverride
    if constraints == nil and #ids > 0 then
        local frames = Util.native and Util.native("frames")
        if frames and frames.constraints then
            constraints = frames.constraints(ids)
        end
    end
    if type(constraints) == "table" then
        for id, c in pairs(constraints) do
            if type(c) == "table" then
                declaredLimits[id] = {
                    minW = c.minW or 0,
                    minH = c.minH or 0,
                    maxW = c.maxW or 0,
                    maxH = c.maxH or 0,
                    prefW = c.prefW or 0,
                    prefH = c.prefH or 0,
                    fixed = c.fixed == true,
                }
            end
        end
    end

    for _, w in ipairs(windows) do
        local id = type(w) == "number" and w or (w.id and w:id())
        if id then
            local entry = known[id]
            if entry then
                if entry.provenance == "appHint" then
                    entry.w, entry.h = capHint(id, entry.w, entry.h)
                end
            else
                local bid = type(w) ~= "number" and bundleOf(w) or nil
                local hint = bid and appHints[bid]
                if hint and isUsableSize(hint.w, hint.h) then
                    local cw, ch = capHint(id, hint.w or 0, hint.h or 0)
                    if isUsableSize(cw, ch) then
                        known[id] = { w = cw, h = ch, provenance = "appHint" }
                    end
                end
            end
        end
    end
end

-- True when the window declares min == max to WindowServer, has an observed
-- fixed-size axis, or matches a remembered per-app fixed-size hint.
function M.isFixedSize(win, frameOverride)
    if not win then return false end
    local id = type(win) == "number" and win or (win.id and win:id())
    if not id then return false end
    local d = declaredLimits[id]
    if d and d.fixed then return true end
    if fixedWindows[id] then return true end
    local bid = type(win) ~= "number" and bundleOf(win) or nil
    if not bid then return false end
    -- The frame is read only for an app with a hint: it asks the app, and
    -- every new window comes through here before it's placed.
    local frame = frameOverride
    for i = #fixedAppHints, 1, -1 do
        local h = fixedAppHints[i]
        if h.bundleID == bid then
            frame = frame or (win.frame and win:frame())
            if not frame then return false end
            if fixedMatches(h, frame) then return true end
        end
    end
    return false
end

-- Queries WindowServer constraints for a single window if not yet cached.
function M.queryDeclared(id)
    if not id then return nil end
    if declaredLimits[id] ~= nil then return declaredLimits[id] end
    local frames = Util.native and Util.native("frames")
    if frames and frames.constraints then
        local c = frames.constraints({ id })
        if c and c[id] then
            declaredLimits[id] = c[id]
            return declaredLimits[id]
        end
    end
    return nil
end

function M.forgetFixedSize(win, frameOverride)
    if not win then return end
    local id = type(win) == "number" and win or (win.id and win:id())
    if not id then return end
    fixedSuspects[id] = nil
    local own = fixedWindows[id]
    fixedWindows[id] = nil
    local bid = (own and own.bundleID) or (type(win) ~= "number" and bundleOf(win))
    local frame = frameOverride or (type(win) ~= "number" and win.frame and win:frame())
    if bid then
        for i = #fixedAppHints, 1, -1 do
            local h = fixedAppHints[i]
            if h.bundleID == bid and ((own and h.axis == own.axis and math.abs(h.length - own.length) <= 1)
                or (frame and fixedMatches(h, frame))) then
                table.remove(fixedAppHints, i)
            end
        end
    end
end

function M.floorFor(wid)
    local e = wid and known[wid]
    if not e then
        return { w = 0, h = 0, provenance = nil, isEvidence = false }
    end
    local isEv = (e.provenance == "observed" or e.provenance == "appHint")
        and ((e.w or 0) > 0 or (e.h or 0) > 0)
    return { w = e.w or 0, h = e.h or 0, provenance = e.provenance, isEvidence = isEv }
end

function M.entry(wid)
    local e = wid and known[wid]
    return e and { w = e.w, h = e.h, provenance = e.provenance } or nil
end

function M.recordFixedSize(wid, bundleID, axis, length, proven)
    local fixed = { bundleID = bundleID, axis = axis, length = length }
    if not proven then
        local earlier = fixedSuspects[wid]
        fixedSuspects[wid] = fixed
        if not (earlier and earlier.axis == axis and math.abs(earlier.length - length) <= 1) then
            return false
        end
    end
    fixedSuspects[wid] = nil
    fixedWindows[wid] = fixed
    addFixedAppHint(fixed)
    return true
end

-- Records a settled refusal on whichever axis exceeded its target. Raises
-- per-window observed floor and per-app hint (unless fixed-size). Also detects
-- single-axis fixed-size windows that kept their pre-pass length on one axis
-- while accepting the other.
function M.recordRefusal(wid, bundleID, actual, target, before)
    if not wid or not actual or not target then return false end
    local refusedW = actual.w > target.w + SLACK
    local refusedH = actual.h > target.h + SLACK
    local stuckW = before and math.abs(actual.w - before.w) <= 1 and math.abs(target.w - before.w) > SLACK
    local stuckH = before and math.abs(actual.h - before.h) <= 1 and math.abs(target.h - before.h) > SLACK
    local tookW = math.abs(actual.w - target.w) <= SLACK
    local tookH = math.abs(actual.h - target.h) <= SLACK

    -- Single-axis fixed size: kept old length on one axis (even when asked to
    -- grow!) while taking the target on the other axis.
    if stuckW and tookH and actual.w < target.w - SLACK then
        M.recordFixedSize(wid, bundleID, "width", actual.w, false)
    elseif stuckH and tookW and actual.h < target.h - SLACK then
        M.recordFixedSize(wid, bundleID, "height", actual.h, false)
    end

    if not refusedW and not refusedH then return false end

    local prev = known[wid]
    local w, h = 0, 0
    local carried = carriedHintAxes[wid] or {}
    if prev and prev.provenance == "observed" then
        w, h = prev.w or 0, prev.h or 0
    elseif prev and prev.provenance == "appHint" then
        -- Keep the app hint on the other axis unless this window just took a
        -- smaller size there.
        if not refusedW and (prev.w or 0) > 0 and actual.w + LOWER_DELTA > prev.w then
            w = prev.w
            carried.w = true
        end
        if not refusedH and (prev.h or 0) > 0 and actual.h + LOWER_DELTA > prev.h then
            h = prev.h
            carried.h = true
        end
    end

    local changed = false
    if refusedW then
        local nw = math.max(w, math.ceil(actual.w))
        if nw ~= w or not prev or prev.provenance ~= "observed" then changed = true end
        w = nw
        carried.w = nil
    end
    if refusedH then
        local nh = math.max(h, math.ceil(actual.h))
        if nh ~= h or not prev or prev.provenance ~= "observed" then changed = true end
        h = nh
        carried.h = nil
    end

    known[wid] = { w = w, h = h, provenance = "observed" }
    if next(carried) then carriedHintAxes[wid] = carried else carriedHintAxes[wid] = nil end

    -- Feed app-level hint only from non-fixed, non-carried observed axes.
    local d = declaredLimits[wid]
    if bundleID and bundleID ~= "" and not (d and d.fixed) and not fixedWindows[wid] then
        local ah = appHints[bundleID] or { w = 0, h = 0 }
        if refusedW and not carried.w and w > ah.w then ah.w = w end
        if refusedH and not carried.h and h > ah.h then ah.h = h end
        if ah.w > 0 or ah.h > 0 then appHints[bundleID] = ah end
    end
    return changed
end

-- Lowers recorded min-size bounds when an accepted frame is meaningfully
-- smaller (hysteresis of LOWER_DELTA points).
function M.recordAccepted(wid, bundleID, actual)
    if not wid or not actual then return end
    local e = known[wid]
    if e then
        local changed = false
        if (e.w or 0) > 0 and actual.w + LOWER_DELTA <= e.w then
            e.w = math.max(0, math.floor(actual.w))
            if carriedHintAxes[wid] then carriedHintAxes[wid].w = nil end
            changed = true
        end
        if (e.h or 0) > 0 and actual.h + LOWER_DELTA <= e.h then
            e.h = math.max(0, math.floor(actual.h))
            if carriedHintAxes[wid] then carriedHintAxes[wid].h = nil end
            changed = true
        end
        if changed and e.w <= 0 and e.h <= 0 then
            known[wid] = nil
            carriedHintAxes[wid] = nil
        end
    end
    if bundleID and bundleID ~= "" then
        local ah = appHints[bundleID]
        if ah then
            if (ah.w or 0) > 0 and actual.w + LOWER_DELTA <= ah.w then
                ah.w = math.max(0, math.floor(actual.w))
            end
            if (ah.h or 0) > 0 and actual.h + LOWER_DELTA <= ah.h then
                ah.h = math.max(0, math.floor(actual.h))
            end
            if ah.w <= 0 and ah.h <= 0 then appHints[bundleID] = nil end
        end
    end
end

function M.forget(wid)
    if not wid then return end
    known[wid] = nil
    carriedHintAxes[wid] = nil
    declaredLimits[wid] = nil
    fixedWindows[wid] = nil
    fixedSuspects[wid] = nil
end

function M.reset()
    known, appHints, carriedHintAxes = {}, {}, {}
    declaredLimits, fixedWindows, fixedSuspects, fixedAppHints = {}, {}, {}, {}
end

function M.debugSnapshot()
    return {
        known = known,
        appHints = appHints,
        declared = declaredLimits,
        fixedWindows = fixedWindows,
        fixedAppHints = fixedAppHints,
    }
end

-- ---------------------------------------------------------------------------
-- Pure LayoutFit Geometry & Solver
-- ---------------------------------------------------------------------------

local function clamp(v, lo, hi)
    return math.max(lo, math.min(hi, v))
end

-- Exact layout geometry matching hyprspoon/layout.lua's applyTree.
local function computeRects(node, rect, gap, minRatio, maxRatio, groupInsets, out)
    out = out or {}
    if not node then return out end
    if node.windowID ~= nil then
        local inset = (groupInsets and groupInsets[node.windowID]) or node.groupInset or 0
        if inset > 0 then
            local h = math.min(inset, math.max(0, rect.h - 1))
            out[node.windowID] = { x = rect.x, y = rect.y + h, w = rect.w, h = rect.h - h }
        else
            out[node.windowID] = { x = rect.x, y = rect.y, w = rect.w, h = rect.h }
        end
        return out
    end
    local ratio = clamp(node.ratio or 0.5, minRatio, maxRatio)
    if node.split == "vertical" then
        local g = math.min(gap, math.max(0, rect.w - 2))
        local usable = math.max(1, rect.w - g)
        local first = usable > 1 and math.max(1, math.min(usable - 1, math.floor(usable * ratio))) or 1
        computeRects(node.a, { x = rect.x, y = rect.y, w = first, h = rect.h },
            gap, minRatio, maxRatio, groupInsets, out)
        computeRects(node.b, { x = rect.x + first + g, y = rect.y, w = math.max(1, usable - first), h = rect.h },
            gap, minRatio, maxRatio, groupInsets, out)
    else
        local g = math.min(gap, math.max(0, rect.h - 2))
        local usable = math.max(1, rect.h - g)
        local first = usable > 1 and math.max(1, math.min(usable - 1, math.floor(usable * ratio))) or 1
        computeRects(node.a, { x = rect.x, y = rect.y, w = rect.w, h = first },
            gap, minRatio, maxRatio, groupInsets, out)
        computeRects(node.b, { x = rect.x, y = rect.y + first + g, w = rect.w, h = math.max(1, usable - first) },
            gap, minRatio, maxRatio, groupInsets, out)
    end
    return out
end

-- Effective evidence floor for a leaf (0 for skipped/pseudotiled/no-evidence).
local function leafRequirement(node, floors, skipIDs, groupInsets, allowSlack)
    local id = node.windowID
    if not id or (skipIDs and skipIDs[id]) or node.pseudo then return 0, 0 end
    local f = floors[id]
    if not f or not f.isEvidence then return 0, 0 end
    local slack = allowSlack and SLACK or 0
    local inset = (groupInsets and groupInsets[id]) or node.groupInset or 0
    local rw = math.max(0, (f.w or 0) - slack)
    local rh = math.max(0, (f.h or 0) - slack)
    if rh > 0 then rh = rh + inset end
    return rw, rh
end

-- Bottom-up exact minimum (w, h) required by `node` given its current split
-- axes and ratio bounds [minRatio, maxRatio].
local function subtreeMin(node, gap, minRatio, maxRatio, floors, skipIDs, groupInsets, allowSlack, memo)
    if node.windowID ~= nil then
        local w, h = leafRequirement(node, floors, skipIDs, groupInsets, allowSlack)
        memo[node] = { w = w, h = h }
        return w, h
    end
    local aw, ah = subtreeMin(node.a, gap, minRatio, maxRatio, floors, skipIDs, groupInsets, allowSlack, memo)
    local bw, bh = subtreeMin(node.b, gap, minRatio, maxRatio, floors, skipIDs, groupInsets, allowSlack, memo)
    local w, h
    if node.split == "vertical" then
        local usable = math.max(aw + bw, aw / maxRatio, bw / (1 - minRatio))
        w = usable > 0 and (usable + gap) or 0
        h = math.max(ah, bh)
    else
        w = math.max(aw, bw)
        local usable = math.max(ah + bh, ah / maxRatio, bh / (1 - minRatio))
        h = usable > 0 and (usable + gap) or 0
    end
    memo[node] = { w = w, h = h }
    return w, h
end

-- Checks actual computed rects against every evidence floor.
-- Returns ok, worstConflictID, worstOverflowPx.
local function checkEvidenceFloors(tree, rect, gap, minRatio, maxRatio, floors, skipIDs, groupInsets, allowSlack)
    local rects = computeRects(tree, rect, gap, minRatio, maxRatio, groupInsets)
    local margin = (allowSlack and SLACK or 0) + TOLERANCE
    local worstID, worstOver = nil, 0
    for id, r in pairs(rects) do
        if not (skipIDs and skipIDs[id]) then
            local f = floors[id]
            if f and f.isEvidence then
                local ow = (f.w or 0) > 0 and ((f.w - r.w) - margin) or 0
                local oh = (f.h or 0) > 0 and ((f.h - r.h) - margin) or 0
                local over = math.max(ow, oh)
                if over > 0 and (not worstID or over > worstOver) then
                    worstID, worstOver = id, over
                end
            end
        end
    end
    return worstID == nil, worstID, worstOver
end

-- Top-down exact ratio adjustment. Moves each split's ratio by the minimum
-- amount into the feasible interval [lo, hi] that satisfies both subtrees'
-- requirements. Returns true if every split is feasible.
local function solveRatios(node, rect, gap, minRatio, maxRatio, floors, skipIDs, groupInsets, allowSlack, memo)
    if not node then return true end
    if node.windowID ~= nil then
        local rw, rh = leafRequirement(node, floors, skipIDs, groupInsets, allowSlack)
        return rect.w + TOLERANCE >= rw and rect.h + TOLERANCE >= rh
    end
    local ma, mb = memo[node.a], memo[node.b]
    local horizontal = node.split == "vertical"
    local total = horizontal and rect.w or rect.h
    local g = math.min(gap, math.max(0, total - 2))
    local usable = math.max(1, total - g)
    local reqA = horizontal and ma.w or ma.h
    local reqB = horizontal and mb.w or mb.h

    -- Account for math.floor(usable * r) truncation (+1pt buffer when positive).
    local needA = reqA > 0 and (reqA + (usable > 1 and 1 or 0)) or 0
    local needB = reqB > 0 and (reqB + (usable > 1 and 1 or 0)) or 0
    local lo = math.max(minRatio, needA / usable)
    local hi = math.min(maxRatio, 1 - needB / usable)
    if lo > hi + 1e-6 then
        -- Retry without the +1 rounding cushion in case exact floor fits.
        lo = math.max(minRatio, reqA / usable)
        hi = math.min(maxRatio, 1 - reqB / usable)
        if lo > hi + 1e-6 then return false end
    end
    local r = clamp(node.ratio or 0.5, minRatio, maxRatio)
    if r < lo then r = lo elseif r > hi then r = hi end
    r = clamp(r, minRatio, maxRatio)
    node.ratio = r

    local first = usable > 1 and math.max(1, math.min(usable - 1, math.floor(usable * r))) or 1
    local aRect, bRect
    if horizontal then
        aRect = { x = rect.x, y = rect.y, w = first, h = rect.h }
        bRect = { x = rect.x + first + g, y = rect.y, w = math.max(1, usable - first), h = rect.h }
    else
        aRect = { x = rect.x, y = rect.y, w = rect.w, h = first }
        bRect = { x = rect.x, y = rect.y + first + g, w = rect.w, h = math.max(1, usable - first) }
    end
    return solveRatios(node.a, aRect, gap, minRatio, maxRatio, floors, skipIDs, groupInsets, allowSlack, memo)
        and solveRatios(node.b, bRect, gap, minRatio, maxRatio, floors, skipIDs, groupInsets, allowSlack, memo)
end

-- Attempts to fit `tree` by adjusting ratios only (first exact, then slack).
local function tryRatiosOnly(tree, rect, gap, minRatio, maxRatio, floors, skipIDs, groupInsets)
    for _, allowSlack in ipairs({ false, true }) do
        local cand = Tree.clone(tree)
        local memo = {}
        local mw, mh = subtreeMin(cand, gap, minRatio, maxRatio, floors, skipIDs, groupInsets, allowSlack, memo)
        if mw <= rect.w + TOLERANCE and mh <= rect.h + TOLERANCE then
            if solveRatios(cand, rect, gap, minRatio, maxRatio, floors, skipIDs, groupInsets, allowSlack, memo)
               and checkEvidenceFloors(cand, rect, gap, minRatio, maxRatio, floors, skipIDs, groupInsets, allowSlack) then
                return cand
            end
        end
    end
    return nil
end

-- Collects internal split nodes eligible to flip (skipping userPin unless
-- `includeUserPins` is true).
local function flippableSplits(node, includeUserPins, out)
    out = out or {}
    if not node or node.windowID ~= nil then return out end
    if includeUserPins or not node.userPin then
        out[#out + 1] = node
    end
    flippableSplits(node.a, includeUserPins, out)
    flippableSplits(node.b, includeUserPins, out)
    return out
end

-- Tries flipping subsets of eligible splits (fewest flips first; exact up to
-- EXACT_FLIP_LIMIT splits, greedy deepest-first beyond that).
local function tryFlipAxes(tree, rect, gap, minRatio, maxRatio, floors, skipIDs, groupInsets, includeUserPins)
    local probe = Tree.clone(tree)
    local splits = flippableSplits(probe, includeUserPins)
    local n = #splits
    if n == 0 then return nil end

    if n <= EXACT_FLIP_LIMIT then
        -- Iterate by Hamming weight k = 1..n (fewest flips first).
        local chosen = {}
        local function search(startIdx, left)
            if left == 0 then
                for _, idx in ipairs(chosen) do
                    splits[idx].split = splits[idx].split == "vertical" and "horizontal" or "vertical"
                end
                local fitted = tryRatiosOnly(probe, rect, gap, minRatio, maxRatio, floors, skipIDs, groupInsets)
                if fitted then
                    -- Mark flipped splits as auto-pinned so later ratio changes keep them.
                    local fSplits = flippableSplits(fitted, includeUserPins)
                    for _, idx in ipairs(chosen) do
                        if fSplits[idx] then
                            fSplits[idx].autoPin = true
                            if includeUserPins then fSplits[idx].userPin = nil end
                        end
                    end
                    return fitted
                end
                -- Restore before next combination.
                for _, idx in ipairs(chosen) do
                    splits[idx].split = splits[idx].split == "vertical" and "horizontal" or "vertical"
                end
                return nil
            end
            for i = startIdx, n - left + 1 do
                chosen[#chosen + 1] = i
                local hit = search(i + 1, left - 1)
                chosen[#chosen] = nil
                if hit then return hit end
            end
            return nil
        end
        for k = 1, n do
            local hit = search(1, k)
            if hit then return hit end
        end
        return nil
    end

    -- Greedy fallback for very large trees: flip splits that reduce overflow.
    for i = n, 1, -1 do
        local s = splits[i]
        local memoBefore = {}
        local bw, bh = subtreeMin(probe, gap, minRatio, maxRatio, floors, skipIDs, groupInsets, true, memoBefore)
        local overBefore = math.max(0, bw - rect.w) + math.max(0, bh - rect.h)
        s.split = s.split == "vertical" and "horizontal" or "vertical"
        local memoAfter = {}
        local aw, ah = subtreeMin(probe, gap, minRatio, maxRatio, floors, skipIDs, groupInsets, true, memoAfter)
        local overAfter = math.max(0, aw - rect.w) + math.max(0, ah - rect.h)
        if overAfter < overBefore then
            s.autoPin = true
            if includeUserPins then s.userPin = nil end
            local fitted = tryRatiosOnly(probe, rect, gap, minRatio, maxRatio, floors, skipIDs, groupInsets)
            if fitted then return fitted end
        else
            s.split = s.split == "vertical" and "horizontal" or "vertical"
        end
    end
    return nil
end

-- Dwindle rebuild sorted by descending floor area (largest constraints placed
-- at the shallowest splits where they have the most room).
local function tryRebuild(tree, rect, gap, minRatio, maxRatio, floors, skipIDs, groupInsets)
    local leaves = Tree.leaves(Tree.clone(tree))
    if #leaves <= 1 then return nil end
    table.sort(leaves, function(a, b)
        local fa, fb = floors[a.windowID], floors[b.windowID]
        local aa = (fa and fa.isEvidence) and ((fa.w or 0) * (fa.h or 0)) or 0
        local ab = (fb and fb.isEvidence) and ((fb.w or 0) * (fb.h or 0)) or 0
        if aa ~= ab then return aa > ab end
        return a.windowID < b.windowID
    end)

    local built = leaves[1]
    for i = 2, #leaves do
        local leaf = leaves[i]
        -- Insert beside the rightmost leaf along the longer axis of its slot.
        local rects = computeRects(built, rect, gap, minRatio, maxRatio, groupInsets)
        local targetID = Tree.rightmostLeafID(built)
        local tr = rects[targetID] or rect
        local split = (tr.w > 1.5 * tr.h) and "vertical" or "horizontal"
        local function attach(node)
            if node.windowID == targetID then
                return { split = split, ratio = 0.5, a = node, b = leaf }
            end
            if node.windowID ~= nil then return node end
            node.a = attach(node.a)
            node.b = attach(node.b)
            return node
        end
        built = attach(built)
    end
    return tryRatiosOnly(built, rect, gap, minRatio, maxRatio, floors, skipIDs, groupInsets)
        or tryFlipAxes(built, rect, gap, minRatio, maxRatio, floors, skipIDs, groupInsets, true)
end

-- Removes every id in `dropSet` from a cloned tree.
local function removeIDs(tree, dropSet)
    local out = Tree.clone(tree)
    for id in pairs(dropSet) do
        out = Tree.removeID(out, id)
    end
    return out
end

-- Drop priority comparator: newcomers first, then unprotected incumbents
-- largest floor area first, protected last.
local function dropPriorityOrder(leaves, floors, newcomerIDs, protectedIDs)
    local order = {}
    for i, l in ipairs(leaves) do order[i] = l.windowID end
    table.sort(order, function(a, b)
        local pa = protectedIDs[a] and 1 or 0
        local pb = protectedIDs[b] and 1 or 0
        if pa ~= pb then return pa < pb end
        local na = newcomerIDs[a] and 0 or 1
        local nb = newcomerIDs[b] and 0 or 1
        if na ~= nb then return na < nb end
        local fa, fb = floors[a], floors[b]
        local aa = (fa and fa.isEvidence) and ((fa.w or 0) * (fa.h or 0)) or 0
        local ab = (fb and fb.isEvidence) and ((fb.w or 0) * (fb.h or 0)) or 0
        if aa ~= ab then return aa > ab end
        return a > b
    end)
    return order
end

-- Pure BSP fit judge.
-- req = { tree, rect, gap, minRatio, maxRatio, policy = "automatic"|"user",
--         floor = fn(wid)->floor, protectedIDs = {}, newcomerIDs = {},
--         skipIDs = {}, groupInsets = {} }
function M.judge(req)
    local tree = req.tree
    local rect = req.rect
    if not tree or not rect then
        return { status = "fits", tree = tree }
    end
    local gap = req.gap or (S.cfg and S.cfg.tiling and S.cfg.tiling.innerGap) or 5
    local minRatio = req.minRatio or (S.cfg and S.cfg.tiling and S.cfg.tiling.minRatio) or 0.2
    local maxRatio = req.maxRatio or (S.cfg and S.cfg.tiling and S.cfg.tiling.maxRatio) or 0.8
    local policy = req.policy or "automatic"
    local floorFn = req.floor or M.floorFor
    local protectedIDs = req.protectedIDs or {}
    local newcomerIDs = req.newcomerIDs or {}
    local skipIDs = req.skipIDs or {}
    local groupInsets = req.groupInsets or {}

    local leaves = Tree.leaves(tree)
    local floors = {}
    local anyEvidence = false
    for _, leaf in ipairs(leaves) do
        local f = floorFn(leaf.windowID)
        floors[leaf.windowID] = f
        if f and f.isEvidence and not skipIDs[leaf.windowID] and not leaf.pseudo then
            anyEvidence = true
        end
    end

    -- Fast path: no evidence floors at all, or tree already fits in full.
    if not anyEvidence then
        return { status = "fits", tree = tree }
    end
    local okFull, conflictFull = checkEvidenceFloors(tree, rect, gap, minRatio, maxRatio, floors, skipIDs, groupInsets, false)
    if okFull then
        return { status = "fits", tree = tree }
    end

    -- Stage A (automatic): drop windows that cannot fit alone on this rect,
    -- never emptying the tree (last surviving window stays).
    local dropped = {}
    local droppedSet = {}
    local workTree = tree
    if policy == "automatic" and #leaves > 1 then
        local order = dropPriorityOrder(leaves, floors, newcomerIDs, protectedIDs)
        local remainingCount = #leaves
        for _, id in ipairs(order) do
            if remainingCount <= 1 then break end
            local f = floors[id]
            if f and f.isEvidence and not skipIDs[id] then
                local inset = groupInsets[id] or 0
                if (f.w or 0) > rect.w + SLACK + TOLERANCE
                   or ((f.h or 0) > 0 and (f.h + inset) > rect.h + SLACK + TOLERANCE) then
                    dropped[#dropped + 1] = id
                    droppedSet[id] = true
                    remainingCount = remainingCount - 1
                end
            end
        end
        if #dropped > 0 then
            workTree = removeIDs(tree, droppedSet)
            if checkEvidenceFloors(workTree, rect, gap, minRatio, maxRatio, floors, skipIDs, groupInsets, false) then
                return { status = "cannotFit", drop = dropped, rest = workTree }
            end
        end
    end

    -- Helper: steps 1-3 on a candidate tree.
    local function fitSteps123(t, allowUserPinFlip)
        local r1 = tryRatiosOnly(t, rect, gap, minRatio, maxRatio, floors, skipIDs, groupInsets)
        if r1 then return r1, nil end
        local r2 = tryFlipAxes(t, rect, gap, minRatio, maxRatio, floors, skipIDs, groupInsets, false)
        if r2 then return r2, "flippedAxes" end
        if allowUserPinFlip then
            local r3 = tryFlipAxes(t, rect, gap, minRatio, maxRatio, floors, skipIDs, groupInsets, true)
            if r3 then return r3, "droppedUserPins" end
        end
        return nil, nil
    end

    -- Stage B Step 1 & 2: ratios only, then flip unpinned/auto-pinned axes.
    local fitted, how = fitSteps123(workTree, false)
    if fitted then
        if #dropped > 0 then
            return { status = "cannotFit", drop = dropped, rest = fitted }
        end
        if how then return { status = "reshaped", how = how, tree = fitted } end
        return { status = "fits", tree = fitted }
    end

    -- User policy stops after step 2 and refuses (caller rolls back + shakes).
    if policy == "user" then
        local _, cid = checkEvidenceFloors(workTree, rect, gap, minRatio, maxRatio, floors, skipIDs, groupInsets, true)
        return {
            status = "refused",
            conflict = cid or conflictFull,
            reason = "Not enough room for window minimum size",
        }
    end

    -- Automatic policy: if both newcomers and incumbents are present, try
    -- dropping newcomers first before breaking user pins or dropping incumbents.
    local workLeaves = Tree.leaves(workTree)
    local hasNewcomer, hasIncumbent = false, false
    for _, l in ipairs(workLeaves) do
        if newcomerIDs[l.windowID] then hasNewcomer = true else hasIncumbent = true end
    end
    if hasNewcomer and hasIncumbent then
        local ncDrop = {}
        local ncSet = {}
        for _, l in ipairs(workLeaves) do
            if newcomerIDs[l.windowID] then
                ncDrop[#ncDrop + 1] = l.windowID
                ncSet[l.windowID] = true
            end
        end
        local incTree = removeIDs(workTree, ncSet)
        if incTree then
            local fInc = fitSteps123(incTree, true)
                or tryRebuild(incTree, rect, gap, minRatio, maxRatio, floors, skipIDs, groupInsets)
            if fInc then
                local allDrops = {}
                for _, id in ipairs(dropped) do allDrops[#allDrops + 1] = id end
                for _, id in ipairs(ncDrop) do allDrops[#allDrops + 1] = id end
                return { status = "cannotFit", drop = allDrops, rest = fInc }
            end
        end
    end

    -- Step 3: flip user-pinned splits.
    local r3 = tryFlipAxes(workTree, rect, gap, minRatio, maxRatio, floors, skipIDs, groupInsets, true)
    if r3 then
        if #dropped > 0 then return { status = "cannotFit", drop = dropped, rest = r3 } end
        return { status = "reshaped", how = "droppedUserPins", tree = r3 }
    end

    -- Step 4: dwindle rebuild in descending floor-area order.
    local r4 = tryRebuild(workTree, rect, gap, minRatio, maxRatio, floors, skipIDs, groupInsets)
    if r4 then
        if #dropped > 0 then return { status = "cannotFit", drop = dropped, rest = r4 } end
        return { status = "reshaped", how = "rebuilt", tree = r4 }
    end

    -- Step 5: drop fewest windows so the rest fits (never emptying the tree).
    if #workLeaves <= 1 then
        if #dropped > 0 then return { status = "cannotFit", drop = dropped, rest = workTree } end
        return { status = "cannotFit", drop = {}, rest = workTree }
    end

    local order = dropPriorityOrder(workLeaves, floors, newcomerIDs, protectedIDs)
    if #order <= EXACT_DROP_LIMIT then
        local chosen = {}
        local function searchDrop(startIdx, left)
            if left == 0 then
                local ds = {}
                for _, id in ipairs(chosen) do ds[id] = true end
                local rem = removeIDs(workTree, ds)
                if not rem then return nil end
                local okRem = fitSteps123(rem, true)
                if okRem then
                    local allDrops = {}
                    for _, id in ipairs(dropped) do allDrops[#allDrops + 1] = id end
                    for _, id in ipairs(chosen) do allDrops[#allDrops + 1] = id end
                    return { status = "cannotFit", drop = allDrops, rest = okRem }
                end
                return nil
            end
            for i = startIdx, #order - left + 1 do
                chosen[#chosen + 1] = order[i]
                local hit = searchDrop(i + 1, left - 1)
                chosen[#chosen] = nil
                if hit then return hit end
            end
            return nil
        end
        for k = 1, #order - 1 do
            local hit = searchDrop(1, k)
            if hit then return hit end
        end
    else
        local greedySet = {}
        local greedyList = {}
        for _, id in ipairs(dropped) do greedyList[#greedyList + 1] = id end
        for i = 1, #order - 1 do
            local id = order[i]
            greedySet[id] = true
            greedyList[#greedyList + 1] = id
            local rem = removeIDs(workTree, greedySet)
            local okRem = rem and fitSteps123(rem, true)
            if okRem then
                return { status = "cannotFit", drop = greedyList, rest = okRem }
            end
        end
    end

    -- Fallback: keep only the last window in priority order.
    local keepID = order[#order]
    local allDrops = {}
    for _, id in ipairs(dropped) do allDrops[#allDrops + 1] = id end
    local dropAll = {}
    for i = 1, #order - 1 do
        allDrops[#allDrops + 1] = order[i]
        dropAll[order[i]] = true
    end
    local lastTree = removeIDs(workTree, dropAll) or Tree.leaf(keepID)
    return { status = "cannotFit", drop = allDrops, rest = lastTree }
end

-- ---------------------------------------------------------------------------
-- Pure Frame Readback & Overlap Validator
-- ---------------------------------------------------------------------------

-- Validates actual readback frames against planned targets and usable rect.
-- targets: array of { id =, rect = {x,y,w,h}, before = {x,y,w,h}|nil, pseudo = bool }
-- actualFrames: { [id] = { x, y, w, h } }
function M.validateFrames(targets, actualFrames, usableFrame, gap)
    local refusals = {}
    local overlaps = {}
    local missing = {}
    local firstConflict, firstReason = nil, nil

    for _, t in ipairs(targets) do
        local a = actualFrames[t.id]
        if not a or (a.w or 0) <= 0 or (a.h or 0) <= 0 then
            missing[#missing + 1] = t.id
        else
            local r = t.rect
            local refusedW = a.w > r.w + SLACK
            local refusedH = a.h > r.h + SLACK
            local sizeOff = math.abs(a.w - r.w) > SLACK or math.abs(a.h - r.h) > SLACK
            local posOff = math.abs(a.x - r.x) > SLACK or math.abs(a.y - r.y) > SLACK
            if refusedW or refusedH or sizeOff or posOff then
                refusals[t.id] = {
                    refusedW = refusedW,
                    refusedH = refusedH,
                    sizeOff = sizeOff,
                    posOff = posOff,
                    actual = a,
                    target = r,
                    before = t.before,
                }
                if not firstConflict then
                    firstConflict = t.id
                    firstReason = (refusedW or refusedH) and "Window refused minimum size" or "Window refused target frame"
                end
            elseif usableFrame and not t.pseudo then
                if a.x < usableFrame.x - SLACK
                   or a.y < usableFrame.y - SLACK
                   or a.x + a.w > usableFrame.x + usableFrame.w + SLACK
                   or a.y + a.h > usableFrame.y + usableFrame.h + SLACK then
                    refusals[t.id] = {
                        outside = true,
                        actual = a,
                        target = r,
                        before = t.before,
                    }
                    if not firstConflict then
                        firstConflict = t.id
                        firstReason = "Window overflowed display bounds"
                    end
                end
            end
        end
    end

    -- Pairwise overlap check among non-pseudo tiled targets.
    local active = {}
    for _, t in ipairs(targets) do
        local a = actualFrames[t.id]
        if a and not t.pseudo then
            active[#active + 1] = { id = t.id, frame = a }
        end
    end
    for i = 1, #active do
        local a = active[i].frame
        for j = i + 1, #active do
            local b = active[j].frame
            local ox = math.min(a.x + a.w, b.x + b.w) - math.max(a.x, b.x)
            local oy = math.min(a.y + a.h, b.y + b.h) - math.max(a.y, b.y)
            if ox > 1 and oy > 1 then
                overlaps[#overlaps + 1] = { active[i].id, active[j].id }
                if not firstConflict then
                    firstConflict = active[i].id
                    firstReason = "Windows overlapped"
                end
            end
        end
    end

    local accepted = (#missing == 0) and (next(refusals) == nil) and (#overlaps == 0)
    return {
        accepted = accepted,
        missing = missing,
        refusals = refusals,
        overlaps = overlaps,
        conflict = firstConflict,
        reason = firstReason,
    }
end

M.computeRects = computeRects

return M
