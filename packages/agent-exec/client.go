package main

import (
	"encoding/json"
	"fmt"
	"io"
	"net"
	"os"
	"strings"
)

const defaultControlSocket = "/run/agent-exec/control.sock"

func runClient(socketPath, reason, container string, cmdArgs []string) int {
	conn, err := net.Dial("unix", socketPath)
	if err != nil {
		fmt.Fprintf(os.Stderr, "agent-exec: failed to connect to %s: %v\n", socketPath, err)
		return 1
	}
	defer conn.Close()

	fw := newFrameWriter(conn)
	if err := fw.writeJSON(frameStart, startRequest{
		Container: container,
		Args:      cmdArgs,
		Reason:    reason,
	}); err != nil {
		fmt.Fprintf(os.Stderr, "agent-exec: send request: %v\n", err)
		return 1
	}

	stdinStarted := false
	for {
		kind, payload, err := readFrame(conn)
		if err != nil {
			if err == io.EOF {
				fmt.Fprintln(os.Stderr, "agent-exec: connection closed unexpectedly")
				return 1
			}
			fmt.Fprintf(os.Stderr, "agent-exec: read error: %v\n", err)
			return 1
		}
		switch kind {
		case frameReady:
			if !stdinStarted {
				stdinStarted = true
				go func() {
					buf := make([]byte, 32*1024)
					for {
						n, err := os.Stdin.Read(buf)
						if n > 0 {
							if werr := fw.writeFrame(frameStdin, buf[:n]); werr != nil {
								return
							}
						}
						if err != nil {
							_ = fw.writeFrame(frameStdinEOF, nil)
							return
						}
					}
				}()
			}
		case frameStatus:
			_, _ = os.Stderr.Write(payload)
		case frameStdout:
			_, _ = os.Stdout.Write(payload)
		case frameStderr:
			_, _ = os.Stderr.Write(payload)
		case frameExit:
			var resp exitResponse
			if err := json.Unmarshal(payload, &resp); err != nil {
				fmt.Fprintf(os.Stderr, "agent-exec: invalid exit response: %v\n", err)
				return 1
			}
			if strings.TrimSpace(resp.Error) != "" {
				fmt.Fprintf(os.Stderr, "agent-exec: %s\n", resp.Error)
			}
			return resp.Code
		}
	}
}
