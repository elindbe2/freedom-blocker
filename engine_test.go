package main

import (
	"bytes"
	"crypto/tls"
	"crypto/x509"
	"encoding/json"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"net/netip"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"
)

type fakeOS struct {
	up      time.Duration
	ca      []byte
	flushes int
	sink    bool
	mu      sync.Mutex
	conns   []conn
	quic    bool // paused
	fenced  []netip.Addr
	noDoH   []string
	ffStart time.Time
}

func (f *fakeOS) excludeFromDoH(old, names []string) error { f.noDoH = names; return nil }
func (f *fakeOS) firefoxOpenSince(t time.Time) bool {
	return !f.ffStart.IsZero() && f.ffStart.Before(t)
}

func (f *fakeOS) fence(a []netip.Addr) error { f.fenced = a; return nil }

func (f *fakeOS) pauseQUIC(on bool) error { f.quic = on; return nil }
func (f *fakeOS) connections() []conn {
	f.mu.Lock()
	defer f.mu.Unlock()
	return slices.Clone(f.conns)
}
func (f *fakeOS) closeConn(c conn) error {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.conns = slices.DeleteFunc(f.conns, func(x conn) bool { return x == c })
	return nil
}

func (f *fakeOS) uptime() time.Duration { return f.up }
func (f *fakeOS) flushDNS()             { f.flushes++ }
func (f *fakeOS) trust(ca []byte) error { f.ca = ca; return nil }
func (f *fakeOS) sinkAddress(on bool) error {
	f.sink = on
	return nil
}
func (f *fakeOS) trusted(ca []byte) bool {
	return f.ca != nil && bytes.Equal(ca, f.ca)
}

type rig struct {
	*testing.T
	*Engine
	os    *fakeOS
	clock time.Time
}

const original = "# Copyright (c) Microsoft\r\n127.0.0.1 my-dev-box\r\n"

func newRig(t *testing.T) *rig {
	r := &rig{T: t, os: &fakeOS{up: 10 * time.Minute}, clock: time.Now()}
	dir := t.TempDir()
	os.WriteFile(filepath.Join(dir, "hosts"), []byte(original), 0o644)
	r.load(dir)
	return r
}

func (r *rig) load(dir string) {
	e, err := newEngine(dir, filepath.Join(dir, "hosts"), r.os)
	if err != nil {
		r.Fatal(err)
	}
	e.now = func() time.Time { return r.clock }
	e.sinkHTTP, e.sinkHTTPS = "127.0.0.1:0", "127.0.0.1:0"
	e.lookup = func([]string) map[netip.Addr]bool {
		return map[netip.Addr]bool{netip.MustParseAddr("142.250.9.9"): true}
	}
	e.serves = func(ip netip.Addr, sites []string) bool {
		return ip.String() == "142.250.1.1" && sites[0] == "youtube.com"
	}
	r.Engine = e
	r.Cleanup(func() { e.mu.Lock(); e.closeSink(); e.mu.Unlock() })
}

// These take the lock the way the dashboard does.
func (r *rig) locked(f func() error) error {
	r.mu.Lock()
	defer r.mu.Unlock()
	return f()
}
func (r *rig) start(m int, lock bool) error {
	return r.locked(func() error { return r.Engine.start(m, lock) })
}
func (r *rig) stop() error { return r.locked(r.Engine.stop) }

func (r *rig) pass(d time.Duration) { r.os.up += d; r.clock = r.clock.Add(d); r.tick() }
func (r *rig) hosts() string        { b, _ := os.ReadFile(r.hostsPath); return string(b) }
func (r *rig) must(err error) {
	r.Helper()
	if err != nil {
		r.Fatal(err)
	}
}
func (r *rig) fails(err error, want string) {
	r.Helper()
	if err == nil || !strings.Contains(err.Error(), want) {
		r.Fatalf("got error %v, want one containing %q", err, want)
	}
}
func (r *rig) wantBlocked(yes bool) {
	r.Helper()
	if got := strings.Contains(r.hosts(), " www.youtube.com\r\n"); got != yes {
		r.Fatalf("youtube blocked = %v, want %v\n%s", got, yes, r.hosts())
	}
}

func TestBlockRunsAndRestoresHostsExactly(t *testing.T) {
	r := newRig(t)
	r.must(r.start(30, false))
	r.tick()
	r.wantBlocked(true)
	if !strings.HasPrefix(r.hosts(), original) || !strings.Contains(r.hosts(), sinkIP+" youtu.be\r\n") {
		t.Fatalf("unexpected hosts:\n%s", r.hosts())
	}
	if strings.Contains(r.hosts(), "reddit") || strings.Contains(r.hosts(), "accounts.youtube.com") {
		t.Fatal("blocked something that isn't switched on, or Google sign-in")
	}
	r.pass(29 * time.Minute)
	r.wantBlocked(true)
	r.pass(61 * time.Second)
	if r.hosts() != original {
		t.Fatalf("hosts not restored:\n%q", r.hosts())
	}
	if r.sink == nil {
		t.Fatal("the page should stay up for browsers that haven't noticed yet")
	}
	r.pass(fenceFor + time.Second)
	if r.st.Block != nil || r.sink != nil || r.os.sink || r.os.quic || r.os.flushes != 2 {
		t.Fatalf("not cleaned up: %+v flushes=%d", r.st.Block, r.os.flushes)
	}
}

func TestClockChangesDontEndABlock(t *testing.T) {
	r := newRig(t)
	r.must(r.start(60, true))
	r.clock = r.clock.Add(48 * time.Hour) // turned forward two days
	r.pass(time.Minute)
	r.wantBlocked(true)
	if r.st.Block.Left != 59*time.Minute {
		t.Fatalf("left %v", r.st.Block.Left)
	}
	r.clock = r.clock.Add(-96 * time.Hour) // and back
	r.pass(time.Minute)
	if r.st.Block.Left != 58*time.Minute {
		t.Fatalf("left %v", r.st.Block.Left)
	}
}

func TestRestartCarriesOn(t *testing.T) {
	r := newRig(t)
	r.must(r.start(60, true))
	r.pass(5 * time.Minute)
	// off for 20 minutes, then a fresh boot
	r.closeSink()
	r.clock = r.clock.Add(20 * time.Minute)
	r.os.up = 30 * time.Second
	r.load(r.dir)
	r.tick()
	r.wantBlocked(true)
	if l := r.st.Block.Left.Round(time.Second); l != 35*time.Minute {
		t.Fatalf("left after restart %v, want 35m", l)
	}
	// a clock set back during the restart must not lengthen the block
	r.closeSink()
	r.clock = r.clock.Add(-5 * time.Hour)
	r.os.up = time.Second
	r.load(r.dir)
	r.tick()
	if l := r.st.Block.Left.Round(time.Second); l != 35*time.Minute {
		t.Fatalf("left %v, want 35m", l)
	}
}

func TestLockedMeansLocked(t *testing.T) {
	r := newRig(t)
	r.must(r.start(60, true))
	r.fails(r.stop(), "locked")
	r.fails(r.start(1, false), "already running")
	r.fails(r.extend(-30), "between 1 minute")
	off := defaultSites()
	off[0].On = false
	r.fails(r.setSites(off), "can't be taken off")
	r.fails(r.setSites(nil), "can't be taken off")
	more := defaultSites()
	more[1].On = true
	r.must(r.setSites(append(more, Site{Domain: "https://www.News.com/today", On: true})))
	r.tick()
	if !strings.Contains(r.hosts(), " www.reddit.com\r\n") || !strings.Contains(r.hosts(), " news.com\r\n") {
		t.Fatal("sites added during a block should be blocked")
	}
	r.must(r.extend(15))
	if r.st.Block.Left != 75*time.Minute {
		t.Fatalf("left %v", r.st.Block.Left)
	}
	r.must(r.extend(maxMinutes))
	if r.st.Block.Left != 24*time.Hour {
		t.Fatalf("a block should never pass 24 hours, got %v", r.st.Block.Left)
	}
}

func TestTamperedHostsFileIsPutBack(t *testing.T) {
	r := newRig(t)
	r.must(r.start(60, false))
	r.tick()
	full := r.hosts()
	os.WriteFile(r.hostsPath, []byte(original), 0o644)
	r.tick()
	if r.hosts() != full {
		t.Fatal("section not restored after being deleted")
	}
	os.WriteFile(r.hostsPath, []byte(strings.Replace(full, hostsEnd+"\r\n", "10.0.0.5 printer\r\n", 1)), 0o644)
	r.tick()
	if !strings.Contains(r.hosts(), "10.0.0.5 printer") || strings.Count(r.hosts(), " www.youtube.com\r\n") != 1 {
		t.Fatalf("lost end marker handled badly:\n%s", r.hosts())
	}
	r.must(r.stop())
	r.tick()
	r.wantBlocked(false)
}

func TestFallsBackWhenThePageCantBeShown(t *testing.T) {
	r := newRig(t)
	busy, err := net.Listen("tcp", "127.0.0.1:0")
	r.must(err)
	defer busy.Close()
	r.sinkHTTPS = busy.Addr().String()
	r.must(r.start(60, false))
	r.tick()
	if !strings.Contains(r.hosts(), deadIP+" www.youtube.com") || r.problem == "" {
		t.Fatalf("should still block: %q\n%s", r.problem, r.hosts())
	}
	busy.Close()
	r.pass(61 * time.Second)
	if !strings.Contains(r.hosts(), sinkIP+" www.youtube.com") || r.problem != "" {
		t.Fatalf("should recover: %q", r.problem)
	}
}

func TestCertificateIsLimited(t *testing.T) {
	r := newRig(t)
	r.must(r.prepareCert())
	ca, err := x509.ParseCertificate(r.os.ca)
	r.must(err)
	leaf, err := x509.ParseCertificate(r.cert.Certificate[0])
	r.must(err)
	roots := x509.NewCertPool()
	roots.AddCert(ca)
	for name, ok := range map[string]bool{"www.youtube.com": true, "youtu.be": true, "www.google.com": false, "accounts.youtube.com": false} {
		_, err := leaf.Verify(x509.VerifyOptions{DNSName: name, Roots: roots})
		if (err == nil) != ok {
			t.Errorf("%s: %v", name, err)
		}
	}
	if !ca.PermittedDNSDomainsCritical || !ca.MaxPathLenZero || len(ca.ExcludedIPRanges) != 2 || leaf.IsCA {
		t.Error("the trusted certificate isn't limited the way it should be")
	}
	files, _ := filepath.Glob(filepath.Join(r.dir, "*.pem"))
	for _, f := range files {
		b, _ := os.ReadFile(f)
		if n := strings.Count(string(b), "PRIVATE KEY-----"); n > 2 {
			t.Errorf("%s holds more than the page's own key", f)
		}
	}
	first := r.os.ca
	r.must(r.prepareCert())
	if !bytes.Equal(first, r.os.ca) {
		t.Error("certificate should be reused")
	}
	r.must(r.setSites(append(defaultSites(), Site{Domain: "news.com", On: true})))
	if bytes.Equal(first, r.os.ca) {
		t.Error("a new site needs a new certificate")
	}
	r.must(r.setShowList(false))
	if r.os.ca != nil {
		t.Error("turning it off should remove the certificate")
	}
	if files, _ := filepath.Glob(filepath.Join(r.dir, "*.pem")); len(files) != 0 {
		t.Error("certificate files left behind")
	}
}

func TestBlockPage(t *testing.T) {
	r := newRig(t)
	r.must(r.setThings([]Thing{{Text: `Cook <b>dinner</b>`}, {Text: "Lisp", Link: "claude.ai/x"}}))
	r.must(r.start(45, false))
	srv := httptest.NewUnstartedServer(http.HandlerFunc(r.blockPage))
	r.must(r.prepareCert())
	ca, _ := x509.ParseCertificate(r.os.ca)
	roots := x509.NewCertPool()
	roots.AddCert(ca)
	srv.TLS = &tls.Config{Certificates: []tls.Certificate{*r.cert}}
	srv.StartTLS()
	defer srv.Close()
	client := &http.Client{Transport: &http.Transport{TLSClientConfig: &tls.Config{RootCAs: roots, ServerName: "www.youtube.com"}}}
	get := func(accept string) (int, string) {
		req, _ := http.NewRequest("GET", srv.URL+"/watch?v=1", nil)
		req.Host = "www.youtube.com"
		req.Header.Set("Accept", accept)
		res, err := client.Do(req)
		r.must(err)
		defer res.Body.Close()
		b, _ := io.ReadAll(res.Body)
		return res.StatusCode, string(b)
	}
	code, body := get("text/html,*/*")
	for _, want := range []string{"Things to do besides YouTube", "Cook &lt;b&gt;dinner", `href="https://claude.ai/x"`, `data-left="2700000"`} {
		if !strings.Contains(body, want) {
			t.Errorf("page is missing %q", want)
		}
	}
	if code != 200 {
		t.Errorf("status %d", code)
	}
	if code, _ := get("*/*"); code != 503 {
		t.Errorf("background request got %d, want 503", code)
	}
}

func TestDashboardOnlyAnswersItsOwnPage(t *testing.T) {
	r := newRig(t)
	h := r.dashboard()
	send := func(method, path, host, origin, header, body string) (int, map[string]any) {
		req := httptest.NewRequest(method, path, strings.NewReader(body))
		req.Host = host
		if origin != "" {
			req.Header.Set("Origin", origin)
		}
		if header != "" {
			req.Header.Set("X-Freedom-Blocker", header)
		}
		w := httptest.NewRecorder()
		h.ServeHTTP(w, req)
		var v map[string]any
		json.Unmarshal(w.Body.Bytes(), &v)
		return w.Code, v
	}
	const me, start = "localhost:7373", `{"minutes":60}`
	for name, c := range map[string][5]string{
		"rebinding":     {"GET", "/api/state", "evil.example:7373", "", ""},
		"other origin":  {"POST", "/api/start", me, "https://evil.example", "1"},
		"plain form":    {"POST", "/api/start", me, "", ""},
		"blocked page":  {"POST", "/api/stop", me, "https://www.youtube.com", "1"},
		"wrong address": {"POST", "/api/start", "www.youtube.com", "", "1"},
	} {
		if code, _ := send(c[0], c[1], c[2], c[3], c[4], start); code != 403 {
			t.Errorf("%s: got %d, want 403", name, code)
		}
	}
	if r.st.Block != nil {
		t.Fatal("something got through")
	}
	if code, _ := send("GET", "/api/start?minutes=60", me, "", "", ""); code == 200 {
		t.Error("a link must not be able to start a block")
	}
	code, v := send("POST", "/api/start", me, "http://"+me, "1", start)
	if code != 200 || v["active"] != true || v["leftMs"].(float64) != 3600000 {
		t.Fatalf("start: %d %v", code, v)
	}
	r.wantBlocked(true) // straight away, without waiting for a tick
	if code, v := send("POST", "/api/things", me, "", "1", `{"things":[{"text":"x","link":"javascript:alert(1)"}]}`); code != 400 {
		t.Errorf("bad link accepted: %v", v)
	}
	if code, _ := send("POST", "/api/stop", me, "", "1", `{}`); code != 200 || r.hosts() != original {
		t.Error("stop should lift the block at once")
	}
}

func TestCleanDomain(t *testing.T) {
	for in, want := range map[string]string{
		"https://www.youtube.com/watch?v=1": "youtube.com", "youtu.be": "youtube.com", "music.youtube.com": "youtube.com",
		"Twitter.com": "x.com", " m.reddit.com ": "reddit.com", "news.ycombinator.com": "news.ycombinator.com",
		"http://user@site.org:8080/#x": "site.org", "bbc.co.uk.": "bbc.co.uk", "www.com": "www.com",
		"": "", "localhost": "", "127.0.0.1": "", "a b.com": "", "com": "", "-x.com": "", "x.com\r\n1.2.3.4 bank.com": "",
	} {
		got, err := cleanDomain(in)
		if got != want || (err == nil) != (want != "") {
			t.Errorf("%q -> %q, %v; want %q", in, got, err, want)
		}
	}
}

func TestOldVersionSectionIsStripped(t *testing.T) {
	old := original + oldHostsBegin + "\r\n0.0.0.0 youtube.com\r\n" + oldHostsEnd + "\r\n"
	if got := stripSection(old, oldHostsBegin, oldHostsEnd); got != original {
		t.Fatalf("%q", got)
	}
}

func TestDefaultThings(t *testing.T) {
	r := newRig(t)
	if len(r.st.Things) < 8 {
		t.Fatal("too few")
	}
	r.must(r.setThings(r.st.Things)) // every built-in entry must pass our own checks
}

func TestOpenConnectionsAreCut(t *testing.T) {
	r := newRig(t)
	mk := func(peer string) conn {
		return conn{netip.MustParseAddrPort("192.168.1.5:50000"), netip.MustParseAddrPort(peer)}
	}
	own6, shared, other, printer, ssh := mk("[2607:f8b0::5]:443"), mk("142.250.1.1:443"), mk("151.101.1.1:443"), mk("192.168.1.9:443"), mk("142.250.1.1:22")
	r.os.conns = []conn{own6, shared, other, printer, ssh}
	r.must(r.start(30, false))
	var live atomic.Bool
	live.Store(true)
	done := make(chan struct{})
	go func() {
		r.cutOpen([]string{"youtube.com"}, map[netip.Addr]bool{own6.peer.Addr(): true}, live.Load)
		close(done)
	}()
	time.Sleep(200 * time.Millisecond)
	if got := r.os.connections(); !slices.Equal(got, []conn{other, printer, ssh}) {
		t.Fatalf("left open: %v", got)
	}
	// Later rounds only touch the site's own addresses, so Google Docs can reconnect and stay.
	r.os.mu.Lock()
	r.os.conns = []conn{own6, shared}
	r.os.mu.Unlock()
	time.Sleep(1200 * time.Millisecond)
	if got := r.os.connections(); !slices.Equal(got, []conn{shared}) {
		t.Fatalf("second round left: %v", got)
	}
	live.Store(false)
	<-done
}

func TestFirewallRulesAreTemporary(t *testing.T) {
	r := newRig(t)
	r.must(r.start(30, false))
	r.tick()
	if !r.os.quic || len(r.os.fenced) != 1 {
		t.Fatal("QUIC should be paused and Firefox fenced at the start")
	}
	r.pass(quicFor + time.Second)
	if r.os.quic || len(r.os.fenced) != 1 {
		t.Fatal("QUIC should come back first")
	}
	r.pass(fenceFor)
	if len(r.os.fenced) != 0 || !strings.Contains(r.hosts(), "youtube") {
		t.Fatal("the fence should lift while the block goes on")
	}
	r.must(r.stop())
	r.must(r.start(30, false))
	r.tick()
	r.must(r.stop())
	r.tick()
	if r.os.quic || len(r.os.fenced) != 0 {
		t.Fatal("stopping should lift both at once")
	}
}

func TestFirefoxSecureDNS(t *testing.T) {
	r := newRig(t)
	r.os.ffStart = r.now().Add(-time.Hour)
	r.must(r.prepareFirefox())
	for _, want := range []string{"youtube.com", "youtu.be", "reddit.com"} {
		if !slices.Contains(r.os.noDoH, want) {
			t.Fatalf("%s missing from %v", want, r.os.noDoH)
		}
	}
	if slices.Contains(r.os.noDoH, "www.youtube.com") {
		t.Fatal("a parent covers its subdomains")
	}
	asks := func() bool { return r.view()["restartFirefox"].(bool) }
	if !asks() {
		t.Fatal("a Firefox from before should be restarted")
	}
	r.os.ffStart = r.now().Add(time.Second)
	r.must(r.prepareFirefox())
	if asks() {
		t.Fatal("restarted, so nothing to say")
	}
	r.pass(time.Minute)
	r.must(r.setSites(r.st.Sites[:3]))
	if asks() {
		t.Fatal("taking sites off needs no restart")
	}
	r.must(r.setSites(append(slices.Clone(r.st.Sites), Site{Domain: "news.com", On: true})))
	if !asks() {
		t.Fatal("a new site needs a restart")
	}
}
