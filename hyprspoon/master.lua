-- hyprspoon/master.lua: Master-stack ("master") and full-area ("monocle") layouts.
--
-- Both reuse the workspace's existing BSP tree solely as an ordered list of
-- leaves (Tree.leaves(tree)): switching layouts between bsp, scrolling,
-- master, and monocle preserves every window and group without rebuilding.

local M = {}
package.loaded["hyprspoon.master"] = M

local S = require("hyprspoon.state")
local Layouts = require("hyprspoon.layouts")

local function lazy(name)
    return setmetatable({}, { __index = function(_, k) return require("hyprspoon." .. name)[k] end })
end
local Util = lazy("util")
local Tree = lazy("tree")
local Layout = lazy("layout")
local Focus = lazy("focus")
local Anim = lazy("anim")

local DEFAULTS = {
    ratio = 0.55, -- share of width given to the master pane
    count = 1,    -- number of windows in the master pane
    side = "left", -- "left" or "right"
}

local ratios = {} -- tree key -> master width ratio override
local counts = {} -- tree key -> master count override

local function cfg()
    local c = S.cfg and S.cfg.master
    if type(c) ~= "table" then return DEFAULTS end
    return c
end

local function opt(name)
    local v = cfg()[name]
    if v == nil then return DEFAULTS[name] end
    return v
end

function M.mode(key)
    local name = key and Layouts.of(key)
    if name == "master" or name == "monocle" then return name end
    return nil
end

function M.ratioFor(key)
    local r = (key and ratios[key]) or opt("ratio")
    local minR = (S.cfg and S.cfg.tiling and S.cfg.tiling.minRatio) or 0.15
    local maxR = (S.cfg and S.cfg.tiling and S.cfg.tiling.maxRatio) or 0.85
    return math.max(minR, math.min(maxR, r))
end

function M.countFor(key)
    local c = math.floor((key and counts[key]) or opt("count"))
    return math.max(1, c)
end

-- Pure geometry: computes per-leaf rects for `count` windows in `area`.
-- `mode` is "master" or "monocle".
function M.rects(mode, count, area, gap, ratio, masterCount, side)
    local out = {}
    if count <= 0 then return out end
    if mode == "monocle" then
        for i = 1, count do
            out[i] = { x = area.x, y = area.y, w = area.w, h = area.h }
        end
        return out
    end

    gap = gap or 0
    local mCount = math.min(count, math.max(1, masterCount or 1))
    local sCount = count - mCount

    local function stackVertical(r, n, startIdx)
        local usable = math.max(n, r.h - (n - 1) * gap)
        local each = math.floor(usable / n)
        local y = r.y
        for i = 1, n do
            local h = (i == n) and math.max(1, r.y + r.h - y) or each
            out[startIdx + i - 1] = { x = r.x, y = y, w = r.w, h = h }
            y = y + h + gap
        end
    end

    if sCount == 0 then
        stackVertical(area, mCount, 1)
        return out
    end

    local usableW = math.max(2, area.w - gap)
    local masterW = math.max(1, math.floor(usableW * (ratio or DEFAULTS.ratio)))
    local stackW = math.max(1, usableW - masterW)
    local masterRect, stackRect
    if side == "right" then
        stackRect = { x = area.x, y = area.y, w = stackW, h = area.h }
        masterRect = { x = area.x + stackW + gap, y = area.y, w = masterW, h = area.h }
    else
        masterRect = { x = area.x, y = area.y, w = masterW, h = area.h }
        stackRect = { x = area.x + masterW + gap, y = area.y, w = stackW, h = area.h }
    end
    stackVertical(masterRect, mCount, 1)
    stackVertical(stackRect, sCount, mCount + 1)
    return out
end

function M.signature(key)
    local mode = M.mode(key)
    if mode == "master" then
        return string.format("|master %.3f,%d,%s", M.ratioFor(key), M.countFor(key), tostring(opt("side")))
    elseif mode == "monocle" then
        return "|monocle"
    end
    return ""
end

function M.arrange(key, tree, area, screen, byID, full)
    local mode = M.mode(key)
    if not mode or not tree then return false end
    local leaves = Tree.leaves(tree)
    if #leaves == 0 then return true end
    local gap = (S.cfg and S.cfg.tiling and S.cfg.tiling.innerGap) or 0
    local rects = M.rects(mode, #leaves, area, gap, M.ratioFor(key), M.countFor(key), opt("side"))

    local function toRect(r)
        if hs and hs.geometry and hs.geometry.rect then
            return hs.geometry.rect(r.x, r.y, r.w, r.h)
        end
        return r
    end

    local ids = {}
    for i, leaf in ipairs(leaves) do ids[i] = leaf.windowID end
    local nativeFrames = Util.native and Util.native("frames") or nil
    local bounds = nativeFrames and nativeFrames.bounds and nativeFrames.bounds(ids) or nil

    local function apply(opts)
        for i, leaf in ipairs(leaves) do
            Layout.applyTree(leaf, toRect(rects[i]), byID, full, opts, bounds)
        end
        if mode == "monocle" then
            -- Keep the most recently focused window on top of the monocle stack.
            local topWin = nil
            for _, fid in ipairs(Util.focusHistory or {}) do
                if byID[fid] then topWin = byID[fid] break end
            end
            topWin = topWin or byID[leaves[1].windowID]
            if topWin then
                if Util.raiseWindow then
                    Util.raiseWindow(topWin)
                elseif topWin.raise then
                    topWin:raise()
                end
            end
        end
    end

    local took = Layout.captureRetile and Layout.captureRetile(key, screen, byID, Anim.windowDuration() > 0, function()
        local plan = {}
        for i, leaf in ipairs(leaves) do
            local r = toRect(rects[i])
            Layout.applyTree(leaf, r, {}, full)
            plan[#plan + 1] = { id = leaf.windowID, win = byID[leaf.windowID], to = leaf.windowRect or r }
        end
        return plan
    end, function(up)
        apply(up and { duration = 0 } or nil)
    end)
    if not took then apply(nil) end
    return true
end

-- Keyboard resize in master layout: adjusts the master/stack split ratio.
function M.resize(key, xPct)
    if M.mode(key) ~= "master" or not xPct or xPct == 0 then return false end
    local delta = (opt("side") == "right" and -xPct or xPct) / 100
    local minR = (S.cfg and S.cfg.tiling and S.cfg.tiling.minRatio) or 0.15
    local maxR = (S.cfg and S.cfg.tiling and S.cfg.tiling.maxRatio) or 0.85
    ratios[key] = math.max(minR, math.min(maxR, M.ratioFor(key) + delta))
    Layout.tileNow(false, Tree.keyUUID(key))
    return true
end

-- Directional focus in monocle: left/up cycles previous, right/down cycles next.
function M.focus(win, direction)
    if not win or not S.tilingEnabled then return false end
    local id = win:id()
    local _, _, key = Tree.findByID(id)
    if M.mode(key) ~= "monocle" then return false end
    local leaves = Tree.leaves(S.trees[key])
    if #leaves < 2 then return false end
    local idx = nil
    for i, leaf in ipairs(leaves) do
        if leaf.windowID == id then idx = i break end
    end
    if not idx then return false end
    local step = (direction == "left" or direction == "up") and -1 or 1
    local target = leaves[((idx - 1 + step) % #leaves) + 1]
    local targetWin = target and Util.winByID[target.windowID]
    if not targetWin then return false end
    Focus.focus(targetWin)
    Util.focusWindow(targetWin, true)
    Util.warpToWindow(targetWin)
    return true
end

-- Promotes the focused window to master (or swaps master with the first stack window).
function M.swapMaster(win)
    if not win or not S.tilingEnabled then return false end
    local id = win:id()
    local _, _, key = Tree.findByID(id)
    if M.mode(key) ~= "master" then return false end
    local leaves = Tree.leaves(S.trees[key])
    if #leaves < 2 then return false end
    local masterID = leaves[1].windowID
    local otherID = (id == masterID) and leaves[2].windowID or masterID
    Tree.swapIDs(S.trees[key], id, otherID)
    Layout.tileNow(false, Tree.keyUUID(key))
    Focus.focus(win)
    Util.warpToWindow(win)
    return true
end

function M.forgetWorkspace(key)
    if key then
        ratios[key] = nil
        counts[key] = nil
    end
end

function M.stop()
    ratios = {}
    counts = {}
end

return M
