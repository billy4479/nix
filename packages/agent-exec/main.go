package main

import (
	"context"
	"errors"
	"flag"
	"fmt"
	"log"
	"net"
	"os"
	"os/signal"
	"strings"
	"sync"
	"syscall"
)

func usage() {
	fmt.Fprint(os.Stderr, `Usage:
  agent-exec [--reason "why"] [--socket PATH] <container> <command> [args...]
  agent-exec serve [--socket PATH] [--gate-socket PATH] [--exec-bin PATH] [--allowed-containers LIST]

Runs <command> inside a serverone container after Telegram approval.
If no lease is active for <container>, blocks waiting for Telegram approval
(Approve once, Approve 5m, Approve 15m, or Deny).
`)
}

func main() {
	if len(os.Args) < 2 {
		usage()
		os.Exit(2)
	}
	if os.Args[1] == "-h" || os.Args[1] == "--help" {
		usage()
		os.Exit(0)
	}
	if os.Args[1] == "serve" {
		runServe(os.Args[2:])
		return
	}

	socketPath := os.Getenv("AGENT_EXEC_SOCKET")
	if socketPath == "" {
		socketPath = defaultControlSocket
	}
	var reason string

	// Parse leading flags manually so flags after <container> <command> are passed
	// untouched to the container command.
	args := os.Args[1:]
	for len(args) > 0 {
		switch {
		case args[0] == "--":
			args = args[1:]
			goto doneFlags
		case args[0] == "--reason":
			if len(args) < 2 {
				fmt.Fprintln(os.Stderr, "agent-exec: --reason requires a value")
				usage()
				os.Exit(2)
			}
			reason = args[1]
			args = args[2:]
		case strings.HasPrefix(args[0], "--reason="):
			reason = strings.TrimPrefix(args[0], "--reason=")
			args = args[1:]
		case args[0] == "--socket":
			if len(args) < 2 {
				fmt.Fprintln(os.Stderr, "agent-exec: --socket requires a value")
				usage()
				os.Exit(2)
			}
			socketPath = args[1]
			args = args[2:]
		case strings.HasPrefix(args[0], "--socket="):
			socketPath = strings.TrimPrefix(args[0], "--socket=")
			args = args[1:]
		case strings.HasPrefix(args[0], "-"):
			fmt.Fprintf(os.Stderr, "agent-exec: unknown flag %q\n", args[0])
			usage()
			os.Exit(2)
		default:
			goto doneFlags
		}
	}

doneFlags:
	if len(args) < 2 {
		usage()
		os.Exit(2)
	}
	os.Exit(runClient(socketPath, reason, args[0], args[1:]))
}

func runServe(args []string) {
	fs := flag.NewFlagSet("agent-exec serve", flag.ExitOnError)
	socketPath := fs.String("socket", defaultControlSocket, "Control Unix socket path (ignored if systemd socket activated)")
	gateSocket := fs.String("gate-socket", "/run/telegram-gate/agent-exec/gate.sock", "telegram-gate Unix socket path")
	execBin := fs.String("exec-bin", "/run/current-system/sw/bin/exec-in-container", "Path to exec-in-container binary")
	allowedCSV := fs.String("allowed-containers", "", "Comma-separated list of allowed container names")
	_ = fs.Parse(args)

	allowed := make(map[string]struct{})
	for _, name := range strings.Split(*allowedCSV, ",") {
		name = strings.TrimSpace(name)
		if name != "" {
			allowed[name] = struct{}{}
		}
	}

	ln, err := systemdListener()
	if err != nil {
		log.Fatalf("agent-exec: systemd socket: %v", err)
	}
	if ln == nil {
		_ = os.Remove(*socketPath)
		ln, err = net.Listen("unix", *socketPath)
		if err != nil {
			log.Fatalf("agent-exec: listen %s: %v", *socketPath, err)
		}
	}
	defer ln.Close()

	srv := &Server{
		execBin:           *execBin,
		allowedContainers: allowed,
		leases: NewLeaseManager(LeaseConfig{
			Gate: newGateClient(*gateSocket, ""),
		}),
	}

	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGINT, syscall.SIGTERM)
	defer stop()

	go func() {
		<-ctx.Done()
		_ = ln.Close()
	}()

	log.Printf("agent-exec: listening on %s (gate=%s)", ln.Addr(), *gateSocket)
	var wg sync.WaitGroup
	for {
		conn, err := ln.Accept()
		if err != nil {
			if ctx.Err() != nil || errors.Is(err, net.ErrClosed) {
				break
			}
			log.Printf("agent-exec: accept error: %v", err)
			continue
		}
		wg.Add(1)
		go func(c net.Conn) {
			defer wg.Done()
			srv.handleConn(ctx, c)
		}(conn)
	}
	wg.Wait()
}
