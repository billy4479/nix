package gate

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"testing"
	"time"
)

type fakeGateBroker struct {
	mu      sync.Mutex
	nextID  int
	actions map[string]chan string
	edits   []string
	sent    []string
}

func newFakeGateBroker() *fakeGateBroker {
	return &fakeGateBroker{
		actions: make(map[string]chan string),
	}
}

func (f *fakeGateBroker) handler() http.Handler {
	mux := http.NewServeMux()
	mux.HandleFunc("POST /v1/messages", func(w http.ResponseWriter, r *http.Request) {
		f.mu.Lock()
		f.nextID++
		tok := fmt.Sprintf("tok-%d", f.nextID)
		f.actions[tok] = make(chan string, 2)
		f.sent = append(f.sent, tok)
		f.mu.Unlock()
		_ = json.NewEncoder(w).Encode(map[string]any{"token": tok, "message_id": f.nextID})
	})
	mux.HandleFunc("POST /v1/messages/{token}/edit", func(w http.ResponseWriter, r *http.Request) {
		var body struct {
			HTML string `json:"html"`
		}
		_ = json.NewDecoder(r.Body).Decode(&body)
		f.mu.Lock()
		f.edits = append(f.edits, body.HTML)
		f.mu.Unlock()
		_ = json.NewEncoder(w).Encode(map[string]bool{"ok": true})
	})
	mux.HandleFunc("GET /v1/messages/{token}/wait", func(w http.ResponseWriter, r *http.Request) {
		tok := r.PathValue("token")
		f.mu.Lock()
		ch := f.actions[tok]
		f.mu.Unlock()
		if ch == nil {
			w.WriteHeader(http.StatusNotFound)
			return
		}
		select {
		case act := <-ch:
			_ = json.NewEncoder(w).Encode(map[string]string{"action": act})
		case <-r.Context().Done():
			w.WriteHeader(http.StatusRequestTimeout)
		}
	})
	return mux
}

func (f *fakeGateBroker) latestToken() string {
	f.mu.Lock()
	defer f.mu.Unlock()
	if len(f.sent) == 0 {
		return ""
	}
	return f.sent[len(f.sent)-1]
}

func (f *fakeGateBroker) sendAction(token, action string) {
	f.mu.Lock()
	ch := f.actions[token]
	f.mu.Unlock()
	if ch != nil {
		ch <- action
	}
}

func TestGateApproveRevokeAndCooldown(t *testing.T) {
	fb := newFakeGateBroker()
	srv := httptest.NewServer(fb.handler())
	defer srv.Close()

	now := time.Date(2026, 12, 17, 15, 0, 0, 0, time.UTC)
	var nowMu sync.Mutex
	getNow := func() time.Time {
		nowMu.Lock()
		defer nowMu.Unlock()
		return now
	}
	advance := func(d time.Duration) {
		nowMu.Lock()
		now = now.Add(d)
		nowMu.Unlock()
	}

	g := New(Config{
		GateBaseURL:  srv.URL,
		DenyCooldown: 30 * time.Second,
		RequestTTL:   5 * time.Second,
		Now:          getNow,
	})

	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()

	// 1. Request approval -> approve 5m via telegram-gate.
	errCh := make(chan error, 1)
	go func() {
		_, err := g.RequestAccess(ctx, "Catch up on unread chats")
		errCh <- err
	}()

	var tok1 string
	deadline := time.Now().Add(2 * time.Second)
	for time.Now().Before(deadline) {
		if tok1 = fb.latestToken(); tok1 != "" {
			break
		}
		time.Sleep(10 * time.Millisecond)
	}
	if tok1 == "" {
		t.Fatalf("expected message token to be sent")
	}

	fb.sendAction(tok1, "approve5")
	if err := <-errCh; err != nil {
		t.Fatalf("expected approval, got %v", err)
	}
	if !g.IsActive() {
		t.Fatalf("expected lease to be active")
	}

	// Revoking via Telegram callback immediately locks access.
	fb.sendAction(tok1, "revoke")
	deadline = time.Now().Add(2 * time.Second)
	for time.Now().Before(deadline) && g.IsActive() {
		time.Sleep(10 * time.Millisecond)
	}
	if g.IsActive() {
		t.Fatalf("expected lease to be inactive after telegram revoke")
	}

	// 2. Deny -> triggers cooldown.
	go func() {
		_, err := g.RequestAccess(ctx, "Second request")
		errCh <- err
	}()
	var tok2 string
	deadline = time.Now().Add(2 * time.Second)
	for time.Now().Before(deadline) {
		if c := fb.latestToken(); c != "" && c != tok1 {
			tok2 = c
			break
		}
		time.Sleep(10 * time.Millisecond)
	}
	if tok2 == "" {
		t.Fatalf("expected second message token")
	}
	fb.sendAction(tok2, "deny")
	if err := <-errCh; !errors.Is(err, ErrDenied) {
		t.Fatalf("expected ErrDenied, got %v", err)
	}

	// Immediate retry must hit cooldown.
	if _, err := g.RequestAccess(ctx, "Spam retry"); !errors.Is(err, ErrCooldown) {
		t.Fatalf("expected ErrCooldown, got %v", err)
	}

	// After cooldown elapses, request is allowed again.
	advance(31 * time.Second)
	if st := g.Status(); st.CooldownSecs != 0 {
		t.Fatalf("expected cooldown 0 after advancing clock, got %d", st.CooldownSecs)
	}

	// Sanity check that edits were sent.
	fb.mu.Lock()
	editCount := len(fb.edits)
	fb.mu.Unlock()
	if editCount == 0 || !strings.Contains(fb.edits[0], "approved") {
		t.Fatalf("expected approved edit, got %v", fb.edits)
	}
}
