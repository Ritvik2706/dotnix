package main

// Messages that are more than words, each drawn as a card of its own (the row's "card"):
//
//   loc     a place, or one shared live: a map round it (OpenStreetMap's, darkened for the island's
//           glass, made here once into media/<id>-m.jpg), its name and address; pressed, it opens in Maps
//   contact someone's card: their face (if they are on WhatsApp), name and number; Message, Copy
//   poll    the question, every option with how many chose it and whether we did; pressed, a vote
//   event   its day on a small calendar leaf, its name, when and where
//   doc     a document: its first page (the small one it came with) or its type, its name, size, pages
//   invite  an invitation to a group: its picture, name and what was written with it; Join
//
// Votes come encrypted with the poll's own secret (whatsmeow keeps the secrets): they are opened as
// they come, or arrive open in the history the phone sends, and are kept in `votes` — the options
// chosen, as their SHA-256 (that is how WhatsApp names them), per voter. The poll's sender as
// WhatsApp named it (a LID, maybe) is kept in `origin`: a vote is sealed with exactly that name.

import (
	"crypto/sha256"
	"encoding/hex"
	"fmt"
	"image"
	"image/draw"
	"image/png"
	"math"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"strings"
	"sync"
	"time"

	"go.mau.fi/whatsmeow/proto/waE2E"
	"go.mau.fi/whatsmeow/types"
	"go.mau.fi/whatsmeow/types/events"
	"google.golang.org/protobuf/proto"
)

func richSchema() {
	db.Exec(`CREATE TABLE IF NOT EXISTS votes (chat TEXT NOT NULL, poll TEXT NOT NULL, voter TEXT NOT NULL,
		opts TEXT NOT NULL DEFAULT '', ts INTEGER NOT NULL DEFAULT 0, PRIMARY KEY (chat, poll, voter))`)
	db.Exec(`CREATE TABLE IF NOT EXISTS origin (chat TEXT NOT NULL, id TEXT NOT NULL, ochat TEXT NOT NULL,
		osender TEXT NOT NULL, PRIMARY KEY (chat, id))`)
}

// The message as it came (nil when it was not kept).
func rawOf(r row) *waE2E.Message {
	var raw []byte
	db.QueryRow(`SELECT raw FROM msgs WHERE chat = ? AND id = ?`, r.Chat, r.ID).Scan(&raw)
	m := &waE2E.Message{}
	if len(raw) == 0 || proto.Unmarshal(raw, m) != nil {
		return nil
	}
	for m.GetEphemeralMessage().GetMessage() != nil {
		m = m.GetEphemeralMessage().GetMessage()
	}
	if d := m.GetDocumentWithCaptionMessage().GetMessage(); d != nil {
		m = d
	}
	return m
}

// The card a row is drawn as, or nil.
func cardOf(r row) map[string]any {
	switch r.Kind {
	case "location", "contact", "poll", "event", "doc", "invite":
	default:
		return nil
	}
	m := rawOf(r)
	if m == nil {
		return nil
	}
	switch {
	case m.LocationMessage != nil:
		l := m.GetLocationMessage()
		return placeCard(r, l.GetDegreesLatitude(), l.GetDegreesLongitude(), l.GetName(), l.GetAddress(), l.GetURL(), l.GetComment(), l.GetJPEGThumbnail(), false)
	case m.LiveLocationMessage != nil:
		l := m.GetLiveLocationMessage()
		return placeCard(r, l.GetDegreesLatitude(), l.GetDegreesLongitude(), "", "", "", l.GetCaption(), l.GetJPEGThumbnail(), true)
	case m.ContactMessage != nil:
		c := m.GetContactMessage()
		return contactCard(r, c.GetDisplayName(), c.GetVcard(), 0)
	case m.ContactsArrayMessage != nil:
		list := m.GetContactsArrayMessage().GetContacts()
		if len(list) == 0 {
			return nil
		}
		return contactCard(r, list[0].GetDisplayName(), list[0].GetVcard(), len(list)-1)
	case m.EventMessage != nil:
		return eventCard(m.GetEventMessage())
	case m.DocumentMessage != nil:
		return docCard(r, m.GetDocumentMessage())
	case m.GroupInviteMessage != nil:
		g := m.GetGroupInviteMessage()
		pic := ""
		if b := g.GetJPEGThumbnail(); len(b) > 0 {
			pic = keepPic(r.ID, "-g.jpg", b)
		}
		exp := g.GetInviteExpiration()
		return map[string]any{"k": "invite", "name": g.GetGroupName(), "note": g.GetCaption(), "pic": pic,
			"expired": exp > 0 && exp < time.Now().Unix()}
	}
	if p := pollOf(m); p != nil {
		return pollCard(r, p)
	}
	return nil
}

func keepPic(id, suffix string, b []byte) string {
	path := filepath.Join(cacheDir, "media", safe(id)+suffix)
	if !exists(path) && os.WriteFile(path, b, 0o600) != nil {
		return ""
	}
	return path
}

// ── a place ───────────────────────────────────────────────────────

func placeCard(r row, lat, lng float64, name, addr, link, note string, small []byte, live bool) map[string]any {
	if link == "" || !strings.HasPrefix(link, "http") {
		link = fmt.Sprintf("https://www.google.com/maps/search/?api=1&query=%.6f,%.6f", lat, lng)
	}
	c := map[string]any{"k": "loc", "lat": lat, "lng": lng, "name": name, "addr": addr, "url": link, "note": note, "live": live,
		"where": fmt.Sprintf("%.5f, %.5f", lat, lng)}
	if p := mapPath(r.ID); exists(p) {
		c["map"] = p
	} else {
		// The small map the phone sent, until ours is made.
		if len(small) > 0 {
			c["map"] = keepPic(r.ID, "-mt.jpg", small)
		}
		go makeMap(r.Chat, r.ID, lat, lng)
	}
	return c
}

func mapPath(id string) string { return filepath.Join(cacheDir, "media", safe(id)+"-m.jpg") }

const (
	mapW, mapH = 600, 300 // drawn 300×150: crisp at 2×
	mapZoom    = 16
	tileSize   = 256
)

var (
	mapMaking  sync.Map // id → being made
	tileSlots  = make(chan struct{}, 2)
	tileClient = &http.Client{Timeout: 10 * time.Second}
	mapFailed  sync.Map // id → when it last failed (not tried again for a while)
)

// The map round a place: OpenStreetMap's tiles (kept, so each is asked once), cut to the card's
// shape with the place in its middle and turned to night colours (the chat is dark glass).
func makeMap(chat, id string, lat, lng float64) {
	if math.Abs(lat) > 85 || (lat == 0 && lng == 0) {
		return
	}
	if t, ok := mapFailed.Load(id); ok && time.Since(t.(time.Time)) < 10*time.Minute {
		return
	}
	if _, busy := mapMaking.LoadOrStore(id, true); busy {
		return
	}
	defer mapMaking.Delete(id)
	n := float64(int(1) << mapZoom)
	px := (lng + 180) / 360 * n * tileSize
	py := (1 - math.Asinh(math.Tan(lat*math.Pi/180))/math.Pi) / 2 * n * tileSize
	left, top := int(math.Round(px))-mapW/2, int(math.Round(py))-mapH/2
	canvas := image.NewRGBA(image.Rect(0, 0, mapW, mapH))
	for ty := floorDiv(top, tileSize); ty <= floorDiv(top+mapH-1, tileSize); ty++ {
		for tx := floorDiv(left, tileSize); tx <= floorDiv(left+mapW-1, tileSize); tx++ {
			img, err := tile(mapZoom, tx, ty)
			if err != nil {
				fmt.Fprintf(os.Stderr, "lumen-wa map %s: %v\n", id, err)
				mapFailed.Store(id, time.Now())
				return
			}
			at := image.Pt(tx*tileSize-left, ty*tileSize-top)
			draw.Draw(canvas, image.Rectangle{Min: at, Max: at.Add(image.Pt(tileSize, tileSize))}, img, image.Point{}, draw.Src)
		}
	}
	tmp := filepath.Join(cacheDir, "media", safe(id)+"-m.png")
	f, err := os.Create(tmp)
	if err != nil {
		return
	}
	err = png.Encode(f, canvas)
	f.Close()
	defer os.Remove(tmp)
	if err != nil {
		return
	}
	out := mapPath(id)
	// Night: the light map turned over and its hues turned back (water stays blue, parks green),
	// softened and cooled to sit on the island's glass.
	cmd := exec.Command("magick", tmp, "-channel", "RGB", "-negate", "+channel", "-modulate", "112,45,200",
		"-level", "4%,96%", "-fill", "#1b2a44", "-colorize", "14%", "-quality", "88", out+".part.jpg")
	if b, err := cmd.CombinedOutput(); err != nil {
		fmt.Fprintf(os.Stderr, "lumen-wa map %s: %v %s\n", id, err, b)
		return
	}
	if os.Rename(out+".part.jpg", out) == nil {
		changed(chat, id)
	}
}

func floorDiv(a, b int) int {
	q := a / b
	if a%b != 0 && (a < 0) != (b < 0) {
		q--
	}
	return q
}

// One of OpenStreetMap's tiles, from the cache or asked for (as its tile policy wants: a client
// that says what it is, few at a time, each kept).
func tile(z, x, y int) (image.Image, error) {
	w := 1 << z
	x = ((x % w) + w) % w
	if y < 0 || y >= w {
		return image.NewRGBA(image.Rect(0, 0, tileSize, tileSize)), nil
	}
	dir := filepath.Join(cacheDir, "tiles")
	os.MkdirAll(dir, 0o700)
	path := filepath.Join(dir, fmt.Sprintf("%d-%d-%d.png", z, x, y))
	if !exists(path) {
		tileSlots <- struct{}{}
		err := fetchTile(fmt.Sprintf("https://tile.openstreetmap.org/%d/%d/%d.png", z, x, y), path)
		<-tileSlots
		if err != nil {
			return nil, err
		}
	}
	f, err := os.Open(path)
	if err != nil {
		return nil, err
	}
	defer f.Close()
	img, _, err := image.Decode(f)
	if err != nil {
		os.Remove(path)
	}
	return img, err
}

func fetchTile(u, path string) error {
	req, _ := http.NewRequest("GET", u, nil)
	req.Header.Set("User-Agent", "lumen-wa/1.0 (a personal WhatsApp client's location previews)")
	res, err := tileClient.Do(req)
	if err != nil {
		return err
	}
	defer res.Body.Close()
	if res.StatusCode != 200 {
		return fmt.Errorf("tile %s: %s", u, res.Status)
	}
	f, err := os.Create(path + ".part")
	if err != nil {
		return err
	}
	_, err = f.ReadFrom(res.Body)
	f.Close()
	if err != nil {
		os.Remove(path + ".part")
		return err
	}
	return os.Rename(path+".part", path)
}

// ── a contact ─────────────────────────────────────────────────────

var waidRe = regexp.MustCompile(`(?i)waid=(\d+)`)

type vcard struct{ name, tel, org, mail, waid string }

func parseVcard(s string) vcard {
	var v vcard
	// Folded lines (a break then a space) are one line.
	s = strings.NewReplacer("\r\n ", "", "\n ", "", "\r\n", "\n").Replace(s)
	for _, line := range strings.Split(s, "\n") {
		key, val, ok := strings.Cut(line, ":")
		if !ok {
			continue
		}
		name, params, _ := strings.Cut(strings.ToUpper(key), ";")
		if i := strings.LastIndex(name, "."); i >= 0 { // "item1.TEL"
			name = name[i+1:]
		}
		val = strings.TrimSpace(strings.NewReplacer(`\,`, ",", `\;`, ";", `\n`, " ").Replace(val))
		switch name {
		case "FN":
			if v.name == "" {
				v.name = val
			}
		case "TEL":
			if m := waidRe.FindStringSubmatch(params); m != nil && v.waid == "" {
				v.waid = m[1]
				v.tel = val // the number on WhatsApp first
			} else if v.tel == "" {
				v.tel = val
			}
		case "ORG":
			if v.org == "" {
				v.org = strings.Trim(strings.ReplaceAll(val, ";", " "), " ")
			}
		case "EMAIL":
			if v.mail == "" {
				v.mail = val
			}
		}
	}
	return v
}

func contactCard(r row, display, card string, more int) map[string]any {
	v := parseVcard(card)
	name := display
	if name == "" {
		name = v.name
	}
	c := map[string]any{"k": "contact", "name": name, "tel": v.tel, "org": v.org, "mail": v.mail, "more": more}
	if v.waid != "" {
		j := types.NewJID(v.waid, types.DefaultUserServer)
		c["jid"] = j.String()
		if cli != nil {
			c["pic"] = picture(j)
		}
	}
	return c
}

// ── an event ──────────────────────────────────────────────────────

func eventCard(e *waE2E.EventMessage) map[string]any {
	c := map[string]any{"k": "event", "name": e.GetName(), "note": e.GetDescription(), "cancel": e.GetIsCanceled(), "url": e.GetJoinLink()}
	if l := e.GetLocation(); l != nil {
		c["place"] = strings.TrimSpace(strings.Join(nonEmpty(l.GetName(), l.GetAddress()), " · "))
		if c["place"] == "" && (l.GetDegreesLatitude() != 0 || l.GetDegreesLongitude() != 0) {
			c["place"] = fmt.Sprintf("%.4f, %.4f", l.GetDegreesLatitude(), l.GetDegreesLongitude())
		}
	}
	if s := e.GetStartTime(); s > 0 {
		t := time.Unix(s, 0).Local()
		c["mon"] = strings.ToUpper(t.Format("Jan"))
		c["day"] = t.Format("2")
		when := t.Format("Mon 2 Jan")
		if t.Year() != time.Now().Year() {
			when += t.Format(" 2006")
		}
		when += " · " + t.Format("15:04")
		if f := e.GetEndTime(); f > s {
			end := time.Unix(f, 0).Local()
			if end.YearDay() == t.YearDay() && end.Year() == t.Year() {
				when += "–" + end.Format("15:04")
			} else {
				when += " – " + end.Format("Mon 2 Jan 15:04")
			}
		}
		c["when"] = when
	}
	return c
}

func nonEmpty(s ...string) []string {
	var out []string
	for _, x := range s {
		if strings.TrimSpace(x) != "" {
			out = append(out, strings.TrimSpace(x))
		}
	}
	return out
}

// ── a document ────────────────────────────────────────────────────

func docCard(r row, d *waE2E.DocumentMessage) map[string]any {
	name := d.GetFileName()
	if name == "" {
		name = d.GetTitle()
	}
	if name == "" {
		name = "Document"
	}
	ext := strings.ToUpper(strings.TrimPrefix(filepath.Ext(name), "."))
	if ext == "" || len(ext) > 4 {
		ext = strings.ToUpper(mimeExt(d.GetMimetype()))
	}
	var meta []string
	if ext != "" {
		meta = append(meta, ext)
	}
	if p := d.GetPageCount(); p > 0 {
		meta = append(meta, plural(int(p), "page"))
	}
	if n := d.GetFileLength(); n > 0 {
		meta = append(meta, sizeOf(n))
	}
	c := map[string]any{"k": "doc", "name": name, "ext": ext, "meta": strings.Join(meta, " · "), "note": d.GetCaption()}
	if b := d.GetJPEGThumbnail(); len(b) > 0 {
		c["pic"] = keepPic(r.ID, "-d.jpg", b)
		c["pw"], c["ph"] = int(d.GetThumbnailWidth()), int(d.GetThumbnailHeight())
	}
	return c
}

func mimeExt(m string) string {
	switch {
	case strings.Contains(m, "pdf"):
		return "pdf"
	case strings.Contains(m, "wordprocessing"), strings.Contains(m, "msword"):
		return "doc"
	case strings.Contains(m, "spreadsheet"), strings.Contains(m, "excel"):
		return "xls"
	case strings.Contains(m, "presentation"), strings.Contains(m, "powerpoint"):
		return "ppt"
	case strings.Contains(m, "zip"):
		return "zip"
	}
	if _, sub, ok := strings.Cut(m, "/"); ok && len(sub) <= 4 {
		return sub
	}
	return ""
}

func plural(n int, what string) string {
	if n == 1 {
		return "1 " + what
	}
	return fmt.Sprintf("%d %ss", n, what)
}

func sizeOf(n uint64) string {
	switch {
	case n >= 1<<30:
		return fmt.Sprintf("%.1f GB", float64(n)/(1<<30))
	case n >= 1<<20:
		return fmt.Sprintf("%.1f MB", float64(n)/(1<<20))
	case n >= 1<<10:
		return fmt.Sprintf("%.0f KB", float64(n)/(1<<10))
	}
	return fmt.Sprintf("%d B", n)
}

// ── a poll ────────────────────────────────────────────────────────

type poll struct {
	q     string
	opts  []string
	multi bool
}

func pollOf(m *waE2E.Message) *poll {
	var p *waE2E.PollCreationMessage
	for _, x := range []*waE2E.PollCreationMessage{m.GetPollCreationMessage(), m.GetPollCreationMessageV2(), m.GetPollCreationMessageV3(), m.GetPollCreationMessageV5()} {
		if x != nil {
			p = x
			break
		}
	}
	if p == nil {
		if inner := m.GetPollCreationMessageV4().GetMessage(); inner != nil {
			return pollOf(inner)
		}
		return nil
	}
	out := &poll{q: p.GetName(), multi: p.GetSelectableOptionsCount() != 1}
	for _, o := range p.GetOptions() {
		out.opts = append(out.opts, o.GetOptionName())
	}
	return out
}

func optHash(name string) string {
	h := sha256.Sum256([]byte(name))
	return hex.EncodeToString(h[:])
}

func keepVote(chat, poll, voter string, chosen [][]byte, ts int64) {
	hs := make([]string, 0, len(chosen))
	for _, c := range chosen {
		hs = append(hs, hex.EncodeToString(c))
	}
	db.Exec(`INSERT INTO votes (chat, poll, voter, opts, ts) VALUES (?, ?, ?, ?, ?)
		ON CONFLICT (chat, poll, voter) DO UPDATE SET opts = excluded.opts, ts = excluded.ts
		WHERE excluded.ts >= votes.ts`, chat, poll, voter, strings.Join(hs, ","), ts)
}

// Who chose what: per option how many, whether we did, and how many voted at all.
func tally(chat, id string) (map[string]int, map[string]bool, int) {
	rows, err := db.Query(`SELECT voter, opts FROM votes WHERE chat = ? AND poll = ?`, chat, id)
	counts, ours, voters := map[string]int{}, map[string]bool{}, 0
	if err != nil {
		return counts, ours, 0
	}
	defer rows.Close()
	for rows.Next() {
		var voter, opts string
		rows.Scan(&voter, &opts)
		if opts == "" {
			continue // took their vote back
		}
		voters++
		for _, h := range strings.Split(opts, ",") {
			counts[h]++
			if voter == "me" {
				ours[h] = true
			}
		}
	}
	return counts, ours, voters
}

func pollCard(r row, p *poll) map[string]any {
	counts, ours, voters := tally(r.Chat, r.ID)
	opts := make([]map[string]any, 0, len(p.opts))
	for _, o := range p.opts {
		h := optHash(o)
		opts = append(opts, map[string]any{"t": o, "n": counts[h], "on": ours[h]})
	}
	return map[string]any{"k": "poll", "q": p.q, "multi": p.multi, "opts": opts, "voters": voters}
}

// A vote heard: opened with the poll's secret, kept, and the poll drawn again.
func pollVote(e *events.Message, jid string) {
	pu := e.Message.GetPollUpdateMessage()
	target := pu.GetPollCreationMessageKey().GetID()
	if cli == nil || target == "" {
		return
	}
	v, err := cli.DecryptPollVote(ctx, e)
	if err != nil {
		fmt.Fprintf(os.Stderr, "lumen-wa: a vote on %s in %s: %v\n", target, jid, err)
		return
	}
	who := "me"
	if !e.Info.IsFromMe {
		who = canon(e.Info.Sender, e.Info.SenderAlt).String()
	}
	ts := e.Info.Timestamp.UnixMilli()
	if t := pu.GetSenderTimestampMS(); t > 0 {
		ts = t
	}
	keepVote(jid, target, who, v.GetSelectedOptions(), ts)
	if !syncing.Load() {
		changed(jid, target)
	}
}

// Keeps who a poll is from as WhatsApp named them: a vote is sealed with exactly that.
func keepOrigin(jid string, info types.MessageInfo) {
	db.Exec(`INSERT OR REPLACE INTO origin (chat, id, ochat, osender) VALUES (?, ?, ?, ?)`,
		jid, info.ID, info.Chat.String(), info.Sender.ToNonAD().String())
}

// Our vote: option `k` chosen (a poll of one choice: that one, or none if it was ours already;
// of several: that one added or taken away).
func vote(jid, id string, k int) {
	r, ok := loadRow(jid, id)
	if !ok {
		return
	}
	m := rawOf(r)
	if m == nil {
		return
	}
	p := pollOf(m)
	if p == nil || k < 0 || k >= len(p.opts) {
		return
	}
	if !cli.IsConnected() {
		failed("vote", jid, id, "Not connected")
		return
	}
	_, ours, _ := tally(jid, id)
	var chosen []string
	pick := p.opts[k]
	if p.multi {
		for _, o := range p.opts {
			if on := ours[optHash(o)]; on != (o == pick) {
				chosen = append(chosen, o)
			}
		}
	} else if !ours[optHash(pick)] {
		chosen = []string{pick}
	}
	info := types.MessageInfo{ID: id}
	var ochat, osender string
	if db.QueryRow(`SELECT ochat, osender FROM origin WHERE chat = ? AND id = ?`, jid, id).Scan(&ochat, &osender) == nil {
		info.Chat, _ = types.ParseJID(ochat)
		info.Sender, _ = types.ParseJID(osender)
	} else {
		info.Chat, _ = types.ParseJID(jid)
		info.Sender, _ = types.ParseJID(r.Sender)
		if r.Me || info.Sender.IsEmpty() {
			info.Sender = cli.Store.GetJID().ToNonAD()
		}
	}
	info.IsFromMe = r.Me
	info.IsGroup = info.Chat.Server == types.GroupServer
	msg, err := cli.BuildPollVote(ctx, &info, chosen)
	if err != nil {
		fmt.Fprintf(os.Stderr, "lumen-wa vote: %v\n", err)
		failed("vote", jid, id, "Couldn't vote")
		return
	}
	sctx, cancel := sendCtx()
	defer cancel()
	if _, err := cli.SendMessage(sctx, info.Chat, msg); err != nil {
		fmt.Fprintf(os.Stderr, "lumen-wa vote: %v\n", err)
		failed("vote", jid, id, "Couldn't vote")
		return
	}
	keepVote(jid, id, "me", hashes(chosen), time.Now().UnixMilli())
	changed(jid, id)
}

func hashes(names []string) [][]byte {
	out := make([][]byte, len(names))
	for i, n := range names {
		h := sha256.Sum256([]byte(n))
		out[i] = h[:]
	}
	return out
}

// ── an invitation ─────────────────────────────────────────────────

func joinGroup(jid, id string) {
	r, ok := loadRow(jid, id)
	if !ok {
		return
	}
	m := rawOf(r)
	g := m.GetGroupInviteMessage()
	if g == nil {
		return
	}
	if !cli.IsConnected() {
		failed("join", jid, id, "Not connected")
		return
	}
	group, err1 := types.ParseJID(g.GetGroupJID())
	inviter, err2 := types.ParseJID(r.Sender)
	if err1 != nil || err2 != nil {
		failed("join", jid, id, "Couldn't join")
		return
	}
	if err := cli.JoinGroupWithInvite(ctx, group, inviter, g.GetInviteCode(), g.GetInviteExpiration()); err != nil {
		fmt.Fprintf(os.Stderr, "lumen-wa join: %v\n", err)
		failed("join", jid, id, "Couldn't join: "+err.Error())
		return
	}
	emit(map[string]any{"t": "done", "op": "join", "ok": true, "jid": jid, "id": id, "msg": "Joined " + g.GetGroupName()})
}
