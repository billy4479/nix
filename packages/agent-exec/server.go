package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"net"
	"os"
	"os/exec"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
)

type Server struct {
	execBin           string
	allowedContainers map[string]struct{}
	leases            *LeaseManager
}

func (s *Server) isAllowed(container string) bool {
	_, ok := s.allowedContainers[container]
	return ok
}

func (s *Server) handleConn(parentCtx context.Context, conn net.Conn) {
	defer conn.Close()

	kind, payload, err := readFrame(conn)
	if err != nil {
		return
	}
	fw := newFrameWriter(conn)
	if kind != frameStart {
		_ = fw.writeJSON(frameExit, exitResponse{Code: 2, Error: "expected start frame"})
		return
	}
	var req startRequest
	if err := json.Unmarshal(payload, &req); err != nil {
		_ = fw.writeJSON(frameExit, exitResponse{Code: 2, Error: "invalid start request"})
		return
	}
	if req.Container == "" || len(req.Args) == 0 {
		_ = fw.writeJSON(frameExit, exitResponse{Code: 2, Error: "container and command are required"})
		return
	}
	if !s.isAllowed(req.Container) {
		_ = fw.writeJSON(frameExit, exitResponse{
			Code:  1,
			Error: fmt.Sprintf("container %q is not allowed", req.Container),
		})
		return
	}

	ctx, cancel := context.WithCancel(parentCtx)
	defer cancel()

	// Continuously read frames from conn so client disconnect cancels ctx
	// even while waiting for Telegram approval or when the child ignores stdin.
	stdinR, stdinW := io.Pipe()
	stdinCh := make(chan []byte, 32)
	var ready atomic.Bool

	go func() {
		defer stdinW.Close()
		for {
			select {
			case p, ok := <-stdinCh:
				if !ok {
					return
				}
				if _, err := stdinW.Write(p); err != nil {
					return
				}
			case <-ctx.Done():
				return
			}
		}
	}()

	go func() {
		stdinClosed := false
		closeStdin := func() {
			if !stdinClosed {
				stdinClosed = true
				close(stdinCh)
			}
		}
		defer closeStdin()
		for {
			k, p, err := readFrame(conn)
			if err != nil {
				cancel()
				return
			}
			if !ready.Load() {
				cancel()
				return
			}
			switch k {
			case frameStdin:
				if !stdinClosed && len(p) > 0 {
					select {
					case stdinCh <- p:
					case <-ctx.Done():
						return
					}
				}
			case frameStdinEOF:
				closeStdin()
			default:
				cancel()
				return
			}
		}
	}()

	cmdDisplay := formatCommand(req.Args)
	grant, err := s.leases.EnsureApproved(ctx, req.Container, cmdDisplay, req.Reason, func() {
		_ = fw.writeFrame(frameStatus, []byte("agent-exec: waiting for Telegram approval...\n"))
	})
	if err != nil {
		_ = stdinR.Close()
		log.Printf("denied container=%s cmd=%q reason=%q err=%v", req.Container, cmdDisplay, req.Reason, err)
		_ = fw.writeJSON(frameExit, exitResponse{Code: 77, Error: err.Error()})
		return
	}

	ready.Store(true)
	if err := fw.writeFrame(frameReady, nil); err != nil {
		_ = stdinR.Close()
		return
	}

	execArgs := make([]string, 0, len(req.Args)+1)
	execArgs = append(execArgs, req.Container)
	execArgs = append(execArgs, req.Args...)

	cg := createProcCgroup()
	defer cg.cleanup()

	cmd := exec.Command(s.execBin, execArgs...)
	attr := &syscall.SysProcAttr{Setpgid: true}
	if cg != nil {
		attr.UseCgroupFD = true
		attr.CgroupFD = int(cg.fd.Fd())
	}
	cmd.SysProcAttr = attr
	cmd.Stdin = stdinR
	cmd.Stdout = &streamFrameWriter{fw: fw, kind: frameStdout}
	cmd.Stderr = &streamFrameWriter{fw: fw, kind: frameStderr}

	var procMu sync.Mutex
	var exited bool
	var killedByRevoke atomic.Bool
	killProcess := func(fromRevoke bool) {
		procMu.Lock()
		defer procMu.Unlock()
		if exited {
			return
		}
		if fromRevoke {
			killedByRevoke.Store(true)
		}
		if cg != nil {
			cg.kill()
		}
		if cmd.Process != nil {
			_ = syscall.Kill(-cmd.Process.Pid, syscall.SIGKILL)
		}
	}

	if err := cmd.Start(); err != nil {
		cg.closeFD()
		_ = stdinR.Close()
		log.Printf("start failed container=%s cmd=%q err=%v", req.Container, cmdDisplay, err)
		_ = fw.writeJSON(frameExit, exitResponse{Code: 126, Error: fmt.Sprintf("failed to start %s: %v", s.execBin, err)})
		return
	}
	cg.closeFD()

	procID, err := s.leases.RegisterProc(req.Container, grant, func() {
		killProcess(true)
	})
	if err != nil {
		killProcess(true)
		_ = cmd.Wait()
		_ = stdinR.Close()
		_ = fw.writeJSON(frameExit, exitResponse{Code: 77, Error: err.Error()})
		return
	}

	// Kill child if client disconnects or server shuts down.
	done := make(chan struct{})
	go func() {
		select {
		case <-ctx.Done():
			killProcess(false)
		case <-done:
		}
	}()

	waitErr := cmd.Wait()
	procMu.Lock()
	exited = true
	procMu.Unlock()
	s.leases.UnregisterProc(req.Container, procID)
	close(done)
	_ = stdinR.Close()

	code := 0
	errMsg := ""
	if killedByRevoke.Load() {
		code = 137
		errMsg = "terminated: container exec lease revoked"
	} else if waitErr != nil {
		var exitErr *exec.ExitError
		if errors.As(waitErr, &exitErr) {
			code = exitErr.ExitCode()
			if code < 0 {
				if ws, ok := exitErr.Sys().(syscall.WaitStatus); ok && ws.Signaled() {
					code = 128 + int(ws.Signal())
				} else {
					code = 128
				}
			}
		} else {
			code = 1
			errMsg = waitErr.Error()
		}
	}

	log.Printf("exec container=%s leased=%v exit=%d cmd=%q reason=%q", req.Container, grant.leased, code, cmdDisplay, req.Reason)
	_ = fw.writeJSON(frameExit, exitResponse{Code: code, Error: errMsg})
}

type streamFrameWriter struct {
	fw   *frameWriter
	kind byte
}

func (w *streamFrameWriter) Write(p []byte) (int, error) {
	total := 0
	for len(p) > 0 {
		chunk := p
		if len(chunk) > 32*1024 {
			chunk = p[:32*1024]
		}
		if err := w.fw.writeFrame(w.kind, chunk); err != nil {
			return total, err
		}
		total += len(chunk)
		p = p[len(chunk):]
	}
	return total, nil
}

func formatCommand(args []string) string {
	parts := make([]string, len(args))
	for i, arg := range args {
		if arg == "" || strings.ContainsAny(arg, " \t\n'\"\\$`") {
			parts[i] = strconv.Quote(arg)
		} else {
			parts[i] = arg
		}
	}
	return strings.Join(parts, " ")
}

func systemdListener() (net.Listener, error) {
	pidStr := os.Getenv("LISTEN_PID")
	fdsStr := os.Getenv("LISTEN_FDS")
	if pidStr == "" || fdsStr == "" {
		return nil, nil
	}
	pid, err := strconv.Atoi(pidStr)
	if err != nil || pid != os.Getpid() {
		return nil, nil
	}
	nfds, err := strconv.Atoi(fdsStr)
	if err != nil || nfds <= 0 {
		return nil, nil
	}
	f := os.NewFile(uintptr(3), "agent-exec")
	ln, err := net.FileListener(f)
	_ = f.Close()
	return ln, err
}
