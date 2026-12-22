-- Run with: lua tests/spaces_test.lua
-- Unit tests for hyprspoon/spaces.lua: which workspaces go on which display
-- (S.cfg.displays) as displays come and go, with a stubbed `hs`.
package.path = "./?.lua;" .. package.path

local function screen(uuid, name, x)
    local f = { x = x, y = 0, w = 1000, h = 800 }
    return {
        getUUID = function() return uuid end,
        name = function() return name end,
        id = function() return uuid end,
        fullFrame = function() return f end,
        frame = function() return f end,
    }
end

local LAPTOP = screen("LAPTOP", "Built-in Retina Display", 0)
local DELL = screen("DELL", "DELL U2723QE", 1000)
local TV = screen("TV", "LG TV", -1000)
local screens = { LAPTOP }
local pointer = LAPTOP

local settings = {}
hs = {
    settings = {
        get = function(key) return settings[key] end,
        set = function(key, value) settings[key] = value end,
    },
    timer = {
        doAfter = function() return { stop = function() end } end,
        secondsSinceEpoch = function() return 1000 end,
    },
    screen = {
        allScreens = function() return screens end,
        primaryScreen = function() return screens[1] end,
    },
    mouse = {
        getCurrentScreen = function() return pointer end,
        absolutePosition = function() end,
    },
    window = { list = function() return {} end },
    focus = function() end,
    reload = function() end,
}

local noop = function() end
local Util = {
    focusHistory = {}, winByID = {},
    native = noop,
    managedWindows = function() return {} end,
    rulesFor = function() return {} end,
}
package.loaded["hyprspoon.util"] = Util
-- Window id -> the members of its set, for the windows that have one.
local sets = {}
package.loaded["hyprspoon.tree"] = { bootTime = 0, rectFor = noop, setOf = noop,
    membersOf = function(id) return sets[id] or { id } end }
package.loaded["hyprspoon.focus"] = { invalidateWindowCache = noop, focus = noop, currentWindow = noop }
package.loaded["hyprspoon.discover"] = { cancelLayoutCheck = noop, windowInfoFor = function() return {} end }
package.loaded["hyprspoon.layout"] = { tileNow = noop, scheduleRetile = noop, BSP_SETTLE = 0 }
package.loaded["hyprspoon.bar"] = { update = noop }
package.loaded["hyprspoon.hud"] = { update = noop, switched = noop }
package.loaded["hyprspoon.border"] = { forget = noop, sync = noop, syncNow = noop }
package.loaded["hyprspoon.restore"] = { savedActive = function() return {} end, match = noop }
package.loaded["hyprspoon.slide"] = { reset = noop, forget = noop, switch = noop }

local S = require("hyprspoon.state")
S.cfg = {
    namedWorkspaces = {},
    displays = {
        ["Built-in Retina Display"] = { 1, 2, 3 },
        DELL = { 4, 5, 6 }, -- by UUID
    },
}
S.trees, S.maximized, S.untiled, S.windowInfo, S.applied = {}, {}, {}, {}, {}
S.layouts = {}
S.autoFloat = {}
S.settleUntil = 0

local Spaces = require("hyprspoon.spaces")

local function showing(uuid)
    return tonumber(Spaces.keyForUUID(uuid):match("^ws(%-?%d+)$"))
end

local moved = {}
local function win(id)
    return {
        id = function() return id end,
        application = function() return nil end,
        screen = function() return LAPTOP end,
        moveToScreen = function(_, screen) moved[id] = screen:getUUID() end,
        frame = function() return { x = 100, y = 100, w = 300, h = 200 } end,
    }
end

-- One display: everything is on it, the Dell's workspaces too.
Spaces.start()
assert(showing("LAPTOP") == 1, "a display shows its first workspace")
Spaces.gotoWorkspace(5)
assert(showing("LAPTOP") == 5, "a missing display's workspace shows on the primary")

-- The Dell arrives: 5, showing on the laptop, goes over to it.
screens = { LAPTOP, DELL }
Spaces.screensChanged()
assert(showing("DELL") == 5, "a workspace showing goes to the display it's given to")
assert(showing("LAPTOP") == 1, "the laptop shows one of its own")

-- Going to the Dell's workspaces from the laptop shows them on the Dell.
Spaces.gotoWorkspace(6)
assert(showing("DELL") == 6 and showing("LAPTOP") == 1)
-- Workspaces no display is given go to the primary, from anywhere.
pointer = DELL
Spaces.gotoWorkspace(8)
assert(showing("LAPTOP") == 8 and showing("DELL") == 6)
pointer = LAPTOP

-- A display not in the config gets one workspace of its own, by name.
screens = { LAPTOP, DELL, TV }
Spaces.screensChanged()
local tv = showing("TV")
assert(tv < 0, "an unlisted display's workspace isn't numbered")
assert(Spaces.label(tv) == "LG TV", "it's shown by the display's name")
assert(showing("LAPTOP") == 8 and showing("DELL") == 6, "the others keep theirs")
pointer = TV
Spaces.gotoWorkspace(2)
assert(showing("LAPTOP") == 2 and showing("TV") == tv, "numbered workspaces don't go to it")
pointer = LAPTOP

-- Focusing left from the laptop's empty workspace lands on the TV's, empty
-- too, and a window opening on the laptop goes there.
assert(Spaces.focusDisplayToward("left"), "an empty display can take focus")
assert(Spaces.focusedWorkspace(nil) == tv, "the empty display's workspace has focus")
local displays = Spaces.displays()
assert(#displays == 3 and displays[1].uuid == "LAPTOP" and displays[1].n == 2
    and displays[2].uuid == "TV" and displays[2].n == tv and displays[3].uuid == "DELL",
    "the primary first, then left to right")
assert(not Spaces.focusDisplayToward("up"), "no display that way")
Spaces.claim(win(42), "LAPTOP")
assert(moved[42] == "TV" and Spaces.hasWindows(tv), "a new window opens on the focused empty display")
Spaces.windowFocused(42)
assert(Spaces.focusedWorkspace(win(42)) == tv, "then the focused window's")
assert(Spaces.focusedWorkspace(nil) == 2, "with none, the pointer's display's")
Spaces.claim(win(44), "LAPTOP")
assert(moved[44] == nil and Spaces.hasWindows(2), "until a window takes focus")

-- Its windows join the primary display's workspace when it goes.
S.layouts["ws" .. tv] = "scrolling"
screens = { LAPTOP, DELL }
Spaces.screensChanged()
assert(S.layouts["ws" .. tv] == nil, "a forgotten workspace's layout goes with it")
assert(Spaces.hasWindows(2) and not Spaces.hasWindows(tv), "the projector's windows join the primary's")
for _, ws in ipairs(Spaces.workspaces()) do assert(ws.n > 0, "its workspace is forgotten") end

-- The Dell goes: its workspaces show on the laptop again.
Spaces.claim(win(43), "DELL")
screens = { LAPTOP }
Spaces.screensChanged()
Spaces.gotoWorkspace(6)
assert(showing("LAPTOP") == 6)

-- Unlisted displays and their workspaces come after the numbered ones.
assert(Spaces.before(3, -1) and not Spaces.before(-1, 3) and Spaces.before(-1, -2))

-- A pinned window is never parked: it joins whatever its display shows.
local parkedAt = {}
local free, stuck = win(50), win(51)
Util.managedWindows = function() return { free, stuck } end
Util.setFrame = function(w, f) parkedAt[w:id()] = f end
Util.pointInFrame = function() return true end
Spaces.claim(free, "LAPTOP")
Spaces.claim(stuck, "LAPTOP")
Spaces.setPinned(stuck, true)
Spaces.gotoWorkspace(1)
assert(parkedAt[50] and Spaces.isHidden(50), "an unpinned window parks")
assert(not parkedAt[51] and not Spaces.isHidden(51), "a pinned one stays")
Spaces.gotoWorkspace(6)
assert(not Spaces.isHidden(50) and not Spaces.isHidden(51), "both are on the workspace showing")
assert(not parkedAt[51], "the pinned one was never moved")
Spaces.gotoWorkspace(1)
Spaces.setPinned(stuck, false)
Spaces.gotoWorkspace(6)
assert(parkedAt[51] and Spaces.isHidden(51), "unpinned, it stays behind")

-- A rule can pin a window.
Util.rulesFor = function(w) return w:id() == 52 and { pin = true } or {} end
Spaces.claim(win(52), "LAPTOP")
assert(Spaces.isPinned(52) and not Spaces.isPinned(50))

-- Minimize and full screen forget membership, but a pin rejoins the
-- workspace its display shows on return, with tiling on or off.
screens = { LAPTOP, DELL }
Spaces.screensChanged()
assert(showing("DELL") == 6, "the original rule's workspace shows on another display")
local returning = win(53)
local function workspaceOf(id)
    for _, ws in ipairs(Spaces.overview()) do
        for _, w in ipairs(ws.windows) do
            if w.id == id then return ws.n end
        end
    end
end
Util.managedWindows = function() return { returning } end
for _, tiling in ipairs({ true, false }) do
    S.tilingEnabled = tiling
    for _, event in ipairs({ "minimize", "full screen" }) do
        Spaces.gotoWorkspace(1)
        Util.rulesFor = function() return {} end
        Spaces.claim(returning, "LAPTOP")
        Spaces.setPinned(returning, true)
        Spaces.forget(53)
        assert(Spaces.isPinned(53) and not workspaceOf(53), event .. " keeps only the pin")
        Spaces.gotoWorkspace(3)
        -- A surviving pin must not reapply its original workspace rule.
        Util.rulesFor = function() return { workspace = 6 } end
        Spaces.place(returning)
        assert(workspaceOf(53) == 3 and Spaces.isPinned(53), event .. " restores pinned membership")
        Spaces.gotoWorkspace(1)
        assert(workspaceOf(53) == 1, event .. " keeps following the display")
        assert(not parkedAt[53], event .. " never parks the pin")
        Spaces.forget(53)
    end
end
Util.rulesFor = function() return {} end

-- Cmd-H keeps membership while the window is absent from the managed list.
Spaces.claim(returning, "LAPTOP")
Util.managedWindows = function() return {} end
Spaces.gotoWorkspace(3)
Util.managedWindows = function() return { returning } end
Spaces.place(returning)
assert(workspaceOf(53) == 3, "an unhidden pin follows its display")
assert(Spaces.isPinned(53) and not parkedAt[53], "an unhidden window stays pinned and is never parked")

-- A window sent to another workspace takes its set along: members with a
-- workspace follow it, a parked one to the corner of the new display.
-- One with none (a native tab never on show) is left to its app.
local Focus = package.loaded["hyprspoon.focus"]
local shownWin, hiddenWin = win(60), win(61)
Util.managedWindows = function() return { shownWin, hiddenWin } end
Util.windowFor = function(id) return id == 61 and hiddenWin or nil end
Spaces.gotoWorkspace(3)
Spaces.claim(shownWin, "LAPTOP")
Spaces.claim(hiddenWin, "LAPTOP")
Focus.currentWindow = function() return hiddenWin end
Spaces.moveToWorkspaceSilent(2)
assert(parkedAt[61] and parkedAt[61].x < 1000, "parked in the laptop's corner")
sets[60] = { 60, 61, 62 }
Focus.currentWindow = function() return shownWin end
Spaces.moveToWorkspaceSilent(4)
assert(Spaces.workspaceOf(60) == 4 and Spaces.workspaceOf(61) == 4, "the set goes together")
assert(Spaces.workspaceOf(62) == nil)
assert(parkedAt[60].x > 1000 and parkedAt[61].x > 1000, "both parked on the Dell")
sets[60] = nil
Focus.currentWindow = noop

-- Group parking survives sync even on the visible workspace, and hidden
-- members never become overview/query entries or workspace focus targets.
Spaces.gotoWorkspace(3)
local gshown, ghidden = win(70), win(71)
gshown.title = function() return "group" end
Util.managedWindows = function() return { gshown, ghidden } end
Spaces.claim(gshown, "LAPTOP")
Spaces.claim(ghidden, "LAPTOP")
local group = { windowID = 70, members = { 70, 71 }, kind = "group" }
package.loaded["hyprspoon.tree"].setOf = function(id)
    if id == 70 or id == 71 then return group, "ws3" end
end
package.loaded["hyprspoon.tree"].tabsOf = function(l, id)
    for _, list in ipairs(l.tabs or {}) do
        for _, tab in ipairs(list) do if tab == id then return list end end
    end
end
package.loaded["hyprspoon.tree"].findByID = noop
Spaces.place(ghidden)
assert(Spaces.isHidden(71) and not Spaces.isHidden(70))
local corner = parkedAt[71]
Spaces.gotoWorkspace(2)
Spaces.unpark(gshown)
assert(Spaces.isHidden(70), "selecting on a hidden workspace waits for its switch")
Spaces.gotoWorkspace(3)
assert(parkedAt[71] == corner, "sync never unparks a hidden group member")
assert(workspaceOf(70) == 3 and workspaceOf(71) == nil, "overview omits hidden members")
Spaces.place(ghidden)
assert(parkedAt[71] == corner, "placement leaves a parked group member alone")
Focus.currentWindow = function() return gshown end
Spaces.focusedWorkspace = function() return 3 end
local query = require("hyprspoon.hooks").query()
assert(#query.windows == 1 and query.windows[1].id == 70, "query ignores hidden group members")
Focus.currentWindow = noop

-- Dock/Cmd-Tab selection on the current workspace must place the new tile.
local layout = package.loaded["hyprspoon.layout"]
local tiled = 0
Focus.goneBefore = noop
S.lastGoneTime = 0
hs.timer.secondsSinceEpoch = function() return 1002 end
layout.showMember = function(l, id, key)
    assert(key == "ws3", "the workspace key reaches the handoff")
    l.windowID = id
end
layout.tileNow = function() tiled = tiled + 1 end
Spaces.focusedParked(ghidden)
assert(group.windowID == 71 and tiled == 1 and not Spaces.isHidden(71))
local selectedFrame = parkedAt[71]
Spaces.place(ghidden)
assert(parkedAt[71] == selectedFrame, "selection cleared the parked state before placement")
group.windowID = 70
layout.tileNow = noop

-- The other tabs of the shown native unit are visible to discovery.
group.tabs = { { 70, 71 } }
assert(not Spaces.isHidden(71), "a shown unit's native tabs are never group-hidden")
group.tabs = nil

-- Empty workspace focus on another display publishes the cleared focus.
local Hooks = require("hyprspoon.hooks")
local fire, sawEmpty = Hooks.fire, false
Hooks.fire = function(event)
    if event == "focus" then
        assert(S.ffmFocusedID == nil and S.ffmLastWindow == nil, "focus hook sees no old active segment")
        sawEmpty = true
    end
end
Util.managedWindows = function() return {} end
Util.focusHistory = {}
S.ffmFocusedID, S.ffmLastWindow = 70, gshown
Spaces.gotoWorkspace(5)
assert(sawEmpty, "empty workspace emits a focus hook")
Hooks.fire = fire
package.loaded["hyprspoon.tree"].setOf = noop

-- Native sets make a round trip through the public move operation. The
-- filter still holds a background AX object, and another tab has never
-- had one. Neither may be focused, parked, moved or given a frame.
screens, pointer = { LAPTOP }, LAPTOP
Spaces.screensChanged()
Spaces.gotoWorkspace(7)
local nativeShown, nativeOld = win(70), win(71)
Spaces.claim(nativeShown, "LAPTOP")
Spaces.claim(nativeOld, "LAPTOP")
Util.managedWindows = function() return { nativeOld, nativeShown } end
Focus.currentWindow = function() return nativeOld end
Spaces.moveToWorkspaceSilent(6)
assert(Spaces.isHidden(71), "simulate parking left over from before the merge")
local nativeLeaf = { windowID = 70, members = { 70, 71, 72 }, kind = "native" }
local Tree = package.loaded["hyprspoon.tree"]
Tree.setOf = function(id) if id >= 70 and id <= 72 then return nativeLeaf end end
Tree.membersOf = function(id) return Tree.setOf(id) and nativeLeaf.members or { id } end
S.nativeBackground = { [71] = {}, [72] = {} }
Focus.currentWindow = function() return nativeShown end
Util.winByID[70], Util.winByID[71] = nativeShown, nativeOld
Util.focusHistory = { 71, 70 }
local focusCount = 0
Focus.focus = function(w)
    assert(w:id() == 70, "workspace focus must never select a background tab")
    focusCount = focusCount + 1
end
Util.setFrame = function(w) assert(w:id() == 70, "only the shown tab may be parked") end
package.loaded["hyprspoon.discover"].windowInfoFor = function() return { uuid = "LAPTOP" } end
for _, n in ipairs({ 8, 7 }) do
    Spaces.moveToWorkspace(n)
    for _, id in ipairs(nativeLeaf.members) do
        assert(Spaces.workspaceOf(id) == n and not Spaces.isHidden(id))
    end
    assert(nativeLeaf.windowID == 70 and #nativeLeaf.members == 3)
end
assert(focusCount == 2)
-- Fallback focus starts with the stale object in both history and filter.
Spaces.gotoWorkspace(8)
Spaces.gotoWorkspace(7)
assert(focusCount == 3 and nativeLeaf.windowID == 70)
assert(workspaceOf(70) == 7 and workspaceOf(71) == nil, "the overview and query omit background tabs")
-- A silent move and return park/unpark only the shown window too.
Spaces.moveToWorkspaceSilent(8)
for _, id in ipairs(nativeLeaf.members) do assert(Spaces.workspaceOf(id) == 8) end
Spaces.gotoWorkspace(8)
assert(nativeLeaf.windowID == 70 and focusCount == 4)
-- Saved background assignments are repaired to the shown member's workspace.
Spaces.nativeMember(72, 70, "test.app", "never shown")
assert(Spaces.workspaceOf(72) == 8)
S.nativeBackground = {}
Focus.currentWindow, Focus.focus = noop, noop
Util.managedWindows = function() return {} end

-- A scratchpad sliding up or down lays out with no easing, like a
-- workspace sliding: otherwise toggling it again straight away captures
-- its windows mid-way, and it later slides in with them out of place.
do
    local Slide = package.loaded["hyprspoon.slide"]
    local Layout = package.loaded["hyprspoon.layout"]
    local instant = {}
    Layout.tileNow = function() instant[#instant + 1] = S.instantLayout == true end
    Slide.showScratchpad = function() return true end
    Slide.hideScratchpad = function() return true end
    S.cfg.namedWorkspaces = { "A" }
    Spaces.gotoWorkspace(1)
    instant = {}
    Spaces.toggleWorkspace("A")
    assert(showing("LAPTOP") == 101, "the scratchpad shows")
    assert(instant[#instant] == true, "it lays out instantly under its slide")
    Spaces.toggleWorkspace("A")
    assert(showing("LAPTOP") == 1, "and goes back")
    assert(instant[#instant] == true, "going, it lays out instantly under its slide too")
    Slide.showScratchpad = function() return false end
    Spaces.toggleWorkspace("A")
    assert(instant[#instant] == false, "without a slide, tiles ease as usual")
    assert(S.instantLayout == nil, "and the flag doesn't outlive the layout")
    Spaces.toggleWorkspace("A")
    Layout.tileNow, Slide.showScratchpad, Slide.hideScratchpad = noop, nil, nil
    S.cfg.namedWorkspaces = {}
end

-- Scrolling away windows: hybrid hide must force-park them instead of calling
-- app:hide() (which clamps corner-parked windows to (30,30) on unhide), and
-- unpark must not move an away window into the center of the screen while
-- notifying Scroll so the next arrange re-parks it.
do
    local awayIDs = { [81] = true }
    local hangingIDs = { [82] = true }
    local unparkedMarks, shownKeys = {}, {}
    local prevScroll = package.loaded["hyprspoon.scroll"]
    package.loaded["hyprspoon.scroll"] = {
        isAway = function(id) return awayIDs[id] == true end,
        isHanging = function(id) return hangingIDs[id] == true end,
        markUnparked = function(id) unparkedMarks[id] = true end,
        onWorkspaceShow = function(key) shownKeys[key] = true end,
    }
    local hiddenPIDs = {}
    local prevApp = hs.application
    hs.application = {
        applicationForPID = function(pid)
            return {
                hide = function() hiddenPIDs[pid] = true end,
                unhide = function() hiddenPIDs[pid] = nil end,
            }
        end,
    }
    local prevHideStrategy = S.cfg.hideStrategy
    local prevTiling = S.tilingEnabled
    local prevSetFrame = Util.setFrame
    local prevPidByID = Util.pidByID
    Util.pidByID = {}
    Util.setFrame = function(w, f) parkedAt[w:id()] = f end
    S.tilingEnabled = true
    S.cfg.hideStrategy = "hybrid"

    local w80, w81, w82 = win(80), win(81), win(82)
    w80.pid = function() return 8000 end
    w81.pid = function() return 8001 end
    w82.pid = function() return 8002 end
    Util.managedWindows = function() return { w80, w81, w82 } end
    Spaces.gotoWorkspace(1)
    Spaces.claim(w80, "LAPTOP")
    Spaces.claim(w81, "LAPTOP")
    Spaces.claim(w82, "LAPTOP")

    -- Switching away: w80 (visible) can hybrid-hide, w81 (Scroll.isAway) and
    -- w82 (Scroll.isHanging) must corner-park.
    Spaces.gotoWorkspace(2)
    assert(hiddenPIDs[8000] == true, "visible window's app can hybrid-hide")
    assert(not hiddenPIDs[8001], "scroll-away window must not be app-hidden")
    assert(not hiddenPIDs[8002], "hanging scroll window must not be app-hidden")
    assert(parkedAt[81] ~= nil and parkedAt[82] ~= nil, "off-edge scroll windows corner-parked instead")

    -- Switching back: unpark skips moving w81 to center, marks it unparked, and
    -- switchTo calls Scroll.onWorkspaceShow("ws1").
    parkedAt[81] = nil
    S.applied[80] = "0,0,1000,800"
    Util.focusHistory = { 80, 81 }
    Util.managedWindows = function() return { w81 } end -- w80 still unhiding asynchronously!
    local focusedIDs = {}
    local prevFocus = Focus.focus
    Focus.focus = function(w) focusedIDs[#focusedIDs + 1] = w:id() end
    Spaces.gotoWorkspace(1)
    assert(unparkedMarks[81] == true, "unpark notifies Scroll.markUnparked")
    assert(shownKeys["ws1"] == true, "switchTo notifies Scroll.onWorkspaceShow")
    assert(parkedAt[81] == nil, "unpark does not move scroll-away window onto screen")
    assert(S.applied[80] == nil, "unhide clears cached S.applied so clamped frames are re-applied")
    assert(Spaces.isUnhiding(80) == true and not Spaces.isUnhiding(81), "isUnhiding reports async unhiding window")
    assert(#focusedIDs == 0, "focusWorkspace defers focus while preferred focusHistory window is unhiding")

    -- Once w80 finishes unhiding, consumeUnhiding focuses w80.
    Util.managedWindows = function() return { w80, w81 } end
    assert(Spaces.consumeUnhiding(w80) == true, "consumeUnhiding recognizes w80")
    assert(focusedIDs[#focusedIDs] == 80, "deferred focus lands on w80 once visible")

    Focus.focus = prevFocus
    Spaces.forget(80)
    Spaces.forget(81)
    Spaces.forget(82)
    Util.managedWindows = function() return {} end
    Util.setFrame = prevSetFrame
    Util.pidByID = prevPidByID
    S.tilingEnabled = prevTiling
    S.cfg.hideStrategy = prevHideStrategy
    hs.application = prevApp
    package.loaded["hyprspoon.scroll"] = prevScroll
end

-- Pins are saved with the rest, and come back on reload.
Spaces.stop()
package.loaded["hyprspoon.spaces"] = nil
Spaces = require("hyprspoon.spaces")
assert(Spaces.isPinned(52) and not Spaces.isPinned(51), "pins survive a reload")

print("Spaces tests passed")
