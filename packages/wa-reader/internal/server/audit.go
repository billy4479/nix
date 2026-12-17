package server

import (
	"fmt"
	"net/http"
	"net/url"
	"strconv"
	"strings"
	"time"

	"wa-reader/internal/store"
)

type AuditView struct {
	store.AuditEntry
	Category string `json:"category"`
	Action   string `json:"action"`
	Chat     string `json:"chat,omitempty"`
	ChatJID  string `json:"chat_jid,omitempty"`
	Note     string `json:"note,omitempty"`
	Outcome  string `json:"outcome"`
	Level    string `json:"level"`
}

func (s *Server) formatAuditEntries(entries []store.AuditEntry) []AuditView {
	chatCache := make(map[string]string)
	mediaCache := make(map[string]*store.MessageAuditInfo)

	resolveChat := func(jid string) string {
		if jid == "" {
			return ""
		}
		if v, ok := chatCache[jid]; ok {
			return v
		}
		name := s.st.ResolveName(jid)
		name = humanizeJIDFallback(jid, name)
		chatCache[jid] = name
		return name
	}

	resolveMedia := func(id string) *store.MessageAuditInfo {
		if id == "" {
			return nil
		}
		if v, ok := mediaCache[id]; ok {
			return v
		}
		info, err := s.st.GetMessageAuditInfo(id)
		if err != nil {
			mediaCache[id] = nil
			return nil
		}
		mediaCache[id] = info
		return info
	}

	out := make([]AuditView, 0, len(entries))
	for _, e := range entries {
		out = append(out, formatAuditEntry(e, resolveChat, resolveMedia))
	}
	return out
}

func formatAuditEntry(
	e store.AuditEntry,
	resolveChat func(string) string,
	resolveMedia func(string) *store.MessageAuditInfo,
) AuditView {
	v := AuditView{
		AuditEntry: e,
		Category:   "Event",
		Action:     e.Summary,
		Note:       e.Detail,
	}
	v.Outcome, v.Level = defaultOutcome(e.Status)

	switch e.Kind {
	case "api_call":
		formatAPICallAudit(&v, e, resolveChat, resolveMedia)
	case "access_request":
		v.Category = "Access"
		switch e.Status {
		case http.StatusAccepted:
			v.Outcome, v.Level = "Pending", "warn"
		case http.StatusTooManyRequests:
			v.Outcome, v.Level = "Cooldown", "warn"
		}
	case "access_decision":
		v.Category = "Access"
		v.Action = cleanDurationText(e.Summary)
		switch e.Status {
		case http.StatusOK:
			v.Outcome, v.Level = "Approved", "ok"
		case http.StatusForbidden:
			v.Outcome, v.Level = "Denied", "err"
		case http.StatusRequestTimeout:
			v.Outcome, v.Level = "Timed out", "warn"
		case http.StatusBadGateway:
			v.Outcome, v.Level = "Failed", "err"
		}
	case "access_revoke":
		v.Category = "Access"
		v.Action = humanizeRevokeSummary(e.Summary)
		v.Outcome, v.Level = "Revoked", "warn"
	case "wa_event":
		v.Category = "WhatsApp"
		if e.Status == 0 {
			v.Outcome, v.Level = "Event", "warn"
		}
	case "admin_blocked":
		v.Category = "Security"
		if e.Detail != "" {
			v.Note = "From " + e.Detail
		}
		v.Outcome, v.Level = "Blocked", "err"
	}

	return v
}

func formatAPICallAudit(
	v *AuditView,
	e store.AuditEntry,
	resolveChat func(string) string,
	resolveMedia func(string) *store.MessageAuditInfo,
) {
	v.Category = "Read"
	deniedNoLease := strings.HasPrefix(e.Summary, "Denied (no active lease)")

	var rawPath, rawQuery string
	if deniedNoLease {
		rawPath, rawQuery, _ = strings.Cut(e.Detail, "?")
		v.Outcome, v.Level = "No lease", "warn"
	} else {
		rawPath = e.Summary
		if _, after, ok := strings.Cut(rawPath, " "); ok {
			rawPath = after
		}
		rawQuery = e.Detail
	}

	query, _ := url.ParseQuery(rawQuery)

	switch {
	case rawPath == "/api/unread":
		v.Action = "Listed unread chats"
		v.Chat = "All chats"
		v.Note = formatFilterNote(query, false)

	case rawPath == "/api/chats":
		v.Action = "Listed chats"
		v.Chat = "All chats"
		v.Note = formatFilterNote(query, false)

	case strings.HasPrefix(rawPath, "/api/chats/") && strings.HasSuffix(rawPath, "/messages"):
		rawJID := strings.TrimSuffix(strings.TrimPrefix(rawPath, "/api/chats/"), "/messages")
		jid, err := url.PathUnescape(rawJID)
		if err != nil {
			jid = rawJID
		}
		unreadOnly := query.Get("unread_only") == "1" || query.Get("unread_only") == "true"
		if unreadOnly {
			v.Action = "Read unread messages"
		} else {
			v.Action = "Read messages"
		}
		v.ChatJID = jid
		v.Chat = resolveChat(jid)
		v.Note = formatFilterNote(query, false)

	case rawPath == "/api/search":
		v.Category = "Search"
		v.Action = "Searched messages"
		chatJID := strings.TrimSpace(query.Get("chat"))
		if chatJID != "" {
			v.ChatJID = chatJID
			v.Chat = resolveChat(chatJID)
		} else {
			v.Chat = "All chats"
		}
		var parts []string
		if q := strings.TrimSpace(query.Get("q")); q != "" {
			parts = append(parts, fmt.Sprintf("%q", q))
		}
		if lim := strings.TrimSpace(query.Get("limit")); lim != "" {
			parts = append(parts, "limit "+lim)
		}
		v.Note = strings.Join(parts, " · ")

	case strings.HasPrefix(rawPath, "/api/media/"):
		v.Category = "Media"
		rawID := strings.TrimPrefix(rawPath, "/api/media/")
		msgID, err := url.PathUnescape(rawID)
		if err != nil {
			msgID = rawID
		}
		info := resolveMedia(msgID)
		if info != nil {
			v.Action = "Downloaded " + humanizeMediaType(info.MediaType)
			if info.ChatJID != "" {
				v.ChatJID = info.ChatJID
				v.Chat = resolveChat(info.ChatJID)
			}
			v.Note = info.MediaFilename
		} else {
			v.Action = "Downloaded media"
			v.Note = "ID: " + msgID
		}

	default:
		v.Action = e.Summary
		v.Note = e.Detail
	}
}

func formatFilterNote(query url.Values, includeUnread bool) string {
	var parts []string
	if includeUnread && (query.Get("unread_only") == "1" || query.Get("unread_only") == "true") {
		parts = append(parts, "unread only")
	}
	if since := strings.TrimSpace(query.Get("since")); since != "" {
		parts = append(parts, "since "+humanizeTimeParam(since))
	}
	if before := strings.TrimSpace(query.Get("before")); before != "" {
		parts = append(parts, "before "+humanizeTimeParam(before))
	}
	if lim := strings.TrimSpace(query.Get("limit")); lim != "" {
		parts = append(parts, "limit "+lim)
	}
	return strings.Join(parts, " · ")
}

func humanizeTimeParam(raw string) string {
	if unix, err := strconv.ParseInt(raw, 10, 64); err == nil && unix > 0 {
		return time.Unix(unix, 0).Format("2006-01-02 15:04")
	}
	if t, err := time.Parse(time.RFC3339, raw); err == nil {
		return t.Local().Format("2006-01-02 15:04")
	}
	return raw
}

func humanizeMediaType(mediaType string) string {
	switch mediaType {
	case "ptt":
		return "voice note"
	case "audio":
		return "audio"
	case "image":
		return "image"
	case "video":
		return "video"
	case "document":
		return "document"
	case "sticker":
		return "sticker"
	default:
		return "media"
	}
}

func humanizeJIDFallback(jid, resolved string) string {
	if resolved != "" && resolved != jid {
		return resolved
	}
	switch {
	case strings.HasSuffix(jid, "@s.whatsapp.net"):
		num := strings.TrimSuffix(jid, "@s.whatsapp.net")
		if num != "" {
			return "+" + num
		}
	case strings.HasSuffix(jid, "@g.us"):
		id := strings.TrimSuffix(jid, "@g.us")
		if id != "" {
			return "Group (" + id + ")"
		}
	}
	return jid
}

func humanizeRevokeSummary(summary string) string {
	switch summary {
	case "Lease revoked (admin-ui)":
		return "Lease revoked (Admin UI)"
	case "Lease revoked (telegram)":
		return "Lease revoked (Telegram)"
	case "Lease revoked (gate-disconnected)":
		return "Lease revoked (gate disconnected)"
	default:
		return summary
	}
}

func cleanDurationText(s string) string {
	if strings.HasPrefix(s, "Approved for ") && strings.HasSuffix(s, "m0s") {
		return strings.TrimSuffix(s, "0s")
	}
	return s
}

func defaultOutcome(status int) (string, string) {
	switch {
	case status == 0:
		return "Event", "neutral"
	case status >= 200 && status < 300:
		return "OK", "ok"
	case status == http.StatusBadRequest:
		return "Bad request", "warn"
	case status == http.StatusForbidden:
		return "Denied", "err"
	case status == http.StatusNotFound:
		return "Not found", "warn"
	case status == http.StatusRequestTimeout:
		return "Timed out", "warn"
	case status == http.StatusTooManyRequests:
		return "Cooldown", "warn"
	case status >= 400 && status < 500:
		return fmt.Sprintf("HTTP %d", status), "warn"
	default:
		return "Error", "err"
	}
}
