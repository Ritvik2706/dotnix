package main

// What Instagram says, as it happens (instameow's events).

import (
	"context"
	"strings"
	"errors"
	"fmt"
	"os"
	"strconv"
	"time"

	"go.mau.fi/mautrix-meta/pkg/instameow/slidetypes"
	"go.mau.fi/mautrix-meta/pkg/messagix/httpclient"
)

func handle(_ context.Context, ev slidetypes.ClientEvent) error {
	switch e := ev.(type) {
	case *slidetypes.Connected:
		state("ok", "")
	case *slidetypes.Disconnected:
		if e.FailureCount > 1 {
			state("offline", "Can't reach Instagram, trying again…")
		}
	case *slidetypes.AuthError:
		fmt.Fprintln(os.Stderr, "lumen-ig auth:", e.Error)
		if errors.Is(e.Error, httpclient.ErrTokenInvalidated) || time.Since(loggedAt) > time.Minute {
			go login(true) // the browser's session may be newer; else the view says to log in
		}
	case *slidetypes.ResnapshotRequired:
		go resync()
	case *slidetypes.TypingNotification:
		var jid string
		if db.QueryRow(`SELECT jid FROM chats WHERE long = ?`, e.ThreadID).Scan(&jid) == nil && !mine(e.SenderID) {
			emit(map[string]any{"t": "typing", "jid": jid, "on": e.ActivityStatus == 1})
			if e.ActivityStatus == 1 {
				ttl := time.Duration(max(e.TTL, 3000)) * time.Millisecond
				go func() {
					time.Sleep(ttl)
					emit(map[string]any{"t": "typing", "jid": jid, "on": false})
				}()
			}
		}
	case *slidetypes.Delta:
		delta(e)
	}
	return nil
}

func delta(e *slidetypes.Delta) {
	jid := e.ThreadIGID
	switch d := e.Data.(type) {
	case *slidetypes.NewMessageEvent:
		if d.Message == nil {
			return
		}
		known(jid)
		emit(map[string]any{"t": "typing", "jid": jid, "on": false})
		takeMessage(jid, d.Message, false)
		db.Exec(`UPDATE chats SET ts = MAX(ts, ?), archived = 0 WHERE jid = ?`, d.Message.TimestampMS.Unix(), jid)
		if isMe(d.Message) { // sent elsewhere (the phone): read up to it there
			db.Exec(`UPDATE chats SET seen = MAX(seen, ?) WHERE jid = ?`, d.Message.TimestampMS.UnixMilli(), jid)
		}
		recount(jid)
		touch()
	case *slidetypes.AdminMessageEvent:
		if d.Message != nil {
			known(jid)
			takeMessage(jid, d.Message, false)
			touch()
		}
	case *slidetypes.EditMessageEvent:
		db.Exec(`UPDATE msgs SET text = ?, edited = 1 WHERE chat = ? AND id = ?`, d.TextBody, jid, d.MessageID)
		changed(jid, d.MessageID)
		touch()
	case *slidetypes.DeleteMessageEvent:
		db.Exec(`UPDATE msgs SET kind = 'deleted', text = 'This message was unsent', media = '', raw = NULL
			WHERE chat = ? AND id = ?`, jid, d.MessageID)
		db.Exec(`DELETE FROM msgs WHERE chat = ? AND id LIKE ? ESCAPE '\'`, jid, likeEsc(d.MessageID)+"#%")
		changed(jid, d.MessageID)
		recount(jid)
		touch()
	case *slidetypes.CreateReactionEvent:
		reacted(jid, d.MessageID, d.Reaction, d.Reaction.Reaction)
	case *slidetypes.DeleteReactionEvent:
		reacted(jid, d.MessageID, d.Reaction, "")
	case *slidetypes.MarkReadEvent:
		// Read elsewhere (the phone, the website).
		db.Exec(`UPDATE chats SET seen = MAX(seen, ?) WHERE jid = ?`, d.ReadTimestampMS.UnixMilli(), jid)
		recount(jid)
		touch()
	case *slidetypes.MarkUnreadEvent:
		if d.MarkedAsUnread {
			db.Exec(`UPDATE chats SET unread = MAX(unread, 1) WHERE jid = ?`, jid)
			touch()
		}
	case *slidetypes.ReadReceiptEvent:
		rr := d.ReadReceipt
		if mine(rr.ParticipantFBID) {
			return
		}
		ms := rr.WatermarkTimestampMS.UnixMilli()
		keepRead(jid, rr.ParticipantFBID, ms)
		var ids []string
		if rows, err := db.Query(`SELECT id FROM msgs WHERE chat = ? AND me = 1 AND st < 3 AND ts * 1000 <= ?
			ORDER BY ts DESC LIMIT 40`, jid, ms); err == nil {
			for rows.Next() {
				var id string
				rows.Scan(&id)
				ids = append(ids, id)
			}
			rows.Close()
		}
		db.Exec(`UPDATE chats SET theirs = MAX(theirs, ?) WHERE jid = ?`, ms, jid)
		ticks(jid)
		for _, id := range ids {
			changed(jid, id)
		}
	case *slidetypes.UpdateThreadNameEvent:
		if d.ThreadName != "" {
			db.Exec(`UPDATE chats SET name = ? WHERE jid = ?`, d.ThreadName, jid)
		}
		if d.Message != nil {
			takeMessage(jid, d.Message, false)
		}
		touch()
	case *slidetypes.UpdateThreadImageEvent:
		if d.ThreadImage.URI != "" {
			p := mediaPath("g-"+jid, ".jpg")
			os.Remove(p)
			go fetchFace(d.ThreadImage.URI, p, jid)
		}
		if d.Message != nil {
			takeMessage(jid, d.Message, false)
		}
	case *slidetypes.MuteThreadEvent:
		db.Exec(`UPDATE chats SET muted = ? WHERE jid = ?`, b2i(d.IsMutedNow), jid)
		touch()
	case *slidetypes.PinThreadEvent:
		db.Exec(`UPDATE chats SET pinned = ? WHERE jid = ?`, b2i(d.IsPinned), jid)
		touch()
	case *slidetypes.DeleteThreadEvent:
		db.Exec(`UPDATE chats SET archived = 1 WHERE jid = ?`, jid)
		touch()
	case *slidetypes.UpdateThreadFolderEvent:
		// Moved to the general/primary folder or to requests: only the inbox is shown (as the app's).
		touch()
	case *slidetypes.ParticipantLeaveEvent:
		if d.Message != nil {
			takeMessage(jid, d.Message, false)
		}
	case *slidetypes.ParticipantJoinEvent:
		if d.Message != nil {
			takeMessage(jid, d.Message, false)
		}
	}
}

func likeEsc(s string) string { return strings.NewReplacer(`\`, `\\`, `%`, `\%`, `_`, `\_`).Replace(s) }

func reacted(jid, id string, re slidetypes.Reaction, emoji string) {
	who := strconv.FormatInt(re.SenderFBID, 10)
	if mine(re.SenderFBID) {
		who = "me"
	}
	ts := re.ReactionTimestampMS.Unix()
	if ts == 0 {
		ts = time.Now().Unix()
	}
	keepReaction(jid, id, who, emoji, ts)
	changed(jid, id)
}

// A chat not met yet (a new conversation): its thread, so it has a name and a face.
func known(jid string) {
	var n int
	db.QueryRow(`SELECT COUNT(*) FROM chats WHERE jid = ?`, jid).Scan(&n)
	if n > 0 {
		return
	}
	c := client()
	if c == nil {
		return
	}
	resp, err := c.GetThread(ctx, slidetypes.MakeGetThreadInfoRequest(jid))
	if err != nil || resp == nil || resp.ThreadInfo.AsIGDirectThread == nil {
		db.Exec(`INSERT OR IGNORE INTO chats (jid, name, ts) VALUES (?, 'Instagram', ?)`, jid, time.Now().Unix())
		return
	}
	takeThread(resp.ThreadInfo.AsIGDirectThread, true)
}
