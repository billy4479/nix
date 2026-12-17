package server

import (
	"context"
	"database/sql"
	_ "embed"
	"encoding/json"
	"errors"
	"fmt"
	"net"
	"net/http"
	"strconv"
	"strings"
	"time"

	qrcode "github.com/skip2/go-qrcode"

	"wa-reader/internal/gate"
	"wa-reader/internal/store"
	"wa-reader/internal/wa"
)

//go:embed admin.html
var adminHTML []byte

type WhatsAppBackend interface {
	Status() wa.Status
	CurrentQR() string
	DownloadMedia(ctx context.Context, meta *store.MediaMeta) ([]byte, error)
	Logout(ctx context.Context) error
}

type Server struct {
	st            *store.Store
	gate          *gate.Gate
	wa            WhatsAppBackend
	adminProxyIPs map[string]bool
	mux           *http.ServeMux
}

func New(st *store.Store, g *gate.Gate, waClient WhatsAppBackend, adminProxyIPs []string) *Server {
	allowed := map[string]bool{
		"127.0.0.1": true,
		"::1":       true,
	}
	for _, ip := range adminProxyIPs {
		ip = strings.TrimSpace(ip)
		if ip != "" {
			allowed[ip] = true
		}
	}
	s := &Server{
		st:            st,
		gate:          g,
		wa:            waClient,
		adminProxyIPs: allowed,
		mux:           http.NewServeMux(),
	}
	s.routes()
	return s
}

func (s *Server) Handler() http.Handler {
	return s.mux
}

func (s *Server) routes() {
	// Health endpoint (used by nginx/probe; returns no sensitive data).
	s.mux.HandleFunc("GET /health", func(w http.ResponseWriter, r *http.Request) {
		writeJSON(w, http.StatusOK, map[string]any{"ok": true})
	})

	// Admin-only routes: strictly restricted to requests coming from nginx (admin proxy) or loopback.
	s.mux.Handle("GET /{$}", s.requireAdminProxy(http.HandlerFunc(s.handleAdminPage)))
	s.mux.Handle("GET /admin/status", s.requireAdminProxy(http.HandlerFunc(s.handleAdminStatus)))
	s.mux.Handle("GET /admin/qr.png", s.requireAdminProxy(http.HandlerFunc(s.handleAdminQR)))
	s.mux.Handle("POST /admin/revoke", s.requireAdminProxy(http.HandlerFunc(s.handleAdminRevoke)))
	s.mux.Handle("POST /admin/logout", s.requireAdminProxy(http.HandlerFunc(s.handleAdminLogout)))

	// Agent access control routes (no lease required, cannot self-approve).
	s.mux.HandleFunc("GET /api/access/status", s.handleAccessStatus)
	s.mux.HandleFunc("POST /api/access/request", s.handleAccessRequest)

	// Agent read-only data routes (require active Telegram-approved lease + audit logged).
	s.mux.Handle("GET /api/unread", s.requireLease(http.HandlerFunc(s.handleUnread)))
	s.mux.Handle("GET /api/chats", s.requireLease(http.HandlerFunc(s.handleChats)))
	s.mux.Handle("GET /api/chats/{jid}/messages", s.requireLease(http.HandlerFunc(s.handleChatMessages)))
	s.mux.Handle("GET /api/search", s.requireLease(http.HandlerFunc(s.handleSearch)))
	s.mux.Handle("GET /api/media/{id}", s.requireLease(http.HandlerFunc(s.handleMedia)))
}

func (s *Server) requireAdminProxy(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		host, _, err := net.SplitHostPort(r.RemoteAddr)
		if err != nil {
			host = r.RemoteAddr
		}
		if !s.adminProxyIPs[host] {
			s.st.AddAudit("admin_blocked", "Blocked non-admin access to "+r.URL.Path, host, http.StatusForbidden)
			writeJSON(w, http.StatusForbidden, map[string]string{"error": "admin endpoint is only accessible via admin proxy"})
			return
		}
		next.ServeHTTP(w, r)
	})
}

func (s *Server) requireLease(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		detail := r.URL.Path
		if r.URL.RawQuery != "" {
			detail += "?" + r.URL.RawQuery
		}
		if !s.gate.IsActive() {
			s.st.AddAudit("api_call", "Denied (no active lease)", detail, http.StatusForbidden)
			writeJSON(w, http.StatusForbidden, map[string]any{
				"error":  "approval_required",
				"status": s.gate.Status(),
			})
			return
		}
		rec := &statusRecorder{ResponseWriter: w, status: http.StatusOK}
		next.ServeHTTP(rec, r)
		s.st.AddAudit("api_call", r.Method+" "+r.URL.Path, r.URL.RawQuery, rec.status)
	})
}

func (s *Server) handleAdminPage(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("Content-Type", "text/html; charset=utf-8")
	w.Header().Set("Cache-Control", "no-store")
	_, _ = w.Write(adminHTML)
}

func (s *Server) handleAdminStatus(w http.ResponseWriter, r *http.Request) {
	chats, messages, unread := s.st.Stats()
	audit, _ := s.st.ListAudit(100)
	writeJSON(w, http.StatusOK, map[string]any{
		"whatsapp": s.wa.Status(),
		"lease":    s.gate.Status(),
		"stats": map[string]int{
			"chats":        chats,
			"messages":     messages,
			"unread_chats": unread,
		},
		"audit": s.formatAuditEntries(audit),
	})
}

func (s *Server) handleAdminQR(w http.ResponseWriter, r *http.Request) {
	code := s.wa.CurrentQR()
	if code == "" {
		http.Error(w, "no qr code available", http.StatusNotFound)
		return
	}
	png, err := qrcode.Encode(code, qrcode.Medium, 256)
	if err != nil {
		http.Error(w, "failed to encode qr", http.StatusInternalServerError)
		return
	}
	w.Header().Set("Content-Type", "image/png")
	w.Header().Set("Cache-Control", "no-store")
	_, _ = w.Write(png)
}

func (s *Server) handleAdminRevoke(w http.ResponseWriter, r *http.Request) {
	revoked := s.gate.Revoke("admin-ui")
	writeJSON(w, http.StatusOK, map[string]any{"revoked": revoked})
}

func (s *Server) handleAdminLogout(w http.ResponseWriter, r *http.Request) {
	if err := s.wa.Logout(r.Context()); err != nil {
		writeJSON(w, http.StatusInternalServerError, map[string]string{"error": err.Error()})
		return
	}
	s.st.AddAudit("wa_event", "WhatsApp device unlinked via admin UI", "", http.StatusOK)
	writeJSON(w, http.StatusOK, map[string]any{"ok": true})
}

func (s *Server) handleAccessStatus(w http.ResponseWriter, r *http.Request) {
	writeJSON(w, http.StatusOK, map[string]any{
		"lease":    s.gate.Status(),
		"whatsapp": s.wa.Status(),
	})
}

func (s *Server) handleAccessRequest(w http.ResponseWriter, r *http.Request) {
	var body struct {
		Reason string `json:"reason"`
	}
	_ = json.NewDecoder(http.MaxBytesReader(w, r.Body, 4096)).Decode(&body)

	st, err := s.gate.RequestAccess(r.Context(), body.Reason)
	if err != nil {
		code := http.StatusInternalServerError
		switch {
		case errors.Is(err, gate.ErrDenied):
			code = http.StatusForbidden
		case errors.Is(err, gate.ErrTimedOut):
			code = http.StatusRequestTimeout
		case errors.Is(err, gate.ErrAlreadyPending):
			code = http.StatusConflict
		case errors.Is(err, gate.ErrCooldown):
			code = http.StatusTooManyRequests
		case errors.Is(err, gate.ErrNoTelegram):
			code = http.StatusServiceUnavailable
		}
		writeJSON(w, code, map[string]any{
			"error":  err.Error(),
			"status": st,
		})
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"status": st})
}

func (s *Server) handleUnread(w http.ResponseWriter, r *http.Request) {
	sinceUnix, err := parseTimeParam("since", r.URL.Query().Get("since"))
	if err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]string{"error": err.Error()})
		return
	}
	limit := parseInt(r.URL.Query().Get("limit"), 50)
	chats, err := s.st.ListUnreadChats(sinceUnix, limit)
	if err != nil {
		writeJSON(w, http.StatusInternalServerError, map[string]string{"error": err.Error()})
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"chats": chats})
}

func (s *Server) handleChats(w http.ResponseWriter, r *http.Request) {
	limit := parseInt(r.URL.Query().Get("limit"), 50)
	chats, err := s.st.ListChats(limit)
	if err != nil {
		writeJSON(w, http.StatusInternalServerError, map[string]string{"error": err.Error()})
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"chats": chats})
}

func (s *Server) handleChatMessages(w http.ResponseWriter, r *http.Request) {
	jid := r.PathValue("jid")
	if jid == "" {
		writeJSON(w, http.StatusBadRequest, map[string]string{"error": "missing chat jid"})
		return
	}
	sinceUnix, err := parseTimeParam("since", r.URL.Query().Get("since"))
	if err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]string{"error": err.Error()})
		return
	}
	beforeUnix, err := parseTimeParam("before", r.URL.Query().Get("before"))
	if err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]string{"error": err.Error()})
		return
	}
	limit := parseInt(r.URL.Query().Get("limit"), store.DefaultLimit)
	unreadOnly := r.URL.Query().Get("unread_only") == "1" || r.URL.Query().Get("unread_only") == "true"
	msgs, err := s.st.ListMessages(jid, limit, sinceUnix, beforeUnix, unreadOnly)
	if err != nil {
		writeJSON(w, http.StatusInternalServerError, map[string]string{"error": err.Error()})
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"chat_jid": jid,
		"messages": msgs,
	})
}

func (s *Server) handleSearch(w http.ResponseWriter, r *http.Request) {
	q := strings.TrimSpace(r.URL.Query().Get("q"))
	if q == "" {
		writeJSON(w, http.StatusBadRequest, map[string]string{"error": "missing query parameter q"})
		return
	}
	chatJID := strings.TrimSpace(r.URL.Query().Get("chat"))
	limit := parseInt(r.URL.Query().Get("limit"), 30)
	msgs, err := s.st.SearchMessages(q, chatJID, limit)
	if err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]string{"error": err.Error()})
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"messages": msgs})
}

func (s *Server) handleMedia(w http.ResponseWriter, r *http.Request) {
	id := r.PathValue("id")
	if id == "" {
		writeJSON(w, http.StatusBadRequest, map[string]string{"error": "missing message id"})
		return
	}
	meta, err := s.st.GetMediaMeta(id)
	if err != nil {
		if errors.Is(err, sql.ErrNoRows) {
			writeJSON(w, http.StatusNotFound, map[string]string{"error": "media not found"})
			return
		}
		writeJSON(w, http.StatusInternalServerError, map[string]string{"error": err.Error()})
		return
	}
	data, err := s.wa.DownloadMedia(r.Context(), meta)
	if err != nil {
		writeJSON(w, http.StatusBadGateway, map[string]string{"error": err.Error()})
		return
	}
	mime := meta.MimeType
	if mime == "" {
		mime = "application/octet-stream"
	}
	w.Header().Set("Content-Type", mime)
	w.Header().Set("X-Media-Type", meta.MediaType)
	if meta.Filename != "" {
		w.Header().Set("X-Media-Filename", meta.Filename)
	}
	w.Header().Set("Cache-Control", "no-store")
	_, _ = w.Write(data)
}

func parseTimeParam(name, raw string) (int64, error) {
	raw = strings.TrimSpace(raw)
	if raw == "" {
		return 0, nil
	}
	if d, err := time.ParseDuration(raw); err == nil {
		if d < 0 {
			return 0, fmt.Errorf("%s duration must be positive", name)
		}
		return time.Now().Add(-d).Unix(), nil
	}
	// Support Nd shorthand (e.g. 7d).
	if strings.HasSuffix(raw, "d") {
		if days, err := strconv.Atoi(strings.TrimSuffix(raw, "d")); err == nil && days > 0 {
			return time.Now().Add(-time.Duration(days) * 24 * time.Hour).Unix(), nil
		}
	}
	if t, err := time.Parse(time.RFC3339, raw); err == nil {
		return t.Unix(), nil
	}
	if unix, err := strconv.ParseInt(raw, 10, 64); err == nil && unix > 0 {
		return unix, nil
	}
	return 0, fmt.Errorf("invalid %s value %q (use duration like 24h, 7d, RFC3339, or unix timestamp)", name, raw)
}

func parseInt(raw string, def int) int {
	if raw == "" {
		return def
	}
	v, err := strconv.Atoi(raw)
	if err != nil || v <= 0 {
		return def
	}
	return v
}

func writeJSON(w http.ResponseWriter, code int, v any) {
	w.Header().Set("Content-Type", "application/json")
	w.Header().Set("Cache-Control", "no-store")
	w.WriteHeader(code)
	_ = json.NewEncoder(w).Encode(v)
}

type statusRecorder struct {
	http.ResponseWriter
	status int
}

func (r *statusRecorder) WriteHeader(code int) {
	r.status = code
	r.ResponseWriter.WriteHeader(code)
}
