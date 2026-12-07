package main

// The cache of chats and messages (msgs.db), and the rows the island is
// handed: the same tables and the same JSON as lumen-wa's, so the one view
// draws both. What a message's media is (where Instagram serves it, what a
// share points at) is kept as JSON in `raw` (a `src`).

import (
	"encoding/json"
	"strconv"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"sync"
)

func schema() {
	db.Exec(`CREATE TABLE IF NOT EXISTS chats (
		jid TEXT PRIMARY KEY, name TEXT NOT NULL DEFAULT '', unread INTEGER NOT NULL DEFAULT 0,
		ts INTEGER NOT NULL DEFAULT 0, grp INTEGER NOT NULL DEFAULT 0, muted INTEGER NOT NULL DEFAULT 0,
		pinned INTEGER NOT NULL DEFAULT 0, archived INTEGER NOT NULL DEFAULT 0,
		long TEXT NOT NULL DEFAULT '', pic TEXT NOT NULL DEFAULT '', seen INTEGER NOT NULL DEFAULT 0,
		theirs INTEGER NOT NULL DEFAULT 0, cursor TEXT NOT NULL DEFAULT '', cts INTEGER NOT NULL DEFAULT 0,
		done INTEGER NOT NULL DEFAULT 0)`)
	db.Exec(`CREATE TABLE IF NOT EXISTS msgs (
		chat TEXT NOT NULL, id TEXT NOT NULL, sender TEXT NOT NULL DEFAULT '', sname TEXT NOT NULL DEFAULT '',
		me INTEGER NOT NULL DEFAULT 0, text TEXT NOT NULL DEFAULT '', ts INTEGER NOT NULL DEFAULT 0,
		kind TEXT NOT NULL DEFAULT 'text', media TEXT NOT NULL DEFAULT '', w INTEGER NOT NULL DEFAULT 0,
		h INTEGER NOT NULL DEFAULT 0, st INTEGER NOT NULL DEFAULT 0, seen INTEGER NOT NULL DEFAULT 1,
		raw BLOB, qfrom TEXT NOT NULL DEFAULT '', qtext TEXT NOT NULL DEFAULT '',
		edited INTEGER NOT NULL DEFAULT 0, qid TEXT NOT NULL DEFAULT '', PRIMARY KEY (chat, id))`)
	db.Exec(`CREATE INDEX IF NOT EXISTS msgs_ts ON msgs (chat, ts)`)
	// A one-to-one chat's other person (their Instagram id): their face gets a ring while their story is new.
	db.Exec(`ALTER TABLE chats ADD COLUMN peer TEXT NOT NULL DEFAULT ''`)
	// A message request (Instagram's PENDING folder, or SPAM: its hidden requests): shown apart until accepted.
	db.Exec(`ALTER TABLE chats ADD COLUMN request INTEGER NOT NULL DEFAULT 0`)
	// How far each of the others has read (a group's "Seen by"), in ms.
	db.Exec(`CREATE TABLE IF NOT EXISTS reads (chat TEXT NOT NULL, who TEXT NOT NULL, ms INTEGER NOT NULL DEFAULT 0, PRIMARY KEY (chat, who))`)
	db.Exec(`CREATE TABLE IF NOT EXISTS reacts (chat TEXT NOT NULL, msg TEXT NOT NULL, sender TEXT NOT NULL,
		emoji TEXT NOT NULL, ts INTEGER NOT NULL DEFAULT 0, PRIMARY KEY (chat, msg, sender))`)
	db.Exec(`CREATE TABLE IF NOT EXISTS users (fbid TEXT PRIMARY KEY, igid TEXT NOT NULL DEFAULT '',
		name TEXT NOT NULL DEFAULT '', pic TEXT NOT NULL DEFAULT '')`)
	db.Exec(`CREATE TABLE IF NOT EXISTS saved (chat TEXT NOT NULL, id TEXT NOT NULL, path TEXT NOT NULL, PRIMARY KEY (chat, id))`)
}

// Where a message's media is, as Instagram serves it (its links expire: a
// chat fetched again brings new ones), and what a share points at.
type src struct {
	URL   string    `json:"url,omitempty"`  // the whole file
	FBID  string    `json:"fbid,omitempty"` // the upload on Instagram's side (forwarding sends it again)
	Prev  string    `json:"prev,omitempty"` // a picture of it
	Secs  int       `json:"secs,omitempty"`
	Wave  []float64 `json:"wave,omitempty"` // a voice note's levels, 0–1
	Share *share    `json:"share,omitempty"`
	Link  *link     `json:"link,omitempty"`
}

// A link's card (a page, a profile, a song): as lumen-wa's link previews are drawn.
type link struct {
	URL   string `json:"url"`
	Title string `json:"title,omitempty"`
	Desc  string `json:"desc,omitempty"`
	Site  string `json:"site,omitempty"`
	Pic   string `json:"pic,omitempty"` // where Instagram serves its picture
	W     int    `json:"w,omitempty"`
	H     int    `json:"h,omitempty"`
}

// A reel, post or story sent in a chat: what to fetch to play it.
type share struct {
	Kind    string `json:"kind"` // reel, post, story
	MediaID string `json:"media,omitempty"`
	Code    string `json:"code,omitempty"` // the shortcode (instagram.com/reel/<code>)
	ReelID  string `json:"reel,omitempty"` // a story: whose
	Owner   string `json:"owner,omitempty"`
	URL     string `json:"url,omitempty"`
	Face    string `json:"face,omitempty"`    // the owner's picture (where Instagram serves it)
	Caption string `json:"caption,omitempty"` // what they wrote under it (comes once it has been fetched)
	Eye     string `json:"eye,omitempty"`     // "Replied to your story", "Mentioned you in their story"
	Note    string `json:"note,omitempty"`    // what they wrote with it (a reply to a story)
	Secs    int    `json:"secs,omitempty"`    // a reel's length (once fetched)
	Is      string `json:"is,omitempty"`      // what it turned out to be once fetched: "video" or "image"
}

type row struct {
	Chat, ID, Sender, SName string
	Me                      bool
	Text                    string
	TS                      int64
	Kind, Media             string
	W, H, St                int
	Seen                    bool
	QFrom, QText, QID       string
	Edited                  bool
	Src                     src
	stub                    bool // made from the inbox's stand-in (Instagram's preview words only): never over a whole one
}

const rowCols = `chat, id, sender, sname, me, text, ts, kind, media, w, h, st, seen, qfrom, qtext, edited, qid, raw`

func scanRow(s interface{ Scan(...any) error }) (row, error) {
	var r row
	var me, seen, edited int
	var raw []byte
	err := s.Scan(&r.Chat, &r.ID, &r.Sender, &r.SName, &me, &r.Text, &r.TS, &r.Kind, &r.Media, &r.W, &r.H, &r.St, &seen, &r.QFrom, &r.QText, &edited, &r.QID, &raw)
	r.Me, r.Seen, r.Edited = me != 0, seen != 0, edited != 0
	if len(raw) > 0 {
		json.Unmarshal(raw, &r.Src)
	}
	return r, err
}

func loadRow(jid, id string) (row, bool) {
	r, err := scanRow(db.QueryRow(`SELECT `+rowCols+` FROM msgs WHERE chat = ? AND id = ?`, jid, id))
	return r, err == nil
}

// A message kept, or kept again as it is now (its links renewed, its text
// edited); what the island was told of it (media fetched, seen, st) stays.
// New: true when it was not here before.
func (r row) put() bool {
	// A share's caption and length come only once it has been fetched: a fresher copy of the
	// message (without them) keeps them.
	if sh := r.Src.Share; sh != nil {
		if old, ok := loadRow(r.Chat, r.ID); ok && old.Src.Share != nil {
			sh.Caption = cmpOr(sh.Caption, old.Src.Share.Caption)
			if sh.Secs == 0 {
				sh.Secs = old.Src.Share.Secs
			}
			sh.Is = cmpOr(sh.Is, old.Src.Share.Is)
		}
		if sh.Is != "" {
			r.Kind = sh.Is // a post that is a video (learnt when it was opened) stays one
		}
	}
	raw, _ := json.Marshal(r.Src)
	var had int
	db.QueryRow(`SELECT COUNT(*) FROM msgs WHERE chat = ? AND id = ?`, r.Chat, r.ID).Scan(&had)
	if had > 0 && r.stub {
		return false // the inbox's stand-in: what is here already is the whole message
	}
	if had > 0 {
		// The inbox's own copies are stubs (who sent them, what they are, may be missing): a fuller one corrects them.
		res, err := db.Exec(`UPDATE msgs SET text = ?, kind = ?, w = ?, h = ?, raw = ?, edited = MAX(edited, ?), st = MAX(st, ?),
			me = ?, sender = CASE WHEN ? NOT IN ('', '0') THEN ? ELSE sender END,
			sname = CASE WHEN ? != '' THEN ? ELSE sname END,
			qid = CASE WHEN ? != '' THEN ? ELSE qid END, qfrom = CASE WHEN ? != '' THEN ? ELSE qfrom END,
			qtext = CASE WHEN ? != '' THEN ? ELSE qtext END
			WHERE chat = ? AND id = ? AND kind != 'deleted'`,
			r.Text, r.Kind, r.W, r.H, raw, b2i(r.Edited), r.St, b2i(r.Me), r.Sender, r.Sender, r.SName, r.SName,
			r.QID, r.QID, r.QFrom, r.QFrom, r.QText, r.QText, r.Chat, r.ID)
		if os.Getenv("LUMEN_IG_DEBUG") != "" || err != nil {
			n := int64(-1)
			if res != nil {
				n, _ = res.RowsAffected()
			}
			fmt.Fprintf(os.Stderr, "lumen-ig put %s kind=%s rows=%d err=%v\n", r.ID, r.Kind, n, err)
		}
		return false
	}
	db.Exec(`INSERT OR IGNORE INTO msgs (chat, id, sender, sname, me, text, ts, kind, media, w, h, st, seen, raw, qfrom, qtext, qid, edited)
		VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`,
		r.Chat, r.ID, r.Sender, r.SName, b2i(r.Me), r.Text, r.TS, r.Kind, r.Media, r.W, r.H, r.St, b2i(r.Seen), raw,
		r.QFrom, r.QText, r.QID, b2i(r.Edited))
	return true
}

func (r row) json() map[string]any {
	react, mine := reactionsOf(r.Chat, r.ID)
	m := map[string]any{"id": r.ID, "me": r.Me, "from": r.SName, "text": r.Text, "ts": r.TS,
		"kind": r.Kind, "media": r.Media, "w": r.W, "h": r.H, "st": r.St, "qfrom": r.QFrom, "qtext": r.QText,
		"react": react, "mine": mine, "edited": r.Edited, "pic": r.pic(), "file": r.file(), "qpic": r.qpic(), "qid": r.QID}
	if p := savedPath(r.Chat, r.ID); p != "" {
		m["saved"] = p
	}
	if r.Kind == "audio" {
		secs, bars, wave := voiceOf(r)
		m["secs"], m["bars"], m["wave"] = secs, bars, wave
	}
	// A reel, post or story: drawn as a card of its own (whose, what, its caption), not as a picture
	// with words under it.
	if sh := r.Src.Share; sh != nil {
		face := ""
		if sh.Owner != "" {
			p := mediaPath("ow-"+safe(sh.Owner), ".jpg")
			if exists(p) {
				face = p
			} else if sh.Face != "" {
				chat, id := r.Chat, r.ID
				go func() {
					fetchFace(sh.Face, p, "-")
					if exists(p) {
						changed(chat, id)
					}
				}()
			}
		}
		m["share"] = map[string]any{"kind": sh.Kind, "owner": sh.Owner, "caption": sh.Caption, "eye": sh.Eye, "face": face, "secs": sh.Secs, "note": sh.Note}
	}
	// A link, a profile, a song: its card, as lumen-wa sends a link's (its picture fetched once).
	if l := r.Src.Link; l != nil {
		m["lurl"], m["lsite"], m["ltitle"], m["ldesc"], m["lw"], m["lh"] = l.URL, l.Site, l.Title, l.Desc, l.W, l.H
		if p := mediaPath(r.ID, "-l.jpg"); exists(p) {
			m["lpic"] = p
		} else if l.Pic != "" {
			chat, id, u := r.Chat, r.ID, l.Pic
			go func() {
				if download(u, p, "", "") == nil {
					changed(chat, id)
				}
			}()
		}
	}
	// Ours, in a group: who has seen it (their names, as the app's "Seen by").
	if r.Me && isGroup(r.Chat) {
		if names := seenBy(r.Chat, r.TS); names != "" {
			m["seenby"] = names
		}
	}
	// In a group, who said it, and their face.
	if !r.Me && r.Sender != "" && isGroup(r.Chat) {
		m["sjid"] = r.Sender
		m["spic"] = userPic(r.Sender)
	}
	return m
}

var groups sync.Map // jid → is a group (asked of the store once)

func isGroup(jid string) bool {
	if v, ok := groups.Load(jid); ok {
		return v.(bool)
	}
	var g int
	db.QueryRow(`SELECT grp FROM chats WHERE jid = ?`, jid).Scan(&g)
	groups.Store(jid, g == 1)
	return g == 1
}

func mediaPath(id, suffix string) string { return filepath.Join(cacheDir, "media", safe(id)+suffix) }

func previewPath(id string) string { return mediaPath(id, "-p.jpg") }

// What the chat draws for it: its picture once here (a sticker is its own file).
func (r row) pic() string {
	switch r.Kind {
	case "sticker":
		if r.Media != "" && exists(r.Media) {
			return r.Media
		}
		fallthrough
	case "image", "video":
		if p := previewPath(r.ID); exists(p) {
			return p
		}
	}
	return ""
}

// The whole file, once it is here.
func (r row) file() string {
	if r.Media != "" && exists(r.Media) {
		return r.Media
	}
	return ""
}

// The picture of the message it answers, small.
func (r row) qpic() string {
	if r.QID == "" {
		return ""
	}
	if q, ok := loadRow(r.Chat, r.QID); ok {
		return q.pic()
	}
	return ""
}

func exists(path string) bool {
	_, err := os.Stat(path)
	return err == nil
}

func safe(s string) string {
	return strings.Map(func(r rune) rune {
		if r >= 'a' && r <= 'z' || r >= 'A' && r <= 'Z' || r >= '0' && r <= '9' || r == '-' || r == '_' {
			return r
		}
		return '_'
	}, s)
}

func b2i(b bool) int {
	if b {
		return 1
	}
	return 0
}

// Messages, oldest first, from a newest-first query.
func queryMsgs(q string, args ...any) []map[string]any {
	list := []map[string]any{}
	rows, err := db.Query(q, args...)
	if err != nil {
		return list
	}
	// Read whole before each becomes JSON: that asks the store again, and it has one connection.
	var got []row
	for rows.Next() {
		if r, err := scanRow(rows); err == nil {
			got = append(got, r)
		}
	}
	rows.Close()
	for i := len(got) - 1; i >= 0; i-- {
		list = append(list, got[i].json())
	}
	return list
}

func sendMsgs(jid string) {
	list := queryMsgs(`SELECT `+rowCols+` FROM msgs WHERE chat = ? ORDER BY ts DESC, rowid DESC LIMIT 60`, jid)
	emit(map[string]any{"t": "msgs", "jid": jid, "msgs": list})
	go fetchPictures(jid, list)
}

// The 60 before a message: scrolling up. Past what is kept, Instagram is asked (older.go).
func sendOlder(jid, before string) {
	q := `SELECT ` + rowCols + ` FROM msgs WHERE chat = ? AND (ts, rowid) <
		(SELECT ts, rowid FROM msgs WHERE chat = ? AND id = ?) ORDER BY ts DESC, rowid DESC LIMIT 60`
	list := queryMsgs(q, jid, jid, before)
	if len(list) < 60 && fetchOlder(jid) {
		list = queryMsgs(q, jid, jid, before)
	}
	emit(map[string]any{"t": "older", "jid": jid, "msgs": list})
	go fetchPictures(jid, list)
}

// The chat list: pinned, then newest.
var lastChats string // what was sent last: the same list is not sent again

func sendChats() {
	rows, err := db.Query(`SELECT c.jid, c.name, c.unread, c.ts, c.grp, c.muted, c.pinned, c.pic, c.peer, c.request,
			COALESCE((SELECT m.text || char(31) || m.me || char(31) || m.sname || char(31) || m.kind FROM msgs m
				WHERE m.chat = c.jid ORDER BY m.ts DESC, m.rowid DESC LIMIT 1), '')
		FROM chats c WHERE c.archived = 0 AND c.ts > 0 ORDER BY c.pinned DESC, c.ts DESC LIMIT 60`)
	if err != nil {
		return
	}
	total := 0
	list := []map[string]any{}
	for rows.Next() {
		var jid, name, pic, peer, last string
		var unread, ts, grp, muted, pin, req int64
		rows.Scan(&jid, &name, &unread, &ts, &grp, &muted, &pin, &pic, &peer, &req, &last)
		if p := strings.Split(last, "\x1f"); len(p) == 4 {
			last = lastLine(p[0], p[3], p[1] == "1", grp == 1, p[2])
		}
		if pic != "" && !exists(pic) {
			pic = ""
		}
		if muted == 0 && req == 0 {
			total += int(unread) // requests aren't counted: they wait apart, as the app's
		}
		list = append(list, map[string]any{"jid": jid, "name": name, "last": last, "ts": ts,
			"unread": unread, "group": grp == 1, "muted": muted == 1, "pinned": pin == 1, "pic": pic,
			"peer": peer, "story": peer != "" && storyHasRing(peer), "request": req == 1})
	}
	rows.Close()
	b, _ := json.Marshal(map[string]any{"t": "chats", "unread": total, "chats": list})
	if string(b) == lastChats {
		return
	}
	lastChats = string(b)
	outMu.Lock()
	out.Write(b)
	out.WriteByte('\n')
	out.Flush()
	outMu.Unlock()
}

// What the list shows under a chat's name.
func lastLine(text, kind string, me, grp bool, from string) string {
	text = strings.ReplaceAll(text, "\n", " ")
	mark := map[string]string{"image": "📷 ", "video": "🎥 ", "audio": "🎤 "}[kind]
	if text == "" {
		text = map[string]string{"image": "Photo", "video": "Video", "audio": "Voice message", "sticker": "Sticker"}[kind]
	}
	text = mark + text
	if me {
		return "You: " + text
	}
	if grp && from != "" {
		return strings.SplitN(from, " ", 2)[0] + ": " + text
	}
	return text
}

// ── reactions ─────────────────────────────────────────────────────

// The reactions on a message, as the island shows them under it ("👍❤️ 3"), and ours.
func reactionsOf(jid, id string) (string, string) {
	rows, err := db.Query(`SELECT emoji, sender FROM reacts WHERE chat = ? AND msg = ? AND emoji != '' ORDER BY ts`, jid, id)
	if err != nil {
		return "", ""
	}
	defer rows.Close()
	var order []string
	seen := map[string]bool{}
	n := 0
	mine := ""
	for rows.Next() {
		var e, s string
		rows.Scan(&e, &s)
		n++
		if s == "me" {
			mine = e
		}
		if !seen[e] {
			seen[e] = true
			order = append(order, e)
		}
	}
	if n == 0 {
		return "", ""
	}
	if len(order) > 3 {
		order = order[:3]
	}
	sum := strings.Join(order, "")
	if n > 1 {
		sum += fmt.Sprintf(" %d", n)
	}
	return sum, mine
}

func keepReaction(jid, id, who, emoji string, ts int64) {
	if emoji == "" {
		db.Exec(`DELETE FROM reacts WHERE chat = ? AND msg = ? AND sender = ?`, jid, id, who)
	} else {
		db.Exec(`INSERT OR REPLACE INTO reacts (chat, msg, sender, emoji, ts) VALUES (?, ?, ?, ?, ?)`, jid, id, who, emoji, ts)
	}
}

// Who reacted with what, newest first.
func whoReacted(jid, id string) {
	rows, err := db.Query(`SELECT emoji, sender FROM reacts WHERE chat = ? AND msg = ? AND emoji != '' ORDER BY ts DESC`, jid, id)
	if err != nil {
		return
	}
	type one struct{ emoji, sender string }
	var got []one
	for rows.Next() {
		var o one
		if rows.Scan(&o.emoji, &o.sender) == nil {
			got = append(got, o)
		}
	}
	rows.Close()
	list := []map[string]any{}
	for _, o := range got {
		r := map[string]any{"emoji": o.emoji, "me": o.sender == "me", "name": "You", "pic": ""}
		if o.sender != "me" {
			r["name"], r["pic"] = userName(o.sender), userPic(o.sender)
		}
		list = append(list, r)
	}
	emit(map[string]any{"t": "reacts", "jid": jid, "id": id, "list": list})
}

func changed(jid, id string) {
	if r, ok := loadRow(jid, id); ok {
		emit(map[string]any{"t": "msg", "jid": jid, "live": false, "msg": r.json()})
	}
}

// ── people ────────────────────────────────────────────────────────

func keepUser(fbid, igid, name, picURL string) {
	if fbid == "" {
		return
	}
	db.Exec(`INSERT INTO users (fbid, igid, name, pic) VALUES (?, ?, ?, ?)
		ON CONFLICT (fbid) DO UPDATE SET igid = CASE WHEN excluded.igid != '' THEN excluded.igid ELSE igid END,
			name = CASE WHEN excluded.name != '' THEN excluded.name ELSE name END,
			pic = CASE WHEN excluded.pic != '' THEN excluded.pic ELSE pic END`, fbid, igid, name, picURL)
}

func userName(fbid string) string {
	var n string
	db.QueryRow(`SELECT name FROM users WHERE fbid = ?`, fbid).Scan(&n)
	return n
}

// Someone's face, once fetched (pics.go fetches it the first time it is asked for).
func userPic(fbid string) string {
	p := mediaPath("pp-"+fbid, ".jpg")
	if exists(p) {
		return p
	}
	var u string
	db.QueryRow(`SELECT pic FROM users WHERE fbid = ?`, fbid).Scan(&u)
	if u != "" {
		go fetchFace(u, p, "")
	}
	return ""
}

// ── looking back ──────────────────────────────────────────────────

// The words looked for in a chat (what is kept of it): the messages that say them, newest first.
func find(jid, q string) {
	q = strings.TrimSpace(q)
	hits := []map[string]any{}
	if q != "" {
		like := "%" + strings.NewReplacer(`\`, `\\`, `%`, `\%`, `_`, `\_`).Replace(q) + "%"
		rows, err := db.Query(`SELECT id, ts, me, sname, text FROM msgs WHERE chat = ? AND kind IN ('text', 'image', 'video', 'note')
			AND text LIKE ? ESCAPE '\' ORDER BY ts DESC, rowid DESC LIMIT 200`, jid, like)
		if err == nil {
			for rows.Next() {
				var id, from, text string
				var ts int64
				var me int
				rows.Scan(&id, &ts, &me, &from, &text)
				hits = append(hits, map[string]any{"id": id, "ts": ts, "me": me != 0, "from": from, "text": text})
			}
			rows.Close()
		}
	}
	emit(map[string]any{"t": "found", "jid": jid, "q": q, "hits": hits})
}

// A message found far back, and those around it: 30 before it, 8 after.
func around(jid, id string) {
	older := queryMsgs(`SELECT `+rowCols+` FROM msgs WHERE chat = ? AND (ts, rowid) <=
		(SELECT ts, rowid FROM msgs WHERE chat = ? AND id = ?) ORDER BY ts DESC, rowid DESC LIMIT 31`, jid, jid, id)
	newer := queryMsgs(`SELECT `+rowCols+` FROM msgs WHERE chat = ? AND (ts, rowid) >
		(SELECT ts, rowid FROM msgs WHERE chat = ? AND id = ?) ORDER BY ts ASC, rowid ASC LIMIT 9`, jid, jid, id)
	for i, k := 0, len(newer)-1; i < k; i, k = i+1, k-1 {
		newer[i], newer[k] = newer[k], newer[i]
	}
	newest := len(newer) < 9
	if !newest {
		newer = newer[:8]
	}
	all := append(older, newer...)
	emit(map[string]any{"t": "around", "jid": jid, "id": id, "msgs": all, "newest": newest})
	go fetchPictures(jid, all)
}

// A chat's pictures, videos, reels and stickers ("media") or its voice notes ("files"): as lumen-wa sends them.
func gallery(jid, kind string) {
	kinds := `('image', 'video', 'sticker')`
	if kind == "files" {
		kinds = `('doc', 'audio')`
	}
	list := queryMsgs(`SELECT `+rowCols+` FROM msgs WHERE chat = ? AND kind IN `+kinds+` ORDER BY ts ASC, rowid ASC LIMIT 400`, jid)
	emit(map[string]any{"t": "gallery", "jid": jid, "kind": kind, "items": list})
}

func forget(jid, id string) {
	db.Exec(`DELETE FROM msgs WHERE chat = ? AND id = ?`, jid, id)
	db.Exec(`DELETE FROM reacts WHERE chat = ? AND msg = ?`, jid, id)
	emit(map[string]any{"t": "gone", "jid": jid, "id": id})
	touch()
}

func failed(op, jid, id, msg string) {
	emit(map[string]any{"t": "done", "op": op, "ok": false, "jid": jid, "id": id, "msg": msg})
}

// The others in a group who have read up to `ts`: "kaito, M_hiii" (four at most, then "+N").
func seenBy(chat string, ts int64) string {
	rows, err := db.Query(`SELECT r.who, COALESCE(u.name, '') FROM reads r LEFT JOIN users u ON u.fbid = r.who
		WHERE r.chat = ? AND r.ms >= ? ORDER BY r.ms DESC`, chat, ts*1000)
	if err != nil {
		return ""
	}
	var names []string
	for rows.Next() {
		var who, name string
		rows.Scan(&who, &name)
		if who == "me" {
			continue
		}
		names = append(names, cmpOr(strings.SplitN(name, " ", 2)[0], "someone"))
	}
	rows.Close()
	if len(names) > 4 {
		return strings.Join(names[:4], ", ") + fmt.Sprintf(" +%d", len(names)-4)
	}
	return strings.Join(names, ", ")
}

func keepRead(chat string, who int64, ms int64) {
	if who == 0 || mine(who) {
		return
	}
	db.Exec(`INSERT INTO reads (chat, who, ms) VALUES (?, ?, ?) ON CONFLICT (chat, who) DO UPDATE SET ms = MAX(ms, excluded.ms)`,
		chat, strconv.FormatInt(who, 10), ms)
}
