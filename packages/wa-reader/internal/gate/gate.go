package gate

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"html"
	"io"
	"net"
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
	ErrNoTelegram     = errors.New("telegram approval gate is not configured")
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

type Gate struct {
	mu            sync.Mutex
	editMu        sync.Mutex
	now           func() time.Time
	audit         AuditFunc
	client        *gateClient
	denyCooldown  time.Duration
	requestTTL    time.Duration
	leaseUntil    time.Time
	leaseReason   string
	leaseToken    string
	cooldownUntil time.Time
	pending       bool
	pendingReason string
}

type Config struct {
	GateSocket   string // Unix socket path for telegram-gate
	GateBaseURL  string // optional HTTP base URL override (used in tests)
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
	var client *gateClient
	if strings.TrimSpace(cfg.GateSocket) != "" || strings.TrimSpace(cfg.GateBaseURL) != "" {
		client = newGateClient(strings.TrimSpace(cfg.GateSocket), strings.TrimSpace(cfg.GateBaseURL))
	}
	return &Gate{
		now:          nowFn,
		audit:        audit,
		client:       client,
		denyCooldown: cooldown,
		requestTTL:   reqTTL,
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
		TelegramActive: g.client != nil,
	}
	if now.Before(g.leaseUntil) {
		st.Active = true
		st.ExpiresAt = g.leaseUntil
		st.RemainingSecs = int64(g.leaseUntil.Sub(now).Seconds())
		st.Reason = g.leaseReason
	}
	if g.pending {
		st.Pending = true
		st.PendingReason = g.pendingReason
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
	token := g.leaseToken
	reason := g.leaseReason
	g.leaseUntil = time.Time{}
	g.leaseReason = ""
	g.leaseToken = ""
	g.mu.Unlock()

	if wasActive {
		g.audit("access_revoke", "Lease revoked ("+source+")", reason, 200)
		if g.client != nil && token != "" {
			g.editMu.Lock()
			ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
			text := fmt.Sprintf("<b>WhatsApp read-only access revoked</b> (%s)\nReason: %s", html.EscapeString(source), html.EscapeString(reason))
			if err := g.client.editMessage(ctx, token, text, nil); err != nil {
				_ = g.client.deleteToken(ctx, token)
			}
			cancel()
			g.editMu.Unlock()
		}
	}
	return wasActive
}

func (g *Gate) RequestAccess(ctx context.Context, reason string) (Status, error) {
	reason = strings.TrimSpace(reason)
	if reason == "" {
		reason = "Read WhatsApp messages"
	}
	if runes := []rune(reason); len(runes) > 200 {
		reason = string(runes[:200])
	}

	g.mu.Lock()
	now := g.now()
	if now.Before(g.leaseUntil) {
		st := Status{
			Active:         true,
			ExpiresAt:      g.leaseUntil,
			RemainingSecs:  int64(g.leaseUntil.Sub(now).Seconds()),
			Reason:         g.leaseReason,
			TelegramActive: g.client != nil,
		}
		g.mu.Unlock()
		return st, nil
	}
	if g.client == nil {
		g.mu.Unlock()
		return Status{}, ErrNoTelegram
	}
	if now.Before(g.cooldownUntil) {
		g.mu.Unlock()
		g.audit("access_request", "Blocked by denial cooldown", reason, 429)
		return g.Status(), ErrCooldown
	}
	if g.pending {
		g.mu.Unlock()
		return g.Status(), ErrAlreadyPending
	}
	g.pending = true
	g.pendingReason = reason
	g.mu.Unlock()

	clearPending := func() {
		g.mu.Lock()
		g.pending = false
		g.pendingReason = ""
		g.mu.Unlock()
	}

	g.audit("access_request", "Requested Telegram approval", reason, 202)

	text := fmt.Sprintf(
		"<b>WhatsApp read-only access requested</b>\nReason: %s\n\nTap below to allow temporary read-only access:",
		html.EscapeString(reason),
	)
	buttons := [][]gateButton{
		{
			{Text: "Approve 5m", Action: "approve5"},
			{Text: "Approve 15m", Action: "approve15"},
		},
		{
			{Text: "Deny", Action: "deny"},
		},
	}

	sendCtx, sendCancel := context.WithTimeout(ctx, 10*time.Second)
	token, err := g.client.sendMessage(sendCtx, text, buttons)
	sendCancel()
	if err != nil {
		clearPending()
		g.audit("access_decision", "Telegram send failed", err.Error(), 502)
		return g.Status(), fmt.Errorf("failed to send telegram approval: %w", err)
	}

	action, err := g.client.waitAction(ctx, token, g.requestTTL)
	if err != nil {
		clearPending()
		why := "timed out"
		retErr := ErrTimedOut
		if !errors.Is(err, errGateTimeout) {
			if ctx.Err() != nil {
				why = "client cancelled"
				retErr = ctx.Err()
			} else {
				why = "failed"
				retErr = err
			}
		}
		g.audit("access_decision", "Approval request "+why, reason, 408)
		editCtx, editCancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer editCancel()
		if err := g.client.editMessage(editCtx, token, fmt.Sprintf("<b>WhatsApp access request %s</b>\nReason: %s", html.EscapeString(why), html.EscapeString(reason)), nil); err != nil {
			_ = g.client.deleteToken(editCtx, token)
		}
		return g.Status(), retErr
	}

	switch action {
	case "approve5", "approve15":
		dur := 5 * time.Minute
		if action == "approve15" {
			dur = 15 * time.Minute
		}
		expiresAt := g.now().Add(dur)
		approvedText := fmt.Sprintf(
			"<b>WhatsApp read-only access approved</b> (%s)\nReason: %s\nExpires at: %s",
			dur,
			html.EscapeString(reason),
			expiresAt.Format("15:04:05 MST"),
		)

		// Keep g.pending set and do not publish the lease until the Telegram
		// Revoke button is installed, so no API read can slip in without a
		// working revoke control.
		g.editMu.Lock()
		var editErr error
		for attempt := range 2 {
			if attempt > 0 {
				time.Sleep(200 * time.Millisecond)
			}
			editCtx, editCancel := context.WithTimeout(context.Background(), 5*time.Second)
			editErr = g.client.editMessage(editCtx, token, approvedText, [][]gateButton{{{Text: "Revoke now", Action: "revoke"}}})
			editCancel()
			if editErr == nil {
				break
			}
		}
		g.editMu.Unlock()

		if editErr != nil {
			clearPending()
			delCtx, delCancel := context.WithTimeout(context.Background(), 5*time.Second)
			_ = g.client.deleteToken(delCtx, token)
			delCancel()
			g.audit("access_decision", "Failed to install revoke button", editErr.Error(), 502)
			return g.Status(), fmt.Errorf("failed to activate lease revoke button: %w", editErr)
		}

		g.mu.Lock()
		g.leaseUntil = expiresAt
		g.leaseReason = reason
		g.leaseToken = token
		g.pending = false
		g.pendingReason = ""
		g.mu.Unlock()

		g.audit("access_decision", fmt.Sprintf("Approved for %s", dur), reason, 200)
		go g.watchRevoke(token, dur)
		return g.Status(), nil

	default:
		g.mu.Lock()
		g.pending = false
		g.pendingReason = ""
		g.cooldownUntil = g.now().Add(g.denyCooldown)
		g.mu.Unlock()
		g.audit("access_decision", "Denied via Telegram", reason, 403)
		editCtx, editCancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer editCancel()
		if err := g.client.editMessage(editCtx, token, fmt.Sprintf("<b>WhatsApp access request denied</b>\nReason: %s", html.EscapeString(reason)), nil); err != nil {
			_ = g.client.deleteToken(editCtx, token)
		}
		return g.Status(), ErrDenied
	}
}

func (g *Gate) watchRevoke(token string, dur time.Duration) {
	action, err := g.client.waitAction(context.Background(), token, dur)
	if err == nil && action == "revoke" {
		g.mu.Lock()
		matches := g.leaseToken == token && g.now().Before(g.leaseUntil)
		g.mu.Unlock()
		if matches {
			g.Revoke("telegram")
		}
		return
	}
	if err != nil && !errors.Is(err, errGateTimeout) {
		g.mu.Lock()
		matches := g.leaseToken == token && g.now().Before(g.leaseUntil)
		g.mu.Unlock()
		if matches {
			g.Revoke("gate-disconnected")
		}
		return
	}
	// Clean up buttons when lease expires naturally if still the active token.
	g.mu.Lock()
	stillThis := g.leaseToken == token
	reason := g.leaseReason
	if stillThis {
		g.leaseUntil = time.Time{}
		g.leaseToken = ""
		g.leaseReason = ""
	}
	g.mu.Unlock()
	if stillThis {
		g.editMu.Lock()
		ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		if err := g.client.editMessage(ctx, token, fmt.Sprintf("<b>WhatsApp read-only access expired</b>\nReason: %s", html.EscapeString(reason)), nil); err != nil {
			_ = g.client.deleteToken(ctx, token)
		}
		cancel()
		g.editMu.Unlock()
	}
}

// --- telegram-gate HTTP-over-Unix-socket client ---

var (
	errGateTimeout = errors.New("telegram-gate wait timed out")
	errGateClosed  = errors.New("telegram-gate token closed")
)

type gateButton struct {
	Text   string `json:"text"`
	Action string `json:"action"`
}

type gateClient struct {
	baseURL string
	http    *http.Client
}

func newGateClient(socketPath, baseURL string) *gateClient {
	transport := &http.Transport{}
	if baseURL == "" {
		baseURL = "http://telegram-gate"
		transport.DialContext = func(ctx context.Context, _, _ string) (net.Conn, error) {
			var d net.Dialer
			return d.DialContext(ctx, "unix", socketPath)
		}
	}
	return &gateClient{
		baseURL: strings.TrimRight(baseURL, "/"),
		http:    &http.Client{Transport: transport},
	}
}

func (c *gateClient) sendMessage(ctx context.Context, htmlText string, buttons [][]gateButton) (string, error) {
	raw, err := json.Marshal(map[string]any{
		"html":    htmlText,
		"buttons": buttons,
	})
	if err != nil {
		return "", err
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, c.baseURL+"/v1/messages", bytes.NewReader(raw))
	if err != nil {
		return "", err
	}
	req.Header.Set("Content-Type", "application/json")
	resp, err := c.http.Do(req)
	if err != nil {
		return "", err
	}
	defer resp.Body.Close()
	body, err := io.ReadAll(io.LimitReader(resp.Body, 256*1024))
	if err != nil {
		return "", err
	}
	if resp.StatusCode != http.StatusOK {
		return "", fmt.Errorf("telegram-gate send HTTP %d: %s", resp.StatusCode, strings.TrimSpace(string(body)))
	}
	var out struct {
		Token string `json:"token"`
	}
	if err := json.Unmarshal(body, &out); err != nil {
		return "", err
	}
	return out.Token, nil
}

func (c *gateClient) editMessage(ctx context.Context, token, htmlText string, buttons [][]gateButton) error {
	raw, err := json.Marshal(map[string]any{
		"html":    htmlText,
		"buttons": buttons,
	})
	if err != nil {
		return err
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, c.baseURL+"/v1/messages/"+token+"/edit", bytes.NewReader(raw))
	if err != nil {
		return err
	}
	req.Header.Set("Content-Type", "application/json")
	resp, err := c.http.Do(req)
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		body, _ := io.ReadAll(io.LimitReader(resp.Body, 64*1024))
		return fmt.Errorf("telegram-gate edit HTTP %d: %s", resp.StatusCode, strings.TrimSpace(string(body)))
	}
	return nil
}

func (c *gateClient) deleteToken(ctx context.Context, token string) error {
	req, err := http.NewRequestWithContext(ctx, http.MethodDelete, c.baseURL+"/v1/messages/"+token, nil)
	if err != nil {
		return err
	}
	resp, err := c.http.Do(req)
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	_, _ = io.Copy(io.Discard, io.LimitReader(resp.Body, 4096))
	return nil
}

func (c *gateClient) waitAction(ctx context.Context, token string, timeout time.Duration) (string, error) {
	url := fmt.Sprintf("%s/v1/messages/%s/wait?timeout=%s", c.baseURL, token, timeout.String())
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, url, nil)
	if err != nil {
		return "", err
	}
	resp, err := c.http.Do(req)
	if err != nil {
		return "", err
	}
	defer resp.Body.Close()
	body, err := io.ReadAll(io.LimitReader(resp.Body, 64*1024))
	if err != nil {
		return "", err
	}
	switch resp.StatusCode {
	case http.StatusOK:
		var out struct {
			Action string `json:"action"`
		}
		if err := json.Unmarshal(body, &out); err != nil {
			return "", err
		}
		return out.Action, nil
	case http.StatusRequestTimeout:
		return "", errGateTimeout
	case http.StatusGone, http.StatusNotFound:
		return "", errGateClosed
	default:
		return "", fmt.Errorf("telegram-gate wait HTTP %d: %s", resp.StatusCode, strings.TrimSpace(string(body)))
	}
}
