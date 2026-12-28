package main

import (
	"crypto/rand"
	"embed"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"html/template"
	"log"
	"net"
	"net/http"
	"slices"
	"strings"
	"time"
)

//go:embed web/*
var web embed.FS

var pages = template.Must(template.ParseFS(web, "web/*.html"))

func render(w http.ResponseWriter, page string, data map[string]any) {
	raw := make([]byte, 16)
	rand.Read(raw)
	nonce := base64.RawStdEncoding.EncodeToString(raw)
	data["Nonce"], data["Version"] = nonce, version
	h := w.Header()
	h.Set("Content-Type", "text/html; charset=utf-8")
	h.Set("Content-Security-Policy", fmt.Sprintf("default-src 'none'; script-src 'nonce-%[1]s'; style-src 'nonce-%[1]s'; "+
		"img-src 'self' data:; connect-src 'self'; base-uri 'none'; form-action 'none'", nonce))
	if err := pages.ExecuteTemplate(w, page, data); err != nil {
		log.Printf("page: %v", err)
	}
}

func commonHeaders(w http.ResponseWriter) {
	h := w.Header()
	h.Set("Cache-Control", "no-store")
	h.Set("Referrer-Policy", "no-referrer")
	h.Set("X-Content-Type-Options", "nosniff")
}

// blockPage answers in place of a blocked site. Nothing about the request is stored or logged.
func (e *Engine) blockPage(w http.ResponseWriter, r *http.Request) {
	commonHeaders(w)
	w.Header().Set("Connection", "close")
	w.Header().Set("X-Freedom-Blocker", "1") // how the page tells itself apart from the real site
	// Background requests from pages left open get a plain failure; only page loads get the list.
	if r.Method != http.MethodGet || !strings.Contains(r.Header.Get("Accept"), "text/html") {
		http.Error(w, "Blocked by Freedom Blocker", http.StatusServiceUnavailable)
		return
	}
	host := strings.ToLower(r.Host)
	if h, _, err := net.SplitHostPort(host); err == nil {
		host = h
	}
	e.mu.Lock()
	e.settle()
	site, known := siteForHost(e.st.Sites, host)
	left, locked := time.Duration(0), false
	if e.st.Block != nil {
		left, locked = e.st.Block.Left, e.st.Block.Locked
	}
	things, port := slices.Clone(e.st.Things), e.st.Port
	e.mu.Unlock()
	if !known {
		site.Name = "this site"
	}
	render(w, "block.html", map[string]any{"Site": site.Name, "LeftMs": left.Milliseconds(), "Locked": locked,
		"Things": things, "Dashboard": fmt.Sprintf("http://localhost:%d/", port)})
}

// view is what the dashboard shows. "names" describes the sites that are switched on.
func (e *Engine) view() map[string]any {
	v := map[string]any{"sites": e.st.Sites, "things": e.st.Things, "showList": e.st.ShowList,
		"problem": e.problem, "version": version, "active": e.st.Block != nil,
		"restartFirefox": e.os.firefoxOpenSince(e.st.ExcludedAt)}
	if b := e.st.Block; b != nil {
		v["leftMs"], v["locked"] = b.Left.Milliseconds(), b.Locked
	}
	return v
}

// dashboard serves the page people bookmark. It only answers on this PC, and only to its own page.
func (e *Engine) dashboard() http.Handler {
	port := e.st.Port
	hosts := []string{fmt.Sprintf("localhost:%d", port), fmt.Sprintf("127.0.0.1:%d", port), fmt.Sprintf("[::1]:%d", port)}
	mux := http.NewServeMux()
	mux.HandleFunc("GET /{$}", func(w http.ResponseWriter, r *http.Request) {
		e.mu.Lock()
		e.settle()
		data, _ := json.Marshal(e.view())
		e.mu.Unlock()
		render(w, "app.html", map[string]any{"State": template.JS(data)}) // json.Marshal escapes < > &
	})
	mux.HandleFunc("GET /icon.png", func(w http.ResponseWriter, r *http.Request) {
		data, _ := web.ReadFile("web/icon.png")
		w.Header().Set("Content-Type", "image/png")
		w.Write(data)
	})
	mux.HandleFunc("GET /api/state", func(w http.ResponseWriter, r *http.Request) {
		e.mu.Lock()
		defer e.mu.Unlock()
		e.settle()
		reply(w, 200, e.view())
	})
	post := func(name string, do func(in request) error) {
		mux.HandleFunc("POST /api/"+name, func(w http.ResponseWriter, r *http.Request) {
			var in request
			if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 1<<18)).Decode(&in); err != nil {
				reply(w, 400, map[string]any{"error": "that request couldn't be read"})
				return
			}
			defer e.changed()
			e.mu.Lock()
			defer e.mu.Unlock()
			e.settle()
			if err := do(in); err != nil {
				reply(w, 400, map[string]any{"error": err.Error()})
				return
			}
			e.enforce() // take effect now, not at the next tick
			reply(w, 200, e.view())
		})
	}
	post("start", func(in request) error { return e.start(in.Minutes, in.Locked) })
	post("extend", func(in request) error { return e.extend(in.Minutes) })
	post("stop", func(in request) error { return e.stop() })
	post("sites", func(in request) error { return e.setSites(in.Sites) })
	post("things", func(in request) error { return e.setThings(in.Things) })
	post("showlist", func(in request) error { return e.setShowList(in.On) })

	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		commonHeaders(w)
		w.Header().Set("X-Frame-Options", "DENY")
		// Another website must not be able to reach this through the browser: check the address it
		// used, and for changes require a header and origin that only our own page can send.
		if !slices.Contains(hosts, r.Host) {
			http.Error(w, "wrong address", http.StatusForbidden)
			return
		}
		if r.Method != http.MethodGet {
			origin := r.Header.Get("Origin")
			if r.Header.Get("X-Freedom-Blocker") != "1" || (origin != "" && origin != "http://"+r.Host) {
				http.Error(w, "not allowed", http.StatusForbidden)
				return
			}
		}
		mux.ServeHTTP(w, r)
	})
}

type request struct {
	Minutes int     `json:"minutes"`
	Locked  bool    `json:"locked"`
	On      bool    `json:"on"`
	Sites   []Site  `json:"sites"`
	Things  []Thing `json:"things"`
}

func reply(w http.ResponseWriter, code int, v any) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(code)
	json.NewEncoder(w).Encode(v)
}

// run serves the dashboard and enforces blocks until stop is closed.
func (e *Engine) run(stop <-chan struct{}) error {
	e.mu.Lock()
	if err := e.prepareCert(); err != nil {
		log.Printf("certificate: %v", err)
	}
	if err := e.prepareFirefox(); err != nil {
		log.Printf("Firefox: %v", err)
	} else if err := e.save(); err != nil {
		log.Printf("save: %v", err)
	}
	h := e.dashboard()
	port := e.st.Port
	e.mu.Unlock()
	e.tick()

	l, err := net.Listen("tcp", fmt.Sprintf("127.0.0.1:%d", port))
	if err != nil {
		return err
	}
	srv := &http.Server{Handler: h, ReadHeaderTimeout: 10 * time.Second}
	go srv.Serve(l)
	// Browsers may try IPv6 first for "localhost".
	if l6, err := net.Listen("tcp", fmt.Sprintf("[::1]:%d", port)); err == nil {
		go srv.Serve(l6)
	}
	log.Printf("running on port %d", port)
	t := time.NewTicker(2 * time.Second)
	defer t.Stop()
	for {
		select {
		case <-t.C:
			e.tick()
		case <-stop:
			srv.Close()
			e.mu.Lock()
			defer e.mu.Unlock()
			e.settle()
			e.closeSink()
			if e.quicUntil != 0 {
				e.os.pauseQUIC(false)
			}
			if e.fenceUntil != 0 {
				e.os.fence(nil)
			}
			return e.save() // a running block stays in the hosts file while we're away
		}
	}
}
