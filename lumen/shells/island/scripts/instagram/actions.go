package main

// What the island asks to be done: sent, answered, reacted to, edited,
// unsent, forwarded, read, typed.

import (
	"context"
	"fmt"
	"mime"
	"net/http"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"time"

	"go.mau.fi/util/jsontime"
	"go.mau.fi/util/ptr"

	"go.mau.fi/mautrix-meta/pkg/instameow"
	"go.mau.fi/mautrix-meta/pkg/instameow/slidetypes"
	"go.mau.fi/mautrix-meta/pkg/messagix/httpclient"
	"go.mau.fi/mautrix-meta/pkg/messagix/methods"
)

func sendCtx() (context.Context, context.CancelFunc) { return context.WithTimeout(ctx, 60*time.Second) }

// An album's part ("id#2") is, to Instagram, its message ("id").
func realID(id string) string { return strings.SplitN(id, "#", 2)[0] }

func otid() string { return strconv.FormatInt(methods.GenerateEpochID(), 10) }

func ready(op, jid, tmp string) *instameow.Client {
	c := client()
	if c == nil || stateNow != "ok" {
		emit(map[string]any{"t": "done", "op": op, "ok": false, "jid": jid, "tmp": tmp, "msg": "Not connected"})
		return nil
	}
	return c
}

func longOf(jid string) string {
	var l string
	db.QueryRow(`SELECT long FROM chats WHERE jid = ?`, jid).Scan(&l)
	return l
}

// Ours, as it was sent: shown at once (the event Instagram sends back after finds it here).
func sent(jid, tmp string, m row) {
	m.Me, m.SName, m.St, m.Seen = true, "You", 1, true
	m.put()
	db.Exec(`UPDATE chats SET ts = MAX(ts, ?), seen = MAX(seen, ?), unread = 0 WHERE jid = ?`, m.TS, m.TS*1000, jid)
	stored, _ := loadRow(jid, m.ID)
	emit(map[string]any{"t": "msg", "jid": jid, "live": false, "tmp": tmp, "msg": stored.json()})
	emit(map[string]any{"t": "done", "op": "send", "ok": true, "jid": jid, "tmp": tmp})
	touch()
}

func quoteOf(jid, quote string) (*string, string, string) {
	if quote == "" {
		return nil, "", ""
	}
	q, ok := loadRow(jid, quote)
	if !ok {
		return nil, "", ""
	}
	from := q.SName
	if q.Me {
		from = "You"
	}
	return &quote, from, firstLine(q.Text, q.Kind)
}

func send(jid, text, tmp, quote string) {
	text = strings.TrimSpace(text)
	if text == "" {
		return
	}
	c := ready("send", jid, tmp)
	if c == nil {
		return
	}
	reply, qfrom, qtext := quoteOf(jid, quote)
	sctx, cancel := sendCtx()
	defer cancel()
	resp, err := c.SendMessage(sctx, &slidetypes.SendTextRequest{
		IGThreadIGID: &jid, OfflineThreadingID: otid(), ReplyToMessageID: reply,
		Text: slidetypes.SensitiveString{Value: text}, SendAttribution: ptr.Ptr("igd_web_chat_tab:in_thread"),
	})
	if err != nil {
		fmt.Fprintln(os.Stderr, "lumen-ig send:", err)
		emit(map[string]any{"t": "done", "op": "send", "ok": false, "jid": jid, "tmp": tmp, "msg": "Couldn't send"})
		return
	}
	sm := resp.GetMessage()
	m := row{Chat: jid, ID: cmpOr(sm.ID, sm.MessageID), Text: text, TS: sm.TimestampMS.Unix(), Kind: "text", QFrom: qfrom, QText: qtext}
	if reply != nil {
		m.QID = quote
	}
	if m.TS == 0 {
		m.TS = time.Now().Unix()
	}
	sent(jid, tmp, m)
}

// A picture, video, song or voice note; a caption goes after it, as its own message
// (Instagram's have none). Anything else is not something Instagram sends.
func sendFile(jid, path, caption, tmp, quote string, ptt bool) {
	fail := func(why string) {
		emit(map[string]any{"t": "done", "op": "send", "ok": false, "jid": jid, "tmp": tmp, "msg": why})
	}
	data, err := os.ReadFile(path)
	if err != nil {
		fail("Can't read that file")
		return
	}
	mt := mime.TypeByExtension(strings.ToLower(filepath.Ext(path)))
	if mt == "" {
		mt = http.DetectContentType(data)
	}
	mt, _, _ = strings.Cut(mt, ";")
	kind := strings.SplitN(mt, "/", 2)[0]
	switch {
	case kind == "image" || kind == "video":
	case kind == "audio" || ptt:
		kind = "audio"
	default:
		fail("Instagram only sends pictures, videos and voice messages")
		return
	}
	if len(data) > 100<<20 {
		fail("Too big for Instagram (100 MB)")
		return
	}
	c := ready("send", jid, tmp)
	if c == nil {
		return
	}
	sctx, cancel := context.WithTimeout(ctx, 5*time.Minute)
	defer cancel()
	fbid, err := c.GetHTTP().SendInstagramRUploadRequest(sctx, &httpclient.MercuryUploadMedia{
		Filename: filepath.Base(path), MimeType: mt, MediaData: data, IsVoiceClip: ptt,
	})
	if err != nil || fbid == 0 {
		fmt.Fprintln(os.Stderr, "lumen-ig upload:", err)
		fail("Couldn't upload it")
		return
	}
	reply, qfrom, qtext := quoteOf(jid, quote)
	req := &slidetypes.SendMediaRequest{AttachmentFBID: strconv.FormatInt(fbid, 10), ThreadID: jid, OfflineThreadingID: otid(), ReplyToMessageID: reply}
	resp, err := c.SendMedia(sctx, req)
	for try := 1; try <= 2 && err != nil; try++ { // Instagram turns a fresh upload down at first, now and then
		time.Sleep(time.Duration(try) * 2 * time.Second)
		resp, err = c.SendMedia(sctx, req)
	}
	if err != nil {
		fmt.Fprintln(os.Stderr, "lumen-ig send media:", err)
		fail("Couldn't send it")
		return
	}
	sm := resp.GetMessage()
	m := row{Chat: jid, ID: cmpOr(sm.ID, sm.MessageID), TS: sm.TimestampMS.Unix(), Kind: kind, Media: keepSent(sm.ID, path, data), QFrom: qfrom, QText: qtext}
	if reply != nil {
		m.QID = quote
	}
	if m.TS == 0 {
		m.TS = time.Now().Unix()
	}
	if kind == "image" || kind == "video" {
		m.W, m.H = picSize(m.Media)
		makePreview(m.ID, kind, m.Media)
	}
	sent(jid, tmp, m)
	if caption = strings.TrimSpace(caption); caption != "" {
		send(jid, caption, "", "")
	}
}

// What we sent, kept with what came (the island may have sent a file it is about to throw away).
func keepSent(id, path string, data []byte) string {
	dst := mediaPath(id, strings.ToLower(filepath.Ext(path)))
	if os.WriteFile(dst, data, 0o600) != nil {
		return path
	}
	return dst
}

func react(jid, id, emoji string) {
	c := ready("react", jid, "")
	if c == nil {
		return
	}
	status, shown := slidetypes.ReactionStatusCreated, emoji
	if emoji == "" {
		status = slidetypes.ReactionStatusDeleted
		reactionsMine(jid, id, &shown)
	}
	sctx, cancel := sendCtx()
	defer cancel()
	_, err := c.SendReaction(sctx, &slidetypes.CreateReactionRequest{Input: slidetypes.ReactionInput{
		Emoji: shown, MessageID: realID(id), ReactionStatus: status, ThreadID: jid,
	}})
	if err != nil {
		fmt.Fprintln(os.Stderr, "lumen-ig react:", err)
		failed("react", jid, id, "Couldn't react")
		return
	}
	keepReaction(jid, id, "me", emoji, time.Now().Unix())
	changed(jid, id)
}

func reactionsMine(jid, id string, into *string) {
	db.QueryRow(`SELECT emoji FROM reacts WHERE chat = ? AND msg = ? AND sender = 'me'`, jid, id).Scan(into)
}

// Ours, what it says now (Instagram lets it change for 15 minutes).
func edit(jid, id, text string) {
	text = strings.TrimSpace(text)
	c := ready("edit", jid, "")
	if c == nil || text == "" {
		return
	}
	sctx, cancel := sendCtx()
	defer cancel()
	_, err := c.EditMessage(sctx, &slidetypes.EditMessageRequest{
		ThreadID: jid, Body: slidetypes.SensitiveString{Value: text}, OfflineThreadingID: otid(), TargetMessageID: id,
	})
	if err != nil {
		fmt.Fprintln(os.Stderr, "lumen-ig edit:", err)
		failed("edit", jid, id, "Couldn't edit it (only for 15 minutes after)")
		return
	}
	db.Exec(`UPDATE msgs SET text = ?, edited = 1 WHERE chat = ? AND id = ?`, text, jid, id)
	changed(jid, id)
	touch()
}

// Ours, unsent: gone for everyone.
func revoke(jid, id string) {
	c := ready("revoke", jid, "")
	if c == nil {
		return
	}
	sctx, cancel := sendCtx()
	defer cancel()
	_, err := c.UnsendMessage(sctx, &slidetypes.UnsendMessageRequest{MessageID: realID(id), SendData: slidetypes.SendData{ThreadID: longOf(jid)}})
	if err != nil {
		fmt.Fprintln(os.Stderr, "lumen-ig unsend:", err)
		failed("revoke", jid, id, "Couldn't unsend it")
		return
	}
	// Gone whole: an album with all its pictures.
	real := realID(id)
	forget(jid, real)
	rows, _ := db.Query(`SELECT id FROM msgs WHERE chat = ? AND id LIKE ? ESCAPE '\'`, jid, likeEsc(real)+"#%")
	var parts []string
	for rows != nil && rows.Next() {
		var p string
		rows.Scan(&p)
		parts = append(parts, p)
	}
	if rows != nil {
		rows.Close()
	}
	for _, p := range parts {
		forget(jid, p)
	}
}

// A message into another chat: words as words, a picture or video as its upload
// again (it is the same file on Instagram's side), a share as its link.
func forward(from, id, to string) {
	r, ok := loadRow(from, id)
	c := ready("forward", to, "")
	if !ok || c == nil {
		return
	}
	var name string
	db.QueryRow(`SELECT name FROM chats WHERE jid = ?`, to).Scan(&name)
	done := func() {
		emit(map[string]any{"t": "done", "op": "forward", "ok": true, "jid": to, "id": id, "msg": "Forwarded to " + name})
		touch()
	}
	sctx, cancel := sendCtx()
	defer cancel()
	fromLong := longOf(from)
	own := r.Me
	if r.Src.FBID != "" && r.Src.Share == nil {
		_, err := c.SendMedia(sctx, &slidetypes.SendMediaRequest{AttachmentFBID: r.Src.FBID, ThreadID: to, OfflineThreadingID: otid(),
			ForwardedFromThreadID: &fromLong, IsForwardedFromOwnMessage: &own})
		if err == nil {
			done()
			return
		}
		fmt.Fprintln(os.Stderr, "lumen-ig forward media:", err)
		if r.file() != "" {
			sendFile(to, r.file(), "", "", "", false)
			done()
			return
		}
		failed("forward", to, id, "Couldn't forward it")
		return
	}
	text := r.Text
	if r.Src.Share != nil && r.Src.Share.URL != "" {
		text = r.Src.Share.URL
	}
	if text == "" {
		failed("forward", to, id, "Nothing to forward")
		return
	}
	_, err := c.SendMessage(sctx, &slidetypes.SendTextRequest{IGThreadIGID: &to, OfflineThreadingID: otid(),
		Text: slidetypes.SensitiveString{Value: text}, ForwardedFromThreadID: &fromLong, IsForwardedFromOwnMessage: &own})
	if err != nil {
		fmt.Fprintln(os.Stderr, "lumen-ig forward:", err)
		failed("forward", to, id, "Couldn't forward it")
		return
	}
	done()
}

// What came in a chat, read: up to its newest, as Instagram's web client says it.
func markRead(jid string) {
	var id string
	var ts int64
	db.QueryRow(`SELECT id, ts FROM msgs WHERE chat = ? AND me = 0 AND kind != 'note' ORDER BY ts DESC, rowid DESC LIMIT 1`, jid).Scan(&id, &ts)
	db.Exec(`UPDATE msgs SET seen = 1 WHERE chat = ? AND me = 0 AND seen = 0`, jid)
	db.Exec(`UPDATE chats SET unread = 0, seen = MAX(seen, ?) WHERE jid = ?`, ts*1000, jid)
	touch()
	c := client()
	long := longOf(jid)
	// A message request is read here only: they aren't told until it is accepted (the view says so).
	var req int
	db.QueryRow(`SELECT request FROM chats WHERE jid = ?`, jid).Scan(&req)
	if c == nil || id == "" || long == "" || req == 1 {
		return
	}
	sctx, cancel := sendCtx()
	defer cancel()
	meta := slidetypes.MarkReadMetadata{IGThreadIGID: long}
	if _, err := c.MarkRead(sctx, &slidetypes.MarkReadRequest{Metadata: meta, Data: slidetypes.MarkReadData{MessageID: id, ItemID: ptr.Ptr("")}}); err != nil {
		fmt.Fprintln(os.Stderr, "lumen-ig read:", err)
		return
	}
	c.MarkReadValidation(sctx, &slidetypes.MarkReadRequest{Metadata: meta,
		Data: slidetypes.MarkReadData{MessageID: id, MessageTimestampMS: jsontime.UnixMilliString{Time: time.Unix(ts, 0)}}})
}

func typing(jid string, on bool) {
	if c := client(); c != nil && stateNow == "ok" {
		c.SetTyping(ctx, jid, on)
	}
}

// A message request, accepted (it joins the chats) or deleted.
func acceptRequest(jid string) {
	c := ready("accept", jid, "")
	if c == nil {
		return
	}
	sctx, cancel := sendCtx()
	defer cancel()
	if _, err := c.AcceptMessageRequest(sctx, &slidetypes.AcceptMessageRequestRequest{ThreadID: jid, OfflineThreadingID: otid()}); err != nil {
		fmt.Fprintln(os.Stderr, "lumen-ig accept:", err)
		failed("accept", jid, "", "Couldn't accept it")
		return
	}
	db.Exec(`UPDATE chats SET request = 0 WHERE jid = ?`, jid)
	emit(map[string]any{"t": "done", "op": "accept", "ok": true, "jid": jid, "msg": "Accepted"})
	lastChats = ""
	touch()
}

func deleteRequest(jid string) {
	c := ready("delreq", jid, "")
	if c == nil {
		return
	}
	sctx, cancel := sendCtx()
	defer cancel()
	if _, err := c.DeleteThread(sctx, &slidetypes.DeleteThreadRequest{ThreadID: jid}); err != nil {
		fmt.Fprintln(os.Stderr, "lumen-ig delete request:", err)
		failed("delreq", jid, "", "Couldn't delete it")
		return
	}
	db.Exec(`DELETE FROM msgs WHERE chat = ?`, jid)
	db.Exec(`DELETE FROM chats WHERE jid = ?`, jid)
	emit(map[string]any{"t": "done", "op": "delreq", "ok": true, "jid": jid, "msg": "Deleted"})
	lastChats = ""
	touch()
}
