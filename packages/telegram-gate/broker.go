package main

import (
	"context"
	"crypto/rand"
	"encoding/hex"
	"errors"
	"fmt"
	"log"
	"strings"
	"sync"
	"time"
)

var (
	ErrNotFound     = errors.New("message token not found")
	ErrClosed       = errors.New("message closed")
	ErrTimeout      = errors.New("wait timed out")
	ErrInvalidInput = errors.New("invalid request")
)

const (
	maxTokenAge        = 24 * time.Hour
	maxActionLen       = 24
	tokenBytes         = 12 // 24 hex chars; callback_data = "<24>:<action>" <= 49 bytes (< 64 byte Telegram limit)
	maxTokensPerClient = 256
)

type Button struct {
	Text   string `json:"text"`
	Action string `json:"action"`
}

type trackedMessage struct {
	token   string
	client  string
	msgID   int64
	actions map[string]string // action -> button text
	created time.Time
	events  chan string
	closed  chan struct{}
	once    sync.Once
}

func (m *trackedMessage) close() {
	m.once.Do(func() {
		close(m.closed)
	})
}

type Broker struct {
	mu       sync.Mutex
	tg       *telegramClient
	messages map[string]*trackedMessage
	now      func() time.Time
}

func NewBroker(tg *telegramClient) *Broker {
	return &Broker{
		tg:       tg,
		messages: make(map[string]*trackedMessage),
		now:      time.Now,
	}
}

func (b *Broker) RunPoller(ctx context.Context) {
	if b.tg == nil {
		return
	}
	var offset int64
	for {
		if ctx.Err() != nil {
			return
		}
		b.pruneExpired()
		updates, err := b.tg.getUpdates(ctx, offset, 25)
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
				b.handleCallback(ctx, u.CallbackQuery)
			}
		}
	}
}

func (b *Broker) SendMessage(ctx context.Context, client, htmlText string, buttons [][]Button) (string, int64, error) {
	if strings.TrimSpace(htmlText) == "" {
		return "", 0, fmt.Errorf("%w: html is required", ErrInvalidInput)
	}
	token, err := randomToken()
	if err != nil {
		return "", 0, err
	}
	keyboard, actions, err := buildKeyboard(token, buttons)
	if err != nil {
		return "", 0, err
	}

	msgID, err := b.tg.sendMessage(ctx, htmlText, keyboard)
	if err != nil {
		return "", 0, err
	}

	if len(actions) > 0 {
		b.mu.Lock()
		b.pruneExpiredLocked(client)
		b.messages[token] = &trackedMessage{
			token:   token,
			client:  client,
			msgID:   msgID,
			actions: actions,
			created: b.now(),
			events:  make(chan string, 1),
			closed:  make(chan struct{}),
		}
		b.mu.Unlock()
	}

	return token, msgID, nil
}

func (b *Broker) EditMessage(ctx context.Context, client, token, htmlText string, buttons [][]Button) error {
	if strings.TrimSpace(htmlText) == "" {
		return fmt.Errorf("%w: html is required", ErrInvalidInput)
	}
	keyboard, actions, err := buildKeyboard(token, buttons)
	if err != nil {
		return err
	}

	b.mu.Lock()
	tm, ok := b.messages[token]
	if !ok || tm.client != client {
		b.mu.Unlock()
		return ErrNotFound
	}
	msgID := tm.msgID
	b.mu.Unlock()

	if err := b.tg.editMessage(ctx, msgID, htmlText, keyboard); err != nil {
		return err
	}

	b.mu.Lock()
	if cur, ok := b.messages[token]; ok && cur == tm {
		if len(actions) == 0 {
			delete(b.messages, token)
			cur.close()
		} else {
			cur.actions = actions
		}
	}
	b.mu.Unlock()
	return nil
}

func (b *Broker) DeleteToken(client, token string) error {
	b.mu.Lock()
	defer b.mu.Unlock()
	tm, ok := b.messages[token]
	if !ok || tm.client != client {
		return ErrNotFound
	}
	delete(b.messages, token)
	tm.close()
	return nil
}

func (b *Broker) WaitAction(ctx context.Context, client, token string, timeout time.Duration) (string, error) {
	b.mu.Lock()
	tm, ok := b.messages[token]
	if !ok || tm.client != client {
		b.mu.Unlock()
		return "", ErrNotFound
	}
	events := tm.events
	closed := tm.closed
	b.mu.Unlock()

	var timerCh <-chan time.Time
	if timeout > 0 {
		t := time.NewTimer(timeout)
		defer t.Stop()
		timerCh = t.C
	}

	select {
	case action := <-events:
		return action, nil
	case <-closed:
		// Deliver any buffered action before reporting closed.
		select {
		case action := <-events:
			return action, nil
		default:
			return "", ErrClosed
		}
	case <-timerCh:
		return "", ErrTimeout
	case <-ctx.Done():
		return "", ctx.Err()
	}
}

func (b *Broker) handleCallback(ctx context.Context, cb *tgCallbackQuery) {
	if cb.Message == nil || cb.Message.Chat == nil || cb.Message.Chat.ID != b.tg.chatID {
		_ = b.tg.answerCallback(ctx, cb.ID, "Unauthorized")
		return
	}
	token, action, ok := strings.Cut(cb.Data, ":")
	if !ok || token == "" || action == "" {
		_ = b.tg.answerCallback(ctx, cb.ID, "Expired or unknown request")
		return
	}

	b.mu.Lock()
	tm, exists := b.messages[token]
	if !exists || tm.msgID != cb.Message.MessageID {
		b.mu.Unlock()
		_ = b.tg.answerCallback(ctx, cb.ID, "Expired or unknown request")
		return
	}
	label, allowed := tm.actions[action]
	if !allowed {
		b.mu.Unlock()
		_ = b.tg.answerCallback(ctx, cb.ID, "Action no longer active")
		return
	}
	// Consume current action set so double-taps cannot deliver duplicate actions
	// before the client edits the message with new buttons.
	tm.actions = nil
	events := tm.events
	b.mu.Unlock()

	select {
	case events <- action:
	default:
	}

	_ = b.tg.answerCallback(ctx, cb.ID, label)
}

func (b *Broker) pruneExpired() {
	b.mu.Lock()
	defer b.mu.Unlock()
	b.pruneExpiredLocked("")
}

func (b *Broker) pruneExpiredLocked(forClient string) {
	cutoff := b.now().Add(-maxTokenAge)
	for token, tm := range b.messages {
		if tm.created.Before(cutoff) {
			delete(b.messages, token)
			tm.close()
		}
	}
	if forClient == "" {
		return
	}
	clientCount := 0
	var oldestToken string
	var oldestTime time.Time
	for token, tm := range b.messages {
		if tm.client != forClient {
			continue
		}
		clientCount++
		if oldestToken == "" || tm.created.Before(oldestTime) {
			oldestToken = token
			oldestTime = tm.created
		}
	}
	if clientCount >= maxTokensPerClient && oldestToken != "" {
		b.messages[oldestToken].close()
		delete(b.messages, oldestToken)
	}
}

func buildKeyboard(token string, rows [][]Button) ([][]inlineButton, map[string]string, error) {
	if len(rows) == 0 {
		return nil, nil, nil
	}
	keyboard := make([][]inlineButton, 0, len(rows))
	actions := make(map[string]string)
	for _, row := range rows {
		if len(row) == 0 {
			continue
		}
		outRow := make([]inlineButton, 0, len(row))
		for _, btn := range row {
			if btn.Text == "" || btn.Action == "" {
				return nil, nil, fmt.Errorf("%w: button text and action are required", ErrInvalidInput)
			}
			if len(btn.Action) > maxActionLen || strings.Contains(btn.Action, ":") {
				return nil, nil, fmt.Errorf("%w: invalid button action %q", ErrInvalidInput, btn.Action)
			}
			if _, dup := actions[btn.Action]; dup {
				return nil, nil, fmt.Errorf("%w: duplicate button action %q", ErrInvalidInput, btn.Action)
			}
			actions[btn.Action] = btn.Text
			outRow = append(outRow, inlineButton{
				Text:         btn.Text,
				CallbackData: token + ":" + btn.Action,
			})
		}
		keyboard = append(keyboard, outRow)
	}
	return keyboard, actions, nil
}

func randomToken() (string, error) {
	buf := make([]byte, tokenBytes)
	if _, err := rand.Read(buf); err != nil {
		return "", err
	}
	return hex.EncodeToString(buf), nil
}
