package main

import (
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"net/url"
	"testing"
	"time"

	"github.com/stretchr/testify/require"
)

func serverOn(f *fakeRunner) *server {
	s := newServer(f, 7468, 2)
	s.now = func() time.Time { return time.Date(2026, 10, 20, 9, 0, 0, 0, time.UTC) }
	return s
}

func get(s *server, host, path string, query url.Values) *httptest.ResponseRecorder {
	r := httptest.NewRequest(http.MethodGet, path+"?"+query.Encode(), nil)
	r.Host = host
	w := httptest.NewRecorder()
	s.ServeHTTP(w, r)
	return w
}

func TestServer(t *testing.T) {
	t.Run("chart", func(t *testing.T) {
		t.Run("gives the chart of the feature as JSON, with every story and without the merged stories", func(t *testing.T) {
			f := newFake(nil, nil)
			f.opened = signIn()
			f.opened.Stories[1].State = "merged"
			f.opened.Stories[1].Deliverables = []json.RawMessage{plannedJSON("age-2-planned", "done", "merged", 1, 1)}
			f.times = map[string]runTimes{"br-building": {Started: time.Date(2026, 10, 20, 8, 0, 0, 0, time.UTC)}}

			w := get(serverOn(f), "127.0.0.1:7468", "/api/chart",
				url.Values{"root": {"/repos/a"}, "feature": {"docs/proposals/sign-in.md"}})

			var views chartViews
			require.NoError(t, json.Unmarshal(w.Body.Bytes(), &views))
			require.Equal(t, http.StatusOK, w.Code)
			require.Equal(t, "application/json", w.Header().Get("Content-Type"))
			require.Equal(t, [][]string{
				{
					"US-001 - not-planned 1..2",
					"US-002 done merged -1..-1",
					"US-003 building in-progress 0..1",
					"US-003 next planned 1..2",
					"US-004 - not-planned 2..3 after sign-in/US-001",
				},
				{
					"US-001 - not-planned 1..2",
					"US-003 building in-progress 0..1",
					"US-003 next planned 1..2",
					"US-004 - not-planned 2..3 after sign-in/US-001",
				},
			}, [][]string{placements(views.All), placements(views.WithoutMerged)})
			require.Contains(t, f.calls, "feature docs/proposals/sign-in.md in /repos/a")
		})

		t.Run("refuses a root that is not an absolute path", func(t *testing.T) {
			w := get(serverOn(newFake(nil, nil)), "127.0.0.1:7468", "/api/chart",
				url.Values{"root": {"repos/a"}, "feature": {"docs/proposals/sign-in.md"}})

			require.Equal(t, http.StatusBadRequest, w.Code)
		})
	})

	t.Run("features", func(t *testing.T) {
		t.Run("lists the features of the repo", func(t *testing.T) {
			f := newFake(nil, nil)
			f.featureList = twoFeatures()

			w := get(serverOn(f), "127.0.0.1:7468", "/api/features", url.Values{"root": {"/repos/a"}})

			var found []feature
			require.NoError(t, json.Unmarshal(w.Body.Bytes(), &found))
			require.Equal(t, []string{"docs/proposals/a.md", "user-stories/b.md"}, []string{found[0].Path, found[1].Path})
		})
	})

	t.Run("page", func(t *testing.T) {
		t.Run("is the chart page", func(t *testing.T) {
			w := get(serverOn(newFake(nil, nil)), "localhost:7468", "/", nil)

			require.Equal(t, http.StatusOK, w.Code)
			require.Equal(t, "text/html; charset=utf-8", w.Header().Get("Content-Type"))
			require.Contains(t, w.Body.String(), "<title>Feature Chart</title>")
		})
	})

	t.Run("hosts", func(t *testing.T) {
		t.Run("refuses a request for another host, so that a page of another site reads no chart", func(t *testing.T) {
			f := newFake(nil, nil)
			f.opened = signIn()

			w := get(serverOn(f), "evil.test:7468", "/api/chart",
				url.Values{"root": {"/repos/a"}, "feature": {"docs/proposals/sign-in.md"}})

			require.Equal(t, http.StatusForbidden, w.Code)
			require.NotContains(t, f.calls, "feature docs/proposals/sign-in.md in /repos/a")
		})
	})

	t.Run("idle", func(t *testing.T) {
		t.Run("counts from the last request", func(t *testing.T) {
			s := serverOn(newFake(nil, nil))
			now := time.Date(2026, 10, 20, 9, 0, 0, 0, time.UTC)
			s.now = func() time.Time { return now }
			get(s, "127.0.0.1:7468", "/api/ping", nil)

			now = now.Add(25 * time.Minute)

			require.Equal(t, 25*time.Minute, s.idleFor())
		})
	})
}
