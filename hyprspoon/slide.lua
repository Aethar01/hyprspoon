-- hyprspoon/slide.lua: Workspaces sliding in and out as they switch, like Hyprland's.
--
-- The windows switch at once, as without this; a picture of the switch
-- slides over them and goes (hyprspoon.native.slide, hyprspoon/native/slide.m). Each
-- capture costs WindowServer about 40ms, so there's one per switch: the
-- windows of the workspace being left, kept to slide in with when it comes
-- back, if it still has the same windows on the same display then. Without
-- a picture to slide in, the one leaving slides off over the windows
-- already in place.
--
-- Scratchpads come up from an edge and go back to it, like Hyprland's
-- "slide bottom": going, one capture of their windows, kept for the next
-- time; coming, one of the workspace they cover, to slide over (their own
-- windows are already in place beneath).
--
-- A swipe (hyprspoon/swipe.lua) drags the slide with the fingers: one capture as
-- it starts, and the switch itself only once the fingers lift past halfway
-- (or flick), the spring carrying on from their speed.
--
-- Needs Screen Recording permission for Hammerspoon.

local M = {}
package.loaded["hyprspoon.slide"] = M

local S = require("hyprspoon.state")
local Util = require("hyprspoon.util")
local Anim = require("hyprspoon.anim")
local Errors = require("hyprspoon.errors")

-- The native module, loaded by M.start(); false if unavailable or off.
local native = false

-- Monitor UUID -> { [workspace n] = { ids = its windows, dx, dy, w, h, fw, fh, scale } }
-- when its picture was taken. Keeping a separate cache per monitor lets
-- switching between an external display and the built-in screen reuse each
-- display's own pictures and wallpapers without colliding or wiping the other.
local kept = {}

-- Monitor UUID -> last seen { dx, dy, w, h, fw, fh, scale } for invalidating
-- only a monitor whose resolution, scale, or usable insets changed.
local monitorGeom = {}

-- Settle timer after a display change to refresh live wallpapers once macOS
-- finishes drawing the newly activated display.
local wallpaperTimer = nil

-- The key the picture of the workspace beneath a scratchpad is kept under.
-- Far below any negative display-local workspace ID (-1, -2, ...).
local STILL = -100000

-- The direction pictures come in from, per configured edge or axis
-- (1 along an axis: the next workspace comes from the right, or below).
local EDGES = {
    bottom = { 0, 1 }, top = { 0, -1 }, right = { 1, 0 }, left = { -1, 0 },
    horizontal = { 1, 0 }, vertical = { 0, 1 },
}

-- A swipe's slide while the fingers are down, and until when the switch
-- it ends in is already shown.
local pan = nil
local panShownUntil = 0

local function signature(ids)
    local list = {}
    for i, id in ipairs(ids) do list[i] = id end
    table.sort(list)
    return table.concat(list, ",")
end

local function rect(f)
    return { x = f.x, y = f.y, w = f.w, h = f.h }
end

local function screenGeometry(screen)
    local f = screen:frame()
    local ff = screen.fullFrame and screen:fullFrame() or f
    local mode = screen.currentMode and screen:currentMode()
    local scale = mode and mode.scale or 1
    return {
        dx = f.x - ff.x, dy = f.y - ff.y,
        w = f.w, h = f.h,
        fw = ff.w, fh = ff.h,
        scale = scale,
        frame = rect(f),
        fullFrame = rect(ff),
    }
end

local function sameGeometry(a, b)
    return a ~= nil and b ~= nil
        and a.dx == b.dx and a.dy == b.dy
        and a.w == b.w and a.h == b.h
        and a.fw == b.fw and a.fh == b.fh
        and a.scale == b.scale
end

local function wallpaperPathFor(screen)
    if not (screen and screen.desktopImageURL) then return nil end
    local url = screen:desktopImageURL()
    if type(url) ~= "string" then return nil end
    local path = url:match("^file://(.+)$")
    if not path then return nil end
    return (path:gsub("%%(%x%x)", function(hex) return string.char(tonumber(hex, 16)) end))
end

-- Takes workspace `n`'s windows `ids` on `screen` into its kept picture
-- (key `key`, `n` by default); true if there was anything to take.
-- Passes each window's current border ring spec (`Border.ringFor`) so
-- workspace switches, swipes, and scratchpad slides keep crisp vector borders.
local function take(n, ids, screen, key, geom)
    local uuid = screen:getUUID()
    local g = geom or screenGeometry(screen)
    local rings = nil
    local Border = package.loaded["hyprspoon.border"]
    if #ids > 0 and Border and Border.ringFor then
        rings = {}
        for i = 1, #ids do
            local id = ids[i]
            local win = Util.winByID and Util.winByID[id]
            if win then
                local r = Border.ringFor(win)
                if r then rings[id] = r end
            end
        end
    end
    local took = #ids > 0 and native.capture(key or n, ids, uuid, g.fullFrame, rings)
    if not key and uuid then
        local byMon = kept[uuid]
        if took then
            if not byMon then byMon = {} kept[uuid] = byMon end
            byMon[n] = { ids = signature(ids), geom = g }
        elseif byMon then
            byMon[n] = nil
        end
    end
    return took
end

-- Whether workspace `n`'s picture shows it with the windows `ids`, on `screen`.
local function current(n, ids, screen, geom)
    local uuid = screen:getUUID()
    local byMon = uuid and kept[uuid]
    local k = byMon and byMon[n]
    return k ~= nil and k.ids == signature(ids) and sameGeometry(k.geom, geom or screenGeometry(screen))
end

-- Records that workspace `n`'s picture was already captured into native
-- `pictures[]` for `screen` (e.g. when the overview opens), so leaving via
-- overview keeps slide-in pictures warm for later workspace switches.
function M.noteCaptured(n, ids, screen)
    if not native or not n or not screen or not ids or #ids == 0 then return end
    local uuid = screen:getUUID()
    if not uuid then return end
    local byMon = kept[uuid]
    if not byMon then byMon = {} kept[uuid] = byMon end
    byMon[n] = { ids = signature(ids), geom = screenGeometry(screen) }
end

-- The slide over `screen`'s usable area, moving as animations.workspaces says.
local function slide(screen, t, geom)
    local cfg = type(S.cfg.slide) == "table" and S.cfg.slide or {}
    local g = geom or screenGeometry(screen)
    t.monitor = screen:getUUID()
    t.frame = g.frame
    t.fullFrame = g.fullFrame
    t.scale = g.scale
    t.wallpaperPath = wallpaperPathFor(screen)
    for k, v in pairs(Anim.get("workspaces")) do t[k] = v end
    t.wallpaperAge = cfg.wallpaperRefresh or 0
    return t
end

-- The direction for edge or axis `name`, times `sign`; nil when off.
local function toward(name, sign)
    local e = name and EDGES[name]
    if not e then return nil end
    return e[1] * sign, e[2] * sign
end

-- Display `screen` goes from workspace `from` (showing `outIds`) to `to`
-- (with `inIds`), `dir` 1 if `to` comes after `from`, -1 before. Call
-- before the windows move: it waits for the capture. True if a slide
-- covers the switch (this one, or the swipe's that just showed it).
function M.switch(screen, from, to, outIds, inIds, dir)
    if S.overviewSuppressSlide or not native or not S.cfg.slide or not screen then return false end
    if hs.timer.secondsSinceEpoch() < panShownUntil then
        panShownUntil = 0
        return true
    end
    local dx, dy = toward(S.cfg.slide.workspaces, dir)
    if not dx then return false end
    local g = screenGeometry(screen)
    local took = from and take(from, outIds, screen, nil, g)
    local into = current(to, inIds, screen, g) and to or nil
    if not took and not into then return false end
    native.run(slide(screen, {
        out = took and from or nil,
        into = into,
        dx = dx,
        dy = dy,
        -- Over the wallpaper when sliding a picture in: the windows it
        -- shows are already in place beneath.
        backdrop = into ~= nil,
    }, g))
    return true
end

-- Scratchpad `n` (with `ids`) comes up over the workspace showing on
-- `screen` (with `baseIds`). Call before its windows move. True if a
-- slide covers it.
function M.showScratchpad(screen, n, ids, baseIds)
    if S.overviewSuppressSlide or not native or not S.cfg.slide or not screen then return false end
    local g = screenGeometry(screen)
    if not current(n, ids, screen, g) then return false end
    local dx, dy = toward(S.cfg.slide.scratchpads, 1)
    if not dx then return false end
    local still = take(nil, baseIds, screen, STILL, g)
    native.run(slide(screen, { into = n, still = still and STILL or nil, dx = dx, dy = dy, backdrop = true }, g))
    return true
end

-- Scratchpad `n` (with `ids`) goes back off `screen`, over the workspace
-- beneath. Call before its windows move. True if a slide covers it.
function M.hideScratchpad(screen, n, ids)
    if S.overviewSuppressSlide or not native or not S.cfg.slide or not screen then return false end
    local dx, dy = toward(S.cfg.slide.scratchpads, -1)
    if not dx then return false end
    local g = screenGeometry(screen)
    if not take(n, ids, screen, nil, g) then return false end
    native.run(slide(screen, { out = n, dx = dx, dy = dy }, g))
    return true
end

-- Whether swipes can drag a slide.
function M.canPan()
    return native and S.cfg.slide and toward(S.cfg.slide.workspaces, 1) ~= nil or false
end

-- A swipe on `screen` starts from workspace `from` (showing `outIds`)
-- towards `to` (with `inIds`), `dir` as for M.switch: the slide goes up,
-- unmoved. True if it shows anything.
function M.beginPan(screen, from, to, outIds, inIds, dir)
    pan = nil
    if not M.canPan() or not screen then return false end
    local dx, dy = toward(S.cfg.slide.workspaces, dir)
    local g = screenGeometry(screen)
    local took = take(from, outIds, screen, nil, g)
    local into = current(to, inIds, screen, g) and to or nil
    if not took and not into then return false end
    -- Always over the wallpaper: the windows leaving are still beneath.
    if native.begin(slide(screen, { out = took and from or nil, into = into, dx = dx, dy = dy, backdrop = true }, g)) then
        pan = true
    end
    return pan == true
end

-- The swipe's slide is `progress` of the way along (0 to 1).
function M.trackPan(progress)
    if pan then native.track(progress) end
end

-- The fingers lifted: the slide springs on and the switch follows straight
-- after (`commit`), or it springs back. `velocity` is in progress per second.
function M.endPan(commit, velocity)
    if not pan then return end
    pan = nil
    native.finish(commit and 1 or 0, velocity or 0)
    if commit then panShownUntil = hs.timer.secondsSinceEpoch() + 0.5 end
end

-- Windows `ids`' frames as WindowServer has them ({[id] = rect}), without
-- asking their apps; nil without the native module.
function M.bounds(ids)
    local mod = native or Util.native("slide")
    return mod and mod.bounds and mod.bounds(ids) or nil
end

local changeHooked = nil -- the module M.start() gave its onChange handler

-- Retiles asked for, by token: called once their overlay is up (or not).
local pending = {}
local pendingTimers = {}
local readyHooked = nil
local RETILE_READY_TIMEOUT = 1.5

local function ready(token, up)
    local timer = pendingTimers[token]
    if timer then
        timer:stop()
        pendingTimers[token] = nil
    end
    local done = pending[token]
    pending[token] = nil
    if done then done(up) end
end

-- A retile on `screen` (experimental.captureRetile): `tiles` is a list of
-- { wid =, from = rect, to = rect, appear =, ring = }, gliding (and new
-- ones growing) as animations.windows says, fading as animations.fadeIn
-- does, over the wallpaper, or over a scratchpad the workspace it covers.
-- Returns at once, true if asked for: the capture runs off the main
-- thread, and `done(up)` is called once pictures cover the windows (`up`)
-- or can't, for the windows to move then. A retile still on show is
-- carried on from where its tiles are drawn. With `cover`, the tiles stay
-- where they are, over a window that has just opened (see M.cover).
function M.retile(screen, tiles, done, cover)
    local mod = native or Util.native("slide")
    if not mod or not mod.retile or not mod.onReady or not screen or not tiles or #tiles == 0 then return false end
    -- Over a scratchpad, the workspace it covers is the backdrop.
    local beneath = require("hyprspoon.spaces").beneath(screen:getUUID())
    if readyHooked ~= mod then
        mod.onReady(ready)
        readyHooked = mod
    end
    local g = screenGeometry(screen)
    local retile = type(S.cfg.experimental.captureRetile) == "table" and S.cfg.experimental.captureRetile or {}
    local token = mod.retile({
        monitor = screen:getUUID(),
        frame = g.frame,
        fullFrame = g.fullFrame,
        scale = g.scale,
        wallpaperPath = wallpaperPathFor(screen),
        move = Anim.get("windows"),
        fade = Anim.get("fadeIn"),
        hold = retile.hold or 0.05,
        popin = retile.popin or 0.8,
        mirror = retile.mirror or 32,
        refresh = retile.refresh == nil and "live" or retile.refresh,
        wallpaperAge = S.cfg.slide and S.cfg.slide.wallpaperRefresh or 0,
        beneath = beneath,
        tiles = tiles,
        cover = cover == true,
    })
    if not token then return false end
    pending[token] = done
    if hs and hs.timer and hs.timer.doAfter then
        pendingTimers[token] = hs.timer.doAfter(RETILE_READY_TIMEOUT, function()
            pendingTimers[token] = nil
            ready(token, false)
        end)
    end
    return true
end

-- experimental.captureRetile.cover: a new window is covered as it arrives by
-- pictures of the tiles taken beforehand, not once they've been captured.
-- They're taken again as a retile or slide comes down, as focus moves and as a
-- modifier goes down (the start of most ways to open a window), and let go
-- once too old to use (WARM_MAX_AGE in native/slide.m).
local WARM_AFTER = 0.25
local WARM_AGAIN = 0.3
local WARM_FOR = 6
local warmTimer, coolTimer, modifierTap = nil, nil, nil
local warmedAt = 0

local function covers()
    local opt = S.cfg.experimental and S.cfg.experimental.captureRetile
    return type(opt) == "table" and opt.cover == true
end

local function warmModule()
    if not covers() then return nil end
    local mod = native or changeHooked or Util.native("slide")
    return mod and mod.warm and mod or nil
end

-- Takes the tiles' pictures now, on every display or just `onlyUUID`.
function M.warmNow(onlyUUID)
    local mod = warmModule()
    if not mod or S.overviewOpen or S.dragState then return end
    if warmTimer then warmTimer:stop() end
    local Layout = require("hyprspoon.layout")
    for _, screen in ipairs(hs.screen.allScreens()) do
        local uuid = screen:getUUID()
        if uuid and (not onlyUUID or uuid == onlyUUID) then
            local ids = {}
            for i, t in ipairs(Layout.tilesOnShow(screen) or {}) do ids[i] = t.id end
            if #ids > 0 then mod.warm(uuid, ids) end
        end
    end
    warmedAt = hs.timer.secondsSinceEpoch()
    if not coolTimer then
        coolTimer = hs.timer.delayed.new(WARM_FOR, function()
            local m = native or changeHooked
            if m and m.warm then m.warm() end
        end)
    end
    coolTimer:start()
end

-- Takes them once things have been still for a moment.
function M.warmSoon()
    if not warmModule() then return end
    if not warmTimer then warmTimer = hs.timer.delayed.new(WARM_AFTER, function() M.warmNow() end) end
    warmTimer:start()
end

-- Covers a window that has just opened on `screen`: `tiles` as for M.retile,
-- each staying put. It comes down by itself if no retile follows.
function M.cover(screen, tiles)
    if not warmModule() then return false end
    return M.retile(screen, tiles, function() end, true)
end

local function startWarm()
    if not warmModule() or not hs.eventtap then return end
    local held = false
    modifierTap = hs.eventtap.new({ hs.eventtap.event.types.flagsChanged }, Errors.guard("a modifier key", function(e)
        local flags = e:getFlags()
        local down = flags.cmd or flags.alt or flags.ctrl or false
        if down and not held and hs.timer.secondsSinceEpoch() - warmedAt > WARM_AGAIN then
            -- Off the tap: the key mustn't wait for it.
            Errors.after(0, "taking the tiles' pictures", function() M.warmNow(require("hyprspoon.layout").focusedUUID()) end)
        end
        held = down
        return false
    end)):start()
    M.warmSoon()
end

local function stopWarm()
    if modifierTap then modifierTap:stop() modifierTap = nil end
    if warmTimer then warmTimer:stop() warmTimer = nil end
    if coolTimer then coolTimer:stop() coolTimer = nil end
    warmedAt = 0
end

-- How a dragged window looks (mouse.dragEffect): { scale =, opacity =,
-- duration = } from the option (true for the defaults), or nil when off.
-- Out-of-range numbers are brought into range; others are the defaults.
local EFFECT = { scale = 0.95, opacity = 0.8, duration = 0.15 }
local EFFECT_RANGE = { scale = { 0.1, 1 }, opacity = { 0.05, 1 }, duration = { 0, 2 } }

function M.dragEffect(opt)
    if opt == true then opt = {} end
    if type(opt) ~= "table" then return nil end
    local out = {}
    for k, default in pairs(EFFECT) do
        local v = tonumber(opt[k])
        local range = EFFECT_RANGE[k]
        out[k] = v and math.min(range[2], math.max(range[1], v)) or default
    end
    return out
end

-- A modifier-drag moving a picture of its window instead of the window
-- (mouse.dragEffect; see hyprspoon/native/lift.h): the lifter for
-- frames.dragBegin and the share of its size the picture shrinks to, or
-- nil when off, without the native module, or without Screen Recording
-- permission. The drag must end with M.land().
function M.lifter()
    local effect = M.dragEffect(S.cfg.mouse and S.cfg.mouse.dragEffect)
    local mod = effect and (native or Util.native("slide"))
    if not mod or not mod.lifter then return nil end
    -- Drawn at the finest resolution of any display: it can be dragged
    -- onto any of them.
    local resolution = 1
    for _, screen in ipairs(hs.screen.allScreens()) do
        local mode = screen:currentMode()
        if mode and mode.scale and mode.scale > resolution then resolution = mode.scale end
    end
    local Border = package.loaded["hyprspoon.border"]
    local lift = mod.lifter({
        scale = effect.scale,
        opacity = effect.opacity,
        duration = effect.duration,
        resolution = resolution,
        ring = Border and Border.activeStyle and Border.activeStyle() or nil,
    })
    if not lift then return nil end
    return lift, effect.scale
end

-- A drag with a lifter has ended, its window in place: the picture fades
-- over it (or never comes up, if it wasn't up yet).
function M.land()
    local mod = native or Util.native("slide")
    if mod and mod.land then mod.land() end
end

-- A drop that changed nothing: the picture glides back to `frame` (where
-- its window was as the drag began, still parked) as windows move, then
-- `done` runs (to bring the window back and M.land()). At once without
-- the native glide.
local homeTimer = nil
function M.home(frame, done)
    M.cancelHome()
    local mod = native or Util.native("slide")
    local took = mod and mod.home and mod.home(frame, Anim.get("windows"))
    if not took or took <= 0 then return done() end
    homeTimer = hs.timer.doAfter(took, function()
        homeTimer = nil
        done()
    end)
end

-- A new drag begins: a picture still going home is left to it.
-- Returns true if an active glide-home timer was cancelled.
function M.cancelHome()
    if not homeTimer then return false end
    homeTimer:stop()
    homeTimer = nil
    return true
end

local function primeWallpapers(force)
    if not native then return end
    for _, screen in ipairs(hs.screen.allScreens()) do
        native.wallpaper(rect(screen:fullFrame()), screen:getUUID(), wallpaperPathFor(screen), force == true)
    end
end

-- Workspace `n` is gone: its picture with it on every monitor.
function M.forget(n)
    if not native then return end
    local had = false
    for _, byMon in pairs(kept) do
        if byMon[n] then
            byMon[n] = nil
            had = true
        end
    end
    if had then native.forget(n) end
end

-- Window `id` closed: drop any cached thumbnail and scroll-away layer for it.
function M.forgetWindow(id)
    if not id then return end
    local mod = native or Util.native("slide")
    if mod and mod.forgetWindow then mod.forgetWindow(id) end
end

-- Updates the active/inactive ring colors on a live captureRetile overlay so a
-- focus change arriving mid-retile shows the accent color immediately.
function M.restyleRings(activeID, activeColor, inactiveColor)
    if not native or not native.restyle then return end
    native.restyle(activeID, activeColor, inactiveColor)
end

-- Displays changed: keep each monitor's own picture and wallpaper cache,
-- dropping only monitors whose resolution, scale, or usable insets changed,
-- and refresh wallpapers again once displays settle so a transient black
-- frame during display wake/reconfig never sticks.
function M.reset()
    if not native then return end
    if wallpaperTimer then wallpaperTimer:stop() wallpaperTimer = nil end
    for _, screen in ipairs(hs.screen.allScreens()) do
        local uuid = screen:getUUID()
        if uuid then
            local g = screenGeometry(screen)
            local prev = monitorGeom[uuid]
            if prev and not sameGeometry(prev, g) then
                kept[uuid] = nil
                native.forget(nil, uuid)
            end
            monitorGeom[uuid] = g
        end
    end
    primeWallpapers(false)
    if hs and hs.timer and hs.timer.doAfter then
        wallpaperTimer = hs.timer.doAfter(1.5, function()
            wallpaperTimer = nil
            primeWallpapers(true)
        end)
    end
end

function M.start()
    local wantSlide = S.cfg.slide and true or false
    local wantRetile = S.cfg.experimental and S.cfg.experimental.captureRetile and true or false
    local wantDragEffect = M.dragEffect(S.cfg.mouse and S.cfg.mouse.dragEffect) ~= nil
    local mod = (wantSlide or wantRetile or wantDragEffect) and Util.native("slide") or false
    if not mod then
        if Util.disableFeature then
            local reason = Util.nativeError and Util.nativeError("slide") or "unavailable"
            if wantSlide then Util.disableFeature("slides", reason) end
            if wantRetile then Util.disableFeature("captureRetile", reason) end
            if wantDragEffect then Util.disableFeature("dragEffect", reason) end
        end
        return
    end
    if wantRetile and (not mod.retile or not mod.onReady) and Util.disableFeature then
        Util.disableFeature("captureRetile", "slide module needs rebuild (make -C hyprspoon/native)")
    end
    if wantDragEffect and Util.disableFeature then
        if not Util.native("frames") then
            Util.disableFeature("dragEffect", Util.nativeError and Util.nativeError("frames") or "frames module unavailable")
        elseif not mod.lifter then
            Util.disableFeature("dragEffect", "slide module needs rebuild (make -C hyprspoon/native)")
        elseif not mod.lifter({}) then
            Util.disableFeature("dragEffect", "needs Screen Recording permission")
        end
    end
    if mod.onChange then
        mod.onChange(function(on)
            require("hyprspoon.groupbar").suspend("slide", on)
            local StandIn = package.loaded["hyprspoon.standin"]
            if StandIn and StandIn.suspend then StandIn.suspend("slide", on) end
            if not on then M.warmSoon() end
        end)
        changeHooked = mod
    end
    if wantRetile then startWarm() end
    if not wantSlide then return end
    native = mod
    M.reset()
end

function M.stop()
    M.cancelHome()
    stopWarm()
    if wallpaperTimer then wallpaperTimer:stop() wallpaperTimer = nil end
    for _, t in pairs(pendingTimers) do t:stop() end
    pendingTimers = {}
    pending = {}
    pan = nil
    panShownUntil = 0
    kept = {}
    monitorGeom = {}
    local mod = native or changeHooked or readyHooked
    if mod then
        if mod.forget then mod.forget() end
        if mod.stop then
            mod.stop()
        else
            if mod.onChange then mod.onChange(nil) end
            if mod.onReady then mod.onReady(nil) end
            if mod.finish then mod.finish(0, 0) end
        end
    end
    native = false
    changeHooked = nil
    readyHooked = nil
    require("hyprspoon.groupbar").suspend("slide", false)
    local StandIn = package.loaded["hyprspoon.standin"]
    if StandIn and StandIn.suspend then StandIn.suspend("slide", false) end
end

return M
