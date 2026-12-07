package main

// What is not here yet: older messages as a chat is scrolled up, a chat's
// newest again when it is opened (what came while this was not running), more
// of the inbox than its first page, and the whole inbox again when Instagram
// says what it sent is out of date.

import (
	"fmt"
	"os"
	"time"

	"go.mau.fi/mautrix-meta/pkg/instameow/slidetypes"
)

// A page older than what is kept, from where the last one ended. Whether any came.
func fetchOlder(jid string) bool {
	c := client()
	if c == nil {
		return false
	}
	var cursor string
	var done int
	db.QueryRow(`SELECT cursor, done FROM chats WHERE jid = ?`, jid).Scan(&cursor, &done)
	if done == 1 || cursor == "" {
		return false
	}
	resp, err := c.PaginateMessages(ctx, &slidetypes.PaginateMessagesRequest{
		AfterCursor: &cursor, ThreadID: jid, FirstN: 40, InitialMessagePageCount: 20,
	})
	if err != nil || resp == nil || resp.ThreadInfo.AsIGDirectThread == nil || resp.ThreadInfo.AsIGDirectThread.Messages == nil {
		fmt.Fprintln(os.Stderr, "lumen-ig older:", err)
		return false
	}
	page := resp.ThreadInfo.AsIGDirectThread.Messages
	for _, e := range page.Edges {
		if e.Node != nil {
			takeMessage(jid, e.Node, true)
		}
	}
	var had int
	db.QueryRow(`SELECT cts FROM chats WHERE jid = ?`, jid).Scan(&had)
	older(jid, page)
	var now int
	db.QueryRow(`SELECT cts FROM chats WHERE jid = ?`, jid).Scan(&now)
	return now != had
}

// Where older pages start: the cursor of the oldest message met so far, from the newest down (any
// page of a chat moves it further back, never forward), and whether there is nothing older.
func older(jid string, page *slidetypes.SlideMessages) {
	n := len(page.Edges)
	if n == 0 {
		if !page.PageInfo.HasNextPage {
			db.Exec(`UPDATE chats SET done = 1 WHERE jid = ?`, jid)
		}
		return
	}
	last := page.Edges[n-1]
	if last.Node == nil || last.Cursor == "" {
		return
	}
	ts := last.Node.TimestampMS.UnixMilli()
	db.Exec(`UPDATE chats SET cursor = ?, cts = ?, done = ? WHERE jid = ? AND (cts = 0 OR ? < cts)`,
		last.Cursor, ts, b2i(!page.PageInfo.HasNextPage), jid, ts)
}

var freshened = map[string]time.Time{} // jid → when its newest were last asked for (under cliMu)

// A chat opened: its newest page, kept; if any of it was not here, the chat again.
// At most once a minute a chat: opening one over and over asks nothing more.
func freshen(jid string) {
	c := loggedIn()
	if c == nil || jid == "" {
		return
	}
	cliMu.Lock()
	if time.Since(freshened[jid]) < time.Minute {
		cliMu.Unlock()
		return
	}
	freshened[jid] = time.Now()
	cliMu.Unlock()
	resp, err := c.GetThread(ctx, slidetypes.MakeGetThreadInfoRequest(jid))
	if err != nil || resp == nil || resp.ThreadInfo.AsIGDirectThread == nil {
		fmt.Fprintln(os.Stderr, "lumen-ig freshen:", err)
		return
	}
	th := resp.ThreadInfo.AsIGDirectThread
	takeThread(th, true)
	// Sent again whole: what came may be new, or the same messages made whole (the inbox's stand-ins).
	sendMsgs(jid)
}

// More of the inbox than its first page: two more pages (45 chats or so), as the app's list holds.
func morePages(pi slidetypes.PageInfo) {
	c := client()
	for n := 0; n < 2 && c != nil && pi.HasNextPage && pi.EndCursor != ""; n++ {
		time.Sleep(1500 * time.Millisecond)
		resp, err := c.PaginateMailbox(ctx, slidetypes.MakePaginateMailboxRequest(c.GetOwnFBID(), pi.EndCursor, "INBOX", nil))
		if resp == nil || resp.Mailbox == nil {
			fmt.Fprintln(os.Stderr, "lumen-ig inbox page:", err)
			return
		}
		takeMailbox(resp.Mailbox.ThreadsByFolder.Edges, true)
		pi = resp.Mailbox.ThreadsByFolder.PageInfo
	}
}

// The inbox again, after being away (or asked: the view's "sync"), as the island's catching up.
func resync() {
	c := client()
	if c == nil {
		go login(false)
		return
	}
	emit(map[string]any{"t": "sync", "on": true, "done": 0, "total": 2})
	resp, err := c.GetMailbox(ctx)
	if err != nil || resp.GetMailbox() == nil {
		fmt.Fprintln(os.Stderr, "lumen-ig resync:", err)
		emit(map[string]any{"t": "sync", "on": false})
		go login(false)
		return
	}
	emit(map[string]any{"t": "sync", "on": true, "done": 1, "total": 2})
	// Quietly, as lumen-wa catches up: the open chat is sent again whole once done ("sync" off).
	takeMailbox(resp.Mailbox.ThreadsByFolder.Edges, true)
	c.SetSeqID(resp.Mailbox.UQSeqID, time.Now())
	cliMu.Lock()
	clear(freshened)
	cliMu.Unlock()
	sendChats()
	go fetchRequests()
	emit(map[string]any{"t": "sync", "on": false})
}

// Message requests: Instagram's PENDING folder, and SPAM (its hidden requests).
func fetchRequests() {
	c := loggedIn()
	if c == nil {
		return
	}
	for _, folder := range []string{"PENDING", "SPAM"} {
		resp, err := c.PaginateMailbox(ctx, slidetypes.MakePaginateMailboxRequest(c.GetOwnFBID(), "", folder, nil))
		if resp == nil || resp.Mailbox == nil {
			fmt.Fprintln(os.Stderr, "lumen-ig requests:", folder, err)
			continue
		}
		takeMailbox(resp.Mailbox.ThreadsByFolder.Edges, true)
	}
	sendChats()
}
