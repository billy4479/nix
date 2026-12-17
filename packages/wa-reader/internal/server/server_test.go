package server

import (
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"testing"
	"time"

	"wa-reader/internal/gate"
	"wa-reader/internal/store"
	"wa-reader/internal/wa"
)

type fakeWA struct {
	qr   string
	data []byte
}

func (f *fakeWA) Status() wa.Status {
	return wa.Status{Paired: f.qr == "", Connected: f.qr == "", HasQR: f.qr != ""}
}

func (f *fakeWA) CurrentQR() string { return f.qr }

func (f *fakeWA) DownloadMedia(_ context.Context, _ *store.MediaMeta) ([]byte, error) {
	return f.data, nil
}

func (f *fakeWA) Logout(_ context.Context) error { return nil }

func TestRouteIsolationAndLeaseGating(t *testing.T) {
	st, err := store.Open(filepath.Join(t.TempDir(), "messages.db"))
	if err != nil {
		t.Fatalf("store.Open: %v", err)
	}
	defer st.Close()

	_ = st.UpsertChat("111@s.whatsapp.net", "Bob", false)
	_ = st.UpsertMessage(store.Message{
		ID:         "msg1",
		ChatJID:    "111@s.whatsapp.net",
		SenderJID:  "111@s.whatsapp.net",
		SenderName: "Bob",
		Timestamp:  time.Now().Unix(),
		Text:       "hello world",
	}, nil, true)

	g := gate.New(gate.Config{Audit: st.AddAudit})
	srv := New(st, g, &fakeWA{qr: "test-qr-code"}, []string{"10.0.1.6"})
	h := srv.Handler()

	// 1. Agent container IP (10.0.1.27) MUST be blocked from admin routes.
	for _, tc := range []struct {
		method string
		path   string
	}{
		{"GET", "/"},
		{"GET", "/admin/status"},
		{"GET", "/admin/qr.png"},
		{"POST", "/admin/revoke"},
		{"POST", "/admin/logout"},
	} {
		req := httptest.NewRequest(tc.method, tc.path, nil)
		req.RemoteAddr = "10.0.1.27:54321"
		rec := httptest.NewRecorder()
		h.ServeHTTP(rec, req)
		if rec.Code != http.StatusForbidden {
			t.Fatalf("expected 403 for agent IP on %s %s, got %d", tc.method, tc.path, rec.Code)
		}
	}

	// 2. Nginx proxy IP (10.0.1.6) CAN access admin UI and QR PNG.
	req := httptest.NewRequest("GET", "/admin/qr.png", nil)
	req.RemoteAddr = "10.0.1.6:44321"
	rec := httptest.NewRecorder()
	h.ServeHTTP(rec, req)
	if rec.Code != http.StatusOK || rec.Header().Get("Content-Type") != "image/png" {
		t.Fatalf("expected 200 image/png from nginx IP, got %d %q", rec.Code, rec.Header().Get("Content-Type"))
	}

	// 3. Agent API returns 403 approval_required when no lease is active.
	req = httptest.NewRequest("GET", "/api/unread", nil)
	req.RemoteAddr = "10.0.1.27:54321"
	rec = httptest.NewRecorder()
	h.ServeHTTP(rec, req)
	if rec.Code != http.StatusForbidden {
		t.Fatalf("expected 403 on /api/unread without lease, got %d", rec.Code)
	}
	var errBody map[string]any
	_ = json.Unmarshal(rec.Body.Bytes(), &errBody)
	if errBody["error"] != "approval_required" {
		t.Fatalf("expected error=approval_required, got %+v", errBody)
	}

	// 4. Audit log recorded the blocked admin attempts and denied API call.
	audit, err := st.ListAudit(20)
	if err != nil || len(audit) < 6 {
		t.Fatalf("expected >= 6 audit entries, got %d (err=%v)", len(audit), err)
	}
}

func TestParseTimeParam(t *testing.T) {
	ts, err := parseTimeParam("before", "1700000000")
	if err != nil || ts != 1700000000 {
		t.Fatalf("unix parse: ts=%d err=%v", ts, err)
	}
	ts, err = parseTimeParam("before", "2026-12-17T10:00:00Z")
	if err != nil || ts != time.Date(2026, 12, 17, 10, 0, 0, 0, time.UTC).Unix() {
		t.Fatalf("RFC3339 parse: ts=%d err=%v", ts, err)
	}
	if _, err := parseTimeParam("before", "not-a-time"); err == nil {
		t.Fatalf("expected error for invalid time param")
	}
}
