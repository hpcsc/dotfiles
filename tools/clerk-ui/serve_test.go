package main

import (
	"bufio"
	"context"
	"encoding/json"
	"fmt"
	"net"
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
			f := newFake(work{}, nil)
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
			w := get(serverOn(newFake(work{}, nil)), "127.0.0.1:7468", "/api/chart",
				url.Values{"root": {"repos/a"}, "feature": {"docs/proposals/sign-in.md"}})

			require.Equal(t, http.StatusBadRequest, w.Code)
		})
	})

	t.Run("features", func(t *testing.T) {
		t.Run("lists the features of the repo", func(t *testing.T) {
			f := newFake(work{}, nil)
			f.featureList = twoFeatures()

			w := get(serverOn(f), "127.0.0.1:7468", "/api/features", url.Values{"root": {"/repos/a"}})

			var found []feature
			require.NoError(t, json.Unmarshal(w.Body.Bytes(), &found))
			require.Equal(t, []string{"docs/proposals/a.md", "user-stories/b.md"}, []string{found[0].Path, found[1].Path})
		})
	})

	t.Run("page", func(t *testing.T) {
		t.Run("is the chart page", func(t *testing.T) {
			w := get(serverOn(newFake(work{}, nil)), "localhost:7468", "/", nil)

			require.Equal(t, http.StatusOK, w.Code)
			require.Equal(t, "text/html; charset=utf-8", w.Header().Get("Content-Type"))
			require.Contains(t, w.Body.String(), "<title>Feature Chart</title>")
		})
	})

	t.Run("hosts", func(t *testing.T) {
		t.Run("refuses a request for another host, so that a page of another site reads no chart", func(t *testing.T) {
			f := newFake(work{}, nil)
			f.opened = signIn()

			w := get(serverOn(f), "evil.test:7468", "/api/chart",
				url.Values{"root": {"/repos/a"}, "feature": {"docs/proposals/sign-in.md"}})

			require.Equal(t, http.StatusForbidden, w.Code)
			require.NotContains(t, f.calls, "feature docs/proposals/sign-in.md in /repos/a")
		})
	})

	t.Run("pages", func(t *testing.T) {
		t.Run("the server must not stop while a page is open", func(t *testing.T) {
			s, address := runningServer(t)
			openPage(t, address)

			time.Sleep(50 * time.Millisecond)

			require.False(t, s.mustStop(10*time.Millisecond))
		})

		t.Run("the server must stop when no page has been open for the idle time since the last page closed", func(t *testing.T) {
			s, address := runningServer(t)
			time.Sleep(100 * time.Millisecond)
			closePage := openPage(t, address)

			closePage()
			stoppedAtOnce := s.mustStop(80 * time.Millisecond)

			require.False(t, stoppedAtOnce)
			require.Eventually(t, func() bool { return s.mustStop(80 * time.Millisecond) }, 2*time.Second, 10*time.Millisecond)
		})

		t.Run("with no page ever open, the server must stop when the idle time from its start is over", func(t *testing.T) {
			s := newServer(newFake(work{}, nil), 7468, 2)

			stoppedAtOnce := s.mustStop(time.Minute)

			require.False(t, stoppedAtOnce)
			require.Eventually(t, func() bool { return s.mustStop(20 * time.Millisecond) }, 2*time.Second, 10*time.Millisecond)
		})
	})
}

// runningServer is a server that listens on a port of 127.0.0.1, with its address.
func runningServer(t *testing.T) (*server, string) {
	t.Helper()
	listening := httptest.NewUnstartedServer(nil)
	port := listening.Listener.Addr().(*net.TCPAddr).Port
	s := newServer(newFake(work{}, nil), port, 2)
	listening.Config.Handler = s
	listening.Start()
	t.Cleanup(listening.Close)
	return s, fmt.Sprintf("http://127.0.0.1:%d", port)
}

// openPage opens a page on the server as the chart page does, and returns when the server
// counts it. The function that it returns closes the page.
func openPage(t *testing.T, address string) func() {
	t.Helper()
	ctx, cancel := context.WithCancel(context.Background())
	r, err := http.NewRequestWithContext(ctx, http.MethodGet, address+"/api/page", nil)
	require.NoError(t, err)
	resp, err := http.DefaultClient.Do(r)
	require.NoError(t, err)
	line, err := bufio.NewReader(resp.Body).ReadString('\n')
	require.NoError(t, err)
	require.Equal(t, ": open\n", line)
	closePage := func() {
		cancel()
		_ = resp.Body.Close()
	}
	t.Cleanup(closePage)
	return closePage
}
