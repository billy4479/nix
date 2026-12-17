package main

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"strconv"
	"strings"
	"time"
)

type inlineButton struct {
	Text         string `json:"text"`
	CallbackData string `json:"callback_data"`
}

type tgUpdate struct {
	UpdateID      int64            `json:"update_id"`
	CallbackQuery *tgCallbackQuery `json:"callback_query,omitempty"`
}

type tgCallbackQuery struct {
	ID      string     `json:"id"`
	Data    string     `json:"data"`
	Message *tgMessage `json:"message,omitempty"`
}

type tgMessage struct {
	MessageID int64   `json:"message_id"`
	Chat      *tgChat `json:"chat,omitempty"`
}

type tgChat struct {
	ID int64 `json:"id"`
}

type telegramClient struct {
	token      string
	chatID     int64
	baseURL    string
	httpClient *http.Client
	pollClient *http.Client
}

func newTelegramClient(token, chatIDStr, baseURL string) (*telegramClient, error) {
	chatID, err := strconv.ParseInt(strings.TrimSpace(chatIDStr), 10, 64)
	if err != nil {
		return nil, fmt.Errorf("invalid TELEGRAM_CHAT_ID: %w", err)
	}
	if baseURL == "" {
		baseURL = "https://api.telegram.org"
	}
	return &telegramClient{
		token:      strings.TrimSpace(token),
		chatID:     chatID,
		baseURL:    strings.TrimRight(baseURL, "/"),
		httpClient: &http.Client{Timeout: 15 * time.Second},
		pollClient: &http.Client{Timeout: 45 * time.Second},
	}, nil
}

func (c *telegramClient) endpoint(method string) string {
	return fmt.Sprintf("%s/bot%s/%s", c.baseURL, c.token, method)
}

func (c *telegramClient) sendMessage(ctx context.Context, htmlText string, buttons [][]inlineButton) (int64, error) {
	payload := map[string]any{
		"chat_id":                  c.chatID,
		"text":                     htmlText,
		"parse_mode":               "HTML",
		"disable_web_page_preview": true,
	}
	if len(buttons) > 0 {
		payload["reply_markup"] = map[string]any{
			"inline_keyboard": buttons,
		}
	}
	var resp struct {
		OK          bool   `json:"ok"`
		Description string `json:"description"`
		Result      struct {
			MessageID int64 `json:"message_id"`
		} `json:"result"`
	}
	if err := c.postJSON(ctx, c.httpClient, "sendMessage", payload, &resp); err != nil {
		return 0, err
	}
	if !resp.OK {
		return 0, fmt.Errorf("telegram sendMessage: %s", resp.Description)
	}
	return resp.Result.MessageID, nil
}

func (c *telegramClient) editMessage(ctx context.Context, msgID int64, htmlText string, buttons [][]inlineButton) error {
	payload := map[string]any{
		"chat_id":                  c.chatID,
		"message_id":               msgID,
		"text":                     htmlText,
		"parse_mode":               "HTML",
		"disable_web_page_preview": true,
	}
	if len(buttons) > 0 {
		payload["reply_markup"] = map[string]any{
			"inline_keyboard": buttons,
		}
	} else {
		payload["reply_markup"] = map[string]any{
			"inline_keyboard": [][]inlineButton{},
		}
	}
	var resp struct {
		OK          bool   `json:"ok"`
		Description string `json:"description"`
	}
	if err := c.postJSON(ctx, c.httpClient, "editMessageText", payload, &resp); err != nil {
		return err
	}
	if !resp.OK && !strings.Contains(resp.Description, "message is not modified") {
		return fmt.Errorf("telegram editMessageText: %s", resp.Description)
	}
	return nil
}

func (c *telegramClient) answerCallback(ctx context.Context, callbackID, text string) error {
	payload := map[string]any{
		"callback_query_id": callbackID,
		"text":              text,
	}
	var resp struct {
		OK          bool   `json:"ok"`
		Description string `json:"description"`
	}
	if err := c.postJSON(ctx, c.httpClient, "answerCallbackQuery", payload, &resp); err != nil {
		return err
	}
	if !resp.OK {
		return fmt.Errorf("telegram answerCallbackQuery: %s", resp.Description)
	}
	return nil
}

func (c *telegramClient) getUpdates(ctx context.Context, offset int64, timeoutSecs int) ([]tgUpdate, error) {
	payload := map[string]any{
		"offset":          offset,
		"timeout":         timeoutSecs,
		"allowed_updates": []string{"callback_query"},
	}
	var resp struct {
		OK          bool       `json:"ok"`
		Description string     `json:"description"`
		Result      []tgUpdate `json:"result"`
	}
	if err := c.postJSON(ctx, c.pollClient, "getUpdates", payload, &resp); err != nil {
		return nil, err
	}
	if !resp.OK {
		return nil, fmt.Errorf("telegram getUpdates: %s", resp.Description)
	}
	return resp.Result, nil
}

func (c *telegramClient) postJSON(ctx context.Context, client *http.Client, method string, payload any, out any) error {
	raw, err := json.Marshal(payload)
	if err != nil {
		return err
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, c.endpoint(method), bytes.NewReader(raw))
	if err != nil {
		return err
	}
	req.Header.Set("Content-Type", "application/json")
	resp, err := client.Do(req)
	if err != nil {
		return c.redactError(method, err)
	}
	defer resp.Body.Close()
	body, err := io.ReadAll(io.LimitReader(resp.Body, 1<<20))
	if err != nil {
		return c.redactError(method, err)
	}
	if err := json.Unmarshal(body, out); err != nil {
		return fmt.Errorf("telegram %s HTTP %d: %w", method, resp.StatusCode, err)
	}
	return nil
}

func (c *telegramClient) redactError(method string, err error) error {
	var urlErr *url.Error
	if errors.As(err, &urlErr) && urlErr.Err != nil {
		err = urlErr.Err
	}
	msg := err.Error()
	if c.token != "" {
		msg = strings.ReplaceAll(msg, c.token, "[REDACTED]")
	}
	return fmt.Errorf("telegram %s: %s", method, msg)
}
