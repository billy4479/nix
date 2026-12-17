package wa

import (
	"context"
	"database/sql"
	"errors"
	"fmt"
	"log"
	"strings"
	"sync"
	"time"

	"go.mau.fi/whatsmeow"
	"go.mau.fi/whatsmeow/proto/waE2E"
	"go.mau.fi/whatsmeow/store/sqlstore"
	"go.mau.fi/whatsmeow/types"
	"go.mau.fi/whatsmeow/types/events"
	waLog "go.mau.fi/whatsmeow/util/log"
	_ "modernc.org/sqlite"

	"wa-reader/internal/store"
)

const MaxMediaBytes = 25 << 20 // 25 MiB

type Status struct {
	Paired       bool   `json:"paired"`
	Connected    bool   `json:"connected"`
	JID          string `json:"jid,omitempty"`
	LID          string `json:"lid,omitempty"`
	HasQR        bool   `json:"has_qr"`
	LastError    string `json:"last_error,omitempty"`
	LastSyncUnix int64  `json:"last_sync_unix,omitempty"`
}

type Client struct {
	st        *store.Store
	waDB      *sql.DB
	container *sqlstore.Container
	cli       *whatsmeow.Client

	mu        sync.RWMutex
	connected bool
	qrCode    string
	lastErr   string
	lastSync  int64
	pairing   bool
}

func New(ctx context.Context, waDBPath string, st *store.Store) (*Client, error) {
	dsn := fmt.Sprintf("file:%s?_pragma=foreign_keys(1)&_pragma=busy_timeout(5000)&_pragma=journal_mode(WAL)", waDBPath)
	db, err := sql.Open("sqlite", dsn)
	if err != nil {
		return nil, fmt.Errorf("open whatsmeow sqlite: %w", err)
	}
	db.SetMaxOpenConns(1)

	logger := waLog.Stdout("whatsmeow", "WARN", true)
	container := sqlstore.NewWithDB(db, "sqlite3", logger)
	if err := container.Upgrade(ctx); err != nil {
		db.Close()
		return nil, fmt.Errorf("upgrade whatsmeow store: %w", err)
	}

	device, err := container.GetFirstDevice(ctx)
	if err != nil {
		db.Close()
		return nil, fmt.Errorf("get whatsmeow device: %w", err)
	}

	cli := whatsmeow.NewClient(device, waLog.Stdout("wa", "WARN", true))
	cli.EnableAutoReconnect = true
	cli.AutoTrustIdentity = true

	c := &Client{
		st:        st,
		waDB:      db,
		container: container,
		cli:       cli,
	}
	cli.AddEventHandler(c.handleEvent)
	return c, nil
}

func (c *Client) Start(ctx context.Context) {
	if c.cli.Store.ID != nil {
		go c.syncContactsFromWhatsmeow()
		if err := c.cli.Connect(); err != nil {
			c.setError(err)
			log.Printf("whatsmeow connect error: %v", err)
		}
		return
	}
	go c.pairLoop(ctx)
}

func (c *Client) pairLoop(ctx context.Context) {
	c.mu.Lock()
	if c.pairing {
		c.mu.Unlock()
		return
	}
	c.pairing = true
	c.mu.Unlock()
	defer func() {
		c.mu.Lock()
		c.pairing = false
		c.mu.Unlock()
	}()

	for ctx.Err() == nil {
		if c.cli.Store.ID != nil {
			c.setQR("")
			return
		}
		qrChan, err := c.cli.GetQRChannel(ctx)
		if err != nil {
			c.setError(err)
			select {
			case <-time.After(5 * time.Second):
				continue
			case <-ctx.Done():
				return
			}
		}
		if err := c.cli.Connect(); err != nil {
			c.setError(err)
			select {
			case <-time.After(5 * time.Second):
				continue
			case <-ctx.Done():
				return
			}
		}
		for item := range qrChan {
			switch item.Event {
			case "code":
				c.setQR(item.Code)
				c.setError(nil)
			case "success":
				c.setQR("")
				c.setError(nil)
				return
			case "timeout":
				c.setQR("")
			default:
				c.setQR("")
				if item.Error != nil {
					c.setError(item.Error)
				}
			}
		}
		c.cli.Disconnect()
		select {
		case <-time.After(2 * time.Second):
		case <-ctx.Done():
			return
		}
	}
}

func (c *Client) Close() {
	c.cli.Disconnect()
	_ = c.waDB.Close()
}

func (c *Client) Logout(ctx context.Context) error {
	if c.cli.Store.ID != nil {
		if err := c.cli.Logout(ctx); err != nil {
			c.cli.Disconnect()
			_ = c.cli.Store.Delete(ctx)
		}
	} else {
		c.cli.Disconnect()
	}
	c.mu.Lock()
	c.connected = false
	c.qrCode = ""
	c.mu.Unlock()

	device, err := c.container.GetFirstDevice(ctx)
	if err != nil {
		return err
	}
	cli := whatsmeow.NewClient(device, waLog.Stdout("wa", "WARN", true))
	cli.EnableAutoReconnect = true
	cli.AutoTrustIdentity = true
	cli.AddEventHandler(c.handleEvent)
	c.cli = cli
	go c.pairLoop(context.Background())
	return nil
}

func (c *Client) Status() Status {
	c.mu.RLock()
	defer c.mu.RUnlock()
	st := Status{
		Paired:       c.cli.Store.ID != nil,
		Connected:    c.connected && c.cli.IsConnected(),
		HasQR:        c.qrCode != "",
		LastError:    c.lastErr,
		LastSyncUnix: c.lastSync,
	}
	if c.cli.Store.ID != nil {
		st.JID = c.cli.Store.ID.String()
	}
	if !c.cli.Store.LID.IsEmpty() {
		st.LID = c.cli.Store.LID.ToNonAD().String()
	}
	return st
}

func (c *Client) CurrentQR() string {
	c.mu.RLock()
	defer c.mu.RUnlock()
	return c.qrCode
}

func (c *Client) DownloadMedia(ctx context.Context, meta *store.MediaMeta) ([]byte, error) {
	if c.cli.Store.ID == nil || !c.cli.IsConnected() {
		return nil, errors.New("whatsapp client is not connected")
	}
	if meta.Size > MaxMediaBytes {
		return nil, fmt.Errorf("media exceeds max size (%d > %d bytes)", meta.Size, MaxMediaBytes)
	}
	mediaType, mmsType := mapMediaType(meta.MediaType)
	if mediaType == "" {
		return nil, fmt.Errorf("unsupported media type %q", meta.MediaType)
	}
	data, err := c.cli.DownloadMediaWithPath(
		ctx,
		meta.DirectPath,
		meta.EncSHA256,
		meta.FileSHA256,
		meta.MediaKey,
		mediaType,
		mmsType,
		false,
	)
	if err != nil {
		return nil, err
	}
	if len(data) > MaxMediaBytes {
		return nil, fmt.Errorf("downloaded media exceeds max size (%d bytes)", len(data))
	}
	return data, nil
}

func (c *Client) setQR(code string) {
	c.mu.Lock()
	c.qrCode = code
	c.mu.Unlock()
}

func (c *Client) setError(err error) {
	c.mu.Lock()
	if err == nil {
		c.lastErr = ""
	} else {
		c.lastErr = err.Error()
	}
	c.mu.Unlock()
}

func (c *Client) touchSync() {
	c.mu.Lock()
	c.lastSync = time.Now().Unix()
	c.mu.Unlock()
}

func (c *Client) handleEvent(raw any) {
	switch evt := raw.(type) {
	case *events.Connected:
		c.mu.Lock()
		c.connected = true
		c.lastErr = ""
		c.qrCode = ""
		c.mu.Unlock()
		c.touchSync()
		go c.syncContactsFromWhatsmeow()

	case *events.Disconnected:
		c.mu.Lock()
		c.connected = false
		c.mu.Unlock()

	case *events.LoggedOut:
		c.mu.Lock()
		c.connected = false
		c.lastErr = "logged out from phone"
		c.mu.Unlock()
		c.st.AddAudit("wa_event", "WhatsApp device logged out", evt.Reason.String(), 0)

	case *events.PushName:
		if evt.NewPushName != "" {
			c.recordJIDMapping(context.Background(), evt.JID, types.EmptyJID)
			_ = c.st.UpsertContact(evt.JID.ToNonAD().String(), evt.NewPushName, "")
		}

	case *events.Contact:
		if evt.Action != nil {
			c.recordJIDMapping(context.Background(), evt.JID, types.EmptyJID)
			_ = c.st.UpsertContact(evt.JID.ToNonAD().String(), "", evt.Action.GetFullName())
		}

	case *events.GroupInfo:
		if evt.Name != nil && evt.Name.Name != "" {
			_ = c.st.UpsertChat(evt.JID.ToNonAD().String(), evt.Name.Name, true)
		}

	case *events.MarkChatAsRead:
		if evt.Action != nil {
			jid := evt.JID.ToNonAD().String()
			if evt.Action.GetRead() {
				_ = c.st.SetChatUnread(jid, 0)
			} else {
				_ = c.st.MarkChatUnreadAtLeast(jid, 1)
			}
			c.touchSync()
		}

	case *events.Receipt:
		if evt.Type == types.ReceiptTypeReadSelf {
			_ = c.st.SetChatUnread(evt.Chat.ToNonAD().String(), 0)
			c.touchSync()
		}

	case *events.Mute:
		if evt.Action != nil {
			jid := evt.JID.ToNonAD().String()
			if evt.Action.GetMuted() {
				_ = c.st.SetChatMute(jid, evt.Action.GetMuteEndTimestamp())
			} else {
				_ = c.st.SetChatMute(jid, 0)
			}
		}

	case *events.Archive:
		if evt.Action != nil {
			_ = c.st.SetChatArchive(evt.JID.ToNonAD().String(), evt.Action.GetArchived())
		}

	case *events.Message:
		c.ingestLiveMessage(evt)
		c.touchSync()

	case *events.HistorySync:
		c.ingestHistorySync(evt)
		c.touchSync()
	}
}

func (c *Client) ingestLiveMessage(evt *events.Message) {
	ctx := context.Background()
	chatJID := evt.Info.Chat.ToNonAD().String()
	sender := evt.Info.Sender.ToNonAD()
	senderAlt := evt.Info.SenderAlt.ToNonAD()
	senderJID := sender.String()

	if evt.Info.IsGroup {
		c.ensureGroupName(evt.Info.Chat)
	}

	if rx := evt.Message.GetReactionMessage(); rx != nil {
		if key := rx.GetKey(); key != nil && key.GetID() != "" {
			_ = c.st.UpsertReaction(key.GetID(), senderJID, rx.GetText())
		}
		return
	}

	senderName := c.resolveSenderName(ctx, sender, senderAlt, evt.Info.PushName, evt.Info.IsFromMe)

	msg, media, ok := extractMessage(evt.Info.ID, chatJID, senderJID, senderName, evt.Info.IsFromMe, evt.Info.Timestamp.Unix(), evt.Message)
	if !ok {
		return
	}
	_ = c.st.UpsertMessage(msg, media, true)
}

func (c *Client) ingestHistorySync(evt *events.HistorySync) {
	if evt.Data == nil {
		return
	}
	ctx := context.Background()

	for _, m := range evt.Data.GetPhoneNumberToLidMappings() {
		pnJID, err1 := types.ParseJID(m.GetPnJID())
		lidJID, err2 := types.ParseJID(m.GetLidJID())
		if err1 == nil && err2 == nil {
			_ = c.st.UpsertLIDMapping(lidJID.ToNonAD().String(), pnJID.ToNonAD().String())
		}
	}
	for _, ic := range evt.Data.GetInlineContacts() {
		name := strings.TrimSpace(ic.GetFullName())
		if name == "" {
			name = strings.TrimSpace(ic.GetFirstName())
		}
		var pnJID, lidJID types.JID
		if raw := ic.GetPnJID(); raw != "" {
			if j, err := types.ParseJID(raw); err == nil {
				pnJID = j.ToNonAD()
				if name != "" {
					_ = c.st.UpsertContact(pnJID.String(), "", name)
				}
			}
		}
		if raw := ic.GetLidJID(); raw != "" {
			if j, err := types.ParseJID(raw); err == nil {
				lidJID = j.ToNonAD()
				if name != "" {
					_ = c.st.UpsertContact(lidJID.String(), "", name)
				}
			}
		}
		if !lidJID.IsEmpty() && !pnJID.IsEmpty() {
			_ = c.st.UpsertLIDMapping(lidJID.String(), pnJID.String())
		}
	}
	for _, pn := range evt.Data.GetPushnames() {
		if pn.GetID() != "" && pn.GetPushname() != "" {
			if jid, err := types.ParseJID(pn.GetID()); err == nil {
				_ = c.st.UpsertContact(jid.ToNonAD().String(), pn.GetPushname(), "")
			}
		}
	}
	for _, conv := range evt.Data.GetConversations() {
		rawJID := conv.GetID()
		if rawJID == "" {
			continue
		}
		parsedJID, err := types.ParseJID(rawJID)
		if err != nil {
			continue
		}
		chatJID := parsedJID.ToNonAD().String()
		isGroup := parsedJID.Server == types.GroupServer
		name := conv.GetName()
		if name == "" {
			name = conv.GetDisplayName()
		}
		_ = c.st.UpsertChat(chatJID, name, isGroup)
		if conv.UnreadCount != nil {
			_ = c.st.SetChatUnread(chatJID, int(conv.GetUnreadCount()))
		}
		if conv.MuteEndTime != nil {
			_ = c.st.SetChatMute(chatJID, int64(conv.GetMuteEndTime()))
		}
		if conv.Archived != nil {
			_ = c.st.SetChatArchive(chatJID, conv.GetArchived())
		}
		for _, hm := range conv.GetMessages() {
			wm := hm.GetMessage()
			if wm == nil || wm.GetKey() == nil || wm.GetMessage() == nil {
				continue
			}
			msgID := wm.GetKey().GetID()
			fromMe := wm.GetKey().GetFromMe()
			sender := parsedJID.ToNonAD()
			if p := wm.GetParticipant(); p != "" {
				if pj, err := types.ParseJID(p); err == nil {
					sender = pj.ToNonAD()
				}
			} else if p := wm.GetKey().GetParticipant(); p != "" {
				if pj, err := types.ParseJID(p); err == nil {
					sender = pj.ToNonAD()
				}
			}
			senderJID := sender.String()
			if rx := wm.GetMessage().GetReactionMessage(); rx != nil {
				if key := rx.GetKey(); key != nil && key.GetID() != "" {
					_ = c.st.UpsertReaction(key.GetID(), senderJID, rx.GetText())
				}
				continue
			}
			senderName := c.resolveSenderName(ctx, sender, types.EmptyJID, wm.GetPushName(), fromMe)
			msg, media, ok := extractMessage(msgID, chatJID, senderJID, senderName, fromMe, int64(wm.GetMessageTimestamp()), wm.GetMessage())
			if !ok {
				continue
			}
			_ = c.st.UpsertMessage(msg, media, false)
		}
	}
	_, _ = c.st.BackfillSenderNames()
}

func (c *Client) resolveSenderName(ctx context.Context, sender, alt types.JID, pushName string, fromMe bool) string {
	if fromMe {
		return "Me"
	}
	sender = sender.ToNonAD()
	alt = alt.ToNonAD()
	alt = c.recordJIDMapping(ctx, sender, alt)

	if pushName != "" {
		_ = c.st.UpsertContact(sender.String(), pushName, "")
		if !alt.IsEmpty() {
			_ = c.st.UpsertContact(alt.String(), pushName, "")
		}
	}

	if name := c.st.ResolveName(sender.String()); name != "" && name != sender.String() && !isRawJID(name) {
		return name
	}

	if c.cli != nil && c.cli.Store != nil && c.cli.Store.Contacts != nil {
		for _, candidate := range []types.JID{sender, alt} {
			if candidate.IsEmpty() {
				continue
			}
			info, err := c.cli.Store.Contacts.GetContact(ctx, candidate)
			if err == nil && info.Found {
				full := firstNonEmpty(info.FullName, info.FirstName, info.BusinessName)
				if full != "" || info.PushName != "" {
					_ = c.st.UpsertContact(candidate.String(), info.PushName, full)
					if full != "" {
						return full
					}
					return info.PushName
				}
			}
		}
	}

	if pushName != "" {
		return pushName
	}
	return sender.String()
}

// recordJIDMapping ensures any known LID <-> PN pair between jid, alt, and
// whatsmeow's LIDStore is persisted into store.lid_map, and returns the
// resolved alternate JID if available.
func (c *Client) recordJIDMapping(ctx context.Context, jid, alt types.JID) types.JID {
	jid = jid.ToNonAD()
	alt = alt.ToNonAD()
	if jid.IsEmpty() {
		return alt
	}
	if alt.IsEmpty() && c.cli != nil && c.cli.Store != nil && c.cli.Store.LIDs != nil {
		switch jid.Server {
		case types.HiddenUserServer:
			if pn, err := c.cli.Store.LIDs.GetPNForLID(ctx, jid); err == nil && !pn.IsEmpty() {
				alt = pn.ToNonAD()
			}
		case types.DefaultUserServer:
			if lid, err := c.cli.Store.LIDs.GetLIDForPN(ctx, jid); err == nil && !lid.IsEmpty() {
				alt = lid.ToNonAD()
			}
		}
	}
	if !alt.IsEmpty() {
		if jid.Server == types.HiddenUserServer && alt.Server == types.DefaultUserServer {
			_ = c.st.UpsertLIDMapping(jid.String(), alt.String())
		} else if jid.Server == types.DefaultUserServer && alt.Server == types.HiddenUserServer {
			_ = c.st.UpsertLIDMapping(alt.String(), jid.String())
		}
	}
	return alt
}

func (c *Client) syncContactsFromWhatsmeow() {
	if c.cli == nil || c.cli.Store == nil {
		return
	}
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()

	// Record own LID so @<own-lid> mentions resolve cleanly to @Me.
	if !c.cli.Store.LID.IsEmpty() {
		ownLID := c.cli.Store.LID.ToNonAD().String()
		_ = c.st.UpsertContact(ownLID, "Me", "Me")
		if c.cli.Store.ID != nil {
			_ = c.st.UpsertLIDMapping(ownLID, c.cli.Store.ID.ToNonAD().String())
		}
	}

	if c.cli.Store.Contacts != nil {
		contacts, err := c.cli.Store.Contacts.GetAllContacts(ctx)
		if err == nil {
			var pns []types.JID
			for jid, info := range contacts {
				j := jid.ToNonAD()
				full := firstNonEmpty(info.FullName, info.FirstName, info.BusinessName)
				if full != "" || info.PushName != "" {
					_ = c.st.UpsertContact(j.String(), info.PushName, full)
				}
				if j.Server == types.DefaultUserServer {
					pns = append(pns, j)
				}
			}
			if len(pns) > 0 && c.cli.Store.LIDs != nil {
				if mapping, err := c.cli.Store.LIDs.GetManyLIDsForPNs(ctx, pns); err == nil {
					for pn, lid := range mapping {
						if !lid.IsEmpty() {
							_ = c.st.UpsertLIDMapping(lid.ToNonAD().String(), pn.ToNonAD().String())
						}
					}
				}
			}
		}
	}

	// Resolve any already-stored @lid senders in messages.db via whatsmeow's LID/contact stores.
	if unresolved, err := c.st.ListUnresolvedLIDs(); err == nil && len(unresolved) > 0 {
		for _, raw := range unresolved {
			lidJID, err := types.ParseJID(raw)
			if err != nil {
				continue
			}
			c.resolveSenderName(ctx, lidJID, types.EmptyJID, "", false)
		}
	}

	if updated, err := c.st.BackfillSenderNames(); err == nil && updated > 0 {
		log.Printf("backfilled %d sender names from contacts/LIDs", updated)
	}
}

func (c *Client) ensureGroupName(jid types.JID) {
	key := jid.ToNonAD().String()
	needName := c.st.ResolveName(key) == key
	if !needName {
		return
	}
	go func() {
		ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
		defer cancel()
		info, err := c.cli.GetGroupInfo(ctx, jid)
		if err != nil || info == nil {
			return
		}
		if info.Name != "" {
			_ = c.st.UpsertChat(key, info.Name, true)
		}
		for _, p := range info.Participants {
			if !p.LID.IsEmpty() && !p.PhoneNumber.IsEmpty() {
				_ = c.st.UpsertLIDMapping(p.LID.ToNonAD().String(), p.PhoneNumber.ToNonAD().String())
			}
		}
	}()
}

func firstNonEmpty(vals ...string) string {
	for _, v := range vals {
		if strings.TrimSpace(v) != "" {
			return strings.TrimSpace(v)
		}
	}
	return ""
}

func isRawJID(s string) bool {
	return strings.HasSuffix(s, "@lid") || strings.HasSuffix(s, "@s.whatsapp.net")
}

func extractMessage(id, chatJID, senderJID, senderName string, fromMe bool, ts int64, raw *waE2E.Message) (store.Message, *store.MediaMeta, bool) {
	if raw == nil {
		return store.Message{}, nil, false
	}
	// Unwrap ephemeral / view-once containers.
	if e := raw.GetEphemeralMessage(); e != nil && e.GetMessage() != nil {
		raw = e.GetMessage()
	}
	if v := raw.GetViewOnceMessage(); v != nil && v.GetMessage() != nil {
		raw = v.GetMessage()
	}
	if v2 := raw.GetViewOnceMessageV2(); v2 != nil && v2.GetMessage() != nil {
		raw = v2.GetMessage()
	}

	m := store.Message{
		ID:         id,
		ChatJID:    chatJID,
		SenderJID:  senderJID,
		SenderName: senderName,
		FromMe:     fromMe,
		Timestamp:  ts,
	}

	var ctxInfo *waE2E.ContextInfo
	var media *store.MediaMeta

	switch {
	case raw.GetConversation() != "":
		m.Text = raw.GetConversation()
	case raw.GetExtendedTextMessage() != nil:
		ext := raw.GetExtendedTextMessage()
		m.Text = ext.GetText()
		ctxInfo = ext.GetContextInfo()
	case raw.GetImageMessage() != nil:
		img := raw.GetImageMessage()
		m.MediaType = "image"
		m.MediaMime = img.GetMimetype()
		m.MediaCaption = img.GetCaption()
		m.MediaSize = int64(img.GetFileLength())
		ctxInfo = img.GetContextInfo()
		media = &store.MediaMeta{
			MessageID:  id,
			ChatJID:    chatJID,
			MediaType:  "image",
			MimeType:   img.GetMimetype(),
			Size:       int64(img.GetFileLength()),
			DirectPath: img.GetDirectPath(),
			MediaKey:   img.GetMediaKey(),
			FileSHA256: img.GetFileSHA256(),
			EncSHA256:  img.GetFileEncSHA256(),
		}
	case raw.GetAudioMessage() != nil:
		aud := raw.GetAudioMessage()
		m.MediaType = "audio"
		if aud.GetPTT() {
			m.MediaType = "ptt"
		}
		m.MediaMime = aud.GetMimetype()
		m.MediaDurationSecs = int(aud.GetSeconds())
		m.MediaSize = int64(aud.GetFileLength())
		ctxInfo = aud.GetContextInfo()
		media = &store.MediaMeta{
			MessageID:  id,
			ChatJID:    chatJID,
			MediaType:  m.MediaType,
			MimeType:   aud.GetMimetype(),
			Size:       int64(aud.GetFileLength()),
			DirectPath: aud.GetDirectPath(),
			MediaKey:   aud.GetMediaKey(),
			FileSHA256: aud.GetFileSHA256(),
			EncSHA256:  aud.GetFileEncSHA256(),
		}
	case raw.GetVideoMessage() != nil:
		vid := raw.GetVideoMessage()
		m.MediaType = "video"
		m.MediaMime = vid.GetMimetype()
		m.MediaCaption = vid.GetCaption()
		m.MediaDurationSecs = int(vid.GetSeconds())
		m.MediaSize = int64(vid.GetFileLength())
		ctxInfo = vid.GetContextInfo()
		media = &store.MediaMeta{
			MessageID:  id,
			ChatJID:    chatJID,
			MediaType:  "video",
			MimeType:   vid.GetMimetype(),
			Size:       int64(vid.GetFileLength()),
			DirectPath: vid.GetDirectPath(),
			MediaKey:   vid.GetMediaKey(),
			FileSHA256: vid.GetFileSHA256(),
			EncSHA256:  vid.GetFileEncSHA256(),
		}
	case raw.GetDocumentMessage() != nil:
		doc := raw.GetDocumentMessage()
		m.MediaType = "document"
		m.MediaMime = doc.GetMimetype()
		m.MediaCaption = doc.GetCaption()
		m.MediaFilename = doc.GetFileName()
		m.MediaSize = int64(doc.GetFileLength())
		ctxInfo = doc.GetContextInfo()
		media = &store.MediaMeta{
			MessageID:  id,
			ChatJID:    chatJID,
			MediaType:  "document",
			MimeType:   doc.GetMimetype(),
			Filename:   doc.GetFileName(),
			Size:       int64(doc.GetFileLength()),
			DirectPath: doc.GetDirectPath(),
			MediaKey:   doc.GetMediaKey(),
			FileSHA256: doc.GetFileSHA256(),
			EncSHA256:  doc.GetFileEncSHA256(),
		}
	case raw.GetStickerMessage() != nil:
		st := raw.GetStickerMessage()
		m.MediaType = "sticker"
		m.MediaMime = st.GetMimetype()
		ctxInfo = st.GetContextInfo()
	default:
		return store.Message{}, nil, false
	}

	if ctxInfo != nil {
		m.QuotedID = ctxInfo.GetStanzaID()
		if qm := ctxInfo.GetQuotedMessage(); qm != nil {
			m.QuotedText = extractQuotedSummary(qm)
		}
	}

	return m, media, true
}

func extractQuotedSummary(qm *waE2E.Message) string {
	switch {
	case qm.GetConversation() != "":
		return strings.TrimSpace(qm.GetConversation())
	case qm.GetExtendedTextMessage() != nil:
		return strings.TrimSpace(qm.GetExtendedTextMessage().GetText())
	case qm.GetImageMessage() != nil:
		if c := qm.GetImageMessage().GetCaption(); c != "" {
			return "[image] " + c
		}
		return "[image]"
	case qm.GetAudioMessage() != nil:
		return "[voice note]"
	case qm.GetVideoMessage() != nil:
		return "[video]"
	case qm.GetDocumentMessage() != nil:
		return "[document]"
	default:
		return ""
	}
}

func mapMediaType(kind string) (whatsmeow.MediaType, string) {
	switch kind {
	case "image":
		return whatsmeow.MediaImage, "image"
	case "audio":
		return whatsmeow.MediaAudio, "audio"
	case "ptt":
		return whatsmeow.MediaAudio, "ptt"
	case "video":
		return whatsmeow.MediaVideo, "video"
	case "document":
		return whatsmeow.MediaDocument, "document"
	default:
		return "", ""
	}
}
