package main

import (
	"context"
	"log"
	"net/http"
	"os"
	"os/signal"
	"path/filepath"
	"strings"
	"syscall"
	"time"

	"wa-reader/internal/gate"
	"wa-reader/internal/server"
	"wa-reader/internal/store"
	"wa-reader/internal/wa"
)

func main() {
	listenAddr := envOr("WA_READER_LISTEN", ":4480")
	dataDir := envOr("WA_READER_DATA_DIR", "/data")
	adminProxyIPs := strings.Split(envOr("WA_READER_ADMIN_PROXY_IPS", "10.0.1.6"), ",")
	tgToken := strings.TrimSpace(os.Getenv("TELEGRAM_BOT_TOKEN"))
	tgChatID := strings.TrimSpace(os.Getenv("TELEGRAM_CHAT_ID"))

	if err := os.MkdirAll(dataDir, 0o700); err != nil {
		log.Fatalf("create data dir %s: %v", dataDir, err)
	}

	st, err := store.Open(filepath.Join(dataDir, "messages.db"))
	if err != nil {
		log.Fatalf("open messages store: %v", err)
	}
	defer st.Close()

	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGINT, syscall.SIGTERM)
	defer stop()

	waClient, err := wa.New(ctx, filepath.Join(dataDir, "whatsmeow.db"), st)
	if err != nil {
		log.Fatalf("init whatsapp client: %v", err)
	}
	defer waClient.Close()
	waClient.Start(ctx)

	g := gate.New(gate.Config{
		BotToken: tgToken,
		ChatID:   tgChatID,
		Audit:    st.AddAudit,
	})
	go g.RunPoller(ctx)

	srv := server.New(st, g, waClient, adminProxyIPs)
	httpSrv := &http.Server{
		Addr:              listenAddr,
		Handler:           srv.Handler(),
		ReadHeaderTimeout: 10 * time.Second,
	}

	go func() {
		<-ctx.Done()
		shutCtx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer cancel()
		_ = httpSrv.Shutdown(shutCtx)
	}()

	log.Printf("wa-reader-server listening on %s (data=%s, telegram=%v)", listenAddr, dataDir, tgToken != "" && tgChatID != "")
	if err := httpSrv.ListenAndServe(); err != nil && err != http.ErrServerClosed {
		log.Fatalf("http server error: %v", err)
	}
}

func envOr(key, def string) string {
	if v := strings.TrimSpace(os.Getenv(key)); v != "" {
		return v
	}
	return def
}
