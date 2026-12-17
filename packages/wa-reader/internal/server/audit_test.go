package server

import (
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"testing"
	"time"

	"wa-reader/internal/gate"
	"wa-reader/internal/store"
)

func TestAdminStatusFormatsAuditEntries(t *testing.T) {
	st, err := store.Open(filepath.Join(t.TempDir(), "messages.db"))
	if err != nil {
		t.Fatalf("store.Open: %v", err)
	}
	defer st.Close()

	// Seed contacts, LID mapping, group chat, and media messages.
	_ = st.UpsertContact("393471112233@s.whatsapp.net", "Bobby", "Bob Rossi")
	_ = st.UpsertLIDMapping("999888777@lid", "393471112233@s.whatsapp.net")
	_ = st.UpsertChat("12036304291827364@g.us", "Family Group", true)
	_ = st.UpsertMessage(store.Message{
		ID:                "voice-1",
		ChatJID:           "12036304291827364@g.us",
		SenderJID:         "393471112233@s.whatsapp.net",
		Timestamp:         time.Now().Unix(),
		MediaType:         "ptt",
		MediaDurationSecs: 12,
	}, nil, false)
	_ = st.UpsertMessage(store.Message{
		ID:            "doc-1",
		ChatJID:       "999888777@lid",
		SenderJID:     "999888777@lid",
		Timestamp:     time.Now().Unix(),
		MediaType:     "document",
		MediaFilename: "invoice.pdf",
	}, nil, false)

	// Record representative audit entries (newest will be returned first).
	st.AddAudit("access_request", "Requested Telegram approval", "Catch up on unread chats", http.StatusAccepted)
	st.AddAudit("access_decision", "Approved for 5m0s", "Catch up on unread chats", http.StatusOK)
	st.AddAudit("api_call", "GET /api/unread", "since=24h&limit=50", http.StatusOK)
	st.AddAudit("api_call", "GET /api/chats/12036304291827364%40g.us/messages", "unread_only=1&limit=20", http.StatusOK)
	st.AddAudit("api_call", "GET /api/chats/999888777@lid/messages", "since=7d&limit=50", http.StatusOK)
	st.AddAudit("api_call", "GET /api/chats/393479999999@s.whatsapp.net/messages", "limit=10", http.StatusOK)
	st.AddAudit("api_call", "GET /api/search", "q=dinner&chat=12036304291827364%40g.us&limit=30", http.StatusOK)
	st.AddAudit("api_call", "GET /api/search", "q=tickets", http.StatusOK)
	st.AddAudit("api_call", "GET /api/media/voice-1", "", http.StatusOK)
	st.AddAudit("api_call", "GET /api/media/doc-1", "", http.StatusOK)
	st.AddAudit("api_call", "GET /api/media/missing-id", "", http.StatusNotFound)
	st.AddAudit("api_call", "Denied (no active lease)", "/api/chats/999888777@lid/messages?limit=50", http.StatusForbidden)
	st.AddAudit("access_revoke", "Lease revoked (telegram)", "Catch up on unread chats", http.StatusOK)

	srv := New(st, gate.New(gate.Config{Audit: st.AddAudit}), &fakeWA{}, nil)
	req := httptest.NewRequest(http.MethodGet, "/admin/status", nil)
	req.RemoteAddr = "127.0.0.1:12345"
	rec := httptest.NewRecorder()
	srv.Handler().ServeHTTP(rec, req)

	if rec.Code != http.StatusOK {
		t.Fatalf("expected 200, got %d", rec.Code)
	}

	var resp struct {
		Audit []AuditView `json:"audit"`
	}
	if err := json.Unmarshal(rec.Body.Bytes(), &resp); err != nil {
		t.Fatalf("unmarshal: %v", err)
	}

	// Reverse to chronological order for easy assertions.
	got := resp.Audit
	for i, j := 0, len(got)-1; i < j; i, j = i+1, j-1 {
		got[i], got[j] = got[j], got[i]
	}

	want := []struct {
		category string
		action   string
		chat     string
		note     string
		outcome  string
		level    string
	}{
		{"Access", "Requested Telegram approval", "", "Catch up on unread chats", "Pending", "warn"},
		{"Access", "Approved for 5m", "", "Catch up on unread chats", "Approved", "ok"},
		{"Read", "Listed unread chats", "All chats", "since 24h · limit 50", "OK", "ok"},
		{"Read", "Read unread messages", "Family Group", "limit 20", "OK", "ok"},
		{"Read", "Read messages", "Bob Rossi", "since 7d · limit 50", "OK", "ok"},
		{"Read", "Read messages", "+393479999999", "limit 10", "OK", "ok"},
		{"Search", "Searched messages", "Family Group", `"dinner" · limit 30`, "OK", "ok"},
		{"Search", "Searched messages", "All chats", `"tickets"`, "OK", "ok"},
		{"Media", "Downloaded voice note", "Family Group", "", "OK", "ok"},
		{"Media", "Downloaded document", "Bob Rossi", "invoice.pdf", "OK", "ok"},
		{"Media", "Downloaded media", "", "ID: missing-id", "Not found", "warn"},
		{"Read", "Read messages", "Bob Rossi", "limit 50", "No lease", "warn"},
		{"Access", "Lease revoked (Telegram)", "", "Catch up on unread chats", "Revoked", "warn"},
	}

	if len(got) != len(want) {
		t.Fatalf("got %d audit entries, want %d", len(got), len(want))
	}

	for i, w := range want {
		g := got[i]
		if g.Category != w.category || g.Action != w.action || g.Chat != w.chat || g.Note != w.note || g.Outcome != w.outcome || g.Level != w.level {
			t.Errorf("entry[%d] mismatch:\n  got:  cat=%q action=%q chat=%q note=%q outcome=%q level=%q\n  want: cat=%q action=%q chat=%q note=%q outcome=%q level=%q",
				i, g.Category, g.Action, g.Chat, g.Note, g.Outcome, g.Level,
				w.category, w.action, w.chat, w.note, w.outcome, w.level)
		}
	}
}
