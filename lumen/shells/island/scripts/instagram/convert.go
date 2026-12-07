package main

// What Instagram hands over, as the island's rows and chats: a thread → a chat,
// a message → a row. A reel, post or story sent in a chat is a row of its own
// kind ("video" or "image", its cover the picture, "@who · caption" the text),
// so it is drawn, opened and played as a video sent there is; what to fetch to
// play it is kept in its `src.share` (media.go fetches it when it is opened).

import (
	"fmt"
	"net/url"
	"os"
	"path"
	"regexp"
	"strconv"
	"strings"
	"time"

	"go.mau.fi/mautrix-meta/pkg/instameow/slidetypes"
)

// A thread, kept as a chat; its messages (the few the inbox carries, or a page) kept too.
// `quiet`: from the inbox or a page, not as it happens (no banner, as seen if it was).
func takeThread(th *slidetypes.ThreadInfo, quiet bool) {
	if th == nil || th.ThreadFBID == "" {
		return
	}
	jid := th.ThreadFBID
	if th.Viewer != nil && th.Viewer.InteropMessagingUserFBID != 0 {
		meFBID = th.Viewer.InteropMessagingUserFBID
	}
	for _, u := range th.Users {
		if u != nil {
			keepUser(strconv.FormatInt(u.InteropMessagingUserFBID, 10), u.ID, cmpOr(u.FullName, u.Username), u.ProfilePicURL)
		}
	}
	name := th.ThreadTitle
	if name == "" {
		var names []string
		for _, u := range th.Users {
			if u != nil && u.ID != meIGID {
				names = append(names, cmpOr(u.FullName, u.Username))
			}
		}
		name = strings.Join(names, ", ")
	}
	// A one-to-one chat's picture: the other's face; a group's: its own, else the first other's.
	picURL, picKey := th.ThreadImageURL, "g-"+jid
	if picURL == "" || !th.IsGroup {
		for _, u := range th.Users {
			if u != nil && u.ID != meIGID && u.ProfilePicURL != "" {
				picURL, picKey = u.ProfilePicURL, "pp-"+strconv.FormatInt(u.InteropMessagingUserFBID, 10)
				break
			}
		}
	}
	peer := ""
	if !th.IsGroup {
		for _, u := range th.Users {
			if u != nil && u.ID != meIGID {
				peer = u.ID
			}
		}
	}
	pic := ""
	if picURL != "" {
		pic = mediaPath(picKey, ".jpg")
		if !exists(pic) {
			go fetchFace(picURL, pic, jid)
		}
	}
	// What we have read up to, and what they have (our messages' ticks).
	var seen, theirs int64
	for _, rr := range th.SlideReadReceipts {
		ms := rr.WatermarkTimestampMS.UnixMilli()
		keepRead(jid, rr.ParticipantFBID, ms)
		if mine(rr.ParticipantFBID) {
			seen = ms
		} else if ms > theirs {
			theirs = ms
		}
	}
	ts := th.LastActivityTimestampMS.Unix()
	muted, pinned := 0, 0
	if th.IsMuted != nil && *th.IsMuted {
		muted = 1
	}
	if th.IsPin != nil && *th.IsPin {
		pinned = 1
	}
	db.Exec(`INSERT INTO chats (jid, name, ts, grp, muted, pinned, long, pic, seen, theirs, peer) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
		ON CONFLICT (jid) DO UPDATE SET name = excluded.name, ts = MAX(ts, excluded.ts), grp = excluded.grp,
			muted = CASE WHEN ? THEN excluded.muted ELSE muted END, pinned = CASE WHEN ? THEN excluded.pinned ELSE pinned END,
			long = CASE WHEN excluded.long != '' THEN excluded.long ELSE long END,
			pic = CASE WHEN excluded.pic != '' THEN excluded.pic ELSE pic END,
			seen = MAX(seen, excluded.seen), theirs = MAX(theirs, excluded.theirs),
			peer = CASE WHEN excluded.peer != '' THEN excluded.peer ELSE peer END`,
		jid, name, ts, b2i(th.IsGroup), muted, pinned, th.ThreadID, pic, seen, theirs, peer,
		th.IsMuted != nil, th.IsPin != nil)
	groups.Store(jid, th.IsGroup)
	// A message request (or a hidden one): kept apart until accepted. Only a thread that says its folder decides.
	if th.SystemFolder != "" {
		req := th.SystemFolder == "PENDING" || th.SystemFolder == "SPAM"
		db.Exec(`UPDATE chats SET request = ? WHERE jid = ?`, b2i(req), jid)
	}
	if th.SlideMessages != nil {
		for _, e := range th.SlideMessages.Edges {
			if e.Node != nil {
				takeMessage(jid, e.Node, quiet)
			}
		}
		older(jid, th.SlideMessages)
	}
	recount(jid)
	ticks(jid)
	touch()
}

// A chat's unread: theirs, since what we read up to (Instagram has no count of its own here).
func recount(jid string) {
	db.Exec(`UPDATE chats SET unread = (SELECT COUNT(*) FROM msgs m WHERE m.chat = chats.jid AND m.me = 0
		AND m.kind NOT IN ('note', 'deleted') AND m.ts * 1000 > chats.seen) WHERE jid = ?`, jid)
}

// Our messages they have read: as WhatsApp's blue ticks (st 3).
func ticks(jid string) {
	db.Exec(`UPDATE msgs SET st = 3 WHERE chat = ? AND me = 1 AND st < 3
		AND ts * 1000 <= (SELECT theirs FROM chats WHERE jid = ?)`, jid, jid)
}

func takeMailbox(edges []slidetypes.Node[slidetypes.WrappedThreadInfo], quiet bool) {
	for _, e := range edges {
		takeThread(e.Node.AsIGDirectThread, quiet)
	}
}

func isMe(m *slidetypes.Message) bool {
	return mine(m.SenderFBID) || (m.Sender != nil && m.Sender.IGID != "" && m.Sender.IGID == meIGID)
}

// Our account is named by two numbers (the messaging one, and Instagram's own): either is us.
func mine(fbid int64) bool {
	if fbid == 0 {
		return false
	}
	if fbid == meFBID {
		return true
	}
	c := client()
	return c != nil && fbid == c.GetOwnFBID()
}

// A message, kept; new ones go to the island (with a banner when `live`).
func takeMessage(jid string, m *slidetypes.Message, quiet bool) {
	r := toRow(jid, m)
	if r.ID == "" {
		return
	}
	if r.Me {
		r.St = 1
	}
	fresh := r.put()
	for _, part := range albumRest(r, m) {
		part.St = r.St
		if part.put() && !quiet {
			go fetchPicture(part)
		}
	}
	if !fresh && quiet {
		return
	}
	for _, re := range m.Reactions {
		if re == nil || re.Reaction == "" {
			continue
		}
		who := strconv.FormatInt(re.SenderFBID, 10)
		if mine(re.SenderFBID) {
			who = "me"
		}
		keepReaction(jid, r.ID, who, re.Reaction, re.ReactionTimestampMS.Unix())
	}
	if quiet {
		return
	}
	stored, _ := loadRow(jid, r.ID)
	var name string
	var muted int
	db.QueryRow(`SELECT name, muted FROM chats WHERE jid = ?`, jid).Scan(&name, &muted)
	emit(map[string]any{"t": "msg", "jid": jid, "name": name, "live": fresh && !r.Me, "muted": muted == 1, "msg": stored.json()})
	if r.Kind == "image" || r.Kind == "video" || r.Kind == "sticker" {
		go fetchPicture(stored)
	}
}

func cmpOr(a, b string) string {
	if a != "" {
		return a
	}
	return b
}

func toRow(jid string, m *slidetypes.Message) row {
	id := cmpOr(m.ID, m.MessageID)
	r := row{Chat: jid, ID: id, Me: isMe(m), TS: m.TimestampMS.Unix(), Kind: "text", Seen: true,
		Sender: strconv.FormatInt(m.SenderFBID, 10), Edited: len(m.SlideEditHistory) > 0}
	if r.TS == 0 {
		r.TS = time.Now().Unix()
	}
	if m.Sender != nil {
		r.SName = cmpOr(m.Sender.Name, m.Sender.UserDict.Username)
		keepUser(r.Sender, m.Sender.IGID, r.SName, m.Sender.UserDict.ProfilePicURL)
	}
	if r.Me {
		r.SName = "You"
	}
	if m.RepliedToMessageID != "" {
		r.QID = m.RepliedToMessageID
		if q := m.RepliedToMessage; q != nil {
			qr := toRow(jid, q)
			r.QFrom, r.QText = qr.SName, firstLine(qr.Text, qr.Kind)
			if qr.Me {
				r.QFrom = "You"
			}
		} else if q, ok := loadRow(jid, r.QID); ok {
			r.QFrom, r.QText = q.SName, firstLine(q.Text, q.Kind)
		}
	}
	switch c := m.Content.Content.(type) {
	case *slidetypes.MessageContentText:
		r.Text = c.TextBody
	case *slidetypes.MessageContentImage:
		r.Kind = "image"
		take(&r, firstAtt(c.Attachments), false)
	case *slidetypes.MessageContentVideo:
		r.Kind = "video"
		take(&r, firstAtt(c.Videos), true)
	case *slidetypes.MessageContentMultiMedia:
		// An album: one message on Instagram's side; here each of its pictures is a row ("id", "id#1"…,
		// takeMessage adds the others), and the chat stacks pictures sent together into an album.
		a := firstAtt(c.Attachments)
		r.Kind = attKind(a)
		take(&r, a, r.Kind == "video")
	case *slidetypes.MessageContentRavenImage:
		raven(&r, c.Attachment, false, c.ViewMode.ViewType())
	case *slidetypes.MessageContentRavenVideo:
		raven(&r, c.Attachment, true, c.ViewMode.ViewType())
	case *slidetypes.MessageContentAudio:
		r.Kind = "audio"
		if len(c.AudioAttachments) > 0 && c.AudioAttachments[0] != nil {
			a := c.AudioAttachments[0]
			r.Src = src{URL: a.AttachmentCDNURL, Secs: (a.PlayableDurationMS + 500) / 1000, Wave: levels(a.WaveformData)}
		}
	case *slidetypes.MessageContentAnimatedMedia:
		if len(c.AnimatedMedia) > 0 && c.AnimatedMedia[0] != nil {
			a := c.AnimatedMedia[0]
			r.Kind, r.W, r.H = "sticker", a.PreviewWidth, a.PreviewHeight
			if !a.IsSticker {
				r.Kind = "image"
			}
			r.Src = src{URL: cmpOr(a.AttachmentWebpURL, a.PreviewCDNURL), Prev: a.PreviewCDNURL}
		}
	case *slidetypes.MessageContentSticker:
		r.Kind, r.W, r.H = "sticker", c.PreviewWidth, c.PreviewHeight
		r.Src = src{URL: c.PreviewURL, Prev: c.PreviewURL}
	case *slidetypes.MessageContentMusicSticker:
		// A song: its card (cover, title, who sings it), opening where Instagram links it.
		t := c.AudioTrack
		r.Text = "🎵 " + cmpOr(strings.TrimSpace(t.Title+" · "+t.DisplayArtist), "A song")
		if c.AttributionLink != "" {
			r.Src = src{Link: &link{URL: c.AttributionLink, Title: cmpOr(t.Title, "A song"), Desc: t.DisplayArtist, Site: "Music", Pic: c.PreviewURL}}
			r.Text = r.Text + "\n" + c.AttributionLink
		}
	case *slidetypes.MessageContentXMA:
		shared(&r, c)
	case *slidetypes.MessageContentAdminText:
		var b strings.Builder
		for _, f := range c.TextFragments {
			b.WriteString(f.Plaintext)
		}
		r.Kind, r.Text = "note", cmpOr(b.String(), m.IGDSnippet)
		if c.IsReactionActionLog {
			r.ID = "" // "X reacted ❤️ to your message": the reaction itself says it
		}
	case *slidetypes.MessageContentAIRichResponse:
		r.Text = c.UnifiedResponse
	case *slidetypes.MessageContentAISearchResponse:
		r.Text = c.MessageTextBody
	case slidetypes.MessageContentUnknown:
		// A poll (Instagram's group polls have no shape here yet): said so, to be answered on the phone.
		tn, _ := c["__typename"].(string)
		if strings.Contains(strings.ToLower(tn+m.ContentType), "poll") {
			r.Kind, r.Text = "note", "📊 "+cmpOr(m.IGDSnippet, "A poll")+" · vote on your phone"
		} else {
			r.Kind, r.Text = "unsupported", cmpOr(m.IGDSnippet, "This message can't be shown here")
			fmt.Fprintf(os.Stderr, "lumen-ig unknown content: %s %s\n", m.ContentType, tn)
		}
	default:
		r.Kind, r.Text = "unsupported", cmpOr(m.IGDSnippet, "This message can't be shown here")
		fmt.Fprintf(os.Stderr, "lumen-ig unknown content: %s %T (%s)\n", m.ContentType, m.Content.Content, m.Content.TypeName)
	}
	// What Instagram itself would show for it (the inbox's stubs carry little more): its words, until the
	// whole message comes.
	if r.Kind == "unsupported" && m.IGDSnippet != "" {
		r.Kind, r.Text, r.stub = "text", m.IGDSnippet, true
	}
	if r.Text == "" && r.Kind == "text" {
		r.Kind, r.Text = "unsupported", cmpOr(m.IGDSnippet, "This message can't be shown here")
	}
	return r
}

func attKind(a *slidetypes.Attachment) string {
	if a != nil && (strings.Contains(strings.ToLower(a.Typename), "video") || a.DashManifest != "") {
		return "video"
	}
	return "image"
}

// An album's other pictures, as rows of their own right after its first.
func albumRest(base row, m *slidetypes.Message) []row {
	c, ok := m.Content.Content.(*slidetypes.MessageContentMultiMedia)
	if !ok || len(c.Attachments) < 2 {
		return nil
	}
	var out []row
	for i, a := range c.Attachments[1:] {
		if a == nil {
			continue
		}
		r := row{Chat: base.Chat, ID: base.ID + "#" + strconv.Itoa(i+1), Sender: base.Sender, SName: base.SName, Me: base.Me,
			TS: base.TS, Kind: attKind(a), Seen: true}
		take(&r, a, r.Kind == "video")
		out = append(out, r)
	}
	return out
}

func firstAtt(list []*slidetypes.Attachment) *slidetypes.Attachment {
	for _, a := range list {
		if a != nil {
			return a
		}
	}
	return nil
}

func take(r *row, a *slidetypes.Attachment, video bool) {
	if a == nil {
		return
	}
	r.W, r.H = a.PreviewWidth, a.PreviewHeight
	r.Src = src{URL: cmpOr(a.AttachmentCDNURL, a.AttachmentCDNFallbackURL), Prev: cmpOr(a.PreviewCDNURL, a.PreviewCDNFallbackURL), FBID: a.AttachmentFBID}
	if !video && r.Src.Prev == "" {
		r.Src.Prev = r.Src.URL
	}
}

// A picture or video meant to be seen once, or replayed once: as the app, it is
// opened on the phone (seeing it here would use the one look up unasked).
func raven(r *row, a *slidetypes.Attachment, video bool, view string) {
	if a == nil || view != "" {
		r.Kind, r.Text = "viewonce", "View once: open it on your phone"
		if video {
			r.Text = "View once video: open it on your phone"
		}
		return
	}
	r.Kind = "image"
	if video {
		r.Kind = "video"
	}
	take(r, a, video)
}

// Instagram's 0–1 levels (they come as numbers of any kind).
func levels(raw []any) []float64 {
	var out []float64
	for _, v := range raw {
		switch f := v.(type) {
		case float64:
			out = append(out, f)
		case string:
			if x, err := strconv.ParseFloat(f, 64); err == nil {
				out = append(out, x)
			}
		}
	}
	return out
}

var shortcode = regexp.MustCompile(`/(?:reel|reels|p|tv)/([a-zA-Z0-9_-]+)/?`)

// A share: a reel, post or story (played when opened), else a link or card (its text).
func shared(r *row, c *slidetypes.MessageContentXMA) {
	x := c.XMA
	r.Text = c.XMATextBody
	if x == nil {
		if r.Text == "" {
			r.Kind, r.Text = "unsupported", "This message can't be shown here"
		}
		return
	}
	target, _ := url.Parse(x.TargetURL)
	if target != nil && target.Host == "l.facebook.com" {
		if real, err := url.Parse(target.Query().Get("u")); err == nil && real.String() != "" {
			target = real
		}
	}
	cover := x.PreviewImage
	if cover == nil {
		cover = x.XMAPreviewImage
	}
	who := strings.TrimPrefix(cmpOr(x.HeaderTitleText, x.TitleText), "@")
	caption := cmpOr(x.CaptionBodyText, x.SubtitleText)
	sh := &share{Owner: who, Caption: caption, Eye: x.EyebrowText, Note: c.XMATextBody}
	if x.HeaderIcon != nil {
		sh.Face = x.HeaderIcon.URL
	}
	if target != nil {
		sh.URL = target.String()
	}
	isStory := target != nil && strings.HasPrefix(target.Path, "/stories/") && numeric(path.Base(target.Path))
	switch {
	case isStory:
		sh.Kind, sh.MediaID, sh.ReelID = "story", path.Base(target.Path), target.Query().Get("reel_id")
	case x.TargetID != "" && numeric(x.TargetID):
		sh.Kind, sh.MediaID = "post", x.TargetID
		if target != nil {
			if m := shortcode.FindStringSubmatch(target.Path); len(m) > 1 {
				sh.Code = m[1]
			}
			if strings.Contains(target.Path, "/reel") {
				sh.Kind = "reel"
			}
		}
		if cover != nil && cover.PreviewImageDecorationType == "REEL" {
			sh.Kind = "reel"
		}
	default:
		sh = nil
	}
	if sh == nil {
		// A link or a profile: what was written with it (or its address), and its card — the page's
		// title, what it says, the site, its picture. A profile is "@name" over "Instagram".
		web := target != nil && (target.Scheme == "https" || target.Scheme == "http")
		if !web {
			var parts []string
			for _, s := range []string{r.Text, x.TitleText, x.SubtitleText, x.CaptionBodyText} {
				if s != "" && !contains(parts, s) {
					parts = append(parts, s)
				}
			}
			r.Text = strings.Join(parts, "\n")
			if r.Text == "" {
				r.Kind, r.Text = "unsupported", "This message can't be shown here"
			}
			return
		}
		l := &link{URL: target.String(), Site: strings.TrimPrefix(target.Host, "www."),
			Title: cmpOr(x.TitleText, x.HeaderTitleText), Desc: cmpOr(x.SubtitleText, x.CaptionBodyText)}
		if strings.HasSuffix(l.Site, "instagram.com") && l.Title == "" {
			if u := strings.Trim(target.Path, "/"); u != "" && !strings.Contains(u, "/") {
				l.Title, l.Desc = "@"+u, cmpOr(l.Desc, "Instagram")
			}
		}
		if cover != nil {
			l.Pic, l.W, l.H = cmpOr(cover.URL, cover.FallbackURL), cover.Width, cover.Height
		} else if x.HeaderIcon != nil {
			l.Pic = x.HeaderIcon.URL
		}
		r.Src = src{Link: l}
		// The words with it, and the address so the bubble is a link (the card hangs from it).
		if r.Text == "" || !strings.Contains(r.Text, "http") {
			r.Text = strings.TrimSpace(r.Text + "\n" + l.URL)
		}
		return
	}
	r.Kind = "image"
	if sh.Kind == "reel" || sh.Kind == "story" {
		r.Kind = "video" // a story may be a picture: media.go finds out when it is fetched
	}
	label := map[string]string{"reel": "Reel", "post": "Post", "story": "Story"}[sh.Kind]
	if who != "" {
		label = "@" + who + " · " + label
	}
	lines := []string{label}
	if caption != "" {
		if rs := []rune(caption); len(rs) > 220 {
			caption = string(rs[:200]) + "…"
		}
		lines = append(lines, caption)
	}
	if c.XMATextBody != "" {
		lines = append(lines, c.XMATextBody)
	}
	if x.EyebrowText != "" { // "Replied to your story", "Mentioned you in their story"
		lines = append([]string{x.EyebrowText}, lines...)
	}
	r.Text = strings.Join(lines, "\n")
	r.Src = src{Share: sh}
	if cover != nil {
		r.Src.Prev = cmpOr(cover.URL, cover.FallbackURL)
		r.W, r.H = cover.Width, cover.Height
	}
}

func numeric(s string) bool {
	if s == "" {
		return false
	}
	for _, c := range s {
		if c < '0' || c > '9' {
			return false
		}
	}
	return true
}

func contains(list []string, s string) bool {
	for _, v := range list {
		if v == s {
			return true
		}
	}
	return false
}

func firstLine(text, kind string) string {
	if i := strings.IndexByte(text, '\n'); i >= 0 {
		text = text[:i]
	}
	if text == "" {
		text = map[string]string{"image": "Photo", "video": "Video", "audio": "Voice message", "sticker": "Sticker"}[kind]
	}
	mark := map[string]string{"image": "📷 ", "video": "🎥 "}[kind]
	return mark + text
}
