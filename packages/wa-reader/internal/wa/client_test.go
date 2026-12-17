package wa

import (
	"context"
	"path/filepath"
	"testing"

	"go.mau.fi/whatsmeow/proto/waAdv"
	"go.mau.fi/whatsmeow/proto/waCommon"
	"go.mau.fi/whatsmeow/proto/waE2E"
	"go.mau.fi/whatsmeow/proto/waHistorySync"
	"go.mau.fi/whatsmeow/proto/waWeb"
	"go.mau.fi/whatsmeow/types"
	"go.mau.fi/whatsmeow/types/events"
	"google.golang.org/protobuf/proto"

	"wa-reader/internal/store"
)

func TestResolveSenderNameAndSyncFromWhatsmeow(t *testing.T) {
	ctx := context.Background()
	dir := t.TempDir()

	st, err := store.Open(filepath.Join(dir, "messages.db"))
	if err != nil {
		t.Fatalf("store.Open: %v", err)
	}
	defer st.Close()

	c, err := New(ctx, filepath.Join(dir, "whatsmeow.db"), st)
	if err != nil {
		t.Fatalf("wa.New: %v", err)
	}
	defer c.Close()

	// Save a dummy device so sqlstore attaches real Contacts and LIDs stores.
	selfJID := types.NewJID("393000000000", types.DefaultUserServer)
	selfLID := types.NewJID("54554724950051", types.HiddenUserServer)
	c.cli.Store.ID = &selfJID
	c.cli.Store.LID = selfLID
	c.cli.Store.Account = &waAdv.ADVSignedDeviceIdentity{
		Details:             []byte{1},
		AccountSignatureKey: make([]byte, 32),
		AccountSignature:    make([]byte, 64),
		DeviceSignature:     make([]byte, 64),
	}
	if err := c.cli.Store.Save(ctx); err != nil {
		t.Fatalf("Store.Save: %v", err)
	}
	dev, err := c.container.GetFirstDevice(ctx)
	if err != nil {
		t.Fatalf("GetFirstDevice: %v", err)
	}
	c.cli.Store = dev

	lid := types.NewJID("203104792395873", types.HiddenUserServer)
	pn := types.NewJID("393331234567", types.DefaultUserServer)

	// Populate whatsmeow's own LID and Contact stores.
	if err := c.cli.Store.LIDs.PutLIDMapping(ctx, lid, pn); err != nil {
		t.Fatalf("PutLIDMapping: %v", err)
	}
	if err := c.cli.Store.Contacts.PutContactName(ctx, pn, "Giulia", "Giulia Bianchi"); err != nil {
		t.Fatalf("PutContactName: %v", err)
	}

	if gotLID := c.Status().LID; gotLID != selfLID.String() {
		t.Fatalf("Status().LID = %q, want %q", gotLID, selfLID.String())
	}

	// Pre-existing message stored with raw LID sender_name and @<own-lid> mention.
	groupJID := "120363000000000001@g.us"
	if err := st.UpsertMessage(store.Message{
		ID:         "old1",
		ChatJID:    groupJID,
		SenderJID:  lid.String(),
		SenderName: lid.String(),
		Timestamp:  1000,
		Text:       "hey @54554724950051",
	}, nil, false); err != nil {
		t.Fatalf("UpsertMessage: %v", err)
	}

	// Syncing from whatsmeow should populate contacts + lid_map and backfill old1.
	c.syncContactsFromWhatsmeow()

	msgs, err := st.ListMessages(groupJID, 10, 0, 0, false)
	if err != nil || len(msgs) != 1 {
		t.Fatalf("ListMessages: err=%v len=%d", err, len(msgs))
	}
	if msgs[0].SenderName != "Giulia Bianchi" {
		t.Fatalf("expected backfilled SenderName %q, got %q", "Giulia Bianchi", msgs[0].SenderName)
	}
	if msgs[0].Text != "hey @Me" {
		t.Fatalf("expected resolved mention %q, got %q", "hey @Me", msgs[0].Text)
	}

	// Direct resolveSenderName with another LID + SenderAlt should record mapping and use PushName.
	lid2 := types.NewJID("999888777666", types.HiddenUserServer)
	pn2 := types.NewJID("393449998877", types.DefaultUserServer)
	got := c.resolveSenderName(ctx, lid2, pn2, "Luca", false)
	if got != "Luca" {
		t.Fatalf("resolveSenderName = %q, want %q", got, "Luca")
	}
	if st.ResolveName(lid2.String()) != "Luca" {
		t.Fatalf("expected lid2 to resolve to Luca in store, got %q", st.ResolveName(lid2.String()))
	}
}

func TestIngestHistorySyncLIDMappings(t *testing.T) {
	ctx := context.Background()
	dir := t.TempDir()

	st, err := store.Open(filepath.Join(dir, "messages.db"))
	if err != nil {
		t.Fatalf("store.Open: %v", err)
	}
	defer st.Close()

	c, err := New(ctx, filepath.Join(dir, "whatsmeow.db"), st)
	if err != nil {
		t.Fatalf("wa.New: %v", err)
	}
	defer c.Close()

	// Save a dummy device so sqlstore attaches real Contacts and LIDs stores.
	selfJID := types.NewJID("393000000000", types.DefaultUserServer)
	selfLID := types.NewJID("54554724950051", types.HiddenUserServer)
	c.cli.Store.ID = &selfJID
	c.cli.Store.LID = selfLID
	c.cli.Store.Account = &waAdv.ADVSignedDeviceIdentity{
		Details:             []byte{1},
		AccountSignatureKey: make([]byte, 32),
		AccountSignature:    make([]byte, 64),
		DeviceSignature:     make([]byte, 64),
	}
	if err := c.cli.Store.Save(ctx); err != nil {
		t.Fatalf("Store.Save: %v", err)
	}
	dev, err := c.container.GetFirstDevice(ctx)
	if err != nil {
		t.Fatalf("GetFirstDevice: %v", err)
	}
	c.cli.Store = dev

	groupJID := "120363000000000002@g.us"
	lid := "555111222333@lid"
	pn := "393201112233@s.whatsapp.net"

	evt := &events.HistorySync{
		Data: &waHistorySync.HistorySync{
			PhoneNumberToLidMappings: []*waHistorySync.PhoneNumberToLIDMapping{
				{PnJID: proto.String(pn), LidJID: proto.String(lid)},
			},
			Pushnames: []*waHistorySync.Pushname{
				{ID: proto.String(pn), Pushname: proto.String("Chiara")},
			},
			Conversations: []*waHistorySync.Conversation{
				{
					ID:   proto.String(groupJID),
					Name: proto.String("Weekend Trip"),
					Messages: []*waHistorySync.HistorySyncMsg{
						{
							Message: &waWeb.WebMessageInfo{
								Key: &waCommon.MessageKey{
									ID:          proto.String("h1"),
									FromMe:      proto.Bool(false),
									Participant: proto.String(lid),
								},
								MessageTimestamp: proto.Uint64(1700000000),
								Message: &waE2E.Message{
									Conversation: proto.String("See you at 8!"),
								},
							},
						},
					},
				},
			},
		},
	}

	c.ingestHistorySync(evt)

	msgs, err := st.ListMessages(groupJID, 10, 0, 0, false)
	if err != nil || len(msgs) != 1 {
		t.Fatalf("ListMessages: err=%v len=%d", err, len(msgs))
	}
	if msgs[0].SenderName != "Chiara" {
		t.Fatalf("expected SenderName %q, got %q", "Chiara", msgs[0].SenderName)
	}
}
