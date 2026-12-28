//go:build !windows

package main

import (
	"fmt"
	"log"
	"net/netip"
	"os"
	"path/filepath"
	"time"
)

// Not a supported way to use the app: this runs the dashboard against a throwaway hosts file,
// for working on it from Linux or a Mac.
type devPlatform struct{ began time.Time }

func (d devPlatform) uptime() time.Duration                  { return time.Since(d.began) }
func (devPlatform) flushDNS()                                {}
func (devPlatform) trust([]byte) error                       { return nil }
func (devPlatform) trusted([]byte) bool                      { return true }
func (devPlatform) sinkAddress(bool) error                   { return nil }
func (devPlatform) connections() []conn                      { return nil }
func (devPlatform) closeConn(conn) error                     { return nil }
func (devPlatform) pauseQUIC(bool) error                     { return nil }
func (devPlatform) fence([]netip.Addr) error                 { return nil }
func (devPlatform) excludeFromDoH(old, names []string) error { return nil }
func (devPlatform) firefoxOpenSince(time.Time) bool          { return os.Getenv("OLD_FIREFOX") != "" }

func main() {
	dir := filepath.Join(os.TempDir(), "freedom-blocker-dev")
	if len(os.Args) > 1 {
		dir = os.Args[1]
	}
	os.MkdirAll(dir, 0o700)
	e, err := newEngine(dir, filepath.Join(dir, "hosts"), devPlatform{time.Now()})
	if err != nil {
		log.Fatal(err)
	}
	e.sinkHTTP, e.sinkHTTPS = "127.0.0.1:7380", "127.0.0.1:7443"
	fmt.Printf("http://localhost:%d/\n", e.st.Port)
	log.Fatal(e.run(nil))
}
