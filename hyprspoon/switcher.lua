-- hyprspoon/switcher.lua: Zero-zoom native fuzzy window switcher across all workspaces.
--
-- Ranks candidates by: app prefix > app substring > title prefix > title substring >
-- fuzzy subsequence > focus MRU.
--   Enter:             switch to window's workspace and focus it
--   Shift/Alt+Enter:   summon window to the current workspace and focus it
--   Esc:               dismiss

local M = {}
package.loaded["hyprspoon.switcher"] = M

local function lazy(name)
    return setmetatable({}, { __index = function(_, k) return require("hyprspoon." .. name)[k] end })
end

local Util = lazy("util")
local Spaces = lazy("spaces")
local Focus = lazy("focus")
local Layout = lazy("layout")

local chooser = nil
local cachedCandidates = {}
local isOpen = false

-- Pure fuzzy subsequence scorer. Returns nil if `needle` is not a subsequence
-- of `haystack`, otherwise a positive score rewarding consecutive matches and
-- word-boundary hits.
local function fuzzyScore(haystack, needle)
    if needle == "" then return 0 end
    local hLen, nLen = #haystack, #needle
    if nLen > hLen then return nil end
    local score = 0
    local hIdx = 1
    local prevMatch = 0
    for nIdx = 1, nLen do
        local nc = needle:sub(nIdx, nIdx)
        local found = haystack:find(nc, hIdx, true)
        if not found then return nil end
        score = score + 10
        if found == prevMatch + 1 then
            score = score + 15 -- consecutive character bonus
        end
        if found == 1 then
            score = score + 12
        else
            local prevChar = haystack:sub(found - 1, found - 1)
            if prevChar == " " or prevChar == "-" or prevChar == "_" or prevChar == "/" or prevChar == "." then
                score = score + 10 -- word boundary bonus
            end
        end
        prevMatch = found
        hIdx = found + 1
    end
    return score - (hLen - nLen) * 0.05
end

-- Pure ranking helper: scores and sorts `candidates` (`{ id, app, title,
-- workspaceLabel, focusRank, ... }`) against `query`.
function M.rank(candidates, query)
    local q = (query or ""):lower():match("^%s*(.-)%s*$")
    local scored = {}
    for idx, c in ipairs(candidates or {}) do
        local app = (c.app or ""):lower()
        local title = (c.title or ""):lower()
        local rank = c.focusRank or idx
        if q == "" then
            scored[#scored + 1] = { item = c, score = -rank, tie = rank }
        else
            local score = nil
            if app:sub(1, #q) == q then
                score = 5000 - #app
            elseif app:find(q, 1, true) then
                score = 4000 - (app:find(q, 1, true) or 0)
            elseif title:sub(1, #q) == q then
                score = 3000 - #title
            elseif title:find(q, 1, true) then
                score = 2000 - (title:find(q, 1, true) or 0)
            else
                local fz = fuzzyScore(app .. " " .. title, q)
                if fz then score = 1000 + fz end
            end
            if score then
                scored[#scored + 1] = { item = c, score = score - rank * 0.1, tie = rank }
            end
        end
    end
    table.sort(scored, function(a, b)
        if a.score ~= b.score then return a.score > b.score end
        return a.tie < b.tie
    end)
    local out = {}
    for i, entry in ipairs(scored) do out[i] = entry.item end
    return out
end

local function collectCandidates()
    local focusOrder = {}
    for i, id in ipairs(Util.focusHistory or {}) do
        if not focusOrder[id] then focusOrder[id] = i end
    end

    local seen = {}
    local out = {}
    local function addWin(win)
        local id = win and win:id()
        if not id or seen[id] then return end
        seen[id] = true
        local appObj = win:application()
        local appName = appObj and appObj:name() or ""
        local bundleID = appObj and appObj:bundleID() or nil
        local title = win:title() or ""
        local wsNum = Spaces.workspaceOf and Spaces.workspaceOf(id) or nil
        local wsLabel = wsNum and Spaces.label and Spaces.label(wsNum) or "?"
        out[#out + 1] = {
            id = id,
            win = win,
            app = appName,
            bundleID = bundleID,
            title = title,
            workspace = wsNum,
            workspaceLabel = tostring(wsLabel),
            focusRank = focusOrder[id] or 9999,
        }
    end

    for _, win in ipairs(Util.managedWindows()) do
        addWin(win)
    end
    -- Also include windows on hidden/hybrid-hidden workspaces tracked in Spaces / winByID.
    if Spaces.allTrackedIDs then
        for _, id in ipairs(Spaces.allTrackedIDs()) do
            if not seen[id] then
                local w = Util.winByID and Util.winByID[id] or (Util.windowFor and Util.windowFor(id))
                if w and w:id() == id then addWin(w) end
            end
        end
    end
    return out
end

local function toChooserRows(ranked)
    local rows = {}
    for _, c in ipairs(ranked) do
        local sub = c.title ~= "" and ("[" .. c.workspaceLabel .. "]  " .. c.title) or ("[" .. c.workspaceLabel .. "]")
        local row = {
            text = c.app ~= "" and c.app or c.title,
            subText = sub,
            wid = c.id,
            workspace = c.workspace,
        }
        if c.bundleID and hs and hs.image and hs.image.imageFromAppBundle then
            row.image = hs.image.imageFromAppBundle(c.bundleID)
        end
        rows[#rows + 1] = row
    end
    return rows
end

local function activateChoice(choice)
    isOpen = false
    if not choice or not choice.wid then return end
    local mods = hs and hs.eventtap and hs.eventtap.checkKeyboardModifiers and hs.eventtap.checkKeyboardModifiers() or {}
    local summon = mods.shift or mods.alt

    local wid = choice.wid
    local win = Util.winByID and Util.winByID[wid] or (Util.windowFor and Util.windowFor(wid))
    if not win then return end

    if summon and Spaces.currentWorkspace and Spaces.sendWindowToWorkspace then
        local curWS = Spaces.currentWorkspace()
        if curWS and choice.workspace ~= curWS then
            Spaces.sendWindowToWorkspace(win, curWS)
            Util.focusWindow(win, true)
            Focus.noteFocus(win)
            Layout.scheduleRetile(false)
            return
        end
    end

    if choice.workspace and Spaces.isHidden and Spaces.isHidden(wid) then
        Spaces.gotoWorkspace(choice.workspace)
    end
    Util.focusWindow(win, true)
    Focus.noteFocus(win)
end

function M.toggle()
    if not (hs and hs.chooser) then return end
    if isOpen and chooser then
        chooser:hide()
        isOpen = false
        return
    end
    cachedCandidates = collectCandidates()
    if not chooser then
        chooser = hs.chooser.new(activateChoice)
        chooser:searchSubText(false)
        chooser:placeholderText("Switch window  (Enter: focus · Shift+Enter: summon · Esc: close)")
        chooser:rows(10)
        chooser:width(42)
        chooser:queryChangedCallback(function(query)
            if not chooser then return end
            chooser:choices(toChooserRows(M.rank(cachedCandidates, query)))
        end)
        chooser:hideCallback(function()
            isOpen = false
        end)
    end
    chooser:query("")
    chooser:choices(toChooserRows(M.rank(cachedCandidates, "")))
    isOpen = true
    chooser:show()
end

function M.stop()
    if chooser then
        pcall(function() chooser:hide() end)
        pcall(function() chooser:delete() end)
        chooser = nil
    end
    cachedCandidates = {}
    isOpen = false
end

return M
