// Saving what was sent: a photo into ~/Pictures/WhatsApp, a video into
// ~/Videos/WhatsApp, anything else into ~/Downloads, as a phone keeps them. The
// file keeps the message's time, so it sorts among the others where it was
// taken, and is saved once: saving it again points at the one already there.
//
//   in   {"op": "save", "jid": "…", "id": "…"}
//        {"op": "saveall", "jid": "…", "ids": ["…", …]}         an album, in order
//   out  {"t": "saving", "jid": "…", "done": 3, "total": 18, "id": "…", "path": "/…"}   an album: the 3rd is in
//        {"t": "saved", "jid": "…", "id": "…", "path": "/…", "dir": "/…", "pic": "/…",
//         "count": 1, "already": false, "kind": "image", "msg": "…"}   ("path": "" when it failed)

package main

import (
	"fmt"
	"io"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"time"
)

var (
	saveMu     sync.Mutex // one at a time: two at once could take the same name
	savedTable sync.Once
)

func savedReady() {
	savedTable.Do(func() {
		db.Exec(`CREATE TABLE IF NOT EXISTS saved (chat TEXT NOT NULL, id TEXT NOT NULL, path TEXT NOT NULL, PRIMARY KEY (chat, id))`)
	})
}

// Where a kind of file goes.
func saveDir(kind string) string {
	home, _ := os.UserHomeDir()
	switch kind {
	case "image", "sticker":
		return filepath.Join(home, "Pictures", "WhatsApp")
	case "video":
		return filepath.Join(home, "Videos", "WhatsApp")
	}
	return filepath.Join(home, "Downloads")
}

// Where it was saved, if it was and is still there.
func savedPath(jid, id string) string {
	savedReady()
	var path string
	if db.QueryRow(`SELECT path FROM saved WHERE chat = ? AND id = ?`, jid, id).Scan(&path) != nil {
		return ""
	}
	if !exists(path) {
		return ""
	}
	return path
}

// Saves one message's file: where it went, whether it was there already, or why not.
func saveOne(jid, id string) (r row, path string, already bool, fail string) {
	r, ok := loadRow(jid, id)
	if !ok {
		return r, "", false, "Couldn't find it"
	}
	if p := savedPath(jid, id); p != "" {
		return r, p, true, ""
	}
	if !whole(r.Media) || !exists(r.Media) {
		fetchMedia(jid, id) // its ring fills meanwhile ("prog")
		r, _ = loadRow(jid, id)
	}
	if !whole(r.Media) || !exists(r.Media) {
		return r, "", false, "Couldn't download it"
	}
	saveMu.Lock()
	defer saveMu.Unlock()
	dir := saveDir(r.Kind)
	if os.MkdirAll(dir, 0o755) != nil {
		return r, "", false, "Couldn't save it"
	}
	ext := filepath.Ext(r.Media)
	base := ""
	if r.Kind == "doc" {
		base = strings.TrimSuffix(strings.SplitN(r.Text, "\n", 2)[0], ext)
		base = strings.Map(func(c rune) rune {
			if c == '/' || c == 0 {
				return '_'
			}
			return c
		}, base)
	}
	when := time.Unix(r.TS, 0)
	if base == "" {
		base = "WhatsApp " + map[string]string{"image": "Image", "video": "Video", "sticker": "Sticker", "audio": "Audio"}[r.Kind] +
			" " + when.Format("2006-01-02 at 15.04.05")
	}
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

// "Pictures › WhatsApp": a folder as the notice says it.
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

// An album: each in turn, the island told how far along; then one notice for all of it.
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
	where := "your folders"
	dir := ""
	if len(dirs) == 1 {
		dir = filepath.Dir(lastPath)
		where = placeName(dir)
	} else {
		where = "Pictures and Videos"
	}
	msg := fmt.Sprintf("%d saved to %s", saved, where)
	if failed > 0 {
		msg += fmt.Sprintf(" · %d couldn't be", failed)
	}
	emit(map[string]any{"t": "saved", "jid": jid, "id": ids[len(ids)-1], "path": lastPath, "dir": dir, "pic": last.pic(),
		"count": saved, "already": false, "kind": last.Kind, "msg": msg})
}
