package main

import (
	"crypto/tls"
	"embed"
	"encoding/json"
	"errors"
	"log"
	"maps"
	"net"
	"net/http"
	"net/netip"
	"net/url"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"sync"
	"time"
	"unicode/utf8"
)

const (
	version     = "2.0.0"
	defaultPort = 7373
	maxMinutes  = 24 * 60
	// Blocked names point here so our page can answer. The address is from the range reserved for
	// documentation (RFC 5737), so nothing on the internet has it, and it's added to this PC only
	// while a block runs. A 127.x address would make browsers ask "allow access to other apps on
	// this device?" on every site with an embedded video.
	sinkIP = "192.0.2.66"
	// Used when the page can't be shown: connections to it simply fail.
	deadIP = "0.0.0.0"
)

//go:embed defaults/*.json
var defaults embed.FS

// platform is the handful of things that differ between Windows and a test run.
type platform interface {
	uptime() time.Duration // keeps counting during sleep, ignores changes to the clock
	flushDNS()
	trust(caDER []byte) error // trust only this certificate of ours; nil trusts none
	trusted(caDER []byte) bool
	sinkAddress(add bool) error // give this PC sinkIP, or take it away
	connections() []conn        // open TCP connections
	closeConn(conn) error
	pauseQUIC(on bool) error // stop browsers using QUIC, whose connections can't be seen or closed
	// fence keeps Firefox, which remembers addresses, away from these ones. None lifts it.
	fence(addrs []netip.Addr) error
	// excludeFromDoH keeps Firefox's Secure DNS away from names, in place of the old ones. With that on,
	// a Firefox that's already open never looks at the hosts file again.
	excludeFromDoH(old, names []string) error
	firefoxOpenSince(before time.Time) bool // is a Firefox running that started before then?
}

type Thing struct {
	Text string `json:"text"`
	Link string `json:"link,omitempty"`
}

// Block is a running block. Left was measured at Up (time since boot) and Wall (the clock).
type Block struct {
	Locked bool          `json:"locked"`
	Left   time.Duration `json:"left"`
	Up     time.Duration `json:"up"`
	Wall   time.Time     `json:"wall"`
}

type State struct {
	Port       int       `json:"port"`
	Sites      []Site    `json:"sites"`
	Things     []Thing   `json:"things"`
	ShowList   bool      `json:"showList"`
	Excluded   []string  `json:"excluded,omitempty"` // what excludeFromDoH was last given
	ExcludedAt time.Time `json:"excludedAt"`         // when a name was last added
	Block      *Block    `json:"block,omitempty"`
}

type Engine struct {
	mu        sync.Mutex
	st        State
	dir       string
	hostsPath string
	os        platform
	now       func() time.Time

	sinkHTTP, sinkHTTPS string // listen addresses, changed by tests
	cert                *tls.Certificate
	sink                []*http.Server
	sinkRetry           time.Duration
	saved               time.Duration
	dirty               bool          // a block ended and that hasn't been written down yet
	problem             string        // shown on the dashboard
	cutting             []string      // sites whose open connections this block has dealt with
	quicUntil           time.Duration // when to lift each of these; 0 means it isn't on
	fenceUntil          time.Duration
	lingerUntil         time.Duration
	fenced              []netip.Addr
	serves              func(netip.Addr, []string) bool
	lookup              func([]string) map[netip.Addr]bool
	onChange            func() // called, unlocked, after each tick and request
}

func defaultThings() []Thing {
	data, err := defaults.ReadFile("defaults/things.local.json")
	if err != nil {
		data, _ = defaults.ReadFile("defaults/things.json")
	}
	var t []Thing
	if err := json.Unmarshal(data, &t); err != nil {
		panic(err)
	}
	return t
}

func newState(port int) State {
	return State{Port: port, Sites: defaultSites(), Things: defaultThings(), ShowList: true}
}

func newEngine(dir, hostsPath string, p platform) (*Engine, error) {
	e := &Engine{dir: dir, hostsPath: hostsPath, os: p, now: time.Now, serves: serves, lookup: addressesOf,
		sinkHTTP: sinkIP + ":80", sinkHTTPS: sinkIP + ":443"}
	data, err := os.ReadFile(filepath.Join(dir, "state.json"))
	if err == nil {
		err = json.Unmarshal(data, &e.st)
	}
	if err != nil || e.st.Port == 0 {
		if err != nil && !os.IsNotExist(err) {
			log.Printf("starting fresh, saved state unreadable: %v", err)
		}
		e.st = newState(defaultPort)
		return e, e.save()
	}
	e.quicUntil, e.fenceUntil = 1, 1 // lift anything left over if we were killed part way through
	e.saved = -time.Hour             // so the first tick after a restart writes down the time that's left
	return e, nil
}

func (e *Engine) save() error {
	data, err := json.MarshalIndent(e.st, "", "  ")
	if err != nil {
		return err
	}
	path := filepath.Join(e.dir, "state.json")
	if err := os.WriteFile(path+".new", data, 0o600); err != nil {
		return err
	}
	e.saved, e.dirty = e.os.uptime(), false
	return os.Rename(path+".new", path)
}

// settle takes the time that has passed off the running block.
func (e *Engine) settle() {
	b := e.st.Block
	if b == nil {
		return
	}
	up, wall := e.os.uptime(), e.now()
	passed := up - b.Up // changing the clock can't shorten a block
	if passed < 0 {     // the PC restarted, so only the clock can say how long it was off
		passed = max(0, wall.Sub(b.Wall))
	}
	b.Left, b.Up, b.Wall = b.Left-passed, up, wall
	if b.Left <= 0 {
		e.st.Block, e.dirty = nil, true
		log.Print("block finished")
	}
}

// tick runs every couple of seconds and puts things right if anything has been tampered with.
func (e *Engine) tick() {
	defer e.changed()
	e.mu.Lock()
	defer e.mu.Unlock()
	e.settle()
	if e.dirty || (e.st.Block != nil && e.os.uptime()-e.saved > time.Minute) {
		if err := e.save(); err != nil {
			log.Printf("save: %v", err)
		}
	}
	e.enforce()
}

func (e *Engine) changed() {
	if e.onChange != nil {
		e.onChange()
	}
}

func (e *Engine) enforce() {
	active := e.st.Block != nil
	if active && e.st.ShowList && e.sink == nil && e.os.uptime() >= e.sinkRetry {
		if err := e.openSink(); err != nil {
			log.Printf("block page: %v", err)
			e.problem = "Sites are blocked, but your list can't be shown in their place: " + err.Error()
			e.sinkRetry = e.os.uptime() + time.Minute
		} else {
			e.problem = ""
		}
	}
	var names, fresh []string
	var own map[netip.Addr]bool
	if active {
		if fresh = e.newlyBlocked(); len(fresh) > 0 {
			var all []string
			for _, d := range fresh {
				all = append(all, hostsFor(d)...)
			}
			own = e.lookup(all)
			e.cutting = append(e.cutting, fresh...)
			if err := e.os.pauseQUIC(true); err != nil {
				log.Printf("pausing QUIC: %v", err)
			}
			e.quicUntil = e.os.uptime() + quicFor
			e.fenced = slices.AppendSeq(e.fenced, maps.Keys(own))
			if err := e.os.fence(e.fenced); err != nil {
				log.Printf("fencing Firefox: %v", err)
			}
			e.fenceUntil = e.os.uptime() + fenceFor
		}
	} else {
		e.cutting = nil
	}
	ip := deadIP
	if active {
		names = blockedHosts(e.st.Sites, true)
		if e.sink != nil && e.st.ShowList {
			ip = sinkIP
		}
	}
	changed, err := syncHosts(e.hostsPath, names, ip)
	if err != nil {
		log.Printf("hosts file: %v", err)
		e.problem = "Windows wouldn't let the hosts file be changed: " + err.Error()
	} else if changed {
		e.os.flushDNS()
	}
	if len(fresh) > 0 {
		b := e.st.Block
		go e.cutOpen(fresh, own, func() bool {
			e.mu.Lock()
			defer e.mu.Unlock()
			return e.st.Block == b
		})
	}
	if e.quicUntil != 0 && (!active || e.os.uptime() >= e.quicUntil) {
		e.os.pauseQUIC(false)
		e.quicUntil = 0
	}
	if e.fenceUntil != 0 && (!active || e.os.uptime() >= e.fenceUntil) {
		e.os.fence(nil)
		e.fenceUntil, e.fenced = 0, nil
	}
	// After a block the page stays up for a while: Firefox still comes to it, and it sends people on.
	switch {
	case active && e.st.ShowList:
		e.lingerUntil = 0
	case !e.st.ShowList:
		e.closeSink()
	case e.sink != nil && e.lingerUntil == 0:
		e.lingerUntil = e.os.uptime() + fenceFor
	case e.sink != nil && e.os.uptime() >= e.lingerUntil:
		e.closeSink()
	}
	if !active && err == nil {
		e.problem = ""
	}
}

// prepareCert makes the certificate ahead of time so browsers have it before the first block.
func (e *Engine) prepareCert() error {
	if !e.st.ShowList {
		e.cert = nil
		return dropCert(e.dir, e.os)
	}
	c, err := ensureCert(e.dir, blockedHosts(e.st.Sites, false), e.os, e.now())
	if err != nil {
		return err
	}
	e.cert = c
	return nil
}

// prepareFirefox covers every listed site, not only the ones switched on, because it takes effect only
// when Firefox starts.
func (e *Engine) prepareFirefox() error {
	var names []string
	all := blockedHosts(e.st.Sites, false)
	for _, n := range all {
		if !slices.ContainsFunc(all, func(parent string) bool { return strings.HasSuffix(n, "."+parent) }) {
			names = append(names, n)
		}
	}
	if err := e.os.excludeFromDoH(e.st.Excluded, names); err != nil {
		return err
	}
	if slices.ContainsFunc(names, func(n string) bool { return !slices.Contains(e.st.Excluded, n) }) {
		e.st.ExcludedAt = e.now()
	}
	e.st.Excluded = names
	return nil
}

func (e *Engine) openSink() error {
	if err := e.prepareCert(); err != nil {
		return err
	}
	if err := e.os.sinkAddress(true); err != nil {
		return err
	}
	secure, err := net.Listen("tcp", e.sinkHTTPS)
	if err != nil {
		e.os.sinkAddress(false)
		return err
	}
	serve := func(l net.Listener) {
		s := &http.Server{Handler: http.HandlerFunc(e.blockPage), ReadHeaderTimeout: 10 * time.Second,
			ErrorLog: log.New(discard{}, "", 0), TLSNextProto: map[string]func(*http.Server, *tls.Conn, http.Handler){}}
		s.SetKeepAlivesEnabled(false) // so browsers go to the real site as soon as the block ends
		e.sink = append(e.sink, s)
		go s.Serve(l)
	}
	serve(tls.NewListener(secure, &tls.Config{MinVersion: tls.VersionTLS12, NextProtos: []string{"http/1.1"},
		GetCertificate: func(*tls.ClientHelloInfo) (*tls.Certificate, error) {
			e.mu.Lock()
			defer e.mu.Unlock()
			if e.cert == nil {
				return nil, errors.New("no certificate")
			}
			return e.cert, nil
		}}))
	if plain, err := net.Listen("tcp", e.sinkHTTP); err == nil {
		serve(plain)
	} else {
		log.Printf("block page for http links: %v", err)
	}
	return nil
}

func (e *Engine) closeSink() {
	if e.sink != nil {
		e.os.sinkAddress(false)
	}
	for _, s := range e.sink {
		s.Close()
	}
	e.sink = nil
	e.sinkRetry, e.lingerUntil = 0, 0
}

type discard struct{}

func (discard) Write(p []byte) (int, error) { return len(p), nil }

// ---- what the dashboard can ask for ----

func minutesOK(m int) error {
	if m < 1 || m > maxMinutes {
		return errors.New("pick between 1 minute and 24 hours")
	}
	return nil
}

func (e *Engine) start(minutes int, locked bool) error {
	if err := minutesOK(minutes); err != nil {
		return err
	}
	if e.st.Block != nil {
		return errors.New("a block is already running")
	}
	if len(blockedHosts(e.st.Sites, true)) == 0 {
		return errors.New("switch on at least one site first")
	}
	e.st.Block = &Block{Locked: locked, Left: time.Duration(minutes) * time.Minute, Up: e.os.uptime(), Wall: e.now()}
	log.Printf("block started: %d minutes, locked=%v", minutes, locked)
	return e.save()
}

func (e *Engine) extend(minutes int) error {
	if e.st.Block == nil {
		return errors.New("nothing is being blocked")
	}
	if err := minutesOK(minutes); err != nil {
		return err
	}
	e.st.Block.Left = min(e.st.Block.Left+time.Duration(minutes)*time.Minute, maxMinutes*time.Minute)
	return e.save()
}

func (e *Engine) stop() error {
	if e.st.Block == nil {
		return nil
	}
	if e.st.Block.Locked {
		return errors.New("this block is locked, so it runs until the time is up")
	}
	e.st.Block = nil
	log.Print("block stopped early")
	return e.save()
}

func (e *Engine) setSites(in []Site) error {
	if len(in) > 200 {
		return errors.New("that's more than 200 sites")
	}
	var out []Site
	on := map[string]bool{}
	seen := map[string]bool{}
	for _, s := range in {
		d, err := cleanDomain(s.Domain)
		if err != nil {
			return err
		}
		if seen[d] {
			return errors.New(d + " is already on the list")
		}
		seen[d], on[d] = true, s.On
		name := d
		for _, known := range append(defaultSites(), e.st.Sites...) {
			if known.Domain == d {
				name = known.Name
				break
			}
		}
		out = append(out, Site{name, d, s.On})
	}
	if e.st.Block != nil { // a running block can only get stricter
		for _, s := range e.st.Sites {
			if s.On && !on[s.Domain] {
				return errors.New(s.Name + " can't be taken off while a block is running")
			}
		}
	}
	e.st.Sites = out
	if err := e.prepareCert(); err != nil {
		log.Printf("certificate: %v", err)
	}
	if err := e.prepareFirefox(); err != nil {
		log.Printf("Firefox: %v", err)
	}
	return e.save()
}

func (e *Engine) setThings(in []Thing) error {
	if len(in) > 100 {
		return errors.New("that's more than 100 things")
	}
	out := []Thing{}
	for _, t := range in {
		t.Text, t.Link = strings.TrimSpace(t.Text), strings.TrimSpace(t.Link)
		if t.Text == "" {
			return errors.New("write what the thing is first")
		}
		if utf8.RuneCountInString(t.Text) > 120 {
			return errors.New("keep it under 120 characters")
		}
		if t.Link != "" {
			if !strings.Contains(t.Link, "://") {
				t.Link = "https://" + t.Link
			}
			u, err := url.Parse(t.Link)
			if err != nil || (u.Scheme != "http" && u.Scheme != "https") || u.Host == "" || len(t.Link) > 2000 {
				return errors.New("that link doesn't look right; it should start with https://")
			}
		}
		out = append(out, t)
	}
	e.st.Things = out
	return e.save()
}

func (e *Engine) setShowList(on bool) error {
	e.st.ShowList = on
	e.closeSink()
	if err := e.prepareCert(); err != nil {
		return err
	}
	return e.save()
}
