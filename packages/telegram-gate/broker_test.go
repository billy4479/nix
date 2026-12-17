package main

import (
	"bytes"
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"testing"
	"time"
)

type fakeTelegramAPI struct {
	mu          sync.Mutex
	chatID      int64
	nextMsgID   int64
	nextUpdID   int64
	messages    map[int64]string
	keyboards   map[int64][][]inlineButton
	updates     []tgUpdate
	answered    []string
	updateReady chan struct{}
}

func newFakeTelegramAPI(chatID int64) *fakeTelegramAPI {
	return &fakeTelegramAPI{
		chatID:      chatID,
		messages:    make(map[int64]string),
		keyboards:   make(map[int64][][]inlineButton),
		updateReady: make(chan struct{}, 16),
	}
}

func (f *fakeTelegramAPI) handler() http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		var body map[string]any
		_ = json.NewDecoder(r.Body).Decode(&body)
		switch {
		case strings.HasSuffix(r.URL.Path, "/sendMessage"):
			f.mu.Lock()
			f.nextMsgID++
			id := f.nextMsgID
			f.messages[id], _ = body["text"].(string)
			f.keyboards[id] = extractKeyboard(body["reply_markup"])
			f.mu.Unlock()
			_ = json.NewEncoder(w).Encode(map[string]any{
				"ok":     true,
				"result": map[string]any{"message_id": id},
			})
		case strings.HasSuffix(r.URL.Path, "/editMessageText"):
			id := int64(body["message_id"].(float64))
			f.mu.Lock()
			f.messages[id], _ = body["text"].(string)
			f.keyboards[id] = extractKeyboard(body["reply_markup"])
			f.mu.Unlock()
			_ = json.NewEncoder(w).Encode(map[string]any{"ok": true})
		case strings.HasSuffix(r.URL.Path, "/answerCallbackQuery"):
			f.mu.Lock()
			if text, ok := body["text"].(string); ok {
				f.answered = append(f.answered, text)
			}
			f.mu.Unlock()
			_ = json.NewEncoder(w).Encode(map[string]any{"ok": true})
		case strings.HasSuffix(r.URL.Path, "/getUpdates"):
			offset := int64(0)
			if v, ok := body["offset"].(float64); ok {
				offset = int64(v)
			}
			for {
				f.mu.Lock()
				var out []tgUpdate
				for _, u := range f.updates {
					if u.UpdateID >= offset {
						out = append(out, u)
					}
				}
				f.mu.Unlock()
				if len(out) > 0 {
					_ = json.NewEncoder(w).Encode(map[string]any{"ok": true, "result": out})
					return
				}
				select {
				case <-f.updateReady:
				case <-time.After(25 * time.Millisecond):
					_ = json.NewEncoder(w).Encode(map[string]any{"ok": true, "result": []tgUpdate{}})
					return
				case <-r.Context().Done():
					return
				}
			}
		default:
			w.WriteHeader(http.StatusNotFound)
		}
	})
}

func extractKeyboard(raw any) [][]inlineButton {
	m, ok := raw.(map[string]any)
	if !ok {
		return nil
	}
	b, _ := json.Marshal(m["inline_keyboard"])
	var kb [][]inlineButton
	_ = json.Unmarshal(b, &kb)
	return kb
}

func (f *fakeTelegramAPI) click(chatID, msgID int64, callbackData string) {
	f.mu.Lock()
	f.nextUpdID++
	f.updates = append(f.updates, tgUpdate{
		UpdateID: f.nextUpdID,
		CallbackQuery: &tgCallbackQuery{
			ID:   "cb-" + callbackData,
			Data: callbackData,
			Message: &tgMessage{
				MessageID: msgID,
				Chat:      &tgChat{ID: chatID},
			},
		},
	})
	f.mu.Unlock()
	select {
	case f.updateReady <- struct{}{}:
	default:
	}
}

func (f *fakeTelegramAPI) findCallback(msgID int64, suffix string) string {
	f.mu.Lock()
	defer f.mu.Unlock()
	for _, row := range f.keyboards[msgID] {
		for _, btn := range row {
			if strings.HasSuffix(btn.CallbackData, ":"+suffix) {
				return btn.CallbackData
			}
		}
	}
	return ""
}

func TestBrokerApprovalRevokeAndClientIsolation(t *testing.T) {
	ft := newFakeTelegramAPI(12345)
	ts := httptest.NewServer(ft.handler())
	defer ts.Close()

	tg, err := newTelegramClient("tok", "12345", ts.URL)
	if err != nil {
		t.Fatal(err)
	}
	broker := NewBroker(tg)
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	go broker.RunPoller(ctx)

	handlerA := newClientHandler(broker, "agent-exec")
	handlerB := newClientHandler(broker, "wa-reader")

	// 1. Client A sends a prompt.
	reqBody := `{"html":"<b>Approve?</b>","buttons":[[{"text":"Approve 5m","action":"5m"},{"text":"Deny","action":"deny"}]]}`
	rec := httptest.NewRecorder()
	handlerA.ServeHTTP(rec, httptest.NewRequest(http.MethodPost, "/v1/messages", strings.NewReader(reqBody)))
	if rec.Code != http.StatusOK {
		t.Fatalf("send status = %d, body = %s", rec.Code, rec.Body.String())
	}
	var sent struct {
		Token     string `json:"token"`
		MessageID int64  `json:"message_id"`
	}
	if err := json.Unmarshal(rec.Body.Bytes(), &sent); err != nil {
		t.Fatal(err)
	}

	// 2. Client B cannot edit or wait on Client A's token.
	recB := httptest.NewRecorder()
	handlerB.ServeHTTP(recB, httptest.NewRequest(http.MethodPost, "/v1/messages/"+sent.Token+"/edit", strings.NewReader(`{"html":"hijack"}`)))
	if recB.Code != http.StatusNotFound {
		t.Fatalf("cross-client edit status = %d, want 404", recB.Code)
	}

	// 3. Unauthorized chat ID click is ignored.
	cb5m := ft.findCallback(sent.MessageID, "5m")
	if cb5m == "" {
		t.Fatal("missing 5m callback button")
	}
	ft.click(99999, sent.MessageID, cb5m)

	// 4. Authorized chat ID click is delivered even if it arrives before /wait.
	ft.click(12345, sent.MessageID, cb5m)
	time.Sleep(50 * time.Millisecond)

	recWait := httptest.NewRecorder()
	handlerA.ServeHTTP(recWait, httptest.NewRequest(http.MethodGet, "/v1/messages/"+sent.Token+"/wait?timeout=2s", nil))
	if recWait.Code != http.StatusOK {
		t.Fatalf("wait status = %d, body = %s", recWait.Code, recWait.Body.String())
	}
	var waitResp struct {
		Action string `json:"action"`
	}
	_ = json.Unmarshal(recWait.Body.Bytes(), &waitResp)
	if waitResp.Action != "5m" {
		t.Fatalf("action = %q, want 5m", waitResp.Action)
	}

	// 5. Client A edits message to add Revoke button, then waits for Revoke.
	editBody := `{"html":"<b>Lease active</b>","buttons":[[{"text":"Revoke","action":"revoke"}]]}`
	recEdit := httptest.NewRecorder()
	handlerA.ServeHTTP(recEdit, httptest.NewRequest(http.MethodPost, "/v1/messages/"+sent.Token+"/edit", bytes.NewBufferString(editBody)))
	if recEdit.Code != http.StatusOK {
		t.Fatalf("edit status = %d, body = %s", recEdit.Code, recEdit.Body.String())
	}

	cbRevoke := ft.findCallback(sent.MessageID, "revoke")
	if cbRevoke == "" {
		t.Fatal("missing revoke callback button")
	}

	done := make(chan int, 1)
	var revokeAction string
	go func() {
		rw := httptest.NewRecorder()
		handlerA.ServeHTTP(rw, httptest.NewRequest(http.MethodGet, "/v1/messages/"+sent.Token+"/wait?timeout=2s", nil))
		var out struct {
			Action string `json:"action"`
		}
		_ = json.Unmarshal(rw.Body.Bytes(), &out)
		revokeAction = out.Action
		done <- rw.Code
	}()

	time.Sleep(30 * time.Millisecond)
	ft.click(12345, sent.MessageID, cbRevoke)

	if code := <-done; code != http.StatusOK || revokeAction != "revoke" {
		t.Fatalf("revoke wait = (%d, %q), want (200, revoke)", code, revokeAction)
	}

	// 6. Clearing buttons removes token.
	recClear := httptest.NewRecorder()
	handlerA.ServeHTTP(recClear, httptest.NewRequest(http.MethodPost, "/v1/messages/"+sent.Token+"/edit", strings.NewReader(`{"html":"<b>Revoked</b>"}`)))
	if recClear.Code != http.StatusOK {
		t.Fatalf("clear edit status = %d", recClear.Code)
	}
	recAfter := httptest.NewRecorder()
	handlerA.ServeHTTP(recAfter, httptest.NewRequest(http.MethodGet, "/v1/messages/"+sent.Token+"/wait?timeout=100ms", nil))
	if recAfter.Code != http.StatusNotFound {
		t.Fatalf("after-clear wait status = %d, want 404", recAfter.Code)
	}
}

func TestBotTokenIsRedactedFromErrors(t *testing.T) {
	secretToken := "999999:SUPER_SECRET_BOT_TOKEN_DO_NOT_LEAK"
	tg, err := newTelegramClient(secretToken, "12345", "http://127.0.0.1:1")
	if err != nil {
		t.Fatal(err)
	}
	broker := NewBroker(tg)
	handler := newClientHandler(broker, "agent-exec")

	rec := httptest.NewRecorder()
	handler.ServeHTTP(rec, httptest.NewRequest(http.MethodPost, "/v1/messages", strings.NewReader(`{"html":"hi"}`)))
	if rec.Code != http.StatusBadGateway {
		t.Fatalf("status = %d, want 502", rec.Code)
	}
	if strings.Contains(rec.Body.String(), secretToken) {
		t.Fatalf("bot token leaked in error response: %s", rec.Body.String())
	}
}
