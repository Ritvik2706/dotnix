--! Instagram's stories in the chat view: the row of faces under the search,
--! the rings on chats whose person has a new story, and the player
--! (pages/stories.plm draws them; scripts/instagram/stories.go fetches them).
--! Made for the Instagram service only, by chat.luau: `require("stories")(C)`,
--! C = what the engine shares with it (its own `fact`, `send`, `X`…).
--!
--! Watching tells no one unless `ig_private` is off: then each part is said
--! seen once it has shown for a moment (never one only fetched ahead). A reply
--! or a like tells them either way; the player says so before one is sent.

return function(C)
    local fact, text, model, on, send, X, toast = C.fact, C.text, C.model, C.on, C.send, C.X, C.toast
    local SEE, WINDOW = 5, 8      -- faces wholly in sight, and records kept (the row moves a window over them)

    -- Private or not, remembered.
    local saved = sys.ask("files.read", "instagram.json", "json") or {}
    fact.ig_private = saved.private ~= false
    fact.ig_mute = saved.mute == true
    saved.watched = type(saved.watched) == "table" and saved.watched or {}
    local function keep() pcall(sys.call, "files.write", "instagram.json", saved) end
    on("ig_eye", function()
        fact.ig_private = not fact.ig_private
        saved.private = fact.ig_private
        keep()
        toast(fact.ig_private and "Watching privately: they won't know" or "They'll see you watched their stories")
    end)

    -- ── the row ──
    local tray = {}               -- the helper's: { id, name, full, pic, unseen, latest, n }
    local function initials(s)
        local a = string.match(s or "", "^[%w]") or "?"
        return string.upper(a)
    end
    local function row_show()
        local n = #tray
        fact.ig_sn = n
        fact.ig_ssel = math.clamp(fact.ig_ssel, 0, math.max(0, n - 1))
        -- The chosen face kept in sight: the row moves only when it would leave it.
        local off = fact.ig_soff
        if fact.ig_ssel < off then off = fact.ig_ssel end
        if fact.ig_ssel > off + SEE - 1 then off = fact.ig_ssel - SEE + 1 end
        off = math.clamp(off, 0, math.max(0, n - SEE))
        fact.ig_soff = off
        local first = math.max(0, math.min(off - 1, n - WINDOW))
        fact.ig_sfirst = first
        local recs, rings = {}, false
        for i = first + 1, math.min(first + WINDOW, n) do
            local e = tray[i]
            recs[#recs + 1] = { name = e.name, pic = e.pic or "", has_pic = (e.pic or "") ~= "", init = initials(e.name), unseen = e.unseen }
            rings = rings or e.unseen
        end
        model.igs = recs
        fact.ig_rings = rings
    end
    -- New stories first (as the app's); among them, and among the watched, the people watched most
    -- first; the helper's order (newest) otherwise.
    X.stories = function(d)
        tray = d.list or {}
        for k, e in ipairs(tray) do e.k = k end
        table.sort(tray, function(a, b)
            if a.unseen ~= b.unseen then return a.unseen end
            local wa, wb = saved.watched[a.id] or 0, saved.watched[b.id] or 0
            if wa ~= wb then return wa > wb end
            return a.k < b.k
        end)
        row_show()
    end
    on("ig_smove", function(d)
        if #tray == 0 then return end
        fact.ig_ssel = math.clamp(fact.ig_ssel + d, 0, #tray - 1)
        row_show()
    end)
    on("ig_swheel", function(w)
        if #tray == 0 then return end
        fact.ig_soff = math.clamp(fact.ig_soff - (w > 0 and 1 or -1), 0, math.max(0, #tray - SEE))
        fact.ig_ssel = math.clamp(fact.ig_ssel, fact.ig_soff, fact.ig_soff + SEE - 1)
        row_show()
    end)
    -- The row asked for again whenever the view opens (at most once a minute, the helper sees to that),
    -- and every ten minutes while it stays open.
    on("fact:app", function(a)
        if a == "wa" then send({ op = "stories" }) end
        if a ~= "wa" and fact.ig_st then X.st_close() end
    end)
    every(600000, function() if fact.app == "wa" then send({ op = "stories" }) end end)

    -- ── the player ──
    local P = nil                 -- { at = index in tray, id, items, i, seq, shown = ms a picture has shown }
    local seq = 0
    local advance                 -- (below) on to the next part, person, or closed
    -- A picture's time, counted in tenths of a second while it plays (not while paused or replied to):
    -- the logic has no clock finer than a second, and the tick runs only while a story is open.
    local tick = nil
    local function ticking(on_)
        if on_ and not tick then
            tick = every(100, function()
                if not P or not P.items or fact.ig_st_video or fact.ig_st_load or fact.ig_st_paused or fact.ig_st_reply or fact.expanded then return end
                P.shown = (P.shown or 0) + 100
                if P.shown >= fact.ig_st_dur * 1000 then P.shown = -1e9; advance(1) end
            end)
        elseif not on_ and tick then
            cancel(tick)
            tick = nil
        end
    end
    local function ago(ts)
        local s = os.time() - (ts or os.time())
        if s < 3600 then return math.max(1, math.floor(s / 60)) .. "m" end
        return math.floor(s / 3600) .. "h"
    end
    -- Music playing (any MPRIS player) is paused while a story's sound plays, and goes on after:
    -- only the players this paused, and only if nobody paused them meanwhile.
    local hushed = {}
    local function hush()
        if next(hushed) then return end
        run("sh", { "-c", 'for p in $(playerctl -l 2>/dev/null); do [ "$(playerctl -p "$p" status 2>/dev/null)" = Playing ] && playerctl -p "$p" pause && echo "$p"; done' },
            function(out)
                for p in string.gmatch(out or "", "[^\n]+") do hushed[p] = true end
            end)
    end
    local function unhush()
        for p in pairs(hushed) do run("playerctl", { "-p", p, "play" }, nil, { output = false }) end
        hushed = {}
    end
    local function stop_video()
        if fact.ig_st_video then pcall(sys.call, "video.stop") end
        fact.ig_st_video = false
    end
    local function neighbours()
        local a, b = P and tray[P.at - 1], P and tray[P.at + 1]
        fact.ig_st_has_prev = a ~= nil
        fact.ig_st_has_next = b ~= nil
        text.ig_st_prev_path = a and a.pic or ""
        text.ig_st_next_path = b and b.pic or ""
    end
    local seen_sent = {}          -- pk → told
    local function tell_seen(it)
        if fact.ig_private or not it or it.seen or seen_sent[it.pk] then return end
        seen_sent[it.pk] = true
        it.seen = true
        send({ op = "seen", id = P.id, pk = it.pk, taken = it.ts })
    end
    -- A part shown: a picture for its time (5 s), a video to its end (the scene says so, `ig_st_ended`).
    local function show(i)
        if not P or not P.items then return end
        local it = P.items[i]
        if not it then return end
        P.i = i
        seq += 1
        local n = seq
        P.seq = n
        stop_video()
        fact.ig_st_n = #P.items
        fact.ig_st_i = i - 1
        fact.ig_st_seq = fact.ig_st_seq + 1
        fact.ig_st_liked = false
        fact.ig_st_paused = false
        text.ig_st_ago = ago(it.ts)
        text.ig_st_note = ""
        fact.ig_st_w, fact.ig_st_h = math.max(1, it.w or 9), math.max(1, it.h or 16)
        if (it.file or "") == "" then
            fact.ig_st_load = true
            text.ig_st_img_path = it.pic or ""
            return            -- `story_item` brings it, and shows it again
        end
        fact.ig_st_load = false
        if it.kind == "video" then
            text.ig_st_img_path = it.pic or ""
            fact.ig_st_video = true
            pcall(sys.call, "video.play", it.file, 720, 1280)
            if fact.ig_mute then pcall(sys.call, "video.mute", true) else hush() end
        else
            text.ig_st_img_path = it.file
            fact.ig_st_video = false
            fact.ig_st_dur = 5
            P.shown = 0
        end
        -- Seen once it has shown a moment (not a part skipped through), and only when not private.
        after(800, function()
            if not (P and P.seq == n) then return end
            tell_seen(it)
            if not P.counted then
                P.counted = true
                saved.watched[P.id] = (saved.watched[P.id] or 0) + 1
                keep()
            end
        end)
    end
    -- Another person: their row's index.
    local function open(at)
        local e = tray[at]
        if not e then X.st_close(); return end
        stop_video()
        P = { at = at, id = e.id, items = nil, i = 1, seq = 0, shown = 0 }
        ticking(true)
        fact.ig_strip = false
        fact.ig_st = true
        fact.ig_st_load = true
        fact.ig_st_reply = false
        fact.ig_st_n = math.max(1, e.n or 1)
        fact.ig_st_i = 0
        text.ig_st_name = e.name or ""
        text.ig_st_pic_path = e.pic or ""
        text.ig_st_img_path = ""
        text.ig_st_note = ""
        text.ig_st_in = ""
        neighbours()
        fact.ig_ssel = at - 1
        row_show()
        send({ op = "story", id = e.id })
    end
    X.story = function(d)
        if not P or d.id ~= P.id then return end
        P.items = d.items or {}
        if (d.pic or "") ~= "" then text.ig_st_pic_path = d.pic end
        -- Where it starts: the first not seen yet (all seen: the first).
        local start = 1
        for k, it in ipairs(P.items) do
            if not it.seen then start = k; break end
        end
        show(start)
        -- The next person's, on its way meanwhile: going on is instant.
        local nx = tray[P.at + 1]
        if nx then after(1500, function() if P and P.id == d.id then send({ op = "story", id = nx.id, ahead = true }) end end) end
    end
    X.story_item = function(d)
        if not P or d.id ~= P.id or not P.items then return end
        for k, it in ipairs(P.items) do
            if it.pk == d.pk then
                it.file, it.pic = d.file or it.file, (d.pic ~= "" and d.pic) or it.pic
                if k == P.i and fact.ig_st_load then show(k) end
            end
        end
    end
    X.story_fail = function(d)
        if not P or d.id ~= P.id then return end
        fact.ig_st_load = false
        text.ig_st_note = d.msg or "Couldn't load their story"
    end
    X.st_close = function()
        stop_video()
        unhush()
        ticking(false)
        P = nil
        seq += 1
        fact.ig_st = false
        fact.ig_st_reply = false
        fact.ig_st_load = false
        send({ op = "stories" })
    end
    -- On: the next part, else the next person's (their first new one), else closed. Back likewise.
    advance = function(d)
        if not P then return end
        if d == 2 or d == -2 then
            local to = P.at + (d > 0 and 1 or -1)
            if tray[to] then open(to) elseif d > 0 then X.st_close() end
            return
        end
        if not P.items then return end
        local k = P.i + d
        if k >= 1 and k <= #P.items then show(k)
        elseif d > 0 then advance(2)
        else
            local to = P.at - 1
            if tray[to] then open(to) else show(1) end
        end
    end
    on("ig_st_step", function(d) advance(d) end)
    on("ig_st_ended", function() if P and fact.ig_st_video and not fact.ig_st_paused then advance(1) end end)
    on("ig_st_close", function() X.st_close() end)
    on("ig_st_mute", function()
        fact.ig_mute = not fact.ig_mute
        saved.mute = fact.ig_mute
        keep()
        if fact.ig_st_video then pcall(sys.call, "video.mute", fact.ig_mute) end
        if fact.ig_mute then unhush() elseif fact.ig_st_video then hush() end
    end)
    local function pause(on_)
        if not P or fact.ig_st_paused == on_ then return end
        fact.ig_st_paused = on_
        if fact.ig_st_video then pcall(sys.call, "video.toggle") end
    end
    -- Held (a finger on the phone's): it waits while held. Let go quickly, it was a tap: Space plays or
    -- pauses; a press on the story goes on (or back, on its left third). Told apart by a short timer:
    -- still down after a quarter of a second, it is a hold.
    local hold_n, holding, was_paused = 0, false, false
    local function press()
        hold_n += 1
        local n = hold_n
        holding, was_paused = false, fact.ig_st_paused
        after(250, function() if hold_n == n then holding = true; pause(true) end end)
        return n
    end
    local function let_go(tap)
        hold_n += 1
        if holding then holding = false; pause(was_paused); return end
        tap()
    end
    on("key_down", function(k)
        if k == "space" and fact.ig_st and not fact.ig_st_reply and fact.app == "wa" and not fact.expanded then press() end
    end)
    on("key_up", function(k)
        if k == "space" and fact.ig_st and not fact.ig_st_reply and fact.app == "wa" then
            let_go(function() pause(not fact.ig_st_paused) end)
        end
    end)
    on("ig_st_hold", function(v)
        if v == 1 then press(); return end
        let_go(function() advance(v == -1 and -1 or 1) end)
    end)
    -- Writing a reply waits on it; leaving the field goes on.
    on("fact:ig_st_reply", function(r) pause(r) end)
    on("ig_st_send", function()
        local words = text.ig_st_in or ""
        local it = P and P.items and P.items[P.i]
        if words == "" or not it then return end
        send({ op = "story_reply", id = P.id, pk = it.pk, text = words })
        text.ig_st_in = ""
        fact.ig_st_reply = false
    end)
    on("ig_st_like", function()
        local it = P and P.items and P.items[P.i]
        if not it then return end
        fact.ig_st_liked = not fact.ig_st_liked
        send({ op = "story_like", id = P.id, pk = it.pk, on = fact.ig_st_liked })
    end)

    -- Playing from the row (a press, or Enter on the chosen face) or from a chat (Space on one whose
    -- person has a story; a chat without one says so).
    on("ig_pick", function(i)
        open(fact.ig_sfirst + i + 1)
    end)
    on("ig_watch", function()
        if fact.ig_strip then open(fact.ig_ssel + 1); return end
        local c = C.chosen()
        local peer = c and c.peer or ""
        for k, e in ipairs(tray) do
            if e.id == peer and peer ~= "" then open(k); return end
        end
        toast(c and ((c.name or "They") .. " has no story now") or "No story")
    end)
end
