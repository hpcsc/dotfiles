package main

// runner reads the work, the windows and the agents, and acts on them. The screen calls it
// from commands, away from the update loop, because each call starts other programs.
type runner interface {
	// work is the hierarchy of the repo, after a fetch of the default branch when asked.
	work(root string, fetch bool) (work, error)
	runs(root string) ([]runRecord, error)
	decisions(root string) ([]decision, error)
	// markReviewed marks a decision of the story in that folder, or takes the mark away.
	markReviewed(root, folder string, id int, undo bool) error
	// windows reads the part that changes from second to second: the panes, the main checkout
	// of each pane, and the agents.
	windows() ([]pane, map[string]string, []agent)
	capture(pane string, lines int) string
	// runTimes are the times of the run of each deliverable, by its branch: from the clerk
	// record of the run, and from the history of the default branch.
	runTimes(root string, ds []*deliverable) map[string]runTimes

	switchTo(client, target string) error
	// open opens or starts a deliverable that has no window, and says what it did.
	open(client string, d *deliverable) (string, error)
	// start starts a deliverable in a background window, and says what it did.
	start(d *deliverable, gears bool) (string, error)
	// claudeWindow opens a window named `name` in the session of the client, with Claude
	// started on `prompt`, unless one with that name is open already. It returns the target.
	claudeWindow(client, root, name, prompt string) (string, error)
	openURL(url string) error
	closeWindow(root, handle string) error
	archive(root, planPath string, force bool) error

	// openChart opens the chart page of a feature in the browser, and returns its address.
	// It starts the server of the page when no server answers. With no path, the page lists
	// the features of the repo.
	openChart(root, path string) (string, error)
	// features and feature are what the chart page reads.
	features(root string) ([]feature, error)
	feature(root, path string) (feature, error)
}
