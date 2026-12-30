// clerk-ui shows the work of one repo: its features, their stories, the deliverables of each
// story and the tasks of each deliverable. `clerk ui` starts it.
//
// The tree on the left holds the hierarchy that `clerk tree` prints, with the stories and
// the runs that no feature holds under a heading of their own. It shows the work under way,
// or all work. The panel on the right says more about the item under the cursor: an
// overview, with the tmux pane of its agent, and a timeline of its runs and lands. There a
// story is planned, taken through its gate, started and archived.
//
//	clerk ui popup <client> [<pane path>] [--all]
//	    open it in a tmux popup on that client; --all opens it on all work
//	clerk ui [--client <name>] [--path <dir>] [--all]
//	    run it in this terminal
//	clerk ui chart [--path <dir>] [<feature>]
//	    open the chart of a feature in the browser, and start the server of the page when
//	    none answers; with no feature, the page lists the features of the repo
//	clerk ui serve [--port <n>] [--idle <duration>]
//	    serve the chart page at http://127.0.0.1:<port>; with --idle, stop after that long
//	    with no page open
//
// CLERK_UI_LIMIT is the number of runs at the same time that the chart plans with; the
// default is 2. CLERK_UI_PORT is the port of the chart page; the default is 7468.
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
	verb, args := "", os.Args[1:]
	if len(args) > 0 {
		verb = args[0]
	}
	do := show
	switch verb {
	case "chart":
		do, args = openChartPage, args[1:]
	case "serve":
		do, args = serve, args[1:]
	case "popup":
		do, args = openPopup, args[1:]
	}
	if err := do(args); err != nil {
		fmt.Fprintln(os.Stderr, "clerk ui:", err)
		os.Exit(1)
	}
}

func show(args []string) error {
	flags := flag.NewFlagSet("clerk ui", flag.ExitOnError)
	client := flags.String("client", "", "the tmux client to switch when you go to a window")
	path := flags.String("path", ".", "a folder in the repo")
	all := flags.Bool("all", false, "open it on all work, and not on the work under way")
	_ = flags.Parse(args)
	root := mainRoot(*path)
	if root == "" {
		return fmt.Errorf("no git repo at %s", *path)
	}
	_, err := tea.NewProgram(newUI(newCommands(), *client, root, limit(), !*all), tea.WithAltScreen()).Run()
	return err
}

func openPopup(args []string) error {
	if len(args) == 0 {
		return errors.New("popup needs the name of a tmux client")
	}
	client, path, all := args[0], ".", ""
	for _, arg := range args[1:] {
		if arg == "--all" {
			all = " --all"
		} else {
			path = arg
		}
	}
	self, err := os.Executable()
	if err != nil {
		return err
	}
	if mainRoot(path) == "" {
		return exec.Command("tmux", "display-message", "-c", client, "clerk ui: no git repo at "+path).Run()
	}
	command := fmt.Sprintf("%s --client %s --path %s%s", quoted(self), quoted(client), quoted(path), all)
	return exec.Command("tmux", "display-popup", "-c", client, "-d", path, "-E", "-w", "96%", "-h", "92%",
		"-T", " clerk ui ", command).Run()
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
	page, err := newCommands().openChart(root, featurePath)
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
	s := newServer(newCommands(), *port, limit())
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

func limit() int {
	if n, err := strconv.Atoi(os.Getenv("CLERK_UI_LIMIT")); err == nil && n > 0 {
		return n
	}
	return 2
}

func chartPort() int {
	if n, err := strconv.Atoi(os.Getenv("CLERK_UI_PORT")); err == nil && n > 0 {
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
