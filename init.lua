--- === hyprspoon ===
---
--- A Hyprland-inspired tiling window manager for Hammerspoon:
---   * toggleable BSP tiling (per workspace), with drag-and-drop and
---     split resizing by mouse, keyboard, or native window edges
---   * modifier + drag anywhere on a window to move/resize it
---   * focus follows mouse, with cursor warping on keyboard focus changes
---   * directional focus/move/swap/resize and numbered workspaces of its own,
---     switched by hotkey or trackpad swipe
---
--- Download: https://github.com/Aethar01/hyprspoon/releases/latest
---
--- Usage (~/.hammerspoon/init.lua):
---
---   hs.loadSpoon("hyprspoon")
---   spoon.hyprspoon:start({ ...options, see `S.defaults` in hyprspoon/state.lua... })
---   spoon.hyprspoon:bindHotkeys(spoon.hyprspoon.defaultHotkeys)
---
--- Nothing happens on load; start() starts the event taps and watchers.
--- Mouse bindings are configured in start()'s options because they're
--- eventtaps rather than hotkeys.

-- Modules (all under hyprspoon/):
--   state     configuration defaults and state shared between the modules
--   util      logging, window classification and rules, focus records, pointer warping
--   tree      BSP tree structure, tiles holding several windows, pseudotile sizes,
--             persistence and per-workspace keys
--   float     automatic and manual floats, initial rule placement, kept above tiles
--   focus     internal focus tracking and the window snapshot for hit testing
--   tabs      which windows are native tabs and which tile they take over
--   discover  finding the manageable windows on each screen
--   layout    laying out tiles and pseudotiles, and scheduling retiles
--   resize    resizing splits and pseudotile sizes by keyboard or mouse
--   drop      dragging a tile onto another to move it in the layout
--   mouse     modifier + drag anywhere on a window
--   ffm       focus follows mouse
--   spaces    numbered workspaces, parking hidden windows and following pins
--   restore   layouts and workspaces back after a restart
--   swipe     trackpad swipes between workspaces
--   bar       workspace numbers in the menu bar, and the row they're drawn as
--   hud       workspace pop-up and corner badge on the displays
--   border    rings around the windows, like Hyprland's borders
--   slide     workspaces sliding in and out as they switch
--   overview  every workspace at a glance, in place of Mission Control
--   hooks     callbacks and shell commands on changes, and query() for status bars
--   group     window groups and the group-bar API
--   groupbar  clickable title strips for grouped tiles
--   scroll    columns that scroll sideways, niri-style
--   layouts   which layout each workspace uses, and cycling through them
--   actions   the hotkey actions
--   fit       windows' smallest sizes, and layouts that respect them
--   standin   pictures of floating windows a tile has covered
--   errors    failures in callbacks: recorded, contained, shown once
--   health    checks for windows and flags left in the wrong state
--   init      (this file) the Spoon: the public API, start and stop
--
-- Native modules (C/Objective-C, built with `make -C hyprspoon/native`),
-- all optional: Lua keeps the basics working; slides and rings need native.
--   border    the rings, drawn and moved by WindowServer; optional masks
--             hide parts covered by other windows
--   events    window moves and resizes as WindowServer reports them;
--             filters extra occluder notifications while masking is on
--   hover     the window under the pointer, from a native event tap
--   frames    accessibility frame changes, animations and modifier-drags on
--             a background queue per app; focus without waiting for the
--             app; liveIDs() returns all WindowServer IDs, on any Space, as
--             { [id] = true }, or nil if the query fails
--   slide     the workspace slides, animated by WindowServer, and the
--             pictures moved by modifier-drags with mouse.dragEffect
--
-- Modules require each other freely (cycles are harmless: each registers
-- itself in package.loaded before requiring anything) and call each other
-- only at runtime, never while loading.

-- The modules are found beside this file (hyprspoon/*.lua and
-- hyprspoon/native/*.so).
do
    local dir = debug.getinfo(1, "S").source:match("^@(.*/)") or "./"
    package.path = dir .. "?.lua;" .. package.path
    package.cpath = dir .. "?.so;" .. package.cpath
end

local Actions = require("hyprspoon.actions")
local S = require("hyprspoon.state")
local Util = require("hyprspoon.util")
local Tree = require("hyprspoon.tree")
local Float = require("hyprspoon.float")
local Focus = require("hyprspoon.focus")
local Discover = require("hyprspoon.discover")
local Layout = require("hyprspoon.layout")
local Drop = require("hyprspoon.drop")
local Resize = require("hyprspoon.resize")
local Mouse = require("hyprspoon.mouse")
local Ffm = require("hyprspoon.ffm")
local Spaces = require("hyprspoon.spaces")
local Swipe = require("hyprspoon.swipe")
local Bar = require("hyprspoon.bar")
local Hud = require("hyprspoon.hud")
local Border = require("hyprspoon.border")
local Slide = require("hyprspoon.slide")
local Overview = require("hyprspoon.overview")
local Hooks = require("hyprspoon.hooks")
require("hyprspoon.group")
local Groupbar = require("hyprspoon.groupbar")
local Scroll = require("hyprspoon.scroll")
local Tracker = require("hyprspoon.tracker")
local Profiles = require("hyprspoon.profiles")
local Switcher = require("hyprspoon.switcher")
local Observer = require("hyprspoon.observer")
local Fit = require("hyprspoon.fit")
local StandIn = require("hyprspoon.standin")
local Errors = require("hyprspoon.errors")
local Health = require("hyprspoon.health")

-- The public API. Actions are plain functions (no `self`), so they can be
-- handed straight to hs.hotkey.bind; start and stop are Spoon methods.
local M = {
    name = "hyprspoon",
    version = "0.7.0",
    author = "Aethar",
    homepage = "https://github.com/Aethar01/hyprspoon",
    license = "MIT - https://opensource.org/licenses/MIT",

    balance = Actions.balance,
    closeWindow = Actions.closeWindow,
    focus = Actions.focus,
    activeProfile = Profiles.active,
    applyProfile = function(name)
        local changed = Profiles.apply(name)
        if changed then
            Spaces.screensChanged()
            Layout.scheduleRetile(true)
        end
        return changed
    end,
    focusFloat = Actions.focusFloat,
    -- groupNext(), groupPrev(), moveOutOfGroup(): for tiles holding several
    -- windows, show the next or previous one, or take the focused one out
    -- into a tile of its own. No arguments; nothing happens for a window
    -- that's alone in its tile.
    toggleGroup = Actions.toggleGroup,
    moveIntoGroup = Actions.moveIntoGroup,
    groupNext = Actions.groupNext,
    groupPrev = Actions.groupPrev,
    moveOutOfGroup = Actions.moveOutOfGroup,
    -- moveGroupMember("left" | "right"): move the focused group member one
    -- place along its group's bar, stopping at the ends.
    moveGroupMember = Actions.moveGroupMember,
    mirror = Actions.mirror,
    preselect = Actions.preselect,
    rotate = Actions.rotate,
    swapMaster = Actions.swapMaster,
    gotoWorkspace = Spaces.gotoWorkspace,
    gotoWorkspaceRelative = Spaces.gotoWorkspaceRelative,
    gotoPreviousWorkspace = Spaces.gotoPreviousWorkspace,
    focusDisplay = Spaces.focusDisplay,
    moveToDisplay = Spaces.moveToDisplay,
    moveWorkspaceToDisplay = Spaces.moveWorkspaceToDisplay,
    moveToWorkspaceSilent = Spaces.moveToWorkspaceSilent,
    toggleWorkspace = Spaces.toggleWorkspace,
    isTiling = Actions.isTiling,
    moveToWorkspace = Spaces.moveToWorkspace,
    resize = Actions.resize,
    swap = Actions.swap,
    move = Actions.move,
    toggleFloat = Actions.toggleFloat,
    -- cycleLayout(): the focused workspace's next layout ("bsp", "scrolling").
    -- setLayout(name): that layout for it. Kept with the workspace over a
    -- reload (see `workspaces` in hyprspoon/state.lua).
    cycleLayout = Actions.cycleLayout,
    setLayout = Actions.setLayout,
    -- With `scrolling`: niri's column actions.
    -- Unbound by default. focus, swap, move, resize and toggleMaximize act
    -- on columns too (see `scrolling` in hyprspoon/state.lua).
    cycleColumnWidth = Actions.cycleColumnWidth,
    consumeOrExpel = Actions.consumeOrExpel,
    moveColumn = Actions.moveColumn,
    centerVisibleColumns = Actions.centerVisibleColumns,
    consumeIntoColumn = Actions.consumeIntoColumn,
    expelFromColumn = Actions.expelFromColumn,
    centerColumn = Actions.centerColumn,
    expandColumn = Actions.expandColumn,
    focusColumnEnd = Actions.focusColumnEnd,
    moveColumnToEnd = Actions.moveColumnToEnd,
    focusColumn = Actions.focusColumn,
    moveColumnToIndex = Actions.moveColumnToIndex,
    resetWindowHeight = Actions.resetWindowHeight,
    toggleFullScreen = Actions.toggleFullScreen,
    toggleMaximize = Actions.toggleMaximize,
    toggleFill = Actions.toggleFill,
    toggleOverview = Overview.toggle,
    toggleSwitcher = Switcher.toggle,
    switcherMove = Switcher.moveSelection,
    isBusy = function() return S.dragState ~= nil or S.overviewOpen == true end,
    -- togglePin(): pin/unpin the focused window on its display; no arguments.
    -- A tile floats first (centred with tiling on). Unpinning keeps it floating.
    -- Works with tiling off; no focused window means no change.
    togglePin = Actions.togglePin,
    -- togglePseudo(): toggle the focused tile's own size, centred in its tile.
    -- Uses its saved pre-tiling frame, else its current frame. No arguments;
    -- no change for floats, no focused tile, or with tiling off.
    togglePseudo = Actions.togglePseudo,
    toggleSplit = Actions.toggleSplit,
    toggleTiling = Actions.toggleTiling,
    toggleWorkspaceTiling = Actions.toggleWorkspaceTiling,
    warpToFocusedWindow = Actions.warpToFocusedWindow,
    warpToWindow = Actions.warpToWindow,
    workspaces = Spaces.workspaces,
    -- spoon.hyprspoon:query() -> { focus, displays, workspaces, windows, disabled }.
    -- Call after start(). Fields are documented in README.md (Status bars)
    -- and hyprspoon/hooks.lua; missing values are false. Titles cost one
    -- accessibility call per managed window.
    query = Hooks.query,
}

-- ---------------------------------------------------------------------------
-- Hotkeys
-- ---------------------------------------------------------------------------

local DIRECTIONS = { Left = "left", Right = "right", Up = "up", Down = "down" }
local RESIZE_STEPS = { Left = { -10, 0 }, Right = { 10, 0 }, Up = { 0, -10 }, Down = { 0, 10 } }

-- Every action bindHotkeys knows, by name.
local function hotkeyActions()
    local actions = {}
    for _, name in ipairs({ "closeWindow", "toggleFill", "toggleMaximize", "toggleTiling",
        "toggleWorkspaceTiling", "toggleFloat", "togglePin", "focusFloat", "toggleSplit", "balance",
        "rotate", "mirror", "cycleLayout", "toggleOverview", "toggleSwitcher", "gotoPreviousWorkspace", "togglePseudo",
        "toggleGroup", "groupNext", "groupPrev", "moveOutOfGroup", "consumeIntoColumn",
        "expelFromColumn", "centerColumn", "centerVisibleColumns", "expandColumn",
        "resetWindowHeight" }) do
        actions[name] = M[name]
    end
    -- Scrolling columns (`scrolling`); nothing elsewhere.
    for suffix, dir in pairs({ Left = "left", Right = "right" }) do
        actions["consumeOrExpel" .. suffix] = function() M.consumeOrExpel(dir) end
        actions["moveColumn" .. suffix] = function() M.moveColumn(dir) end
    end
    actions.cycleColumnWidth = function() M.cycleColumnWidth() end
    actions.cycleColumnWidthBack = function() M.cycleColumnWidth(true) end
    actions.focusColumnFirst = function() M.focusColumnEnd(false) end
    actions.focusColumnLast = function() M.focusColumnEnd(true) end
    actions.moveColumnToFirst = function() M.moveColumnToEnd(false) end
    actions.moveColumnToLast = function() M.moveColumnToEnd(true) end
    for i = 1, 9 do
        actions["focusColumn" .. i] = function() M.focusColumn(i) end
        actions["moveColumnToIndex" .. i] = function() M.moveColumnToIndex(i) end
    end
    for suffix, dir in pairs(DIRECTIONS) do
        actions["focus" .. suffix] = function() M.focus(dir) end
        actions["swap" .. suffix] = function() M.swap(dir) end
        actions["moveIntoGroup" .. suffix] = function() M.moveIntoGroup(dir) end
        actions["move" .. suffix] = function() M.move(dir) end
        actions["preselect" .. suffix] = function() M.preselect(dir) end
        local step = RESIZE_STEPS[suffix]
        actions["resize" .. suffix] = function() M.resize(step[1], step[2]) end
    end
    actions.moveGroupMemberLeft = function() M.moveGroupMember("left") end
    actions.moveGroupMemberRight = function() M.moveGroupMember("right") end
    actions.previousWorkspace = function() M.gotoWorkspaceRelative(-1) end
    actions.nextWorkspace = function() M.gotoWorkspaceRelative(1) end
    local workspaces = {}
    for i = 1, 10 do workspaces[#workspaces + 1] = i end
    for _, name in ipairs((S.cfg or S.defaults).namedWorkspaces or {}) do
        workspaces[#workspaces + 1] = name
    end
    for _, n in ipairs(workspaces) do
        -- Named workspaces toggle: again to go back to where you were.
        -- Never let a named workspace overwrite a numbered one's action.
        local key = "workspace" .. n
        if not actions[key] then
            actions[key] = type(n) == "number"
                and function() M.gotoWorkspace(n) end
                or function() M.toggleWorkspace(n) end
            actions["moveToWorkspace" .. n] = function() M.moveToWorkspace(n) end
            actions["moveToWorkspaceSilent" .. n] = function() M.moveToWorkspaceSilent(n) end
        end
    end
    for suffix, delta in pairs({ Prev = -1, Next = 1 }) do
        actions["focusDisplay" .. suffix] = function() M.focusDisplay(delta) end
        actions["moveToDisplay" .. suffix] = function() M.moveToDisplay(delta) end
        actions["moveWorkspaceToDisplay" .. suffix] = function() M.moveWorkspaceToDisplay(delta) end
    end
    return actions
end

-- hs.hotkey matches modifier aliases as case-insensitive substrings, ignoring
-- order and duplicates. Compare the same sets so aliases cannot hide a clash.
local function modifierSet(mods)
    local text = table.concat(mods, "-"):lower()
    local found = {}
    for _, aliases in ipairs({ { "cmd", "command", "⌘" }, { "ctrl", "control", "⌃" },
        { "alt", "option", "⌥" }, { "shift", "⇧" } }) do
        for _, alias in ipairs(aliases) do
            if text:find(alias, 1, true) then
                found[#found + 1] = aliases[1]
                break
            end
        end
    end
    return table.concat(found, "+")
end

-- A keymap like Hyprland's default, with the modifiers in `super` as SUPER.
-- Shift on top of SUPER moves windows; the third layer (silent moves,
-- preselect, workspace and display switching) is `ctrlSuper`, Ctrl+SUPER
-- unless given. Pass the result (or a copy with changes) to bindHotkeys.
function M.hotkeysFor(super, ctrlSuper)
    local superShift = { table.unpack(super) }
    superShift[#superShift + 1] = "shift"
    ctrlSuper = ctrlSuper or { "ctrl", table.unpack(super) }
    local layers = { super, superShift, ctrlSuper }
    local names = { "SUPER", "Shift+SUPER", "ctrlSuper" }
    for i = 1, #layers do
        for j = i + 1, #layers do
            if modifierSet(layers[i]) == modifierSet(layers[j]) then
                error("hyprspoon: hotkeysFor layers " .. names[i] .. " and " .. names[j]
                    .. " use the same modifiers; choose three distinct layers", 2)
            end
        end
    end
    local map = {
        closeWindow = { super, "w" },
        toggleFill = { super, "f" },
        toggleMaximize = { superShift, "f" },
        toggleTiling = { super, "b" },
        toggleWorkspaceTiling = { superShift, "b" },
        toggleFloat = { super, "t" },
        focusFloat = { super, "g" },
        toggleSplit = { super, "y" },
        balance = { super, "=" },
        rotate = { super, "r" },
        mirror = { superShift, "r" },
        cycleLayout = { superShift, "y" },
        toggleOverview = { super, "tab" },
        gotoPreviousWorkspace = { super, "`" },
        previousWorkspace = { ctrlSuper, "h" },
        nextWorkspace = { ctrlSuper, "l" },
    }
    for suffix, key in pairs({ Left = "h", Down = "j", Up = "k", Right = "l" }) do
        map["focus" .. suffix] = { super, key }
        map["move" .. suffix] = { superShift, key }
        map["resize" .. suffix] = { super, suffix:lower() }
        map["preselect" .. suffix] = { ctrlSuper, suffix:lower() }
    end
    -- Scrolling columns, niri's keys where they're free (rotate and mirror
    -- cycle a column's width there). Move-column goes on Shift over the
    -- third layer, as Ctrl+SUPER+H/L switch workspaces.
    local columnShift = { table.unpack(ctrlSuper) }
    for _, m in ipairs(super) do
        if not modifierSet(columnShift):find(modifierSet({ m }), 1, true) then
            columnShift[#columnShift + 1] = m
        end
    end
    if not modifierSet(columnShift):find("shift", 1, true) then columnShift[#columnShift + 1] = "shift" end
    map.consumeOrExpelLeft = { super, "[" }
    map.consumeOrExpelRight = { super, "]" }
    if modifierSet(columnShift) == modifierSet(superShift) then
        -- SUPER has Ctrl already: the third layer's brackets instead.
        map.moveColumnLeft = { ctrlSuper, "[" }
        map.moveColumnRight = { ctrlSuper, "]" }
    else
        map.moveColumnLeft = { columnShift, "h" }
        map.moveColumnRight = { columnShift, "l" }
    end
    map.centerColumn = { super, "c" }
    map.centerVisibleColumns = { ctrlSuper, "c" }
    map.expandColumn = { ctrlSuper, "f" }
    map.focusColumnFirst = { super, "home" }
    map.focusColumnLast = { super, "end" }
    map.moveColumnToFirst = { superShift, "home" }
    map.moveColumnToLast = { superShift, "end" }
    for i = 1, 10 do
        local key = tostring(i % 10)
        map["workspace" .. i] = { super, key }
        map["moveToWorkspace" .. i] = { superShift, key }
        map["moveToWorkspaceSilent" .. i] = { ctrlSuper, key }
    end
    for _, name in ipairs((S.cfg or S.defaults).namedWorkspaces or {}) do
        if type(name) == "string" and #name == 1 and not name:match("^%d$") then
            local key = name:lower()
            map["workspace" .. name] = { super, key }
            map["moveToWorkspace" .. name] = { superShift, key }
            map["moveToWorkspaceSilent" .. name] = { ctrlSuper, key }
        end
    end
    for suffix, key in pairs({ Prev = ",", Next = "." }) do
        map["focusDisplay" .. suffix] = { super, key }
        map["moveToDisplay" .. suffix] = { superShift, key }
        map["moveWorkspaceToDisplay" .. suffix] = { ctrlSuper, key }
    end
    return map
end

local function buildDefaultHotkeys()
    -- Option as SUPER. Option+letter types characters like å and ß, which these
    -- take over; ctrlAltCmdHotkeys leaves typing alone.
    M.defaultHotkeys = M.hotkeysFor({ "alt" })

    -- Ctrl+Option+Cmd as SUPER, with Ctrl+Option+Shift for the
    -- third layer since Ctrl is already part of SUPER.
    M.ctrlAltCmdHotkeys = M.hotkeysFor({ "ctrl", "alt", "cmd" }, { "ctrl", "alt", "shift" })
    -- Nearby keys avoid the contrast shortcuts and Shift+SUPER+. (sysdiagnose).
    -- Keep the same keys across all three layers.
    for suffix, key in pairs({ Prev = "[", Next = "]" }) do
        for _, action in ipairs({ "focusDisplay", "moveToDisplay", "moveWorkspaceToDisplay" }) do
            M.ctrlAltCmdHotkeys[action .. suffix][2] = key
        end
    end
    -- Consume-or-expel and move-column on the third layer: SUPER+, and . are
    -- the contrast shortcuts, and the brackets are the displays'.
    local third = M.ctrlAltCmdHotkeys.previousWorkspace[1]
    M.ctrlAltCmdHotkeys.consumeOrExpelLeft = { third, "," }
    M.ctrlAltCmdHotkeys.consumeOrExpelRight = { third, "." }
    M.ctrlAltCmdHotkeys.moveColumnLeft = { third, ";" }
    M.ctrlAltCmdHotkeys.moveColumnRight = { third, "'" }
end

buildDefaultHotkeys()

-- Binds `mapping` (action name -> { mods, key }, as from hotkeysFor),
-- replacing whatever an earlier call bound. Resizes repeat while held.
-- Call after start() so named workspaces from its options are known.
function M:bindHotkeys(mapping)
    for _, hotkey in ipairs(self.hotkeys or {}) do hotkey:delete() end
    self.hotkeys = {}
    local actions = hotkeyActions()
    for name, spec in pairs(mapping) do
        local fn = actions[name]
        if not fn then error("hyprspoon: no hotkey action named " .. tostring(name), 2) end
        local repeatFn = name:match("^resize") and fn or nil
        self.hotkeys[#self.hotkeys + 1] = hs.hotkey.bind(spec[1], spec[2], fn, nil, repeatFn)
    end
    return self
end

-- ---------------------------------------------------------------------------
-- Setup
-- ---------------------------------------------------------------------------

local shutdownHooked = false
local destroyTimers = {}
local pendingDestroy = {} -- window id -> active destroy-verification timer

-- What stop() does, in order. One step failing must not keep the ones after
-- it from running: they put windows back, let go of event taps and save.
local STOPS = {
    { "health checks", function() Health.stop() end },
    { "discovery", function() Discover.stop() end },
    { "the window tracker", function() if Tracker.stop then Tracker.stop() end end },
    { "checks on closing windows", function()
        for t in pairs(destroyTimers) do t:stop() end
        destroyTimers = {}
        for _, t in pairs(pendingDestroy) do t:stop() end
        pendingDestroy = {}
    end },
    { "the mouse tap", function() if S.running.mouseTap then S.running.mouseTap:stop() end end },
    { "mouse drags", function() Mouse.stop() end },
    { "drops", function() if Drop.stop then Drop.stop() end end },
    { "the pointer tap", function() if S.running.moveTap then S.running.moveTap:stop() end end },
    { "window events", function() if S.running.events then S.running.events.stop() end end },
    { "the gesture tap", function() if S.running.gestureTap then S.running.gestureTap:stop() end end },
    { "the scroll tap", function() if S.running.scrollTap then S.running.scrollTap:stop() end end },
    { "the window filter", function() if S.running.windowFilter then S.running.windowFilter:unsubscribeAll() end end },
    { "the PiP filter", function() if S.running.pipFilter then S.running.pipFilter:unsubscribeAll() end end },
    { "watchers", function()
        for _, name in ipairs({ "spaceWatcher", "screenWatcher", "sessionWatcher", "appearanceWatcher", "menuBarWatcher" }) do
            if S.running[name] then S.running[name]:stop() end
        end
        for _, t in ipairs(S.running.screenTimers or {}) do t:stop() end
        if S.running.ffmTimer then S.running.ffmTimer:stop() end
    end },
    { "window tracking", function() if Util.stop then Util.stop() end end },
    { "slides", function() Slide.stop() end },
    { "the switcher", function() Switcher.stop() end },
    { "group bars", function() Groupbar.stop() end },
    { "the layout", function() Layout.stop() end },
    { "workspaces", function() Spaces.stop() end },
    { "stand-ins", function() StandIn.stop() end },
    { "floating windows", function() Float.stop() end },
    { "resizing", function() Resize.stop() end },
    { "focus", function() Focus.stop() end },
    { "focus follows mouse", function() Ffm.stop() end },
    { "swipes", function() Swipe.stop() end },
    { "the menu bar", function() Bar.stop() end },
    { "the indicators", function() Hud.stop() end },
    { "the overview", function() Overview.stop() end },
    { "borders", function() Border.stop() end },
    { "hooks", function() Hooks.stop() end },
    { "the layouts' save", function() Tree.stop() end }, -- last: flushes a pending save after the layout has stopped
    { "timers", function() if Errors.stop then Errors.stop() end end },
}

-- Stops everything start() started (also run on reload and quit).
function M.stop()
    for _, step in ipairs(STOPS) do Errors.try("stopping " .. step[1], step[2]) end
    S.windowInfo = {}
    S.fullscreen = {}
    S.offSpace = {}
    S.applied = {}
    S.floatingFrames = {}
    S.slots = {}
    S.applyingLayout = false
    S.instantLayout = nil
    S.running = {}
end

-- spoon.hyprspoon:doctor([fix]) -> report table.
-- Inspects runtime invariants (windows parked on active workspaces or out of
-- sight, apps rescued from hs.window.filter, stuck state flags, pending AX
-- retries, disabled native features and errors so far); see
-- hyprspoon/health.lua. With `fix = true`, reconciles and re-tiles.
function M.doctor(fix)
    if fix == M then fix = false end -- allow both doctor(true) and :doctor(true)
    if fix then Health.repair(Health.report()) end
    local report = Health.report()
    print(string.format(
        "hyprspoon doctor: %s (running=%s, workspaces=%d, parked=%d, stranded=%d, misplaced=%d, retained=%d, adoptedApps=%d, kindRetry=%d, disabled=%d, errors=%d)",
        report.healthy and "OK" or "ISSUES",
        tostring(report.running), report.workspaceCount, report.parkedCount,
        #report.strandedParked, #report.misplaced, #report.retainedWindows, #report.adoptedApps,
        #report.kindRetry, #report.disabled, report.errors.total))
    return report
end

-- spoon.hyprspoon:rescue() -> number of parked windows brought back.
-- For windows stuck in a corner after a crash: restores reachable parked
-- windows, forgets the workspaces and turns tiling off. Works whether or
-- not start() was called, so from `hs -c` too (see the README); when it
-- was, hyprspoon starts again with the same options. Returns how many
-- windows came back. Unreachable or uncertain IDs stay saved for another
-- call from their Space. Only saved IDs from this boot are used; a frame
-- off every connected display is centred on the primary one. If stopped,
-- hyprspoon stays stopped.
function M.rescue()
    local running = S.running.windowFilter ~= nil
    S.tilingEnabled = false
    hs.settings.set(S.SETTINGS_KEY, false)
    -- Tiles go back to their frames from before tiling; parked ones get
    -- theirs when they're brought back below.
    Layout.restoreFloatingFrames()
    M.stop()
    local back, missing = Spaces.rescue()
    -- Clear kept trees and group sets so rescued group members are not
    -- treated as group-hidden and re-parked when hyprspoon restarts.
    S.trees, S.setsAway, S.keyIndex, S.maximized, S.filled = {}, {}, {}, {}, {}
    Tree.saveTrees()
    print(string.format("hyprspoon: brought back %d parked window(s), tiling off", back))
    if missing > 0 then
        print(string.format("hyprspoon: %d more on another Space; go there and run rescue() again", missing))
    end
    if running then M:start(S.cfg) end
    return back
end

function M:start(opts)
    M.stop()
    if Discover.start then Discover.start() end
    for k in pairs(Util.windowRules) do Util.windowRules[k] = nil end
    Util.forgetManagedWindows()
    S.cfg = Util.deepMerge(S.defaults, opts or {})
    Profiles.captureBaseline()
    Profiles.refresh()
    buildDefaultHotkeys()

    hs.window.animationDuration = 0

    -- A hung app would otherwise block every accessibility call (and so the
    -- whole layout) for the system default of several seconds.
    hs.window.timeout(S.cfg.axTimeout)

    -- Debounced tree saves must not be lost when Hammerspoon reloads or quits,
    -- and quitting must not leave windows parked out of sight.
    if not shutdownHooked then
        shutdownHooked = true
        local previous = hs.shutdownCallback
        hs.shutdownCallback = function()
            -- Each on its own: whatever else fails, no window may be left
            -- parked where it can't be reached.
            if S.running.windowFilter then
                Errors.try("bringing windows back", Spaces.unparkAll)
                Errors.try("bringing columns back", Scroll.bringBack)
                Errors.try("saving window titles", Spaces.rememberTitles)
                M.stop()
            end
            if previous then previous() end
        end
    end

    S.running.ffmTimer = hs.timer.delayed.new(Util.FFM_HOVER_DELAY, Ffm.ffmFocusPending)

    -- Presses and releases only: drag events would run Lua, holding up the
    -- session's input, for every left-drag anywhere (selecting text, the
    -- system's own resizes). Our own drags get them from Mouse.
    S.running.mouseTap = hs.eventtap.new({
        Mouse.mouseTypes.leftMouseDown,
        Mouse.mouseTypes.leftMouseUp,
        Mouse.mouseTypes.rightMouseDown,
        Mouse.mouseTypes.rightMouseUp,
    }, Errors.guard("a mouse click", Mouse.onMouseEvent)):start()

    Ffm.start()
    S.running.sessionWatcher = hs.caffeinate.watcher.new(Errors.guard("waking or unlocking", Ffm.onSessionEvent)):start()

    if S.cfg.swipe or Scroll.swipeFingers() or (Overview.swipeFingers and Overview.swipeFingers()) then
        S.running.gestureTap = hs.eventtap.new({ hs.eventtap.event.types.gesture },
            Errors.guard("a swipe", Swipe.onGesture)):start()
    end
    if Scroll.wheelMods() then
        S.running.scrollTap = hs.eventtap.new({ hs.eventtap.event.types.scrollWheel },
            Errors.guard("a scroll", Scroll.onScrollWheel)):start()
    end

    local filter = nil
    if S.cfg.experimental and S.cfg.experimental.nativeObserver then
        filter = Observer.new(S.cfg.ignoreApps)
        if filter then
            S.running.nativeObserver = true
        elseif Util.disableFeature then
            Util.disableFeature("nativeObserver",
                Util.nativeError and Util.nativeError("observer") or "unavailable",
                "falling back to hs.window.filter")
        end
    end
    if not filter then
        filter = hs.window.filter.new()
        filter:setDefaultFilter({ allowRoles = Util.MANAGED_ROLES, visible = true })
        filter:setOverrideFilter({ rejectTitles = Util.PIP_TITLES })
        for _, app in ipairs(S.cfg.ignoreApps or {}) do
            filter:rejectApp(app)
        end
        filter:setCurrentSpace(true)
    end
    S.running.windowFilter = filter

    -- A separate read-only filter tracks PiP bounds for hover occlusion.
    -- These windows never enter the tiling/floating/focus management filter.
    local pipFilter = hs.window.filter.new(false)
    pipFilter:setDefaultFilter({ allowTitles = Util.PIP_TITLES, visible = true, allowRoles = "*" })
    pipFilter:setCurrentSpace(true)
    pipFilter:subscribe({
        hs.window.filter.windowAllowed,
        hs.window.filter.windowRejected,
        hs.window.filter.windowMoved,
    }, function()
        if Focus.invalidatePipCache then Focus.invalidatePipCache() end
        Focus.invalidateWindowCache()
    end)
    S.running.pipFilter = pipFilter

    -- Track the last focused leaf so a newly-created window splits next to it.
    local function onWindowFocused(win)
        if win and Util.windowKind(win) == "ignored" then return end
        if win then
            local id = win:id()
            Discover.handoff(win)
            Discover.markDirty(win)
            local requested = id == S.requestedFocus
            if requested then
                S.requestedFocus = nil
            elseif Focus.isEcho(id) then
                Focus.invalidateWindowCache()
                return
            end
            -- macOS's pick as the focused window closes goes to its sibling.
            local gone = not requested and Focus.goneBefore(win)
            if gone and Layout.handFocusBack(gone, win) then
                Focus.invalidateWindowCache()
                return
            end
            if Spaces.isHidden(id) then
                Spaces.focusedParked(win)
                return
            end
            local intent = S.intent
            if intent and id == intent.id then
                S.intent = nil
            elseif intent and hs.timer.secondsSinceEpoch() - intent.time < Focus.REASSERT_WINDOW then
                -- macOS moved focus right after our request: put it back.
                S.intent = nil
                local wanted = Util.winByID[intent.id]
                if wanted and wanted:id() == intent.id then
                    Util.focusWindow(wanted, true)
                    Focus.invalidateWindowCache()
                    return
                end
            end
            -- Reconcile floating stand-ins whenever focus changes (both when a
            -- tile covers a floater and when a floater rises back on top).
            Float.raiseFloating()
            Spaces.windowFocused(id)
            Focus.noteFocus(win)
        end
        Focus.invalidateWindowCache()
    end
    onWindowFocused = Errors.guard("a focus change", onWindowFocused)
    filter:subscribe(hs.window.filter.windowFocused, onWindowFocused)

    filter:subscribe(hs.window.filter.windowUnfocused, function(win)
        Border.unfocused(win)
    end)
    local function onTitleChanged(win, appName)
        if S.cfg.group and S.cfg.group.bar then Groupbar.titleChanged(win, appName) end
        if S.overviewOpen and Overview.refresh then Overview.refresh() end
        if win and Util.hasTitleRules and Util.hasTitleRules() then
            local rule = Util.reevaluateTitleRules and Util.reevaluateTitleRules(win)
            if rule then
                local changed = false
                if Float.applyRule and Float.applyRule(win, rule) then changed = true end
                if Spaces.applyRule and Spaces.applyRule(win, rule) then changed = true end
                if rule.noborder ~= nil or rule.opacity ~= nil then Border.sync() end
                if changed then
                    Focus.invalidateWindowCache()
                    Layout.scheduleRetile(false)
                end
            end
        end
    end
    onTitleChanged = Errors.guard("a title change", onTitleChanged)
    if hs.window.filter.windowTitleChanged
       and ((S.cfg.group and S.cfg.group.bar) or (Util.hasTitleRules and Util.hasTitleRules())) then
        filter:subscribe(hs.window.filter.windowTitleChanged, onTitleChanged)
    end

    -- A window moved or resized (each step of our own animations too).
    local function onWindowMoved(win)
        local id = win and win:id()
        local now = hs.timer.secondsSinceEpoch()
        -- A parked window that its app moved back into view.
        if id and Spaces.isHidden(id) then
            if now > S.settleUntil then Spaces.place(win, true) end
            return
        end
        if id and Scroll.isAway(id) then
            if now > S.settleUntil and Scroll.repark then Scroll.repark(win) end
            return
        end
        -- Our own layout moves echo back here; only other moves (e.g. to
        -- another display) can change which screen a window is on.
        local settled = now > S.settleUntil
        if id and settled then
            Discover.cancelLayoutCheck(id)
            S.windowInfo[id] = nil
            S.applied[id] = nil
        end
        if settled or S.ffmSnapshot then Focus.invalidateWindowCache() end
        if id and S.autoFloat[id] and StandIn.follow then
            local f = win:frame()
            if f then StandIn.follow(id, f) end
        end
        if settled then Float.raiseFloating() end
        Resize.onWindowMoved(win)
    end

    onWindowMoved = Errors.guard("a window moving", onWindowMoved)

    -- As WindowServer reports them with hyprspoon.native.events, else from the
    -- filter, which holds each move back half a second. Only our windows.
    local events = Util.native("events")
    if events then
        events.start(function(id, visibilityChanged)
            local win = Util.winByID[id]
            if not (win and win:id() == id) then
                win = nil
                for _, w in ipairs(Util.managedWindows()) do
                    if w:id() == id then win = w break end
                end
            end
            if win then
                if visibilityChanged then
                    -- Native merges need no AX destroy or frame change.
                    Discover.markDirty(win)
                else
                    onWindowMoved(win)
                end
            end
        end)
        -- New windows are placed the moment WindowServer has them.
        if events.created then events.created(Errors.guard("a window being created", Layout.windowCreated)) end
        S.running.events = events
    else
        if Util.disableFeature then
            Util.disableFeature("nativeEvents",
                Util.nativeError and Util.nativeError("events") or "unavailable",
                "using window filter fallback")
        end
        filter:subscribe(hs.window.filter.windowMoved, onWindowMoved)
    end
    -- Probe the frames module up front so a missing module or SkyLight symbol
    -- is reported once at startup and listed in query().disabled.
    Util.native("frames")

    -- Forget per-window state once a window is gone.
    local function forgetWindow(id)
        if pendingDestroy[id] then
            pendingDestroy[id]:stop()
            pendingDestroy[id] = nil
        end
        if Util.unretainWindow then Util.unretainWindow(id) end
        -- First: emptying a scratchpad below lays its display out at once,
        -- and must not find this window in the lists still.
        if Discover.forget then Discover.forget(id) end
        Util.forgetManagedWindows()
        Discover.cancelLayoutCheck(id)
        S.fullscreen[id], S.offSpace[id], S.slots[id] = nil, nil, nil
        S.pseudoAway[id] = nil
        Tree.forget(id)
        -- A set's tile stays maximized for the member shown next.
        local set = Tree.setOf(id)
        local handedOn = set and set.windowID == id and #set.members > 1
        for key, maxID in pairs(S.maximized) do
            if maxID == id and not handedOn then S.maximized[key], S.filled[key] = nil, nil end
        end
        Spaces.forget(id)
        Float.forgetFloat(id)
        StandIn.forget(id)
        Fit.forget(id)
        if Layout.forget then Layout.forget(id) end
        if Scroll.forget then Scroll.forget(id) end
        if Slide.forgetWindow then Slide.forgetWindow(id) end
        if Actions.forget then Actions.forget(id) end
        Util.windowKinds[id] = nil
        Util.windowRules[id] = nil
        if Util.titleRuleApplied then Util.titleRuleApplied[id] = nil end
        S.floatingFrames[id] = nil
        Util.winByID[id] = nil
        Util.pidByID[id] = nil
        S.windowInfo[id] = nil
        S.applied[id] = nil
        -- Kept briefly: the retile that notices the close still needs it
        -- to tell whether this was the focused window.
        local timer
        timer = hs.timer.doAfter(1, function()
            destroyTimers[timer] = nil
            for i = #Util.focusHistory, 1, -1 do
                if Util.focusHistory[i] == id then table.remove(Util.focusHistory, i) end
            end
            Util.focusTimes[id] = nil
        end)
        if timer then destroyTimers[timer] = true end
    end

    local function completeDestroy(id, win)
        local set = id and Tree.setOf(id)
        local handedOn = set and set.windowID == id and #set.members > 1 and not S.fullscreen[id]
        if id then forgetWindow(id) end
        Util.forgetManagedWindows()
        S.lastGoneTime = hs.timer.secondsSinceEpoch()
        if id and not handedOn then Border.forget(id) end
        Groupbar.update()
        if win then Discover.markDirty(win, true) end
        Focus.invalidateWindowCache()
        local inFilter = Util.inGetWindows and Util.inGetWindows()
        Layout.scheduleRetile(false, not inFilter)
        if not inFilter and win then Layout.windowGone(win) end
        Layout.scheduleRecheck()
        if S.overviewOpen and Overview.refresh then Overview.refresh() end
    end

    -- Distinguishes a live window falsely dropped by hs.window.filter from a
    -- genuinely closing window whose CGWindow is still unmapping or pooled in
    -- kCGWindowListOptionAll.
    local function isWindowTrulyAlive(id, win, inFilter)
        if not (id and Util.isWindowAlive and Util.isWindowAlive(id)) then
            return false
        end
        -- Synchronous windowDestroyed inside wf:getWindows() is never a real
        -- AX element destruction; avoid AX IPC and defer until after getWindows.
        if inFilter then return true end
        if win and win.subrole then
            local ok, alive = pcall(function()
                local sr = win:subrole()
                if not sr or sr == "" then return false end
                if win.isVisible and not win:isVisible() then
                    local app = win.application and win:application()
                    if not (app and app.isHidden and app:isHidden()) then
                        return false
                    end
                end
                return true
            end)
            return ok and alive == true
        end
        return true
    end

    -- Fast bounded retries for windows that still report both WindowServer and
    -- AX liveness on windowDestroyed (bogus filter drops or rare teardown races).
    local DESTROY_RETRY_DELAYS = { 0.05, 0.15, 0.4, 1.0 }
    local function scheduleDestroyCheck(id, win, step)
        if pendingDestroy[id] then return end
        local delay = DESTROY_RETRY_DELAYS[step]
        if not delay then return end
        local timer
        timer = hs.timer.doAfter(delay, function()
            if pendingDestroy[id] == timer then pendingDestroy[id] = nil end
            if not isWindowTrulyAlive(id, win, false) then
                completeDestroy(id, win)
            else
                if step == 1 and win and Tracker.adopt then Tracker.adopt(win) end
                if step < #DESTROY_RETRY_DELAYS then
                    scheduleDestroyCheck(id, win, step + 1)
                end
            end
        end)
        if timer then pendingDestroy[id] = timer end
    end

    local function onWindowDestroyed(win, appName, event)
        local id = win and win:id()
        Util.dlog("event %s %s id=%s", tostring(event), tostring(appName), tostring(id))
        local inFilter = Util.inGetWindows and Util.inGetWindows()
        -- nativeObserver only emits destroyed on explicit AXUIElementDestroyed or
        -- confirmed AXWindows removal — never from hs.window.filter's bogus
        -- NSRunningApplication drops — so complete destruction immediately.
        if id and not S.running.nativeObserver and isWindowTrulyAlive(id, win, inFilter) then
            -- hs.window.filter can falsely destroy a running app when
            -- NSRunningApplication transiently fails for its pid. Confirm
            -- liveness before dropping workspace/parking state, clear any
            -- spurious offSpace from Window:destroyed(), and keep it retained
            -- (adopting into Tracker immediately if inFilter, or after 50ms).
            Util.dlog("windowDestroyed id=%s still live in WindowServer/AX; deferring", tostring(id))
            S.offSpace[id] = nil
            if inFilter and Tracker.adopt then Tracker.adopt(win)
            elseif Util.retainWindow then Util.retainWindow(win) end
            Discover.markDirty(win)
            scheduleDestroyCheck(id, win, 1)
            return
        end
        completeDestroy(id, win)
    end
    onWindowDestroyed = Errors.guard("a window closing", onWindowDestroyed)
    filter:subscribe(hs.window.filter.windowDestroyed, onWindowDestroyed)

    -- Retile when the set of manageable windows changes.
    local function onWindowArrived(win, appName, event, fromTracker)
        local id = win and win:id()
        Util.dlog("event %s %s id=%s", tostring(event), tostring(appName), tostring(id))
        if id then
            if pendingDestroy[id] then
                pendingDestroy[id]:stop()
                pendingDestroy[id] = nil
            end
            if not fromTracker then
                if Tracker.seenInFilter then Tracker.seenInFilter(win) end
                if Util.unretainWindow then Util.unretainWindow(id) end
            end
        end
        Util.forgetManagedWindows()
        if id then
            Discover.cancelLayoutCheck(id)
            S.windowInfo[id] = nil
            if event == hs.window.filter.windowInCurrentSpace then S.offSpace[id] = nil end
            if event == hs.window.filter.windowUnfullscreened then S.fullscreen[id] = nil end
            -- Back from full screen with focus, so no focus event comes to
            -- light its ring again (it arrives on the desktop's Space first).
            if (event == hs.window.filter.windowInCurrentSpace
                or event == hs.window.filter.windowUnfullscreened)
               and Util.focusHistory[1] == id and not win:isFullScreen() then
                Border.focused(win)
            end
            if event == hs.window.filter.windowVisible then Discover.handoff(win) end
            -- Windows of a hidden app come back where they were: parked if
            -- their workspace has been left since.
            Spaces.place(win)
            -- When initial startup/reload scan discovers windows via windowAllowed,
            -- bring borders up immediately (10ms debounce) instead of waiting for
            -- the 60ms retile coalesce delay.
            if event == hs.window.filter.windowAllowed then
                Border.sync()
                if Util.focusHistory[1] == id and not win:isFullScreen() then
                    Border.focused(win)
                end
            end
        end
        Groupbar.update()
        Discover.markDirty(win)
        Focus.invalidateWindowCache()
        -- Placed straight away so it doesn't sit where the app opened it;
        -- the follow-up events for the same window coalesce behind this.
        -- Only for windows that were just created: on a Space switch the new
        -- Space's windows arrive (windowAllowed, windowInCurrentSpace) before
        -- the filter's list has dropped the old Space's, and a pass then
        -- would lay the old windows out in the new Space's tree.
        local created = event == hs.window.filter.windowCreated
            or (id ~= nil
                and (event == hs.window.filter.windowAllowed or event == hs.window.filter.windowVisible)
                and Layout.wasRecentlyCreated and Layout.wasRecentlyCreated(id))
        local inFilter = Util.inGetWindows and Util.inGetWindows()
        -- A hybrid-hidden app completing its async app:unhide() during a
        -- workspace switch: snap-tile immediately beneath the slide overlay
        -- without waiting for BSP_RETILE_DELAY or starting a second Slide.retile.
        if not inFilter and win
           and (event == hs.window.filter.windowVisible or event == hs.window.filter.windowAllowed)
           and Spaces.consumeUnhiding then
            local prev = S.instantLayout
            S.instantLayout = true
            local _, consumed = Errors.try("an app coming back", function()
                if not Spaces.consumeUnhiding(win) then return false end
                Layout.tileNow(true)
                return true
            end)
            if consumed then
                S.instantLayout = prev
                Layout.scheduleRecheck()
                if S.overviewOpen and Overview.refresh then Overview.refresh() end
                return
            end
            S.instantLayout = prev
        end
        if created and id and not S.applied[id] and Layout.markNewWindow then
            Layout.markNewWindow(id)
        end
        local isNew = not inFilter and win and created
        local immediateNew = isNew and not Layout.mayBeTab(win)
        if immediateNew and Layout.coverNew then Layout.coverNew(win) end
        Layout.scheduleRetile(false, immediateNew)
        if immediateNew and Layout.windowArrivedNow then Layout.windowArrivedNow(win) end
        if isNew and not immediateNew and Layout.watchMaybeTab then Layout.watchMaybeTab(win) end
        -- macOS often focuses a newly created window before delivering
        -- windowFocused: light its ring now, in the retile's pictures too
        -- (restyleRings; a new window's are unseen until it pops in). After the
        -- retile, as asking the app for its focus would hold the placing up.
        if created and id and not Spaces.isHidden(id) and S.ffmFocusedID ~= id then
            local fw = Util.focusedWindow and Util.focusedWindow()
            if fw and fw:id() == id then
                Border.focusing(win)
            end
        end
        Layout.scheduleRecheck()
        if S.overviewOpen and Overview.refresh then Overview.refresh() end
    end
    onWindowArrived = Errors.guard("a window arriving", onWindowArrived)
    filter:subscribe({
        hs.window.filter.windowAllowed,
        hs.window.filter.windowCreated,
        hs.window.filter.windowVisible,
        hs.window.filter.windowUnminimized,
        hs.window.filter.windowUnfullscreened,
        hs.window.filter.windowInCurrentSpace,
    }, onWindowArrived)

    -- Windows going away: the remaining tiles can grow straight away.
    local function onWindowLeft(win, appName, event)
        local id = win and win:id()
        Util.dlog("event %s %s id=%s", tostring(event), tostring(appName), tostring(id))
        local inFilter = Util.inGetWindows and Util.inGetWindows()
        if id and event ~= hs.window.filter.windowNotInCurrentSpace and Util.unretainWindow then
            Util.unretainWindow(id)
        end
        Util.forgetManagedWindows()
        S.lastGoneTime = hs.timer.secondsSinceEpoch()
        if id then
            Discover.cancelLayoutCheck(id)
            S.windowInfo[id] = nil
            if event == hs.window.filter.windowFullscreened then S.fullscreen[id] = true end
            if event == hs.window.filter.windowNotInCurrentSpace then
                -- Synchronous windowNotInCurrentSpace inside getWindows() comes
                -- from a spurious App:destroyed() on transient PID failure;
                -- don't mark a live non-fullscreen window as off-Space.
                if S.fullscreen[id] or win:isFullScreen() then
                    S.offSpace[id] = true
                    S.fullscreen[id] = true
                    Layout.holdForSpaceMove()
                elseif not inFilter then
                    S.offSpace[id] = true
                end
            end
            if S.fullscreen[id] then Layout.setAside(id) end
            -- Back from the Dock or full screen, a window joins the workspace
            -- showing then.
            if event == hs.window.filter.windowMinimized
               or event == hs.window.filter.windowFullscreened then
                Spaces.forget(id)
                if Scroll.forget then Scroll.forget(id) end
            end
            -- Not a tab swap: the new tab's focus moves the ring without a fade.
            -- Nor the shown window of a set closing: the next one takes its
            -- tile and the ring (Layout.showMember).
            local set = Tree.setOf(id)
            local handedOn = set and set.windowID == id and #set.members > 1 and not S.fullscreen[id]
            if event ~= hs.window.filter.windowNotInCurrentSpace and not handedOn then Border.forget(id) end
        end
        Groupbar.update()
        Discover.markDirty(win)
        Focus.invalidateWindowCache()
        if event == hs.window.filter.windowNotInCurrentSpace then
            -- Also how a tab swap looks, with the new tab arriving a moment
            -- later: wait for it instead of treating this as a close.
            if id and Discover.isNativeTab(win) then
                S.offSpace[id] = nil
                Layout.scheduleRetile(false, not inFilter)
            else
                Layout.scheduleRetile(false, false, Layout.BSP_TAB_SETTLE)
            end
        else
            Layout.scheduleRetile(false, not inFilter)
        end
        Layout.scheduleRecheck()
        if S.overviewOpen and Overview.refresh then Overview.refresh() end
    end
    onWindowLeft = Errors.guard("a window leaving", onWindowLeft)
    filter:subscribe({
        hs.window.filter.windowRejected,
        hs.window.filter.windowHidden,
        hs.window.filter.windowMinimized,
        hs.window.filter.windowFullscreened,
        hs.window.filter.windowNotInCurrentSpace,
    }, onWindowLeft)

    if Tracker.start then
        Tracker.start({
            focused = onWindowFocused,
            created = function(w, app) onWindowArrived(w, app, hs.window.filter.windowCreated, true) end,
            visible = function(w, app) onWindowArrived(w, app, hs.window.filter.windowVisible, true) end,
            unminimized = function(w, app) onWindowArrived(w, app, hs.window.filter.windowUnminimized, true) end,
            destroyed = function(w, app) onWindowDestroyed(w, app, hs.window.filter.windowDestroyed) end,
            hidden = function(w, app) onWindowLeft(w, app, hs.window.filter.windowHidden) end,
            minimized = function(w, app) onWindowLeft(w, app, hs.window.filter.windowMinimized) end,
            titleChanged = onTitleChanged,
        })
    end

    -- Any other change to the allowed set (the handlers above clear the list
    -- themselves, since this pseudo-event arrives after them).
    filter:subscribe(hs.window.filter.windowsChanged, Util.forgetManagedWindows)

    -- Workspaces don't use Spaces, but full-screen windows still get their
    -- own: the window list changes going in and out of one.
    S.running.spaceWatcher = hs.spaces.watcher.new(Errors.guard("a Space change", function()
        Util.forgetManagedWindows()
        Focus.invalidateWindowCache()
        Layout.spaceChanged()
    end)):start()

    -- macOS moves windows off a removed display (and back onto a returning
    -- one) a while after announcing the change, so look again once it has.
    S.running.screenWatcher = hs.screen.watcher.new(Errors.guard("a display change", function()
        Overview.stop()
        Profiles.refresh()
        Hooks.fire("display")
        Spaces.screensChanged()
        Layout.scheduleRetile(true)
        for _, t in ipairs(S.running.screenTimers or {}) do t:stop() end
        S.running.screenTimers = {}
        for i, delay in ipairs({ 0.5, 1.5, 3 }) do
            S.running.screenTimers[i] = hs.timer.doAfter(delay, function()
                Spaces.screensChanged()
                Layout.scheduleRetile(true)
            end)
        end
    end)):start()

    Slide.start()
    Spaces.start()
    Bar.start()
    Hud.start()
    Border.start()
    StandIn.start()
    Groupbar.start()
    Util.watchWindows()
    -- No focus event is coming for the window already focused.
    local focused = Util.focusedWindow()
    if focused and filter:isWindowAllowed(focused) and Util.windowKind(focused) ~= "ignored" then
        Focus.noteFocus(focused)
    end
    Layout.scheduleRetile(true)
    Hooks.start()
    Health.start()
    return M
end

return M
