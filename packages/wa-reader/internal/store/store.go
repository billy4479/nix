package store

import (
	"database/sql"
	"encoding/json"
	"fmt"
	"regexp"
	"strings"
	"time"

	_ "modernc.org/sqlite"
)

var mentionDigitsRe = regexp.MustCompile(`@([0-9]{10,20})\b`)

const (
	DefaultLimit       = 50
	DefaultSearchLimit = 30
	DefaultAuditLimit  = 100
	MaxMessagesLimit   = 500
	MaxChatsLimit      = 500
	MaxUnreadLimit     = 200
	MaxSearchLimit     = 200
	MaxAuditLimit      = 500
)

func clampLimit(limit, def, max int) int {
	if limit <= 0 {
		return def
	}
	if limit > max {
		return max
	}
	return limit
}

type Store struct {
	db *sql.DB
}

type Chat struct {
	JID                string `json:"jid"`
	Name               string `json:"name"`
	IsGroup            bool   `json:"is_group"`
	UnreadCount        int    `json:"unread_count"`
	LastMessageTS      int64  `json:"last_message_ts"`
	LastMessagePreview string `json:"last_message_preview"`
	LastSenderName     string `json:"last_sender_name"`
	MutedUntil         int64  `json:"muted_until"`
	Archived           bool   `json:"archived"`
}

type Message struct {
	ID                string            `json:"id"`
	ChatJID           string            `json:"chat_jid"`
	SenderJID         string            `json:"sender_jid"`
	SenderName        string            `json:"sender_name"`
	FromMe            bool              `json:"from_me"`
	Timestamp         int64             `json:"timestamp"`
	Text              string            `json:"text"`
	MediaType         string            `json:"media_type,omitempty"`
	MediaMime         string            `json:"media_mime,omitempty"`
	MediaCaption      string            `json:"media_caption,omitempty"`
	MediaFilename     string            `json:"media_filename,omitempty"`
	MediaDurationSecs int               `json:"media_duration_secs,omitempty"`
	MediaSize         int64             `json:"media_size,omitempty"`
	QuotedID          string            `json:"quoted_id,omitempty"`
	QuotedText        string            `json:"quoted_text,omitempty"`
	Reactions         map[string]string `json:"reactions,omitempty"`
}

type MediaMeta struct {
	MessageID  string
	ChatJID    string
	MediaType  string
	MimeType   string
	Filename   string
	Size       int64
	DirectPath string
	MediaKey   []byte
	FileSHA256 []byte
	EncSHA256  []byte
}

type MessageAuditInfo struct {
	ChatJID       string
	MediaType     string
	MediaFilename string
}

type AuditEntry struct {
	ID        int64  `json:"id"`
	Timestamp int64  `json:"timestamp"`
	Kind      string `json:"kind"`
	Summary   string `json:"summary"`
	Detail    string `json:"detail"`
	Status    int    `json:"status"`
}

func Open(path string) (*Store, error) {
	dsn := fmt.Sprintf("file:%s?_pragma=foreign_keys(1)&_pragma=busy_timeout(5000)&_pragma=journal_mode(WAL)", path)
	db, err := sql.Open("sqlite", dsn)
	if err != nil {
		return nil, err
	}
	db.SetMaxOpenConns(1)
	s := &Store{db: db}
	if err := s.migrate(); err != nil {
		db.Close()
		return nil, err
	}
	return s, nil
}

func (s *Store) Close() error {
	return s.db.Close()
}

func (s *Store) migrate() error {
	const schema = `
CREATE TABLE IF NOT EXISTS chats (
	jid TEXT PRIMARY KEY,
	name TEXT NOT NULL DEFAULT '',
	is_group INTEGER NOT NULL DEFAULT 0,
	unread_count INTEGER NOT NULL DEFAULT 0,
	last_message_ts INTEGER NOT NULL DEFAULT 0,
	last_message_preview TEXT NOT NULL DEFAULT '',
	last_sender_name TEXT NOT NULL DEFAULT '',
	muted_until INTEGER NOT NULL DEFAULT 0,
	archived INTEGER NOT NULL DEFAULT 0
);

CREATE TABLE IF NOT EXISTS contacts (
	jid TEXT PRIMARY KEY,
	push_name TEXT NOT NULL DEFAULT '',
	full_name TEXT NOT NULL DEFAULT '',
	updated_at INTEGER NOT NULL DEFAULT 0
);

CREATE TABLE IF NOT EXISTS lid_map (
	lid TEXT PRIMARY KEY,
	pn TEXT NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_lid_map_pn ON lid_map(pn);

CREATE TABLE IF NOT EXISTS messages (
	id TEXT PRIMARY KEY,
	chat_jid TEXT NOT NULL,
	sender_jid TEXT NOT NULL,
	sender_name TEXT NOT NULL DEFAULT '',
	from_me INTEGER NOT NULL DEFAULT 0,
	timestamp INTEGER NOT NULL,
	text TEXT NOT NULL DEFAULT '',
	media_type TEXT NOT NULL DEFAULT '',
	media_mime TEXT NOT NULL DEFAULT '',
	media_caption TEXT NOT NULL DEFAULT '',
	media_filename TEXT NOT NULL DEFAULT '',
	media_duration_secs INTEGER NOT NULL DEFAULT 0,
	media_size INTEGER NOT NULL DEFAULT 0,
	media_direct_path TEXT NOT NULL DEFAULT '',
	media_key BLOB,
	media_sha256 BLOB,
	media_enc_sha256 BLOB,
	quoted_id TEXT NOT NULL DEFAULT '',
	quoted_text TEXT NOT NULL DEFAULT '',
	reactions_json TEXT NOT NULL DEFAULT '{}'
);

CREATE INDEX IF NOT EXISTS idx_messages_chat_ts ON messages(chat_jid, timestamp DESC);
CREATE INDEX IF NOT EXISTS idx_messages_ts ON messages(timestamp DESC);

CREATE VIRTUAL TABLE IF NOT EXISTS messages_fts USING fts5(
	id UNINDEXED,
	chat_jid UNINDEXED,
	sender_name,
	text,
	media_caption
);

CREATE TABLE IF NOT EXISTS audit_log (
	id INTEGER PRIMARY KEY AUTOINCREMENT,
	timestamp INTEGER NOT NULL,
	kind TEXT NOT NULL,
	summary TEXT NOT NULL,
	detail TEXT NOT NULL DEFAULT '',
	status INTEGER NOT NULL DEFAULT 0
);
CREATE INDEX IF NOT EXISTS idx_audit_ts ON audit_log(id DESC);
`
	_, err := s.db.Exec(schema)
	return err
}

func (s *Store) UpsertContact(jid, pushName, fullName string) error {
	if jid == "" {
		return nil
	}
	now := time.Now().Unix()
	_, err := s.db.Exec(`
		INSERT INTO contacts (jid, push_name, full_name, updated_at)
		VALUES (?, ?, ?, ?)
		ON CONFLICT(jid) DO UPDATE SET
			push_name = CASE WHEN excluded.push_name != '' THEN excluded.push_name ELSE contacts.push_name END,
			full_name = CASE WHEN excluded.full_name != '' THEN excluded.full_name ELSE contacts.full_name END,
			updated_at = excluded.updated_at
	`, jid, pushName, fullName, now)
	if err != nil {
		return err
	}
	display := fullName
	if display == "" {
		display = pushName
	}
	if display != "" {
		_, _ = s.db.Exec(`UPDATE chats SET name = ? WHERE jid = ? AND is_group = 0 AND (name = '' OR name = jid)`, display, jid)
	}
	return nil
}

func (s *Store) UpsertLIDMapping(lid, pn string) error {
	if lid == "" || pn == "" || lid == pn {
		return nil
	}
	_, err := s.db.Exec(`
		INSERT INTO lid_map (lid, pn) VALUES (?, ?)
		ON CONFLICT(lid) DO UPDATE SET pn = excluded.pn
	`, lid, pn)
	return err
}

func (s *Store) lookupAltJIDs(jid string) []string {
	var query string
	switch {
	case strings.HasSuffix(jid, "@lid"):
		query = `SELECT pn FROM lid_map WHERE lid = ?`
	case strings.HasSuffix(jid, "@s.whatsapp.net"):
		query = `SELECT lid FROM lid_map WHERE pn = ?`
	default:
		return nil
	}
	rows, err := s.db.Query(query, jid)
	if err != nil {
		return nil
	}
	defer rows.Close()
	var out []string
	for rows.Next() {
		var alt string
		if rows.Scan(&alt) == nil && alt != "" {
			out = append(out, alt)
		}
	}
	return out
}

func (s *Store) ResolveName(jid string) string {
	if jid == "" {
		return ""
	}
	candidates := append([]string{jid}, s.lookupAltJIDs(jid)...)
	var fallbackPush string
	for _, c := range candidates {
		var full, push string
		if err := s.db.QueryRow(`SELECT full_name, push_name FROM contacts WHERE jid = ?`, c).Scan(&full, &push); err == nil {
			if full != "" {
				return full
			}
			if push != "" && fallbackPush == "" {
				fallbackPush = push
			}
		}
	}
	if fallbackPush != "" {
		return fallbackPush
	}
	for _, c := range candidates {
		var chatName string
		if err := s.db.QueryRow(`SELECT name FROM chats WHERE jid = ?`, c).Scan(&chatName); err == nil && chatName != "" && !isRawJID(chatName) {
			return chatName
		}
	}
	return jid
}

func (s *Store) ListUnresolvedLIDs() ([]string, error) {
	rows, err := s.db.Query(`
		SELECT DISTINCT sender_jid FROM messages
		WHERE sender_jid LIKE '%@lid'
		  AND from_me = 0
		  AND (sender_name = '' OR sender_name LIKE '%@lid' OR sender_name LIKE '%@s.whatsapp.net')
		UNION
		SELECT DISTINCT jid FROM chats
		WHERE jid LIKE '%@lid'
		  AND (name = '' OR name LIKE '%@lid' OR name LIKE '%@s.whatsapp.net')
	`)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []string
	for rows.Next() {
		var jid string
		if err := rows.Scan(&jid); err != nil {
			return nil, err
		}
		if jid != "" {
			out = append(out, jid)
		}
	}
	return out, rows.Err()
}

func (s *Store) BackfillSenderNames() (int, error) {
	rows, err := s.db.Query(`
		SELECT DISTINCT sender_jid FROM messages
		WHERE from_me = 0
		  AND (sender_name = '' OR sender_name LIKE '%@lid' OR sender_name LIKE '%@s.whatsapp.net')
	`)
	if err != nil {
		return 0, err
	}
	var jids []string
	for rows.Next() {
		var jid string
		if err := rows.Scan(&jid); err != nil {
			rows.Close()
			return 0, err
		}
		if jid != "" {
			jids = append(jids, jid)
		}
	}
	if err := rows.Err(); err != nil {
		rows.Close()
		return 0, err
	}
	rows.Close()

	updated := 0
	for _, jid := range jids {
		name := s.ResolveName(jid)
		if name == "" || name == jid || isRawJID(name) {
			continue
		}
		res, err := s.db.Exec(`
			UPDATE messages SET sender_name = ?
			WHERE sender_jid = ? AND from_me = 0
			  AND (sender_name = '' OR sender_name LIKE '%@lid' OR sender_name LIKE '%@s.whatsapp.net')
		`, name, jid)
		if err != nil {
			return updated, err
		}
		if n, _ := res.RowsAffected(); n > 0 {
			updated += int(n)
		}
		_, _ = s.db.Exec(`UPDATE chats SET last_sender_name = ? WHERE last_sender_name = ?`, name, jid)
		_, _ = s.db.Exec(`
			UPDATE chats SET name = ?
			WHERE jid = ? AND is_group = 0
			  AND (name = '' OR name = jid OR name LIKE '%@lid' OR name LIKE '%@s.whatsapp.net')
		`, name, jid)
	}
	return updated, nil
}

func isRawJID(s string) bool {
	return strings.HasSuffix(s, "@lid") || strings.HasSuffix(s, "@s.whatsapp.net")
}

func (s *Store) UpsertChat(jid, name string, isGroup bool) error {
	if jid == "" {
		return nil
	}
	_, err := s.db.Exec(`
		INSERT INTO chats (jid, name, is_group)
		VALUES (?, ?, ?)
		ON CONFLICT(jid) DO UPDATE SET
			name = CASE WHEN excluded.name != '' THEN excluded.name ELSE chats.name END,
			is_group = CASE WHEN excluded.is_group = 1 THEN 1 ELSE chats.is_group END
	`, jid, name, boolToInt(isGroup))
	return err
}

func (s *Store) SetChatUnread(jid string, count int) error {
	if jid == "" {
		return nil
	}
	if count < 0 {
		count = 0
	}
	_, err := s.db.Exec(`
		INSERT INTO chats (jid, unread_count) VALUES (?, ?)
		ON CONFLICT(jid) DO UPDATE SET unread_count = excluded.unread_count
	`, jid, count)
	return err
}

func (s *Store) MarkChatUnreadAtLeast(jid string, minCount int) error {
	if jid == "" {
		return nil
	}
	_, err := s.db.Exec(`
		INSERT INTO chats (jid, unread_count) VALUES (?, ?)
		ON CONFLICT(jid) DO UPDATE SET unread_count = MAX(chats.unread_count, excluded.unread_count)
	`, jid, minCount)
	return err
}

func (s *Store) SetChatMute(jid string, mutedUntil int64) error {
	if jid == "" {
		return nil
	}
	_, err := s.db.Exec(`
		INSERT INTO chats (jid, muted_until) VALUES (?, ?)
		ON CONFLICT(jid) DO UPDATE SET muted_until = excluded.muted_until
	`, jid, mutedUntil)
	return err
}

func (s *Store) SetChatArchive(jid string, archived bool) error {
	if jid == "" {
		return nil
	}
	_, err := s.db.Exec(`
		INSERT INTO chats (jid, archived) VALUES (?, ?)
		ON CONFLICT(jid) DO UPDATE SET archived = excluded.archived
	`, jid, boolToInt(archived))
	return err
}

func (s *Store) UpsertMessage(m Message, media *MediaMeta, live bool) error {
	if m.ID == "" || m.ChatJID == "" {
		return nil
	}
	tx, err := s.db.Begin()
	if err != nil {
		return err
	}
	defer tx.Rollback()

	var existing int
	_ = tx.QueryRow(`SELECT 1 FROM messages WHERE id = ?`, m.ID).Scan(&existing)
	isNew := existing == 0

	var directPath string
	var mediaKey, fileSHA, encSHA []byte
	if media != nil {
		directPath = media.DirectPath
		mediaKey = media.MediaKey
		fileSHA = media.FileSHA256
		encSHA = media.EncSHA256
	}

	_, err = tx.Exec(`
		INSERT INTO messages (
			id, chat_jid, sender_jid, sender_name, from_me, timestamp,
			text, media_type, media_mime, media_caption, media_filename,
			media_duration_secs, media_size, media_direct_path, media_key,
			media_sha256, media_enc_sha256, quoted_id, quoted_text
		) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
		ON CONFLICT(id) DO UPDATE SET
			sender_name = CASE WHEN excluded.sender_name != '' THEN excluded.sender_name ELSE messages.sender_name END,
			text = CASE WHEN excluded.text != '' THEN excluded.text ELSE messages.text END,
			media_caption = CASE WHEN excluded.media_caption != '' THEN excluded.media_caption ELSE messages.media_caption END
	`,
		m.ID, m.ChatJID, m.SenderJID, m.SenderName, boolToInt(m.FromMe), m.Timestamp,
		m.Text, m.MediaType, m.MediaMime, m.MediaCaption, m.MediaFilename,
		m.MediaDurationSecs, m.MediaSize, directPath, mediaKey,
		fileSHA, encSHA, m.QuotedID, m.QuotedText,
	)
	if err != nil {
		return err
	}

	_, _ = tx.Exec(`DELETE FROM messages_fts WHERE id = ?`, m.ID)
	if m.Text != "" || m.MediaCaption != "" {
		if _, err := tx.Exec(
			`INSERT INTO messages_fts (id, chat_jid, sender_name, text, media_caption) VALUES (?, ?, ?, ?, ?)`,
			m.ID, m.ChatJID, m.SenderName, m.Text, m.MediaCaption,
		); err != nil {
			return err
		}
	}

	preview := formatPreview(m)
	isGroup := strings.HasSuffix(m.ChatJID, "@g.us")
	chatName := ""
	if !isGroup && !m.FromMe && m.SenderName != "" {
		chatName = m.SenderName
	}

	unreadDelta := 0
	resetUnread := false
	if live && isNew {
		if m.FromMe {
			resetUnread = true
		} else {
			unreadDelta = 1
		}
	}

	_, err = tx.Exec(`
		INSERT INTO chats (jid, name, is_group, unread_count, last_message_ts, last_message_preview, last_sender_name)
		VALUES (?, ?, ?, ?, ?, ?, ?)
		ON CONFLICT(jid) DO UPDATE SET
			name = CASE WHEN chats.name = '' AND excluded.name != '' THEN excluded.name ELSE chats.name END,
			is_group = CASE WHEN excluded.is_group = 1 THEN 1 ELSE chats.is_group END,
			unread_count = CASE
				WHEN ? = 1 THEN 0
				ELSE chats.unread_count + ?
			END,
			last_message_preview = CASE WHEN excluded.last_message_ts >= chats.last_message_ts THEN excluded.last_message_preview ELSE chats.last_message_preview END,
			last_sender_name = CASE WHEN excluded.last_message_ts >= chats.last_message_ts THEN excluded.last_sender_name ELSE chats.last_sender_name END,
			last_message_ts = MAX(chats.last_message_ts, excluded.last_message_ts)
	`,
		m.ChatJID, chatName, boolToInt(isGroup), unreadDelta, m.Timestamp, preview, m.SenderName,
		boolToInt(resetUnread), unreadDelta,
	)
	if err != nil {
		return err
	}

	return tx.Commit()
}

func (s *Store) UpsertReaction(targetMsgID, senderJID, emoji string) error {
	if targetMsgID == "" || senderJID == "" {
		return nil
	}
	tx, err := s.db.Begin()
	if err != nil {
		return err
	}
	defer tx.Rollback()

	var raw string
	if err := tx.QueryRow(`SELECT reactions_json FROM messages WHERE id = ?`, targetMsgID).Scan(&raw); err != nil {
		if err == sql.ErrNoRows {
			return nil
		}
		return err
	}
	reactions := map[string]string{}
	_ = json.Unmarshal([]byte(raw), &reactions)
	if emoji == "" {
		delete(reactions, senderJID)
	} else {
		reactions[senderJID] = emoji
	}
	updated, err := json.Marshal(reactions)
	if err != nil {
		return err
	}
	if _, err := tx.Exec(`UPDATE messages SET reactions_json = ? WHERE id = ?`, string(updated), targetMsgID); err != nil {
		return err
	}
	return tx.Commit()
}

func (s *Store) ListUnreadChats(sinceUnix int64, limit int) ([]Chat, error) {
	limit = clampLimit(limit, DefaultLimit, MaxUnreadLimit)
	var rows *sql.Rows
	var err error
	if sinceUnix > 0 {
		rows, err = s.db.Query(`
			SELECT jid, name, is_group, unread_count, last_message_ts, last_message_preview, last_sender_name, muted_until, archived
			FROM chats
			WHERE unread_count > 0 OR last_message_ts >= ?
			ORDER BY (unread_count > 0) DESC, last_message_ts DESC
			LIMIT ?
		`, sinceUnix, limit)
	} else {
		rows, err = s.db.Query(`
			SELECT jid, name, is_group, unread_count, last_message_ts, last_message_preview, last_sender_name, muted_until, archived
			FROM chats
			WHERE unread_count > 0
			ORDER BY last_message_ts DESC
			LIMIT ?
		`, limit)
	}
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	chats, err := scanChats(rows)
	if err != nil {
		return nil, err
	}
	s.resolveChatNames(chats)
	return chats, nil
}

func (s *Store) ListChats(limit int) ([]Chat, error) {
	limit = clampLimit(limit, DefaultLimit, MaxChatsLimit)
	rows, err := s.db.Query(`
		SELECT jid, name, is_group, unread_count, last_message_ts, last_message_preview, last_sender_name, muted_until, archived
		FROM chats
		ORDER BY last_message_ts DESC
		LIMIT ?
	`, limit)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	chats, err := scanChats(rows)
	if err != nil {
		return nil, err
	}
	s.resolveChatNames(chats)
	return chats, nil
}

func (s *Store) ListMessages(chatJID string, limit int, sinceUnix, beforeUnix int64, unreadOnly bool) ([]Message, error) {
	limit = clampLimit(limit, DefaultLimit, MaxMessagesLimit)
	if unreadOnly {
		var unread int
		if err := s.db.QueryRow(`SELECT unread_count FROM chats WHERE jid = ?`, chatJID).Scan(&unread); err != nil {
			if err == sql.ErrNoRows {
				return []Message{}, nil
			}
			return nil, err
		}
		if unread == 0 {
			return []Message{}, nil
		}
		if unread < limit {
			limit = unread
		}
	}

	var conds []string
	var args []any
	conds = append(conds, "chat_jid = ?")
	args = append(args, chatJID)
	if sinceUnix > 0 {
		conds = append(conds, "timestamp >= ?")
		args = append(args, sinceUnix)
	}
	if beforeUnix > 0 {
		conds = append(conds, "timestamp < ?")
		args = append(args, beforeUnix)
	}
	args = append(args, limit)

	query := `
		SELECT id, chat_jid, sender_jid, sender_name, from_me, timestamp,
			text, media_type, media_mime, media_caption, media_filename,
			media_duration_secs, media_size, quoted_id, quoted_text, reactions_json
		FROM messages
		WHERE ` + strings.Join(conds, " AND ") + `
		ORDER BY timestamp DESC
		LIMIT ?
	`
	rows, err := s.db.Query(query, args...)
	if err != nil {
		return nil, err
	}
	defer rows.Close()

	msgs, err := scanMessages(rows)
	if err != nil {
		return nil, err
	}
	s.resolveMessageNames(msgs)
	// Reverse to chronological order (oldest first) for natural reading.
	for i, j := 0, len(msgs)-1; i < j; i, j = i+1, j-1 {
		msgs[i], msgs[j] = msgs[j], msgs[i]
	}
	return msgs, nil
}

func (s *Store) SearchMessages(query, chatJID string, limit int) ([]Message, error) {
	limit = clampLimit(limit, DefaultSearchLimit, MaxSearchLimit)
	query = strings.TrimSpace(query)
	if query == "" {
		return []Message{}, nil
	}
	var rows *sql.Rows
	var err error
	if chatJID != "" {
		rows, err = s.db.Query(`
			SELECT m.id, m.chat_jid, m.sender_jid, m.sender_name, m.from_me, m.timestamp,
				m.text, m.media_type, m.media_mime, m.media_caption, m.media_filename,
				m.media_duration_secs, m.media_size, m.quoted_id, m.quoted_text, m.reactions_json
			FROM messages_fts f
			JOIN messages m ON m.id = f.id
			WHERE messages_fts MATCH ? AND m.chat_jid = ?
			ORDER BY m.timestamp DESC
			LIMIT ?
		`, query, chatJID, limit)
	} else {
		rows, err = s.db.Query(`
			SELECT m.id, m.chat_jid, m.sender_jid, m.sender_name, m.from_me, m.timestamp,
				m.text, m.media_type, m.media_mime, m.media_caption, m.media_filename,
				m.media_duration_secs, m.media_size, m.quoted_id, m.quoted_text, m.reactions_json
			FROM messages_fts f
			JOIN messages m ON m.id = f.id
			WHERE messages_fts MATCH ?
			ORDER BY m.timestamp DESC
			LIMIT ?
		`, query, limit)
	}
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	msgs, err := scanMessages(rows)
	if err != nil {
		return nil, err
	}
	s.resolveMessageNames(msgs)
	return msgs, nil
}

func (s *Store) GetMediaMeta(messageID string) (*MediaMeta, error) {
	var meta MediaMeta
	err := s.db.QueryRow(`
		SELECT id, chat_jid, media_type, media_mime, media_filename, media_size,
			media_direct_path, media_key, media_sha256, media_enc_sha256
		FROM messages
		WHERE id = ?
	`, messageID).Scan(
		&meta.MessageID, &meta.ChatJID, &meta.MediaType, &meta.MimeType, &meta.Filename, &meta.Size,
		&meta.DirectPath, &meta.MediaKey, &meta.FileSHA256, &meta.EncSHA256,
	)
	if err != nil {
		return nil, err
	}
	if meta.MediaType == "" || meta.DirectPath == "" || len(meta.MediaKey) == 0 {
		return nil, sql.ErrNoRows
	}
	return &meta, nil
}

func (s *Store) GetMessageAuditInfo(messageID string) (*MessageAuditInfo, error) {
	var info MessageAuditInfo
	err := s.db.QueryRow(`
		SELECT chat_jid, media_type, media_filename
		FROM messages
		WHERE id = ?
	`, messageID).Scan(&info.ChatJID, &info.MediaType, &info.MediaFilename)
	if err != nil {
		return nil, err
	}
	return &info, nil
}

func (s *Store) AddAudit(kind, summary, detail string, status int) {
	_, _ = s.db.Exec(
		`INSERT INTO audit_log (timestamp, kind, summary, detail, status) VALUES (?, ?, ?, ?, ?)`,
		time.Now().Unix(), kind, summary, detail, status,
	)
	_, _ = s.db.Exec(`DELETE FROM audit_log WHERE id NOT IN (SELECT id FROM audit_log ORDER BY id DESC LIMIT 500)`)
}

func (s *Store) ListAudit(limit int) ([]AuditEntry, error) {
	limit = clampLimit(limit, DefaultAuditLimit, MaxAuditLimit)
	rows, err := s.db.Query(`SELECT id, timestamp, kind, summary, detail, status FROM audit_log ORDER BY id DESC LIMIT ?`, limit)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := []AuditEntry{}
	for rows.Next() {
		var e AuditEntry
		if err := rows.Scan(&e.ID, &e.Timestamp, &e.Kind, &e.Summary, &e.Detail, &e.Status); err != nil {
			return nil, err
		}
		out = append(out, e)
	}
	return out, rows.Err()
}

func (s *Store) Stats() (chats int, messages int, unreadChats int) {
	_ = s.db.QueryRow(`SELECT COUNT(*) FROM chats`).Scan(&chats)
	_ = s.db.QueryRow(`SELECT COUNT(*) FROM messages`).Scan(&messages)
	_ = s.db.QueryRow(`SELECT COUNT(*) FROM chats WHERE unread_count > 0`).Scan(&unreadChats)
	return
}

func (s *Store) resolveMessageNames(msgs []Message) {
	cache := make(map[string]string)
	resolve := func(jid string) string {
		if v, ok := cache[jid]; ok {
			return v
		}
		v := s.ResolveName(jid)
		cache[jid] = v
		return v
	}
	resolveMentions := func(text string) string {
		if !strings.Contains(text, "@") {
			return text
		}
		return mentionDigitsRe.ReplaceAllStringFunc(text, func(match string) string {
			digits := match[1:]
			for _, suffix := range []string{"@lid", "@s.whatsapp.net"} {
				jid := digits + suffix
				if name := resolve(jid); name != "" && name != jid && !isRawJID(name) {
					return "@" + name
				}
			}
			return match
		})
	}
	for i := range msgs {
		if !msgs[i].FromMe && (msgs[i].SenderName == "" || msgs[i].SenderName == msgs[i].SenderJID || isRawJID(msgs[i].SenderName)) {
			if jid := msgs[i].SenderJID; jid != "" {
				if resolved := resolve(jid); resolved != "" {
					msgs[i].SenderName = resolved
				}
			}
		}
		if msgs[i].Text != "" {
			msgs[i].Text = resolveMentions(msgs[i].Text)
		}
		if msgs[i].MediaCaption != "" {
			msgs[i].MediaCaption = resolveMentions(msgs[i].MediaCaption)
		}
		if msgs[i].QuotedText != "" {
			msgs[i].QuotedText = resolveMentions(msgs[i].QuotedText)
		}
	}
}

func (s *Store) resolveChatNames(chats []Chat) {
	cache := make(map[string]string)
	resolve := func(jid string) string {
		if v, ok := cache[jid]; ok {
			return v
		}
		v := s.ResolveName(jid)
		cache[jid] = v
		return v
	}
	for i := range chats {
		if !chats[i].IsGroup && (chats[i].Name == "" || chats[i].Name == chats[i].JID || isRawJID(chats[i].Name)) {
			if resolved := resolve(chats[i].JID); resolved != "" && !isRawJID(resolved) {
				chats[i].Name = resolved
			}
		}
		if chats[i].LastSenderName != "" && isRawJID(chats[i].LastSenderName) {
			if resolved := resolve(chats[i].LastSenderName); resolved != "" {
				chats[i].LastSenderName = resolved
			}
		}
	}
}

func scanChats(rows *sql.Rows) ([]Chat, error) {
	out := []Chat{}
	for rows.Next() {
		var c Chat
		var isGroup, archived int
		if err := rows.Scan(
			&c.JID, &c.Name, &isGroup, &c.UnreadCount, &c.LastMessageTS,
			&c.LastMessagePreview, &c.LastSenderName, &c.MutedUntil, &archived,
		); err != nil {
			return nil, err
		}
		c.IsGroup = isGroup != 0
		c.Archived = archived != 0
		out = append(out, c)
	}
	return out, rows.Err()
}

func scanMessages(rows *sql.Rows) ([]Message, error) {
	out := []Message{}
	for rows.Next() {
		var m Message
		var fromMe int
		var reactionsRaw string
		if err := rows.Scan(
			&m.ID, &m.ChatJID, &m.SenderJID, &m.SenderName, &fromMe, &m.Timestamp,
			&m.Text, &m.MediaType, &m.MediaMime, &m.MediaCaption, &m.MediaFilename,
			&m.MediaDurationSecs, &m.MediaSize, &m.QuotedID, &m.QuotedText, &reactionsRaw,
		); err != nil {
			return nil, err
		}
		m.FromMe = fromMe != 0
		if reactionsRaw != "" && reactionsRaw != "{}" {
			r := map[string]string{}
			if json.Unmarshal([]byte(reactionsRaw), &r) == nil && len(r) > 0 {
				m.Reactions = r
			}
		}
		out = append(out, m)
	}
	return out, rows.Err()
}

func formatPreview(m Message) string {
	if m.Text != "" {
		return truncate(m.Text, 140)
	}
	switch m.MediaType {
	case "ptt":
		return fmt.Sprintf("[voice note %ds]", m.MediaDurationSecs)
	case "audio":
		return fmt.Sprintf("[audio %ds]", m.MediaDurationSecs)
	case "image":
		if m.MediaCaption != "" {
			return "[image] " + truncate(m.MediaCaption, 120)
		}
		return "[image]"
	case "video":
		if m.MediaCaption != "" {
			return "[video] " + truncate(m.MediaCaption, 120)
		}
		return "[video]"
	case "document":
		if m.MediaFilename != "" {
			return "[document: " + m.MediaFilename + "]"
		}
		return "[document]"
	case "sticker":
		return "[sticker]"
	default:
		return ""
	}
}

func truncate(s string, max int) string {
	r := []rune(s)
	if len(r) <= max {
		return s
	}
	return string(r[:max-1]) + "…"
}

func boolToInt(b bool) int {
	if b {
		return 1
	}
	return 0
}
