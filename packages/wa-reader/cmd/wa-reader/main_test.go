package main

import (
	"bytes"
	"strings"
	"testing"
	"time"
)

func TestWriteMessagesText(t *testing.T) {
	raw := mustJSON(map[string]any{
		"chat_jid": "120363000000000000@g.us",
		"messages": []cliMessage{
			{
				ID:         "m1",
				SenderJID:  "111@s.whatsapp.net",
				SenderName: "Alice",
				Timestamp:  time.Date(2026, 12, 17, 14, 20, 0, 0, time.UTC).Unix(),
				Text:       "Line one\nLine two",
			},
			{
				ID:         "m2",
				SenderJID:  "me@s.whatsapp.net",
				SenderName: "Me",
				FromMe:     true,
				Timestamp:  time.Date(2026, 12, 17, 14, 21, 0, 0, time.UTC).Unix(),
				QuotedText: "Line one\nLine two",
				Text:       "Got it!",
			},
			{
				ID:           "m3",
				SenderJID:    "222@s.whatsapp.net",
				SenderName:   "Bob",
				Timestamp:    time.Date(2026, 12, 17, 14, 22, 0, 0, time.UTC).Unix(),
				MediaType:    "image",
				MediaCaption: "Here is the menu",
			},
			{
				ID:                "m4",
				SenderJID:         "111@s.whatsapp.net",
				SenderName:        "Alice",
				Timestamp:         time.Date(2026, 12, 17, 14, 23, 0, 0, time.UTC).Unix(),
				MediaType:         "ptt",
				MediaDurationSecs: 14,
			},
			{
				ID:            "m5",
				SenderJID:     "222@s.whatsapp.net",
				SenderName:    "Bob",
				Timestamp:     time.Date(2026, 12, 17, 14, 24, 0, 0, time.UTC).Unix(),
				MediaType:     "document",
				MediaFilename: "invoice.pdf",
			},
		},
	})

	var buf bytes.Buffer
	if err := writeMessagesText(&buf, raw, time.UTC); err != nil {
		t.Fatalf("writeMessagesText: %v", err)
	}

	want := strings.Join([]string{
		`[2026-12-17 14:20] Alice: Line one Line two`,
		`[2026-12-17 14:21] [me] (replying to: "Line one Line two"): Got it!`,
		`[2026-12-17 14:22] Bob: [image id:m3] Here is the menu`,
		`[2026-12-17 14:23] Alice: [ptt 14s id:m4]`,
		`[2026-12-17 14:24] Bob: [document: invoice.pdf id:m5]`,
	}, "\n") + "\n"

	if buf.String() != want {
		t.Fatalf("unexpected text output:\ngot:\n%s\nwant:\n%s", buf.String(), want)
	}
}
