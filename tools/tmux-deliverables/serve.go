package main

import (
	_ "embed"
	"encoding/json"
	"fmt"
	"net/http"
	"path/filepath"
	"slices"
	"sync"
	"time"
)

//go:embed chart.html
var chartPage []byte

// pingAnswer is the body of /api/ping, so that a check knows the server on the port is
// this one.
const pingAnswer = "tmux-deliverables"

// server serves the chart page, and the features and the charts that the page reads.
type server struct {
	run   runner
	limit int
	now   func() time.Time
	// hosts are the Host headers that it answers. A page of another site that a DNS name
	// points at 127.0.0.1 sends its own name, and gets no chart.
	hosts []string

	mu          sync.Mutex
	pages       int       // the pages that hold /api/page open
	noPageSince time.Time // when the last page closed, or when the server started
}

func newServer(run runner, port, limit int) *server {
	return &server{run: run, limit: limit, now: time.Now, noPageSince: time.Now(),
		hosts: []string{fmt.Sprintf("127.0.0.1:%d", port), fmt.Sprintf("localhost:%d", port)}}
}

func (s *server) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	if !slices.Contains(s.hosts, r.Host) {
		http.Error(w, "this server answers only at "+s.hosts[0], http.StatusForbidden)
		return
	}
	switch r.URL.Path {
	case "/":
		w.Header().Set("Content-Type", "text/html; charset=utf-8")
		_, _ = w.Write(chartPage)
	case "/api/ping":
		_, _ = fmt.Fprint(w, pingAnswer)
	case "/api/features":
		s.features(w, r)
	case "/api/chart":
		s.chart(w, r)
	case "/api/page":
		s.holdPage(w, r)
	default:
		http.NotFound(w, r)
	}
}

func (s *server) features(w http.ResponseWriter, r *http.Request) {
	root := r.URL.Query().Get("root")
	if !filepath.IsAbs(root) {
		http.Error(w, "root must be the absolute path of a repo", http.StatusBadRequest)
		return
	}
	found, err := s.run.features(root)
	if err != nil {
		http.Error(w, "clerk feature list: "+err.Error(), http.StatusInternalServerError)
		return
	}
	s.writeJSON(w, found)
}

func (s *server) chart(w http.ResponseWriter, r *http.Request) {
	root, path := r.URL.Query().Get("root"), r.URL.Query().Get("feature")
	if !filepath.IsAbs(root) || path == "" {
		http.Error(w, "root must be the absolute path of a repo, and feature the path of a feature in it", http.StatusBadRequest)
		return
	}
	f, err := s.run.feature(root, path)
	if err != nil {
		http.Error(w, "clerk feature: "+err.Error(), http.StatusInternalServerError)
		return
	}
	f.readDeliverables(root)
	var ds []*deliverable
	for i := range f.Stories {
		ds = append(ds, f.Stories[i].deliverables...)
	}
	c := newChart(f, s.run.runTimes(root, ds), s.now(), s.limit)
	s.writeJSON(w, chartViews{All: c, WithoutMerged: c.withoutMerged()})
}

// chartViews are the chart of a feature with every story, and without the merged stories,
// so that the page shows or hides the merged stories with no new request.
type chartViews struct {
	All           chart `json:"all"`
	WithoutMerged chart `json:"without_merged"`
}

func (s *server) writeJSON(w http.ResponseWriter, value any) {
	w.Header().Set("Content-Type", "application/json")
	_ = json.NewEncoder(w).Encode(value)
}

// holdPage keeps the request of a page open until the page closes, so that the server
// knows that a page is open.
func (s *server) holdPage(w http.ResponseWriter, r *http.Request) {
	flusher, ok := w.(http.Flusher)
	if !ok {
		http.Error(w, "this connection cannot stay open", http.StatusInternalServerError)
		return
	}
	w.Header().Set("Content-Type", "text/event-stream")
	w.Header().Set("Cache-Control", "no-cache")
	s.mu.Lock()
	s.pages++
	s.mu.Unlock()
	defer func() {
		s.mu.Lock()
		s.pages--
		if s.pages == 0 {
			s.noPageSince = s.now()
		}
		s.mu.Unlock()
	}()
	_, _ = fmt.Fprint(w, ": open\n\n")
	flusher.Flush()
	<-r.Context().Done()
}

// mustStop says whether no page has been open for `idle`.
func (s *server) mustStop(idle time.Duration) bool {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.pages == 0 && s.now().Sub(s.noPageSince) > idle
}
