package store

import (
	"path/filepath"
	"testing"
)

func TestStoreUnreadAndSearch(t *testing.T) {
	st, err := Open(filepath.Join(t.TempDir(), "messages.db"))
	if err != nil {
		t.Fatalf("Open: %v", err)
	}
	defer st.Close()

	if err := st.UpsertChat("123@s.whatsapp.net", "Alice", false); err != nil {
		t.Fatalf("UpsertChat: %v", err)
	}
	if err := st.UpsertMessage(Message{
		ID:         "m1",
		ChatJID:    "123@s.whatsapp.net",
		SenderJID:  "123@s.whatsapp.net",
		SenderName: "Alice",
		Timestamp:  1000,
		Text:       "Hey, are we still on for pizza tonight?",
	}, nil, true); err != nil {
		t.Fatalf("UpsertMessage m1: %v", err)
	}
	if err := st.UpsertMessage(Message{
		ID:                "m2",
		ChatJID:           "123@s.whatsapp.net",
		SenderJID:         "123@s.whatsapp.net",
		SenderName:        "Alice",
		Timestamp:         1010,
		MediaType:         "ptt",
		MediaMime:         "audio/ogg; codecs=opus",
		MediaDurationSecs: 14,
	}, &MediaMeta{
		MessageID:  "m2",
		ChatJID:    "123@s.whatsapp.net",
		MediaType:  "ptt",
		MimeType:   "audio/ogg; codecs=opus",
		DirectPath: "/v/t62.7117-24/123",
		MediaKey:   []byte{1, 2, 3},
	}, true); err != nil {
		t.Fatalf("UpsertMessage m2: %v", err)
	}

	// Unread count should be 2.
	unread, err := st.ListUnreadChats(0, 10)
	if err != nil {
		t.Fatalf("ListUnreadChats: %v", err)
	}
	if len(unread) != 1 || unread[0].UnreadCount != 2 {
		t.Fatalf("expected 1 unread chat with count 2, got %+v", unread)
	}
	if unread[0].LastMessagePreview != "[voice note 14s]" {
		t.Fatalf("unexpected preview: %q", unread[0].LastMessagePreview)
	}

	// FTS5 search finds "pizza".
	hits, err := st.SearchMessages("pizza", "", 10)
	if err != nil {
		t.Fatalf("SearchMessages: %v", err)
	}
	if len(hits) != 1 || hits[0].ID != "m1" {
		t.Fatalf("expected hit m1, got %+v", hits)
	}

	// Reaction upsert attaches emoji.
	if err := st.UpsertReaction("m1", "999@s.whatsapp.net", "🍕"); err != nil {
		t.Fatalf("UpsertReaction: %v", err)
	}
	msgs, err := st.ListMessages("123@s.whatsapp.net", 10, 0, false)
	if err != nil || len(msgs) != 2 {
		t.Fatalf("ListMessages: err=%v len=%d", err, len(msgs))
	}
	if msgs[0].Reactions["999@s.whatsapp.net"] != "🍕" {
		t.Fatalf("expected pizza reaction, got %+v", msgs[0].Reactions)
	}

	// Media metadata lookup works for m2 and fails for m1.
	meta, err := st.GetMediaMeta("m2")
	if err != nil || meta.DirectPath != "/v/t62.7117-24/123" {
		t.Fatalf("GetMediaMeta m2: err=%v meta=%+v", err, meta)
	}
	if _, err := st.GetMediaMeta("m1"); err == nil {
		t.Fatalf("expected error for non-media message m1")
	}

	// Replying from phone resets unread count to 0.
	if err := st.UpsertMessage(Message{
		ID:         "m3",
		ChatJID:    "123@s.whatsapp.net",
		SenderJID:  "me@s.whatsapp.net",
		SenderName: "Me",
		FromMe:     true,
		Timestamp:  1020,
		Text:       "Yes!",
	}, nil, true); err != nil {
		t.Fatalf("UpsertMessage m3: %v", err)
	}
	unread, _ = st.ListUnreadChats(0, 10)
	if len(unread) != 0 {
		t.Fatalf("expected 0 unread chats after FromMe reply, got %+v", unread)
	}

	// Fallback --since still returns the chat.
	recent, _ := st.ListUnreadChats(1005, 10)
	if len(recent) != 1 {
		t.Fatalf("expected 1 recent chat with since=1005, got %+v", recent)
	}

	// Audit log stores entries in reverse chronological order.
	st.AddAudit("api_call", "GET /api/unread", "", 200)
	entries, err := st.ListAudit(10)
	if err != nil || len(entries) != 1 || entries[0].Summary != "GET /api/unread" {
		t.Fatalf("unexpected audit entries: err=%v entries=%+v", err, entries)
	}
}
