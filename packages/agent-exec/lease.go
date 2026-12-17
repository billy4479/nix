package main

import (
	"context"
	"errors"
	"fmt"
	"html"
	"strings"
	"sync"
	"time"
)

var (
	errAlreadyPending = errors.New("an approval request is already pending for this container")
	errCooldown       = errors.New("approval recently denied for this container; please wait before retrying")
	errDenied         = errors.New("container exec request denied")
	errTimedOut       = errors.New("approval request timed out")
	errRevoked        = errors.New("container exec lease revoked")
)

const (
	maxTelegramHTMLBytes = 3800
	maxCommandDisplayLen = 180
	maxReasonLen         = 200
)

type containerLease struct {
	pending        bool
	cooldownUntil  time.Time
	leaseUntil     time.Time
	leaseDur       time.Duration
	leaseToken     string
	leaseReason    string
	commands       []string
	nextProcID     int
	activeProcs    map[int]func()
	refreshRunning bool
	refreshDirty   bool
	editMu         sync.Mutex
}

type LeaseManager struct {
	mu           sync.Mutex
	gate         *gateClient
	now          func() time.Time
	requestTTL   time.Duration
	denyCooldown time.Duration
	leases       map[string]*containerLease
}

type LeaseConfig struct {
	Gate         *gateClient
	Now          func() time.Time
	RequestTTL   time.Duration
	DenyCooldown time.Duration
}

func NewLeaseManager(cfg LeaseConfig) *LeaseManager {
	nowFn := cfg.Now
	if nowFn == nil {
		nowFn = time.Now
	}
	ttl := cfg.RequestTTL
	if ttl <= 0 {
		ttl = 2 * time.Minute
	}
	cooldown := cfg.DenyCooldown
	if cooldown <= 0 {
		cooldown = 60 * time.Second
	}
	return &LeaseManager{
		gate:         cfg.Gate,
		now:          nowFn,
		requestTTL:   ttl,
		denyCooldown: cooldown,
		leases:       make(map[string]*containerLease),
	}
}

func (m *LeaseManager) stateLocked(container string) *containerLease {
	st, ok := m.leases[container]
	if !ok {
		st = &containerLease{
			activeProcs: make(map[int]func()),
		}
		m.leases[container] = st
	}
	return st
}

type approvalGrant struct {
	leased bool
	token  string
}

func (m *LeaseManager) EnsureApproved(
	ctx context.Context,
	container string,
	cmdDisplay string,
	reason string,
	onWaiting func(),
) (approvalGrant, error) {
	reason = sanitizeReason(reason)
	cmdDisplay = truncate(cmdDisplay, maxCommandDisplayLen)

	m.mu.Lock()
	st := m.stateLocked(container)
	now := m.now()
	if now.Before(st.leaseUntil) && st.leaseToken != "" {
		st.commands = append(st.commands, cmdDisplay)
		token := st.leaseToken
		m.mu.Unlock()

		// Coalesce Telegram message edits asynchronously so commands do not block
		// on Telegram RTT or trigger rate limits during bursts.
		m.scheduleLeaseRefresh(container, st, token)
		return approvalGrant{leased: true, token: token}, nil
	}
	if now.Before(st.cooldownUntil) {
		m.mu.Unlock()
		return approvalGrant{}, errCooldown
	}
	if st.pending {
		m.mu.Unlock()
		return approvalGrant{}, errAlreadyPending
	}
	st.pending = true
	m.mu.Unlock()

	clearPending := func() {
		m.mu.Lock()
		st.pending = false
		m.mu.Unlock()
	}

	promptText := formatPromptMessage(container, cmdDisplay, reason)
	buttons := [][]gateButton{
		{
			{Text: "Approve once", Action: "once"},
			{Text: "Approve 5m", Action: "5m"},
		},
		{
			{Text: "Approve 15m", Action: "15m"},
			{Text: "Deny", Action: "deny"},
		},
	}

	sendCtx, sendCancel := context.WithTimeout(ctx, 10*time.Second)
	token, err := m.gate.sendMessage(sendCtx, promptText, buttons)
	sendCancel()
	if err != nil {
		clearPending()
		return approvalGrant{}, fmt.Errorf("failed to send telegram approval: %w", err)
	}

	if onWaiting != nil {
		onWaiting()
	}

	action, err := m.gate.waitAction(ctx, token, m.requestTTL)
	clearPending()
	if err != nil {
		why := "timed out"
		retErr := errTimedOut
		if !errors.Is(err, errGateTimeout) {
			if ctx.Err() != nil {
				why = "cancelled"
				retErr = ctx.Err()
			} else {
				why = "failed"
				retErr = err
			}
		}
		editCtx, editCancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer editCancel()
		if err := m.gate.editMessage(editCtx, token, formatOutcomeMessage(why, container, cmdDisplay, reason), nil); err != nil {
			_ = m.gate.deleteToken(editCtx, token)
		}
		return approvalGrant{}, retErr
	}

	switch action {
	case "once":
		editCtx, editCancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer editCancel()
		if err := m.gate.editMessage(editCtx, token, formatOutcomeMessage("approved (once)", container, cmdDisplay, reason), nil); err != nil {
			_ = m.gate.deleteToken(editCtx, token)
		}
		return approvalGrant{leased: false}, nil

	case "5m", "15m":
		dur := 5 * time.Minute
		if action == "15m" {
			dur = 15 * time.Minute
		}
		m.mu.Lock()
		expiresAt := m.now().Add(dur)
		st.leaseUntil = expiresAt
		st.leaseDur = dur
		st.leaseToken = token
		st.leaseReason = reason
		st.commands = []string{cmdDisplay}
		m.mu.Unlock()

		if err := m.installRevokeButton(container, st, token); err != nil {
			m.mu.Lock()
			if st.leaseToken == token {
				st.leaseUntil = time.Time{}
				st.leaseToken = ""
				st.leaseReason = ""
				st.commands = nil
			}
			m.mu.Unlock()
			delCtx, delCancel := context.WithTimeout(context.Background(), 5*time.Second)
			_ = m.gate.deleteToken(delCtx, token)
			delCancel()
			return approvalGrant{}, fmt.Errorf("failed to activate lease revoke button: %w", err)
		}
		go m.watchRevoke(container, st, token, dur)
		return approvalGrant{leased: true, token: token}, nil

	default:
		m.mu.Lock()
		st.cooldownUntil = m.now().Add(m.denyCooldown)
		m.mu.Unlock()
		editCtx, editCancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer editCancel()
		if err := m.gate.editMessage(editCtx, token, formatOutcomeMessage("denied", container, cmdDisplay, reason), nil); err != nil {
			_ = m.gate.deleteToken(editCtx, token)
		}
		return approvalGrant{}, errDenied
	}
}

func (m *LeaseManager) RegisterProc(container string, grant approvalGrant, killFn func()) (int, error) {
	if !grant.leased {
		return 0, nil
	}
	m.mu.Lock()
	defer m.mu.Unlock()
	st := m.stateLocked(container)
	if st.leaseToken != grant.token || !m.now().Before(st.leaseUntil) {
		return 0, errRevoked
	}
	st.nextProcID++
	id := st.nextProcID
	st.activeProcs[id] = killFn
	return id, nil
}

func (m *LeaseManager) UnregisterProc(container string, id int) {
	if id == 0 {
		return
	}
	m.mu.Lock()
	defer m.mu.Unlock()
	if st, ok := m.leases[container]; ok {
		delete(st.activeProcs, id)
	}
}

func (m *LeaseManager) Revoke(container, expectedToken, source string) bool {
	m.mu.Lock()
	st, ok := m.leases[container]
	if !ok {
		m.mu.Unlock()
		return false
	}
	if expectedToken != "" && st.leaseToken != expectedToken {
		m.mu.Unlock()
		return false
	}
	token := st.leaseToken
	wasActive := token != "" && m.now().Before(st.leaseUntil)
	dur := st.leaseDur
	expiresAt := st.leaseUntil
	reason := st.leaseReason
	cmds := append([]string(nil), st.commands...)
	kills := make([]func(), 0, len(st.activeProcs))
	for _, fn := range st.activeProcs {
		kills = append(kills, fn)
	}
	st.leaseUntil = time.Time{}
	st.leaseToken = ""
	st.leaseReason = ""
	st.commands = nil
	st.activeProcs = make(map[int]func())
	m.mu.Unlock()

	for _, kill := range kills {
		kill()
	}

	if wasActive && token != "" {
		st.editMu.Lock()
		ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		if err := m.gate.editMessage(ctx, token, formatLeaseMessage("revoked ("+source+")", container, dur, expiresAt, reason, cmds), nil); err != nil {
			_ = m.gate.deleteToken(ctx, token)
		}
		cancel()
		st.editMu.Unlock()
	}
	return wasActive
}

func (m *LeaseManager) watchRevoke(container string, st *containerLease, token string, dur time.Duration) {
	action, err := m.gate.waitAction(context.Background(), token, dur)
	if err == nil && action == "revoke" {
		m.Revoke(container, token, "telegram")
		return
	}
	if err != nil && !errors.Is(err, errGateTimeout) {
		m.Revoke(container, token, "gate-disconnected")
		return
	}
	m.mu.Lock()
	stillThis := st.leaseToken == token && !m.now().Before(st.leaseUntil)
	reason := st.leaseReason
	expiresAt := st.leaseUntil
	cmds := append([]string(nil), st.commands...)
	if stillThis {
		st.leaseToken = ""
		st.leaseReason = ""
		st.commands = nil
	}
	m.mu.Unlock()
	if stillThis {
		st.editMu.Lock()
		ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		if err := m.gate.editMessage(ctx, token, formatLeaseMessage("expired", container, dur, expiresAt, reason, cmds), nil); err != nil {
			_ = m.gate.deleteToken(ctx, token)
		}
		cancel()
		st.editMu.Unlock()
	}
}

func (m *LeaseManager) installRevokeButton(container string, st *containerLease, token string) error {
	err := m.refreshLeaseMessage(container, st, token)
	if err == nil {
		return nil
	}
	time.Sleep(200 * time.Millisecond)
	return m.refreshLeaseMessage(container, st, token)
}

func (m *LeaseManager) scheduleLeaseRefresh(container string, st *containerLease, token string) {
	m.mu.Lock()
	if st.refreshRunning {
		st.refreshDirty = true
		m.mu.Unlock()
		return
	}
	st.refreshRunning = true
	st.refreshDirty = false
	m.mu.Unlock()

	go func() {
		for {
			_ = m.refreshLeaseMessage(container, st, token)
			m.mu.Lock()
			if !st.refreshDirty || st.leaseToken != token {
				st.refreshRunning = false
				st.refreshDirty = false
				m.mu.Unlock()
				return
			}
			st.refreshDirty = false
			m.mu.Unlock()
		}
	}()
}

func (m *LeaseManager) refreshLeaseMessage(container string, st *containerLease, token string) error {
	st.editMu.Lock()
	defer st.editMu.Unlock()
	m.mu.Lock()
	if st.leaseToken != token {
		m.mu.Unlock()
		return nil
	}
	msg := formatLeaseMessage("active", container, st.leaseDur, st.leaseUntil, st.leaseReason, st.commands)
	m.mu.Unlock()
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	return m.gate.editMessage(ctx, token, msg, [][]gateButton{{{Text: "Revoke", Action: "revoke"}}})
}

func formatPromptMessage(container, cmdDisplay, reason string) string {
	var b strings.Builder
	fmt.Fprintf(&b, "<b>Container exec requested</b>\nContainer: <code>%s</code>\nCommand: <code>%s</code>",
		html.EscapeString(container),
		html.EscapeString(cmdDisplay),
	)
	if reason != "" {
		fmt.Fprintf(&b, "\nReason: %s", html.EscapeString(reason))
	}
	return b.String()
}

func formatOutcomeMessage(outcome, container, cmdDisplay, reason string) string {
	var b strings.Builder
	fmt.Fprintf(&b, "<b>Container exec %s</b>\nContainer: <code>%s</code>\nCommand: <code>%s</code>",
		html.EscapeString(outcome),
		html.EscapeString(container),
		html.EscapeString(cmdDisplay),
	)
	if reason != "" {
		fmt.Fprintf(&b, "\nReason: %s", html.EscapeString(reason))
	}
	return b.String()
}

func formatLeaseMessage(state, container string, dur time.Duration, expiresAt time.Time, reason string, commands []string) string {
	var header strings.Builder
	fmt.Fprintf(&header, "<b>Container exec lease %s</b> (%s)\nContainer: <code>%s</code>\nExpires at: %s",
		html.EscapeString(state),
		dur,
		html.EscapeString(container),
		expiresAt.Format("15:04:05 MST"),
	)
	if reason != "" {
		fmt.Fprintf(&header, "\nReason: %s", html.EscapeString(reason))
	}
	if len(commands) == 0 {
		return header.String()
	}
	header.WriteString("\n\n<b>Commands:</b>")

	// Render as many recent commands as fit inside Telegram's 4096-byte limit.
	lines := make([]string, len(commands))
	for i, cmd := range commands {
		lines[i] = fmt.Sprintf("\n• <code>%s</code>", html.EscapeString(cmd))
	}

	budget := maxTelegramHTMLBytes - header.Len()
	if budget <= 0 {
		return header.String()
	}
	start := len(lines)
	used := 0
	for start > 0 {
		nextLen := len(lines[start-1])
		if used+nextLen > budget {
			break
		}
		used += nextLen
		start--
	}
	var out strings.Builder
	out.WriteString(header.String())
	if start > 0 {
		fmt.Fprintf(&out, "\n<i>... %d earlier command(s) omitted</i>", start)
	}
	for _, line := range lines[start:] {
		out.WriteString(line)
	}
	return out.String()
}

func sanitizeReason(s string) string {
	s = strings.TrimSpace(s)
	s = strings.Join(strings.Fields(s), " ")
	return truncate(s, maxReasonLen)
}

func truncate(s string, max int) string {
	runes := []rune(s)
	if len(runes) <= max {
		return s
	}
	if max <= 3 {
		return string(runes[:max])
	}
	return string(runes[:max-3]) + "..."
}
