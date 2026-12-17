package main

import (
	"bytes"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"time"
)

type apiClient struct {
	baseURL string
	http    *http.Client
}

func main() {
	if len(os.Args) < 2 {
		usage()
		os.Exit(2)
	}

	baseURL := strings.TrimRight(strings.TrimSpace(os.Getenv("WA_READER_URL")), "/")
	if baseURL == "" {
		baseURL = "http://10.0.1.35:4480"
	}
	client := &apiClient{
		baseURL: baseURL,
		http:    &http.Client{Timeout: 150 * time.Second},
	}

	cmd := os.Args[1]
	args := os.Args[2:]

	var err error
	switch cmd {
	case "status":
		err = cmdStatus(client)
	case "unread":
		err = cmdUnread(client, args)
	case "chats":
		err = cmdChats(client, args)
	case "messages":
		err = cmdMessages(client, args)
	case "search":
		err = cmdSearch(client, args)
	case "media":
		err = cmdMedia(client, args)
	case "-h", "--help", "help":
		usage()
		return
	default:
		fmt.Fprintf(os.Stderr, "unknown command: %s\n", cmd)
		usage()
		os.Exit(2)
	}

	if err != nil {
		fmt.Fprintf(os.Stderr, "wa-reader: %v\n", err)
		os.Exit(1)
	}
}

func usage() {
	fmt.Fprintln(os.Stderr, `Usage: wa-reader <command> [flags]

Commands:
  status                                           Check lease and WhatsApp connection status
  unread   [--since 24h] [--limit 50] [--reason]   List unread chats (max limit 200)
  chats    [--limit 50] [--reason]                 List recent chats (max limit 500)
  messages <chat-jid> [--limit 50] [--since 24h] [--before <ts>] [--unread-only] [--format json|text] [--reason]
                                                   Read messages from a chat (max limit 500)
  search   <query> [--chat <jid>] [--limit 30] [--reason]
                                                   Full-text search across messages (max limit 200)
  media    <message-id> --out <path> [--reason]    Download media attachment on demand

Environment:
  WA_READER_URL  Base URL of wa-reader-server (default http://10.0.1.35:4480)`)
}

func cmdStatus(c *apiClient) error {
	body, _, err := c.doGET("/api/access/status", "", false)
	if err != nil {
		return err
	}
	return writePrettyJSON(os.Stdout, body)
}

func cmdUnread(c *apiClient, args []string) error {
	fs := flag.NewFlagSet("unread", flag.ExitOnError)
	since := fs.String("since", "", "include chats active within duration (e.g. 24h, 7d)")
	limit := fs.Int("limit", 50, "max chats to return (max 200)")
	reason := fs.String("reason", "Catch up on unread WhatsApp chats", "reason shown in Telegram approval")
	_ = fs.Parse(args)

	q := url.Values{}
	if *since != "" {
		q.Set("since", *since)
	}
	q.Set("limit", strconv.Itoa(*limit))
	body, _, err := c.doGET("/api/unread?"+q.Encode(), *reason, true)
	if err != nil {
		return err
	}
	return writePrettyJSON(os.Stdout, body)
}

func cmdChats(c *apiClient, args []string) error {
	fs := flag.NewFlagSet("chats", flag.ExitOnError)
	limit := fs.Int("limit", 50, "max chats to return (max 500)")
	reason := fs.String("reason", "List WhatsApp chats", "reason shown in Telegram approval")
	_ = fs.Parse(args)

	q := url.Values{}
	q.Set("limit", strconv.Itoa(*limit))
	body, _, err := c.doGET("/api/chats?"+q.Encode(), *reason, true)
	if err != nil {
		return err
	}
	return writePrettyJSON(os.Stdout, body)
}

func cmdMessages(c *apiClient, args []string) error {
	jid, rest, err := popPositional(args)
	if err != nil {
		return errors.New("usage: wa-reader messages <chat-jid> [--limit 50] [--since 24h] [--before <ts>] [--unread-only] [--format json|text] [--reason ...]")
	}
	fs := flag.NewFlagSet("messages", flag.ExitOnError)
	limit := fs.Int("limit", 50, "max messages to return (max 500)")
	since := fs.String("since", "", "filter messages since duration, RFC3339, or unix timestamp")
	before := fs.String("before", "", "filter messages strictly before RFC3339, unix timestamp, or duration")
	unreadOnly := fs.Bool("unread-only", false, "return only the latest unread messages")
	format := fs.String("format", "json", "output format: json or text")
	reason := fs.String("reason", "Read WhatsApp chat messages", "reason shown in Telegram approval")
	_ = fs.Parse(rest)

	switch *format {
	case "json", "text":
	default:
		return fmt.Errorf("invalid --format %q (must be json or text)", *format)
	}

	q := url.Values{}
	q.Set("limit", strconv.Itoa(*limit))
	if *since != "" {
		q.Set("since", *since)
	}
	if *before != "" {
		q.Set("before", *before)
	}
	if *unreadOnly {
		q.Set("unread_only", "1")
	}
	path := "/api/chats/" + url.PathEscape(jid) + "/messages?" + q.Encode()
	body, _, err := c.doGET(path, *reason, true)
	if err != nil {
		return err
	}
	if *format == "text" {
		return writeMessagesText(os.Stdout, body, time.Local)
	}
	return writePrettyJSON(os.Stdout, body)
}

func cmdSearch(c *apiClient, args []string) error {
	query, rest, err := popPositional(args)
	if err != nil {
		return errors.New("usage: wa-reader search <query> [--chat <jid>] [--limit 30] [--reason ...]")
	}
	fs := flag.NewFlagSet("search", flag.ExitOnError)
	chat := fs.String("chat", "", "limit search to a specific chat JID")
	limit := fs.Int("limit", 30, "max messages to return (max 200)")
	reason := fs.String("reason", "Search WhatsApp messages", "reason shown in Telegram approval")
	_ = fs.Parse(rest)

	q := url.Values{}
	q.Set("q", query)
	if *chat != "" {
		q.Set("chat", *chat)
	}
	q.Set("limit", strconv.Itoa(*limit))
	body, _, err := c.doGET("/api/search?"+q.Encode(), *reason, true)
	if err != nil {
		return err
	}
	return writePrettyJSON(os.Stdout, body)
}

func cmdMedia(c *apiClient, args []string) error {
	msgID, rest, err := popPositional(args)
	if err != nil {
		return errors.New("usage: wa-reader media <message-id> --out <path> [--reason ...]")
	}
	fs := flag.NewFlagSet("media", flag.ExitOnError)
	outPath := fs.String("out", "", "output file path (required)")
	reason := fs.String("reason", "Download WhatsApp media attachment", "reason shown in Telegram approval")
	_ = fs.Parse(rest)

	if strings.TrimSpace(*outPath) == "" {
		return errors.New("--out is required")
	}
	body, hdr, err := c.doGET("/api/media/"+url.PathEscape(msgID), *reason, true)
	if err != nil {
		return err
	}
	if err := os.MkdirAll(filepath.Dir(*outPath), 0o755); err != nil {
		return err
	}
	if err := os.WriteFile(*outPath, body, 0o600); err != nil {
		return err
	}
	return writePrettyJSON(os.Stdout, mustJSON(map[string]any{
		"path":         *outPath,
		"bytes":        len(body),
		"content_type": hdr.Get("Content-Type"),
		"media_type":   hdr.Get("X-Media-Type"),
		"filename":     hdr.Get("X-Media-Filename"),
	}))
}

func (c *apiClient) doGET(path, reason string, allowRequest bool) ([]byte, http.Header, error) {
	body, hdr, code, err := c.rawGET(path)
	if err != nil {
		return nil, nil, err
	}
	if code == http.StatusForbidden && allowRequest {
		var errResp struct {
			Error string `json:"error"`
		}
		if json.Unmarshal(body, &errResp) == nil && errResp.Error == "approval_required" {
			fmt.Fprintln(os.Stderr, "wa-reader: waiting for Telegram approval...")
			if err := c.requestApproval(reason); err != nil {
				return nil, nil, err
			}
			body, hdr, code, err = c.rawGET(path)
			if err != nil {
				return nil, nil, err
			}
		}
	}
	if code < 200 || code >= 300 {
		return nil, hdr, fmt.Errorf("HTTP %d: %s", code, strings.TrimSpace(string(body)))
	}
	return body, hdr, nil
}

func (c *apiClient) rawGET(path string) ([]byte, http.Header, int, error) {
	resp, err := c.http.Get(c.baseURL + path)
	if err != nil {
		return nil, nil, 0, err
	}
	defer resp.Body.Close()
	body, err := io.ReadAll(resp.Body)
	if err != nil {
		return nil, resp.Header, resp.StatusCode, err
	}
	return body, resp.Header, resp.StatusCode, nil
}

func (c *apiClient) requestApproval(reason string) error {
	payload, _ := json.Marshal(map[string]string{"reason": reason})
	resp, err := c.http.Post(c.baseURL+"/api/access/request", "application/json", bytes.NewReader(payload))
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	body, _ := io.ReadAll(resp.Body)
	if resp.StatusCode != http.StatusOK {
		return fmt.Errorf("approval failed (HTTP %d): %s", resp.StatusCode, strings.TrimSpace(string(body)))
	}
	return nil
}

func popPositional(args []string) (string, []string, error) {
	for i, a := range args {
		if !strings.HasPrefix(a, "-") {
			rest := append([]string{}, args[:i]...)
			rest = append(rest, args[i+1:]...)
			return a, rest, nil
		}
	}
	return "", nil, errors.New("missing positional argument")
}

func writePrettyJSON(w io.Writer, raw []byte) error {
	var buf bytes.Buffer
	if err := json.Indent(&buf, raw, "", "  "); err != nil {
		_, werr := w.Write(raw)
		return werr
	}
	buf.WriteByte('\n')
	_, err := w.Write(buf.Bytes())
	return err
}

func mustJSON(v any) []byte {
	b, _ := json.Marshal(v)
	return b
}

type cliMessage struct {
	ID                string `json:"id"`
	SenderJID         string `json:"sender_jid"`
	SenderName        string `json:"sender_name"`
	FromMe            bool   `json:"from_me"`
	Timestamp         int64  `json:"timestamp"`
	Text              string `json:"text"`
	MediaType         string `json:"media_type"`
	MediaCaption      string `json:"media_caption"`
	MediaFilename     string `json:"media_filename"`
	MediaDurationSecs int    `json:"media_duration_secs"`
	QuotedText        string `json:"quoted_text"`
}

func writeMessagesText(w io.Writer, raw []byte, loc *time.Location) error {
	var resp struct {
		Messages []cliMessage `json:"messages"`
	}
	if err := json.Unmarshal(raw, &resp); err != nil {
		return err
	}
	if loc == nil {
		loc = time.Local
	}
	for _, m := range resp.Messages {
		ts := time.Unix(m.Timestamp, 0).In(loc).Format("2006-01-02 15:04")
		sender := m.SenderName
		if m.FromMe {
			sender = "[me]"
		} else if sender == "" {
			sender = m.SenderJID
		}

		var header strings.Builder
		fmt.Fprintf(&header, "[%s] %s", ts, sender)
		if m.QuotedText != "" {
			fmt.Fprintf(&header, " (replying to: %q)", truncateSingleLine(m.QuotedText, 80))
		}

		var parts []string
		if m.MediaType != "" {
			parts = append(parts, formatMediaTag(m))
			if cap := singleLine(m.MediaCaption); cap != "" {
				parts = append(parts, cap)
			}
		}
		if txt := singleLine(m.Text); txt != "" {
			parts = append(parts, txt)
		}

		if _, err := fmt.Fprintf(w, "%s: %s\n", header.String(), strings.Join(parts, " ")); err != nil {
			return err
		}
	}
	return nil
}

func formatMediaTag(m cliMessage) string {
	var b strings.Builder
	b.WriteByte('[')
	b.WriteString(m.MediaType)
	if m.MediaType == "document" && m.MediaFilename != "" {
		b.WriteString(": ")
		b.WriteString(singleLine(m.MediaFilename))
	} else if m.MediaDurationSecs > 0 {
		fmt.Fprintf(&b, " %ds", m.MediaDurationSecs)
	}
	if m.ID != "" && m.MediaType != "sticker" {
		b.WriteString(" id:")
		b.WriteString(m.ID)
	}
	b.WriteByte(']')
	return b.String()
}

func singleLine(s string) string {
	return strings.Join(strings.Fields(s), " ")
}

func truncateSingleLine(s string, max int) string {
	s = singleLine(s)
	r := []rune(s)
	if len(r) <= max {
		return s
	}
	return string(r[:max-1]) + "…"
}
