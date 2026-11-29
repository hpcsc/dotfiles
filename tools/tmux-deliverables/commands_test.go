package main

import (
	"fmt"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"os/exec"
	"path/filepath"
	"sort"
	"strings"
	"testing"
	"time"

	"github.com/stretchr/testify/require"
)

const stubTmux = `#!/usr/bin/env bash
case "$1" in
  list-panes)   printf '%b' "${PANES:-}" ;;
  capture-pane) printf 'line one\n\nthe question\n\n\n' ;;
  display-message) echo Work ;;
  list-windows) printf '%b' "${WINDOWS:-}" ;;
  *)            echo "tmux $*" >> "$LOG" ;;
esac
`

const stubClerk = `#!/usr/bin/env bash
echo "clerk $* in $PWD" >> "$LOG"
[ "$2" = archive ] && exit 0
cat "$PWD/story.json" 2>/dev/null || exit 2
`

const stubFeature = `#!/usr/bin/env bash
echo "feature $* in $PWD" >> "$LOG"
[ "$1" = list ] && { cat "$PWD/features.json"; exit; }
cat "$PWD/feature.json"
`

const stubWorkmux = `#!/usr/bin/env bash
case "$1" in
  *)      echo "workmux $* in $PWD" >> "$LOG" ;;
esac
`

const stubDeliverableOpen = `#!/usr/bin/env bash
for a in "$@"; do echo "deliverable-open arg: $a" >> "$LOG"; done
echo "deliverable-open in $PWD" >> "$LOG"
if [ -n "${OPEN_REFUSES:-}" ]; then echo "fresh is blocked by asks" >&2; exit 1; fi
echo "starting fresh"
`

// withStubs puts tmux, clerk, feature, workmux and deliverable-open stubs first on PATH.
// Each writes what it gets to the log file it returns.
func withStubs(t *testing.T) string {
	t.Helper()
	dir := t.TempDir()
	for name, script := range map[string]string{
		"tmux": stubTmux, "clerk": stubClerk, "feature": stubFeature, "workmux": stubWorkmux, "deliverable-open": stubDeliverableOpen,
	} {
		require.NoError(t, os.WriteFile(filepath.Join(dir, name), []byte(script), 0o755))
	}
	log := filepath.Join(dir, "log")
	t.Setenv("PATH", dir+string(os.PathListSeparator)+os.Getenv("PATH"))
	t.Setenv("LOG", log)
	return log
}

func logOf(t *testing.T, log, prefix string) []string {
	t.Helper()
	data, _ := os.ReadFile(log)
	var lines []string
	for _, l := range strings.Split(strings.TrimSpace(string(data)), "\n") {
		if strings.HasPrefix(l, prefix) {
			lines = append(lines, l)
		}
	}
	return lines
}

func gitRepo(t *testing.T) string {
	t.Helper()
	dir, err := filepath.EvalSymlinks(t.TempDir())
	require.NoError(t, err)
	for _, args := range [][]string{
		{"init", "-q", "-b", "main"},
		{"-c", "user.email=t@t", "-c", "user.name=T", "-c", "commit.gpgsign=false", "commit", "-q", "--allow-empty", "-m", "seed"},
	} {
		out, err := exec.Command("git", append([]string{"-C", dir}, args...)...).CombinedOutput()
		require.NoError(t, err, string(out))
	}
	return dir
}

func writeFile(t *testing.T, path, text string) {
	t.Helper()
	require.NoError(t, os.MkdirAll(filepath.Dir(path), 0o755))
	require.NoError(t, os.WriteFile(path, []byte(text), 0o644))
}

func TestCommands(t *testing.T) {
	t.Run("reading", func(t *testing.T) {
		t.Run("clerk is asked once in each repo with a pane and each project repo with a live plan, without a fetch", func(t *testing.T) {
			log := withStubs(t)
			withPane := gitRepo(t)
			projects, err := filepath.EvalSymlinks(t.TempDir())
			require.NoError(t, err)
			writeFile(t, filepath.Join(projects, "planned", "tasks", "s", "plan.yaml"), "story: S\n")
			writeFile(t, filepath.Join(projects, "archived", "tasks", "completed", "s", "plan.yaml"), "story: S\n")
			require.NoError(t, os.MkdirAll(filepath.Join(projects, "no-tasks"), 0o755))
			t.Setenv("PANES", "Work:1\tmain\t%1\t"+withPane+"\nWork:2\tsub\t%2\t"+withPane+"/lib\n")

			_, err = newCommands([]string{projects}).snapshot()

			require.NoError(t, err)
			asked := logOf(t, log, "clerk")
			sort.Strings(asked)
			require.Equal(t, []string{
				"clerk story --no-fetch --breakdowns in " + withPane,
				"clerk story --no-fetch --breakdowns in " + filepath.Join(projects, "planned"),
			}, asked)
		})

		t.Run("a project repo with a breakdown and its task record is asked too, and one with a markdown file alone is not", func(t *testing.T) {
			log := withStubs(t)
			projects, err := filepath.EvalSymlinks(t.TempDir())
			require.NoError(t, err)
			writeFile(t, filepath.Join(projects, "decomposed", "tasks", "faster-search.md"), "# Faster search\n")
			writeFile(t, filepath.Join(projects, "decomposed", "tasks", "faster-search.json"), `{"tasks": []}`)
			writeFile(t, filepath.Join(projects, "notes", "tasks", "handoff.md"), "# Handoff\n")

			_, err = newCommands([]string{projects}).snapshot()

			require.NoError(t, err)
			require.Equal(t, []string{"clerk story --no-fetch --breakdowns in " + filepath.Join(projects, "decomposed")}, logOf(t, log, "clerk"))
		})

		t.Run("each story carries the repo it came from", func(t *testing.T) {
			withStubs(t)
			repo := gitRepo(t)
			writeFile(t, filepath.Join(repo, "story.json"), `[{"plan": "p.yaml", "story_slug": "s", "deliverables": []}]`)
			t.Setenv("PANES", "Work:1\tmain\t%1\t"+repo+"\n")

			s, err := newCommands(nil).snapshot()

			require.NoError(t, err)
			require.Len(t, s.plans, 1)
			require.Equal(t, repo, s.plans[0].root)
		})

		t.Run("a pane in a worktree belongs to the main repo of that worktree", func(t *testing.T) {
			withStubs(t)
			repo := gitRepo(t)
			worktree := filepath.Join(repo, ".worktrees", "wt")
			out, err := exec.Command("git", "-C", repo, "worktree", "add", "-q", "-b", "wt", worktree).CombinedOutput()
			require.NoError(t, err, string(out))
			t.Setenv("PANES", "Work:2\twt\t%2\t"+worktree+"/lib\n")
			require.NoError(t, os.MkdirAll(worktree+"/lib", 0o755))

			_, rootOf, _ := newCommands(nil).windows()

			require.Equal(t, map[string]string{worktree + "/lib": repo}, rootOf)
		})

		t.Run("the orchestrator mark of a pane comes with it, one plan for each colon", func(t *testing.T) {
			withStubs(t)
			repo := gitRepo(t)
			t.Setenv("PANES", "Work:4\tmain\t%4\t"+repo+"\t/p/one/plan.yaml:/p/two/plan.yaml\nWork:5\tsub\t%5\t"+repo+"\t\n")

			panes, _, _ := newCommands(nil).windows()

			require.Equal(t, [][]string{{"/p/one/plan.yaml", "/p/two/plan.yaml"}, nil}, [][]string{panes[0].orchestrates, panes[1].orchestrates})
		})

		t.Run("the story and the colour that the driver gave a window come with each of its panes", func(t *testing.T) {
			withStubs(t)
			repo := gitRepo(t)
			t.Setenv("PANES", "Work:4\tage-1-one\t%4\t"+repo+"\t\t🤖\t/p/one/plan.yaml\t#ffb86c\t✳ Works\n"+
				"Work:5\tshell\t%5\t"+repo+"\t\t\t\t\tzsh\n")

			panes, _, _ := newCommands(nil).windows()

			require.Equal(t, [][]string{{"/p/one/plan.yaml", "#ffb86c"}, {"", ""}},
				[][]string{{panes[0].storyPlan, panes[0].storyColour}, {panes[1].storyPlan, panes[1].storyColour}})
		})

		t.Run("the agents come from the workmux icon in the option of each pane, with the title of the pane", func(t *testing.T) {
			withStubs(t)
			one, two := gitRepo(t), gitRepo(t)
			t.Setenv("PANES", "Work:1\tone\t%1\t"+one+"\t\t💬\t\t\t✳ Asks\n"+
				"Work:2\ttwo\t%2\t"+two+"\t\t🤖\t\t\t✳ Other\n"+
				"Work:3\tdone\t%3\t"+two+"\t\t✅\t\t\t✳ Done\n"+
				"Work:4\tshell\t%4\t"+one+"\t\t\t\t\tzsh\n")

			_, _, agents := newCommands(nil).windows()

			require.Equal(t, []agent{
				{Pane: "%1", Status: "waiting", Title: "✳ Asks"},
				{Pane: "%2", Status: "working", Title: "✳ Other"},
				{Pane: "%3", Status: "done", Title: "✳ Done"},
			}, agents)
		})

		t.Run("a snapshot carries the agents with the stories", func(t *testing.T) {
			withStubs(t)
			repo := gitRepo(t)
			writeFile(t, filepath.Join(repo, "story.json"), `[{"plan": "p.yaml", "story_slug": "s", "deliverables": []}]`)
			t.Setenv("PANES", "Work:1\tmain\t%1\t"+repo+"\t\t💬\t\t\t✳ Asks\n")

			s, err := newCommands(nil).snapshot()

			require.NoError(t, err)
			require.Equal(t, []agent{{Pane: "%1", Status: "waiting", Title: "✳ Asks"}}, s.agents)
		})

		t.Run("the features are what feature list prints for the repo, without a fetch", func(t *testing.T) {
			log := withStubs(t)
			root := gitRepo(t)
			writeFile(t, filepath.Join(root, "features.json"), `[{"feature": "docs/proposals/pay.md", "title": "Pay", "state": "ready",
				"stories_total": 3, "stories_merged": 1, "goals_total": 2, "goals_done": 0}]`)

			found, err := newCommands(nil).features(root)

			require.NoError(t, err)
			require.Equal(t, []feature{{Path: "docs/proposals/pay.md", Title: "Pay", State: "ready",
				StoriesTotal: 3, StoriesMerged: 1, GoalsTotal: 2}}, found)
			require.Equal(t, []string{"feature list --no-fetch in " + root}, logOf(t, log, "feature"))
		})

		t.Run("an open feature is what feature prints for it, in its repo, without a fetch", func(t *testing.T) {
			log := withStubs(t)
			root := gitRepo(t)
			writeFile(t, filepath.Join(root, "feature.json"), `{"running": ["s/a"], "stories_files": ["user-stories/pay.md"],
				"stories": [{"id": "US-001", "key": "pay/US-001", "ticket": null, "state": "ready", "goals": ["G1"]}]}`)

			f, err := newCommands(nil).feature(root, "docs/proposals/pay.md")

			require.NoError(t, err)
			require.Equal(t, []string{"s/a"}, f.Running)
			require.Equal(t, "pay/US-001||ready|G1", f.Stories[0].Key+"|"+f.Stories[0].Ticket+"|"+f.Stories[0].State+"|"+f.Stories[0].Goals[0])
			require.Equal(t, []string{"feature docs/proposals/pay.md --no-fetch in " + root}, logOf(t, log, "feature"))
		})

		t.Run("a fetched feature is what feature prints for it after its own fetch", func(t *testing.T) {
			log := withStubs(t)
			root := gitRepo(t)
			writeFile(t, filepath.Join(root, "feature.json"), `{"running": ["s/a"]}`)

			f, err := newCommands(nil).fetchFeature(root, "docs/proposals/pay.md")

			require.NoError(t, err)
			require.Equal(t, []string{"s/a"}, f.Running)
			require.Equal(t, []string{"feature docs/proposals/pay.md in " + root}, logOf(t, log, "feature"))
		})

		t.Run("a capture keeps the end of the pane, without the blank lines under it", func(t *testing.T) {
			withStubs(t)

			text := newCommands(nil).capture("%1", 2)

			require.Equal(t, "\nthe question", text)
		})
	})

	t.Run("acting", func(t *testing.T) {
		t.Run("going to a window selects it and switches the client to its session", func(t *testing.T) {
			log := withStubs(t)

			require.NoError(t, newCommands(nil).switchTo("/dev/ttys004", "Work:7"))

			require.Equal(t, []string{"tmux select-window -t Work:7", "tmux switch-client -c /dev/ttys004 -t Work"}, logOf(t, log, "tmux"))
		})

		t.Run("a deliverable opens through deliverable-open, in its own repo", func(t *testing.T) {
			log := withStubs(t)
			repo := gitRepo(t)
			d := &deliverable{ID: "fresh", raw: []byte(`{"id":"fresh"}`), plan: &plan{Slug: "age-1-story", root: repo}}

			text, err := newCommands(nil).open("/dev/ttys004", d)

			require.NoError(t, err)
			require.Equal(t, "starting fresh", text)
			require.Equal(t, []string{
				"deliverable-open arg: --window",
				"deliverable-open arg: --client",
				"deliverable-open arg: /dev/ttys004",
				"deliverable-open arg: age-1-story",
				`deliverable-open arg: {"id":"fresh"}`,
				"deliverable-open in " + repo,
			}, logOf(t, log, "deliverable-open"))
		})

		t.Run("when deliverable-open refuses, the error is the last line it wrote to stderr", func(t *testing.T) {
			withStubs(t)
			t.Setenv("OPEN_REFUSES", "1")
			d := &deliverable{ID: "fresh", raw: []byte(`{}`), plan: &plan{Slug: "s", root: gitRepo(t)}}

			_, err := newCommands(nil).open("", d)

			require.EqualError(t, err, "fresh is blocked by asks")
		})

		t.Run("a window closes with workmux close, in the repo of the deliverable", func(t *testing.T) {
			log := withStubs(t)
			repo := gitRepo(t)

			require.NoError(t, newCommands(nil).closeWindow(repo, "age-8-gone"))

			require.Equal(t, []string{"workmux close age-8-gone in " + repo}, logOf(t, log, "workmux"))
		})

		t.Run("a Claude window opens in the session of the client, with the prompt quoted", func(t *testing.T) {
			log := withStubs(t)
			root := gitRepo(t)

			target, err := newCommands(nil).claudeWindow("/dev/ttys004", root, "age-1-plan", "/deliver-story AGE-1: the story's section")

			require.NoError(t, err)
			require.Equal(t, "Work:age-1-plan", target)
			require.Equal(t, []string{
				"tmux new-window -d -t Work: -n age-1-plan -c " + root,
				`tmux send-keys -t Work:age-1-plan -l claude '/deliver-story AGE-1: the story'\''s section'`,
				"tmux send-keys -t Work:age-1-plan Enter",
			}, logOf(t, log, "tmux"))
		})

		t.Run("a Claude window that is open already is used again", func(t *testing.T) {
			log := withStubs(t)
			t.Setenv("WINDOWS", "zsh\nage-1-plan\n")

			target, err := newCommands(nil).claudeWindow("", gitRepo(t), "age-1-plan", "/deliver-story AGE-1")

			require.NoError(t, err)
			require.Equal(t, "Work:age-1-plan", target)
			require.Empty(t, logOf(t, log, "tmux"))
		})

		t.Run("a start runs deliverable-open in a background window, with gears when asked", func(t *testing.T) {
			log := withStubs(t)
			repo := gitRepo(t)
			d := &deliverable{ID: "next", raw: []byte(`{"id":"next"}`), plan: &plan{Slug: "age-3-story", root: repo}}

			text, err := newCommands(nil).start(d, true)

			require.NoError(t, err)
			require.Equal(t, "starting fresh", text)
			require.Equal(t, []string{
				"deliverable-open arg: --window",
				"deliverable-open arg: --background",
				"deliverable-open arg: --gears",
				"deliverable-open arg: age-3-story",
				`deliverable-open arg: {"id":"next"}`,
				"deliverable-open in " + repo,
			}, logOf(t, log, "deliverable-open"))
		})

		t.Run("an archive passes --force only when asked", func(t *testing.T) {
			log := withStubs(t)
			repo := gitRepo(t)
			c := newCommands(nil)

			require.NoError(t, c.archive(repo, "/p/one.yaml", false))
			require.NoError(t, c.archive(repo, "/p/two.yaml", true))

			require.Equal(t, []string{
				"clerk story archive /p/one.yaml --no-fetch in " + repo,
				"clerk story archive /p/two.yaml --no-fetch --force in " + repo,
			}, logOf(t, log, "clerk"))
		})

		t.Run("the chart page opens in the browser at the server that answers, with the repo and the feature", func(t *testing.T) {
			log := withStubs(t)
			withOpener(t)
			answering := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
				_, _ = w.Write([]byte(pingAnswer))
			}))
			t.Cleanup(answering.Close)
			_, port, err := net.SplitHostPort(strings.TrimPrefix(answering.URL, "http://"))
			require.NoError(t, err)
			t.Setenv("TMUX_DELIVERABLES_PORT", port)

			page, err := newCommands(nil).openChart("/repos/a", "docs/proposals/pay.md")

			require.NoError(t, err)
			require.Equal(t, "http://127.0.0.1:"+port+"/?feature=docs%2Fproposals%2Fpay.md&root=%2Frepos%2Fa", page)
			require.Equal(t, []string{"open " + page}, logOf(t, log, "open"))
		})
	})

	t.Run("times", func(t *testing.T) {
		t.Run("a run starts and finishes when its clerk record says, and lands when the default branch merged its branch", func(t *testing.T) {
			repo := gitRepo(t)
			gitIn(t, repo, nil, "checkout", "-q", "-b", "br-build")
			gitIn(t, repo, nil, "commit", "-q", "--allow-empty", "-m", "build")
			gitIn(t, repo, nil, "checkout", "-q", "main")
			gitIn(t, repo, []string{"GIT_COMMITTER_DATE=2026-11-25T06:17:31Z"}, "merge", "-q", "--ff-only", "br-build")
			writeFile(t, filepath.Join(repo, ".git", "clerk", "runs", "br-build", "run.json"),
				`{"started_at": "2026-11-25T05:07:26Z", "finished_at": "2026-11-25T06:16:37Z", "land": {"landed": false, "at": "2026-11-25T06:15:45Z"}}`)

			times := newCommands(nil).runTimes(repo, []*deliverable{{ID: "build", Branch: "br-build"}})

			require.Equal(t, map[string]string{
				"br-build": "started 2026-11-25T05:07:26Z, finished 2026-11-25T06:16:37Z, landed 2026-11-25T06:17:31Z",
			}, timesText(times))
		})

		t.Run("a run that clerk landed lands at the time in its record when the default branch has no merge of it", func(t *testing.T) {
			repo := gitRepo(t)
			writeFile(t, filepath.Join(repo, ".git", "clerk", "runs", "br-build", "run.json"),
				`{"started_at": "2026-11-25T05:07:26Z", "land": {"landed": true, "at": "2026-11-25T06:15:45Z"}}`)

			times := newCommands(nil).runTimes(repo, []*deliverable{{ID: "build", Branch: "br-build"}})

			require.Equal(t, map[string]string{
				"br-build": "started 2026-11-25T05:07:26Z, finished -, landed 2026-11-25T06:15:45Z",
			}, timesText(times))
		})

		t.Run("a merged PR lands when GitHub made its commit on the default branch", func(t *testing.T) {
			repo := gitRepo(t)
			gitIn(t, repo, []string{"GIT_COMMITTER_DATE=2026-11-26T10:00:00Z"}, "commit", "-q", "--allow-empty", "-m", "Show the board (#12)")
			gitIn(t, repo, []string{"GIT_COMMITTER_DATE=2026-11-26T11:00:00Z"}, "commit", "-q", "--allow-empty", "-m", "Merge pull request #13 from o/br-wire")
			ds := []*deliverable{
				{ID: "board", Branch: "br-board", PR: &pullRequest{Number: 12, State: "merged"}},
				{ID: "wire", Branch: "br-wire", PR: &pullRequest{Number: 13, State: "merged"}},
				{ID: "open", Branch: "br-open", PR: &pullRequest{Number: 1, State: "open"}},
			}

			times := newCommands(nil).runTimes(repo, ds)

			require.Equal(t, map[string]string{
				"br-board": "started -, finished -, landed 2026-11-26T10:00:00Z",
				"br-wire":  "started -, finished -, landed 2026-11-26T11:00:00Z",
				"br-open":  "started -, finished -, landed -",
			}, timesText(times))
		})
	})
}

// gitIn runs git in the repo, with the variables in `env` added.
func gitIn(t *testing.T, repo string, env []string, args ...string) {
	t.Helper()
	cmd := exec.Command("git", append([]string{"-C", repo, "-c", "user.email=t@t", "-c", "user.name=T", "-c", "commit.gpgsign=false"}, args...)...)
	cmd.Env = append(os.Environ(), env...)
	out, err := cmd.CombinedOutput()
	require.NoError(t, err, string(out))
}

func timesText(times map[string]runTimes) map[string]string {
	text := map[string]string{}
	for branch, rt := range times {
		text[branch] = fmt.Sprintf("started %s, finished %s, landed %s", utc(rt.Started), utc(rt.Finished), utc(rt.Landed))
	}
	return text
}

func utc(t time.Time) string {
	if t.IsZero() {
		return "-"
	}
	return t.UTC().Format(time.RFC3339)
}

// withOpener puts an open and an xdg-open stub first on PATH, which write the page they
// get to the log of withStubs.
func withOpener(t *testing.T) {
	t.Helper()
	dir := t.TempDir()
	for _, name := range []string{"open", "xdg-open"} {
		require.NoError(t, os.WriteFile(filepath.Join(dir, name), []byte("#!/usr/bin/env bash\necho \"open $*\" >> \"$LOG\"\n"), 0o755))
	}
	t.Setenv("PATH", dir+string(os.PathListSeparator)+os.Getenv("PATH"))
}
