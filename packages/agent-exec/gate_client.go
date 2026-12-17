package main

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"strings"
	"time"
)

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
