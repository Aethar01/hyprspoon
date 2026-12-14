-- hyprspoon/anim.lua: How animations move (the `animations` option).
--
-- Each kind of animation is on a spring (Hyprland's mass, stiffness and
-- dampening) or eased over a duration. The top-level fields of
-- `animations` set every kind, and a kind's own table overrides them for
-- it; `fadeIn` follows `windows` before the top level. The older options
-- count below both: slide.mass/stiffness/damping for workspaces, and
-- tiling.animationDuration for windows.
--
-- The kinds:
--   workspaces  workspace and scratchpad slides (hyprspoon/slide.lua)
--   windows     retiles: the window animations, and with
--               experimental.captureRetile the pictures gliding, in
--               every layout (scrolling columns' scrolls too)
--   fadeIn      new windows fading in as they pop in, and the pictures
--               fading to the real windows once settled
--               (experimental.captureRetile)

local M = {}
package.loaded["hyprspoon.anim"] = M

local S = require("hyprspoon.state")

local FIELDS = { "curve", "duration", "mass", "stiffness", "damping" }
local CURVES = { spring = true, ease = true }

local DEFAULTS = {
    workspaces = { curve = "spring", duration = 0.3, mass = 0.6, stiffness = 800, damping = 38 },
    windows = { curve = "ease", duration = 0, mass = 0.6, stiffness = 800, damping = 38 },
}
DEFAULTS.fadeIn = DEFAULTS.windows
DEFAULTS.overview = DEFAULTS.workspaces

-- Reported once per bad setting.
local warned = {}

local function valid(field, v)
    if field == "curve" then return CURVES[v] == true end
    return type(v) == "number" and v == v and v ~= math.huge and v >= 0 and (field == "duration" or v > 0)
end

local function older(kind)
    local cfg = S.cfg or S.defaults
    if kind == "workspaces" or kind == "overview" then
        local s = type(cfg.slide) == "table" and cfg.slide or {}
        return { mass = s.mass, stiffness = s.stiffness, damping = s.damping }
    end
    return { duration = cfg.tiling and cfg.tiling.animationDuration }
end

local cacheCfg = false
local cache = {}

-- How `kind` moves: { curve = "spring" or "ease", duration =, mass =,
-- stiffness =, damping = }.
function M.get(kind)
    if cacheCfg ~= S.cfg then
        cacheCfg = S.cfg
        cache = {}
    end
    local hit = cache[kind]
    if hit then return hit end
    local a = S.cfg and type(S.cfg.animations) == "table" and S.cfg.animations or {}
    local ownKind = type(a[kind]) == "table" and a[kind] or nil
    local ownWin = kind == "fadeIn" and type(a.windows) == "table" and a.windows or nil
    local old = older(kind)
    local out = {}
    for _, field in ipairs(FIELDS) do
        local v
        for step = 1, 4 do
            local t
            if step == 1 then t = ownKind
            elseif step == 2 then t = ownWin
            elseif step == 3 then t = a
            else t = old end
            local cand = t and t[field]
            if cand ~= nil then
                if valid(field, cand) then
                    v = cand
                    break
                end
                local key = kind .. "." .. field .. "=" .. tostring(cand)
                if not warned[key] then
                    warned[key] = true
                    print(string.format("hyprspoon: animations: ignoring %s = %s for %s",
                        field, tostring(cand), kind))
                end
            end
        end
        out[field] = v ~= nil and v or DEFAULTS[kind][field]
    end
    cache[kind] = out
    return out
end

-- Seconds window animations take; 0 when they're off. A spring's own
-- length decides how long its pictures glide, but windows moved through
-- accessibility always ease over this.
function M.windowDuration()
    return M.get("windows").duration
end

return M
