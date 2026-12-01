package main

import (
	"encoding/json"
	"strings"
)

// feature is what `clerk feature list` prints for each feature of a repo and, for the feature
// that is open, what `clerk feature <path>` prints: its stories and the runs under way.
type feature struct {
	Path          string         `json:"feature"`
	Title         string         `json:"title"`
	State         string         `json:"state"`
	Evidence      string         `json:"evidence"`
	StoriesFiles  []string       `json:"stories_files"`
	StoriesTotal  int            `json:"stories_total"`
	StoriesMerged int            `json:"stories_merged"`
	GoalsTotal    int            `json:"goals_total"`
	GoalsDone     int            `json:"goals_done"`
	StoryKeys     []string       `json:"story_keys"`
	StoryTickets  []string       `json:"story_tickets"`
	Stories       []featureStory `json:"stories"`
	Running       []string       `json:"running"`
}

// readDeliverables turns the deliverables of each story, as `clerk feature` prints them, into
// deliverables of the plans of the repo at `root`.
func (f *feature) readDeliverables(root string) {
	plans := map[string]*plan{}
	for i := range f.Stories {
		st := &f.Stories[i]
		st.deliverables = nil
		for _, raw := range st.Deliverables {
			d := &deliverable{Wave: 1}
			if json.Unmarshal(raw, d) != nil {
				continue
			}
			if plans[d.PlanPath] == nil {
				plans[d.PlanPath] = &plan{Path: d.PlanPath, Slug: d.StorySlug, root: root}
			}
			d.raw, d.plan = raw, plans[d.PlanPath]
			st.deliverables = append(st.deliverables, d)
		}
		markStacks(st.deliverables)
	}
}

// storyName is the ID of a story, or its key when the feature has more than one stories
// file, where two stories can have one ID.
func (f feature) storyName(key string) string {
	if _, id, ok := strings.Cut(key, "/"); ok && len(f.StoriesFiles) <= 1 {
		return id
	}
	return key
}

type featureStory struct {
	ID           string            `json:"id"`
	Key          string            `json:"key"`
	Title        string            `json:"title"`
	Ticket       string            `json:"ticket"`
	StoriesFile  string            `json:"stories_file"`
	Goals        []string          `json:"goals"`
	State        string            `json:"state"`
	Step         int               `json:"step"`
	Critical     bool              `json:"critical"`
	Unblocks     int               `json:"unblocks"`
	DependsOn    []string          `json:"depends_on"`
	BlockedBy    []string          `json:"blocked_by"`
	Dependents   []string          `json:"dependents"`
	Evidence     string            `json:"evidence"`
	Plans        []string          `json:"plans"`
	Deliverables []json.RawMessage `json:"deliverables"`

	deliverables []*deliverable
	orchestrator *window
	colour       string
}
