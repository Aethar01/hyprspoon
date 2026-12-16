-- hyprspoon/profiles.lua: Monitor topology profiles.
--
-- Automatically selects the most specific profile whose `displays` list is a
-- subset of the currently connected displays (matched by screen name or UUID),
-- applying its workspace assignments, tiling gaps, default layout, and
-- per-workspace layouts on start and whenever displays connect or disconnect.

local M = {}
package.loaded["hyprspoon.profiles"] = M

local S = require("hyprspoon.state")

local activeProfile = nil
local manualProfile = nil
local baseline = nil

local function copyTable(t)
    if type(t) ~= "table" then return t end
    local out = {}
    for k, v in pairs(t) do
        out[k] = copyTable(v)
    end
    return out
end

-- Snapshots the base (non-profile) config fields so switching back to no
-- matching profile restores the user's original settings cleanly.
function M.captureBaseline()
    baseline = {
        displays = copyTable(S.cfg.displays or {}),
        tiling = copyTable(S.cfg.tiling or {}),
        layout = S.cfg.layout,
        workspaces = copyTable(S.cfg.workspaces or {}),
    }
    activeProfile = nil
    manualProfile = nil
end

-- Pure matcher: returns the profile whose `displays` entries are ALL present
-- in `connectedDisplays` (each entry is `{ name =, uuid = }` or a string),
-- preferring the profile with the most matched displays.
function M.match(connectedDisplays, profiles)
    if type(profiles) ~= "table" or #profiles == 0 then return nil end
    local tokens = {}
    for _, d in ipairs(connectedDisplays or {}) do
        if type(d) == "string" then
            tokens[d] = true
        elseif type(d) == "table" then
            if d.name then tokens[d.name] = true end
            if d.uuid then tokens[d.uuid] = true end
        end
    end

    local best, bestCount = nil, -1
    for _, profile in ipairs(profiles) do
        if type(profile) == "table" and type(profile.displays) == "table" and #profile.displays > 0 then
            local allMatch = true
            for _, req in ipairs(profile.displays) do
                if not tokens[req] then
                    allMatch = false
                    break
                end
            end
            if allMatch and #profile.displays > bestCount then
                best = profile
                bestCount = #profile.displays
            end
        end
    end
    return best
end

local function currentDisplays()
    local list = {}
    if hs and hs.screen and hs.screen.allScreens then
        for _, scr in ipairs(hs.screen.allScreens() or {}) do
            list[#list + 1] = {
                name = scr:name(),
                uuid = scr:getUUID(),
            }
        end
    end
    return list
end

local function applyProfileConfig(profile)
    if not baseline then M.captureBaseline() end
    -- Restore baseline first, then overlay profile overrides.
    S.cfg.displays = copyTable(baseline.displays)
    S.cfg.tiling = copyTable(baseline.tiling)
    S.cfg.layout = baseline.layout
    S.cfg.workspaces = copyTable(baseline.workspaces)

    if not profile then return end
    if type(profile.displayWorkspaces) == "table" then
        S.cfg.displays = copyTable(profile.displayWorkspaces)
    elseif type(profile.workspaces) == "table" and not profile.workspaceLayouts then
        -- Allow `workspaces = { ["CU34B3E"] = { 1, 2, ... } }` shorthand when values are lists.
        local isDisplayMap = false
        for _, v in pairs(profile.workspaces) do
            if type(v) == "table" and v[1] ~= nil then isDisplayMap = true break end
        end
        if isDisplayMap then
            S.cfg.displays = copyTable(profile.workspaces)
        else
            for k, v in pairs(profile.workspaces) do
                S.cfg.workspaces[k] = copyTable(v)
            end
        end
    end
    if type(profile.workspaceLayouts) == "table" then
        for k, v in pairs(profile.workspaceLayouts) do
            S.cfg.workspaces[k] = copyTable(v)
        end
    end
    if type(profile.tiling) == "table" then
        for k, v in pairs(profile.tiling) do
            S.cfg.tiling[k] = v
        end
    end
    if type(profile.outerGap) == "number" then S.cfg.tiling.outerGap = profile.outerGap end
    if type(profile.innerGap) == "number" then S.cfg.tiling.innerGap = profile.innerGap end
    if type(profile.layout) == "string" then S.cfg.layout = profile.layout end
end

-- Evaluates profiles against connected displays (or optional `connected` list
-- for testing). Returns true if the active profile changed.
function M.refresh(connected)
    if manualProfile then return false end
    local profiles = S.cfg and S.cfg.profiles
    if type(profiles) ~= "table" or #profiles == 0 then
        if activeProfile ~= nil then
            activeProfile = nil
            applyProfileConfig(nil)
            return true
        end
        return false
    end
    local matched = M.match(connected or currentDisplays(), profiles)
    local nextName = matched and (matched.name or "unnamed") or nil
    if nextName == activeProfile then return false end
    activeProfile = nextName
    applyProfileConfig(matched)
    return true
end

-- Manually activates a named profile (or clears manual override when `name` is nil).
function M.apply(name)
    if name == nil then
        manualProfile = nil
        return M.refresh()
    end
    for _, profile in ipairs((S.cfg and S.cfg.profiles) or {}) do
        if profile.name == name then
            manualProfile = name
            activeProfile = name
            applyProfileConfig(profile)
            return true
        end
    end
    return false
end

function M.active()
    return activeProfile
end

return M
