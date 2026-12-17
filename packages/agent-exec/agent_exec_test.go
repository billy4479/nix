package main

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"
)

type fakeGate struct {
	mu      sync.Mutex
	nextID  int
	tokens  []string
	actions map[string]chan string
	edits   []string
	sent    []string
}

func newFakeGate() *fakeGate {
	return &fakeGate{actions: make(map[string]chan string)}
}

func (f *fakeGate) handler() http.Handler {
	mux := http.NewServeMux()
	mux.HandleFunc("POST /v1/messages", func(w http.ResponseWriter, r *http.Request) {
		var body struct {
			HTML string `json:"html"`
		}
		_ = json.NewDecoder(r.Body).Decode(&body)
		f.mu.Lock()
		f.nextID++
		tok := fmt.Sprintf("tok-%d", f.nextID)
		f.tokens = append(f.tokens, tok)
		f.sent = append(f.sent, body.HTML)
		f.actions[tok] = make(chan string, 2)
		f.mu.Unlock()
		_ = json.NewEncoder(w).Encode(map[string]any{"token": tok, "message_id": f.nextID})
	})
	mux.HandleFunc("POST /v1/messages/{token}/edit", func(w http.ResponseWriter, r *http.Request) {
		var body struct {
			HTML string `json:"html"`
		}
		_ = json.NewDecoder(r.Body).Decode(&body)
		f.mu.Lock()
		f.edits = append(f.edits, body.HTML)
		f.mu.Unlock()
		_ = json.NewEncoder(w).Encode(map[string]bool{"ok": true})
	})
	mux.HandleFunc("GET /v1/messages/{token}/wait", func(w http.ResponseWriter, r *http.Request) {
		tok := r.PathValue("token")
		f.mu.Lock()
		ch := f.actions[tok]
		f.mu.Unlock()
		if ch == nil {
			w.WriteHeader(http.StatusNotFound)
			return
		}
		select {
		case act := <-ch:
			_ = json.NewEncoder(w).Encode(map[string]string{"action": act})
		case <-r.Context().Done():
			w.WriteHeader(http.StatusRequestTimeout)
		}
	})
	return mux
}

func (f *fakeGate) waitToken(t *testing.T, idx int) string {
	t.Helper()
	deadline := time.Now().Add(2 * time.Second)
	for time.Now().Before(deadline) {
		f.mu.Lock()
		if len(f.tokens) > idx {
			tok := f.tokens[idx]
			f.mu.Unlock()
			return tok
		}
		f.mu.Unlock()
		time.Sleep(10 * time.Millisecond)
	}
	t.Fatalf("timed out waiting for token #%d", idx)
	return ""
}

func (f *fakeGate) click(tok, action string) {
	f.mu.Lock()
	ch := f.actions[tok]
	f.mu.Unlock()
	ch <- action
}

type execResult struct {
	stdout string
	stderr string
	code   int
	errMsg string
}

func runTestRequest(t *testing.T, sockPath, container, reason string, args []string, stdin string) execResult {
	t.Helper()
	conn, err := net.Dial("unix", sockPath)
	if err != nil {
		t.Fatalf("dial: %v", err)
	}
	defer conn.Close()

	fw := newFrameWriter(conn)
	if err := fw.writeJSON(frameStart, startRequest{
		Container: container,
		Args:      args,
		Reason:    reason,
	}); err != nil {
		t.Fatalf("write start: %v", err)
	}
	var stdout, stderr bytes.Buffer
	for {
		kind, payload, err := readFrame(conn)
		if err != nil {
			t.Fatalf("readFrame: %v", err)
		}
		switch kind {
		case frameReady:
			if stdin != "" {
				_ = fw.writeFrame(frameStdin, []byte(stdin))
			}
			_ = fw.writeFrame(frameStdinEOF, nil)
		case frameStdout:
			stdout.Write(payload)
		case frameStderr, frameStatus:
			stderr.Write(payload)
		case frameExit:
			var resp exitResponse
			_ = json.Unmarshal(payload, &resp)
			return execResult{
				stdout: stdout.String(),
				stderr: stderr.String(),
				code:   resp.Code,
				errMsg: resp.Error,
			}
		}
	}
}

func TestAgentExecOnceLeaseRevokeAndDeny(t *testing.T) {
	fg := newFakeGate()
	gateSrv := httptest.NewServer(fg.handler())
	defer gateSrv.Close()

	tmp := t.TempDir()
	fakeExec := filepath.Join(tmp, "fake-exec")
	script := `#!/bin/sh
container="$1"
shift
exec "$@"
`
	if err := os.WriteFile(fakeExec, []byte(script), 0o755); err != nil {
		t.Fatal(err)
	}

	sockPath := filepath.Join(tmp, "control.sock")
	ln, err := net.Listen("unix", sockPath)
	if err != nil {
		t.Fatal(err)
	}
	defer ln.Close()

	srv := &Server{
		execBin:           fakeExec,
		allowedContainers: map[string]struct{}{"app": {}},
		leases: NewLeaseManager(LeaseConfig{
			Gate:         newGateClient("", gateSrv.URL),
			RequestTTL:   5 * time.Second,
			DenyCooldown: 30 * time.Second,
		}),
	}

	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	go func() {
		for {
			c, err := ln.Accept()
			if err != nil {
				return
			}
			go srv.handleConn(ctx, c)
		}
	}()

	// 1. Disallowed container is rejected without sending a Telegram prompt.
	res := runTestRequest(t, sockPath, "forbidden", "nope", []string{"echo", "hi"}, "")
	if res.code != 1 || !strings.Contains(res.errMsg, "not allowed") {
		t.Fatalf("disallowed container = %+v", res)
	}
	fg.mu.Lock()
	sentCount := len(fg.sent)
	fg.mu.Unlock()
	if sentCount != 0 {
		t.Fatalf("expected 0 telegram prompts for disallowed container, got %d", sentCount)
	}

	// 2. Approve once: executes command with stdin/stdout, does not create a lease.
	resCh := make(chan execResult, 1)
	go func() {
		resCh <- runTestRequest(t, sockPath, "app", "test once", []string{"cat"}, "hello-stdin")
	}()
	tok0 := fg.waitToken(t, 0)
	fg.click(tok0, "once")
	res = <-resCh
	if res.code != 0 || res.stdout != "hello-stdin" {
		t.Fatalf("once result = %+v", res)
	}

	// 3. Approve 5m: creates lease, second command runs without prompting and updates Telegram message.
	go func() {
		resCh <- runTestRequest(t, sockPath, "app", "debug", []string{"echo", "first"}, "")
	}()
	tok1 := fg.waitToken(t, 1)
	fg.click(tok1, "5m")
	res = <-resCh
	if res.code != 0 || strings.TrimSpace(res.stdout) != "first" {
		t.Fatalf("lease first result = %+v", res)
	}

	res2 := runTestRequest(t, sockPath, "app", "debug", []string{"echo", "second"}, "")
	if res2.code != 0 || strings.TrimSpace(res2.stdout) != "second" {
		t.Fatalf("lease second result = %+v", res2)
	}
	fg.mu.Lock()
	editsJoined := strings.Join(fg.edits, "\n---\n")
	fg.mu.Unlock()
	if !strings.Contains(editsJoined, "echo first") || !strings.Contains(editsJoined, "echo second") {
		t.Fatalf("expected telegram lease edits to list both commands, got:\n%s", editsJoined)
	}

	// 4. Revoke while a command is running kills the in-flight command immediately.
	go func() {
		resCh <- runTestRequest(t, sockPath, "app", "long", []string{"sleep", "30"}, "")
	}()
	time.Sleep(100 * time.Millisecond)
	fg.click(tok1, "revoke")
	select {
	case res = <-resCh:
		if res.code != 137 || !strings.Contains(res.errMsg, "revoked") {
			t.Fatalf("expected revoked kill (137), got %+v", res)
		}
	case <-time.After(3 * time.Second):
		t.Fatal("in-flight command was not killed on revoke")
	}

	// 5. Deny triggers cooldown.
	go func() {
		resCh <- runTestRequest(t, sockPath, "app", "blocked", []string{"echo", "no"}, "")
	}()
	tok2 := fg.waitToken(t, 2)
	fg.click(tok2, "deny")
	res = <-resCh
	if res.code != 77 || !strings.Contains(res.errMsg, "denied") {
		t.Fatalf("expected denied (77), got %+v", res)
	}

	resCooldown := runTestRequest(t, sockPath, "app", "retry", []string{"echo", "no"}, "")
	if resCooldown.code != 77 || !strings.Contains(resCooldown.errMsg, "wait before retrying") {
		t.Fatalf("expected cooldown (77), got %+v", resCooldown)
	}
}
