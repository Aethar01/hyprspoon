-- hyprspoon/errors.lua: Errors in our own callbacks, and timers that last.
--
-- An error in a timer, watcher or event tap ends that callback and is only
-- printed to the Hammerspoon Console, where nobody looks. These wrappers
-- keep one failure from taking the steps after it down too, count what went
-- wrong for doctor(), and say so on screen once.

local M = {}
package.loaded["hyprspoon.errors"] = M

local KEPT = 20
local kept = {}   -- the last errors, oldest first: { where =, message =, count = }
local total = 0
local told = false

-- Records an error raised in `where` (with its traceback).
function M.note(where, err)
    local message = tostring(err)
    total = total + 1
    print(string.format("hyprspoon: %s failed: %s", where, message))
    for _, e in ipairs(kept) do
        if e.where == where and e.message == message then
            e.count = e.count + 1
            return
        end
    end
    kept[#kept + 1] = { where = where, message = message, count = 1 }
    if #kept > KEPT then table.remove(kept, 1) end
    if not told and hs and hs.alert and hs.alert.show then
        told = true
        hs.alert.show("hyprspoon hit an error (" .. where .. ")\nDetails are in the Hammerspoon Console", 4)
    end
end

-- Calls fn(...): true and what it returned, or false once the error is noted.
function M.try(where, fn, ...)
    local r = table.pack(xpcall(fn, debug.traceback, ...))
    if r[1] then return table.unpack(r, 1, r.n) end
    M.note(where, r[2])
    return false
end

-- `fn` as a callback that can't raise; returns nothing when it fails.
function M.guard(where, fn)
    return function(...) return select(2, M.try(where, fn, ...)) end
end

-- hs.timer.doAfter for a timer nobody keeps: Hammerspoon stops one that Lua
-- collects before it fires. Held here until then, or until stop().
local timers = {}

function M.after(delay, where, fn)
    if not (hs and hs.timer and hs.timer.doAfter) then return end
    local timer, fired
    timer = hs.timer.doAfter(delay, function()
        fired = true
        if timer then timers[timer] = nil end
        M.try(where, fn)
    end)
    if timer and not fired then timers[timer] = true end
    return timer
end

-- { total =, recent = { { where =, message =, count = }, ... } }
function M.report()
    local recent = {}
    for i, e in ipairs(kept) do recent[i] = { where = e.where, message = e.message, count = e.count } end
    return { total = total, recent = recent }
end

function M.stop()
    for timer in pairs(timers) do timer:stop() end
    timers = {}
end

return M
