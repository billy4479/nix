package gate

import (
	"context"
	"encoding/json"
	"errors"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"testing"
	"time"
)

type fakeTelegram struct {
	mu           sync.Mutex
	sentButtons  []string
	nextUpdates  []tgUpdate
	edits        []string
	nextUpdateID int64
	chatID       int64
}

func (f *fakeTelegram) handler() http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		var payload map[string]any
		_ = json.NewDecoder(r.Body).Decode(&payload)

		method := r.URL.Path[strings.LastIndex(r.URL.Path, "/")+1:]
		w.Header().Set("Content-Type", "application/json")

		switch method {
		case "sendMessage":
			f.mu.Lock()
			if rm, ok := payload["reply_markup"].(map[string]any); ok {
				if rows, ok := rm["inline_keyboard"].([]any); ok {
					for _, row := range rows {
						for _, btn := range row.([]any) {
							if cb, ok := btn.(map[string]any)["callback_data"].(string); ok {
								f.sentButtons = append(f.sentButtons, cb)
							}
						}
					}
				}
			}
			f.mu.Unlock()
			_ = json.NewEncoder(w).Encode(map[string]any{
				"ok": true,
				"result": map[string]any{
					"message_id": 42,
					"chat":       map[string]any{"id": f.chatID},
				},
			})
		case "editMessageText":
			f.mu.Lock()
			if txt, ok := payload["text"].(string); ok {
				f.edits = append(f.edits, txt)
			}
			f.mu.Unlock()
			_ = json.NewEncoder(w).Encode(map[string]any{"ok": true, "result": true})
		case "answerCallbackQuery":
			_ = json.NewEncoder(w).Encode(map[string]any{"ok": true, "result": true})
		case "getUpdates":
			f.mu.Lock()
			out := f.nextUpdates
			f.nextUpdates = nil
			f.mu.Unlock()
			if out == nil {
				out = []tgUpdate{}
			}
			_ = json.NewEncoder(w).Encode(map[string]any{"ok": true, "result": out})
		default:
			w.WriteHeader(http.StatusNotFound)
		}
	})
}

func (f *fakeTelegram) enqueueCallback(chatID int64, data string) {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.nextUpdateID++
	u := tgUpdate{
		UpdateID: f.nextUpdateID,
		CallbackQuery: &tgCallbackQuery{
			ID:   "cb-1",
			Data: data,
			Message: &tgMessage{
				MessageID: 42,
			},
		},
	}
	u.CallbackQuery.Message.Chat.ID = chatID
	f.nextUpdates = append(f.nextUpdates, u)
}

func (f *fakeTelegram) findButton(prefix string) string {
	f.mu.Lock()
	defer f.mu.Unlock()
	for i := len(f.sentButtons) - 1; i >= 0; i-- {
		if strings.HasPrefix(f.sentButtons[i], prefix) {
			return f.sentButtons[i]
		}
	}
	return ""
}

func TestGateApproveRevokeAndCooldown(t *testing.T) {
	ft := &fakeTelegram{chatID: 12345}
	srv := httptest.NewServer(ft.handler())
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
		BotToken:     "test-token",
		ChatID:       "12345",
		APIBaseURL:   srv.URL,
		DenyCooldown: 30 * time.Second,
		RequestTTL:   5 * time.Second,
		Now:          getNow,
	})

	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	go g.RunPoller(ctx)

	// 1. Request approval -> approve 5m via Telegram callback.
	errCh := make(chan error, 1)
	go func() {
		_, err := g.RequestAccess(ctx, "Catch up on unread chats")
		errCh <- err
	}()

	var approveCB string
	deadline := time.Now().Add(2 * time.Second)
	for time.Now().Before(deadline) {
		if approveCB = ft.findButton("approve5:"); approveCB != "" {
			break
		}
		time.Sleep(10 * time.Millisecond)
	}
	if approveCB == "" {
		t.Fatalf("expected approve5 button to be sent")
	}

	// Callback from wrong chat ID must be ignored.
	ft.enqueueCallback(99999, approveCB)
	time.Sleep(50 * time.Millisecond)
	if g.IsActive() {
		t.Fatalf("wrong chat ID must not approve lease")
	}

	// Callback from authorized chat ID approves the lease.
	ft.enqueueCallback(12345, approveCB)
	if err := <-errCh; err != nil {
		t.Fatalf("expected approval, got %v", err)
	}
	if !g.IsActive() {
		t.Fatalf("expected lease to be active")
	}

	// Revoking via admin UI immediately locks access.
	if !g.Revoke("admin-ui") {
		t.Fatalf("expected Revoke to return true")
	}
	if g.IsActive() {
		t.Fatalf("expected lease to be inactive after revoke")
	}

	// 2. Deny -> triggers cooldown.
	go func() {
		_, err := g.RequestAccess(ctx, "Second request")
		errCh <- err
	}()
	var denyCB string
	deadline = time.Now().Add(2 * time.Second)
	for time.Now().Before(deadline) {
		if c := ft.findButton("deny:"); c != "" && c != strings.Replace(approveCB, "approve5:", "deny:", 1) {
			denyCB = c
			break
		}
		time.Sleep(10 * time.Millisecond)
	}
	if denyCB == "" {
		t.Fatalf("expected deny button for second request")
	}
	ft.enqueueCallback(12345, denyCB)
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
}
