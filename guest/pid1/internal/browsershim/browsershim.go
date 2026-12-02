// Package browsershim lets guest CLIs "open a browser" on the iOS host. Login commands (claude,
// codex, agy, …) call $BROWSER / xdg-open with the authorization URL; the shim appends
// "<session id>\t<url>" to QueueFile and PID 1 forwards each line to the host as guest.open_url,
// where MobileCode shows it in its login sheet and opens it in the system authentication browser.
package browsershim

import (
	"bufio"
	"context"
	"io"
	"os"
	"path/filepath"
	"strings"
	"time"
)

const (
	ShimPath  = "/usr/local/bin/mobilecode-open"
	QueueFile = "/run/mobilecode/open-url"
)

// Aliases are the commands Linux CLIs try when they want a browser.
var Aliases = []string{"xdg-open", "x-www-browser", "www-browser", "sensible-browser"}

const script = `#!/bin/sh
# Installed by mobilecode-init: forwards URLs to the MobileCode iOS app instead of a desktop browser.
for arg in "$@"; do
  case "$arg" in
    http://*|https://*) url="$arg" ;;
  esac
done
[ -n "$url" ] || exit 1
mkdir -p /run/mobilecode
printf '%s\t%s\n' "${MOBILECODE_SESSION_ID:-}" "$url" >> ` + QueueFile + `
exit 0
`

// Install writes the shim and its aliases (idempotent) and points $BROWSER at it.
func Install() error {
	if err := os.MkdirAll(filepath.Dir(ShimPath), 0o755); err != nil {
		return err
	}
	if err := os.WriteFile(ShimPath, []byte(script), 0o755); err != nil {
		return err
	}
	for _, a := range Aliases {
		p := filepath.Join(filepath.Dir(ShimPath), a)
		if _, err := os.Lstat(p); os.IsNotExist(err) {
			_ = os.Symlink(ShimPath, p)
		}
	}
	_ = os.MkdirAll(filepath.Dir(QueueFile), 0o755)
	os.Setenv("BROWSER", ShimPath)
	return nil
}

// Request is one URL a guest process asked to open.
type Request struct {
	SessionID string
	URL       string
}

// ParseLines decodes queue lines; partial trailing lines are left for the next read.
func ParseLines(buf string) (reqs []Request, rest string) {
	for {
		i := strings.IndexByte(buf, '\n')
		if i < 0 {
			return reqs, buf
		}
		line := strings.TrimSpace(buf[:i])
		buf = buf[i+1:]
		if line == "" {
			continue
		}
		sid, url, ok := strings.Cut(line, "\t")
		if !ok {
			sid, url = "", line
		}
		if strings.HasPrefix(url, "http://") || strings.HasPrefix(url, "https://") {
			reqs = append(reqs, Request{SessionID: sid, URL: url})
		}
	}
}

// Watch polls QueueFile and calls emit for every new request until ctx ends.
func Watch(ctx context.Context, interval time.Duration, emit func(Request)) {
	var offset int64
	var pending string
	t := time.NewTicker(interval)
	defer t.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case <-t.C:
		}
		f, err := os.Open(QueueFile)
		if err != nil {
			continue
		}
		if st, err := f.Stat(); err == nil && st.Size() < offset {
			offset, pending = 0, "" // truncated
		}
		if _, err := f.Seek(offset, io.SeekStart); err == nil {
			r := bufio.NewReader(f)
			b, _ := io.ReadAll(r)
			offset += int64(len(b))
			var reqs []Request
			reqs, pending = ParseLines(pending + string(b))
			for _, q := range reqs {
				emit(q)
			}
		}
		f.Close()
	}
}
