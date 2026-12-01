// tmux-deliverables shows the deliverables of the stories in flight, in two views.
//
// The board shows each story under way, in every repo with a tmux pane and every repo
// under the project roots with a live story: a plan, or a breakdown that no plan holds.
// Each story is a heading over its deliverables, and a breakdown is the one deliverable of
// its story. A row shows the state from `clerk story`, the PR, the tmux window that holds
// the worktree, the state of the agent in that window, and what the deliverable needs from
// a person. Windows with an agent and no deliverable come last.
//
// The planner shows the features of the repo of the pane from `clerk feature list`: each
// proposal, and each stories file that names no proposal, with the counts of its stories
// and its goals. A feature opens as its stories, with their state from `clerk feature`, and the
// deliverables of each story. There a story is planned, taken through its gate, and
// started. Tab switches the view.
//
// In the planner, t draws the chart of the feature: a lane for each story, with a bar for
// each deliverable from the start of its run to its land on the default branch, and the
// planned bars after now. The chart hides the merged stories at first, and d shows them.
// o opens the same chart as a page in the browser.
//
//	tmux-deliverables popup <client> [<pane path>] [--features]
//	    open it in a tmux popup on that client; --features opens the planner first
//	tmux-deliverables [--client <name>] [--path <dir>] [--features]
//	    run it in this terminal
//	tmux-deliverables chart [--path <dir>] [<feature>]
//	    open the chart of a feature in the browser, and start the server of the page when
//	    none answers; with no feature, the page lists the features of the repo
//	tmux-deliverables serve [--port <n>] [--idle <duration>]
//	    serve the chart page at http://127.0.0.1:<port>; with --idle, stop after that long
//	    with no page open
//
// TMUX_DELIVERABLES_ROOTS sets the project roots, separated by colons; the default is
// ~/Workspace/Code and ~/Personal/Code. TMUX_DELIVERABLES_LIMIT is the number of runs at
// the same time that the planner shows beside the runs under way; the default is 2.
// TMUX_DELIVERABLES_PORT is the port of the chart page; the default is 7468.
package main

import (
	"errors"
	"flag"
	"fmt"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"time"

	tea "github.com/charmbracelet/bubbletea"
)

func main() {
	extendPath()
	if len(os.Args) >= 2 && (os.Args[1] == "chart" || os.Args[1] == "serve") {
		do := openChartPage
		if os.Args[1] == "serve" {
			do = serve
		}
		if err := do(os.Args[2:]); err != nil {
			fmt.Fprintln(os.Stderr, "tmux-deliverables:", err)
			os.Exit(1)
		}
		return
	}
	if len(os.Args) >= 3 && os.Args[1] == "popup" {
		path, features := ".", false
		for _, arg := range os.Args[3:] {
			if arg == "--features" {
				features = true
			} else {
				path = arg
			}
		}
		if err := openPopup(os.Args[2], path, features); err != nil {
			fmt.Fprintln(os.Stderr, "tmux-deliverables:", err)
			os.Exit(1)
		}
		return
	}
	client := flag.String("client", "", "the tmux client to switch when you go to a window")
	path := flag.String("path", ".", "a folder in the repo whose features the planner shows")
	features := flag.Bool("features", false, "open the planner first")
	flag.Parse()

	run := newCommands(projectRoots())
	root := mainRoot(*path)
	active := boardID
	if *features {
		if root == "" {
			fmt.Fprintln(os.Stderr, "tmux-deliverables: no git repo at", *path)
			os.Exit(1)
		}
		active = plannerID
	}
	a := newApp(newBoardView(run, *client), newPlannerView(run, *client, root, limit()), root != "", active)
	if _, err := tea.NewProgram(a, tea.WithAltScreen()).Run(); err != nil {
		fmt.Fprintln(os.Stderr, "tmux-deliverables:", err)
		os.Exit(1)
	}
}

func openPopup(client, path string, features bool) error {
	self, err := os.Executable()
	if err != nil {
		return err
	}
	command := fmt.Sprintf("%s --client %s --path %s", quoted(self), quoted(client), quoted(path))
	if features {
		command += " --features"
	}
	return exec.Command("tmux", "display-popup", "-c", client, "-d", path, "-E", "-w", "92%", "-h", "85%",
		"-T", " Deliverables ", command).Run()
}

func openChartPage(args []string) error {
	flags := flag.NewFlagSet("chart", flag.ExitOnError)
	path := flags.String("path", ".", "a folder in the repo of the feature")
	_ = flags.Parse(args)
	root := mainRoot(*path)
	if root == "" {
		return fmt.Errorf("no git repo at %s", *path)
	}
	featurePath := ""
	if flags.NArg() > 0 {
		abs, err := filepath.Abs(flags.Arg(0))
		if err != nil {
			return err
		}
		if real, err := filepath.EvalSymlinks(abs); err == nil {
			abs = real
		}
		if featurePath, err = filepath.Rel(root, abs); err != nil {
			return err
		}
	}
	page, err := newCommands(projectRoots()).openChart(root, featurePath)
	if err != nil {
		return err
	}
	fmt.Println(page)
	return nil
}

func serve(args []string) error {
	flags := flag.NewFlagSet("serve", flag.ExitOnError)
	port := flags.Int("port", chartPort(), "the port on 127.0.0.1")
	idle := flags.Duration("idle", 0, "stop after this long with no page open; 0 serves until a signal stops it")
	_ = flags.Parse(args)
	s := newServer(newCommands(projectRoots()), *port, limit())
	srv := &http.Server{Addr: fmt.Sprintf("127.0.0.1:%d", *port), Handler: s, ReadHeaderTimeout: 10 * time.Second}
	if *idle > 0 {
		go func() {
			for range time.Tick(10 * time.Second) {
				if s.mustStop(*idle) {
					_ = srv.Close()
				}
			}
		}()
	}
	fmt.Printf("the chart page is at http://127.0.0.1:%d\n", *port)
	if err := srv.ListenAndServe(); !errors.Is(err, http.ErrServerClosed) {
		return err
	}
	return nil
}

func quoted(s string) string { return "'" + strings.ReplaceAll(s, "'", `'\''`) + "'" }

func projectRoots() []string {
	if roots := os.Getenv("TMUX_DELIVERABLES_ROOTS"); roots != "" {
		return strings.Split(roots, ":")
	}
	home, _ := os.UserHomeDir()
	return []string{filepath.Join(home, "Workspace", "Code"), filepath.Join(home, "Personal", "Code")}
}

func limit() int {
	if n, err := strconv.Atoi(os.Getenv("TMUX_DELIVERABLES_LIMIT")); err == nil && n > 0 {
		return n
	}
	return 2
}

func chartPort() int {
	if n, err := strconv.Atoi(os.Getenv("TMUX_DELIVERABLES_PORT")); err == nil && n > 0 {
		return n
	}
	return 7468
}

// extendPath adds the tool folders that a tmux key binding lacks: the tmux server's PATH
// has no mise shims, no ~/.local/bin and no Homebrew. They go last, so that a caller's
// own PATH still decides.
func extendPath() {
	home, _ := os.UserHomeDir()
	dirs := []string{
		filepath.Join(home, ".local", "share", "mise", "shims"),
		filepath.Join(home, ".local", "bin"),
		"/opt/homebrew/bin",
	}
	path := os.Getenv("PATH")
	for _, d := range dirs {
		if _, err := os.Stat(d); err == nil {
			path += string(os.PathListSeparator) + d
		}
	}
	os.Setenv("PATH", path)
}
