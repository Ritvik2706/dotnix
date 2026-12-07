--! The chat view's services: WhatsApp and Instagram are one view (the panel
--! `wa`, pages/whatsapp.plm) over two copies of one engine (chat.luau), as
--! Messages is one app over iMessage and SMS. Only one service shows at a
--! time; the other keeps running (its helper, its banners) out of sight.
--!
--! The view is read and written through names that start with `wa`: facts,
--! texts and models. Each copy of the engine gets its own `fact`, `text` and
--! `model` (from `view(svc)`): while its service shows they ARE the scene's;
--! while it doesn't, what it writes there is kept aside, and given to the
--! scene when it shows again (`activate`). The scene's handlers for the view
--! (`wa_*` events, `fact:wa_*`, `text:wa_*`, `drop:wa_*`) reach only the copy
--! that shows. Every other name passes straight through, but `fact.app` reads
--! "none" to the hidden copy (it is not being looked at), and writing
--! `fact.app = "wa"` from the hidden copy (a banner opened, a file sent to it)
--! brings its service forward first.
--!
--! Luau can't list the scene's names, so each copy notes those it touches,
--! with what the first toucher found there (the scene's own default): a
--! service coming forward gets its values, and the scene's defaults for the
--! names only the other one used.
--!
--! `require("chatview")` → { view = function(svc), activate = function(svc), active = function(), hook = …, hook_of = function(note) }

local real = { f = fact, t = text, m = model }
local real_on, real_emit, real_insert = on, emit, insert
local NIL = {}              -- "was nothing" (a default can be nil)
local D = { f = {}, t = {}, m = {} }   -- name → what was there before any copy wrote it
local inst = {}             -- svc → { kept = { f, t, m }, seen = { f, t, m }, app = { handlers }, hook }
local active = "wa"
local shared = {}           -- what other parts put on the hook for any service (the finder's show_in_files)

local function ours(k) return type(k) == "string" and string.sub(k, 1, 2) == "wa" end

local function note_default(kind, k)
    if D[kind][k] == nil then
        local v = real[kind][k]
        if v == nil then v = NIL end
        D[kind][k] = v
    end
end

local M = {}

function M.active() return active end

-- What the rest of the island asks of the chat view goes to the service showing
-- (or, for a banner, to the one it came from); what it puts there, every service sees.
M.hook = setmetatable({}, {
    __index = function(_, k)
        local i = inst[active]
        local v = i and rawget(i.hook, k)
        if v ~= nil then return v end
        return shared[k]
    end,
    __newindex = function(_, k, v) shared[k] = v end,
})

function M.hook_of(note)
    local i = inst[(note and note.svc) or "wa"] or inst.wa
    return i and i.hook or M.hook
end

-- The service whose copy shows. The one leaving is told the view closed (its
-- handlers of `fact:app` hear "none"), keeps what the view holds of it, and the
-- one coming gets its own back (or the scene's defaults), then hears the view open.
function M.activate(svc)
    if svc == active or not inst[svc] then return end
    local from, to = inst[active], inst[svc]
    local app = real.f.app
    if from and app == "wa" then
        for _, h in ipairs(from.app) do pcall(h, "none") end
    end
    if from then
        for kind, seen in pairs(from.seen) do
            for k in pairs(seen) do
                local v = real[kind][k]
                if v == nil then v = NIL end
                from.kept[kind][k] = v
            end
        end
    end
    active = svc
    for _, kind in ipairs({ "f", "t", "m" }) do
        for k, d in pairs(D[kind]) do
            local v = to.kept[kind][k]
            if v == nil then v = d end
            if v ~= NIL then pcall(function() real[kind][k] = v end) end
        end
        for k, v in pairs(to.kept[kind]) do
            if D[kind][k] == nil and v ~= NIL then pcall(function() real[kind][k] = v end) end
        end
    end
    real.f.wa_svc = svc == "ig" and 1 or 0
    real.t.wa_service = to.name
    if app == "wa" then
        for _, h in ipairs(to.app) do pcall(h, app) end
    end
end

-- A copy's own `fact`, `text`, `model`, `on`, `emit` and `insert`.
function M.view(svc, name, hook)
    local me = { kept = { f = {}, t = {}, m = {} }, seen = { f = {}, t = {}, m = {} }, app = {}, name = name,
        hook = setmetatable(hook or {}, { __index = shared }) }
    inst[svc] = me
    local function showing() return active == svc end
    local function proxy(kind)
        local r, kept, seen = real[kind], me.kept[kind], me.seen[kind]
        return setmetatable({}, {
            __index = function(_, k)
                if not ours(k) then
                    if kind == "f" and k == "app" and not showing() then
                        local a = r.app
                        return a ~= "wa" and a or "none"
                    end
                    return r[k]
                end
                if showing() then
                    note_default(kind, k)
                    seen[k] = true
                    return r[k]
                end
                local v = kept[k]
                if v == nil then v = D[kind][k] end
                if v == NIL then return nil end
                if v == nil then return r[k] end   -- touched by no one yet: still the scene's own
                return v
            end,
            __newindex = function(_, k, v)
                if not ours(k) then
                    if kind == "f" and k == "app" and v == "wa" and not showing() then M.activate(svc) end
                    r[k] = v
                    return
                end
                note_default(kind, k)
                seen[k] = true
                if showing() then
                    r[k] = v
                else
                    if v == nil then v = NIL end
                    kept[k] = v
                end
            end,
        })
    end
    local function gated(n)
        return string.match(n, "^wa_") or string.match(n, "^text:wa_") or string.match(n, "^fact:wa_")
            or string.match(n, "^drop:wa_")
    end
    local function on_(n, fn)
        if n == "fact:app" then table.insert(me.app, fn) end
        if gated(n) then
            real_on(n, function(...) if showing() then return fn(...) end end)
        elseif n == "fact:app" then
            real_on(n, function(a, ...) if showing() then return fn(a, ...) end return fn(a ~= "wa" and a or "none", ...) end)
        else
            real_on(n, fn)
        end
    end
    local function emit_(...) if showing() then return real_emit(...) end end
    local function insert_(...) if showing() then return real_insert(...) end end
    return proxy("f"), proxy("t"), proxy("m"), on_, emit_, insert_, me.hook
end

return M
