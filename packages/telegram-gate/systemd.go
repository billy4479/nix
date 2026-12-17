package main

import (
	"fmt"
	"net"
	"os"
	"strconv"
	"strings"
)

type namedListener struct {
	name     string
	listener net.Listener
}

func systemdListeners() ([]namedListener, error) {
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
	names := strings.Split(os.Getenv("LISTEN_FDNAMES"), ":")
	out := make([]namedListener, 0, nfds)
	for i := 0; i < nfds; i++ {
		fd := uintptr(3 + i)
		name := fmt.Sprintf("fd-%d", i)
		if i < len(names) && names[i] != "" {
			name = names[i]
		}
		f := os.NewFile(fd, name)
		ln, err := net.FileListener(f)
		_ = f.Close()
		if err != nil {
			for _, existing := range out {
				_ = existing.listener.Close()
			}
			return nil, fmt.Errorf("systemd listener %q (fd %d): %w", name, fd, err)
		}
		out = append(out, namedListener{name: name, listener: ln})
	}
	return out, nil
}
