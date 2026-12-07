package main

// Media: a message's picture (what the chat draws), its whole file (when it is
// opened, played or saved), people's faces, a voice note's waveform, and what
// a share points at (a reel, post or story, fetched when it is opened, as it
// would be in the app). Downloaded straight to the disk, a few at a time, from
// Instagram's CDN; an expired link is renewed by fetching the chat again.

import (
	"encoding/json"
	"image/jpeg"
	_ "image/png"

	xdraw "golang.org/x/image/draw"
	_ "golang.org/x/image/webp"

	"errors"
	"fmt"
	"hash/fnv"
	"image"
	"image/color"
	"image/png"
	"io"
	"math"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"sort"
	"strings"
	"sync"
	"time"

	"go.mau.fi/mautrix-meta/pkg/instameow/slidetypes"
	"go.mau.fi/mautrix-meta/pkg/messagix/responses"
)

var (
	fetchMu      sync.Mutex
	fetching     = map[string]bool{}       // chat/id: on its way
	slots        = make(chan struct{}, 3)  // downloads at a time, as a browser would
	previewSlots = make(chan struct{}, 2)  // ffmpeg making previews
	web          = &http.Client{Timeout: 5 * time.Minute}
)

var errExpired = errors.New("link expired")

// A file from the CDN, to `path` (whole, or not at all), telling the island how far along when `jid` is given.
func download(u, path, jid, id string) error {
	if u == "" {
		return errors.New("nothing to download")
	}
	slots <- struct{}{}
	defer func() { <-slots }()
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, u, nil)
	if err != nil {
		return err
	}
	req.Header.Set("User-Agent", "Mozilla/5.0 (X11; Linux x86_64; rv:140.0) Gecko/20100101 Firefox/140.0")
	req.Header.Set("Referer", "https://www.instagram.com/")
	resp, err := web.Do(req)
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	if resp.StatusCode == 403 || resp.StatusCode == 404 || resp.StatusCode == 410 {
		return errExpired
	}
	if resp.StatusCode != 200 {
		return fmt.Errorf("HTTP %d", resp.StatusCode)
	}
	part := path + ".part"
	f, err := os.OpenFile(part, os.O_CREATE|os.O_WRONLY|os.O_TRUNC, 0o600)
	if err != nil {
		return err
	}
	var w io.Writer = f
	if jid != "" && resp.ContentLength > 2<<20 {
		w = &progress{w: f, jid: jid, id: id, size: resp.ContentLength}
	}
	_, err = io.Copy(w, resp.Body)
	f.Close()
	if err == nil {
		err = os.Rename(part, path)
	}
	if err != nil {
		os.Remove(part)
	}
	return err
}

type progress struct {
	w       io.Writer
	jid, id string
	size    int64
	done    int64
	last    time.Time
}

func (p *progress) Write(b []byte) (int, error) {
	n, err := p.w.Write(b)
	p.done += int64(n)
	if time.Since(p.last) > 120*time.Millisecond {
		p.last = time.Now()
		emit(map[string]any{"t": "prog", "jid": p.jid, "id": p.id, "p": float64(p.done) / float64(p.size)})
	}
	return n, err
}

// The whole file of a message (once: asked twice while it comes, it comes once).
func fetchMedia(jid, id string) {
	key := jid + "/" + id
	fetchMu.Lock()
	if fetching[key] {
		fetchMu.Unlock()
		return
	}
	fetching[key] = true
	fetchMu.Unlock()
	defer func() {
		fetchMu.Lock()
		delete(fetching, key)
		fetchMu.Unlock()
	}()
	r, ok := loadRow(jid, id)
	if !ok {
		return
	}
	done := func(path string) {
		r, _ := loadRow(jid, id)
		emit(map[string]any{"t": "media", "jid": jid, "id": id, "path": path, "pic": r.pic(), "file": r.file()})
	}
	if r.file() != "" {
		makePreview(id, r.Kind, r.Media)
		done(r.Media)
		return
	}
	fail := func(why string, err error) {
		fmt.Fprintf(os.Stderr, "lumen-ig media %s: %v\n", r.Kind, err)
		emit(map[string]any{"t": "media", "jid": jid, "id": id, "path": "", "msg": why})
	}
	if r.Kind == "viewonce" {
		fail("Open it on your phone: it can be seen once", errors.New("view once"))
		return
	}
	emit(map[string]any{"t": "prog", "jid": jid, "id": id, "p": 0})
	u := r.Src.URL
	if sh := r.Src.Share; sh != nil {
		var kind string
		var err error
		u, kind, err = resolve(sh)
		if err != nil {
			why := "Couldn't open it: it may have been taken down"
			if sh.Kind == "story" {
				why = "This story has expired"
			}
			fail(why, err)
			return
		}
		sh.Is = kind
		if kind != r.Kind { // a post that is a video, a story that is a picture
			db.Exec(`UPDATE msgs SET kind = ? WHERE chat = ? AND id = ?`, kind, jid, id)
			r.Kind = kind
		}
		// Its caption and length, kept: the card shows them from now on.
		if raw, err := json.Marshal(r.Src); err == nil {
			db.Exec(`UPDATE msgs SET raw = ? WHERE chat = ? AND id = ?`, raw, jid, id)
		}
	}
	path := mediaPath(id, extOf(r.Kind, u))
	err := download(u, path, jid, id)
	if errors.Is(err, errExpired) && r.Src.Share == nil {
		// Old links: the chat again brings new ones (put() keeps them), then once more.
		if renew(jid, id) {
			if r2, ok := loadRow(jid, id); ok && r2.Src.URL != u {
				err = download(r2.Src.URL, path, jid, id)
			}
		}
	}
	if err != nil {
		fail("Couldn't download it", err)
		return
	}
	db.Exec(`UPDATE msgs SET media = ? WHERE chat = ? AND id = ?`, path, jid, id)
	makePreview(id, r.Kind, path)
	done(path)
	if r.Src.Share != nil {
		changed(jid, id) // a share fetched: what it is, its caption and length now on its card
	}
}

func extOf(kind, u string) string {
	if i := strings.IndexByte(u, '?'); i >= 0 {
		u = u[:i]
	}
	if e := strings.ToLower(filepath.Ext(u)); e != "" && len(e) <= 5 {
		return e
	}
	return map[string]string{"image": ".jpg", "video": ".mp4", "audio": ".m4a", "sticker": ".webp"}[kind]
}

// Where a share's file is: the video (or the picture) at the size the card shows it.
func resolve(sh *share) (string, string, error) {
	c := client()
	if c == nil {
		return "", "", errors.New("not connected")
	}
	var item *responses.Items
	switch sh.Kind {
	case "story":
		resp, err := c.FetchReel(ctx, []string{sh.ReelID}, sh.MediaID)
		if err != nil {
			return "", "", err
		}
		if reel, ok := resp.Reels[sh.ReelID]; ok {
			for _, it := range reel.Items {
				if it.Pk.String() == sh.MediaID {
					item = &it.Items
				}
			}
		}
	default:
		resp, err := c.FetchMedia(ctx, sh.MediaID, sh.Code)
		if err != nil {
			return "", "", err
		}
		if len(resp.Items) > 0 {
			item = resp.Items[0]
			if item.CarouselMedia != nil && len(item.CarouselMedia) > 0 && len(item.VideoVersions) == 0 && len(item.ImageVersions2.Candidates) == 0 {
				item = item.CarouselMedia[0]
			}
		}
	}
	if item == nil {
		return "", "", errors.New("not found")
	}
	if t := item.Caption.Text; t != "" {
		sh.Caption = t
	}
	if item.VideoDuration > 0 {
		sh.Secs = int(item.VideoDuration + 0.5)
	}
	if u := fitted(item); u != "" {
		return u, "video", nil
	}
	best, area := "", 0
	for _, im := range item.ImageVersions2.Candidates {
		if a := im.Width * im.Height; a > area && im.Width <= 1440 {
			best, area = im.URL, a
		}
	}
	if best == "" {
		return "", "", errors.New("no media")
	}
	return best, "image", nil
}

// The smallest video that still fills the card (960 tall, a reel standing up), else the largest.
func fitted(item *responses.Items) string {
	pick, ph, top, th := "", 0, "", 0
	for _, v := range item.VideoVersions {
		if v.Height >= 960 && (pick == "" || v.Height < ph) {
			pick, ph = v.URL, v.Height
		}
		if v.Height > th {
			top, th = v.URL, v.Height
		}
	}
	return cmpOr(pick, top)
}

// The chat again, newest first, until it holds this message: its links renewed.
func renew(jid, id string) bool {
	c := client()
	if c == nil {
		return false
	}
	resp, err := c.GetThread(ctx, slidetypes.MakeGetThreadInfoRequest(jid))
	if err != nil || resp.ThreadInfo.AsIGDirectThread == nil {
		return false
	}
	th := resp.ThreadInfo.AsIGDirectThread
	page := th.SlideMessages
	for n := 0; page != nil && n < 6; n++ {
		for _, e := range page.Edges {
			if e.Node != nil {
				toRow(jid, e.Node).put()
				if cmpOr(e.Node.ID, e.Node.MessageID) == id {
					return true
				}
			}
		}
		if !page.PageInfo.HasNextPage || len(page.Edges) == 0 {
			return false
		}
		cursor := page.Edges[len(page.Edges)-1].Cursor
		more, err := c.PaginateMessages(ctx, &slidetypes.PaginateMessagesRequest{AfterCursor: &cursor, ThreadID: jid, FirstN: 40, InitialMessagePageCount: 20})
		if err != nil || more.ThreadInfo.AsIGDirectThread == nil {
			return false
		}
		page = more.ThreadInfo.AsIGDirectThread.Messages
	}
	return false
}

// The pictures of the newest messages that have none yet (a chat opened, a page come).
func fetchPictures(jid string, list []map[string]any) {
	for i, n := len(list)-1, 0; i >= 0 && n < 24; i-- {
		m := list[i]
		kind, _ := m["kind"].(string)
		pic, _ := m["pic"].(string)
		id, _ := m["id"].(string)
		if (kind == "image" || kind == "video" || kind == "sticker") && pic == "" {
			n++
			if r, ok := loadRow(jid, id); ok {
				fetchPicture(r)
			}
		}
	}
}

// What the chat draws of a picture, video, share or sticker: Instagram's own
// preview, made small (a sticker: its file, which is small and may move).
func fetchPicture(r row) {
	if r.pic() != "" {
		return
	}
	key := r.Chat + "/" + r.ID + "/pic"
	fetchMu.Lock()
	if fetching[key] {
		fetchMu.Unlock()
		return
	}
	fetching[key] = true
	fetchMu.Unlock()
	defer func() {
		fetchMu.Lock()
		delete(fetching, key)
		fetchMu.Unlock()
	}()
	if r.Kind == "sticker" {
		path := mediaPath(r.ID, extOf("sticker", r.Src.URL))
		if download(r.Src.URL, path, "", "") == nil {
			db.Exec(`UPDATE msgs SET media = ? WHERE chat = ? AND id = ?`, path, r.Chat, r.ID)
			changed(r.Chat, r.ID)
		}
		return
	}
	u := r.Src.Prev
	if u == "" && r.Kind == "image" {
		u = r.Src.URL
	}
	if u == "" {
		if r.Kind == "video" && r.Src.Share == nil {
			// No picture of it: its first frame, from the file (fetched for that, once).
			fetchMedia(r.Chat, r.ID)
		}
		return
	}
	tmp := mediaPath(r.ID, "-src"+extOf("image", u))
	if err := download(u, tmp, "", ""); err != nil {
		return
	}
	makePreview(r.ID, "image", tmp)
	os.Remove(tmp)
	// The message again, whole, with its picture: the island takes a `media` only with the file
	// itself, and here only the picture came (a share's cover, a preview).
	changed(r.Chat, r.ID)
}

// At most 640 pixels on its longer side (a bubble is 280 wide, at the screen's scale). A picture is
// decoded and made small here (Instagram's previews are small already: most are only re-saved);
// a video's first frame needs ffmpeg.
func makePreview(id, kind, src string) {
	if kind != "image" && kind != "video" {
		return
	}
	dst := previewPath(id)
	if exists(dst) {
		return
	}
	previewSlots <- struct{}{}
	defer func() { <-previewSlots }()
	if kind == "image" && shrinkTo(src, dst, 640, false) == nil {
		return
	}
	scale := "scale='if(gt(iw,ih),min(640,iw),-2)':'if(gt(iw,ih),-2,min(640,ih))'"
	tmp := dst + ".part.jpg"
	if err := exec.Command("ffmpeg", "-v", "error", "-y", "-i", src, "-frames:v", "1", "-vf", scale, "-q:v", "3", tmp).Run(); err != nil {
		os.Remove(tmp)
		fmt.Fprintf(os.Stderr, "lumen-ig preview %s: %v\n", kind, err)
		return
	}
	os.Rename(tmp, dst)
}

// A picture to a JPEG at most `side` on its longer side; `square`: cut to its middle square first
// (a face). Decoded in-process (JPEG, PNG, WebP): no process started for it.
func shrinkTo(src, dst string, side int, square bool) error {
	f, err := os.Open(src)
	if err != nil {
		return err
	}
	img, _, err := image.Decode(f)
	f.Close()
	if err != nil {
		return err
	}
	b := img.Bounds()
	if square {
		s := min(b.Dx(), b.Dy())
		x0, y0 := b.Min.X+(b.Dx()-s)/2, b.Min.Y+(b.Dy()-s)/2
		b = image.Rect(x0, y0, x0+s, y0+s)
	}
	w, h := b.Dx(), b.Dy()
	if w > side || h > side {
		if w >= h {
			w, h = side, max(1, h*side/w)
		} else {
			w, h = max(1, w*side/h), side
		}
	}
	out := image.NewRGBA(image.Rect(0, 0, w, h))
	xdraw.ApproxBiLinear.Scale(out, out.Bounds(), img, b, xdraw.Src, nil)
	tmp := dst + ".part"
	o, err := os.OpenFile(tmp, os.O_CREATE|os.O_WRONLY|os.O_TRUNC, 0o600)
	if err != nil {
		return err
	}
	err = jpeg.Encode(o, out, &jpeg.Options{Quality: 85})
	o.Close()
	if err != nil {
		os.Remove(tmp)
		return err
	}
	return os.Rename(tmp, dst)
}

func picSize(path string) (int, int) {
	out, err := exec.Command("ffprobe", "-v", "error", "-select_streams", "v:0", "-show_entries", "stream=width,height",
		"-of", "csv=p=0:s=x", path).Output()
	if err != nil {
		return 0, 0
	}
	var w, h int
	fmt.Sscanf(strings.TrimSpace(string(out)), "%dx%d", &w, &h)
	return w, h
}

// A face (a person's, or a chat's picture), small; `jid` set: the chat list is told.
func fetchFace(u, path, jid string) {
	key := path
	fetchMu.Lock()
	if fetching[key] || exists(path) {
		fetchMu.Unlock()
		return
	}
	fetching[key] = true
	fetchMu.Unlock()
	defer func() {
		fetchMu.Lock()
		delete(fetching, key)
		fetchMu.Unlock()
	}()
	tmp := path + ".src"
	if download(u, tmp, "", "") != nil {
		return
	}
	err := shrinkTo(tmp, path, 96, true)
	os.Remove(tmp)
	if err != nil {
		os.Remove(path)
		return
	}
	if jid == "-" {
		return // a face for the stories' row: it is sent with the row
	} else if jid != "" {
		lastChats = ""
		touch()
	} else if fbid := strings.TrimSuffix(strings.TrimPrefix(filepath.Base(path), "pp-"), ".jpg"); fbid != "" {
		emit(map[string]any{"t": "face", "jid": fbid, "path": path})
	}
}

// ── voice notes ───────────────────────────────────────────────────

// As lumen-wa draws them (scripts/whatsapp/voice.go): a white waveform the island tints.
const (
	waveMost = 64
	waveW    = waveMost * 6
	waveH    = 48
)

func barsFor(secs int) int {
	if secs <= 0 {
		return 34
	}
	return max(20, min(waveMost, int(math.Round(8*math.Sqrt(float64(secs))+6))))
}

func voiceOf(r row) (int, int, string) {
	secs := r.Src.Secs
	bars := barsFor(secs)
	path := mediaPath(r.ID, "-v.png")
	if exists(path) {
		return secs, bars, path
	}
	levels := make([]float64, bars)
	if wf := r.Src.Wave; len(wf) > 0 {
		for i := range levels {
			lo, hi := i*len(wf)/bars, (i+1)*len(wf)/bars
			if hi <= lo {
				hi = lo + 1
			}
			for _, v := range wf[lo:min(hi, len(wf))] {
				levels[i] = math.Max(levels[i], v)
			}
		}
	} else {
		h := fnv.New32a()
		h.Write([]byte(r.ID))
		seed := float64(h.Sum32()%1000) / 100
		for i := range levels {
			x := float64(i)
			levels[i] = 0.35 + 0.3*math.Sin(x*0.7+seed) + 0.2*math.Sin(x*1.9+seed*2)
		}
	}
	img := image.NewNRGBA(image.Rect(0, 0, waveW, waveH))
	left := (waveMost - bars) * 3
	for i, l := range levels {
		l = math.Max(0.12, math.Min(1, l))
		bh := int(math.Round(l * waveH))
		x0, y0 := left+i*6+1, (waveH-bh)/2
		for y := y0; y < y0+bh; y++ {
			for x := x0; x < x0+4; x++ {
				a := uint8(255)
				if (y == y0 || y == y0+bh-1) && (x == x0 || x == x0+3) {
					a = 90
				}
				img.SetNRGBA(x, y, color.NRGBA{255, 255, 255, a})
			}
		}
	}
	f, err := os.Create(path)
	if err != nil {
		return secs, bars, ""
	}
	defer f.Close()
	if png.Encode(f, img) != nil {
		return secs, bars, ""
	}
	return secs, bars, path
}

// ── saving ────────────────────────────────────────────────────────

var saveMu sync.Mutex

func saveDir(kind string) string {
	home, _ := os.UserHomeDir()
	switch kind {
	case "image", "sticker":
		return filepath.Join(home, "Pictures", "Instagram")
	case "video":
		return filepath.Join(home, "Videos", "Instagram")
	}
	return filepath.Join(home, "Downloads")
}

func savedPath(jid, id string) string {
	var path string
	if db.QueryRow(`SELECT path FROM saved WHERE chat = ? AND id = ?`, jid, id).Scan(&path) != nil || !exists(path) {
		return ""
	}
	return path
}

func saveOne(jid, id string) (r row, path string, already bool, fail string) {
	r, ok := loadRow(jid, id)
	if !ok {
		return r, "", false, "Couldn't find it"
	}
	if p := savedPath(jid, id); p != "" {
		return r, p, true, ""
	}
	if r.file() == "" {
		fetchMedia(jid, id)
		r, _ = loadRow(jid, id)
	}
	if r.file() == "" {
		return r, "", false, "Couldn't download it"
	}
	saveMu.Lock()
	defer saveMu.Unlock()
	dir := saveDir(r.Kind)
	if os.MkdirAll(dir, 0o755) != nil {
		return r, "", false, "Couldn't save it"
	}
	ext := filepath.Ext(r.Media)
	when := time.Unix(r.TS, 0)
	base := "Instagram " + map[string]string{"image": "Image", "video": "Video", "sticker": "Sticker", "audio": "Audio"}[r.Kind] +
		" " + when.Format("2006-01-02 at 15.04.05")
	dest := filepath.Join(dir, base+ext)
	for n := 2; exists(dest); n++ {
		dest = filepath.Join(dir, fmt.Sprintf("%s (%d)%s", base, n, ext))
	}
	if err := copyFile(r.Media, dest); err != nil {
		os.Remove(dest)
		return r, "", false, "Couldn't save it"
	}
	os.Chtimes(dest, when, when)
	db.Exec(`INSERT OR REPLACE INTO saved (chat, id, path) VALUES (?, ?, ?)`, jid, id, dest)
	return r, dest, false, ""
}

func copyFile(from, to string) error {
	in, err := os.Open(from)
	if err != nil {
		return err
	}
	defer in.Close()
	out, err := os.OpenFile(to, os.O_CREATE|os.O_EXCL|os.O_WRONLY, 0o644)
	if err != nil {
		return err
	}
	if _, err = io.Copy(out, in); err != nil {
		out.Close()
		return err
	}
	return out.Close()
}

func placeName(dir string) string {
	home, _ := os.UserHomeDir()
	rel, err := filepath.Rel(home, dir)
	if err != nil || strings.HasPrefix(rel, "..") {
		return dir
	}
	return strings.ReplaceAll(rel, string(filepath.Separator), " › ")
}

func save(jid, id string) {
	r, path, already, fail := saveOne(jid, id)
	if fail != "" {
		emit(map[string]any{"t": "saved", "jid": jid, "id": id, "path": "", "msg": fail})
		return
	}
	msg := "Saved to " + placeName(filepath.Dir(path))
	if already {
		msg = "Already in " + placeName(filepath.Dir(path))
	}
	emit(map[string]any{"t": "saved", "jid": jid, "id": id, "path": path, "dir": filepath.Dir(path), "pic": r.pic(),
		"count": 1, "already": already, "kind": r.Kind, "msg": msg})
}

func saveAll(jid string, ids []string) {
	total := len(ids)
	if total == 0 {
		return
	}
	saved, failed := 0, 0
	var last row
	lastPath := ""
	dirs := map[string]bool{}
	for k, id := range ids {
		r, path, _, fail := saveOne(jid, id)
		if fail != "" {
			failed++
			continue
		}
		saved++
		if k+1 < total {
			emit(map[string]any{"t": "saving", "jid": jid, "done": k + 1, "total": total, "id": id, "path": path})
		}
		last, lastPath = r, path
		dirs[filepath.Dir(path)] = true
	}
	if saved == 0 {
		emit(map[string]any{"t": "saved", "jid": jid, "id": ids[0], "path": "", "msg": "Couldn't save them"})
		return
	}
	where, dir := "Pictures and Videos", ""
	if len(dirs) == 1 {
		dir = filepath.Dir(lastPath)
		where = placeName(dir)
	}
	msg := fmt.Sprintf("%d saved to %s", saved, where)
	if failed > 0 {
		msg += fmt.Sprintf(" · %d couldn't be", failed)
	}
	emit(map[string]any{"t": "saved", "jid": jid, "id": ids[len(ids)-1], "path": lastPath, "dir": dir, "pic": last.pic(),
		"count": saved, "already": false, "kind": last.Kind, "msg": msg})
}

// The media kept here stays under 300 MB: past it, the files used longest ago go first (to 240 MB).
// What was saved to ~/Pictures or ~/Videos is a copy, untouched. Looked at on starting and every six hours.
func pruneCache() {
	const most, keep = 300 << 20, 240 << 20
	dir := filepath.Join(cacheDir, "media")
	type f struct {
		path string
		size int64
		at   time.Time
	}
	var files []f
	var total int64
	entries, _ := os.ReadDir(dir)
	for _, e := range entries {
		if info, err := e.Info(); err == nil && !e.IsDir() {
			files = append(files, f{filepath.Join(dir, e.Name()), info.Size(), info.ModTime()})
			total += info.Size()
		}
	}
	if total <= most {
		return
	}
	sort.Slice(files, func(i, k int) bool { return files[i].at.Before(files[k].at) })
	for _, x := range files {
		if total <= keep {
			break
		}
		if os.Remove(x.path) == nil {
			total -= x.size
		}
	}
	// A message whose file went is fetched again when it is opened: rows check their file is there.
}

func cacheKeeper() {
	for {
		pruneCache()
		time.Sleep(6 * time.Hour)
	}
}
