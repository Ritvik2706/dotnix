// A better copy of a message already sent. A picture or video sent in HD comes
// twice: the standard copy first, then the HD one as its own message tied to it
// (WhatsApp shows the two as one). Kept as two rows, every HD picture showed twice.
// Here the HD copy takes the standard one's place: same row, same id (its
// reactions, replies and quotes stay), the bigger file fetched from then on.

package main

import (
	"os"

	"go.mau.fi/whatsmeow/proto/waE2E"
	"google.golang.org/protobuf/proto"
)

// The ties that are the same message again, better. (An album's pictures are tied too,
// to the album: each is a message of its own.)
func isBetterCopy(t waE2E.MessageAssociation_AssociationType) bool {
	switch t {
	case waE2E.MessageAssociation_HD_IMAGE_DUAL_UPLOAD, waE2E.MessageAssociation_HD_VIDEO_DUAL_UPLOAD,
		waE2E.MessageAssociation_HEVC_VIDEO_DUAL_UPLOAD, waE2E.MessageAssociation_AV1_VIDEO_DUAL_UPLOAD,
		waE2E.MessageAssociation_MOTION_PHOTO:
		return true
	}
	return false
}

// Handles m if it is a better copy: true when nothing else is to be done with it.
// Its standard copy not kept yet (it can come after, a history's order is its own):
// the HD one is kept under the standard one's id, and the standard one, when it
// comes, finds it there and is not kept again.
func betterCopy(jid string, a *waE2E.MessageAssociation, m *waE2E.Message, live bool) (bool, string) {
	if a == nil || !isBetterCopy(a.GetAssociationType()) {
		return false, ""
	}
	parent := a.GetParentMessageKey().GetID()
	if parent == "" {
		return true, ""
	}
	// A motion photo's clip: the photo is what is shown.
	if a.GetAssociationType() == waE2E.MessageAssociation_MOTION_PHOTO {
		return true, ""
	}
	var w, h int
	var jpeg []byte
	if img := m.GetImageMessage(); img != nil {
		w, h, jpeg = int(img.GetWidth()), int(img.GetHeight()), img.GetJPEGThumbnail()
	} else if v := m.GetVideoMessage(); v != nil {
		w, h, jpeg = int(v.GetWidth()), int(v.GetHeight()), v.GetJPEGThumbnail()
	} else {
		return true, ""
	}
	var media, kind string
	if db.QueryRow(`SELECT media, kind FROM msgs WHERE chat = ? AND id = ?`, jid, parent).Scan(&media, &kind) != nil {
		return false, parent // not here yet: kept as the standard one
	}
	if kind == "deleted" {
		return true, ""
	}
	raw, err := proto.Marshal(m)
	if err != nil {
		return true, ""
	}
	// The standard copy's file and preview go: the next fetch is the HD file.
	if whole(media) {
		os.Remove(media)
	}
	os.Remove(previewPath(parent))
	t := thumb(parent, jpeg)
	db.Exec(`UPDATE msgs SET raw = ?, w = ?, h = ?, media = CASE WHEN ? != '' THEN ? ELSE media END WHERE chat = ? AND id = ?`,
		raw, w, h, t, t, jid, parent)
	if live && !syncing.Load() {
		changed(jid, parent)
		if kind == "image" || kind == "video" && smallVideo(jid, parent) {
			go fetchMedia(jid, parent)
		}
	}
	return true, ""
}
