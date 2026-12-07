package main

// Friends' stories: who has some (the tray, as the app's row of faces, unseen
// first), one person's (in the order they play, the first one fetched first,
// so it starts at once and the rest come while it plays), and "seen".
//
// Fetching and playing a story tells no one: Instagram counts a view only when
// the client says so (`seen`), which the island asks only when watching is not
// private. Replying or reacting to a story says it was seen, whatever this does.
//
//   in   {"op": "stories"}                               the tray, again (at most once a minute)
//        {"op": "story", "id": "<user id>"}              that person's stories
//        {"op": "seen", "id": "<user id>", "pk": "…", "taken": 1732712345}   one of them, seen (not private)
//   out  {"t": "stories", "list": [{id, name, full, pic, unseen, latest, n, close}, …]}   unseen first
//        {"t": "story", "id": "…", "name": "…", "pic": "…", "items": [{pk, kind, w, h, ts, secs, pic, file, seen}, …]}
//        {"t": "story_item", "id": "…", "pk": "…", "pic": "…", "file": "…"}           one of them, here now
//        {"t": "story_fail", "id": "…", "msg": "…"}

import (
	"encoding/json"
	"fmt"
	"net/http"
	"net/url"
	"os"
	"sort"
	"strconv"
	"sync"
	"time"

	"go.mau.fi/mautrix-meta/pkg/messagix/responses"
	"go.mau.fi/mautrix-meta/pkg/messagix/types"
)

type trayEntry struct {
	ID     string `json:"id"`
	Name   string `json:"name"` // the username
	Full   string `json:"full"`
	Pic    string `json:"pic"`
	Unseen bool   `json:"unseen"`
	Latest int64  `json:"latest"`
	N      int    `json:"n"`
	Close  bool   `json:"close"` // close friends' story
	picURL string
	seenAt int64
}

var (
	trayMu   sync.Mutex
	tray     []*trayEntry
	trayAt   time.Time
	unseenOf = map[string]bool{} // user id (igid) → has a story not seen yet: their chat's face gets the ring
)

func webHeaders() http.Header {
	h := client().GetHTTP().BuildHeaders(true, false)
	h.Set("x-requested-with", "XMLHttpRequest")
	h.Set("referer", "https://www.instagram.com/")
	h.Set("sec-fetch-dest", "empty")
	h.Set("sec-fetch-mode", "cors")
	h.Set("sec-fetch-site", "same-origin")
	return h
}

func fetchTray(force bool) {
	c := loggedIn()
	if c == nil {
		return
	}
	trayMu.Lock()
	fresh := time.Since(trayAt) < time.Minute
	trayMu.Unlock()
	if fresh && !force {
		sendTray()
		return
	}
	_, body, err := c.GetHTTP().MakeRequest(ctx, "https://www.instagram.com/api/v1/feed/reels_tray/?is_following_feed=false",
		http.MethodGet, webHeaders(), nil, types.NONE)
	if err != nil {
		fmt.Fprintln(os.Stderr, "lumen-ig tray:", err)
		return
	}
	var t struct {
		Tray []struct {
			ID              json.Number `json:"id"`
			LatestReelMedia int64       `json:"latest_reel_media"`
			Seen            float64     `json:"seen"`
			MediaCount      int         `json:"media_count"`
			HasBesties      bool        `json:"has_besties_media"`
			User            struct {
				Username string `json:"username"`
				FullName string `json:"full_name"`
				Pic      string `json:"profile_pic_url"`
			} `json:"user"`
		} `json:"tray"`
	}
	if json.Unmarshal(body, &t) != nil {
		return
	}
	var list []*trayEntry
	unseen := map[string]bool{}
	for _, r := range t.Tray {
		e := &trayEntry{ID: r.ID.String(), Name: r.User.Username, Full: r.User.FullName, Latest: r.LatestReelMedia,
			N: r.MediaCount, Close: r.HasBesties, picURL: r.User.Pic, seenAt: int64(r.Seen)}
		e.Unseen = r.LatestReelMedia > e.seenAt
		e.Pic = mediaPath("st-"+e.ID, ".jpg")
		if !exists(e.Pic) {
			e.Pic = ""
		}
		unseen[e.ID] = e.Unseen
		list = append(list, e)
	}
	// Unseen first (the newest of them first), then the seen, as the app's row.
	sort.SliceStable(list, func(i, k int) bool {
		if list[i].Unseen != list[k].Unseen {
			return list[i].Unseen
		}
		return list[i].Latest > list[k].Latest
	})
	trayMu.Lock()
	tray, trayAt, unseenOf = list, time.Now(), unseen
	trayMu.Unlock()
	sendTray()
	go trayFaces(list)
	// The chats' rings: the list again only if any changed.
	touch()
}

func sendTray() {
	trayMu.Lock()
	list := make([]trayEntry, 0, len(tray))
	for _, e := range tray {
		list = append(list, *e)
	}
	trayMu.Unlock()
	emit(map[string]any{"t": "stories", "list": list})
}

// Their faces, the first ones first (those in sight); the row is sent again once they are here.
func trayFaces(list []*trayEntry) {
	got := 0
	for i, e := range list {
		p := mediaPath("st-"+e.ID, ".jpg")
		if exists(p) || e.picURL == "" {
			continue
		}
		fetchFace(e.picURL, p, "-")
		if exists(p) {
			trayMu.Lock()
			e.Pic = p
			trayMu.Unlock()
			got++
		}
		if got > 0 && (i == 7 || i == len(list)-1) {
			sendTray()
		}
	}
	if got > 0 {
		sendTray()
	}
}

func storyHasRing(igid string) bool {
	trayMu.Lock()
	defer trayMu.Unlock()
	return unseenOf[igid]
}

// One person's stories, in the order they play.
// `ahead`: the next person's, fetched while this one plays: only where it would start (the first
// new part), and nothing said to the island; the rest comes if it is opened.
func fetchStory(id string, ahead bool) {
	c := loggedIn()
	if c == nil || id == "" {
		return
	}
	resp, err := c.FetchReel(ctx, []string{id}, "")
	if err != nil || resp == nil {
		fmt.Fprintln(os.Stderr, "lumen-ig story:", err)
		emit(map[string]any{"t": "story_fail", "id": id, "msg": "Couldn't load their story"})
		return
	}
	reel, ok := resp.Reels[id]
	if !ok || len(reel.Items) == 0 {
		emit(map[string]any{"t": "story_fail", "id": id, "msg": "Their story has ended"})
		return
	}
	var seenAt int64
	trayMu.Lock()
	for _, e := range tray {
		if e.ID == id {
			seenAt = e.seenAt
		}
	}
	trayMu.Unlock()
	name, pic := "", ""
	if reel.User != nil {
		name = cmpOr(reel.User.Username, reel.User.FullName)
	}
	if p := mediaPath("st-"+id, ".jpg"); exists(p) {
		pic = p
	}
	type item struct {
		PK   string  `json:"pk"`
		Kind string  `json:"kind"`
		W    int     `json:"w"`
		H    int     `json:"h"`
		TS   int64   `json:"ts"`
		Secs float64 `json:"secs"`
		Pic  string  `json:"pic"`
		File string  `json:"file"`
		Seen bool    `json:"seen"`
		url  string
		prev string
	}
	var items []*item
	for _, it := range reel.Items {
		if it == nil {
			continue
		}
		x := &item{PK: it.Pk.String(), Kind: "image", W: it.OriginalWidth, H: it.OriginalHeight, TS: int64(it.TakenAt),
			Secs: 5, Seen: int64(it.TakenAt) <= seenAt}
		x.prev = bestImage(&it.Items, 720)
		if u := fitted(&it.Items); u != "" {
			x.Kind, x.url, x.Secs = "video", u, it.VideoDuration
		} else {
			x.url = bestImage(&it.Items, 1440)
		}
		if p := mediaPath("si-"+x.PK, "-p.jpg"); exists(p) {
			x.Pic = p
		}
		if f := mediaPath("si-"+x.PK, extOf(x.Kind, x.url)); exists(f) {
			x.File = f
		}
		items = append(items, x)
	}
	if !ahead {
		emit(map[string]any{"t": "story", "id": id, "name": name, "pic": pic, "items": items})
	}
	// The first not seen first (where it starts), then the rest in order.
	start := 0
	for i, x := range items {
		if !x.Seen {
			start = i
			break
		}
	}
	order := append(append([]*item{}, items[start:]...), items[:start]...)
	if ahead {
		order = order[:1]
	}
	for _, x := range order {
		if x.File != "" {
			continue
		}
		pic := mediaPath("si-"+x.PK, "-p.jpg")
		if !exists(pic) && x.prev != "" {
			tmp := mediaPath("si-"+x.PK, "-src.jpg")
			if download(x.prev, tmp, "", "") == nil {
				makePreview("si-"+x.PK, "image", tmp)
				os.Remove(tmp)
			}
		}
		file := mediaPath("si-"+x.PK, extOf(x.Kind, x.url))
		if download(x.url, file, "", "") != nil {
			file = ""
		}
		if !ahead {
			emit(map[string]any{"t": "story_item", "id": id, "pk": x.PK, "pic": ifExists(pic), "file": file})
		}
	}
}

func ifExists(p string) string {
	if exists(p) {
		return p
	}
	return ""
}

// The largest picture no wider than `most`.
func bestImage(it *responses.Items, most int) string {
	best, area := "", 0
	for _, im := range it.ImageVersions2.Candidates {
		if a := im.Width * im.Height; a > area && im.Width <= most {
			best, area = im.URL, a
		}
	}
	if best == "" && len(it.ImageVersions2.Candidates) > 0 {
		best = it.ImageVersions2.Candidates[0].URL
	}
	return best
}

// One story seen, as the web client tells Instagram (only asked when not private).
func markStorySeen(id, pk string, taken int64) {
	c := client()
	if c == nil || id == "" || pk == "" {
		return
	}
	now := time.Now().Unix()
	form := url.Values{}
	form.Set("reelMediaId", pk)
	form.Set("reelMediaOwnerId", id)
	form.Set("reelId", id)
	form.Set("reelMediaTakenAt", strconv.FormatInt(taken, 10))
	form.Set("viewSeenAt", strconv.FormatInt(now, 10))
	h := webHeaders()
	h.Set("content-type", "application/x-www-form-urlencoded")
	_, _, err := c.GetHTTP().MakeRequest(ctx, "https://www.instagram.com/api/v1/stories/reel/seen", http.MethodPost, h,
		[]byte(form.Encode()), types.FORM)
	if err != nil {
		fmt.Fprintln(os.Stderr, "lumen-ig seen:", err)
		return
	}
	// The row and the rings know at once (the tray, fetched again later, agrees).
	trayMu.Lock()
	changed := false
	for _, e := range tray {
		if e.ID == id && taken > e.seenAt {
			e.seenAt = taken
			e.Unseen = e.Latest > e.seenAt
			unseenOf[id] = e.Unseen
			changed = true
		}
	}
	trayMu.Unlock()
	if changed {
		sendTray()
		lastChats = ""
		touch()
	}
}

// A like on one of their stories (it tells them, private or not: the island says so).
func likeStory(id, pk string, on bool) {
	c := client()
	if c == nil || pk == "" {
		return
	}
	path := "send_story_like"
	if !on {
		path = "unsend_story_like"
	}
	form := url.Values{}
	form.Set("media_id", pk)
	h := webHeaders()
	h.Set("content-type", "application/x-www-form-urlencoded")
	_, _, err := c.GetHTTP().MakeRequest(ctx, "https://www.instagram.com/api/v1/story_interactions/"+path, http.MethodPost, h,
		[]byte(form.Encode()), types.FORM)
	if err != nil {
		fmt.Fprintln(os.Stderr, "lumen-ig story like:", err)
		emit(map[string]any{"t": "done", "op": "story_like", "ok": false, "msg": "Couldn't like it"})
	}
}

// A reply to one of their stories: as the app's (the story shown over it in their chat); if
// Instagram won't take it so, as a message in the chat with them, so it is never lost.
func replyStory(id, pk, text string) {
	c := client()
	if c == nil || pk == "" || text == "" {
		return
	}
	form := url.Values{}
	form.Set("media_id", pk)
	form.Set("reel_id", id)
	form.Set("text", text)
	form.Set("recipient_users", "[["+id+"]]")
	form.Set("client_context", otid())
	form.Set("entry", "reel")
	h := webHeaders()
	h.Set("content-type", "application/x-www-form-urlencoded")
	_, body, err := c.GetHTTP().MakeRequest(ctx, "https://www.instagram.com/api/v1/direct_v2/threads/broadcast/reel_share/", http.MethodPost, h,
		[]byte(form.Encode()), types.FORM)
	var res struct {
		Status string `json:"status"`
	}
	if err == nil && json.Unmarshal(body, &res) == nil && res.Status == "ok" {
		emit(map[string]any{"t": "done", "op": "story_reply", "ok": true, "msg": "Reply sent"})
		return
	}
	fmt.Fprintln(os.Stderr, "lumen-ig story reply:", err)
	var jid string
	db.QueryRow(`SELECT jid FROM chats WHERE peer = ? AND grp = 0`, id).Scan(&jid)
	if jid == "" {
		emit(map[string]any{"t": "done", "op": "story_reply", "ok": false, "msg": "Couldn't send the reply"})
		return
	}
	send(jid, text, "", "")
	emit(map[string]any{"t": "done", "op": "story_reply", "ok": true, "msg": "Sent to your chat with them"})
}
