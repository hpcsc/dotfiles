package main

import (
	"bufio"
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"slices"
	"sort"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"time"
)

var _ runner = (*commands)(nil)

// commands runs tmux, git, clerk, workmux and deliverable-open, the way a person does
// from a shell.
type commands struct {
	// projectRoots hold one repo in each folder. A repo there with a live story is read
	// even when no pane is in it, because a story is under way before its first window.
	projectRoots []string
	chartPort    int
}

func newCommands(projectRoots []string) *commands {
	return &commands{projectRoots: projectRoots, chartPort: chartPort()}
}

func (c *commands) snapshot() (snapshot, error) {
	panes, rootOf, agents := c.panes()
	roots := rootsOf(rootOf)
	repos := slices.Clone(roots)
	for _, root := range c.reposWithStories() {
		if !slices.Contains(repos, root) {
			repos = append(repos, root)
		}
	}
	sort.Strings(repos)

	plansOf := make([][]*plan, len(repos))
	var wg sync.WaitGroup
	for i, root := range repos {
		wg.Add(1)
		go func() {
			defer wg.Done()
			plansOf[i] = storiesIn(root)
		}()
	}
	wg.Wait()

	s := snapshot{panes: panes, rootOf: rootOf, agents: agents}
	for _, plans := range plansOf {
		s.plans = append(s.plans, plans...)
	}
	return s, nil
}

func (c *commands) windows() ([]pane, map[string]string, []agent) {
	return c.panes()
}

// agentStatus is the state of an agent by the icon that workmux puts in the
// @workmux_pane_status option of its pane.
var agentStatus = map[string]string{"🤖": "working", "💬": "waiting", "✅": "done"}

// panes reads the panes, the main checkout of the repo of each pane, and the agent in each
// pane, all from one list of the panes.
func (c *commands) panes() ([]pane, map[string]string, []agent) {
	out, err := run("", "tmux", "list-panes", "-a", "-F",
		"#{session_name}:#{window_index}\t#{window_name}\t#{pane_id}\t#{pane_current_path}\t#{@orchestrates}\t#{@workmux_pane_status}\t#{@story}\t#{@story_colour}\t#{pane_title}")
	if err != nil {
		return nil, map[string]string{}, nil
	}
	var panes []pane
	var agents []agent
	var paths []string
	for _, line := range strings.Split(strings.TrimSpace(string(out)), "\n") {
		f := strings.SplitN(line, "\t", 9)
		if len(f) < 4 {
			continue
		}
		p := pane{window: f[0], name: f[1], id: f[2], path: f[3]}
		if len(f) > 4 && f[4] != "" {
			p.orchestrates = strings.Split(f[4], ":")
		}
		if len(f) == 9 {
			p.storyPlan, p.storyColour = f[6], f[7]
			if agentStatus[f[5]] != "" {
				agents = append(agents, agent{Pane: p.id, Status: agentStatus[f[5]], Title: f[8]})
			}
		}
		panes = append(panes, p)
		if !slices.Contains(paths, p.path) {
			paths = append(paths, p.path)
		}
	}

	roots := make([]string, len(paths))
	var wg sync.WaitGroup
	for i, path := range paths {
		wg.Add(1)
		go func() {
			defer wg.Done()
			roots[i] = mainRoot(path)
		}()
	}
	wg.Wait()
	rootOf := map[string]string{}
	for i, path := range paths {
		if roots[i] != "" {
			rootOf[path] = roots[i]
		}
	}
	return panes, rootOf, agents
}

func rootsOf(rootOf map[string]string) []string {
	var roots []string
	for _, root := range rootOf {
		if !slices.Contains(roots, root) {
			roots = append(roots, root)
		}
	}
	return roots
}

// reposWithStories are the repos under the project roots with a plan, or a breakdown with
// its task record, outside tasks/completed/.
func (c *commands) reposWithStories() []string {
	var repos []string
	for _, root := range c.projectRoots {
		entries, err := os.ReadDir(root)
		if err != nil {
			continue
		}
		for _, e := range entries {
			dir := filepath.Join(root, e.Name())
			if e.IsDir() && hasLiveStory(filepath.Join(dir, "tasks")) {
				if real, err := filepath.EvalSymlinks(dir); err == nil {
					repos = append(repos, real)
				}
			}
		}
	}
	return repos
}

func hasLiveStory(tasks string) bool {
	found := errors.New("found")
	err := filepath.WalkDir(tasks, func(path string, e os.DirEntry, err error) error {
		switch {
		case err != nil:
			return filepath.SkipDir
		case e.IsDir() && e.Name() == "completed":
			return filepath.SkipDir
		case !e.IsDir() && (e.Name() == "plan.yaml" || e.Name() == "plan.yml"):
			return found
		case !e.IsDir() && filepath.Ext(path) == ".md" && isFile(strings.TrimSuffix(path, ".md")+".json"):
			return found
		}
		return nil
	})
	return errors.Is(err, found)
}

func isFile(path string) bool {
	info, err := os.Stat(path)
	return err == nil && !info.IsDir()
}

// storiesIn asks clerk for the stories of one repo, with each breakdown that no plan holds
// as a story of its own. `--no-fetch` because a PR merged on GitHub reaches clerk through
// gh, and a fetch on each read costs seconds.
func storiesIn(root string) []*plan {
	out, err := run(root, "clerk", "story", "--no-fetch", "--breakdowns")
	if err != nil {
		return nil
	}
	var plans []*plan
	if json.Unmarshal(out, &plans) != nil {
		return nil
	}
	for _, p := range plans {
		p.root = root
	}
	return plans
}

func mainRoot(path string) string {
	out, err := run(path, "git", "rev-parse", "--path-format=absolute", "--git-common-dir")
	if err != nil {
		return ""
	}
	return filepath.Dir(strings.TrimSpace(string(out)))
}

func (c *commands) capture(pane string, lines int) string {
	out, err := run("", "tmux", "capture-pane", "-ep", "-t", pane)
	if err != nil {
		return ""
	}
	return lastLines(string(out), lines)
}

func (c *commands) readFile(path string, lines int) string {
	f, err := os.Open(path)
	if err != nil {
		return ""
	}
	defer f.Close()
	var b strings.Builder
	scanner := bufio.NewScanner(f)
	for n := 0; n < lines && scanner.Scan(); n++ {
		b.WriteString(scanner.Text() + "\n")
	}
	return b.String()
}

func (c *commands) switchTo(client, target string) error {
	if _, err := run("", "tmux", "select-window", "-t", target); err != nil {
		return err
	}
	session, _, _ := strings.Cut(target, ":")
	args := []string{"switch-client", "-t", session}
	if client != "" {
		args = []string{"switch-client", "-c", client, "-t", session}
	}
	_, err := run("", "tmux", args...)
	return err
}

func (c *commands) open(client string, d *deliverable) (string, error) {
	args := []string{"--window"}
	if client != "" {
		args = append(args, "--client", client)
	}
	args = append(args, d.plan.Slug, string(d.raw))
	out, err := run(d.plan.root, "deliverable-open", args...)
	return lastLine(string(out)), err
}

func (c *commands) openURL(url string) error {
	opener := "xdg-open"
	if runtime.GOOS == "darwin" {
		opener = "open"
	}
	_, err := run("", opener, url)
	return err
}

func (c *commands) closeWindow(root, handle string) error {
	_, err := run(root, "workmux", "close", handle)
	return err
}

func (c *commands) archive(root, planPath string, force bool) error {
	args := []string{"story", "archive", planPath, "--no-fetch"}
	if force {
		args = append(args, "--force")
	}
	_, err := run(root, "clerk", args...)
	return err
}

// No fetch: the list only counts, and a fetch makes the planner wait for origin.
func (c *commands) features(root string) ([]feature, error) {
	out, err := run(root, "clerk", "feature", "list", "--no-fetch")
	if err != nil {
		return nil, err
	}
	var found []feature
	if err := json.Unmarshal(out, &found); err != nil {
		return nil, errors.New("clerk feature list did not print JSON")
	}
	return found, nil
}

// No fetch: a merged PR reaches clerk through gh, and a fetch costs seconds.
func (c *commands) feature(root, path string) (feature, error) {
	return c.readFeature(root, path, "--no-fetch")
}

func (c *commands) fetchFeature(root, path string) (feature, error) {
	return c.readFeature(root, path)
}

func (c *commands) readFeature(root, path string, flags ...string) (feature, error) {
	out, err := run(root, "clerk", append([]string{"feature", path}, flags...)...)
	if err != nil {
		return feature{}, err
	}
	var f feature
	if err := json.Unmarshal(out, &f); err != nil {
		return feature{}, errors.New("clerk feature did not print JSON")
	}
	return f, nil
}

func (c *commands) claudeWindow(client, root, name, prompt string) (string, error) {
	args := []string{"display-message", "-p", "#{session_name}"}
	if client != "" {
		args = []string{"display-message", "-c", client, "-p", "#{session_name}"}
	}
	out, err := run("", "tmux", args...)
	if err != nil {
		return "", err
	}
	session := strings.TrimSpace(string(out))
	target := session + ":" + name
	names, _ := run("", "tmux", "list-windows", "-t", session, "-F", "#{window_name}")
	for _, n := range strings.Split(string(names), "\n") {
		if n == name {
			return target, nil
		}
	}
	quoted := "'" + strings.ReplaceAll(prompt, "'", `'\''`) + "'"
	for _, step := range [][]string{
		{"new-window", "-d", "-t", session + ":", "-n", name, "-c", root},
		{"send-keys", "-t", target, "-l", "claude " + quoted},
		{"send-keys", "-t", target, "Enter"},
	} {
		if _, err := run("", "tmux", step...); err != nil {
			return "", err
		}
	}
	return target, nil
}

func (c *commands) start(d *deliverable, gears bool) (string, error) {
	args := []string{"--window", "--background"}
	if gears {
		args = append(args, "--gears")
	}
	args = append(args, d.plan.Slug, string(d.raw))
	out, err := run(d.plan.root, "deliverable-open", args...)
	return lastLine(string(out)), err
}

func (c *commands) runTimes(root string, ds []*deliverable) map[string]runTimes {
	times := map[string]runTimes{}
	out, err := run(root, "git", "rev-parse", "--path-format=absolute", "--git-common-dir")
	if err != nil {
		return times
	}
	runs := filepath.Join(strings.TrimSpace(string(out)), "clerk", "runs")
	branch := c.defaultBranch(root)
	lands := c.landsOn(root, branch)
	merges := c.pullRequestMerges(root, branch, ds)
	for _, d := range ds {
		name := firstOf(d.Alias, d.Branch)
		t := c.readRun(filepath.Join(runs, name, "run.json"))
		if landed, ok := lands[name]; ok {
			t.Landed = landed
		} else if d.PR != nil && !merges[d.PR.Number].IsZero() {
			t.Landed = merges[d.PR.Number]
		}
		times[name] = t
	}
	return times
}

func (c *commands) defaultBranch(root string) string {
	if out, err := run(root, "git", "symbolic-ref", "--short", "refs/remotes/origin/HEAD"); err == nil {
		return strings.TrimPrefix(strings.TrimSpace(string(out)), "origin/")
	}
	for _, name := range []string{"main", "master"} {
		if _, err := run(root, "git", "rev-parse", "--verify", "--quiet", "refs/heads/"+name); err == nil {
			return name
		}
	}
	return "main"
}

// landsOn reads, from the reflog of the default branch, the time of each merge of a branch
// into it: `clerk land` fast-forwards the default branch with `git merge`.
func (c *commands) landsOn(root, branch string) map[string]time.Time {
	lands := map[string]time.Time{}
	out, err := run(root, "git", "log", "-g", "--date=iso-strict", "--format=%gd%x09%gs", "refs/heads/"+branch)
	if err != nil {
		return lands
	}
	for _, line := range strings.Split(string(out), "\n") {
		selector, subject, _ := strings.Cut(line, "\t")
		merged, ok := strings.CutPrefix(subject, "merge ")
		name, _, found := strings.Cut(merged, ": ")
		_, date, dated := strings.Cut(strings.TrimSuffix(selector, "}"), "@{")
		if !ok || !found || !dated {
			continue
		}
		if t, err := time.Parse(time.RFC3339, date); err == nil {
			lands[name] = t // the reflog is newest first, so the oldest merge stays
		}
	}
	return lands
}

// pullRequestMerges finds the commit on the default branch that GitHub made for each merged
// PR, and gives its time by the number of the PR.
func (c *commands) pullRequestMerges(root, branch string, ds []*deliverable) map[int]time.Time {
	merges := map[int]time.Time{}
	var numbers []string
	for _, d := range ds {
		if d.PR != nil && d.PR.State == "merged" {
			numbers = append(numbers, strconv.Itoa(d.PR.Number))
		}
	}
	if len(numbers) == 0 {
		return merges
	}
	ref := "origin/" + branch
	if _, err := run(root, "git", "rev-parse", "--verify", "--quiet", ref); err != nil {
		ref = branch
	}
	alternatives := strings.Join(numbers, "|")
	out, err := run(root, "git", "log", "-E", "--grep=\\(#("+alternatives+")\\)|pull request #("+alternatives+") ", "--format=%cI%x09%s", ref)
	if err != nil {
		return merges
	}
	for _, line := range strings.Split(string(out), "\n") {
		date, subject, _ := strings.Cut(line, "\t")
		t, err := time.Parse(time.RFC3339, date)
		if err != nil {
			continue
		}
		for _, n := range numbers {
			if strings.Contains(subject, "(#"+n+")") || strings.Contains(subject, "pull request #"+n+" ") {
				number, _ := strconv.Atoi(n)
				if merges[number].IsZero() {
					merges[number] = t
				}
			}
		}
	}
	return merges
}

// readRun reads the times from the record that clerk keeps of a run. A run that `clerk land`
// landed records the time of the land.
func (c *commands) readRun(path string) runTimes {
	var record struct {
		StartedAt  time.Time `json:"started_at"`
		FinishedAt time.Time `json:"finished_at"`
		Land       struct {
			Landed bool      `json:"landed"`
			At     time.Time `json:"at"`
		} `json:"land"`
	}
	data, err := os.ReadFile(path)
	if err != nil || json.Unmarshal(data, &record) != nil {
		return runTimes{}
	}
	t := runTimes{Started: record.StartedAt, Finished: record.FinishedAt}
	if record.Land.Landed {
		t.Landed = record.Land.At
	}
	return t
}

func (c *commands) openChart(root, path string) (string, error) {
	address := fmt.Sprintf("http://127.0.0.1:%d", c.chartPort)
	if !c.chartServerAnswers(address) {
		if err := c.startChartServer(address); err != nil {
			return "", err
		}
	}
	query := url.Values{"root": {root}}
	if path != "" {
		query.Set("feature", path)
	}
	page := address + "/?" + query.Encode()
	return page, c.openURL(page)
}

func (c *commands) chartServerAnswers(address string) bool {
	client := http.Client{Timeout: 500 * time.Millisecond}
	resp, err := client.Get(address + "/api/ping")
	if err != nil {
		return false
	}
	defer resp.Body.Close()
	body, _ := io.ReadAll(resp.Body)
	return resp.StatusCode == http.StatusOK && string(body) == pingAnswer
}

// startChartServer starts `tmux-deliverables serve` in a session of its own, so that it
// stays when the popup closes. It stops one minute after the last page closes.
func (c *commands) startChartServer(address string) error {
	self, err := os.Executable()
	if err != nil {
		return err
	}
	logPath := filepath.Join(os.TempDir(), "tmux-deliverables-serve.log")
	logFile, err := os.OpenFile(logPath, os.O_CREATE|os.O_WRONLY|os.O_APPEND, 0o644)
	if err != nil {
		return err
	}
	defer logFile.Close()
	cmd := exec.Command(self, "serve", "--port", strconv.Itoa(c.chartPort), "--idle", "1m")
	cmd.Stdout, cmd.Stderr = logFile, logFile
	cmd.SysProcAttr = &syscall.SysProcAttr{Setsid: true}
	if err := cmd.Start(); err != nil {
		return err
	}
	go func() { _ = cmd.Wait() }()
	for range 30 {
		time.Sleep(100 * time.Millisecond)
		if c.chartServerAnswers(address) {
			return nil
		}
	}
	return fmt.Errorf("the chart server did not answer at %s: see %s", address, logPath)
}

// run returns stdout. On a failure the error carries the last line the program wrote to
// stderr, which is where clerk, workmux and deliverable-open say why.
func run(dir, name string, args ...string) ([]byte, error) {
	cmd := exec.Command(name, args...)
	cmd.Dir = dir
	var stderr bytes.Buffer
	cmd.Stderr = &stderr
	out, err := cmd.Output()
	if err == nil {
		return out, nil
	}
	if line := firstOf(lastLine(stderr.String()), lastLine(string(out))); line != "" {
		return out, errors.New(line)
	}
	return out, err
}

func lastLine(text string) string {
	lines := strings.Split(strings.TrimRight(text, "\n "), "\n")
	return strings.TrimSpace(lines[len(lines)-1])
}

// lastLines keeps the last `n` lines, without the blank lines under the text.
func lastLines(text string, n int) string {
	lines := strings.Split(strings.TrimRight(text, "\n "), "\n")
	if len(lines) > n {
		lines = lines[len(lines)-n:]
	}
	return strings.Join(lines, "\n")
}
