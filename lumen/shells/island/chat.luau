--! The chat engine: one service's chats in the chat view (the panel `wa`,
--! pages/whatsapp.plm). Made once for WhatsApp and once for Instagram by
--! island.luau: `require("chat")({ svc, name, helper, env, icon, edit_mins,
--! HOME, ws_icon, show_banner, note, drop_note })`. Its `fact`, `text`, `model`,
--! `on`, `emit` and `insert` are its service's own (chatview.luau): it reads and
--! writes the view as if it were alone; what shows is the service brought forward.
--!
-- ── WhatsApp ────────────────────────────────────────────────────────
-- scripts/whatsapp (Go, whatsmeow) is a linked device of the phone's account,
-- as WhatsApp Web is, built to ~/.local/share/lumen/whatsapp/lumen-wa. It keeps
-- the messages itself and hands the chats and a chat's messages back as lines
-- of JSON. Super+W opens the view: the chats down the left (j/k), the chosen one
-- on the right; what comes in while it is not looked at rides a banner.
--
-- Kept cheap on purpose: the renderer is told only what changed, record by
-- record, so nothing here moves records around that did not change. The list
-- holds only the rows in sight (a window over the chats); a chat holds its
-- newest 40 messages and grows at its end as they come, and backwards only as
-- it is scrolled up; a message sent shows at once and is put right in place.
return function(S)
    local fact, text, model, on, emit, insert, hook = require("chatview").view(S.svc, S.name, {})
    local HOME, ws_icon = S.HOME, S.ws_icon
    local function show_banner(n) n.svc = S.svc; S.show_banner(n) end

    local WA = sys.ask("env", S.env) or ""   -- another helper in its place (a fake one, to try the view)
    if WA == "" then WA = S.helper end
    local ROWS, SEEN, ABOVE = 16, 7, 3   -- the list's records, how many are wholly in sight, how many kept above them (to glide over)
    local FIRST, MORE, MAXROWS = 40, 30, 120   -- a chat opens on its newest 40, grows 30 at a time, up to 120 rows
    local chats, shown = {}, {}   -- every chat, and the ones the search lets through
    local sel, off = 0, 0         -- the chosen one, and the first in sight (both from 0, in `shown`)
    local open_jid = nil          -- the chat on the right
    local msgs = {}               -- its messages, oldest first: what the helper has handed over
    local start = 1               -- the first of them drawn
    local cache = {}              -- jid → its messages, so going back to one shows it at once
    local done_back = {}          -- jid → the helper has nothing older
    local loading = false         -- older ones asked for
    local rows_of = {}            -- the rows showing → their message (a press finds it)
    local nrows = 0               -- how many rows show
    local typing = {}             -- jid → while they write
    local want_open = {}          -- media id → opened once it has come
    local ql_id = nil             -- the picture Quick Look shows (its whole file replaces the small one when it comes)
    local ql_list, ql_i = {}, 1   -- …and what h/l step through there: a stack's pictures (or that one)
    local sync_n = 0              -- the helper catching up: its last word (a later one cancels a fade)
    local resync = nil            -- …and the chat it is sent again for, once caught up
    local stack_of = {}           -- the rows showing → a stack's messages (pictures sent one after another)
    local helper = nil
    local wa_state = "connecting"
    local paired_asked = false    -- a code asked for since the view opened
    local player = nil            -- a voice note playing
    local here = false
    local tmp_n = 0
    local detached = false        -- the chat shows a part far back (a message found), not its newest
    local X = {}                  -- the gallery, reactions, search…: filled in at the end, heard from here
    X.ld = {}                     -- pictures on their way: id → { p = how far (0–1), at = when last heard }
    local ICON = S.icon
    ws_icon(ICON)             -- asked now, so the first banner already has it

    local function send(t) if helper then write(helper, json.encode(t) .. "\n") end end
    local function looking() return fact.app == "wa" and not fact.expanded end
    -- What just happened, for a moment over the chat.
    local toast_n = 0
    local function toast(msg)
        toast_n += 1
        local n = toast_n
        text.wa_toast = msg
        fact.wa_toast_on = true
        after(1800, function() if toast_n == n then fact.wa_toast_on = false end end)
    end

    -- The first letter of the first and the last word ("Ana Sofía Pérez" → "AP").
    local function initials(name)
        local words = {}
        for w in string.gmatch(name or "", "%S+") do words[#words + 1] = w end
        local function first(w) return string.upper(string.match(w or "", "^[^\128-\191][\128-\191]*") or "") end
        if #words == 0 or string.match(words[1], "^%+") then return "#" end
        local a = first(words[1])
        local b = #words > 1 and first(words[#words]) or ""
        if not string.match(b, "^%a$") then b = "" end
        return a .. b
    end
    local function midnight()
        local t = os.date("*t")
        return os.time({ year = t.year, month = t.month, day = t.day, hour = 0 })
    end
    -- As WhatsApp says when: the time today, then Yesterday, the weekday, the date.
    local function when(t)
        if not t or t == 0 then return "" end
        local m0 = midnight()
        if t >= m0 then return os.date("%H:%M", t) end
        if t >= m0 - 86400 then return "Yesterday" end
        if t >= m0 - 6 * 86400 then return os.date("%A", t) end
        return os.date("%d/%m/%y", t)
    end
    local function day_of(t)
        local m0 = midnight()
        if t >= m0 then return "Today" end
        if t >= m0 - 86400 then return "Yesterday" end
        if t >= m0 - 6 * 86400 then return os.date("%A", t) end
        return os.date("%A ", t) .. tonumber(os.date("%d", t)) .. os.date(" %B", t)
    end
    local function matches(name, q)
        if q == "" then return true end
        name = string.lower(name)
        for w in string.gmatch(string.lower(q), "%S+") do
            if not string.find(name, w, 1, true) then return false end
        end
        return true
    end

    -- ── the list: only the rows in sight ──
    local unread_all = 0          -- what the helper counts unread, everywhere
    local function list_show()
        off = math.clamp(off, 0, math.max(0, #shown - SEEN))
        local first = math.max(0, off - ABOVE)
        local rows = {}
        -- The chat being read has nothing unread, even in the moment before it is marked read.
        local reading = looking() and open_jid or nil
        local hidden = 0
        for _, c in ipairs(chats) do if c.jid == reading then hidden = c.unread end end
        fact.wa_unread = math.max(0, unread_all - hidden)
        for i = first + 1, math.min(first + ROWS, #shown) do
            local c = shown[i]
            local unread = c.jid == reading and 0 or c.unread
            rows[#rows + 1] = {
                name = c.name, last = c.last, ago = when(c.ts), unread = unread,
                badge = unread > 99 and "99+" or tostring(unread), muted = c.muted, pinned = c.pinned, group = c.group,
                init = c.jid == "#requests" and "" or initials(c.name), pic = c.pic or "", typing = typing[c.jid] == true, story = c.story == true,
            }
        end
        model.wac = rows
        fact.wa_first = first
        fact.wa_off = off
        fact.wa_total = #shown
    end
    -- Message requests (Instagram): not among the chats but behind one row at their top ("Message
    -- requests", how many, from whom); chosen, the list is the requests alone (`wa_req_mode`, Esc back).
    local req_mode = false
    local REQ_ICON = HOME .. "/.config/lumen/shells/island/icons/mail.svg"
    local function filter()
        local q = text.wa_find or ""
        shown = {}
        local reqs = {}
        for _, c in ipairs(chats) do
            if c.request then reqs[#reqs + 1] = c end
        end
        if req_mode and #reqs == 0 then req_mode = false end
        fact.wa_req_mode = req_mode
        if not req_mode and #reqs > 0 and q == "" then
            local first = reqs[1]
            shown[1] = { jid = "#requests", name = "Message requests", pic = REQ_ICON, unread = 0, ts = first.ts or 0,
                last = #reqs == 1 and ("From " .. (first.name or "someone")) or (#reqs .. " people want to message you") }
        end
        for _, c in ipairs(chats) do
            if #shown < 60 and (c.request == true) == req_mode and matches(c.name, q) then shown[#shown + 1] = c end
        end
        fact.wa_filtered = q ~= ""
        text.wa_list_t = #chats == 0 and (wa_state == "ok" and "Your chats will show up here as they sync" or "Connecting…")
            or "No chat by that name"
    end
    local function keep_in_view()
        if sel < off then off = sel end
        if sel > off + SEEN - 1 then off = sel - SEEN + 1 end
    end

    -- ── the chat: its header, and its messages as rows ──
    local function header()
        local c = nil
        for _, x in ipairs(chats) do if x.jid == open_jid then c = x end end
        fact.wa_open = c ~= nil
        if not c then return end
        text.wa_name = c.name
        text.wa_init = initials(c.name)
        text.wa_pic_path = c.pic or ""
        fact.wa_req = c.request == true
        -- Typing shows as iOS's bubble in the chat; the corner says only what just happened (Copied…).
        fact.wa_typing_in = typing[c.jid] == true
        -- Calling now: the corner says so (answered on the phone; declined from the banner).
        local ring = X.ringing and X.ringing(c.jid)
        text.wa_sub = ring and (ring.video and "📹 Video call…" or "📞 Calling…") or ""
        fact.wa_has_sub = ring ~= nil
    end

    local function has_file(m) return (m.file or "") ~= "" end
    -- One to three emoji and nothing else (spaces aside): drawn large, on no bubble, as iMessage does.
    -- What joins or dresses an emoji (ZWJ sequences, skin tones, variation selectors, tags, a keycap)
    -- does not count as one more; two regional indicators are one flag.
    local function emoji_only(s)
        if s == "" or #s > 80 then return false end
        local ok, n = pcall(function()
            local n, joined, ri = 0, false, false
            for _, cp in utf8.codes(s) do
                if cp == 0x200D then joined = true
                elseif cp == 0xFE0F or cp == 0xFE0E or cp == 0x20E3 or (cp >= 0x1F3FB and cp <= 0x1F3FF) or (cp >= 0xE0020 and cp <= 0xE007F) then
                    -- dresses the one before
                elseif cp == 0x20 then
                    joined, ri = false, false
                elseif cp >= 0x1F1E6 and cp <= 0x1F1FF then
                    if not ri then n += 1 end
                    ri = not ri
                    joined = false
                elseif (cp >= 0x1F000 and cp <= 0x1FAFF) or (cp >= 0x2600 and cp <= 0x27BF) or (cp >= 0x2B00 and cp <= 0x2BFF)
                    or (cp >= 0x2300 and cp <= 0x23FF) or (cp >= 0x2190 and cp <= 0x21FF) or cp == 0xA9 or cp == 0xAE
                    or cp == 0x203C or cp == 0x2049 or cp == 0x2122 or cp == 0x2139 or cp == 0x3030 or cp == 0x303D
                    or cp == 0x3297 or cp == 0x3299 then
                    if not joined then n += 1 end
                    joined, ri = false, false
                else
                    return 0
                end
            end
            return n
        end)
        return ok and n >= 1 and n <= 3
    end
    -- A text with a link in it is drawn as markdown, so the link can be followed (a click: `on("link")`):
    -- everything else escaped (it reads as before), each address shown short —no scheme, no www, cut
    -- at 36— and going to the whole of it.
    local function md_escape(t) return (string.gsub(t, "([%*_`%[%]\\#])", "\\%1")) end
    local function link_label(u)
        local l = string.gsub(string.gsub(u, "^[Hh][Tt][Tt][Pp][Ss]?://", ""), "^www%.", "")
        if #l > 38 then l = string.sub(l, 1, 36) .. "…" end
        return l
    end
    local function linkify(body)
        local out, pos = {}, 1
        while true do
            local a, b = string.find(body, "[Hh][Tt][Tt][Pp][Ss]?://[^%s<>\"']+", pos)
            if not a then break end
            local u = string.sub(body, a, b)
            local trail = string.match(u, "[%.,;:!%?%)%]}'\"]+$") or ""
            u = string.sub(u, 1, #u - #trail)
            out[#out + 1] = md_escape(string.sub(body, pos, a - 1))
            out[#out + 1] = "[" .. md_escape(link_label(u)) .. "](" .. u .. ")"
            out[#out + 1] = md_escape(trail)
            pos = b + 1
        end
        if pos == 1 then return nil end
        out[#out + 1] = md_escape(string.sub(body, pos))
        return table.concat(out)
    end
    -- Pictures sent one after another, as WhatsApp's album: two side by side, three as one wide
    -- over two, four and more a square of four, "+N" on the last. Each tile's picture is cut to fill
    -- it: its canvas is square with the picture fitted inside, so the square is drawn at `s`.
    local ALBUM_W, ALBUM_GAP = 280, 3
    local function album_size(n)
        return ALBUM_W, n == 2 and 186 or ALBUM_W
    end
    local function album(stack)
        local n = #stack
        local W, H = album_size(n)
        local half = (W - ALBUM_GAP) / 2
        local boxes
        if n == 2 then
            boxes = { { 0, 0, half, H }, { half + ALBUM_GAP, 0, half, H } }
        elseif n == 3 then
            local top = 150
            boxes = { { 0, 0, W, top }, { 0, top + ALBUM_GAP, half, H - top - ALBUM_GAP }, { half + ALBUM_GAP, top + ALBUM_GAP, half, H - top - ALBUM_GAP } }
        else
            boxes = { { 0, 0, half, half }, { half + ALBUM_GAP, 0, half, half }, { 0, half + ALBUM_GAP, half, half }, { half + ALBUM_GAP, half + ALBUM_GAP, half, half } }
        end
        local tiles = {}
        for k, b in ipairs(boxes) do
            local m = stack[k]
            local w, h = m.w or 0, m.h or 0
            if w <= 0 or h <= 0 then w, h = 4, 3 end
            local a = w / h
            local L = X.ld[m.id]
            local more = (k == 4 and n > 4) and ("+" .. (n - 3)) or ""
            tiles[k] = {
                pic = m.pic or "", x = b[1], y = b[2], w = b[3], h = b[4],
                s = math.max(b[3] / math.min(1, a), b[4] * math.max(1, a)),
                video = m.kind == "video", more = more, has_more = more ~= "",
                ld = L ~= nil and os.time() - L.at < 90, lp = L and L.p or 0,
                full = m.file or "",
            }
        end
        return tiles
    end
    -- A card's fields (helper rich.go: a place, a contact, a poll, an event, a document, an invitation),
    -- the same few for every kind (island.plm WaMsg's card); nil when the message is not one.
    X.card_fields = function(m)
        local c = type(m.card) == "table" and m.card or nil
        if not c then return nil end
        local f = { rc = 0, rcol = 0, r1 = "", r2 = "", r3 = "", rb = "", rd = "", rpic = "", rth = "", rts = 40,
            rlive = false, rx = false, pmulti = false, rbt = "", rbt2 = "", opts = {}, note = c.note or "" }
        if c.k == "loc" then
            f.rc, f.rpic, f.rlive = 1, c.map or "", c.live == true
            f.r1 = (c.name or "") ~= "" and c.name or (f.rlive and "Live location" or "Location")
            f.r2 = (c.addr or "") ~= "" and c.addr or (c.where or "")
            f.r3 = "Open in Maps"
        elseif c.k == "contact" then
            f.rc = 2
            f.r1 = (c.name or "") ~= "" and c.name or "Contact"
            f.r2 = c.tel or ""
            f.r3 = (tonumber(c.more) or 0) > 0 and ("and " .. c.more .. " more") or (c.org or "")
            f.rb, f.rth = initials(f.r1), c.pic or ""
            if (c.jid or "") ~= "" then
                f.rbt, f.rbt2 = "Message", f.r2 ~= "" and "Copy Number" or ""
            elseif f.r2 ~= "" then
                f.rbt = "Copy Number"
            end
        elseif c.k == "poll" then
            f.rc, f.r1, f.pmulti = 3, c.q or "", c.multi == true
            f.r2 = f.pmulti and "Select one or more" or "Select one"
            local voters, all = tonumber(c.voters) or 0, c.opts or {}
            for k, o in ipairs(all) do
                if k > 6 then break end   -- (the scene has room for six; WhatsApp allows twelve)
                local n = tonumber(o.n) or 0
                f.opts[k] = { t = o.t or "", n = n > 0 and tostring(n) or "", f = voters > 0 and n / voters or 0, on = o.on == true }
            end
            f.r3 = (voters == 0 and "No votes yet" or voters == 1 and "1 vote" or (voters .. " votes"))
                .. (#all > 6 and (" · " .. (#all - 6) .. " more on your phone") or "")
        elseif c.k == "event" then
            f.rc, f.rb, f.rd, f.rx = 4, c.mon or "", c.day or "", c.cancel == true
            f.r1, f.r2 = (c.name or "") ~= "" and c.name or "Event", c.when or ""
            f.r3 = f.rx and "Cancelled" or (c.place or "")
        elseif c.k == "doc" then
            f.rc, f.r1, f.r2, f.rb, f.rth = 5, c.name or "Document", c.meta or "", c.ext or "", c.pic or ""
            local ext = c.ext or ""
            f.rcol = (ext == "PDF") and 1 or (ext == "DOC" or ext == "DOCX" or ext == "ODT" or ext == "RTF" or ext == "TXT") and 2
                or (ext == "XLS" or ext == "XLSX" or ext == "CSV" or ext == "ODS") and 3 or (ext == "PPT" or ext == "PPTX" or ext == "KEY" or ext == "ODP") and 4 or 0
            -- Its first page fills the 40×48 page, cut (the canvas is square: drawn as big as covers it).
            local pw, ph = tonumber(c.pw) or 0, tonumber(c.ph) or 0
            if pw <= 0 or ph <= 0 then pw, ph = 3, 4 end
            local a = pw / ph
            f.rts = math.max(40 / math.min(1, a), 48 * math.max(1, a))
        elseif c.k == "invite" then
            f.rc, f.r1, f.rth = 6, (c.name or "") ~= "" and c.name or "Group", c.pic or ""
            f.r2 = c.expired and "This invitation has expired" or "WhatsApp group invitation"
            f.rb, f.rx = initials(f.r1), c.expired == true
            if not c.expired then f.rbt = "Join Group" end
        end
        if f.rc == 0 then return nil end
        f.has_r2, f.has_r3, f.has_rpic, f.has_rth = f.r2 ~= "", f.r3 ~= "", f.rpic ~= "", f.rth ~= ""
        f.has_rbt, f.has_rbt2 = f.rbt ~= "", f.rbt2 ~= ""
        return f
    end
    X.no_card = { rc = 0, rcol = 0, r1 = "", r2 = "", has_r2 = false, r3 = "", has_r3 = false, rb = "", rd = "", rpic = "", has_rpic = false,
        rth = "", has_rth = false, rts = 40, rlive = false, rx = false, pmulti = false, rbt = "", has_rbt = false, rbt2 = "", has_rbt2 = false, opts = {} }

    -- `grp`: the chat is a group, so what others say goes beside their face (on the last of a run), as iMessage.
    -- A reel, post or story sent from Instagram (the helper's `share`): a card of its own. Its cover
    -- 236 wide; a reel or story standing (cut to at most 9:13, as the app's shares are), a post as it is.
    local SHARE_W = 236
    local function share_size(m, sh)
        local h
        if sh.kind == "reel" or sh.kind == "story" then
            h = math.floor(SHARE_W * 13 / 9)
        else
            local w0, h0 = tonumber(m.w) or 0, tonumber(m.h) or 0
            h = (w0 > 0 and h0 > 0) and math.floor(SHARE_W * h0 / w0) or SHARE_W
        end
        return SHARE_W, math.max(150, math.min(h, 340))
    end
    local function row_of(m, img, from, tail, stack, grp)
        local dw, dh = 0, 0
        local sh = type(m.share) == "table" and m.share or nil
        if sh then
            img, stack = false, nil
            dw, dh = share_size(m, sh)
        end
        if stack and #stack > 1 then
            dw, dh = album_size(#stack)
        elseif img then
            local w, h = m.w or 0, m.h or 0
            if w <= 0 or h <= 0 then w, h = (m.kind == "sticker" and 1 or 4), (m.kind == "sticker" and 1 or 3) end
            local s = math.min(280 / w, 280 / h)
            dw, dh = math.max(96, math.floor(w * s)), math.max(64, math.floor(h * s))
            if m.kind == "sticker" then dw, dh = math.min(dw, 160), math.min(dh, 160) end
        end
        local body = m.text or ""
        local file = false
        if m.kind == "audio" then body = "▶  " .. body; file = true
        elseif m.kind == "doc" then body = "📄  " .. (string.match(body, "^[^\n]*") or ""); file = true
        elseif m.kind == "video" and not img then body = "🎥  Video" .. (body ~= "" and (" · " .. body) or ""); file = true
        elseif m.kind == "image" and not img then body = "📷  Photo" .. (body ~= "" and (" · " .. body) or ""); file = true
        elseif m.kind == "sticker" then body = img and "" or "Sticker"
        elseif m.kind == "waiting" then body = "Waiting for this message"
        elseif m.kind == "deleted" then body = m.me and "You deleted this message" or "This message was deleted"
        elseif m.kind == "viewonce" then body = string.gsub(body, " · open it on your phone$", "")
        elseif m.kind == "unsupported" then body = "Open WhatsApp on your phone to see this message"
        end
        -- A card: it says what it is itself; only what was written with it (a caption) goes under it.
        local card = X.card_fields(m)
        if card then body, file = card.note, false end
        -- A share says what it is itself; only what they wrote with it (a reply to a story) is a bubble under it.
        if sh then body, file = sh.note or "", false end
        -- Standing in for a message: drawn as an empty outline, not a bubble of words.
        local ghost = m.kind == "deleted" or m.kind == "waiting" or m.kind == "viewonce" or m.kind == "unsupported"
        local md = (m.kind == "text" and not ghost) and linkify(body) or nil
        -- Someone named in it (the helper turned "@2645…" into "@Kath"): in bold, as WhatsApp marks them.
        if not ghost and m.kind ~= "audio" and m.kind ~= "doc" and type(m.ments) == "table" and #m.ments > 0 then
            md = md or md_escape(body)
            -- The longest first: "@Kath" is not marked again inside "**@Kathy**".
            local seen, list = {}, {}
            for _, who in ipairs(m.ments) do
                if not seen[who] then seen[who] = true; list[#list + 1] = who end
            end
            table.sort(list, function(x, y) return #x > #y end)
            for _, who in ipairs(list) do
                local e = md_escape(who)
                local a, b = string.find(md, e, 1, true)
                local done = {}
                while a do
                    local before = string.sub(md, 1, a - 1)
                    local marked = string.sub(before, -2) == "**" or #done > 0 and a == 1 and string.sub(done[#done], -2) == "**"
                    done[#done + 1] = before .. (marked and e or ("**" .. e .. "**"))
                    md = string.sub(md, b + 1)
                    a, b = string.find(md, e, 1, true)
                end
                md = table.concat(done) .. md
            end
        end
        -- Its link's card (the helper's: the one it came with, or one made from the page).
        local lw, lh = tonumber(m.lw) or 0, tonumber(m.lh) or 0
        local has_lp = md ~= nil and ((m.ltitle or "") ~= "" or (m.lpic or "") ~= "")
        local n = utf8.len(body)
        local react = m.react or ""
        local out = {
            text = body, has_text = body ~= "", me = m.me,
            -- A voice note: drawn as one (play, its waveform, its length), not as a file's line.
            voice = m.kind == "audio", vwave = m.wave or "", has_vwave = (m.wave or "") ~= "",
            vbars = tonumber(m.bars) or 34,   -- its bars: more the longer it is (helper voice.go barsFor)
            vsecs = (tonumber(m.secs) or 0) > 0 and tonumber(m.secs) or (function()
                local mm, ss = string.match(m.text or "", "(%d+):(%d%d)%s*$")
                return mm and (tonumber(mm) * 60 + tonumber(ss)) or 0
            end)(),
            vtime = (tonumber(m.secs) or 0) > 0 and string.format("%d:%02d", tonumber(m.secs) // 60, tonumber(m.secs) % 60)
                or (string.match(m.text or "", "(%d+:%d%d)%s*$") or ""),   -- an older helper's row: the length from its words
            md = md or "", has_link = md ~= nil,
            has_lp = has_lp, ltitle = m.ltitle or "", has_ltitle = (m.ltitle or "") ~= "",
            ldesc = m.ldesc or "", has_ldesc = (m.ldesc or "") ~= "", lsite = m.lsite or "",
            lpic = m.lpic or "", has_lpic = (m.lpic or "") ~= "",
            -- A wide picture is a banner over the card (lr: its height to its width), else a square beside it.
            lbig = lw >= 300 and lw >= lh * 1.3, lr = lw > 0 and lh / lw or 0.5,
            long = n == nil or n > 50 or string.find(body, "\n", 1, true) ~= nil,
            from = from, has_from = from ~= "", clock = os.date("%H:%M", m.ts), tail = tail,
            jumbo = m.kind == "text" and (m.qtext or "") == "" and not ghost and emoji_only(body),
            react = react, has_react = react ~= "", edited = m.edited == true,
            rmine = (m.mine or "") ~= "",   -- one of the reactions is ours: its bead is blue
            -- What its menu offers besides the rest.
            can_edit = m.me and m.kind == "text" and string.sub(m.id, 1, 4) ~= "tmp-" and os.time() - m.ts < S.edit_mins * 60,
            can_save = string.sub(m.id, 1, 4) ~= "tmp-" and (m.kind == "image" or m.kind == "video" or m.kind == "sticker" or m.kind == "audio" or m.kind == "doc"),
            faint = m.failed == true, ghost = ghost,
            -- In a group, theirs sit beside a column for faces; the last of a run shows whose.
            grp = grp == true and not m.me, has_face = grp == true and not m.me and tail,
            face = (grp and not m.me and tail) and (m.spic or "") or "", finit = initials(m.from or ""),
            -- Its symbol (pages: island.plm `ic_g_*`): 1 on its way, 2 view once, 3 on the phone, 4 deleted.
            gi = ({ waiting = 1, viewonce = 2, unsupported = 3, deleted = 4 })[m.kind] or 0, img = img,
            -- On its way: its blurred small picture shows, and a ring fills as it comes (one not heard
            -- of for a minute and a half —the phone asked to send it again, and silent— is not shown as coming).
            ld = img and m.kind ~= "sticker" and X.ld[m.id] ~= nil and os.time() - X.ld[m.id].at < 90,
            lp = X.ld[m.id] and X.ld[m.id].p or 0, sticker = m.kind == "sticker", pic = img and (m.pic or "") or "", dw = dw, dh = dh, file = file,
            video = img and m.kind == "video",
            has_q = (m.qtext or "") ~= "", qfrom = m.qfrom or "", qtext = m.qtext or "",
            -- Whose the quoted one was (its ghost takes that side's colour).
            qme = m.qfrom == "You",
            -- Answering a link with a card: its title and site in the quote, not the address.
            has_qlt = (m.qltitle or "") ~= "", qltitle = m.qltitle or "", qlsite = m.qlsite or "",
            qpic = m.qpic or "", has_qpic = (m.qpic or "") ~= "",
            -- With its picture showing, "📷 Photo" says nothing more: only a caption stays.
            has_qtext = (m.qtext or "") ~= "" and not ((m.qpic or "") ~= "" and (m.qtext == "📷 Photo" or m.qtext == "🎥 Video" or m.qtext == "Sticker")),
            -- Pictures sent one after another: one stack, the next two peeking out behind the first.
            stack = stack and #stack or 1, tiles = stack and album(stack) or {},
            -- What dragging it out gives: the file itself, once it is here whole.
            full = m.file or "",
            -- A share (Instagram): whose, what, what they wrote, and why it came ("Replied to your story").
            share = sh ~= nil,
            sh_kind = sh and (({ reel = "Reel", post = "Post", story = "Story" })[sh.kind] or "Post") or "",
            sh_owner = sh and (sh.owner or "") ~= "" and sh.owner or "",
            sh_face = sh and sh.face or "",
            sh_cap = sh and sh.caption or "", has_sh_cap = sh ~= nil and (sh.caption or "") ~= "",
            sh_eye = sh and sh.eye or "", has_sh_eye = sh ~= nil and (sh.eye or "") ~= "",
            sh_dur = sh and (tonumber(sh.secs) or 0) > 0 and string.format("%d:%02d", sh.secs // 60, sh.secs % 60) or "",
            has_sh_dur = sh ~= nil and (tonumber(sh.secs) or 0) > 0,
            sh_vid = sh ~= nil and m.kind == "video",
            sh_pic = sh and (m.pic or "") or "",
            -- Its cover is drawn on a square canvas, fitted: drawn this big, it covers the card edge to edge.
            sh_side = sh and (function()
                local w0, h0 = tonumber(m.w) or 0, tonumber(m.h) or 0
                if w0 <= 0 or h0 <= 0 then w0, h0 = 9, 16 end
                local a = w0 / h0
                if a < 1 then return math.max(dh, dw / a) end
                return math.max(dw, dh * a)
            end)() or 0,
        }
        if sh then
            out.ld = X.ld[m.id] ~= nil and os.time() - X.ld[m.id].at < 90
        end
        for k, v in pairs(card or X.no_card) do
            if k ~= "note" then out[k] = v end
        end
        return out
    end

    -- A chat opening (or every row moving to another message: older ones put in above): its rows take their heights at once while their words are measured,
    -- and only then on their springs (which slide a new message in).
    local snap_n = 0
    local function snap()
        snap_n += 1
        local n = snap_n
        fact.wa_snap = true
        after(350, function() if snap_n == n then fact.wa_snap = false end end)
    end

    -- Every row from `start` on. Rows already there come out the same, so only a
    -- message that changed (or one more at the end) reaches the renderer.
    local function msgs_show()
        -- Every picture is drawn as one: the renderer only gives atlas room to those in sight
        -- (a cap of the newest 14 here turned every older one into a "📷 Photo" line).
        local drawn = {}
        for i = #msgs, start, -1 do
            local m = msgs[i]
            if (m.kind == "image" or m.kind == "sticker" or m.kind == "video") and ((m.pic or "") ~= "" or m.kind ~= "sticker") then
                drawn[i] = true
            end
        end
        local rows = {}
        rows_of = {}
        -- A run: messages from the same side (and person) within three minutes, on the same day.
        local function same_run(a, b)
            return a and b and a.kind ~= "call" and b.kind ~= "call" and a.me == b.me and (a.from or "") == (b.from or "") and math.abs(b.ts - a.ts) < 180
                and os.date("%Y%m%d", a.ts) == os.date("%Y%m%d", b.ts)
        end
        local last_me = nil
        for i = #msgs, start, -1 do
            if msgs[i].me and msgs[i].kind ~= "call" then last_me = i; break end
        end
        local last_day = nil
        stack_of = {}
        -- A picture or video with nothing written on it, and not an answer: one that can join a stack.
        local function stacks(m)
            return m and (m.kind == "image" or m.kind == "video") and (m.text or "") == "" and (m.qtext or "") == ""
                and string.sub(m.id, 1, 4) ~= "tmp-"
        end
        local skip_to = 0
        for i = start, #msgs do
            if i <= skip_to then continue end
            local m = msgs[i]
            local d = os.date("%Y%m%d", m.ts)
            if d ~= last_day then
                last_day = d
                rows[#rows + 1] = { text = day_of(m.ts), time = os.date("%H:%M", m.ts), day = true }
                rows_of[#rows] = false
            end
            -- A call: a quiet line across the chat, as the day's, not a bubble.
            if m.kind == "call" then
                local video = string.find(m.text or "", "ideo call", 1, true) ~= nil
                rows[#rows + 1] = { text = (video and "📹  " or "📞  ") .. (m.text or "Call"), time = os.date("%H:%M", m.ts), day = true }
                rows_of[#rows] = false
                continue
            end
            local first = not same_run(msgs[i - 1], m) or i == start
            local from = (first and not m.me and (m.from or "") ~= "") and m.from or ""
            local stack, last = nil, i
            if drawn[i] and stacks(m) then
                while last < #msgs and stacks(msgs[last + 1]) and same_run(msgs[last], msgs[last + 1]) do last += 1 end
                if last > i then
                    stack = {}
                    for k = i, last do stack[#stack + 1] = msgs[k] end
                    skip_to = last
                end
            end
            local r = row_of(m, drawn[i] == true, from, not same_run(msgs[last], msgs[last + 1]), stack,
                open_jid ~= nil and string.sub(open_jid, -5) == "@g.us")
            -- Under the last one sent, as iMessage says it.
            if last_me and last_me >= i and last_me <= last then
                m = msgs[last_me]
                r.status = m.failed and "Not delivered" or (m.st >= 3 and "Read" or (m.st == 2 and "Delivered" or (m.st == 1 and "Sent" or "Sending…")))
                -- In a group (Instagram): who has seen it, by name.
                if not m.failed and (m.seenby or "") ~= "" then r.status = "Seen by " .. m.seenby end
                r.has_status = true
                r.tail = true
            end
            rows[#rows + 1] = r
            rows_of[#rows] = msgs[i]
            stack_of[#rows] = stack
        end
        -- A long live conversation: past the cap, the oldest go (the rows shift, once in a long while).
        if #rows > MAXROWS then
            start = math.min(#msgs, start + MORE)
            snap()
            local was_rows = #rows
            msgs_show()
            if fact.wa_cur >= 0 then
                local c = fact.wa_cur - (was_rows - nrows)
                fact.wa_cur = c >= 0 and c or -1
            end
            return
        end
        nrows = #rows
        model.wam = rows
        if X.voice_rows then X.voice_rows() end
    end

    local function read_soon(jid)
        after(900, function()
            if looking() and open_jid == jid then
                for _, c in ipairs(chats) do
                    if c.jid == jid and c.unread > 0 then
                        c.unread = 0
                        send({ op = "read", jid = jid })
                        list_show()
                    end
                end
            end
        end)
    end

    local quote = nil         -- the message being answered (r)
    local editing = nil       -- …or one of ours being written again (c)
    local function unquote()
        quote = nil
        if editing then
            editing = nil
            text.wa_in = ""
            fact.wa_has_in = false
        end
        fact.wa_quote = false
    end

    local att_clear   -- (below) files waiting are for the chat they were put in

    local function open_chat(jid)
        if jid ~= open_jid and att_clear then att_clear() end
        snap()
        fact.wa_cur = -1
        unquote()
        if jid ~= open_jid and X.leave then X.leave() end
        detached = false
        fact.wa_detached = false
        open_jid = jid
        cache[jid] = cache[jid] or {}
        msgs = cache[jid]
        start = math.max(1, #msgs - FIRST + 1)
        loading = false
        msgs_show()
        fact.wa_seq = fact.wa_seq + 1
        text.wa_in = ""
        fact.wa_has_in = false
        send({ op = "open", jid = jid })
    end

    local function choose(i)
        -- The requests' row: nothing opens beside it (Enter, l or a press goes into the requests).
        local c0 = shown[math.clamp(i, 0, math.max(0, #shown - 1)) + 1]
        if c0 and c0.jid == "#requests" then
            sel = math.clamp(i, 0, #shown - 1)
            fact.wa_sel = sel
            keep_in_view()
            list_show()
            open_jid = nil
            fact.wa_open = false
            model.wam = {}
            return
        end
        if #shown == 0 then
            open_jid = nil
            fact.wa_open = false
            model.wam = {}
            return
        end
        sel = math.clamp(i, 0, #shown - 1)
        fact.wa_sel = sel
        keep_in_view()
        list_show()
        local c = shown[sel + 1]
        if c.jid ~= open_jid then open_chat(c.jid) end
        header()
        if c.unread > 0 then read_soon(c.jid) end
    end

    local function set_here(on)
        if on ~= here and wa_state == "ok" then
            here = on
            send({ op = "here", on = on })
        end
    end

    local function show_state(s, msg)
        wa_state = s
        fact.wa_state = s
        fact.wa_linked = s ~= "pair" and s ~= "qr"
        text.wa_msg = msg or ""
        if s == "pair" and looking() and not paired_asked then
            paired_asked = true
            send({ op = "pair" })
        end
        filter()
        list_show()
    end

    -- Something came in while it was not looked at: the pill grows into its banner.
    local function announce(d)
        if (fact.expanded and fact.panel == "notes") or fact.dnd or d.muted then return end
        if (d.msg.ts or 0) < os.time() - 120 then return end   -- what queued up while offline is not news
        if fact.banner and S.note() and S.note().call then return end   -- a call ringing keeps its banner
        local c = nil
        for _, x in ipairs(chats) do if x.jid == d.jid then c = x end end
        local body = d.msg.text or ""
        if body == "" then body = ({ image = "📷 Photo", video = "🎥 Video", sticker = "Sticker" })[d.msg.kind] or "" end
        if d.msg.kind == "call" then body = "📞 " .. body end
        show_banner({
            wa = true, jid = d.jid, id = -1, app = S.name, icon = ICON,
            image = c and c.pic or "", title = d.name ~= "" and d.name or (c and c.name or S.name), body = body,
            actions = { { key = "reply", label = "Reply" }, { key = "read", label = "Mark as Read" } },
        })
    end

    local function open_file(path, kind)
        if kind == "voice" then
            if X.voice_came then X.voice_came(path) end
        elseif kind == "audio" then
            if player then kill(player); player = nil end
            -- Without the user's mpv config: its scripts (uosc…) hung a player started from here, silent.
            player = spawn("mpv", { "--no-config", "--no-video", "--really-quiet", "--no-input-terminal", path }, function() end, function() player = nil end)
        else
            run("xdg-open", { path }, nil, { output = false })
            fact.app = "none"
        end
    end

    -- One message more, or one changed (delivered, read, an edit, the real one for the one sent).
    local function put(jid, m, tmp)
        local list = cache[jid]
        if not list then return end
        local key = tmp ~= nil and tmp ~= "" and tmp or m.id
        for i = #list, 1, -1 do
            if list[i].id == key or list[i].id == m.id then
                list[i] = m
                -- The one sent, confirmed after a reload already brought it from the store: once.
                for j = i - 1, 1, -1 do if list[j].id == m.id then table.remove(list, j) end end
                return false
            end
        end
        -- Not among those loaded. Only the newest is "one more at the bottom": a change to an older
        -- one (a reaction, an edit, a tick, the real one for a "waiting") used to land there too, so
        -- an old picture showed as just received, and twice once scrolling up loaded it in its place.
        local ts, last = m.ts or 0, list[#list]
        if not last or ts >= (last.ts or 0) or string.sub(m.id, 1, 4) == "tmp-" then
            list[#list + 1] = m
            return true
        end
        -- Further back than the chat has loaded: the store gives it in its place on scrolling up.
        if ts < (list[1].ts or 0) and not done_back[jid] then return false end
        for i = #list, 1, -1 do
            if (list[i].ts or 0) <= ts then table.insert(list, i + 1, m); return false end
        end
        table.insert(list, 1, m)
        return false
    end

    local function heard(line)
        local ok, d = pcall(json.decode, line or "")
        if not ok or type(d) ~= "table" then return end
        if d.t == "state" then
            if d.state == "qr" and d.qr then text.wa_qr_path = d.qr end
            show_state(d.state, d.msg)
            if d.state == "ok" and looking() then here = false; set_here(true) end
        elseif d.t == "chats" then
            chats = d.chats or {}
            unread_all = d.unread or 0
            filter()
            -- The chosen one stays chosen where it went (a new message takes its chat to the top).
            local found = false
            if open_jid then
                for i, c in ipairs(shown) do
                    if c.jid == open_jid then sel = i - 1; found = true end
                end
            end
            if found then
                fact.wa_sel = sel
                if looking() then keep_in_view() end
                list_show()
                header()
            else
                -- Not onto the requests' row by itself (nothing opens beside it): the newest chat under it.
                if sel == 0 and shown[1] and shown[1].jid == "#requests" and #shown > 1 then sel = 1 end
                choose(sel)       -- also the first time: the newest chat ready before the view is opened
            end
        elseif d.t == "msgs" then
            -- What the helper keeps can be newer than the cache (messages sent from the phone).
            local had = cache[d.jid]
            cache[d.jid] = d.msgs or {}
            if had then
                for _, m in ipairs(had) do
                    if string.sub(m.id, 1, 4) == "tmp-" then put(d.jid, m) end   -- still on its way
                end
            end
            if d.jid == open_jid and not detached then
                local was = #msgs
                msgs = cache[d.jid]
                -- Caught up after being away: the newest, at once, at the bottom (not every row sliding).
                local caught = resync == d.jid
                resync = nil
                if was == 0 or #msgs < start or caught then start = math.max(1, #msgs - FIRST + 1) end
                if caught then snap(); fact.wa_cur = -1 end
                msgs_show()
                if was == 0 then snap() end
                if caught then fact.wa_seq = fact.wa_seq + 1 end
            end
        elseif d.t == "older" then
            loading = false
            local older = d.msgs or {}
            if #older < 60 then done_back[d.jid] = true end
            if d.jid == open_jid and #older > 0 then
                local was_rows = nrows
                local list = {}
                for _, m in ipairs(older) do list[#list + 1] = m end
                for _, m in ipairs(msgs) do list[#list + 1] = m end
                start = start + #older
                if not detached then cache[d.jid] = list end
                msgs = list
                start = math.max(1, start - MORE)
                snap()
                msgs_show()
                if fact.wa_cur >= 0 then fact.wa_cur = fact.wa_cur + nrows - was_rows end
            end
        elseif d.t == "msg" then
            local more = put(d.jid, d.msg, d.tmp)
            if d.jid == open_jid and detached then
                -- Far back: only what is in sight changes (a reaction, an edit); a new one waits below.
                for i, x in ipairs(msgs) do if x.id == d.msg.id then msgs[i] = d.msg end end
                msgs_show()
                if more then toast("New message below · G") end
            elseif d.jid == open_jid then
                msgs = cache[d.jid] or msgs
                msgs_show()
                -- One more at the bottom: the chat follows it down if it was there (or it is ours).
                if more then
                    if d.msg.me then fact.wa_mine = fact.wa_mine + 1 else fact.wa_tail = fact.wa_tail + 1 end
                end
                if d.live and not d.msg.me then read_soon(d.jid) end
            end
            if d.live and not d.msg.me and not (looking() and open_jid == d.jid) then announce(d) end
            if typing[d.jid] and not d.msg.me then typing[d.jid] = nil; list_show(); header() end
        elseif d.t == "prog" then
            -- A picture coming: its ring, redrawn a few times a second however often the helper says.
            X.ld[d.id] = { p = tonumber(d.p) or 0, at = os.time() }
            if X.sv_prog then X.sv_prog(d) end
            if d.jid == open_jid and not X.ld_due then
                X.ld_due = true
                after(150, function()
                    X.ld_due = false
                    if open_jid == d.jid then msgs_show() end
                end)
            end
        elseif d.t == "media" then
            X.ld[d.id] = nil
            local list = cache[d.jid]
            local function take(m)
                if m.id ~= d.id then return end
                m.media, m.pic, m.file = d.path, d.pic or m.pic, d.file or d.path
            end
            if list and (d.path or "") ~= "" then
                for _, m in ipairs(list) do take(m) end
                for _, m in ipairs(msgs) do take(m) end
            end
            if X.media then X.media(d) end
            if d.jid == open_jid then msgs_show() end
            if X.ql_strip then X.ql_strip() end   -- an album's strip: that picture whole now
            if ql_id == d.id then
                if (d.path or "") ~= "" then
                    if X.ql_came then X.ql_came(d) end
                else
                    text.wa_ql_cap = d.msg or "Couldn't download it"
                end
            end
            if want_open[d.id] then
                local kind = want_open[d.id]
                want_open[d.id] = nil
                if (d.path or "") ~= "" then open_file(d.path, kind) end
            end
        elseif d.t == "sync" then
            -- Catching up: how far along (an estimate: never full before it is done), then the open
            -- chat again, whole, and a moment of "Up to date".
            sync_n += 1
            local n = sync_n
            if d.on then
                local total = math.max(1, d.total or 1)
                fact.wa_sync_p = math.min(0.96, (d.done or 0) / total)
                text.wa_sync_t = "Updating…"
                fact.wa_sync_show = true
            else
                fact.wa_sync_p = 1
                text.wa_sync_t = "Up to date"
                if open_jid then
                    resync = open_jid
                    send({ op = "open", jid = open_jid })
                end
                after(1600, function()
                    if sync_n == n then fact.wa_sync_show = false end
                end)
                after(1900, function()
                    if sync_n == n then fact.wa_sync_p = 0 end
                end)
            end
        elseif d.t == "call" then
            if X.call then X.call(d) end
        elseif d.t == "linkpv" then
            -- A link's card, made after its message was shown: every copy of that message takes it.
            local function take(m)
                if m.id ~= d.id then return end
                m.ltitle, m.ldesc, m.lsite, m.lpic, m.lw, m.lh, m.lurl = d.ltitle, d.ldesc, d.lsite, d.lpic, d.lw, d.lh, d.lurl
            end
            for _, m in ipairs(cache[d.jid] or {}) do take(m) end
            for _, m in ipairs(msgs) do take(m) end
            if d.jid == open_jid then msgs_show() end
        elseif d.t == "face" then
            -- Someone's face, come late: every row of theirs kept here takes it.
            local any = false
            for _, list in pairs(cache) do
                for _, m in ipairs(list) do if m.sjid == d.jid then m.spic = d.path; any = true end end
            end
            for _, m in ipairs(msgs) do if m.sjid == d.jid then m.spic = d.path; any = true end end
            if any and open_jid then msgs_show() end
        elseif d.t == "typing" then
            if (typing[d.jid] == true) ~= (d.on == true) then
                typing[d.jid] = d.on or nil
                if d.on then after(9000, function() if typing[d.jid] then typing[d.jid] = nil; list_show(); header() end end) end
                list_show()
                if d.jid == open_jid then header() end
            end
        elseif d.t == "gone" then
            for _, list in ipairs({ cache[d.jid] or {}, d.jid == open_jid and msgs or {} }) do
                for i = #list, 1, -1 do if list[i].id == d.id then table.remove(list, i) end end
            end
            if d.jid == open_jid then
                snap()
                msgs_show()
                if X.gone then X.gone() end
            end
        elseif d.t == "saved" then
            if X.saved then X.saved(d) end
        elseif d.t == "saving" then
            if X.saving then X.saving(d) end
        elseif X[d.t] then
            X[d.t](d)       -- found, around, gallery
        elseif d.t == "done" then
            if d.op ~= "send" then
                if (d.msg or "") ~= "" then toast(d.msg) end
            elseif not d.ok then
                local list = cache[d.jid]
                if list then
                    for _, m in ipairs(list) do if m.id == d.tmp then m.failed = true end end
                end
                if d.jid == open_jid then msgs_show() end
            end
        end
    end

    local function start_helper()
        run("test", { "-x", WA }, function(_, code)
            if code ~= 0 then
                show_state("offline", "Build the helper first (scripts/whatsapp)")
                text.wa_list_t = "The WhatsApp helper isn't built yet"
                return
            end
            helper = spawn(WA, {}, heard, function()
                helper = nil
                here = false
                after(wa_state == "pair" and 3000 or 30000, start_helper)   -- logged out: back at once, to be linked again
                show_state("offline", "Can't reach WhatsApp")
            end, { stdin = "open" })
            -- A helper (re)started may have changed what it keeps (a new build that reads old messages
            -- anew): what was cached here is forgotten, and the open chat asked for again.
            cache = {}
            if open_jid then
                resync = open_jid
                send({ op = "open", jid = open_jid })
            end
        end)
    end
    start_helper()

    -- ── the command line (:), as Vim's ──
    -- Each command: its names (the first is the one shown), what it takes, what it does, and how. A
    -- command answers nothing when done (the line closes), or a few words to show (it stays open).
    -- More are a line each.
    ;(function()
        local function go_chat(q)
            if q == "" then return "Which chat?" end
            local best = nil
            for _, c in ipairs(chats) do
                if matches(c.name, q) then best = c; break end
            end
            if not best then return "No chat called \u{201C}" .. q .. "\u{201D}" end
            text.wa_find = ""
            fact.wa_search = false
            filter()
            local k = nil
            for i, c in ipairs(shown) do if c.jid == best.jid then k = i - 1 end end
            if k then choose(k) else open_chat(best.jid); header() end
            fact.wa_focus = true
            fact.wa_typing = true
        end
        local function need_chat() if not open_jid then return "Open a chat first" end end
        local CMDS = {
            { names = { "q", "quit", "close" }, desc = "Close WhatsApp", run = function() fact.app = "none" end },
            { names = { "chat", "open" }, args = "name", desc = "Open a chat by its name", run = go_chat },
            { names = { "search", "find" }, args = "words", desc = "Search this chat", run = function(a)
                if need_chat() then return need_chat() end
                if a == "" then return "Search for what?" end
                X.search(a)
            end },
            { names = { "times" }, desc = "Every message's time, out or away (t)", run = function() fact.wa_times = not fact.wa_times end },
            { names = { "fold" }, desc = "Fold the chat list into faces, or back (s)", run = function() fact.wa_rail = not fact.wa_rail end },
            { names = { "media", "photos" }, desc = "This chat's photos and videos", run = function()
                if need_chat() then return need_chat() end
                X.gal("media")
            end },
            { names = { "files" }, desc = "This chat's files", run = function()
                if need_chat() then return need_chat() end
                X.gal("files")
            end },
            { names = { "top" }, desc = "The oldest message here", run = function()
                if need_chat() then return need_chat() end
                fact.wa_typing = false; fact.wa_focus = true; emit("wa_first")
            end },
            { names = { "bottom", "newest" }, desc = "The newest message", run = function()
                if need_chat() then return need_chat() end
                fact.wa_typing = false; fact.wa_focus = true; emit("wa_last")
            end },
            { names = { "sync", "refresh" }, desc = "Catch up with the phone now (also R)", run = function()
                emit("wa_sync")
            end },
            { names = { "help" }, desc = "Every command (this list)", run = function() return "" end },
        }
        local fits = {}
        local function parse()
            local w, rest = string.match(text.wa_cmd_in or "", "^%s*:?(%S*)%s*(.-)%s*$")
            return string.lower(w or ""), rest or ""
        end
        local function show()
            local w = parse()
            fits = {}
            for _, c in ipairs(CMDS) do
                local hit = w == ""
                for _, n in ipairs(c.names) do if string.sub(n, 1, #w) == w then hit = true end end
                if hit then fits[#fits + 1] = c end
            end
            local recs = {}
            for i, c in ipairs(fits) do
                if i > 10 then break end
                recs[i] = { name = ":" .. c.names[1] .. (c.args and (" \u{2039}" .. c.args .. "\u{203A}") or ""), desc = c.desc }
            end
            model.wacmd = recs
            fact.wa_cmd_sel = math.clamp(fact.wa_cmd_sel, 0, math.max(0, #recs - 1))
        end
        on("fact:wa_cmd", function(open)
            if open then
                text.wa_cmd_in = ""
                text.wa_cmd_msg = ""; fact.wa_cmd_said = text.wa_cmd_msg ~= ""
                fact.wa_cmd_sel = 0
                show()
            end
        end)
        on("text:wa_cmd_in", function()
            text.wa_cmd_msg = ""; fact.wa_cmd_said = text.wa_cmd_msg ~= ""
            fact.wa_cmd_sel = 0
            show()
        end)
        on("wa_cmd_move", function(d) fact.wa_cmd_sel = math.clamp(fact.wa_cmd_sel + d, 0, math.max(0, math.min(#fits, 10) - 1)) end)
        on("wa_cmd_tab", function()
            local c = fits[fact.wa_cmd_sel + 1]
            if not c then return end
            local _, rest = parse()
            text.wa_cmd_in = ""
            insert("wa_cmd_in", c.names[1] .. ((c.args or rest ~= "") and " " or "") .. rest)
        end)
        on("wa_cmd_run", function()
            local w, rest = parse()
            if w == "" then fact.wa_cmd = false; return end
            local cmd = nil
            for _, c in ipairs(CMDS) do
                for _, n in ipairs(c.names) do if n == w then cmd = c end end
            end
            -- Not a whole name: the chosen one of those that fit (`:ti` runs :times).
            if not cmd then cmd = fits[fact.wa_cmd_sel + 1] end
            if not cmd then
                text.wa_cmd_msg = "Not a command: " .. w; fact.wa_cmd_said = text.wa_cmd_msg ~= ""
                return
            end
            local said = cmd.run(rest)
            if said then
                text.wa_cmd_msg = said; fact.wa_cmd_said = text.wa_cmd_msg ~= ""
                if said == "" then text.wa_cmd_in = ""; show() end   -- :help: every one, listed
                return
            end
            fact.wa_cmd = false
        end)
    end)()

    -- Into the requests (the row pressed, or Enter / l on it), and back (Esc, h).
    local function requests(on_)
        if req_mode == on_ then return end
        req_mode = on_
        text.wa_find = ""
        fact.wa_focus = false
        filter()
        sel, off = 0, 0
        -- Back in the chats: the newest one, not the requests' row just left.
        choose((not on_ and shown[1] and shown[1].jid == "#requests" and #shown > 1) and 1 or 0)
    end
    on("wa_pick", function(i)
        local k = math.max(0, off - ABOVE) + i
        if shown[k + 1] and shown[k + 1].jid == "#requests" then requests(true); return end
        choose(k)
    end)
    on("fact:wa_focus", function(f)
        local c = shown[sel + 1]
        if f and c and c.jid == "#requests" then requests(true) end
    end)
    on("wa_req_back", function() requests(false) end)
    -- An open request: accepted (it joins the chats) or deleted. The helper sends the chats again.
    on("wa_req_accept", function() if open_jid then send({ op = "accept", jid = open_jid }) end end)
    on("wa_req_delete", function() if open_jid then send({ op = "delreq", jid = open_jid }) end end)
    on("wa_move", function(dlt) choose(sel + dlt) end)
    -- The wheel over the list, in rows (the scene says how many: a touchpad sends a fraction of one
    -- many times a second, and each used to move it two whole rows). Whole rows move the window; what
    -- is left of one waits for the next.
    local wheel_rows = 0
    on("wa_wheel", function(w)
        wheel_rows += w
        local n = wheel_rows >= 0 and math.floor(wheel_rows) or math.ceil(wheel_rows)
        if n == 0 then return end
        wheel_rows -= n
        local was = off
        off = math.clamp(off - n, 0, math.max(0, #shown - SEEN))
        if off ~= was then list_show() else wheel_rows = 0 end
    end)
    -- Scrolled up to the top of what is drawn: 30 older ones (from the helper once all it sent is drawn).
    on("wa_older", function()
        if loading or not open_jid or nrows > MAXROWS - MORE - 10 then return end   -- as far back as a chat goes here
        if start > 1 then
            local was_rows = nrows
            start = math.max(1, start - MORE)
            snap()
            msgs_show()
            if fact.wa_cur >= 0 then fact.wa_cur = fact.wa_cur + nrows - was_rows end
        elseif not done_back[open_jid] and msgs[1] then
            loading = true
            send({ op = "older", jid = open_jid, before = msgs[1].id })
        end
    end)
    on("wa_pair", function() paired_asked = true; send({ op = "pair" }) end)
    -- R / :sync: the helper reconnects and catches up (scripts/whatsapp/sync.go); its "sync" lines
    -- drive the usual Updating… / Up to date, and the open chat is loaded again at the end.
    on("wa_sync", function()
        if not helper then toast(S.name .. " isn't running"); return end
        if wa_state == "pair" or wa_state == "qr" then toast("Link WhatsApp first"); return end
        cache = {}
        text.wa_sync_t = "Syncing…"; fact.wa_sync_p = 0.02; fact.wa_sync_show = true
        send({ op = "sync" })
    end)
    on("wa_find_clear", function()
        text.wa_find = ""
        filter()
        choose(0)
    end)
    on("text:wa_find", function()
        filter()
        off = 0
        choose(0)
    end)
    on("fact:app", function(a)
        if a == "wa" then
            paired_asked = false
            if wa_state == "pair" then paired_asked = true; send({ op = "pair" }) end
            choose(sel)
            set_here(not fact.expanded)
            if open_jid then read_soon(open_jid) end
            -- The service opened is its banner seen: it goes, not over to the right pill (a call ringing stays).
            -- Only its own: the other service's banner is still news.
            if fact.banner and S.note() and S.note().wa and S.note().svc == S.svc and not S.note().call then
                fact.banner = false
                S.drop_note()
            end
        else
            set_here(false)
            fact.wa_typing = false
            fact.wa_search = false
        end
        list_show()   -- the open chat's unread hidden only while it is read
    end)
    -- The pill's card over WhatsApp: not looked at meanwhile (online, reading); back, it is.
    on("fact:expanded", function(e)
        if fact.app ~= "wa" then return end
        set_here(not e)
        list_show()
        if not e and open_jid then read_soon(open_jid) end
    end)

    -- Writing: they see "typing…" while there is something in the field, told once
    -- when it starts and once when it stops (five seconds without a key, or sent).
    local typed_at, told_jid = 0, nil
    on("text:wa_in", function(v)
        local has = (v or "") ~= ""
        if fact.wa_has_in ~= has then fact.wa_has_in = has end
        if has and open_jid then
            typed_at = os.time()
            if told_jid ~= open_jid then
                told_jid = open_jid
                send({ op = "typing", jid = open_jid, on = true })
            end
            if not X.typing_timer then X.typing_timer = after(5100, X.typing_due) end
        elseif told_jid then
            send({ op = "typing", jid = told_jid, on = false })
            told_jid = nil
        end
    end)
    -- Five seconds without a key: stopped. Looked at only while something is being typed (it was
    -- every two seconds, typing or not).
    X.typing_due = function()
        X.typing_timer = nil
        if not told_jid then return end
        local left = 5 - (os.time() - typed_at)
        if left > 0 then
            X.typing_timer = after(left * 1000 + 100, X.typing_due)
            return
        end
        send({ op = "typing", jid = told_jid, on = false })
        told_jid = nil
    end
    -- Sent: it shows at once ("Sending…" under it), and the helper's answer takes its place.
    -- ── files: pasted, dropped, sent ──
    local PASTE = HOME .. "/.cache/lumen/whatsapp/paste"
    run("mkdir", { "-p", PASTE }, nil, { output = false })
    local staged = {}         -- { path, kind, name, size, w, h }, in the order they came
    local KIND_OF = { jpg = "image", jpeg = "image", png = "image", gif = "image", mp4 = "video", ogg = "audio", mp3 = "audio", m4a = "audio", aac = "audio" }
    local LABEL = { image = "Photo", video = "Video", audio = "Audio", doc = "Document" }
    local function human(n)
        if n >= 1048576 then return string.format("%.1f MB", n / 1048576) end
        if n >= 1024 then return string.format("%d KB", math.floor(n / 1024 + 0.5)) end
        return n .. " B"
    end
    local function att_show()
        fact.wa_att = #staged > 0
        local f = staged[1]
        if not f then return end
        fact.wa_att_kind = ({ image = 0, video = 1, audio = 2 })[f.kind] or 3
        text.wa_att_path = f.kind == "image" and f.path or ""
        if #staged == 1 then
            text.wa_att_name = f.name
            text.wa_att_sub = LABEL[f.kind] .. " · " .. human(f.size)
        else
            local all_pics, total, names = true, 0, {}
            for _, x in ipairs(staged) do
                all_pics = all_pics and x.kind == "image"
                total += x.size
                names[#names + 1] = x.name
            end
            text.wa_att_name = #staged .. (all_pics and " photos" or " files")
            text.wa_att_sub = human(total) .. " · " .. table.concat(names, ", ")
        end
    end
    att_clear = function()
        if #staged == 0 then return end
        staged = {}
        att_show()
    end
    on("wa_att_clear", att_clear)
    -- A file to send: what it is (by its name), how big, and a picture's size (so its bubble is right at once).
    local function stage(path, name)
        if not open_jid or path == "" then return end
        run("stat", { "-L", "-c", "%s|%F", path }, function(out, code)
            local size, ftype = string.match(out or "", "^(%d+)|([^\n]*)")
            if code ~= 0 or not size or ftype ~= "regular file" and ftype ~= "regular empty file" then
                text.wa_sub = "Only files can be sent"
                fact.wa_has_sub = true
                after(1800, header)
                return
            end
            for _, x in ipairs(staged) do if x.path == path then return end end
            local ext = string.lower(string.match(path, "%.([^./]+)$") or "")
            local f = { path = path, kind = KIND_OF[ext] or "doc", name = name or string.match(path, "[^/]+$") or path, size = tonumber(size), w = 0, h = 0 }
            if #staged >= 10 then return end
            staged[#staged + 1] = f
            att_show()
            fact.wa_typing = true   -- the caption is written next
            if f.kind == "image" then
                run("magick", { "identify", "-format", "%w %h", path .. "[0]" }, function(o)
                    local w, h = string.match(o or "", "^(%d+) (%d+)")
                    f.w, f.h = tonumber(w) or 0, tonumber(h) or 0
                end)
            end
        end)
    end
    -- `file:///a%20b` → `/a b`.
    local function path_of(uri)
        local p = string.gsub(uri, "^file://[^/]*", "")
        return (string.gsub(p, "%%(%x%x)", function(h) return string.char(tonumber(h, 16)) end))
    end
    -- What was dropped or copied as a list of addresses: files are put in; a picture on the web is fetched first.
    local function take_uris(list)
        for uri in string.gmatch(list or "", "[^\r\n]+") do
            if string.sub(uri, 1, 1) ~= "#" then
                if string.match(uri, "^file:") then
                    stage(path_of(uri))
                elseif string.match(uri, "^/") then
                    stage(uri)
                elseif string.match(uri, "^https?://") then
                    local name = string.match(uri, "([^/?#]+)[?#]?[^/]*$") or "download"
                    tmp_n += 1
                    local dest = PASTE .. "/" .. tmp_n .. "-" .. string.gsub(name, "[^%w%.%-_]", "_")
                    run("curl", { "-sfL", "--max-time", "60", "--max-filesize", "104857600", "-o", dest, uri }, function(_, code)
                        if code == 0 then stage(dest, name) end
                    end)
                end
            end
        end
    end
    -- Ctrl+V the field left alone: a picture on the clipboard, files copied, or (outside the field) words.
    on("wa_paste", function()
        if not open_jid then return end
        run("wl-paste", { "-l" }, function(out, code)
            if code ~= 0 then return end
            local has, pic = {}, nil
            for t in string.gmatch(out or "", "[^\n]+") do has[t] = true end
            for _, t in ipairs({ "image/png", "image/jpeg", "image/gif", "image/webp", "image/bmp" }) do
                if has[t] and not pic then pic = t end
            end
            if has["text/uri-list"] then
                run("wl-paste", { "-n", "-t", "text/uri-list" }, function(list) take_uris(list) end)
            elseif pic then
                tmp_n += 1
                local ext = ({ ["image/jpeg"] = "jpg", ["image/gif"] = "gif" })[pic] or "png"
                local dest = PASTE .. "/pasted-" .. os.time() .. "-" .. tmp_n .. "." .. ext
                -- webp and bmp are turned into a PNG (WhatsApp takes JPEG and PNG pictures).
                local cmd = (pic == "image/webp" or pic == "image/bmp") and 'wl-paste -t "$1" | magick - "png:$2"' or 'wl-paste -t "$1" > "$2"'
                run("sh", { "-c", cmd, "sh", pic, dest }, function(_, c)
                    if c == 0 then stage(dest, "Pasted picture") end
                end)
            elseif not fact.wa_typing then
                run("wl-paste", { "-n" }, function(words, c)
                    if c ~= 0 or (words or "") == "" then return end
                    text.wa_in = (text.wa_in or "") .. (string.gsub(string.gsub(words, "\r\n?", "\n"), "\t", "    "))
                    fact.wa_has_in = true
                    fact.wa_typing = true
                end)
            end
        end)
    end)
    on("drop:wa_drop_z", function(data, mime)
        if mime == "text/uri-list" or string.match(data or "", "^file://") then
            take_uris(data)
        elseif (data or "") ~= "" then
            text.wa_in = (text.wa_in or "") .. (string.gsub(string.gsub(data, "\r\n?", "\n"), "\t", "    "))
            fact.wa_has_in = true
            fact.wa_typing = true
        end
    end)
    -- The pointer over a picture or file: fetched whole now, so opening it is instant and it can be dragged out.
    local prefetched = {}
    on("wa_prefetch", function(i)
        local m = rows_of[i + 1]
        if not m or not open_jid or prefetched[m.id] or string.sub(m.id, 1, 4) == "tmp-" then return end
        if m.kind ~= "image" and m.kind ~= "video" and m.kind ~= "doc" and m.kind ~= "audio" and m.kind ~= "sticker" then return end
        if has_file(m) then return end
        prefetched[m.id] = true
        send({ op = "media", jid = open_jid, id = m.id })
    end)

    local function send_files(caption)
        local cap_on = nil      -- which one carries the caption: the first that can (a voice note can't)
        for i, f in ipairs(staged) do if not cap_on and f.kind ~= "audio" then cap_on = i end end
        local q = quote
        for i, f in ipairs(staged) do
            tmp_n += 1
            local tmp = "tmp-" .. tmp_n
            local cap = i == cap_on and caption or ""
            local shown_text = cap
            if f.kind == "doc" then shown_text = f.name .. (cap ~= "" and ("\n" .. cap) or "")
            elseif f.kind == "audio" then shown_text = "Audio" end
            msgs[#msgs + 1] = { id = tmp, me = true, from = "", text = shown_text, ts = os.time(), kind = f.kind,
                media = f.kind == "image" and f.path or "", pic = f.kind == "image" and f.path or "", w = f.w, h = f.h, st = 0,
                qfrom = (i == 1 and q) and q.from or "", qtext = (i == 1 and q) and q.text or "" }
            local req = { op = "file", jid = open_jid, path = f.path, caption = cap, tmp = tmp, quote = (i == 1 and q) and q.id or "" }
            msgs[#msgs].again = req     -- kept with it: what to ask again if it does not go
            send(req)
        end
        staged = {}
        att_show()
        return cap_on ~= nil
    end

    on("wa_send", function()
        local body = string.gsub(string.gsub(text.wa_in or "", "^%s+", ""), "%s+$", "")
        if not open_jid then return end
        -- One of ours written again (c): it changes in place.
        if editing then
            local m = editing
            unquote()
            text.wa_in = ""
            fact.wa_has_in = false
            told_jid = nil
            if body ~= "" and body ~= m.text then
                m.text = body
                m.edited = true
                msgs_show()
                send({ op = "edit", jid = open_jid, id = m.id, text = body })
            end
            return
        end
        if detached and X.newest then X.newest() end
        if #staged > 0 then
            cache[open_jid] = cache[open_jid] or msgs
            msgs = cache[open_jid]
            local captioned = send_files(body)
            text.wa_in = ""
            fact.wa_has_in = false
            told_jid = nil
            unquote()
            msgs_show()
            fact.wa_mine = fact.wa_mine + 1
            if captioned or body == "" then return end
            text.wa_in = body       -- only voice notes went: the words go as a message of their own
        end
        if body == "" then return end
        tmp_n += 1
        local tmp = "tmp-" .. tmp_n
        cache[open_jid] = cache[open_jid] or msgs
        msgs = cache[open_jid]
        local q = quote
        msgs[#msgs + 1] = { id = tmp, me = true, from = "", text = body, ts = os.time(), kind = "text", media = "", w = 0, h = 0, st = 0,
            qfrom = q and q.from or "", qtext = q and q.text or "" }
        text.wa_in = ""
        fact.wa_has_in = false    -- written here, the field does not report it back
        told_jid = nil
        unquote()
        msgs_show()
        fact.wa_mine = fact.wa_mine + 1
        local req = { op = "send", jid = open_jid, text = body, tmp = tmp, quote = q and q.id or "" }
        msgs[#msgs].again = req
        send(req)
    end)
    -- A picture or video in the program that opens it, a voice note (played here), or a file.
    local function open_media(m)
        if not m or not open_jid then return end
        if has_file(m) then
            open_file(m.file, m.kind)
        else
            want_open[m.id] = m.kind
            send({ op = "media", jid = open_jid, id = m.id })
        end
    end

    -- Enter (or a click on it): the picture or video large over the chat. A picture shows its preview
    -- at once and its whole file when it has come; a video plays here (the engine's `video`: ffmpeg
    -- hands over frames the size they are drawn at, its sound alongside). In a stack, h/l step through it.
    -- Fitted into 992 × 600, or 992 × 500 in an album (its strip goes under): `wa_qlk` draws the
    -- canvas (whose picture is fitted into 992 × 600) that much smaller.
    local function ql_fit(m, tall)
        local w, h = m.w or 0, m.h or 0
        if w <= 0 or h <= 0 then w, h = 4, 3 end
        local full = math.min(992 / w, 600 / h)
        local k = math.min(992 / w, tall / h)
        fact.wa_qlw = math.floor(w * k + 0.5)
        fact.wa_qlh = math.floor(h * k + 0.5)
        fact.wa_qlk = k / full
    end
    -- The strip under an album's viewer: up to 15 round the one shown, each cut to a square.
    local QS_MAX = 15
    local function ql_strip()
        if #ql_list < 2 then model.waqs = {}; return end
        local first = math.max(1, math.min(ql_i - QS_MAX // 2, #ql_list - QS_MAX + 1))
        local items = {}
        for k = first, math.min(#ql_list, first + QS_MAX - 1) do
            local x = ql_list[k]
            local w, h = x.w or 0, x.h or 0
            if w <= 0 or h <= 0 then w, h = 1, 1 end
            items[#items + 1] = { pic = x.pic or "", s = math.max(w / h, h / w), cur = k == ql_i, video = x.kind == "video" }
        end
        X.qs_first = first
        model.waqs = items
    end
    X.ql_strip = function() if fact.wa_ql then ql_strip() end end
    local function ql_play(m)
        pcall(sys.call, "video.play", m.file, 1600, 960)
    end
    local function look(m, list)
        if not m or not open_jid then return false end
        if m.kind ~= "image" and m.kind ~= "sticker" and m.kind ~= "video" then return false end
        if fact.wa_qlv then pcall(sys.call, "video.stop") end
        if list then
            ql_list = list
            ql_i = 1
            for k, x in ipairs(list) do if x.id == m.id then ql_i = k end end
        elseif not fact.wa_ql or ql_list[ql_i] ~= m then
            ql_list, ql_i = { m }, 1
        end
        fact.wa_ql_n = #ql_list
        fact.wa_ql_i = ql_i
        if not has_file(m) then
            send({ op = "media", jid = open_jid, id = m.id })
        end
        ql_fit(m, #ql_list > 1 and 500 or 600)
        ql_strip()
        X.qz_reset()
        fact.wa_ql_saved = (m.saved or "") ~= ""
        fact.wa_qlv = m.kind == "video"
        text.wa_ql_path = has_file(m) and m.kind ~= "video" and m.file or (m.pic or "")
        if m.kind == "video" and has_file(m) then ql_play(m) end
        local who = m.me and "You" or ((m.from or "") ~= "" and m.from or text.wa_name)
        text.wa_ql_cap = who .. " · " .. os.date("%H:%M", m.ts) .. (((m.text or "") ~= "") and (" · " .. string.match(m.text, "^[^\n]*")) or "")
            .. (#ql_list > 1 and ("  ·  " .. ql_i .. " of " .. #ql_list) or "")
        ql_id = m.id
        fact.wa_ql = true
        return true
    end
    X.ql_came = function(d)
        local m = ql_list[ql_i]
        if not m or m.id ~= d.id then return end
        if m.kind == "video" then
            ql_play(m)
        else
            text.wa_ql_path = d.file or d.path
        end
    end
    -- The row's message, or its stack.
    local function look_row(i)
        return look(rows_of[i + 1], stack_of[i + 1])
    end
    on("wa_look", function()
        local i = fact.wa_hov >= 0 and fact.wa_hov or fact.wa_cur
        look_row(i)
    end)
    on("wa_look_at", function(i) look_row(i) end)
    -- A tile of an album (row * 10 + which): the viewer at that one, the album to step through.
    on("wa_look_tile", function(c)
        local i, k = c // 10, c % 10
        local stack = stack_of[i + 1]
        if stack and stack[k + 1] then look(stack[k + 1], stack) else look_row(i) end
    end)
    -- A press on a picture or video views it here; on a voice note or file, opens it.
    on("wa_media", function(i)
        local m = rows_of[i + 1]
        if m and m.kind == "audio" and X.voice_toggle then X.voice_toggle(i); return end
        if not look_row(i) then open_media(m) end
    end)
    -- ── Zoom in the viewer ──
    -- The zoom (1 fitted … 8) and where it looks (a share of the frame from its middle, never past an
    -- edge) are facts the scene glides to. Once it holds still a moment, a picture's file is cut to
    -- just what shows, at the frame's size, and laid over it: the canvas alone is the frame's pixels,
    -- so zoomed it would be an enlarged blur.
    local QZ_MAX = 8
    local qz_gen = 0
    local function qz_clamp(v, z) local l = (z - 1) / 2; return math.max(-l, math.min(l, v)) end
    local function qz_sharp_later()
        qz_gen += 1
        fact.wa_qsharp = false
        local gen = qz_gen
        after(220, function()
            if gen ~= qz_gen or not fact.wa_ql or fact.wa_qlv or fact.wa_qz <= 1.15 then return end
            local m = ql_list[ql_i]
            if not m or not has_file(m) then return end
            local z, qx, qy = fact.wa_qz, fact.wa_qx, fact.wa_qy
            run("magick", { "identify", "-format", "%w %h\n", m.file .. "[0]" }, function(out)
                if gen ~= qz_gen then return end
                local w0, h0 = string.match(out or "", "(%d+) (%d+)")
                w0, h0 = tonumber(w0), tonumber(h0)
                if not w0 then return end
                -- What shows: 1/z of each side, its middle moved by the pan (which is in the frame's shares).
                local cw, ch = w0 / z, h0 / z
                local x0 = math.floor((0.5 - qx / z) * w0 - cw / 2 + 0.5)
                local y0 = math.floor((0.5 - qy / z) * h0 - ch / 2 + 0.5)
                local dst = (sys.ask("env", "HOME") or "") .. "/.cache/lumen/whatsapp/media/zoom.jpg"
                run("magick", { m.file .. "[0]", "-crop", string.format("%dx%d+%d+%d", math.floor(cw + 0.5), math.floor(ch + 0.5), math.max(0, x0), math.max(0, y0)),
                    "+repage", "-resize", "1984x1200", "-quality", "92", dst }, function(_, code)
                    if gen ~= qz_gen or code ~= 0 then return end
                    text.wa_ql_sharp_path = dst .. "?" .. gen
                    fact.wa_qsharp = true
                end)
            end)
        end)
    end
    local function qz_set(z, qx, qy)
        z = math.max(1, math.min(QZ_MAX, z))
        fact.wa_qz = z
        fact.wa_qx = qz_clamp(qx, z)
        fact.wa_qy = qz_clamp(qy, z)
        qz_sharp_later()
    end
    X.qz_reset = function()
        qz_gen += 1
        fact.wa_qsharp = false
        fact.wa_qz, fact.wa_qx, fact.wa_qy = 1, 0, 0
    end
    -- Round (ax, ay): the point under it stays under it.
    local function qz_by(v, ax, ay)
        local z = fact.wa_qz
        local z2 = math.max(1, math.min(QZ_MAX, z * math.exp(v)))
        if z2 == z then return end
        local k = z2 / z
        qz_set(z2, ax - (ax - fact.wa_qx) * k, ay - (ay - fact.wa_qy) * k)
    end
    on("wa_qzoom", function(v) qz_by(v, fact.wa_qax, fact.wa_qay) end)
    on("wa_qreset", function() X.qz_reset() end)
    on("wa_qmoved", function() qz_sharp_later() end)
    on("wa_qpan", function(d)
        local step = 0.12
        local dx = ({ step, 0, 0, -step })[d] or 0
        local dy = ({ 0, -step, step, 0 })[d] or 0
        qz_set(fact.wa_qz, fact.wa_qx + dx, fact.wa_qy + dy)
    end)
    -- A click: a video plays or stops at once; a second within 320 ms zooms in to 2.5× there (or back out).
    local tap_open = false
    on("wa_qtap", function()
        if fact.wa_qlv then pcall(sys.call, "video.toggle") end
        if tap_open then
            tap_open = false
            if fact.wa_qz > 1.001 then X.qz_reset() else qz_by(math.log(2.5), fact.wa_qax, fact.wa_qay) end
            return
        end
        tap_open = true
        after(320, function() tap_open = false end)
    end)
    on("wa_ql_pick", function(t)
        local k = (X.qs_first or 1) + t
        if k < 1 or k > #ql_list or k == ql_i then return end
        ql_i = k
        look(ql_list[k])
    end)
    on("wa_ql_step", function(n)
        local k = ql_i + n
        if k < 1 or k > #ql_list then return end
        ql_i = k
        look(ql_list[k])
    end)
    -- Space while it shows: a video stops and goes on; a picture closes.
    on("wa_ql_space", function()
        if fact.wa_qlv then pcall(sys.call, "video.toggle") else fact.wa_ql = false end
    end)
    on("wa_ql_seek", function(t)
        if fact.wa_qlv then pcall(sys.call, "video.seek", math.max(0, t)) end
    end)
    on("fact:wa_cur", function(c)
        local m = rows_of[(c or -1) + 1]
        fact.wa_cur_media = m ~= nil and m ~= false and (m.kind == "image" or m.kind == "sticker" or m.kind == "video")
        fact.wa_cur_fail = m ~= nil and m ~= false and m.failed == true
        if not fact.wa_ql then return end
        if fact.wa_cur_media then look_row(c) end
    end)
    on("fact:wa_ql", function(v)
        if not v then
            ql_id = nil
            ql_list, ql_i = {}, 1
            X.qz_reset()
            if fact.wa_qlv then pcall(sys.call, "video.stop") end
            fact.wa_qlv = false
        end
    end)

    -- ── Vim's keys over the view ──
    -- j/k in the chat, with a count: the cursor a row at a time (each row works out its step),
    -- from the newest when there is none yet.
    on("wa_cmove", function(n)
        if not open_jid or nrows == 0 then return end
        local steps = math.abs(n)
        if fact.wa_cur < 0 then
            emit("wa_last")
            steps -= 1
        end
        for i = 1, math.min(steps, 60) do
            after(i * 18, function() emit(n > 0 and "wa_j" or "wa_k") end)
        end
    end)
    -- The list: H M L (top, middle, bottom of what is in sight), n N (the next / previous unread), zz.
    on("wa_jump", function(code)
        if #shown == 0 then return end
        local last = math.min(#shown, off + SEEN) - 1
        if code == 0 then choose(off)
        elseif code == 1 then choose(math.floor((off + last) / 2))
        elseif code == 2 then choose(last)
        elseif code == 3 or code == 4 then
            local step = code == 3 and 1 or -1
            local i = sel + step
            while i >= 0 and i < #shown do
                if shown[i + 1].unread > 0 then choose(i); return end
                i += step
            end
        elseif code == 5 then
            off = sel - math.floor(SEEN / 2)
            list_show()
        end
    end)
    local function under_cursor()
        local m = rows_of[(fact.wa_cur or -1) + 1]
        return m or nil
    end
    -- yy: the message under the cursor, copied (its words, or a picture's path).
    local function yank(m)
        if not m then return end
        local what = (m.text or "") ~= "" and m.text or (has_file(m) and m.file or "")
        if what ~= "" then
            pcall(sys.call, "clipboard.set", what)
            text.wa_sub = "Copied"
            fact.wa_has_sub = true
            after(1500, header)
        end
    end
    on("wa_yank", function() yank(under_cursor()) end)
    -- o: its picture, video, voice note or file; or the first link in what it says.
    on("wa_open", function()
        local m = under_cursor()
        if not m then return end
        if m.kind ~= "text" and m.kind ~= "note" and m.kind ~= "deleted" then
            open_media(m)
            return
        end
        local url = string.match(m.text or "", "https?://[^%s]+")
        if url then
            run("xdg-open", { url }, nil, { output = false })
            fact.app = "none"
        end
    end)
    -- r: answering it. What it answers shows over the field, and goes with the message.
    local function reply_to(m)
        if not m or string.sub(m.id, 1, 4) == "tmp-" then return end
        local who = m.me and "You" or ((m.from or "") ~= "" and m.from or text.wa_name)
        local line = string.match(m.text or "", "^[^\n]*") or ""
        if line == "" then line = ({ image = "📷 Photo", video = "🎥 Video", sticker = "Sticker", audio = "🎤 Voice message", doc = "📄 Document" })[m.kind] or "" end
        quote = { id = m.id, from = who, text = line }
        text.wa_q_from = "Replying to " .. who
        text.wa_q_text = line
        fact.wa_quote = true
        fact.wa_typing = true
    end
    on("wa_reply", function() reply_to(under_cursor()) end)
    on("wa_quote_clear", unquote)

    -- ── more on a message, and on the chat ──
    -- The gallery (m), reactions (e), editing (c), deleting (dd), forwarding (f), searching the
    -- chat (/), saving a file (Ctrl+S) and voice notes (v). A function of its own: the section's
    -- locals are many already.
    ;(function()
        local function real(m) return m and string.sub(m.id, 1, 4) ~= "tmp-" end
        local function first_line(t) return string.match(t or "", "^[^\n]*") or "" end
        local LINE = { image = "📷 Photo", video = "🎥 Video", sticker = "Sticker", audio = "🎤 Voice message", doc = "📄 Document" }

        -- The chat taken: the cursor goes on its newest message, so the outline is there at once.
        local function cursor_home()
            after(60, function()
                if looking() and fact.wa_focus and not fact.wa_typing and fact.wa_cur < 0 and nrows > 0 and not fact.wa_gal then
                    emit("wa_last")
                end
            end)
        end
        on("fact:wa_focus", cursor_home)
        on("fact:wa_typing", cursor_home)

        -- Back from a part far back to the newest (G, the pill, writing something).
        X.newest = function()
            if not open_jid then return end
            detached = false
            fact.wa_detached = false
            local jid = open_jid
            open_jid = nil      -- so it opens again from what is kept
            open_chat(jid)
            header()
        end
        on("wa_newest", X.newest)

        -- ── the gallery ──
        local gal, gal_kind = {}, "media"    -- newest first
        local asked = {}
        local function whole(m) return has_file(m) or (m.pic or ""):find("%-p%.jpg$") ~= nil end
        local function gal_show()
            local total = #gal
            fact.wa_gtotal = total
            local gc = math.clamp(fact.wa_gc, 0, math.max(0, total - 1))
            fact.wa_gc = gc
            local per, seen, keep = 4, 4, 24       -- a row of four, four rows in sight, six held
            if gal_kind == "files" then per, seen, keep = 1, 8, 11 end
            local rows_all = math.ceil(total / per)
            local top = fact.wa_grow
            local crow = gc // per
            if crow < top then top = crow end
            if crow > top + seen - 1 then top = crow - seen + 1 end
            top = math.clamp(top, 0, math.max(0, rows_all - seen))
            fact.wa_grow = top
            local first = math.max(0, top - 1) * per
            fact.wa_gfirst = first
            local recs = {}
            for i = first + 1, math.min(first + keep, total) do
                local m = gal[i]
                if gal_kind == "files" then
                    local who = m.me and "You" or ((m.from or "") ~= "" and m.from or text.wa_name)
                    recs[#recs + 1] = {
                        name = m.kind == "audio" and (m.text or "Audio") or first_line(m.text),
                        sub = os.date("%d %b %Y", m.ts) .. " · " .. who, audio = m.kind == "audio",
                    }
                else
                    local w, h = m.w or 0, m.h or 0
                    if w <= 0 or h <= 0 or m.kind == "sticker" then w, h = 1, 1 end
                    recs[#recs + 1] = {
                        -- The picture is fitted into a square: that square enlarged until the picture fills the tile.
                        pic = m.pic or "", cw = math.max(w / h, h / w), ch = math.max(w / h, h / w),
                        video = m.kind == "video", sticker = m.kind == "sticker", dur = "▶  Video",
                    }
                    -- The thumbnail WhatsApp sends is a blur: the picture whole, for the tiles near the cursor.
                    if not whole(m) and not asked[m.id] then
                        asked[m.id] = true
                        send({ op = "media", jid = open_jid, id = m.id })
                    end
                end
            end
            if gal_kind == "files" then model.wagf = recs else model.wag = recs end
        end
        local function gal_load(kind)
            gal_kind = kind
            fact.wa_gtab = kind == "files" and 1 or 0
            gal = {}
            fact.wa_gc = 0
            fact.wa_grow = 0
            gal_show()
            send({ op = "gallery", jid = open_jid, kind = kind })
        end
        X.gallery = function(d)
            if d.jid ~= open_jid or d.kind ~= gal_kind then return end
            gal = {}
            local items = d.items or {}
            for i = #items, 1, -1 do gal[#gal + 1] = items[i] end
            gal_show()
        end
        X.media = function(d)
            if not fact.wa_gal or (d.path or "") == "" then return end
            for _, m in ipairs(gal) do
                if m.id == d.id then m.media, m.pic, m.file = d.path, d.pic or m.pic, d.file or d.path; gal_show(); return end
            end
        end
        local function gal_item() return gal[fact.wa_gc + 1] end
        local function gal_open(kind)
            if not open_jid then return end
            asked = {}      -- asked again each time: the phone may have it now
            fact.wa_typing = false
            fact.wa_gal = true
            gal_load(kind or "media")
        end
        on("wa_gal_open", function() gal_open("media") end)
        X.gal = gal_open    -- the command line's :media and :files
        on("wa_gtabs", function() gal_load(gal_kind == "files" and "media" or "files") end)
        on("wa_gmove", function(n)
            local per = gal_kind == "files" and 1 or 4
            local step = n
            if math.abs(n) == 100 then step = (n > 0 and 1 or -1) * per
            elseif math.abs(n) == 400 then step = (n > 0 and 1 or -1) * per * 4 end
            if gal_kind == "files" and math.abs(n) == 1 then return end
            fact.wa_gc = math.clamp(fact.wa_gc + step, 0, math.max(0, #gal - 1))
            gal_show()
            local m = gal_item()
            if fact.wa_ql and m then look(m, gal) end
        end)
        on("wa_gwheel", function(w)
            local per = gal_kind == "files" and 1 or 4
            fact.wa_gc = math.clamp(fact.wa_gc + (w > 0 and -per or per), 0, math.max(0, #gal - 1))
            gal_show()
        end)
        local function gal_view()
            local m = gal_item()
            if not m then return end
            if not look(m, gal) then open_media(m) end
        end
        on("wa_gview", gal_view)
        on("wa_gpick", function(i)
            fact.wa_gc = fact.wa_gfirst + i
            gal_show()
            gal_view()
        end)
        on("wa_gopen", function() local m = gal_item(); if m then open_media(m) end end)
        on("fact:wa_gal", function(v) if not v then model.wag = {}; model.wagf = {}; gal = {} end end)

        -- ── saving (helper save.go) ──
        -- One notice over everything: its ring while it goes (a download's, or an album's count), then
        -- the picture saved, where it went and Show; it stays while the pointer is on it.
        local sv = { n = 0, wait = nil, path = nil }
        local function ql_item()
            if not (fact.wa_ql and ql_id) then return nil end
            for _, x in ipairs(fact.wa_gal and gal or msgs) do if x.id == ql_id then return x end end
        end
        local function sv_hide_later(ms)
            sv.n += 1
            local n = sv.n
            local function try()
                if sv.n ~= n then return end
                if fact.wa_sv_hov then after(1000, try); return end
                fact.wa_sv_on = false
            end
            after(ms, try)
        end
        local function sv_say(msg, sub)
            text.wa_sv_msg = msg
            text.wa_sv_sub = sub or ""
            fact.wa_sv_hassub = (sub or "") ~= ""
        end
        local function sv_busy(msg, p)
            sv.n += 1
            fact.wa_sv_busy, fact.wa_sv_ok, fact.wa_sv_bad = true, false, false
            fact.wa_sv_p = p or 0
            sv_say(msg)
            fact.wa_sv_on = true
        end
        local function sv_fail(msg)
            fact.wa_sv_busy, fact.wa_sv_ok, fact.wa_sv_bad, fact.wa_sv_haspic = false, false, true, false
            sv_say(msg)
            fact.wa_sv_on = true
            sv_hide_later(3500)
        end
        -- A message (here, in the chats kept, in the gallery) saved at `path`.
        local function mark_saved(id, path)
            for _, list in ipairs({ msgs, gal, cache[open_jid] or {} }) do
                for _, x in ipairs(list) do if x.id == id then x.saved = path end end
            end
            local q = ql_item()
            fact.wa_ql_saved = q ~= nil and (q.saved or "") ~= ""
        end
        X.saving = function(d)
            if d.jid ~= open_jid then return end
            if d.id and (d.path or "") ~= "" then mark_saved(d.id, d.path) end
            local total = math.max(1, d.total or 1)
            sv_busy(string.format("Saving %d of %d…", math.min(total, (d.done or 0) + 1), total), (d.done or 0) / total)
        end
        X.saved = function(d)
            if (d.path or "") == "" then sv_fail(d.msg or "Couldn't save it"); return end
            mark_saved(d.id, d.path)
            sv.path = d.path
            fact.wa_sv_busy, fact.wa_sv_ok, fact.wa_sv_bad = false, true, false
            local base = string.match(d.path, "[^/]+$") or d.path
            sv_say(d.msg or "Saved", (d.count or 1) == 1 and base or "")
            -- Its picture, cut to fill the square.
            local pic = d.pic or ""
            fact.wa_sv_haspic = pic ~= ""
            if pic ~= "" then
                local w, h = 1, 1
                for _, x in ipairs(msgs) do if x.id == d.id then w, h = x.w or 1, x.h or 1 end end
                if w <= 0 or h <= 0 then w, h = 1, 1 end
                fact.wa_sv_s = math.max(w / h, h / w)
                text.wa_sv_path = pic
            end
            fact.wa_sv_on = true
            sv_hide_later(4500)
        end
        -- A picture coming for a save: the notice's ring is its download.
        X.sv_prog = function(d)
            if sv.wait == d.id and fact.wa_sv_busy then fact.wa_sv_p = tonumber(d.p) or 0 end
        end
        -- Ctrl+S / s: what the viewer shows, the one chosen in the gallery, or the one under the cursor.
        local function save(m)
            if not m or not real(m) or not LINE[m.kind] then sv_fail("Nothing to save there"); return end
            sv.wait = m.id
            sv_busy("Saving…", 0)
            send({ op = "save", jid = open_jid, id = m.id })
        end
        -- An album, in its order.
        local function save_all(list)
            local ids = {}
            for _, x in ipairs(list or {}) do if real(x) and LINE[x.kind] then ids[#ids + 1] = x.id end end
            if #ids == 0 then sv_fail("Nothing to save there"); return end
            if #ids == 1 then save(list[1]); return end
            sv.wait = nil
            sv_busy(string.format("Saving 1 of %d…", #ids), 0)
            send({ op = "saveall", jid = open_jid, ids = ids })
        end
        local function save_album(m)
            for r, st in pairs(stack_of) do
                if st and st[1] == m then save_all(st); return end
            end
            save(m)
        end
        on("wa_save_all", function()
            if fact.wa_ql and #ql_list > 1 then save_all(ql_list) else save_album(under_cursor()) end
        end)
        on("wa_sv_show", function()
            local q = ql_item()
            local path = (q and (q.saved or "") ~= "" and q.saved) or sv.path
            if not path or not hook.show_in_files then return end
            fact.wa_sv_on = false
            fact.wa_ql = false
            hook.show_in_files(path)
        end)
        on("wa_save", function()
            local m = ql_item()
            if not m and fact.wa_gal then m = gal_item() end
            if not m and not fact.wa_gal then m = under_cursor() end
            save(m)
        end)
        on("wa_ql_open", function()
            local m = ql_item()
            fact.wa_ql = false
            if m then open_media(m) end
        end)
        on("wa_gsave", function(i)
            fact.wa_gc = fact.wa_gfirst + i
            gal_show()
            save(gal_item())
        end)

        -- ── reactions ──
        local EMO = { "👍", "❤️", "😂", "😮", "😢", "🙏" }
        local rx_on = nil
        local function rx_open(m)
            if not real(m) or m.kind == "deleted" then return end
            rx_on = m
            local mine = -1
            if (m.mine or "") ~= "" then
                mine = 6
                for i, e in ipairs(EMO) do if e == m.mine then mine = i - 1 end end
            end
            fact.wa_rx_mine = mine
            fact.wa_rxi = (mine >= 0 and mine < 6) and mine or 0
            fact.wa_rx = true
        end
        on("wa_rx_open", function() rx_open(under_cursor()) end)
        on("wa_react", function(i)
            local m = rx_on
            fact.wa_rx = false
            if not m or not open_jid then return end
            local e = i >= 0 and EMO[i + 1] or ""
            if e == (m.mine or "") then e = "" end      -- the same one again takes it back
            if e == "" and (m.mine or "") == "" then return end
            send({ op = "react", jid = open_jid, id = m.id, emoji = e })
        end)

        -- ── who reacted (E, or a press on the reactions under a message): WhatsApp's sheet, everyone and
        -- what they gave, a tab per emoji; ours says so, and Enter (or a press) takes it back ──
        local who_on, who_all, who_shown = nil, {}, {}
        local who_tabs = {}         -- "" (all), then each emoji given
        local function who_show()
            local tab = who_tabs[fact.wa_who_tab + 1] or ""
            who_shown = {}
            for _, r in ipairs(who_all) do
                if tab == "" or r.emoji == tab then who_shown[#who_shown + 1] = r end
            end
            local recs = {}
            for i = 1, math.min(#who_shown, 12) do
                local r = who_shown[i]
                recs[i] = { name = r.name or "", init = initials(r.name or "?"), pic = r.pic or "", emoji = r.emoji or "",
                    me = r.me == true, sub = r.me and "Press to remove" or "" }
            end
            model.wawho = recs
            local tabs = {}
            for i, t in ipairs(who_tabs) do
                local n = 0
                for _, r in ipairs(who_all) do if t == "" or r.emoji == t then n += 1 end end
                tabs[i] = { label = (t == "" and "All" or t) .. " " .. n }
            end
            model.wawt = tabs
            fact.wa_whi = math.clamp(fact.wa_whi, 0, math.max(0, #who_shown - 1))
        end
        local function who_open(m)
            if not real(m) then return end
            if (m.react or "") == "" then toast("No reactions on that one"); return end
            who_on = m
            who_all, who_tabs = {}, { "" }
            fact.wa_who_tab = 0
            fact.wa_whi = 0
            who_show()
            fact.wa_who = true
            send({ op = "reacts", jid = open_jid, id = m.id })
        end
        X.reacts = function(d)
            if not who_on or d.id ~= who_on.id then return end
            who_all = d.list or {}
            who_tabs = { "" }
            local seen = {}
            for _, r in ipairs(who_all) do
                if not seen[r.emoji] then seen[r.emoji] = true; who_tabs[#who_tabs + 1] = r.emoji end
            end
            who_show()
        end
        on("wa_who_open", function() who_open(under_cursor()) end)
        on("wa_who_at", function(i) who_open(rows_of[i + 1]) end)
        on("wa_who_move", function(d) fact.wa_whi = math.clamp(fact.wa_whi + d, 0, math.max(0, #who_shown - 1)) end)
        on("wa_who_tab", function(d)
            fact.wa_who_tab = (fact.wa_who_tab + d) % math.max(1, #who_tabs)
            fact.wa_whi = 0
            who_show()
        end)
        on("wa_who_tab_at", function(i) fact.wa_who_tab = i; fact.wa_whi = 0; who_show() end)
        on("wa_who_pick", function(i)
            local r, m = who_shown[i + 1], who_on
            if not r or not m or not r.me or not open_jid then return end
            fact.wa_who = false
            send({ op = "react", jid = open_jid, id = m.id, emoji = "" })
        end)
        on("fact:wa_who", function(v) if not v then who_on = nil; model.wawho = {}; model.wawt = {} end end)

        -- ── editing one of ours (c) ──
        local function edit(m)
            if not real(m) then return end
            if not m.me or m.kind ~= "text" then toast("Only your own messages can be edited"); return end
            if os.time() - m.ts > S.edit_mins * 60 then toast(S.name .. " lets a message be edited for " .. S.edit_mins .. " minutes"); return end
            quote = nil
            editing = m
            text.wa_q_from = "Editing"
            text.wa_q_text = first_line(m.text)
            fact.wa_quote = true
            text.wa_in = m.text
            fact.wa_has_in = true
            fact.wa_typing = true
        end
        on("wa_edit", function() edit(under_cursor()) end)

        -- ── deleting (dd) ──
        local del_on = nil
        -- One of ours that never left (WhatsApp never had it): taken off here, nothing to ask anyone.
        -- Still on its way, it can't be called back.
        local function unsent_drop(m)
            if not m.failed then toast("Still sending…"); return end
            for _, list in ipairs({ cache[open_jid] or {}, msgs }) do
                for i = #list, 1, -1 do if list[i] == m then table.remove(list, i) end end
            end
            snap()
            msgs_show()
            X.gone()
        end
        -- …or sent again: as a new message, the newest (it goes now, not when it was written).
        local function retry(m)
            if not m or real(m) or not m.failed or not open_jid then return end
            if not m.again then toast("That can't be sent again"); return end
            if wa_state ~= "ok" then toast("Not connected"); return end
            local list = cache[open_jid] or msgs
            for i = #list, 1, -1 do if list[i] == m then table.remove(list, i) end end
            m.failed, m.ts = false, os.time()
            list[#list + 1] = m
            if detached then X.newest() end
            snap()
            msgs_show()
            fact.wa_cur = -1
            fact.wa_mine = fact.wa_mine + 1
            send(m.again)
        end
        on("wa_retry", function() retry(under_cursor()) end)
        local function del_ask(m)
            if m and not real(m) then unsent_drop(m); return end
            if not real(m) then return end
            del_on = m
            -- Ours, for everyone, for as long as WhatsApp allows (two days); anything else only here.
            fact.wa_del = (m.me and m.kind ~= "deleted" and os.time() - m.ts < 2 * 86400) and 1 or 2
        end
        on("wa_del_ask", function() del_ask(under_cursor()) end)
        on("wa_del_do", function(how)
            local m = del_on
            fact.wa_del = 0
            if not m or not open_jid then return end
            if how == 1 then
                m.kind, m.text, m.media, m.react, m.pic, m.file = "deleted", "You deleted this message", "", "", "", ""
                msgs_show()
                send({ op = "revoke", jid = open_jid, id = m.id })
            else
                send({ op = "forget", jid = open_jid, id = m.id })
            end
        end)
        X.gone = function()
            fact.wa_cur = -1
            cursor_home()
        end

        -- ── forwarding (f) ──
        local fwd_on, fwd_to = nil, {}
        local function fwd_list()
            local q = text.wa_fwd_q or ""
            fwd_to = {}
            local recs = {}
            for _, c in ipairs(chats) do
                if #fwd_to < 8 and matches(c.name, q) then
                    fwd_to[#fwd_to + 1] = c
                    recs[#recs + 1] = { name = c.name, init = initials(c.name), pic = c.pic or "" }
                end
            end
            model.wafw = recs
            fact.wa_fwi = math.clamp(fact.wa_fwi, 0, math.max(0, #fwd_to - 1))
        end
        local function fwd_open(m)
            if not real(m) then return end
            if m.kind == "deleted" or m.kind == "note" or m.kind == "waiting" or m.kind == "viewonce" or m.kind == "unsupported" then toast("That can't be forwarded"); return end
            fwd_on = m
            text.wa_fwd_q = ""
            fact.wa_fwi = 0
            fwd_list()
            fact.wa_fwd = true
        end
        on("wa_fwd_open", function() fwd_open(under_cursor()) end)
        on("text:wa_fwd_q", function() fact.wa_fwi = 0; fwd_list() end)
        on("wa_fwd_move", function(d) fact.wa_fwi = math.clamp(fact.wa_fwi + d, 0, math.max(0, #fwd_to - 1)) end)
        on("wa_fwd_pick", function(i)
            local c, m = fwd_to[i + 1], fwd_on
            fact.wa_fwd = false
            if not c or not m or not open_jid then return end
            toast("Forwarding to " .. c.name .. "…")
            send({ op = "forward", jid = open_jid, id = m.id, to = c.jid })
        end)

        -- ── searching the chat (/) ──
        local hits, hit_i, asked_q, go_when_found = {}, 0, nil, false
        local find_n = 0
        local function q_now() return (string.gsub(string.gsub(text.wa_cq or "", "^%s+", ""), "%s+$", "")) end
        on("text:wa_cq", function()
            find_n += 1
            local n = find_n
            after(220, function()
                if n ~= find_n or not open_jid then return end
                asked_q = q_now()
                hits = {}
                if asked_q == "" then text.wa_cs_t = ""; return end
                send({ op = "find", jid = open_jid, q = asked_q })
            end)
        end)
        -- The row a message is drawn on (1-based), and how many messages are drawn below it.
        local function row_of_id(id)
            for r = 1, nrows do
                local m = rows_of[r]
                if m and m.id == id then
                    local below = 0
                    for k = r + 1, nrows do if rows_of[k] then below += 1 end end
                    return r, below
                end
            end
        end
        local want_id = nil
        -- The cursor to it: from the newest, a row a step (as j/k go), so the chat scrolls up to it.
        -- A step is taken once a frame: steps sent faster than the frames come (a busy card) were lost and
        -- the cursor stopped short. So the next goes once the last has landed, until it is on that row
        -- (a step that never lands is sent again after a moment; a day's row passes the cursor on by itself).
        local step_n = 0
        local function step_to(id)
            local r = row_of_id(id)
            if not r then return false end
            fact.wa_typing = false
            fact.wa_focus = true
            emit("wa_last")
            step_n += 1
            local mine, goal, last, waited, n, started = step_n, r - 1, nil, 0, 0, false
            local function tick()
                n += 1
                if mine ~= step_n or n > 600 then return end
                local cur = fact.wa_cur
                -- First the jump to the newest has to land (the cursor may have been anywhere before).
                if not started then
                    if cur ~= nrows - 1 and n < 12 then after(30, tick); return end
                    started = true
                end
                if cur >= 0 and cur <= goal then return end
                if cur ~= last or waited >= 6 then
                    last, waited = cur, 0
                    emit("wa_k")
                else
                    waited += 1
                end
                after(30, tick)
            end
            after(60, tick)
            return true
        end
        local function go_to(id)
            if step_to(id) then return end
            want_id = id                -- far back: the part around it first
            send({ op = "around", jid = open_jid, id = id })
        end
        X.around = function(d)
            if d.jid ~= open_jid or d.id ~= want_id then return end
            want_id = nil
            msgs = d.msgs or {}
            detached = not d.newest
            fact.wa_detached = detached
            if not detached then cache[d.jid] = msgs end
            start = 1
            snap()
            fact.wa_cur = -1
            msgs_show()
            fact.wa_seq = fact.wa_seq + 1
            after(400, function() step_to(d.id) end)
        end
        local function show_hit()
            if #hits == 0 then
                text.wa_cs_t = asked_q and asked_q ~= "" and "No results" or ""
                return
            end
            text.wa_cs_t = hit_i .. " of " .. #hits
            fact.wa_csr = true
            go_to(hits[hit_i].id)
        end
        X.found = function(d)
            if d.jid ~= open_jid or d.q ~= q_now() then return end
            hits = d.hits or {}
            hit_i = 0
            text.wa_cs_t = #hits == 0 and "No results" or (#hits == 1 and "1 found" or (#hits .. " found"))
            if go_when_found then
                go_when_found = false
                hit_i = #hits > 0 and 1 or 0
                show_hit()
            end
        end
        on("wa_cs_go", function(dir)
            if q_now() == "" then fact.wa_csr = false; return end
            -- Asked, and not answered yet (or still being written): it goes there once it is.
            if #hits == 0 or asked_q ~= q_now() then
                if dir == 0 then go_when_found = true end
                return
            end
            if dir == 0 then hit_i = 1
            elseif dir > 0 then hit_i = math.min(#hits, hit_i + 1)
            else hit_i = math.max(1, hit_i - 1) end
            show_hit()
        end)
        local function cs_close()
            fact.wa_cs = false
            fact.wa_csr = false
            hits, hit_i, asked_q, go_when_found = {}, 0, nil, false
            text.wa_cq = ""
            text.wa_cs_t = ""
        end
        on("wa_cs_close", cs_close)
        -- The command line's :search: the chat's search, asked at once and taken to its first hit.
        X.search = function(words)
            fact.wa_typing = false
            fact.wa_focus = true
            fact.wa_cs = true
            text.wa_cq = words
            asked_q, hits, hit_i, go_when_found = words, {}, 0, true
            send({ op = "find", jid = open_jid, q = words })
        end

        -- The pointer's: the bar beside a message, or its menu (row × 10 + what it does).
        local ACT = { rx_open, reply_to, fwd_open, yank, save, edit, del_ask, open_media, retry, [0] = save_album }
        on("wa_act", function(v)
            local m = rows_of[v // 10 + 1]
            local f = ACT[v % 10]
            if m and f then f(m) end
        end)
        -- A reply's quoted message pressed: to the original. By its id when the helper says it; else the
        -- nearest earlier message from the same side whose first line is what the quote shows.
        -- ── voice notes, played in their bubble ──
        -- The scene shows where it is (`wa_vplay` the row, `wa_vgo` running, `wa_vfrom` where this run
        -- began; it counts on from there itself at `wa_vspeed`, `wa_vseq` saying a run began). Pausing,
        -- jumping and changing the speed start mpv again from the place; at its end, the next voice note
        -- from the same side plays (iMessage's). Kept by id, so rows coming in above don't lose it.
        local vp = { id = nil, from = 0, started = 0, speed = 1, gen = 0, tick = nil, want = nil }
        local function vp_secs(m)
            local s = tonumber(m.secs) or 0
            if s <= 0 then
                local mm, ss = string.match(m.text or "", "(%d+):(%d%d)%s*$")
                s = mm and (tonumber(mm) * 60 + tonumber(ss)) or 0
            end
            return math.max(1, s)
        end
        local function vp_row()
            for r = 1, nrows do local m = rows_of[r]; if m and m.id == vp.id then return r - 1, m end end
        end
        local function vp_pos()
            if not fact.wa_vgo then return vp.from end
            return vp.from + (os.clock() - vp.started) * vp.speed
        end
        local function vp_left(m) local l = math.max(0, math.floor(vp_secs(m) - vp_pos() + 0.5)); text.wa_vleft = string.format("%d:%02d", l // 60, l % 60) end
        local function vp_halt()
            vp.gen += 1
            if vp.tick then cancel(vp.tick); vp.tick = nil end
            if player then kill(player); player = nil end
        end
        local function vp_done()
            vp_halt()
            vp.id = nil
            fact.wa_vgo = false
            fact.wa_vplay = -1
        end
        local vp_start
        vp_start = function(i, m, from)
            vp_halt()
            vp.id = m.id
            if not has_file(m) then
                -- Not here yet: fetched, then played from there.
                vp.want = { id = m.id, from = from }
                fact.wa_vplay, fact.wa_vgo, fact.wa_vfrom = i, false, from
                fact.wa_vseq = fact.wa_vseq + 1
                want_open[m.id] = "voice"
                send({ op = "media", jid = open_jid, id = m.id })
                return
            end
            local gen = vp.gen
            vp.from, vp.started = from, os.clock()
            fact.wa_vfrom, fact.wa_vplay, fact.wa_vgo, fact.wa_vspeed = from, i, true, vp.speed
            fact.wa_vseq = fact.wa_vseq + 1
            vp_left(m)
            vp.tick = every(250, function() local _, mm = vp_row(); if mm then vp_left(mm) end end)
            player = spawn("mpv", { "--no-config", "--no-video", "--really-quiet", "--no-input-terminal",
                "--start=" .. string.format("%.2f", from), "--speed=" .. vp.speed, m.file }, function() end, function()
                if gen ~= vp.gen then return end      -- stopped here (paused, moved, sped up): not its end
                player = nil
                local r = vp_row()
                vp_done()
                -- The next one, when it is a voice note from the same side.
                local nxt = r and rows_of[r + 2]
                if nxt and nxt.kind == "audio" and nxt.me == m.me then vp_start(r + 1, nxt, 0) end
            end)
        end
        X.voice_came = function(path)
            local w = vp.want
            vp.want = nil
            if not w or w.id ~= vp.id then return end
            local i, m = vp_row()
            if m then m.file = m.file ~= "" and m.file or path; vp_start(i, m, w.from) end
        end
        X.voice_toggle = function(i)
            local m = rows_of[i + 1]
            if not m then return end
            if vp.id == m.id then
                if fact.wa_vgo then
                    local pos = vp_pos()
                    vp_halt()
                    vp.from = pos
                    fact.wa_vgo, fact.wa_vfrom = false, pos
                    fact.wa_vseq = fact.wa_vseq + 1
                else
                    vp_start(i, m, vp.from >= vp_secs(m) - 0.3 and 0 or vp.from)
                end
                return
            end
            vp_start(i, m, 0)
        end
        on("wa_vseek", function(v)
            local i, k = v // 1000, v % 1000
            local m = rows_of[i + 1]
            if m and m.kind == "audio" then vp_start(i, m, vp_secs(m) * k / 1000) end
        end)
        on("wa_vspeed_cycle", function()
            vp.speed = vp.speed == 1 and 1.5 or (vp.speed == 1.5 and 2 or 1)
            fact.wa_vspeed = vp.speed
            local i, m = vp_row()
            if m and fact.wa_vgo then vp_start(i, m, vp_pos()) end
        end)
        X.voice_rows = function()
            if not vp.id then return end
            local i = vp_row()
            if i then fact.wa_vplay = i else vp_done() end   -- gone from what is drawn (another chat): it stops
        end

        -- A card pressed (row × 10 + what): a poll's option (0–5) votes, or takes ours back — shown at
        -- once, the helper's answer then drawing it as it is; a place or an event opens in the browser;
        -- a document opens; a contact's Message (7) goes to their chat and Copy Number (8) copies it; an
        -- invitation's Join (7) joins.
        on("wa_card", function(v)
            local i, k = v // 10, v % 10
            local m = rows_of[i + 1]
            local c = m and type(m.card) == "table" and m.card or nil
            if not c or string.sub(m.id, 1, 4) == "tmp-" then return end
            if c.k == "poll" and k < 6 then
                local o = c.opts and c.opts[k + 1]
                if not o then return end
                local function count(x, d) x.n = math.max(0, (tonumber(x.n) or 0) + d) end
                local had = false
                for _, x in ipairs(c.opts) do had = had or x.on == true end
                if c.multi then
                    o.on = not o.on; count(o, o.on and 1 or -1)
                else
                    local was = o.on == true
                    for _, x in ipairs(c.opts) do if x.on then x.on = false; count(x, -1) end end
                    if not was then o.on = true; count(o, 1) end
                end
                local has = false
                for _, x in ipairs(c.opts) do has = has or x.on == true end
                c.voters = math.max(0, (tonumber(c.voters) or 0) + (has and 1 or 0) - (had and 1 or 0))
                msgs_show()
                send({ op = "vote", jid = open_jid, id = m.id, opt = k })
            elseif (c.k == "loc" or c.k == "event") and k == 9 then
                local u = c.url or ""
                if string.match(u, "^https?://") then
                    run("xdg-open", { u }, nil, { output = false })
                    fact.app = "none"
                end
            elseif c.k == "doc" and k == 9 then
                if not look_row(i) then open_media(m) end
            elseif c.k == "contact" and (k == 8 or k == 7 and (c.jid or "") == "") then
                run("wl-copy", { c.tel or "" }, nil, { output = false })
                toast("Number copied")
            elseif c.k == "contact" and k == 7 then
                local found = false
                for j, x in ipairs(shown) do
                    if x.jid == c.jid then choose(j - 1); found = true; break end
                end
                if not found then
                    run("wl-copy", { c.tel or "" }, nil, { output = false })
                    toast("No chat with " .. (c.name or "them") .. " yet · number copied")
                end
            elseif c.k == "invite" and k == 7 then
                send({ op = "join", jid = open_jid, id = m.id })
                toast("Joining…")
            end
        end)
        -- A link's card pressed: where it goes, in the browser.
        on("wa_link_at", function(i)
            local m = rows_of[i + 1]
            local u = m and (m.lurl or "") or ""
            if string.match(u, "^https?://") then
                run("xdg-open", { u }, nil, { output = false })
                fact.app = "none"
            end
        end)
        on("wa_qjump", function(i)
            local m = rows_of[i + 1]
            if not m or (m.qtext or "") == "" then return end
            if (m.qid or "") ~= "" then go_to(m.qid); return end
            local mine, q = m.qfrom == "You", m.qtext
            local q_open = string.gsub(q, "…$", "")
            for k = #msgs, 1, -1 do
                local c = msgs[k]
                if c.ts <= m.ts and c.id ~= m.id and c.me == mine then
                    local line = string.match(c.text or "", "^[^\n]*") or ""
                    if line == q or (q_open ~= q and string.sub(line, 1, #q_open) == q_open) then go_to(c.id); return end
                end
            end
        end)

        -- Another chat: what was over this one goes.
        X.leave = function()
            fact.wa_menu = -1
            fact.wa_gal = false
            fact.wa_rx = false
            fact.wa_del = 0
            fact.wa_fwd = false
            fact.wa_who = false
            cs_close()
            want_id = nil
        end

        -- ── voice notes (v): held, it records until let go; tapped, until Enter ──
        local source = nil
        local function ask_source(then_)
            run("pactl", { "get-default-source" }, function(out, code)
                local s = string.match(out or "", "^%s*(%S+)")
                if code == 0 and s then source = s end
                if then_ then then_() end
            end)
        end
        ask_source()
        local rec = nil     -- { proc, path, jid, started, long, free }
        local rec_n = 0
        local function rec_stop(keep)
            local r = rec
            if not r then return end
            rec = nil
            if r.tick then cancel(r.tick); r.tick = nil end
            fact.wa_rec = false
            fact.wa_rec_free = false
            r.keep = keep
            if r.proc then
                write(r.proc, "q")
                after(3000, function() if not r.done then kill(r.proc) end end)
            end
        end
        local function rec_done(r)
            r.done = true
            local secs = os.time() - r.started
            if not r.keep or secs < 1 then
                run("rm", { "-f", r.path }, nil, { output = false })
                if r.keep then toast("Hold v to record a voice note") end
                return
            end
            if r.jid ~= open_jid then return end
            if detached then X.newest() end
            tmp_n += 1
            local tmp = "tmp-" .. tmp_n
            cache[r.jid] = cache[r.jid] or msgs
            msgs = cache[r.jid]
            msgs[#msgs + 1] = { id = tmp, me = true, from = "", text = string.format("Voice message · %d:%02d", secs // 60, secs % 60), ts = os.time(),
                kind = "audio", media = "", w = 0, h = 0, st = 0, qfrom = "", qtext = "" }
            msgs_show()
            fact.wa_mine = fact.wa_mine + 1
            local req = { op = "file", jid = r.jid, path = r.path, caption = "", tmp = tmp, quote = "", ptt = true, secs = secs }
            msgs[#msgs].again = req
            send(req)
        end
        local function can_rec()
            return looking() and open_jid ~= nil and wa_state == "ok" and not fact.wa_typing and not fact.wa_search
                and not fact.wa_gal and not fact.wa_ql and not fact.wa_rx and fact.wa_del == 0 and not fact.wa_fwd and not fact.wa_who
                and not fact.wa_cs and not (fact.side and fact.side_focus)
        end
        local function rec_start()
            rec_n += 1
            local r = { path = PASTE .. "/voice-" .. os.time() .. "-" .. rec_n .. ".ogg", jid = open_jid, started = os.time(), long = false, free = false }
            rec = r
            r.tick = every(250, X.rec_tick)   -- its clock, only while it records
            fact.wa_rec = true
            fact.wa_rec_free = false
            text.wa_rec_t = "0:00"
            after(450, function() if rec == r then r.long = true end end)
            local function go()
                if rec ~= r and r.keep == nil then return end
                if not source then toast("No microphone found"); rec_stop(false); return end
                r.proc = spawn("ffmpeg", { "-hide_banner", "-loglevel", "error", "-f", "pulse", "-i", source, "-ac", "1", "-ar", "48000",
                    "-c:a", "libopus", "-b:a", "32k", "-application", "voip", "-y", r.path },
                    function() end, function() rec_done(r) end, { stdin = "open" })
                if r.keep ~= nil then write(r.proc, "q") end     -- let go of already
            end
            if source then go() else ask_source(go) end
        end
        X.rec_tick = function()
            if not rec then return end
            local s = os.time() - rec.started
            text.wa_rec_t = string.format("%d:%02d", s // 60, s % 60)
            if s >= 15 * 60 then rec_stop(true) end
        end
        on("key_down", function(name)
            if name ~= "v" then return end
            if rec then
                if rec.free then rec_stop(true) end
                return
            end
            if can_rec() then rec_start() end
        end)
        on("key_up", function(name)
            if name ~= "v" or not rec or rec.free then return end
            if rec.long then
                rec_stop(true)
            else
                rec.free = true
                fact.wa_rec_free = true
            end
        end)
        on("wa_rec_tap", function()
            if rec then rec_stop(true); return end
            fact.wa_typing = false
            if not can_rec() then return end
            rec_start()
            rec.free = true
            fact.wa_rec_free = true
        end)
        on("wa_rec_send", function() rec_stop(true) end)
        on("wa_rec_cancel", function() rec_stop(false) end)
        on("fact:expanded", function(e) if not e then rec_stop(false) end end)
    end)()

    hook.stage = function(path) stage(path) end
    hook.insert = function(words)
        if (words or "") == "" then return end
        insert("wa_in", words)    -- at its cursor (kept while a picker was over it); told back as `text:wa_in`
        fact.wa_has_in = true
        fact.wa_typing = true
    end
    hook.open = function(jid)
        text.wa_find = ""
        fact.wa_focus = false
        fact.app = "wa"
        fact.expanded = false
        filter()
        for i, c in ipairs(shown) do if c.jid == jid then choose(i - 1) end end
    end
    hook.act = function(jid, key)
        if key == "reply" then
            hook.open(jid)
            fact.wa_typing = true
        elseif key == "read" then
            send({ op = "read", jid = jid })
        elseif key == "decline" and X.decline then
            X.decline(jid)
        elseif key == "ignore" and X.ignore then
            X.ignore(jid)
        end
    end

    -- A call ringing: an urgent banner (it stays until it stops ringing) with Decline, the phone's ring
    -- (not with Do Not Disturb), and "Calling…" in the chat. A linked device cannot answer: the phone does.
    ;(function()
        local ringing = {}        -- call id → what the helper said
        local bell = nil          -- the ring playing now
        local RING = "/usr/share/sounds/freedesktop/stereo/phone-incoming-call.oga"
        local ignored = {}        -- calls let ring on the phone only: no ring here, no banner again
        local function any()
            for id in pairs(ringing) do if not ignored[id] then return true end end
            return false
        end
        local function ring()
            if bell or not any() or fact.dnd then return end
            bell = spawn("pw-play", { RING }, function() end, function()
                bell = nil
                after(700, ring)
            end)
        end
        X.ringing = function(jid)
            for _, d in pairs(ringing) do if d.jid == jid then return d end end
            return nil
        end
        -- Ignore: it rings on in the phone (the caller sees nothing); here, silence.
        X.ignore = function(jid)
            for id, d in pairs(ringing) do
                if d.jid == jid then ignored[id] = true end
            end
            if not any() and bell then kill(bell); bell = nil end
        end
        -- Flicked away (a scene rule; the logic's own `fact.banner = false` is not heard here): ignored.
        on("fact:banner", function(b)
            if not b and S.note() and S.note().call and ringing[S.note().call] then X.ignore(S.note().jid) end
        end)
        X.decline = function(jid)
            for id, d in pairs(ringing) do
                if d.jid == jid then send({ op = "decline", id = id }) end
            end
        end
        X.call = function(d)
            if d.on then
                ringing[d.id] = d
                local pic = ""
                for _, c in ipairs(chats) do if c.jid == d.jid then pic = c.pic or "" end end
                show_banner({
                    wa = true, call = d.id, jid = d.jid, id = -1, app = S.name, icon = ICON, urgency = 2, image = pic,
                    title = (d.name or "") ~= "" and d.name or S.name,
                    body = (d.video and "📹 Incoming video call" or "📞 Incoming voice call") .. " · answer on your phone",
                    actions = { { key = "decline", label = "Decline" }, { key = "ignore", label = "Ignore" }, { key = "reply", label = "Message" } },
                })
                ring()
            else
                ringing[d.id] = nil
                ignored[d.id] = nil
                if not any() and bell then kill(bell); bell = nil end
                if S.note() and S.note().call == d.id then
                    fact.banner = false
                    S.drop_note()
                end
            end
            header()
        end
    end)()
    every(60000, function() if looking() then list_show() end end)   -- "Yesterday" comes at midnight

    -- What a service adds of its own (Instagram's stories, stories.luau) is given what it needs here.
    if S.extend then
        S.extend({ fact = fact, text = text, model = model, on = on, emit = emit, send = send, X = X, toast = toast,
            chosen = function() return shown[sel + 1] end })
    end
end
