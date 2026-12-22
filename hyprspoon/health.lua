-- hyprspoon/health.lua: Finds state that has gone wrong, and puts it right.
--
-- doctor() asks for a report by hand. While running, the same checks go
-- every CHECK_EVERY seconds (`selfHeal`): they read our own tables and ask
-- WindowServer where the windows on show are, without a call to any app.
-- A problem still there CONFIRM seconds later is repaired; one that keeps
-- coming back is left alone for a while after MAX_REPAIRS repairs, so a
-- window that won't stay put is never fought over.

local M = {}
package.loaded["hyprspoon.health"] = M

local S = require("hyprspoon.state")
local Errors = require("hyprspoon.errors")

local function lazy(name)
    return setmetatable({}, { __index = function(_, k) return require("hyprspoon." .. name)[k] end })
end
local Util = lazy("util")
local Spaces = lazy("spaces")
local Layout = lazy("layout")
local Tracker = lazy("tracker")
local Mouse = lazy("mouse")

local CHECK_EVERY = 20
local CONFIRM = 2
local MAX_REPAIRS = 3
local FORGET_REPAIRS = 600

-- A drag whose button came up without us hearing of it.
local function dragLost()
    local drag = S.dragState
    if not drag or not (hs.mouse and hs.mouse.getButtons) then return false end
    return not hs.mouse.getButtons()[drag.button]
end

function M.report()
    local ws = Spaces.diagnostics and Spaces.diagnostics()
        or { strandedParked = {}, misplaced = {}, parkedCount = 0, workspaceCount = 0 }
    local util = Util.diagnostics and Util.diagnostics() or { retained = {}, kindRetry = {}, inGetWindows = false }
    -- The flags that are only ever set within one call: seen from outside
    -- it, an error has left them behind.
    local stuck = {
        applyingLayout = S.applyingLayout == true,
        instantLayout = S.instantLayout == true,
        dragState = dragLost(),
        inGetWindows = util.inGetWindows == true,
    }
    local anyStuck = false
    for _, v in pairs(stuck) do anyStuck = anyStuck or v end
    local misplaced = ws.misplaced or {}
    return {
        running = S.running.windowFilter ~= nil,
        healthy = #ws.strandedParked == 0 and #misplaced == 0 and #util.kindRetry == 0 and not anyStuck,
        strandedParked = ws.strandedParked,
        misplaced = misplaced,
        parkedCount = ws.parkedCount,
        workspaceCount = ws.workspaceCount,
        retainedWindows = util.retained,
        adoptedApps = Tracker.status and Tracker.status() or {},
        kindRetry = util.kindRetry,
        stuck = stuck,
        layoutHeld = Layout.isHeld and Layout.isHeld() or false,
        overviewOpen = S.overviewOpen == true,
        disabled = Util.disabledFeatures and Util.disabledFeatures() or {},
        errors = Errors.report(),
    }
end

-- Clears what `report` found stuck and lays everything out again.
function M.repair(report)
    if report.stuck.applyingLayout then S.applyingLayout = false end
    if report.stuck.instantLayout then S.instantLayout = nil end
    if report.stuck.dragState and Mouse.stop then Mouse.stop() end
    if Tracker.reconcile then Tracker.reconcile() end
    if Util.forgetManagedWindows then Util.forgetManagedWindows() end
    if Spaces.reconcile then Spaces.reconcile() end
    if #report.misplaced > 0 and Spaces.bringIntoView then Spaces.bringIntoView(report.misplaced) end
    if Layout.scheduleRetile then Layout.scheduleRetile(true) end
end

-- What's wrong, one name per problem; retries that end by themselves
-- (kindRetry) and windows an app is slow to give up aren't.
local function problems(report)
    local found = {}
    for flag, on in pairs(report.stuck) do
        if on and flag ~= "inGetWindows" then found["stuck " .. flag] = true end
    end
    for _, id in ipairs(report.strandedParked) do found["parked window " .. id] = true end
    for _, id in ipairs(report.misplaced) do found["window out of sight " .. id] = true end
    return found
end

-- Moments when windows are meant to be on their way somewhere.
local function busy()
    return S.overviewOpen == true or S.barDragging ~= nil or (S.dragState ~= nil and not dragLost())
        or (Layout.isHeld and Layout.isHeld())
        or hs.timer.secondsSinceEpoch() < (S.settleUntil or 0)
end

local every, confirm = nil, nil
local suspected = nil -- the problems last seen, waiting to be confirmed
local repairs = {}    -- problem -> { count =, at = when it was last repaired }

function M.check()
    if confirm then confirm:stop() confirm = nil end
    if not S.running.windowFilter or busy() then
        suspected = nil
        return false
    end
    local report = M.report()
    local found = problems(report)
    local now = hs.timer.secondsSinceEpoch()
    for name, r in pairs(repairs) do
        if now - r.at > FORGET_REPAIRS then repairs[name] = nil end
    end
    local function worthIt(name) return not repairs[name] or repairs[name].count < MAX_REPAIRS end
    local confirmed = {}
    for name in pairs(found) do
        if suspected and suspected[name] and worthIt(name) then
            confirmed[#confirmed + 1] = name
        end
    end
    if #confirmed == 0 then
        local fresh = false
        for name in pairs(found) do
            if worthIt(name) then fresh = true break end
        end
        suspected = fresh and found or nil
        if fresh then
            confirm = hs.timer.doAfter(CONFIRM, Errors.guard("health check", M.check))
        end
        return false
    end
    suspected = nil
    table.sort(confirmed)
    for _, name in ipairs(confirmed) do
        repairs[name] = { count = (repairs[name] and repairs[name].count or 0) + 1, at = now }
    end
    print("hyprspoon: repairing " .. table.concat(confirmed, ", "))
    M.repair(report)
    return true
end

function M.start()
    M.stop()
    if S.cfg.selfHeal == false or not hs.timer.doEvery then return end
    every = hs.timer.doEvery(CHECK_EVERY, Errors.guard("health check", M.check))
end

function M.stop()
    if every then every:stop() every = nil end
    if confirm then confirm:stop() confirm = nil end
    suspected, repairs = nil, {}
end

return M
