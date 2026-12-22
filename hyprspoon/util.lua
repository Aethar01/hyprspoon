-- hyprspoon/util.lua: Small helpers: logging, window classification, focus records, pointer warping.

local M = {}
package.loaded["hyprspoon.util"] = M

local S = require("hyprspoon.state")
local Tree = require("hyprspoon.tree")
local Border = require("hyprspoon.border")

-- ---------------------------------------------------------------------------
-- Helpers
-- ---------------------------------------------------------------------------

-- hs.drawing.color tables are leaf values, not nested option groups:
-- merging `{ hex = ... }` with `{ red = ... }` would leave `hex` intact.
local function isColorTable(t)
    return t.hex ~= nil or t.red ~= nil or t.green ~= nil or t.blue ~= nil
        or t.white ~= nil or t.hue ~= nil or t.list ~= nil
end

local function deepMerge(base, override)
    local out = {}
    for k, v in pairs(base) do
        if type(v) == "table" and next(v) ~= nil and v[1] == nil and not isColorTable(v)
           and type(override[k]) == "table" then
            out[k] = deepMerge(v, override[k])
        elseif override[k] ~= nil then
            out[k] = override[k]
        else
            out[k] = v
        end
    end
    for k, v in pairs(override) do
        if out[k] == nil then out[k] = v end
    end
    return out
end

S.cfg = deepMerge(S.defaults, {})

-- Our own record of focus, kept in step with the BSP tree. macOS's idea of
-- the focused window lags our actions and can be moved by the system (e.g. on
-- close), so actions read this; macOS is only asked to *do* things.
local focusHistory = {} -- most recent first
local focusTimes = {}   -- window id -> when it last gained focus
local winByID = {}      -- window id -> hs.window, for every tiled window
local pidByID = {}      -- window id -> owning process, for telling tab swaps

local function dlog(fmt, ...)
    if S.cfg.debug then
        print(string.format("[hyprspoon %.3f] " .. fmt, hs.timer.secondsSinceEpoch() % 1000, ...))
    end
end

local function idList(list, f)
    local out = {}
    for _, x in ipairs(list) do out[#out + 1] = tostring(f and f(x) or x) end
    return "[" .. table.concat(out, ",") .. "]"
end

-- macOS's view of focus (an accessibility query). Use Focus.currentWindow()
-- for actions; this is for checking what macOS actually did.
local function focusedWindow()
    return hs.window.focusedWindow()
end

-- Match the dedicated player title, not browser tabs mentioning PiP.
local PIP_TITLES = {
    "^[Pp]icture[- ][Ii]n[- ][Pp]icture$",
    "^[Pp][Ii][Pp]$",
}

local function isPictureInPicture(win)
    if not win then return false end
    local title = win:title() or ""
    for _, pattern in ipairs(PIP_TITLES) do
        if title:match(pattern) then return true end
    end
    return false
end

-- Besides standard windows, dialogs and panels (preferences, inspectors,
-- tool palettes) are managed, always as floats. Apps also keep invisible
-- helper windows with those roles (menu bar and notification overlays);
-- unlike real subwindows they have no close button. Some real dialogs lack
-- one too (Tailscale's prompts), but those are modal or have a default or
-- cancel button, which the helpers never do. Neither changes over a
-- window's lifetime, so each window is classified once.
local MANAGED_ROLES = { "AXStandardWindow", "AXDialog", "AXFloatingWindow", "AXSystemDialog" }
local windowKinds = {} -- window id -> "standard" | "subwindow" | "ignored"
local windowKindRetry = {} -- window id -> earliest time to retry after AX error
local WINDOW_KIND_BACKOFF = 2.0

local function windowKind(win)
    local id = win:id()
    if not id then return "ignored" end
    if windowKinds[id] then return windowKinds[id] end
    local now = hs and hs.timer and hs.timer.secondsSinceEpoch and hs.timer.secondsSinceEpoch()
    local retryAt = windowKindRetry[id]
    if retryAt and now and now < retryAt then
        return "ignored"
    end
    local subrole = win:subrole()
    if not subrole or subrole == "" then
        -- Busy app or half-initialized window: retry later instead of
        -- permanently caching it as ignored.
        if now then windowKindRetry[id] = now + WINDOW_KIND_BACKOFF end
        return "ignored"
    end
    local kind = "standard"
    if subrole ~= "AXStandardWindow" then
        local ok, result = pcall(function()
            local ax = hs.axuielement.windowElement(win)
            if not ax then return nil end
            return (ax:attributeValue("AXCloseButton") ~= nil
                or ax:attributeValue("AXModal") == true
                or ax:attributeValue("AXDefaultButton") ~= nil
                or ax:attributeValue("AXCancelButton") ~= nil) and "subwindow" or "ignored"
        end)
        -- Unreadable (a busy app or AX unavailable): back off briefly instead
        -- of blocking every managedWindows() call or permanently ignoring it.
        if not ok or result == nil then
            if now then windowKindRetry[id] = now + WINDOW_KIND_BACKOFF end
            return "ignored"
        end
        kind = result
    end
    windowKindRetry[id] = nil
    windowKinds[id] = kind
    return kind
end

-- The rules (S.cfg.rules) matching a window, merged into one table: later
-- matches override earlier ones. Worked out once per window.
local windowRules = {} -- window id -> merged rule
local titleRuleApplied = {} -- window id -> true once a title rule has matched
local MATCHERS = { app = true, title = true, role = true, subrole = true }

local function hasTitleRules()
    for _, rule in ipairs((S.cfg and S.cfg.rules) or {}) do
        if rule.title then return true end
    end
    return false
end

local function evaluateRules(win)
    local out, matchedTitle = {}, false
    local rules = S.cfg.rules or {}
    if #rules > 0 then
        local app = win:application()
        local name = app and app:name() or ""
        local title, role, subrole = nil, nil, nil
        for _, rule in ipairs(rules) do
            local match = rule.app == nil or rule.app == name
            if match and rule.role then
                role = role or win:role() or ""
                match = role == rule.role
            end
            if match and rule.subrole then
                subrole = subrole or win:subrole() or ""
                match = subrole == rule.subrole
            end
            if match and rule.title then
                title = title or win:title() or ""
                local ok, hit = pcall(string.match, title, rule.title)
                match = ok and hit ~= nil
            end
            if match then
                if rule.title then matchedTitle = true end
                for k, v in pairs(rule) do
                    if not MATCHERS[k] then out[k] = v end
                end
            end
        end
    end
    return out, matchedTitle
end

-- Borders can read rules before the title settles; those reads must not
-- populate the cache that placement and workspace assignment share.
local function rulesFor(win, uncached)
    local id = win:id()
    if id and windowRules[id] then return windowRules[id] end
    local out, matchedTitle = evaluateRules(win)
    if id and not uncached then
        windowRules[id] = out
        if matchedTitle then titleRuleApplied[id] = true end
    end
    return out
end

-- Re-evaluates title-based rules once when a window's title settles after
-- opening (e.g. Electron/browser popouts that open with an empty title).
-- Returns the newly matched merged rule if a title rule matched for the first time.
local function reevaluateTitleRules(win)
    local id = win and win:id()
    if not id or titleRuleApplied[id] or not hasTitleRules() then return nil end
    local out, matchedTitle = evaluateRules(win)
    if not matchedTitle then return nil end
    titleRuleApplied[id] = true
    windowRules[id] = out
    return out
end

-- The filter's windows minus the helper windows above. getWindows() asks
-- macOS whether each window's app is still running and re-sorts on every
-- call, so the list is kept until the filter reports a change (callers must
-- not modify it). A window that couldn't be classified yet keeps the list
-- uncached, so it is asked about again.
local managedCache = nil
local managedCacheUntil = nil
local lastManaged = {}
local inGetWindows = false
-- Live windows that hs.window.filter falsely dropped (e.g. transient
-- NSRunningApplication failure in getWindows). Kept until the filter reports
-- them again or WindowServer confirms they are gone.
local retainedWindows = {}
local kindRetryTimer = nil
local isWindowAlive

-- WindowServer reports moves, resizes and restacks only of the windows a
-- connection asks about, each ask replacing the last: hyprspoon.native.events and
-- hyprspoon.native.border are both told the managed windows (the set changes in
-- bursts).
local watchTimer = nil

local function watchWindows()
    if watchTimer then watchTimer:start() end
end

local function forgetManagedWindows()
    managedCache = nil
    managedCacheUntil = nil
    -- The windows with rings follow the set.
    Border.sync()
    watchWindows()
end

local function retainWindow(win)
    local id = win and win:id()
    if not id then return end
    retainedWindows[id] = win
    winByID[id] = winByID[id] or win
    if not pidByID[id] and win.pid then pidByID[id] = win:pid() end
    forgetManagedWindows()
end

local function unretainWindow(id)
    if id and retainedWindows[id] then
        retainedWindows[id] = nil
        forgetManagedWindows()
    end
end

local function scheduleKindRetry(untilTime)
    if not (untilTime and hs and hs.timer and hs.timer.doAfter and hs.timer.secondsSinceEpoch) then return end
    local delay = math.max(0.05, untilTime - hs.timer.secondsSinceEpoch() + 0.02)
    if kindRetryTimer then kindRetryTimer:stop() end
    kindRetryTimer = hs.timer.doAfter(delay, function()
        kindRetryTimer = nil
        if not S.running.windowFilter then return end
        forgetManagedWindows()
        local Layout = package.loaded["hyprspoon.layout"]
        if Layout and Layout.scheduleRetile then Layout.scheduleRetile(false) end
    end)
end

local function managedWindows()
    local now = hs and hs.timer and hs.timer.secondsSinceEpoch and hs.timer.secondsSinceEpoch()
    if managedCache and (not managedCacheUntil or not now or now < managedCacheUntil) then
        return managedCache
    end
    -- hs.window.filter:getWindows() can synchronously emit windowDestroyed /
    -- windowNotInCurrentSpace if an app's isRunning() transiently fails.
    -- Re-entering getWindows() from those callbacks mutates wf.windows mid-loop
    -- and crashes Lua's `next`; return the last snapshot instead.
    if inGetWindows then return lastManaged end
    local out, complete, seen, retryAt = {}, true, {}, nil
    local raw = {}
    if S.running.windowFilter then
        inGetWindows = true
        local ok, list = pcall(S.running.windowFilter.getWindows, S.running.windowFilter)
        inGetWindows = false
        if ok and type(list) == "table" then
            raw = list
        else
            complete = false
        end
    end
    for _, win in ipairs(raw) do
        local id = win:id()
        if id then
            seen[id] = true
            retainedWindows[id] = nil
            if windowKind(win) ~= "ignored" then
                out[#out + 1] = win
                winByID[id] = winByID[id] or win
                if not pidByID[id] and win.pid then pidByID[id] = win:pid() end
            end
            if not windowKinds[id] then
                if windowKindRetry[id] then
                    if not retryAt or windowKindRetry[id] < retryAt then retryAt = windowKindRetry[id] end
                else
                    complete = false
                end
            end
        end
    end
    -- The filter never reports some windows an app shows: the window left
    -- holding the other tabs after a native tab is torn off. Discovery finds
    -- them in the app's own window list (S.nativeShown), and everything
    -- that walks the managed windows (query, the overview, workspace moves)
    -- needs them too. Discovery forgets this list when that set changes.
    for _, w in ipairs(S.nativeShown or {}) do
        local win = w.win
        if win and not seen[w.id] and win:id() == w.id then
            if windowKind(win) ~= "ignored" then
                seen[w.id] = true
                out[#out + 1] = win
                winByID[w.id] = winByID[w.id] or win
                if not pidByID[w.id] then pidByID[w.id] = w.pid or (win.pid and win:pid()) end
            elseif not windowKinds[w.id] and windowKindRetry[w.id] then
                if not retryAt or windowKindRetry[w.id] < retryAt then retryAt = windowKindRetry[w.id] end
            end
        end
    end
    -- Live windows the window filter falsely dropped after a transient
    -- NSRunningApplication lookup failure: keep them visible to sync/layout
    -- until the filter reports them again or WindowServer confirms closure.
    if next(retainedWindows) ~= nil then
        local live = nil
        local frames = M.native and M.native("frames")
        if frames and frames.liveIDs then live = frames.liveIDs() end
        for id, win in pairs(retainedWindows) do
            if not seen[id] then
                local alive = win:id() == id and (live and live[id] == true or (not live and isWindowAlive(id)))
                if not alive then
                    retainedWindows[id] = nil
                elseif not (S.fullscreen and S.fullscreen[id]) and not (S.offSpace and S.offSpace[id])
                       and not (win.isMinimized and win:isMinimized())
                       and (not win.isVisible or win:isVisible()) then
                    if windowKind(win) ~= "ignored" then
                        seen[id] = true
                        out[#out + 1] = win
                        winByID[id] = winByID[id] or win
                        if not pidByID[id] and win.pid then pidByID[id] = win:pid() end
                    elseif not windowKinds[id] and windowKindRetry[id] then
                        if not retryAt or windowKindRetry[id] < retryAt then retryAt = windowKindRetry[id] end
                    end
                end
            end
        end
    end
    if complete and S.running.windowFilter then
        managedCache = out
        managedCacheUntil = retryAt
    else
        managedCache = nil
        managedCacheUntil = nil
    end
    if retryAt then scheduleKindRetry(retryAt) end
    if #out > 0 or complete then lastManaged = out end
    return out
end

local function isInGetWindows()
    return inGetWindows
end

-- The hs.window for window `id`, if it's one we manage.
local function windowFor(id)
    local win = winByID[id]
    if win and win:id() == id then return win end
    for _, w in ipairs(managedWindows()) do
        if w:id() == id then return w end
    end
    return nil
end

-- The native modules in hyprspoon/native (built with `make -C hyprspoon/native`): nil
-- for one that isn't built or won't load. Callers fall back to Lua (or turn off
-- native-only features) and record each disabled feature via disableFeature()
-- so the console and query() report it clearly once.
local natives = {}
local nativeErrors = {}
local disabled = {}

local function describeNativeError(err)
    local s = tostring(err or "unavailable")
    local sym = s:match("(SkyLight has no [%w_]+)")
    if sym then return sym end
    if s:find("no WindowServer connection", 1, true) then return "no WindowServer connection" end
    if s:find("not found", 1, true) or s:find("no file", 1, true) then
        return "module not built (build with: make -C hyprspoon/native)"
    end
    return s:match("^[^\n]+") or s
end

-- Records that `feature` was turned off for `reason` (and prints one console
-- line naming it, once per start()). `fallback`, when given, notes what took
-- over in Lua.
local function disableFeature(feature, reason, fallback)
    if not feature or disabled[feature] then return end
    reason = tostring(reason or "unavailable")
    disabled[feature] = reason
    if fallback then
        print(string.format("hyprspoon: %s turned off (%s): %s", feature, fallback, reason))
    else
        print(string.format("hyprspoon: %s turned off: %s", feature, reason))
    end
end

local function nativeError(name)
    return nativeErrors[name]
end

-- Disabled native features as a sorted list of { feature =, reason = },
-- for query().
local function disabledFeatures()
    local names, out = {}, {}
    for name in pairs(disabled) do names[#names + 1] = name end
    table.sort(names)
    for i, name in ipairs(names) do
        out[i] = { feature = name, reason = disabled[name] }
    end
    return out
end

-- Native modules stay loaded over reloads (luaKeepLoaded in native/luacall.h),
-- and macOS gives back the one it has for a path however often the file there
-- is rebuilt. So each build is loaded through a hard link named after its
-- file, in native/.loaded, and the links of older builds go. Without one
-- (a read-only folder), a rebuild needs Hammerspoon restarted.
local function buildPath(path, name)
    local fs = hs.fs
    if not (fs and fs.attributes and fs.link and fs.mkdir and fs.dir) then return path end
    local file = fs.attributes(path)
    if not (file and file.ino) then return path end
    local dir = path:match("^(.*/)") .. ".loaded/"
    local own = string.format("%s-%d-%d.so", name, file.ino, math.floor(tonumber(file.modification) or 0))
    if not fs.attributes(dir .. own) then
        fs.mkdir(dir)
        if not fs.link(path, dir .. own) then return path end
        local old = {}
        for entry in fs.dir(dir) do
            if entry ~= own and entry:match("^(%a+)%-%d+%-%d+%.so$") == name then old[#old + 1] = entry end
        end
        for _, entry in ipairs(old) do os.remove(dir .. entry) end
    end
    return dir .. own
end

local function openNative(name, path)
    local full = "hyprspoon.native." .. name
    if package.loaded[full] or package.preload[full] or not path then return require(full) end
    local ok, own = pcall(buildPath, path, name)
    if not ok or own == path then return require(full) end
    local open, err = package.loadlib(own, "luaopen_hyprspoon_native_" .. name)
    if not open then error(err, 0) end
    local mod = open(full, own)
    package.loaded[full] = mod
    return mod
end

local function native(name)
    if natives[name] == nil then
        -- macOS refuses a downloaded module still marked as quarantined, but
        -- only after holding Hammerspoon up for seconds while it checks, so
        -- don't try.
        local path = package.searchpath("hyprspoon.native." .. name, package.cpath)
        if path and hs.fs and hs.fs.xattr and hs.fs.xattr.get(path, "com.apple.quarantine") then
            local dir = path:match("^(.*/)hyprspoon/native/")
            nativeErrors[name] = dir
                and ("quarantined (run: xattr -dr com.apple.quarantine " .. dir .. ")")
                or "quarantined by macOS"
            natives[name] = false
        else
            local ok, mod = pcall(openNative, name, path)
            if ok then
                natives[name] = mod
            else
                natives[name] = false
                nativeErrors[name] = describeNativeError(mod)
            end
        end
    end
    if natives[name] == false and name == "frames" then
        disableFeature("nativeFrames", nativeErrors.frames, "using Lua fallback")
    end
    return natives[name] or nil
end

-- Gives `win` the frame `rect`, eased over `duration` seconds: on the app's
-- own queue with hyprspoon.native.frames (returning at once, and a slow app holds
-- up nobody else), else through hs.window. With `from`, the window is put
-- there first and eases from there.
local OWN_PID = hs.processInfo and hs.processInfo.processID

local function setFrame(win, rect, duration, from)
    local frames = native("frames")
    local id = win:id()
    local pid = id and (pidByID[id] or win:pid())
    -- Hammerspoon's own windows (the Console) are AppKit's in this process,
    -- which only the main thread may move: never on frames' queues.
    if frames and id and pid and pid ~= OWN_PID then
        if from then
            frames.set(pid, id, rect.x, rect.y, rect.w, rect.h, duration or 0,
                from.x, from.y, from.w, from.h)
        else
            frames.set(pid, id, rect.x, rect.y, rect.w, rect.h, duration or 0)
        end
    else
        if from then win:setFrame(from, 0) end
        win:setFrame(rect, duration or 0)
    end
end

watchTimer = hs.timer.delayed.new(0.01, function()
    if not S.running.windowFilter then return end
    local ids = {}
    for _, win in ipairs(managedWindows()) do
        local id = win:id()
        if id then ids[#ids + 1] = id end
    end
    if S.running.events then S.running.events.watch(ids) end
    Border.watch(ids)
end)

-- Focuses `win`: through WindowServer with hyprspoon.native.frames, which doesn't
-- wait for the app (hs.window:focus() goes through accessibility, and a
-- busy app holds up the main thread for as long as it takes to answer).
-- `raise` false leaves it where it is in its app's stacking: raising is an
-- accessibility call, only needed when one of its app's windows covers it
-- (bringing the app to the front puts it above other apps' windows).
local function focusWindow(win, raise)
    local frames = native("frames")
    local id = win:id()
    local pid = id and (pidByID[id] or win:pid())
    if frames and id and pid and frames.focus(pid, id, raise ~= false) then return end
    win:focus()
end

-- Raises `win` on its app's serial queue with hyprspoon.native.frames so a
-- busy app never blocks the main thread, falling back to win:raise().
local function raiseWindow(win, id, pid)
    if not win then return end
    local wid = id or (win.id and win:id())
    local wpid = pid or (wid and pidByID[wid]) or (win.pid and win:pid())
    local frames = native("frames")
    if frames and frames.raise and wid and wpid and wpid ~= OWN_PID and frames.raise(wpid, wid) then
        return
    end
    if win.raise then win:raise() end
end

local WARP_MOUSE_EVENT = 0x425350
local warpTimer = nil

local function warpToWindow(win)
    if not win then return end
    -- Tiled windows warp to where their tile is, not where the app currently
    -- reports the window (which lags while it resizes).
    local f = Tree.rectFor and Tree.rectFor(win:id()) or win:frame()
    if not f then return end
    local point = {
        x = f.x + f.w / 2,
        y = f.y + f.h / 2,
    }
    hs.mouse.absolutePosition(point)
    -- Warping alone doesn't send mouse movement to apps, which can leave
    -- hover UI (e.g. Zen's expanding toolbar) stuck after a focus change.
    hs.eventtap.event.newMouseEvent(hs.eventtap.event.types.mouseMoved, point)
        :setProperty(hs.eventtap.event.properties.eventSourceUserData, WARP_MOUSE_EVENT)
        :post()
end

local function warpToFocusedWindow(delay)
    if warpTimer then warpTimer:stop() warpTimer = nil end
    if delay and delay > 0 then
        warpTimer = hs.timer.doAfter(delay, function()
            warpTimer = nil
            warpToWindow(focusedWindow())
        end)
    else
        warpToWindow(focusedWindow())
    end
end

-- True when WindowServer still has window `id`, false otherwise.
-- Uses no accessibility or LaunchServices calls (which can transiently fail
-- inside hs.window.filter and emit bogus windowDestroyed events for live apps).
isWindowAlive = function(id)
    if not id then return false end
    local frames = native("frames")
    if frames and frames.liveIDs then
        local live = frames.liveIDs()
        if live then return live[id] == true end
    end
    if hs and hs.window and hs.window.list then
        for _, w in ipairs(hs.window.list(true) or {}) do
            if w.kCGWindowNumber == id then return true end
        end
    end
    return false
end

local function clearTable(t)
    if not t then return end
    for k in pairs(t) do t[k] = nil end
end

-- Drops entries for windows no longer present in WindowServer (`live` map).
local function pruneDead(live)
    if not live then return end
    for _, t in ipairs({
        winByID, pidByID, windowKinds, windowKindRetry, windowRules, titleRuleApplied, focusTimes, retainedWindows,
        S.windowInfo, S.applied, S.fullscreen, S.offSpace, S.slots, S.floatingFrames,
    }) do
        if t then
            for id in pairs(t) do
                if type(id) == "number" and not live[id] then t[id] = nil end
            end
        end
    end
    for i = #focusHistory, 1, -1 do
        if not live[focusHistory[i]] then table.remove(focusHistory, i) end
    end
end

local function diagnostics()
    local retained, retries = {}, {}
    for id in pairs(retainedWindows) do retained[#retained + 1] = id end
    for id in pairs(windowKindRetry) do retries[#retries + 1] = id end
    table.sort(retained)
    table.sort(retries)
    return {
        retained = retained,
        kindRetry = retries,
        inGetWindows = inGetWindows,
    }
end

local function stop()
    if watchTimer then watchTimer:stop() end
    if warpTimer then warpTimer:stop() warpTimer = nil end
    if kindRetryTimer then kindRetryTimer:stop() kindRetryTimer = nil end
    managedCache = nil
    managedCacheUntil = nil
    lastManaged = {}
    inGetWindows = false
    disabled = {}
    clearTable(winByID)
    clearTable(pidByID)
    clearTable(windowKinds)
    clearTable(windowKindRetry)
    clearTable(windowRules)
    clearTable(titleRuleApplied)
    clearTable(retainedWindows)
    clearTable(focusHistory)
    clearTable(focusTimes)
end

local function pointInFrame(point, frame)
    return point.x >= frame.x and point.x < (frame.x + frame.w)
       and point.y >= frame.y and point.y < (frame.y + frame.h)
end

-- Set by the mouse tap while a modifier-drag is in progress.
S.dragState = nil

local FFM_SNAPSHOT_TTL = 1.0
local FFM_HOVER_DELAY = 0.03
S.settleUntil = 0 -- when our own layout's windowMoved echoes end; see Resize.onWindowMoved
S.lastMouseTime = 0 -- last click/drag/release, to tell user resizes from app ones

M.deepMerge = deepMerge
M.native = native
M.nativeError = nativeError
M.disableFeature = disableFeature
M.disabledFeatures = disabledFeatures
M.setFrame = setFrame
M.focusWindow = focusWindow
M.raiseWindow = raiseWindow
M.focusHistory = focusHistory
M.focusTimes = focusTimes
M.winByID = winByID
M.pidByID = pidByID
M.dlog = dlog
M.idList = idList
M.focusedWindow = focusedWindow
M.PIP_TITLES = PIP_TITLES
M.isPictureInPicture = isPictureInPicture
M.MANAGED_ROLES = MANAGED_ROLES
M.windowKinds = windowKinds
M.windowKind = windowKind
M.windowRules = windowRules
M.titleRuleApplied = titleRuleApplied
M.hasTitleRules = hasTitleRules
M.reevaluateTitleRules = reevaluateTitleRules
M.rulesFor = rulesFor
M.forgetManagedWindows = forgetManagedWindows
M.retainWindow = retainWindow
M.unretainWindow = unretainWindow
M.watchWindows = watchWindows
M.managedWindows = managedWindows
M.inGetWindows = isInGetWindows
M.isWindowAlive = isWindowAlive
M.pruneDead = pruneDead
M.diagnostics = diagnostics
M.windowFor = windowFor
M.WARP_MOUSE_EVENT = WARP_MOUSE_EVENT
M.warpToWindow = warpToWindow
M.warpToFocusedWindow = warpToFocusedWindow
M.pointInFrame = pointInFrame
M.FFM_SNAPSHOT_TTL = FFM_SNAPSHOT_TTL
M.FFM_HOVER_DELAY = FFM_HOVER_DELAY
M.stop = stop

return M
