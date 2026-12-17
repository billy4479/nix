package main

import (
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"strings"
	"time"
)

func newClientHandler(b *Broker, client string) http.Handler {
	mux := http.NewServeMux()
	mux.HandleFunc("GET /health", func(w http.ResponseWriter, r *http.Request) {
		writeJSON(w, http.StatusOK, map[string]any{
			"ok":              true,
			"client":          client,
			"telegram_active": b.tg != nil,
		})
	})
	mux.HandleFunc("POST /v1/messages", func(w http.ResponseWriter, r *http.Request) {
		var req struct {
			HTML    string     `json:"html"`
			Buttons [][]Button `json:"buttons"`
		}
		if err := decodeJSON(r, &req); err != nil {
			writeJSON(w, http.StatusBadRequest, map[string]string{"error": err.Error()})
			return
		}
		token, msgID, err := b.SendMessage(r.Context(), client, req.HTML, req.Buttons)
		if err != nil {
			writeBrokerError(w, err)
			return
		}
		writeJSON(w, http.StatusOK, map[string]any{
			"token":      token,
			"message_id": msgID,
		})
	})
	mux.HandleFunc("POST /v1/messages/{token}/edit", func(w http.ResponseWriter, r *http.Request) {
		token := r.PathValue("token")
		var req struct {
			HTML    string     `json:"html"`
			Buttons [][]Button `json:"buttons"`
		}
		if err := decodeJSON(r, &req); err != nil {
			writeJSON(w, http.StatusBadRequest, map[string]string{"error": err.Error()})
			return
		}
		if err := b.EditMessage(r.Context(), client, token, req.HTML, req.Buttons); err != nil {
			writeBrokerError(w, err)
			return
		}
		writeJSON(w, http.StatusOK, map[string]bool{"ok": true})
	})
	mux.HandleFunc("GET /v1/messages/{token}/wait", func(w http.ResponseWriter, r *http.Request) {
		token := r.PathValue("token")
		timeout := 2 * time.Minute
		if raw := strings.TrimSpace(r.URL.Query().Get("timeout")); raw != "" {
			d, err := time.ParseDuration(raw)
			if err != nil || d <= 0 || d > time.Hour {
				writeJSON(w, http.StatusBadRequest, map[string]string{"error": "invalid timeout (must be >0 and <=1h)"})
				return
			}
			timeout = d
		}
		action, err := b.WaitAction(r.Context(), client, token, timeout)
		if err != nil {
			writeBrokerError(w, err)
			return
		}
		writeJSON(w, http.StatusOK, map[string]string{"action": action})
	})
	mux.HandleFunc("DELETE /v1/messages/{token}", func(w http.ResponseWriter, r *http.Request) {
		token := r.PathValue("token")
		if err := b.DeleteToken(client, token); err != nil {
			writeBrokerError(w, err)
			return
		}
		writeJSON(w, http.StatusOK, map[string]bool{"ok": true})
	})
	return mux
}

func decodeJSON(r *http.Request, dst any) error {
	body, err := io.ReadAll(io.LimitReader(r.Body, 256*1024))
	if err != nil {
		return err
	}
	if err := json.Unmarshal(body, dst); err != nil {
		return err
	}
	return nil
}

func writeBrokerError(w http.ResponseWriter, err error) {
	switch {
	case errors.Is(err, ErrInvalidInput):
		writeJSON(w, http.StatusBadRequest, map[string]string{"error": err.Error()})
	case errors.Is(err, ErrNotFound):
		writeJSON(w, http.StatusNotFound, map[string]string{"error": err.Error()})
	case errors.Is(err, ErrClosed):
		writeJSON(w, http.StatusGone, map[string]string{"error": err.Error()})
	case errors.Is(err, ErrTimeout):
		writeJSON(w, http.StatusRequestTimeout, map[string]string{"error": err.Error()})
	default:
		writeJSON(w, http.StatusBadGateway, map[string]string{"error": err.Error()})
	}
}

func writeJSON(w http.ResponseWriter, status int, payload any) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(payload)
}
