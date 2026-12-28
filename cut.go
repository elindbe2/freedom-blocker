package main

import (
	"context"
	"crypto/tls"
	"log"
	"net"
	"net/netip"
	"slices"
	"sync"
	"time"
)

// Browsers hold connections open and reuse them, even for new tabs. Without this, a site that was open
// when the block started would simply carry on working.

type conn struct{ local, peer netip.AddrPort }

const (
	cutFor  = 4 * time.Second  // by then Chrome and Edge have noticed the new hosts file
	quicFor = 45 * time.Second // longer than an idle QUIC connection lives
	// Firefox can use an address for ten minutes after it expires, and YouTube's are good for five.
	fenceFor = 16 * time.Minute
)

// addressesOf looks up where the names point now. It has to run before the hosts file changes.
func addressesOf(names []string) map[netip.Addr]bool {
	ctx, cancel := context.WithTimeout(context.Background(), 1500*time.Millisecond)
	defer cancel()
	var mu sync.Mutex
	var wg sync.WaitGroup
	out := map[netip.Addr]bool{}
	for _, n := range names {
		wg.Add(1)
		go func() {
			defer wg.Done()
			ips, _ := net.DefaultResolver.LookupNetIP(ctx, "ip", n)
			mu.Lock()
			defer mu.Unlock()
			for _, ip := range ips {
				if ip = ip.Unmap(); public(ip) {
					out[ip] = true
				}
			}
		}()
	}
	wg.Wait()
	return out
}

func public(ip netip.Addr) bool {
	return ip.IsGlobalUnicast() && !ip.IsPrivate() && ip.String() != sinkIP
}

// serves asks the server at ip whether it answers for any of the sites.
func serves(ip netip.Addr, sites []string) bool {
	for _, s := range sites {
		d := tls.Dialer{NetDialer: &net.Dialer{Timeout: 1500 * time.Millisecond}, Config: &tls.Config{ServerName: s}}
		ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
		c, err := d.DialContext(ctx, "tcp", netip.AddrPortFrom(ip, 443).String())
		cancel()
		if err == nil {
			c.Close()
			return true
		}
	}
	return false
}

// cutOpen closes connections to the sites. The first round finds every server that answers for them,
// including ones shared with, say, Google Docs, which just reconnects. After that it only watches the
// sites' own addresses, for a few seconds.
func (e *Engine) cutOpen(sites []string, own map[netip.Addr]bool, still func() bool) {
	began, total := time.Now(), 0
	// Servers with a live connection that aren't already known to belong to the sites.
	var ask []netip.Addr
	for _, c := range e.os.connections() {
		ip := c.peer.Addr().Unmap()
		if c.peer.Port() == 443 && public(ip) && !own[ip] && !slices.Contains(ask, ip) {
			ask = append(ask, ip)
		}
	}
	shared := make([]bool, len(ask))
	var wg sync.WaitGroup
	slots := make(chan struct{}, 24)
	for i, ip := range ask {
		wg.Add(1)
		go func() {
			defer wg.Done()
			slots <- struct{}{}
			shared[i] = e.serves(ip, sites)
			<-slots
		}()
	}
	closeAll := func(match func(netip.Addr) bool) {
		for _, c := range e.os.connections() {
			if p := c.peer.Port(); (p == 443 || p == 80) && match(c.peer.Addr().Unmap()) {
				if err := e.os.closeConn(c); err != nil {
					log.Printf("closing a connection: %v", err)
				} else {
					total++
				}
			}
		}
	}
	closeAll(func(ip netip.Addr) bool { return own[ip] }) // the obvious ones, without waiting
	wg.Wait()
	closeAll(func(ip netip.Addr) bool {
		i := slices.Index(ask, ip)
		return i >= 0 && shared[i]
	})
	for time.Since(began) < cutFor && still() {
		time.Sleep(500 * time.Millisecond)
		closeAll(func(ip netip.Addr) bool { return own[ip] })
	}
	log.Printf("closed %d open connections to blocked sites", total)
}

// newlyBlocked returns the switched-on sites that weren't being blocked a moment ago.
func (e *Engine) newlyBlocked() (domains []string) {
	for _, s := range e.st.Sites {
		if s.On && !slices.Contains(e.cutting, s.Domain) {
			domains = append(domains, s.Domain)
		}
	}
	return
}
