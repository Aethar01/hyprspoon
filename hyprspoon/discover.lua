-- hyprspoon/discover.lua: Finding the manageable windows on each screen.

local M = {}
package.loaded["hyprspoon.discover"] = M

local S = require("hyprspoon.state")
local Util = require("hyprspoon.util")
local Tree = require("hyprspoon.tree")
local Tabs = require("hyprspoon.tabs")
local Float = require("hyprspoon.float")
local Spaces = require("hyprspoon.spaces")
local Border = require("hyprspoon.border")
local Scroll = require("hyprspoon.scroll")

-- Each window's screen and fullscreen state, cached per window id: both are
-- accessibility calls and change only when the window moves or goes
-- fullscreen (events drop the entry), or on a forced retile (Space/display
-- changes drop everything).
S.windowInfo = {}

-- Windows known to be full screen (window id -> true), from the filter's
-- events and these lookups: by the time the filter reports a window leaving
-- its full-screen Space, the window no longer says it's full screen.
S.fullscreen = {}

-- Windows the filter last reported as off the current macOS Space.
S.offSpace = {}

-- The rect each window was last laid out to ("x,y,w,h"). A window known to be
-- in place isn't asked for its frame again; entries are dropped when the
-- window moves on its own (windowMoved outside our settle period), when the
-- user adjusts it, and on forced retiles.
S.applied = {}
local layoutChecks = {} -- window id -> pending frame verification

local function cancelLayoutCheck(id)
    local pending = layoutChecks[id]
    if pending then pending.timer:stop() layoutChecks[id] = nil end
end

-- Apps that recently had windows come or go. The window filter can miss a
-- window that comes back without an event of its own (the surviving native
-- tab after the selected one closes), so for these apps the app's own window
-- list is consulted as well.
local dirtyPids = {}
local eventWindows = {}
local nativeWindows = {}
local appCache = {}
local snapshot, snapshotPending, snapshotQueued, stopped = nil, false, false, false
local BSP_DIRTY_FOR = 3
local BSP_APP_CACHE_TTL = 0.1
local repairBackoff = {}
local unhidUntil = {} -- pid -> until when stale "other" snapshot states are ignored after app:unhide()
local generation = 0
S.nativeBackground = {}

local function markDirty(win, closed)
    if S.tilingEnabled == false then return end
    local pid, id = win and win:pid(), win and win:id()
    if pid and id then
        if not closed then
            eventWindows[pid] = eventWindows[pid] or {}
            eventWindows[pid][id] = win
        elseif eventWindows[pid] then
            eventWindows[pid][id] = nil
        end
        dirtyPids[pid] = hs.timer.secondsSinceEpoch() + BSP_DIRTY_FOR
        if M.observe then M.observe() end
    end
end

local function evictFromAppCache(cached, id)
    if not cached then return end
    if cached.winIDs then cached.winIDs[id] = nil end
    if cached.wins then
        for i = #cached.wins, 1, -1 do
            local w = cached.wins[i]
            if not w or w:id() == id then table.remove(cached.wins, i) end
        end
    end
    if cached.shown then
        for i = #cached.shown, 1, -1 do
            if cached.shown[i].id == id then table.remove(cached.shown, i) end
        end
    end
end

local function noteUnhidden(pid)
    if not pid then return end
    local now = hs and hs.timer and hs.timer.secondsSinceEpoch and hs.timer.secondsSinceEpoch() or 0
    unhidUntil[pid] = now + 0.5
    if snapshot and snapshot[pid] then
        for id, state in pairs(snapshot[pid]) do
            if state == "other" then snapshot[pid][id] = nil end
        end
    end
    appCache[pid] = nil
end

local function forget(id)
    if not id then return end
    local pid = (Util.pidByID and Util.pidByID[id]) or (nativeWindows[id] and nativeWindows[id].pid)
    nativeWindows[id] = nil
    if S.nativeBackground then S.nativeBackground[id] = nil end
    if S.nativeShown then
        for i = #S.nativeShown, 1, -1 do
            if S.nativeShown[i].id == id then table.remove(S.nativeShown, i) end
        end
    end
    if pid then
        if eventWindows[pid] then eventWindows[pid][id] = nil end
        evictFromAppCache(appCache[pid], id)
        if snapshot and snapshot[pid] then snapshot[pid][id] = nil end
    else
        for _, recent in pairs(eventWindows) do recent[id] = nil end
        for _, cached in pairs(appCache) do evictFromAppCache(cached, id) end
        if snapshot then
            for _, states in pairs(snapshot) do states[id] = nil end
        end
    end
end

-- AXWindows and tab bars are expensive and can time out. Quiet apps reuse
-- their records; events allow short-lived refreshes and a WindowServer
-- state change bypasses the TTL so switches and merges are seen promptly.

local function appWindows(pid, app)
    local ok, windows = pcall(function() return app:allWindows() end)
    if not ok or not windows or #windows == 0 then return nil end
    local out, verified = {}, {}
    for _, win in ipairs(windows) do
        local id = win:id()
        if id and win:isStandard() and win:isVisible() and not Util.isPictureInPicture(win) then
            out[#out + 1] = win
            verified[id] = true
        end
    end
    return out, verified
end

local function statesEqual(a, b)
    if a == b then return true end
    if not a or not b then return false end
    local countA = 0
    for id, state in pairs(a) do
        countA = countA + 1
        if b[id] ~= state then return false end
    end
    local countB = 0
    for _ in pairs(b) do countB = countB + 1 end
    return countA == countB
end

local function stateSignature(states)
    if not states then return "unavailable" end
    local parts = {}
    for id, state in pairs(states) do parts[#parts + 1] = id .. ":" .. state end
    table.sort(parts)
    return table.concat(parts, ",")
end

-- Focus/visibility is already evidence that a known tab is on show. Hand
-- over before the coalesced layout or AXWindows catches up, and clear the
-- old snapshot's background flag so the kind handler never raises it again.
local function handoff(win)
    if not win then return false end
    local id = win:id()
    local _, leaf, key = Tree.findByID(id)
    if not leaf or leaf.kind ~= "native" then return false end
    S.nativeBackground[id], S.offSpace[id] = nil, nil
    Util.winByID[id] = win
    if leaf.windowID ~= id then
        require("hyprspoon.layout").showMember(leaf, id, key)
        Tree.saveTrees()
    end
    return true
end

local function requestSnapshot(frames)
    if stopped or not (frames and frames.tabSnapshot) then return end
    if snapshotPending then
        snapshotQueued = true
        return
    end
    snapshotPending = true
    snapshotQueued = false
    local epoch = generation
    frames.tabSnapshot(function(result)
        if stopped or epoch ~= generation then return end
        snapshotPending = false
        local rerun = snapshotQueued
        snapshotQueued = false
        if result then
            local changed = snapshot == nil
            if not changed then
                for pid, states in pairs(result) do
                    if not statesEqual(states, snapshot[pid]) then changed = true break end
                end
            end
            if not changed then
                for pid in pairs(snapshot) do
                    if not result[pid] then changed = true break end
                end
            end
            snapshot = result
            -- A normal coalesced pass is safe during Space arrivals. It does not
            -- lay out the old filter list synchronously inside an arrival event.
            if changed then
                local Layout = require("hyprspoon.layout")
                Layout.scheduleRetile(false)
                Layout.snapshotChanged(result)
            end
        end
        if rerun then requestSnapshot(frames) end
    end)
end

local function withRecentlyChangedApps(windows)
    local pids, filtered, out, seen = {}, {}, {}, {}
    local now = hs.timer.secondsSinceEpoch()
    -- Focus/visible events can carry the new tab before AXWindows or the
    -- filter lists it. Trust that object as soon as WindowServer shows it.
    local candidates = {}
    for _, win in ipairs(windows) do candidates[#candidates + 1] = win end
    for pid, recent in pairs(eventWindows) do
        if not dirtyPids[pid] or dirtyPids[pid] < now then eventWindows[pid] = nil
        else
            for id, win in pairs(recent) do
                -- Not the app's helper windows (Outlook's drag previews):
                -- events arrive for those too.
                if snapshot and snapshot[pid] and snapshot[pid][id] == "shown"
                   and Util.windowKind(win) ~= "ignored" then
                    candidates[#candidates + 1] = win
                end
            end
        end
    end
    local ignored = {}
    for _, name in ipairs(S.cfg.ignoreApps or {}) do ignored[name] = true end
    for _, win in ipairs(candidates) do
        local pid, id = win:pid(), win:id()
        if pid and id then
            pids[pid], filtered[pid] = true, filtered[pid] or {}
            filtered[pid][#filtered[pid] + 1] = win
            if not nativeWindows[id] and win:isStandard() then
                nativeWindows[id] = { pid = pid, title = win:title() }
            end
            local leaf = Tree.setOf(id)
            if leaf and leaf.kind == "native" then
                -- Saved membership survives a reload even though AXWindows
                -- has never exposed the background members in this Lua state.
                for _, member in ipairs(leaf.members) do
                    nativeWindows[member] = nativeWindows[member] or { pid = pid }
                end
            end
        end
    end
    for _, d in pairs(nativeWindows) do pids[d.pid] = true end
    for pid, expires in pairs(dirtyPids) do
        if expires >= now then pids[pid] = true else dirtyPids[pid] = nil end
    end
    local frames = Util.native("frames")
    requestSnapshot(frames)
    local liveSet = nil
    local function aliveID(id)
        if liveSet == nil then
            liveSet = (frames and frames.liveIDs and frames.liveIDs()) or false
        end
        if liveSet then return liveSet[id] == true end
        return not Util.isWindowAlive or Util.isWindowAlive(id)
    end
    local previousBackground = S.nativeBackground
    local previousShown = {}
    for _, w in ipairs(S.nativeShown or {}) do previousShown[w.id] = true end
    S.nativeBackground, S.nativeShown = {}, {}
    for pid in pairs(pids) do
        local app = hs.application.applicationForPID(pid)
        if app and not ignored[app:name()] then
            local states = snapshot and (snapshot[pid] or {})
            local justUnhid = unhidUntil[pid] ~= nil and now < unhidUntil[pid]
            if unhidUntil[pid] and not justUnhid then unhidUntil[pid] = nil end
            local signature = stateSignature(states)
            local cached = appCache[pid]
            local missingFromCache = false
            if cached and cached.winIDs then
                for _, win in ipairs(filtered[pid] or {}) do
                    local id = win:id()
                    if id and not cached.winIDs[id] then missingFromCache = true break end
                end
            end
            local changed = not cached or cached.signature ~= signature or missingFromCache
            if changed or (dirtyPids[pid] and now - cached.time >= BSP_APP_CACHE_TTL) then
                -- Empty/failed AXWindows is uncertainty, not evidence of closure.
                local listed, verified = appWindows(pid, app)
                local wins, included = {}, {}
                for _, win in ipairs(listed or filtered[pid] or {}) do
                    local id = win:id()
                    if id then wins[#wins + 1], included[id] = win, true end
                end
                for _, win in ipairs(filtered[pid] or {}) do
                    local id = win:id()
                    if id and (not states or states[id] == "shown") and not included[id] then
                        wins[#wins + 1], included[id] = win, true
                    end
                end
                cached = { time = now, signature = signature, shown = {}, wins = wins,
                    winIDs = included, failed = listed == nil }
                appCache[pid] = cached
                local shownWins, shownIDs = {}, {}
                for _, win in ipairs(wins) do
                    local id = win:id()
                    if id and (not states or states[id] == "shown" or states[id] == "unknown")
                       and ((verified and verified[id]) or (win:isStandard() and win:isVisible()))
                       and not win:isMinimized() then
                        shownWins[#shownWins + 1] = { id = id, win = win }
                        shownIDs[#shownIDs + 1] = id
                    end
                end
                local shownBounds = (#shownIDs > 0 and frames and frames.bounds and frames.bounds(shownIDs)) or nil
                for _, item in ipairs(shownWins) do
                    local id, win = item.id, item.win
                    nativeWindows[id] = { pid = pid, title = win:title() }
                    local titles = frames and frames.tabButtons and frames.tabButtons(pid, id) or {}
                    cached.shown[#cached.shown + 1] = { id = id, pid = pid, win = win,
                        frame = (shownBounds and shownBounds[id]) or win:frame(),
                        titles = titles, count = math.max(1, #titles) }
                end
            end
            local known, wanted, windowCount = {}, {}, 0
            for id, d in pairs(nativeWindows) do if d.pid == pid then known[id] = true end end
            for id, state in pairs(states or {}) do
                windowCount = windowCount + 1
                if state == "tab" and not known[id] then wanted[id] = true end
            end
            local background = Tabs.detect(states, known)
            -- A failed Space lookup is uncertainty, including for a known
            -- background member that has no filter/AXWindows object to retain.
            for id, d in pairs(previousBackground) do
                if d.pid == pid and states and states[id] == "unknown" then background[id] = true end
            end
            local count, expected = 0, 0
            for _ in pairs(background) do count = count + 1 end
            for _, w in ipairs(cached.shown) do expected = expected + w.count - 1 end
            local repairKey = tostring(windowCount) .. ":" .. tostring(expected)
            if states and next(wanted) and #cached.shown > 0 and count ~= expected
               and frames and frames.tabWindows and repairBackoff[pid] ~= repairKey then
                -- An unresolved mismatch is retried only when the app's window
                -- count changes, not once a second for a permanent document bar.
                repairBackoff[pid] = repairKey
                local epoch = generation
                frames.tabWindows(pid, wanted, function(found)
                    if stopped or epoch ~= generation then return end
                    for id, title in pairs(found or {}) do nativeWindows[id] = { pid = pid, title = title } end
                    if next(found or {}) then require("hyprspoon.layout").scheduleRetile(false) end
                end)
            end
            for id in pairs(background) do
                S.nativeBackground[id] = nativeWindows[id]
                S.offSpace[id] = nil
            end
            for _, w in ipairs(cached.shown) do S.nativeShown[#S.nativeShown + 1] = w end
            -- Keep the filter's windows when the app list times out or lags.
            -- Only positive WindowServer evidence ("other" Space or unverified
            -- "tab") can suppress a live filter window: newly created windows
            -- (before the async snapshot finishes) and floating/modal panels
            -- (layer != 0, omitted from tabSnapshot) have states[id] == nil.
            for _, win in ipairs(cached.wins) do
                local id = win:id()
                if id and not seen[id] and (not states or states[id] == "shown"
                   or states[id] == "unknown" or background[id]
                   or (justUnhid and states[id] == "other")) then
                    out[#out + 1], seen[id] = win, true
                end
            end
            for _, win in ipairs(filtered[pid] or {}) do
                local id = win:id()
                if id and not seen[id] then
                    local st = states and states[id]
                    if not states or st == "shown" or st == "unknown" or background[id]
                       or (justUnhid and st == "other")
                       or (st == nil and aliveID(id)) then
                        out[#out + 1], seen[id] = win, true
                    end
                end
            end
            for id, d in pairs(nativeWindows) do
                if d.pid == pid then
                    if states and not states[id] and not seen[id] then
                        nativeWindows[id] = nil
                    elseif not states and not cached.failed and not seen[id] then
                        nativeWindows[id] = nil
                    end
                end
            end
        elseif not app then
            local states = snapshot and snapshot[pid]
            if states and next(states) then
                -- Transient NSRunningApplication lookup failure: WindowServer
                -- still has windows for this pid, so keep the last snapshot.
                local cached = appCache[pid]
                if cached then
                    for _, w in ipairs(cached.shown) do S.nativeShown[#S.nativeShown + 1] = w end
                    for _, win in ipairs(cached.wins) do
                        local id = win:id()
                        if id and not seen[id] and (states[id] == "shown" or states[id] == "unknown") then
                            out[#out + 1], seen[id] = win, true
                        end
                    end
                end
            else
                appCache[pid], repairBackoff[pid] = nil, nil
                for id, d in pairs(nativeWindows) do if d.pid == pid then nativeWindows[id] = nil end end
            end
        end
    end
    -- Sweep apps that closed all their windows and dropped out of `pids`,
    -- so appCache doesn't keep closed hs.window userdata alive indefinitely.
    for pid in pairs(appCache) do
        if not pids[pid] and not (snapshot and snapshot[pid] and next(snapshot[pid])) then
            appCache[pid] = nil
            repairBackoff[pid] = nil
        end
    end
    for pid in pairs(repairBackoff) do
        if not pids[pid] and not appCache[pid] then repairBackoff[pid] = nil end
    end
    -- Util.managedWindows adds the shown native windows the filter misses,
    -- so its cached list is stale once that set changes. A tab coming to
    -- the front takes its window's frame from the app (after a tear-off,
    -- the whole old window's), so a frame applied to it before no longer
    -- holds: the next pass applies its tile again.
    local same = true
    for _, w in ipairs(S.nativeShown) do
        if not previousShown[w.id] then
            same = false
            S.applied[w.id] = nil
        end
        previousShown[w.id] = nil
    end
    if not same or next(previousShown) then Util.forgetManagedWindows() end
    return out
end

local function learnTabs()
    local changed = false
    local assignments = Tabs.assign(S.nativeBackground, S.nativeShown or {}, function(id)
        local _, leaf = Tree.findByID(id)
        return leaf or S.setsAway[id]
    end)
    for id, to in pairs(assignments) do
        local _, target = Tree.findByID(to)
        target = target or S.setsAway[to]
        local _, source, key = Tree.findByID(id)
        source = source or S.setsAway[id]
        if not target and source and source.kind == "native" and S.setsAway[id] and S.autoFloat[id] then
            Tree.addMember(source, to, "native")
            S.autoFloat[to] = true
            target, changed = source, true
        end
        if not target then
            for _, w in ipairs(S.nativeShown or {}) do
                if w.id == to and Float.shouldFloat(w.win) then
                    target = { windowID = to, members = { to }, kind = "native" }
                    S.setsAway[to] = target
                    break
                end
            end
        end
        -- Groups own their native-tab sublists; #13 handles their behaviour.
        if target and target.kind ~= "group" and source ~= target and (not source or source.kind ~= "group") then
            if key then S.trees[key] = Tree.removeID(S.trees[key], id) end
            Tree.forget(id)
            Tree.addMember(target, id, "native")
            if S.setsAway[to] then S.autoFloat[id] = S.autoFloat[to] end
            changed = true
        end
    end
    -- Floating sets do not visit Layout.reconcileTree. They still hand off
    -- their shown member and let torn-off windows leave the set.
    local visible, seen = {}, {}
    for _, w in ipairs(S.nativeShown or {}) do visible[w.id] = true end
    for _, leaf in pairs(S.setsAway) do
        if leaf.kind == "native" and not seen[leaf] then
            seen[leaf] = true
            local pick = visible[leaf.windowID] and leaf.windowID
            for _, id in ipairs(leaf.members) do
                if not pick and visible[id] then pick = id end
            end
            if pick and pick ~= leaf.windowID then
                S.autoFloat[pick] = S.autoFloat[leaf.windowID]
                require("hyprspoon.layout").showMember(leaf, pick, nil)
                changed = true
            end
            for _, id in ipairs(Tabs.strays(leaf.members, leaf.windowID, visible)) do
                Tree.removeMember(leaf, id)
                changed = true
            end
        end
    end
    if changed then S.keyIndex = {} Tree.saveTrees() end
end

local passBounds, passScreens = nil, nil

local function windowInfoFor(win)
    local id = win:id()
    if not id then return {} end
    local info = S.windowInfo[id]
    if info then return info end
    local uuid = nil
    local b = passBounds and passBounds[id]
    if b and b.w and b.h and b.w > 0 and b.h > 0 and passScreens then
        local cx, cy = b.x + b.w / 2, b.y + b.h / 2
        for _, sf in ipairs(passScreens) do
            local f = sf.frame
            if cx >= f.x and cx < f.x + f.w and cy >= f.y and cy < f.y + f.h then
                uuid = sf.uuid
                break
            end
        end
    end
    if not uuid then
        local screen = win:screen()
        uuid = screen and screen:getUUID()
    end
    info = { uuid = uuid, full = win:isFullScreen() }
    -- Found to be in or out of full screen without an event (already full
    -- screen when hyprspoon started, or first met on its Space after a
    -- swipe): the rings follow.
    if S.fullscreen[id] ~= (info.full or nil) then
        S.fullscreen[id] = info.full or nil
        Border.sync()
    end
    -- A window with no screen yet (still being created) isn't cached.
    if info.uuid then S.windowInfo[id] = info end
    return info
end

-- Native tabs: the rules are in Tabs.background; the plain facts about each
-- window are gathered here, the frames and the app's own list only if asked.
local function backgroundTabs(windows)
    -- The shared snapshot already distinguishes tabs from other Spaces and
    -- detects absorbed tiled windows. No stale frame guesses are needed.
    if snapshot then return function() return false end end
    local plain = {}
    for _, win in ipairs(windows) do
        local id = win:id()
        -- Failed AXWindows cannot justify even the frame-based suppression.
        if appCache[win:pid()] and appCache[win:pid()].failed then goto continue end
        plain[#plain + 1] = {
            id = id, pid = win:pid(), win = win,
            tiled = Tree.rectFor(id) ~= nil,
            inTree = Tree.findByID(id) ~= nil,
        }
        ::continue::
    end
    local background = Tabs.background(plain,
        function(p) return p.win:frame() end,
        function(pid)
            local listed = {}
            local app = hs.application.applicationForPID(pid)
            for _, w in ipairs(app and appCache[pid] and appCache[pid].wins or {}) do
                listed[w:id()] = true
            end
            return listed
        end)
    return function(win) return background[win:id()] == true end
end

-- Windows skipped as background tabs in the latest pass. When a tab closes,
-- its replacement can still look like one for a moment (the app's window
-- list lags), so the tile handoff considers these too.
S.ghosts = {}

-- Every window seen in the latest pass, on any screen. A window that leaves
-- a tree but is still open (moved to another display or workspace, gone
-- fullscreen) keeps its focus.
S.openIDs = {}

-- Manageable windows of the showing workspaces grouped by screen UUID, in a
-- single pass (each window's screen and state are accessibility calls, so
-- don't repeat them per screen). Windows get their workspace here. With
-- `onlyUUID`, windows on other screens skip the remaining checks.
local function windowsByScreen(onlyUUID)
    stopped = false
    local byScreen = {}
    S.ghosts = {}
    S.openIDs = {}

    -- Parked windows are only counted as open.
    local allWindows = {}
    for _, win in ipairs(withRecentlyChangedApps(Util.managedWindows())) do
        local id = win:id()
        if id then
            if Spaces.isHidden(id) then
                S.openIDs[id] = true
            else
                allWindows[#allWindows + 1] = win
            end
        end
    end
    learnTabs()
    local isBackgroundTab = backgroundTabs(allWindows)
    for id in pairs(S.nativeBackground) do S.openIDs[id] = true end

    local needBounds = {}
    for _, win in ipairs(allWindows) do
        local id = win:id()
        if id and not S.windowInfo[id] and not S.nativeBackground[id] then
            needBounds[#needBounds + 1] = id
        end
    end
    local framesMod = #needBounds > 0 and Util.native("frames") or nil
    local wsBounds = framesMod and framesMod.bounds and framesMod.bounds(needBounds) or nil
    local screenFrames = nil
    if wsBounds and hs and hs.screen and hs.screen.allScreens then
        screenFrames = {}
        for _, s in ipairs(hs.screen.allScreens()) do
            local ff = s.fullFrame and s:fullFrame() or (s.frame and s:frame())
            local suuid = s.getUUID and s:getUUID()
            if ff and suuid then screenFrames[#screenFrames + 1] = { uuid = suuid, frame = ff } end
        end
    end

    passBounds, passScreens = wsBounds, screenFrames
    for _, win in ipairs(allWindows) do
        local id = win:id()
        if not id then goto continue end
        if S.nativeBackground[id] or isBackgroundTab(win) then
            S.ghosts[#S.ghosts + 1] = win
            goto continue
        end
        S.openIDs[id] = true
        local info = windowInfoFor(win)
        -- The filter only passes visible, manageable windows. One scrolled
        -- out of sight is in a corner, but stays on its own display.
        local on = Scroll.awayUUID(id) or info.uuid
        local uuid = on and not info.full and Spaces.claim(win, on)
        if uuid and (not onlyUUID or uuid == onlyUUID) and not Float.shouldFloat(win) then
            byScreen[uuid] = byScreen[uuid] or {}
            table.insert(byScreen[uuid], win)
        end
        ::continue::
    end
    passBounds, passScreens = nil, nil

    -- Stable order for initial tree construction (cache IDs to avoid O(N log N) bridge calls).
    for _, list in pairs(byScreen) do
        if #list > 1 then
            local idOf = {}
            for _, w in ipairs(list) do idOf[w] = w:id() or 0 end
            table.sort(list, function(a, b) return idOf[a] < idOf[b] end)
        end
    end

    for id, d in pairs(S.nativeBackground) do
        local leaf = Tree.setOf(id)
        local app = hs.application.applicationForPID(d.pid)
        if app then Spaces.nativeMember(id, leaf and leaf.windowID, app:bundleID(), d.title) end
    end
    return byScreen
end

-- Cancels every pending frame verification (reload, shutdown).
local switchTimers = {}
local function start()
    stopped = false
end

local function stop()
    stopped = true
    generation = generation + 1
    snapshotPending = false
    snapshotQueued = false
    snapshot = nil
    dirtyPids = {}
    eventWindows = {}
    appCache = {}
    repairBackoff = {}
    unhidUntil = {}
    for k in pairs(nativeWindows) do nativeWindows[k] = nil end
    S.nativeBackground = {}
    S.nativeShown = {}
    S.ghosts = {}
    S.openIDs = {}
    S.nativeTornBeside = nil
    for _, timer in pairs(switchTimers) do timer:stop() end
    switchTimers = {}
    for id in pairs(layoutChecks) do cancelLayoutCheck(id) end
end

local function shownSignature(states)
    local ids = {}
    for id, state in pairs(states or {}) do
        if state == "shown" and nativeWindows[id] then ids[#ids + 1] = id end
    end
    table.sort(ids)
    return table.concat(ids, ",")
end

local function pollSwitch(pid, remaining, before)
    if not pid or stopped then return end
    local frames = Util.native("frames")
    remaining = remaining or 25
    if not before then
        local states = {}
        for _, w in ipairs(S.nativeShown or {}) do if w.pid == pid then states[w.id] = "shown" end end
        before = shownSignature(states)
    end
    if switchTimers[pid] then switchTimers[pid]:stop() end
    switchTimers[pid] = hs.timer.doAfter(0.01, function()
        switchTimers[pid] = nil
        if stopped then return end
        requestSnapshot(frames)
        local states = snapshot and snapshot[pid]
        if not states then
            states = {}
            local app = hs.application.applicationForPID(pid)
            for _, win in ipairs(app and appWindows(pid, app) or {}) do
                local id = win:id()
                if id then states[id] = "shown" end
            end
        end
        if shownSignature(states) ~= before or remaining == 1 then
            require("hyprspoon.layout").tileNow(true)
        else
            pollSwitch(pid, remaining - 1, before)
        end
    end)
end

Tree.registerKind("native", {
    cycle = function(win, leaf, key, delta)
        local pid, id = win:pid(), win:id()
        local frames = Util.native("frames")
        if frames and frames.tabButtons and pid and id then
            frames.tabButtons(pid, id, delta)
        else
            -- The standard menu shortcuts remain useful without frames.so.
            local app = win:application()
            if app then app:selectMenuItem({ "Window", delta > 0 and "Show Next Tab" or "Show Previous Tab" }) end
        end
        pollSwitch(pid)
    end,
    moveOut = function(win)
        local app = win:application()
        if app then app:selectMenuItem({ "Window", "Move Tab to New Window" }) end
        pollSwitch(win:pid())
    end,
    show = function(leaf, key, from, to)
        if S.nativeBackground[to] then
            local frames = Util.native("frames")
            local d = S.nativeBackground[to]
            if frames and frames.tabShow then
                frames.tabShow(d.pid, to, from, d.title)
            end
            pollSwitch(d.pid)
        end
    end,
    strays = function(leaf, key, ids)
        S.nativeTornBeside = S.nativeTornBeside or {}
        for _, id in ipairs(ids) do
            S.nativeTornBeside[id] = leaf.windowID
            Tree.removeMember(leaf, id)
        end
    end,
})

function M.isNativeTab(win)
    local pid, id = win and win:pid(), win and win:id()
    local states = pid and snapshot and snapshot[pid]
    return states and id and states[id] == "tab" or false
end

function M.nativePeer(win)
    local pid = win and win:pid()
    if not pid then return false end
    for _, d in pairs(S.nativeBackground) do if d.pid == pid then return true end end
    return false
end

function M.observe()
    requestSnapshot(Util.native("frames"))
end

M.handoff = handoff
M.nativeWindows = nativeWindows
M.start = start
M.stop = stop
M.layoutChecks = layoutChecks
M.cancelLayoutCheck = cancelLayoutCheck
M.markDirty = markDirty
M.noteUnhidden = noteUnhidden
M.forget = forget
M.windowInfoFor = windowInfoFor
M.windowsByScreen = windowsByScreen

return M
