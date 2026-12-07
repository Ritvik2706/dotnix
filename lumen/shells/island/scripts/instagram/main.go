// The island's Instagram: one process that stays up, spawned by island.luau
// beside the WhatsApp one, and spoken to the same way, so the same view draws
// both. It is the web client of the account (as instagram.com is), through
// instameow (go.mau.fi/mautrix-meta/pkg/instameow). Its session is taken from
// the browser the account is logged in to (login.go); nothing is typed here.
//
// Instagram keeps the history on its side, so what is kept here (msgs.db) is a
// cache: what was seen, so a chat opens at once and can be searched; older
// messages are asked for as a chat is scrolled up past what is here.
//
// One JSON object per line on stdin, one per line back: the same as lumen-wa
// (scripts/whatsapp/main.go), with what Instagram has no such thing for
// (calls, polls, invitations) answered {"t": "done", "ok": false}.
//
//   in   {"op": "pair"}                         the session again, from the browser
//        {"op": "open", "jid": "…"}             that chat's last messages
//        {"op": "older", "jid": "…", "before": "…"}
//        {"op": "send", "jid": "…", "text": "…", "tmp": "…", "quote": "…"}
//        {"op": "file", "jid": "…", "path": "/…", "caption": "…", "tmp": "…", "ptt": true}
//        {"op": "read", "jid": "…"}
//        {"op": "media", "jid": "…", "id": "…"}             the whole picture, video or voice note, to a file
//        {"op": "typing", "jid": "…", "on": true}
//        {"op": "react", "jid": "…", "id": "…", "emoji": "❤️"}   "" takes ours back
//        {"op": "reacts", "jid": "…", "id": "…"}
//        {"op": "edit", "jid": "…", "id": "…", "text": "…"}
//        {"op": "revoke", "jid": "…", "id": "…"}                 ours, unsent
//        {"op": "forget", "jid": "…", "id": "…"}                 anyone's, deleted here only
//        {"op": "forward", "jid": "…", "id": "…", "to": "…"}
//        {"op": "find" | "around" | "gallery" | "save" | "saveall", …}   as lumen-wa
//        {"op": "sync"}  {"op": "logout"}  {"op": "here", …} (nothing: Instagram shows no "online" for the web)
//   out  {"t": "state", "state": "pair" | "connecting" | "ok" | "offline", "msg": "…"}
//        {"t": "chats" | "msgs" | "older" | "msg" | "media" | "typing" | "done" | "gone"
//             | "found" | "around" | "gallery" | "saved" | "reacts" | "face", …}   as lumen-wa
//
// Kept outside the dotfiles: ~/.local/share/lumen/instagram (the session and
// the cache of messages; mode 700) and ~/.cache/lumen/instagram (media,
// profile pictures). Build: `go build -o ~/.local/share/lumen/instagram/lumen-ig .`

package main

import (
	"bufio"
	"context"
	"database/sql"
	"encoding/json"
	"fmt"
	"os"
	"os/signal"
	"path/filepath"
	"runtime"
	"runtime/debug"
	"sync"
	"syscall"
	"time"

	_ "github.com/mattn/go-sqlite3"
	"golang.org/x/sys/unix"
)

var (
	ctx      = context.Background()
	db       *sql.DB
	dataDir  string
	cacheDir string

	outMu sync.Mutex
	out   = bufio.NewWriter(os.Stdout)

	dirtyMu sync.Mutex
	dirty   bool // the chat list changed: sent again within a moment
)

func emit(v map[string]any) {
	b, err := json.Marshal(v)
	if err != nil {
		return
	}
	outMu.Lock()
	out.Write(b)
	out.WriteByte('\n')
	out.Flush()
	outMu.Unlock()
}

var stateNow string

func state(s, msg string) {
	stateNow = s
	emit(map[string]any{"t": "state", "state": s, "msg": msg})
}

// Only what goes wrong, to stderr: stdout is the island's.
func main() {
	// The island ending ends this too, however it ends.
	unix.Prctl(unix.PR_SET_PDEATHSIG, uintptr(syscall.SIGTERM), 0, 0, 0)
	runtime.GOMAXPROCS(2)          // a chat client: two threads run Go code, not one per core
	debug.SetGCPercent(40)
	debug.SetMemoryLimit(28 << 20) // a soft target: collected harder as it nears it

	home, _ := os.UserHomeDir()
	dataDir = filepath.Join(home, ".local/share/lumen/instagram")
	cacheDir = filepath.Join(home, ".cache/lumen/instagram")
	os.MkdirAll(dataDir, 0o700)
	os.MkdirAll(filepath.Join(cacheDir, "media"), 0o700)
	os.Chmod(dataDir, 0o700)
	// What goes wrong, where it can be read afterwards (the island does not keep a helper's stderr).
	if f, err := os.OpenFile(filepath.Join(cacheDir, "helper.log"), os.O_CREATE|os.O_WRONLY|os.O_TRUNC, 0o600); err == nil {
		os.Stderr = f
	}

	var err error
	db, err = sql.Open("sqlite3", "file:"+filepath.Join(dataDir, "msgs.db")+"?_journal_mode=WAL&_busy_timeout=4000")
	if err != nil {
		state("offline", "Can't open the message store")
		os.Exit(1)
	}
	db.SetMaxOpenConns(1)
	schema()

	sigs := make(chan os.Signal, 1)
	signal.Notify(sigs, syscall.SIGTERM, syscall.SIGINT, syscall.SIGHUP)
	go func() {
		<-sigs
		quit(0)
	}()

	sendChats()
	go login(false)
	go cacheKeeper()

	in := bufio.NewScanner(os.Stdin)
	in.Buffer(make([]byte, 1<<20), 1<<20)
	for in.Scan() {
		var op map[string]any
		if json.Unmarshal(in.Bytes(), &op) != nil {
			continue
		}
		if o, _ := op["op"].(string); o != "" {
			fmt.Fprintln(os.Stderr, "lumen-ig op:", o)
		}
		go command(op)
	}
	quit(0) // stdin closed: the island is gone
}

func quit(code int) {
	if c := client(); c != nil {
		saveState(c)
		c.Disconnect()
	}
	if db != nil {
		db.Close()
	}
	os.Exit(code)
}

// ── what the island asks ──────────────────────────────────────────

func command(op map[string]any) {
	str := func(k string) string { s, _ := op[k].(string); return s }
	jid, id := str("jid"), str("id")
	switch str("op") {
	case "pair":
		go login(true)
	case "sync":
		go resync()
	case "open":
		sendMsgs(jid)
		go freshen(jid)
	case "older":
		sendOlder(jid, str("before"))
	case "send":
		send(jid, str("text"), str("tmp"), str("quote"))
	case "file":
		ptt, _ := op["ptt"].(bool)
		go sendFile(jid, str("path"), str("caption"), str("tmp"), str("quote"), ptt)
	case "read":
		go markRead(jid)
	case "media":
		go fetchMedia(jid, id)
	case "typing":
		on, _ := op["on"].(bool)
		go typing(jid, on)
	case "react":
		go react(jid, id, str("emoji"))
	case "reacts":
		whoReacted(jid, id)
	case "edit":
		go edit(jid, id, str("text"))
	case "revoke":
		go revoke(jid, id)
	case "forget":
		forget(jid, id)
	case "forward":
		go forward(jid, id, str("to"))
	case "find":
		find(jid, str("q"))
	case "around":
		around(jid, id)
	case "gallery":
		gallery(jid, str("kind"))
	case "save":
		go save(jid, id)
	case "saveall":
		var ids []string
		if list, ok := op["ids"].([]any); ok {
			for _, v := range list {
				if s, ok := v.(string); ok {
					ids = append(ids, s)
				}
			}
		}
		go saveAll(jid, ids)
	case "accept":
		go acceptRequest(jid)
	case "delreq":
		go deleteRequest(jid)
	case "stories":
		go fetchTray(false)
	case "story":
		ahead, _ := op["ahead"].(bool)
		go fetchStory(id, ahead)
	case "story_like":
		on, _ := op["on"].(bool)
		go likeStory(id, str("pk"), on)
	case "story_reply":
		go replyStory(id, str("pk"), str("text"))
	case "seen":
		taken, _ := op["taken"].(float64)
		go markStorySeen(id, str("pk"), int64(taken))
	case "logout":
		logout()
	case "here":
		// Instagram's web client says nothing of being looked at.
	case "decline", "vote", "join":
		failed(str("op"), jid, id, "Instagram has no such thing")
	}
}

// The chat list, again, once whatever changed it has settled (a burst of messages is one list):
// a quarter of a second after the first change; nothing runs while nothing changes.
func touch() {
	dirtyMu.Lock()
	defer dirtyMu.Unlock()
	if dirty {
		return
	}
	dirty = true
	time.AfterFunc(250*time.Millisecond, func() {
		dirtyMu.Lock()
		dirty = false
		dirtyMu.Unlock()
		sendChats()
	})
}
