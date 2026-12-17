package main

import (
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"sync/atomic"
	"syscall"
)

var cgroupSeq atomic.Uint64

type procCgroup struct {
	dir string
	fd  *os.File
}

// createProcCgroup creates a per-invocation cgroup v2 directory under the
// current process's delegated cgroup so Revoke/disconnect can atomically kill
// all descendants via cgroup.kill (even across setsid/setpgid/double-fork).
// Returns (nil, nil) if cgroup v2 delegation is unavailable (e.g. unit tests).
func createProcCgroup() *procCgroup {
	raw, err := os.ReadFile("/proc/self/cgroup")
	if err != nil {
		return nil
	}
	var rel string
	for _, line := range strings.Split(strings.TrimSpace(string(raw)), "\n") {
		if strings.HasPrefix(line, "0::") {
			rel = strings.TrimPrefix(line, "0::")
			break
		}
	}
	if rel == "" {
		return nil
	}
	parent := filepath.Join("/sys/fs/cgroup", strings.TrimPrefix(rel, "/"))
	dir := filepath.Join(parent, fmt.Sprintf("exec-%d-%d", os.Getpid(), cgroupSeq.Add(1)))
	if err := os.Mkdir(dir, 0o700); err != nil {
		return nil
	}
	fd, err := os.OpenFile(dir, syscall.O_RDONLY|syscall.O_DIRECTORY|syscall.O_CLOEXEC, 0)
	if err != nil {
		_ = os.Remove(dir)
		return nil
	}
	return &procCgroup{dir: dir, fd: fd}
}

func (c *procCgroup) closeFD() {
	if c != nil && c.fd != nil {
		_ = c.fd.Close()
		c.fd = nil
	}
}

func (c *procCgroup) kill() {
	if c == nil {
		return
	}
	_ = os.WriteFile(filepath.Join(c.dir, "cgroup.kill"), []byte("1"), 0)
}

func (c *procCgroup) cleanup() {
	if c == nil {
		return
	}
	c.closeFD()
	_ = os.Remove(c.dir)
}
