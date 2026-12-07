// Mentions: WhatsApp writes "@" and a number in a message's text (the person's
// LID now, a phone number before), and leaves the name to whoever shows it.
// Here the number becomes the name the chat list would give them ("You" for
// this account); one nobody can name stays as it came.

package main

import (
	"regexp"
	"strings"

	"go.mau.fi/whatsmeow/types"
)

var mentionRe = regexp.MustCompile(`@(\d{6,})`)

// The text with its mentions named, and those names as written in it ("@Kath"), to be marked.
func named(text string) (string, []string) {
	if cli == nil || cli.Store == nil || strings.IndexByte(text, '@') < 0 {
		return text, nil
	}
	var said []string
	out := mentionRe.ReplaceAllStringFunc(text, func(m string) string {
		n := mentionName(m[1:])
		if n == "" {
			return m
		}
		said = append(said, "@"+n)
		return "@" + n
	})
	return out, said
}

func mentionName(num string) string {
	if v, ok := mentionNames.Load(num); ok {
		return v.(string)
	}
	n := lookUpMention(num)
	if n != "" {
		mentionNames.Store(num, n)
	}
	return n
}

func lookUpMention(num string) string {
	own := func(j types.JID) bool {
		return cli.Store.ID != nil && j.User == cli.Store.ID.User || !cli.Store.LID.IsEmpty() && j.User == cli.Store.LID.User
	}
	lid := types.JID{User: num, Server: types.HiddenUserServer}
	pn := canon(lid, types.EmptyJID)
	if pn.Server != types.DefaultUserServer {
		pn = types.JID{User: num, Server: types.DefaultUserServer} // an older message: a phone number
		if own(pn) {
			return "You"
		}
		// Neither a known LID nor anyone's number: as it came.
		if l, err := cli.Store.LIDs.GetLIDForPN(ctx, pn); err != nil || l.IsEmpty() {
			if !known(pn) {
				return ""
			}
		}
	}
	if own(lid) || own(pn) {
		return "You"
	}
	if n := listName(pn); n != "" && !strings.HasPrefix(n, "+") {
		return n
	}
	// No contact of ours: the name they gave themselves, as heard in a group.
	var sname string
	db.QueryRow(`SELECT sname FROM msgs WHERE sender IN (?, ?) AND sname != '' ORDER BY ts DESC LIMIT 1`,
		pn.String(), lid.String()).Scan(&sname)
	if sname != "" {
		return sname
	}
	return "+" + pn.User
}

// Someone this account has heard from or keeps as a contact.
func known(j types.JID) bool {
	if c, err := cli.Store.Contacts.GetContact(ctx, j); err == nil && c.Found {
		return true
	}
	var one int
	return db.QueryRow(`SELECT 1 FROM msgs WHERE sender = ? LIMIT 1`, j.String()).Scan(&one) == nil
}
