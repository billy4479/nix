package main

import (
	"context"
	"errors"
	"flag"
	"fmt"
	"log"
	"net"
	"net/http"
	"os"
	"os/signal"
	"path/filepath"
	"strings"
	"sync"
	"syscall"
	"time"
)

type socketSpecList []string

func (s *socketSpecList) String() string { return strings.Join(*s, ",") }
func (s *socketSpecList) Set(v string) error {
	*s = append(*s, v)
	return nil
}

func readSecret(envVar, credName string) string {
	if v := strings.TrimSpace(os.Getenv(envVar)); v != "" {
		return v
	}
	if p := strings.TrimSpace(os.Getenv(envVar + "_FILE")); p != "" {
		if raw, err := os.ReadFile(p); err == nil {
			return strings.TrimSpace(string(raw))
		}
	}
	if dir := strings.TrimSpace(os.Getenv("CREDENTIALS_DIRECTORY")); dir != "" && credName != "" {
		if raw, err := os.ReadFile(filepath.Join(dir, credName)); err == nil {
			return strings.TrimSpace(string(raw))
		}
	}
	return ""
}

func main() {
	var sockets socketSpecList
	var apiBase string
	flag.Var(&sockets, "socket", "Expose client socket as name=path (repeatable)")
	flag.StringVar(&apiBase, "api-base", "", "Override Telegram API base URL")
	flag.Parse()

	token := readSecret("TELEGRAM_BOT_TOKEN", "telegram-bot-token")
	chatID := readSecret("TELEGRAM_CHAT_ID", "telegram-bot-chat-id")
	if token == "" || chatID == "" {
		log.Fatal("telegram-gate: TELEGRAM_BOT_TOKEN and TELEGRAM_CHAT_ID are required")
	}

	tg, err := newTelegramClient(token, chatID, apiBase)
	if err != nil {
		log.Fatalf("telegram-gate: %v", err)
	}

	listeners, err := systemdListeners()
	if err != nil {
		log.Fatalf("telegram-gate: %v", err)
	}

	for _, spec := range sockets {
		name, path, ok := strings.Cut(spec, "=")
		if !ok || name == "" || path == "" {
			log.Fatalf("telegram-gate: invalid --socket %q (want name=path)", spec)
		}
		_ = os.Remove(path)
		ln, err := net.Listen("unix", path)
		if err != nil {
			log.Fatalf("telegram-gate: listen %s: %v", path, err)
		}
		listeners = append(listeners, namedListener{name: name, listener: ln})
	}

	if len(listeners) == 0 {
		log.Fatal("telegram-gate: no sockets configured (use systemd socket activation or --socket)")
	}

	broker := NewBroker(tg)
	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGINT, syscall.SIGTERM)
	defer stop()

	go broker.RunPoller(ctx)

	servers := make([]*http.Server, 0, len(listeners))
	var wg sync.WaitGroup
	for _, nl := range listeners {
		srv := &http.Server{
			Handler:           newClientHandler(broker, nl.name),
			ReadHeaderTimeout: 10 * time.Second,
			BaseContext: func(net.Listener) context.Context {
				return ctx
			},
		}
		servers = append(servers, srv)
		wg.Add(1)
		go func(nl namedListener, srv *http.Server) {
			defer wg.Done()
			log.Printf("telegram-gate: serving client %q on %s", nl.name, nl.listener.Addr())
			if err := srv.Serve(nl.listener); err != nil && !errors.Is(err, http.ErrServerClosed) {
				log.Printf("telegram-gate: server %q error: %v", nl.name, err)
				stop()
			}
		}(nl, srv)
	}

	<-ctx.Done()
	shutdownCtx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	for _, srv := range servers {
		_ = srv.Shutdown(shutdownCtx)
	}
	wg.Wait()
	fmt.Fprintln(os.Stderr, "telegram-gate: stopped")
}
