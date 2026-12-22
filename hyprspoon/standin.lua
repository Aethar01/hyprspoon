-- hyprspoon/standin.lua: Keeps floating windows visually on top of tiles via
-- floating stand-in panels (live WindowServer captures when Screen Recording
-- is granted, or frosted app/title cards otherwise).
--
-- Replaces the old focus/retile AX raise-timer hack cleanly: macOS won't let
-- a WM raise another app's window level, and AX raising on every click blinks
-- and breaks same-app floaters. Instead, whenever a tile overlaps and buries a
-- floater, a stand-in sits on the floater's frame at the floating level, cut
-- out for higher-stacked floaters, and touching it brings the real floater up
-- and passes the click on.

local M = {}
package.loaded["hyprspoon.standin"] = M

local S = require("hyprspoon.state")
local Errors = require("hyprspoon.errors")
local Util = require("hyprspoon.util")
local Tree = require("hyprspoon.tree")
local Spaces = require("hyprspoon.spaces")

local function lazy(name)
    return setmetatable({}, { __index = function(_, k) return require("hyprspoon." .. name)[k] end })
end
local Focus = lazy("focus")

-- ---------------------------------------------------------------------------
-- Pure stacking & planning helpers (100% unit-testable without native/AppKit)
-- ---------------------------------------------------------------------------

local FLOATING_LAYER = 3

-- Strict 2D overlap (touching edges do not overlap).
local function overlaps(a, b)
    if not a or not b then return false end
    return a.x < b.x + b.w and a.x + a.w > b.x
        and a.y < b.y + b.h and a.y + a.h > b.y
end

local function pointInRect(pt, r)
    return pt.x >= r.x and pt.x < r.x + r.w and pt.y >= r.y and pt.y < r.y + r.h
end

-- Front-to-back index map: wid -> 1-based depth (smaller = closer to front).
local function depthMap(stacking)
    local depth = {}
    for i, w in ipairs(stacking or {}) do
        if w.id and not depth[w.id] then depth[w.id] = i end
    end
    return depth
end

-- Managed floaters currently covered (stacked behind and overlapped) by any
-- managed tile. Returns set { [fid] = true }.
function M.covered(floaters, tiles, stacking)
    local depth = depthMap(stacking)
    local byID = {}
    for _, w in ipairs(stacking or {}) do
        if w.id and not byID[w.id] then byID[w.id] = w end
    end
    local out = {}
    for fid, fRect in pairs(floaters or {}) do
        local fd = depth[fid]
        local fw = byID[fid]
        -- Floaters already at macOS floating layer (3+) sit above normal tiles.
        if fd and fw and (fw.layer or 0) < FLOATING_LAYER then
            for tid, tRect in pairs(tiles or {}) do
                if tid ~= fid then
                    local td = depth[tid]
                    if td and td < fd and overlaps(tRect, fRect) then
                        out[fid] = true
                        break
                    end
                end
            end
        end
    end
    return out
end

-- On-screen managed floaters whose frame overlaps any tile (in front or
-- behind): each keeps its warm capture ready for instant display on click.
function M.atRisk(floaters, tiles, stacking)
    local onScreen = depthMap(stacking)
    local out = {}
    for fid, fRect in pairs(floaters or {}) do
        if onScreen[fid] then
            for tid, tRect in pairs(tiles or {}) do
                if tid ~= fid and overlaps(tRect, fRect) then
                    out[fid] = true
                    break
                end
            end
        end
    end
    return out
end

-- Visible managed floaters ordered front to back as WindowServer stacks them.
function M.floaterOrder(floaterSet, stacking)
    local seen, order = {}, {}
    for _, w in ipairs(stacking or {}) do
        if w.id and floaterSet[w.id] and not seen[w.id] then
            seen[w.id] = true
            order[#order + 1] = w.id
        end
    end
    return order
end

-- Regions each floater's stand-in must mask out so z-order among multiple
-- overlapping floaters is preserved. Returns { [fid] = { {x,y,w,h,rounded}, ... } }.
function M.chromeCuts(floaters, tiles, standIns, stacking)
    local depth = depthMap(stacking)
    local out = {}
    for fid, fRect in pairs(floaters or {}) do
        local myDepth = depth[fid]
        if myDepth then
            local cuts = {}
            for otherID, oRect in pairs(floaters) do
                if otherID ~= fid then
                    local od = depth[otherID]
                    if od and od < myDepth and overlaps(oRect, fRect) then
                        cuts[#cuts + 1] = {
                            depth = od,
                            x = oRect.x,
                            y = oRect.y,
                            w = oRect.w,
                            h = oRect.h,
                            rounded = true,
                        }
                    end
                end
            end
            if not (standIns and standIns[fid]) then
                for tid, tRect in pairs(tiles or {}) do
                    if tid ~= fid then
                        local td = depth[tid]
                        if td and td < myDepth and overlaps(tRect, fRect) then
                            cuts[#cuts + 1] = {
                                depth = td,
                                x = tRect.x,
                                y = tRect.y,
                                w = tRect.w,
                                h = tRect.h,
                                rounded = false,
                            }
                        end
                    end
                end
            end
            if #cuts > 0 then
                table.sort(cuts, function(a, b) return a.depth < b.depth end)
                out[fid] = cuts
            end
        end
    end
    return out
end

-- Determines which floaters a click at `point` on a tile is about to bury.
function M.coveredByPress(point, stacking, floaters, tiles, ownPID)
    local hit = nil
    for _, w in ipairs(stacking or {}) do
        if w.id and w.pid ~= ownPID and (w.layer or 0) >= 0 and (w.layer or 0) <= 8
           and (w.alpha or 1) > 0.01 and pointInRect(point, w) then
            hit = w
            break
        end
    end
    if not hit or not tiles[hit.id] then return nil end
    local tileRect = tiles[hit.id]
    local byID = {}
    for _, w in ipairs(stacking or {}) do
        if w.id and not byID[w.id] then byID[w.id] = w end
    end
    local buried = {}
    for fid, fRect in pairs(floaters or {}) do
        if fid ~= hit.id and overlaps(fRect, tileRect) then
            local fw = byID[fid]
            if fw and ((fw.layer or 0) == 0 or ((fw.layer or 0) == FLOATING_LAYER and fw.pid ~= hit.pid)) then
                buried[fid] = true
            end
        end
    end
    if next(buried) == nil then return nil end
    return { tile = hit.id, floaters = buried }
end

-- Builds press-tap zones mapping each tile that overlaps warm stand-in panels
-- to those panels' WindowServer window numbers.
function M.buildPressZones(floaters, tiles, warmPanels, stacking)
    local byID = {}
    for _, w in ipairs(stacking or {}) do
        if w.id and not byID[w.id] then byID[w.id] = w end
    end
    local zones = {}
    for tid, tRect in pairs(tiles or {}) do
        local tw = byID[tid]
        local panels = {}
        for fid, panelNum in pairs(warmPanels or {}) do
            local fRect = floaters[fid]
            local fw = byID[fid]
            if fRect and fw and fid ~= tid and overlaps(tRect, fRect)
               and ((fw.layer or 0) == 0 or ((fw.layer or 0) == FLOATING_LAYER and tw and fw.pid ~= tw.pid)) then
                panels[#panels + 1] = { wid = fid, panel = panelNum }
            end
        end
        if #panels > 0 then
            zones[#zones + 1] = {
                tileID = tid,
                x = tRect.x,
                y = tRect.y,
                w = tRect.w,
                h = tRect.h,
                panels = panels,
            }
        end
    end
    return zones
end

-- True when floater `fid` is stacked above every tile it overlaps (or gone).
function M.isOnTop(fid, floaters, tiles, stacking)
    local depth = depthMap(stacking)
    local fd = depth[fid]
    if not fd then return true end
    local fRect = floaters[fid]
    if not fRect then return true end
    for tid, tRect in pairs(tiles or {}) do
        if tid ~= fid then
            local td = depth[tid]
            if td and td < fd and overlaps(tRect, fRect) then
                return false
            end
        end
    end
    return true
end

M.overlaps = overlaps

-- ---------------------------------------------------------------------------
-- Runtime controller (native standin.so with pure-Lua hs.canvas fallback)
-- ---------------------------------------------------------------------------

local native = false
local running = false
local suspendedReasons = {}
local shownSet = {}         -- wid -> true
local panelNums = {}        -- wid -> panelWindowNumber (native)
local heldUntil = {}        -- wid -> timestamp (predicted press hold)
local handOff = nil         -- { id =, started =, timer = }
local confirmTimers = {}    -- wid -> { timer =, reads =, polls = }
local luaCanvases = {}      -- wid -> hs.canvas (pure-Lua fallback)
local refreshTimer = nil

local PRESS_HOLD = 0.25
local HANDOFF_TIMEOUT = 0.4
local CONFIRM_READS = 2
local CONFIRM_LIMIT = 24
local CONFIRM_INTERVAL = 1 / 60

local function isEnabled()
    local fc = S.cfg and S.cfg.float
    if fc == false then return false end
    if type(fc) == "table" and fc.keepOnTop == false then return false end
    return true
end

local function isSuspended()
    return next(suspendedReasons) ~= nil
end

local function cardOnly()
    local fc = S.cfg and S.cfg.float
    return type(fc) == "table" and fc.cardOnly == true
end

local function accentRGBA()
    local border = S.cfg and S.cfg.border
    local active = (type(border) == "table" and border.active) or "#6c99ba"
    if hs and hs.drawing and hs.drawing.color and hs.drawing.color.asRGB then
        local rgb = hs.drawing.color.asRGB(type(active) == "string" and { hex = active } or active)
        if rgb then return { rgb.red, rgb.green, rgb.blue, rgb.alpha or 1 } end
    end
    return { 0.42, 0.60, 0.73, 0.9 }
end

local function readStacking()
    local frames = Util.native and Util.native("frames")
    if frames and frames.stacking then
        return frames.stacking()
    end
    -- Fallback without native frames: approximate front-to-back from Focus snapshot.
    local snap = Focus.windowSnapshot and Focus.windowSnapshot() or {}
    local out = {}
    for i, entry in ipairs(snap) do
        local f = entry.frame
        if entry.id and f then
            out[i] = {
                id = entry.id,
                pid = (Util.pidByID and Util.pidByID[entry.id]) or 0,
                layer = 0,
                x = f.x,
                y = f.y,
                w = f.w,
                h = f.h,
                alpha = 1,
            }
        end
    end
    return out
end

-- Collects visible managed floaters and managed tiles with their current frames.
-- Excludes scratchpad members, hidden/parked windows, fullscreen windows, and
-- minimized windows.
local function collectWindows(stacking)
    local stackBounds = {}
    for _, w in ipairs(stacking or {}) do
        if w.id and not stackBounds[w.id] then stackBounds[w.id] = w end
    end
    local floaters, tiles, meta = {}, {}, {}
    if not (S.running and S.running.windowFilter) then return floaters, tiles, meta end
    for _, win in ipairs(Util.managedWindows()) do
        local id = win:id()
        if id and not Spaces.isHidden(id) and not (S.fullscreen and S.fullscreen[id])
           and not (S.offSpace and S.offSpace[id]) then
            local sb = stackBounds[id]
            local f = sb or (win.frame and win:frame())
            if f and (f.w or 0) > 1 and (f.h or 0) > 1 then
                local rect = { x = f.x, y = f.y, w = f.w, h = f.h }
                if S.autoFloat[id] then
                    -- Exclude scratchpad windows: scratchpads are their own overlay layer.
                    local ws = Spaces.workspaceOf and Spaces.workspaceOf(id)
                    local isScratch = ws and ws > 100
                    if not isScratch then
                        floaters[id] = rect
                        local app = win.application and win:application()
                        meta[id] = {
                            win = win,
                            pid = (Util.pidByID and Util.pidByID[id]) or (win.pid and win:pid()) or 0,
                            app = app and app:name() or "",
                            title = (win.title and win:title()) or "",
                        }
                    end
                elseif S.tilingEnabled and Tree.findByID(id) then
                    tiles[id] = rect
                end
            end
        end
    end
    return floaters, tiles, meta
end

local function stopConfirm(id)
    local c = confirmTimers[id]
    if c then
        if c.timer then c.timer:stop() end
        confirmTimers[id] = nil
    end
end

local function hideLuaCard(id)
    local c = luaCanvases[id]
    if c then c:hide() end
end

local function destroyLuaCard(id)
    local c = luaCanvases[id]
    if c then
        c:delete()
        luaCanvases[id] = nil
    end
end

local function showStandIn(id, rect, info, live)
    if native then
        local radius = (type(S.cfg and S.cfg.border) == "table" and S.cfg.border.radius) or 12
        local pnum = native.ensure({
            id = id,
            pid = info and info.pid or 0,
            x = rect.x,
            y = rect.y,
            w = rect.w,
            h = rect.h,
            app = info and info.app or "",
            title = info and info.title or "",
            radius = radius,
            accent = accentRGBA(),
        })
        if pnum then panelNums[id] = pnum end
        native.show(id, live)
    elseif hs and hs.canvas then
        local c = luaCanvases[id]
        if not c then
            c = hs.canvas.new(rect)
            c:level(hs.canvas.windowLevels.floating)
            c:behavior(hs.canvas.windowBehaviors.canJoinAllSpaces)
            c:mouseCallback(function(_, msg, _, x, y)
                if msg == "mouseDown" then
                    M.onTouch(id, "click", rect.x + x, rect.y + y)
                end
            end)
            luaCanvases[id] = c
        else
            c:frame(rect)
        end
        local label = (info and info.app or "Window")
        if info and info.title and info.title ~= "" and info.title ~= label then
            label = label .. "\n" .. info.title
        end
        c[1] = {
            type = "rectangle",
            action = "strokeAndFill",
            fillColor = { red = 0.14, green = 0.15, blue = 0.18, alpha = 0.94 },
            strokeColor = { red = 0.42, green = 0.60, blue = 0.73, alpha = 0.9 },
            strokeWidth = 2,
            roundedRectRadii = { xRadius = 12, yRadius = 12 },
            trackMouseDown = true,
        }
        c[2] = {
            type = "text",
            text = label,
            textColor = { white = 0.95, alpha = 0.95 },
            textAlignment = "center",
            textSize = 14,
            frame = { x = 12, y = math.max(8, rect.h / 2 - 22), w = math.max(20, rect.w - 24), h = 44 },
        }
        c:show()
    end
    shownSet[id] = true
end

local function hideStandIn(id)
    stopConfirm(id)
    heldUntil[id] = nil
    if not shownSet[id] then return end
    shownSet[id] = nil
    if native then
        native.hide(id)
    else
        hideLuaCard(id)
    end
end

local function confirmThenHide(id)
    if confirmTimers[id] then return end
    local state = { reads = 0, polls = 0 }
    confirmTimers[id] = state
    local function step()
        if confirmTimers[id] ~= state then return end
        if not shownSet[id] or (handOff and handOff.id == id) then
            stopConfirm(id)
            return
        end
        state.polls = state.polls + 1
        local stacking = readStacking()
        local floaters, tiles = collectWindows(stacking)
        if M.isOnTop(id, floaters, tiles, stacking) then
            state.reads = state.reads + 1
            if state.reads >= CONFIRM_READS then
                hideStandIn(id)
                return
            end
        else
            state.reads = 0
        end
        if state.polls >= CONFIRM_LIMIT then
            stopConfirm(id)
            return
        end
        state.timer = hs.timer.doAfter(CONFIRM_INTERVAL, step)
    end
    state.timer = hs.timer.doAfter(CONFIRM_INTERVAL, step)
end

-- User clicked/scrolled on a visible stand-in: bring the real floating window
-- up, wait for WindowServer to confirm it's on top, hide the stand-in, and
-- pass the click straight through.
function M.onTouch(wid, touch, x, y)
    if not running then return end
    if handOff and handOff.timer then handOff.timer:stop() end
    local win = Util.winByID and Util.winByID[wid] or (Util.windowFor and Util.windowFor(wid))
    if not win or (win.id and win:id() ~= wid) then
        M.forget(wid)
        return
    end

    local started = hs.timer.secondsSinceEpoch()
    local h = { id = wid, started = started }
    handOff = h
    stopConfirm(wid)
    heldUntil[wid] = nil

    Focus.focus(win)
    if Util.raiseWindow then Util.raiseWindow(win) elseif win.raise then win:raise() end

    local function finish(repost)
        if handOff ~= h then return end
        handOff = nil
        hideStandIn(wid)
        if repost and native and native.repostClick and (touch == "click" or touch == "rightClick") then
            Errors.after(0.02, "passing a click on", function()
                if native and native.repostClick then
                    native.repostClick(touch, x, y)
                end
            end)
        end
        M.refresh()
    end

    local function poll()
        if handOff ~= h then return end
        local stacking = readStacking()
        local floaters, tiles = collectWindows(stacking)
        if M.isOnTop(wid, floaters, tiles, stacking) then
            finish(true)
            return
        end
        if hs.timer.secondsSinceEpoch() - started >= HANDOFF_TIMEOUT then
            finish(false)
            return
        end
        h.timer = hs.timer.doAfter(CONFIRM_INTERVAL, poll)
    end
    h.timer = hs.timer.doAfter(CONFIRM_INTERVAL, poll)
end

-- Native press tap raised warm panels ahead of a tile click: bring Lua state
-- into sync and hold them briefly until the tile's raise lands.
local function onNativePress(tileID, floaterIDs, raisedPanels)
    if not running or isSuspended() or not isEnabled() then
        if native and native.setPanelAlpha then
            for _, pnum in ipairs(raisedPanels or {}) do
                native.setPanelAlpha(pnum, 0)
            end
        end
        return
    end
    local now = hs.timer.secondsSinceEpoch()
    local stacking = readStacking()
    local floaters, _, meta = collectWindows(stacking)
    local live = not cardOnly() and native and native.hasCapture and native.hasCapture() or false
    local keptPanels = {}
    for _, fid in ipairs(floaterIDs or {}) do
        local fRect = floaters[fid]
        if fRect and (not handOff or handOff.id ~= fid) then
            heldUntil[fid] = now + PRESS_HOLD
            showStandIn(fid, fRect, meta[fid], live)
            if panelNums[fid] then keptPanels[panelNums[fid]] = true end
        end
    end
    -- Any panel the tap raised that we didn't show goes back to alpha 0.
    if native and native.setPanelAlpha then
        for _, pnum in ipairs(raisedPanels or {}) do
            if not keptPanels[pnum] then native.setPanelAlpha(pnum, 0) end
        end
    end
    Errors.after(PRESS_HOLD + 0.03, "refreshing the stand-ins", function()
        if running then M.refresh() end
    end)
end

-- Full reconciliation of stand-ins, warm captures, occlusion cuts, and press zones.
function M.refreshNow()
    if refreshTimer then refreshTimer:stop() end
    if not running or not isEnabled() or isSuspended() then
        M.hideAll()
        return
    end
    local stacking = readStacking()
    local floaters, tiles, meta = collectWindows(stacking)
    local covered = M.covered(floaters, tiles, stacking)
    local atRisk = M.atRisk(floaters, tiles, stacking)
    local live = not cardOnly() and native and native.hasCapture and native.hasCapture() or false
    local radius = (type(S.cfg and S.cfg.border) == "table" and S.cfg.border.radius) or 12
    local now = hs.timer.secondsSinceEpoch()
    local mouseDown = hs and hs.mouse and hs.mouse.getButtons and hs.mouse.getButtons().left

    -- Drop panels for windows that are no longer visible managed floaters.
    for id in pairs(panelNums) do
        if not floaters[id] then M.forget(id) end
    end
    for id in pairs(shownSet) do
        if not floaters[id] then M.forget(id) end
    end

    -- Ensure warm panels & background capture streams for covered + atRisk floaters.
    local warmPanels = {}
    local allTracked = {}
    for id in pairs(covered) do allTracked[id] = true end
    for id in pairs(atRisk) do allTracked[id] = true end

    for id in pairs(allTracked) do
        local fRect = floaters[id]
        local info = meta[id]
        if native and fRect then
            local pnum = native.ensure({
                id = id,
                pid = info and info.pid or 0,
                x = fRect.x,
                y = fRect.y,
                w = fRect.w,
                h = fRect.h,
                app = info and info.app or "",
                title = info and info.title or "",
                radius = radius,
                accent = accentRGBA(),
            })
            if pnum then panelNums[id] = pnum end
            native.setStream(id, live)
            if not shownSet[id] and (not handOff or handOff.id ~= id)
               and (not live or native.hasPicture(id)) then
                warmPanels[id] = pnum
            end
        end
    end

    -- Stop streams on floaters no longer overlapping any tile.
    if native then
        for id in pairs(panelNums) do
            if not allTracked[id] then
                native.setStream(id, false)
            end
        end
    end

    -- Show covered floaters; confirm-then-hide uncovered ones (respecting press hold).
    for id in pairs(covered) do
        if not handOff or handOff.id ~= id then
            heldUntil[id] = nil
            stopConfirm(id)
            showStandIn(id, floaters[id], meta[id], live)
        end
    end
    for id in pairs(shownSet) do
        if not covered[id] and (not handOff or handOff.id ~= id) then
            local hold = heldUntil[id]
            if not (hold and (now < hold or mouseDown)) then
                heldUntil[id] = nil
                confirmThenHide(id)
            end
        end
    end

    -- Apply z-order occlusion cuts and push updated press zones to the tap thread.
    if native then
        local cuts = M.chromeCuts(floaters, tiles, shownSet, stacking)
        for id in pairs(panelNums) do
            native.applyCuts(id, cuts[id] or {}, radius)
        end
        local zones = M.buildPressZones(floaters, tiles, warmPanels, stacking)
        local floaterList = {}
        for id in pairs(floaters) do floaterList[#floaterList + 1] = id end
        native.setZones(zones, floaterList)
    end
end

function M.refresh()
    if not running then return end
    if not refreshTimer and hs and hs.timer and hs.timer.delayed then
        refreshTimer = hs.timer.delayed.new(0.015, M.refreshNow)
    end
    if refreshTimer then refreshTimer:start() else M.refreshNow() end
end

function M.follow(id, frame)
    if not running or not id or not frame then return end
    if not panelNums[id] and not luaCanvases[id] then return end
    if native then
        local radius = (type(S.cfg and S.cfg.border) == "table" and S.cfg.border.radius) or 12
        native.ensure({
            id = id,
            x = frame.x,
            y = frame.y,
            w = frame.w,
            h = frame.h,
            radius = radius,
        })
    elseif luaCanvases[id] then
        luaCanvases[id]:frame(frame)
    end
end

function M.suspend(reason, on)
    if not reason then return end
    if on then
        suspendedReasons[reason] = true
        M.hideAll()
    else
        suspendedReasons[reason] = nil
        if not isSuspended() then M.refresh() end
    end
end

function M.hideAll()
    for id in pairs(confirmTimers) do stopConfirm(id) end
    heldUntil = {}
    shownSet = {}
    if native then
        native.hideAll()
        native.setZones({}, {})
    else
        for id in pairs(luaCanvases) do hideLuaCard(id) end
    end
end

function M.forget(id)
    if not id then return end
    stopConfirm(id)
    heldUntil[id] = nil
    shownSet[id] = nil
    panelNums[id] = nil
    if handOff and handOff.id == id then
        if handOff.timer then handOff.timer:stop() end
        handOff = nil
    end
    if native then
        native.forget(id)
    else
        destroyLuaCard(id)
    end
end

function M.isShown(id)
    return shownSet[id] == true
end

function M.isPanelWindow(wid)
    for _, pnum in pairs(panelNums) do
        if pnum == wid then return true end
    end
    return false
end

function M.start()
    if running then return end
    running = true
    suspendedReasons = {}
    if not isEnabled() then return end
    native = (Util.native and Util.native("standin")) or false
    if native then
        native.start({
            onTouch = Errors.guard("a click on a stand-in", M.onTouch),
            onPress = Errors.guard("a click beside a floating window", onNativePress),
        })
    end
    M.refresh()
end

function M.stop()
    running = false
    if refreshTimer then refreshTimer:stop() refreshTimer = nil end
    if handOff and handOff.timer then handOff.timer:stop() end
    handOff = nil
    for id in pairs(confirmTimers) do stopConfirm(id) end
    confirmTimers = {}
    heldUntil = {}
    shownSet = {}
    panelNums = {}
    suspendedReasons = {}
    if native then
        native.stop()
        native = false
    end
    for id in pairs(luaCanvases) do destroyLuaCard(id) end
    luaCanvases = {}
end

return M
