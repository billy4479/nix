package gate

import (
	"bytes"
	"context"
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"html"
	"io"
	"log"
	"net/http"
	"strings"
	"sync"
	"time"
)

var (
	ErrAlreadyPending = errors.New("an approval request is already pending")
	ErrCooldown       = errors.New("approval recently denied; please wait before retrying")
	ErrDenied         = errors.New("access request denied")
	ErrTimedOut       = errors.New("approval request timed out")
	ErrNoTelegram     = errors.New("telegram approval bot is not configured")
)

type AuditFunc func(kind, summary, detail string, status int)

type Status struct {
	Active         bool      `json:"active"`
	ExpiresAt      time.Time `json:"expires_at,omitempty"`
	RemainingSecs  int64     `json:"remaining_secs"`
	Reason         string    `json:"reason,omitempty"`
	Pending        bool      `json:"pending"`
	PendingReason  string    `json:"pending_reason,omitempty"`
	CooldownSecs   int64     `json:"cooldown_secs"`
	TelegramActive bool      `json:"telegram_active"`
}

type pendingRequest struct {
	id        string
	reason    string
	msgID     int64
	createdAt time.Time
	resultCh  chan decision
}

type decision struct {
	approved bool
	duration time.Duration
}

type Gate struct {
	mu            sync.Mutex
	now           func() time.Time
	audit         AuditFunc
	tg            *telegramClient
	denyCooldown  time.Duration
	requestTTL    time.Duration
	leaseUntil    time.Time
	leaseReason   string
	leaseMsgID    int64
	leaseID       string
	cooldownUntil time.Time
	pending       *pendingRequest
}

type Config struct {
	BotToken     string
	ChatID       string
	APIBaseURL   string // optional, defaults to https://api.telegram.org
	DenyCooldown time.Duration
	RequestTTL   time.Duration
	Audit        AuditFunc
	Now          func() time.Time
}

func New(cfg Config) *Gate {
	nowFn := cfg.Now
	if nowFn == nil {
		nowFn = time.Now
	}
	cooldown := cfg.DenyCooldown
	if cooldown <= 0 {
		cooldown = 60 * time.Second
	}
	reqTTL := cfg.RequestTTL
	if reqTTL <= 0 {
		reqTTL = 2 * time.Minute
	}
	audit := cfg.Audit
	if audit == nil {
		audit = func(string, string, string, int) {}
	}
	var tg *telegramClient
	if strings.TrimSpace(cfg.BotToken) != "" && strings.TrimSpace(cfg.ChatID) != "" {
		tg = newTelegramClient(strings.TrimSpace(cfg.BotToken), strings.TrimSpace(cfg.ChatID), cfg.APIBaseURL)
	}
	return &Gate{
		now:          nowFn,
		audit:        audit,
		tg:           tg,
		denyCooldown: cooldown,
		requestTTL:   reqTTL,
	}
}

func (g *Gate) RunPoller(ctx context.Context) {
	if g.tg == nil {
		return
	}
	var offset int64
	for {
		if ctx.Err() != nil {
			return
		}
		updates, err := g.tg.getUpdates(ctx, offset, 25)
		if err != nil {
			if ctx.Err() != nil {
				return
			}
			log.Printf("telegram getUpdates error: %v", err)
			select {
			case <-time.After(3 * time.Second):
			case <-ctx.Done():
				return
			}
			continue
		}
		for _, u := range updates {
			if u.UpdateID >= offset {
				offset = u.UpdateID + 1
			}
			if u.CallbackQuery != nil {
				g.handleCallback(ctx, u.CallbackQuery)
			}
		}
	}
}

func (g *Gate) IsActive() bool {
	g.mu.Lock()
	defer g.mu.Unlock()
	return g.now().Before(g.leaseUntil)
}

func (g *Gate) Status() Status {
	g.mu.Lock()
	defer g.mu.Unlock()
	now := g.now()
	st := Status{
		TelegramActive: g.tg != nil,
	}
	if now.Before(g.leaseUntil) {
		st.Active = true
		st.ExpiresAt = g.leaseUntil
		st.RemainingSecs = int64(g.leaseUntil.Sub(now).Seconds())
		st.Reason = g.leaseReason
	}
	if g.pending != nil {
		st.Pending = true
		st.PendingReason = g.pending.reason
	}
	if now.Before(g.cooldownUntil) {
		st.CooldownSecs = int64(g.cooldownUntil.Sub(now).Seconds())
	}
	return st
}

func (g *Gate) Revoke(source string) bool {
	g.mu.Lock()
	now := g.now()
	wasActive := now.Before(g.leaseUntil)
	msgID := g.leaseMsgID
	reason := g.leaseReason
	g.leaseUntil = time.Time{}
	g.leaseReason = ""
	g.leaseMsgID = 0
	g.leaseID = ""
	g.mu.Unlock()

	if wasActive {
		g.audit("access_revoke", "Lease revoked ("+source+")", reason, 200)
		if g.tg != nil && msgID != 0 {
			ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
			defer cancel()
			text := fmt.Sprintf("<b>WhatsApp read-only access revoked</b> (%s)\nReason: %s", html.EscapeString(source), html.EscapeString(reason))
			_ = g.tg.editMessage(ctx, msgID, text, nil)
		}
	}
	return wasActive
}

func (g *Gate) RequestAccess(ctx context.Context, reason string) (Status, error) {
	reason = strings.TrimSpace(reason)
	if reason == "" {
		reason = "Read WhatsApp messages"
	}
	if len(reason) > 200 {
		reason = reason[:200]
	}

	g.mu.Lock()
	now := g.now()
	if now.Before(g.leaseUntil) {
		st := Status{
			Active:         true,
			ExpiresAt:      g.leaseUntil,
			RemainingSecs:  int64(g.leaseUntil.Sub(now).Seconds()),
			Reason:         g.leaseReason,
			TelegramActive: g.tg != nil,
		}
		g.mu.Unlock()
		return st, nil
	}
	if g.tg == nil {
		g.mu.Unlock()
		return Status{}, ErrNoTelegram
	}
	if now.Before(g.cooldownUntil) {
		g.mu.Unlock()
		g.audit("access_request", "Blocked by denial cooldown", reason, 429)
		return g.Status(), ErrCooldown
	}
	if g.pending != nil {
		g.mu.Unlock()
		return g.Status(), ErrAlreadyPending
	}

	reqID := randomToken()
	req := &pendingRequest{
		id:        reqID,
		reason:    reason,
		createdAt: now,
		resultCh:  make(chan decision, 1),
	}
	g.pending = req
	g.mu.Unlock()

	g.audit("access_request", "Requested Telegram approval", reason, 202)

	text := fmt.Sprintf(
		"<b>WhatsApp read-only access requested</b>\nReason: %s\n\nTap below to allow temporary read-only access:",
		html.EscapeString(reason),
	)
	keyboard := [][]inlineButton{
		{
			{Text: "Approve 5m", CallbackData: "approve5:" + reqID},
			{Text: "Approve 15m", CallbackData: "approve15:" + reqID},
		},
		{
			{Text: "Deny", CallbackData: "deny:" + reqID},
		},
	}

	sendCtx, sendCancel := context.WithTimeout(ctx, 10*time.Second)
	msgID, err := g.tg.sendMessage(sendCtx, text, keyboard)
	sendCancel()
	if err != nil {
		g.mu.Lock()
		if g.pending == req {
			g.pending = nil
		}
		g.mu.Unlock()
		g.audit("access_decision", "Telegram send failed", err.Error(), 502)
		return g.Status(), fmt.Errorf("failed to send telegram approval: %w", err)
	}

	g.mu.Lock()
	if g.pending == req {
		req.msgID = msgID
	}
	g.mu.Unlock()

	timer := time.NewTimer(g.requestTTL)
	defer timer.Stop()

	select {
	case dec := <-req.resultCh:
		if !dec.approved {
			return g.Status(), ErrDenied
		}
		return g.Status(), nil
	case <-timer.C:
		g.expirePending(req, "timed out")
		return g.Status(), ErrTimedOut
	case <-ctx.Done():
		g.expirePending(req, "client cancelled")
		return g.Status(), ctx.Err()
	}
}

func (g *Gate) expirePending(req *pendingRequest, why string) {
	g.mu.Lock()
	if g.pending != req {
		g.mu.Unlock()
		return
	}
	msgID := req.msgID
	reason := req.reason
	g.pending = nil
	g.mu.Unlock()

	g.audit("access_decision", "Approval request "+why, reason, 408)
	if g.tg != nil && msgID != 0 {
		ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer cancel()
		text := fmt.Sprintf("<b>WhatsApp access request %s</b>\nReason: %s", html.EscapeString(why), html.EscapeString(reason))
		_ = g.tg.editMessage(ctx, msgID, text, nil)
	}
}

func (g *Gate) handleCallback(ctx context.Context, cb *tgCallbackQuery) {
	if cb.Message == nil || fmt.Sprintf("%d", cb.Message.Chat.ID) != g.tg.chatID {
		return
	}
	parts := strings.SplitN(cb.Data, ":", 2)
	if len(parts) != 2 {
		return
	}
	action, id := parts[0], parts[1]

	switch action {
	case "approve5", "approve15":
		dur := 5 * time.Minute
		if action == "approve15" {
			dur = 15 * time.Minute
		}
		g.mu.Lock()
		req := g.pending
		if req == nil || req.id != id {
			g.mu.Unlock()
			_ = g.tg.answerCallback(ctx, cb.ID, "Request already expired or handled")
			return
		}
		now := g.now()
		g.pending = nil
		g.leaseUntil = now.Add(dur)
		g.leaseReason = req.reason
		g.leaseMsgID = cb.Message.MessageID
		g.leaseID = req.id
		expiresAt := g.leaseUntil
		reason := req.reason
		g.mu.Unlock()

		g.audit("access_decision", fmt.Sprintf("Approved for %s", dur), reason, 200)
		_ = g.tg.answerCallback(ctx, cb.ID, fmt.Sprintf("Approved for %s", dur))
		text := fmt.Sprintf(
			"<b>WhatsApp read-only access approved</b> (%s)\nReason: %s\nExpires at: %s",
			dur,
			html.EscapeString(reason),
			expiresAt.Format("15:04:05 MST"),
		)
		revokeKB := [][]inlineButton{{{Text: "Revoke now", CallbackData: "revoke:" + id}}}
		_ = g.tg.editMessage(ctx, cb.Message.MessageID, text, revokeKB)
		select {
		case req.resultCh <- decision{approved: true, duration: dur}:
		default:
		}

	case "deny":
		g.mu.Lock()
		req := g.pending
		if req == nil || req.id != id {
			g.mu.Unlock()
			_ = g.tg.answerCallback(ctx, cb.ID, "Request already expired or handled")
			return
		}
		g.pending = nil
		g.cooldownUntil = g.now().Add(g.denyCooldown)
		reason := req.reason
		g.mu.Unlock()

		g.audit("access_decision", "Denied via Telegram", reason, 403)
		_ = g.tg.answerCallback(ctx, cb.ID, "Denied")
		text := fmt.Sprintf("<b>WhatsApp access request denied</b>\nReason: %s", html.EscapeString(reason))
		_ = g.tg.editMessage(ctx, cb.Message.MessageID, text, nil)
		select {
		case req.resultCh <- decision{approved: false}:
		default:
		}

	case "revoke":
		g.mu.Lock()
		matches := g.leaseID == id && g.now().Before(g.leaseUntil)
		g.mu.Unlock()
		if !matches {
			_ = g.tg.answerCallback(ctx, cb.ID, "Lease already expired or revoked")
			return
		}
		g.Revoke("telegram")
		_ = g.tg.answerCallback(ctx, cb.ID, "Access revoked")
	}
}

func randomToken() string {
	var b [8]byte
	_, _ = rand.Read(b[:])
	return hex.EncodeToString(b[:])
}

// --- Minimal Telegram Bot API client ---

type telegramClient struct {
	token   string
	chatID  string
	baseURL string
	http    *http.Client
}

type inlineButton struct {
	Text         string `json:"text"`
	CallbackData string `json:"callback_data"`
}

type tgUpdate struct {
	UpdateID      int64            `json:"update_id"`
	CallbackQuery *tgCallbackQuery `json:"callback_query"`
}

type tgCallbackQuery struct {
	ID      string     `json:"id"`
	Data    string     `json:"data"`
	Message *tgMessage `json:"message"`
}

type tgMessage struct {
	MessageID int64 `json:"message_id"`
	Chat      struct {
		ID int64 `json:"id"`
	} `json:"chat"`
}

func newTelegramClient(token, chatID, baseURL string) *telegramClient {
	if baseURL == "" {
		baseURL = "https://api.telegram.org"
	}
	return &telegramClient{
		token:   token,
		chatID:  chatID,
		baseURL: strings.TrimRight(baseURL, "/"),
		http:    &http.Client{Timeout: 40 * time.Second},
	}
}

func (c *telegramClient) endpoint(method string) string {
	return fmt.Sprintf("%s/bot%s/%s", c.baseURL, c.token, method)
}

func (c *telegramClient) call(ctx context.Context, method string, payload any, out any) error {
	body, err := json.Marshal(payload)
	if err != nil {
		return err
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, c.endpoint(method), bytes.NewReader(body))
	if err != nil {
		return err
	}
	req.Header.Set("Content-Type", "application/json")
	resp, err := c.http.Do(req)
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	raw, err := io.ReadAll(io.LimitReader(resp.Body, 1<<20))
	if err != nil {
		return err
	}
	var envelope struct {
		OK          bool            `json:"ok"`
		Description string          `json:"description"`
		Result      json.RawMessage `json:"result"`
	}
	if err := json.Unmarshal(raw, &envelope); err != nil {
		return fmt.Errorf("telegram %s: decode response (status %d): %w", method, resp.StatusCode, err)
	}
	if !envelope.OK {
		return fmt.Errorf("telegram %s: %s", method, envelope.Description)
	}
	if out != nil && len(envelope.Result) > 0 {
		return json.Unmarshal(envelope.Result, out)
	}
	return nil
}

func (c *telegramClient) sendMessage(ctx context.Context, text string, keyboard [][]inlineButton) (int64, error) {
	payload := map[string]any{
		"chat_id":    c.chatID,
		"text":       text,
		"parse_mode": "HTML",
	}
	if len(keyboard) > 0 {
		payload["reply_markup"] = map[string]any{"inline_keyboard": keyboard}
	}
	var msg tgMessage
	if err := c.call(ctx, "sendMessage", payload, &msg); err != nil {
		return 0, err
	}
	return msg.MessageID, nil
}

func (c *telegramClient) editMessage(ctx context.Context, msgID int64, text string, keyboard [][]inlineButton) error {
	payload := map[string]any{
		"chat_id":    c.chatID,
		"message_id": msgID,
		"text":       text,
		"parse_mode": "HTML",
	}
	if len(keyboard) > 0 {
		payload["reply_markup"] = map[string]any{"inline_keyboard": keyboard}
	} else {
		payload["reply_markup"] = map[string]any{"inline_keyboard": [][]inlineButton{}}
	}
	return c.call(ctx, "editMessageText", payload, nil)
}

func (c *telegramClient) answerCallback(ctx context.Context, callbackID, text string) error {
	return c.call(ctx, "answerCallbackQuery", map[string]any{
		"callback_query_id": callbackID,
		"text":              text,
	}, nil)
}

func (c *telegramClient) getUpdates(ctx context.Context, offset int64, timeoutSecs int) ([]tgUpdate, error) {
	var updates []tgUpdate
	err := c.call(ctx, "getUpdates", map[string]any{
		"offset":          offset,
		"timeout":         timeoutSecs,
		"allowed_updates": []string{"callback_query"},
	}, &updates)
	return updates, err
}
