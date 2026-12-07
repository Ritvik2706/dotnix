package main

// The session: instagram.com's cookies, taken from the browser the account is
// logged in to (Zen, or Firefox: any Mozilla profile), and kept here after (in
// session.json, mode 600) as Instagram updates them. When Instagram turns them
// down, the browser's are taken again, once; if those are no good either, the
// view says to log in there.

import (
	"database/sql"
	"runtime/debug"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"time"

	"github.com/rs/zerolog"
	"go.mau.fi/util/exhttp"

	"go.mau.fi/mautrix-meta/pkg/instameow"
	"go.mau.fi/mautrix-meta/pkg/messagix/cookies"
	"go.mau.fi/mautrix-meta/pkg/messagix/httpclient"
	"go.mau.fi/mautrix-meta/pkg/messagix/types"
)

var (
	cliMu   sync.Mutex
	cli     *instameow.Client
	loginMu sync.Mutex // one login at a time

	meIGID   string // our account, as users are named in a thread ("id")
	meFBID   int64  // …and as messages name their sender (sender_fbid)
	meName   string
	loggedAt time.Time
)

func client() *instameow.Client {
	cliMu.Lock()
	defer cliMu.Unlock()
	return cli
}

// loggedIn: the client once logged in: what the island asks the moment this starts (the chat it shows,
// the stories' row) comes before the login has finished, and waits for it (a minute at most).
func loggedIn() *instameow.Client {
	for i := 0; i < 120; i++ {
		if c := client(); c != nil && stateNow != "connecting" {
			return c
		}
		if stateNow == "pair" {
			return nil
		}
		time.Sleep(500 * time.Millisecond)
	}
	return client()
}

func sessionPath() string { return filepath.Join(dataDir, "session.json") }

// The Mozilla profiles that may hold the session, the default one of each browser first.
func profiles() []string {
	home, _ := os.UserHomeDir()
	var list []string
	if p := os.Getenv("LUMEN_IG_PROFILE"); p != "" {
		list = append(list, p)
	}
	for _, root := range []string{".config/zen", ".zen", ".config/mozilla/firefox", ".mozilla/firefox"} {
		dir := filepath.Join(home, root)
		ini, err := os.ReadFile(filepath.Join(dir, "profiles.ini"))
		if err != nil {
			continue
		}
		var deflt, rest []string
		path, isDefault := "", false
		flush := func() {
			if path == "" {
				return
			}
			if isDefault {
				deflt = append(deflt, path)
			} else {
				rest = append(rest, path)
			}
		}
		for _, line := range strings.Split(string(ini), "\n") {
			line = strings.TrimSpace(line)
			switch {
			case strings.HasPrefix(line, "["):
				flush()
				path, isDefault = "", false
			case strings.HasPrefix(line, "Path="):
				path = strings.TrimPrefix(line, "Path=")
				if !filepath.IsAbs(path) {
					path = filepath.Join(dir, path)
				}
			case line == "Default=1":
				isDefault = true
			case strings.HasPrefix(line, "Default="): // [Install…] names the profile in use
				p := strings.TrimPrefix(line, "Default=")
				if !filepath.IsAbs(p) {
					p = filepath.Join(dir, p)
				}
				deflt = append([]string{p}, deflt...)
			}
		}
		flush()
		list = append(list, deflt...)
		list = append(list, rest...)
	}
	return list
}

func copyTo(src, dst string) error {
	in, err := os.Open(src)
	if err != nil {
		return err
	}
	defer in.Close()
	out, err := os.OpenFile(dst, os.O_CREATE|os.O_WRONLY|os.O_TRUNC, 0o600)
	if err != nil {
		return err
	}
	defer out.Close()
	_, err = io.Copy(out, in)
	return err
}

// instagram.com's cookies in a profile: the database is copied first (the
// browser holds it open), with its journal, where what was set lately waits.
func profileCookies(profile string) map[cookies.MetaCookieName]string {
	tmp, err := os.MkdirTemp("", "lumen-ig-")
	if err != nil {
		return nil
	}
	defer os.RemoveAll(tmp)
	file := filepath.Join(tmp, "c.sqlite")
	if copyTo(filepath.Join(profile, "cookies.sqlite"), file) != nil {
		return nil
	}
	copyTo(filepath.Join(profile, "cookies.sqlite-wal"), file+"-wal")
	conn, err := sql.Open("sqlite3", "file:"+file)
	if err != nil {
		return nil
	}
	defer conn.Close()
	rows, err := conn.Query(`SELECT name, value FROM moz_cookies
		WHERE host IN ('.instagram.com', 'instagram.com', 'www.instagram.com') ORDER BY lastAccessed`)
	if err != nil {
		return nil
	}
	defer rows.Close()
	got := map[cookies.MetaCookieName]string{}
	for rows.Next() {
		var n, v string
		if rows.Scan(&n, &v) == nil {
			got[cookies.MetaCookieName(n)] = v // the one used last wins
		}
	}
	return got
}

func browserCookies() *cookies.Cookies {
	for _, p := range profiles() {
		vals := profileCookies(p)
		c := &cookies.Cookies{Platform: types.Instagram}
		c.UpdateValues(vals)
		if len(c.GetMissingCookieNames()) == 0 {
			return c
		}
	}
	return nil
}

func savedCookies() *cookies.Cookies {
	b, err := os.ReadFile(sessionPath())
	if err != nil {
		return nil
	}
	c := &cookies.Cookies{Platform: types.Instagram}
	if json.Unmarshal(b, c) != nil || len(c.GetMissingCookieNames()) > 0 {
		return nil
	}
	c.Platform = types.Instagram
	return c
}

// What Instagram has set since is kept, so the next start needs no browser.
func saveState(c *instameow.Client) {
	if c == nil {
		return
	}
	if b, err := json.Marshal(c.GetCookies()); err == nil {
		os.WriteFile(sessionPath(), b, 0o600)
	}
}

func newClient(c *cookies.Cookies) *instameow.Client {
	log := zerolog.New(os.Stderr).Level(zerolog.WarnLevel).With().Timestamp().Logger()
	return instameow.NewClient(instameow.ClientParams{
		Cookies:      c,
		Log:          log,
		Settings:     exhttp.SensibleClientSettings,
		EventHandler: handle,
	})
}

// Why a session was turned down, in words for the view.
func refusal(err error) (msg string, again bool) {
	switch {
	case errors.Is(err, httpclient.ErrTokenInvalidated):
		return "Log in to Instagram in your browser, then press Enter", false
	case errors.Is(err, httpclient.ErrChallengeRequired), errors.Is(err, httpclient.ErrCheckpointRequired):
		return "Instagram wants you to confirm it's you: open instagram.com in your browser, then press Enter", false
	case errors.Is(err, httpclient.ErrConsentRequired):
		return "Instagram wants you to accept something on instagram.com, then press Enter", false
	case errors.Is(err, httpclient.ErrAccountSuspended):
		return "Instagram has suspended this account", false
	case errors.Is(err, httpclient.ErrRateLimited):
		return "Instagram asks to slow down, trying again in a while…", true
	}
	return "Can't reach Instagram, trying again…", true
}

// login: the kept session, else the browser's; the inbox; then the live
// connection. `fresh`: asked for (Enter on the view, or catching up): the
// browser's session is taken first, as it may be newer than the kept one.
func login(fresh bool) {
	if !loginMu.TryLock() {
		return
	}
	defer loginMu.Unlock()
	if fresh {
		os.Remove(offPath())
	} else if exists(offPath()) {
		state("pair", "Logged out here. Press Enter to use your browser's Instagram again")
		return
	}
	wait := 5 * time.Second
	for {
		state("connecting", "Connecting…")
		tries := []*cookies.Cookies{savedCookies(), browserCookies()}
		if fresh {
			tries[0], tries[1] = tries[1], tries[0]
		}
		var err error
		for _, ck := range tries {
			if ck == nil {
				continue
			}
			if err = start(ck); err == nil {
				return
			}
			if msg, again := refusal(err); again {
				break // the network, not the session: the other one would fare no better
			} else {
				fmt.Fprintln(os.Stderr, "lumen-ig session turned down:", err, "—", msg)
			}
		}
		if err == nil {
			state("pair", "Log in to Instagram in your browser, then press Enter")
			return
		}
		msg, again := refusal(err)
		if !again {
			state("pair", msg)
			return
		}
		fmt.Fprintln(os.Stderr, "lumen-ig login:", err)
		state("offline", msg)
		time.Sleep(wait)
		wait = min(wait*2, 5*time.Minute)
	}
}

func start(ck *cookies.Cookies) error {
	c := newClient(ck)
	viewer, mailbox, err := c.LoadIndex(ctx)
	if err != nil {
		return err
	}
	if old := client(); old != nil {
		old.Disconnect()
	}
	cliMu.Lock()
	cli = c
	meIGID, meFBID, meName = viewer.ID, 0, viewer.GetName()
	loggedAt = time.Now()
	cliMu.Unlock()
	saveState(c)
	takeMailbox(mailbox.ThreadsByFolder.Edges, true)
	for _, p := range mailbox.PinnedThreadsV2 {
		if p.AsIGDirectThread != nil {
			takeThread(p.AsIGDirectThread, true)
		}
	}
	sendChats()
	go morePages(mailbox.ThreadsByFolder.PageInfo)
	go fetchTray(true) // the chats' story rings, before the view is first opened
	go fetchRequests()
	go func() { // the login's burst (the inbox, the faces) over: its memory back to the system
		time.Sleep(20 * time.Second)
		debug.FreeOSMemory()
	}()
	go c.Connect(ctx)
	return nil
}

// Forgotten here only: the session is the browser's too, and ending it at
// Instagram would log the browser out. Until Enter is pressed on the view
// again, the browser's session is not taken by itself (off.marker).
func logout() {
	if c := client(); c != nil {
		c.Disconnect()
	}
	cliMu.Lock()
	cli = nil
	cliMu.Unlock()
	os.Remove(sessionPath())
	os.WriteFile(offPath(), nil, 0o600)
	db.Exec(`DELETE FROM msgs`)
	db.Exec(`DELETE FROM chats`)
	db.Exec(`DELETE FROM reacts`)
	lastChats = ""
	sendChats()
	state("pair", "Logged out here. Press Enter to use your browser's Instagram again")
}

func offPath() string { return filepath.Join(dataDir, "off.marker") }
