package main

import (
	"errors"
	"net"
	"regexp"
	"slices"
	"strings"
)

// Site is one entry in the "sites to block" list.
type Site struct {
	Name   string `json:"name"`
	Domain string `json:"domain"`
	On     bool   `json:"on"`
}

func defaultSites() []Site {
	return []Site{
		{"YouTube", "youtube.com", true},
		{"Reddit", "reddit.com", false},
		{"X (Twitter)", "x.com", false},
		{"Facebook", "facebook.com", false},
		{"Instagram", "instagram.com", false},
		{"TikTok", "tiktok.com", false},
		{"Twitch", "twitch.tv", false},
		{"Netflix", "netflix.com", false},
	}
}

// The hosts file has no wildcards, so well-known sites list their other addresses here.
// accounts.youtube.com is left out on purpose: Google sign-in needs it.
var extraHosts = map[string][]string{
	"youtube.com": {"music.youtube.com", "gaming.youtube.com", "youtu.be", "www.youtu.be", "yt.be",
		"youtube-nocookie.com", "www.youtube-nocookie.com", "youtubekids.com", "www.youtubekids.com"},
	"reddit.com": {"old.reddit.com", "new.reddit.com", "np.reddit.com", "sh.reddit.com", "amp.reddit.com",
		"i.reddit.com", "redd.it", "www.redd.it", "i.redd.it", "v.redd.it"},
	"x.com":         {"mobile.x.com", "twitter.com", "www.twitter.com", "mobile.twitter.com", "m.twitter.com"},
	"facebook.com":  {"web.facebook.com", "touch.facebook.com", "mbasic.facebook.com", "fb.com", "www.fb.com", "fb.watch"},
	"instagram.com": {"instagr.am", "www.instagr.am"},
	"tiktok.com":    {"vm.tiktok.com", "vt.tiktok.com"},
	"twitch.tv":     {"clips.twitch.tv", "player.twitch.tv"},
}

// hostsFor lists every hostname blocked for a site.
func hostsFor(domain string) []string {
	return append([]string{domain, "www." + domain, "m." + domain}, extraHosts[domain]...)
}

// blockedHosts lists hostnames for the given sites; onlyOn skips the ones switched off.
func blockedHosts(sites []Site, onlyOn bool) []string {
	var out []string
	for _, s := range sites {
		if s.On || !onlyOn {
			out = append(out, hostsFor(s.Domain)...)
		}
	}
	slices.Sort(out)
	return slices.Compact(out)
}

// siteForHost finds which listed site a hostname belongs to.
func siteForHost(sites []Site, host string) (Site, bool) {
	for _, s := range sites {
		if slices.Contains(hostsFor(s.Domain), host) {
			return s, true
		}
	}
	return Site{}, false
}

var domainRE = regexp.MustCompile(`^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z][a-z0-9-]*[a-z0-9]$`)

// cleanDomain turns whatever was typed or pasted (a full link, "www.", capitals) into a bare domain.
func cleanDomain(s string) (string, error) {
	s = strings.ToLower(strings.TrimSpace(s))
	if _, rest, ok := strings.Cut(s, "://"); ok {
		s = rest
	}
	if i := strings.IndexAny(s, "/?#"); i >= 0 {
		s = s[:i]
	}
	if i := strings.LastIndex(s, "@"); i >= 0 {
		s = s[i+1:]
	}
	if h, _, err := net.SplitHostPort(s); err == nil {
		s = h
	}
	s = strings.TrimSuffix(s, ".")
	for _, p := range []string{"www.", "m."} {
		if t := strings.TrimPrefix(s, p); strings.Contains(t, ".") {
			s = t
		}
	}
	if len(s) > 200 || !domainRE.MatchString(s) {
		return "", errors.New("that doesn't look like a website address, such as reddit.com")
	}
	for main, extra := range extraHosts { // youtu.be means YouTube, twitter.com means X
		if slices.Contains(extra, s) {
			return main, nil
		}
	}
	return s, nil
}
