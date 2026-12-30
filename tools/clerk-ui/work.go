package main

import (
	"encoding/json"
	"strconv"
	"time"
)

// work is what `clerk tree` prints: the features of the repo with everything under them,
// and the stories and runs that no feature holds.
type work struct {
	Root           string    `json:"root"`
	Features       []feature `json:"features"`
	WithoutFeature []*plan   `json:"without_feature"`
}

type task struct {
	N           int      `json:"n"`
	Title       string   `json:"title"`
	Done        bool     `json:"done"`
	Certainty   string   `json:"certainty"`
	BlastRadius string   `json:"blast_radius"`
	DependsOn   []int    `json:"depends_on"`
	Files       []string `json:"affected_files"`
	Patterns    []string `json:"patterns_to_follow"`
}

type goal struct {
	ID    string `json:"id"`
	Text  string `json:"text"`
	State string `json:"state"`
}

// asStory gives a plan the shape of a story of a feature, so that the tree shows both alike.
func (p *plan) asStory(root string) *featureStory {
	p.root = root
	st := &featureStory{
		ID: labelOf(p), Key: p.Path, Title: p.Story, Ticket: p.Ticket, State: p.State, Evidence: p.Evidence,
		Plans: []string{p.Path}, Deliverables: p.Deliverables, request: p.Request,
	}
	for _, raw := range p.Deliverables {
		d := &deliverable{Wave: 1}
		if json.Unmarshal(raw, d) != nil {
			continue
		}
		d.raw, d.plan, d.PlanPath, d.StorySlug = raw, p, p.Path, p.Slug
		st.deliverables = append(st.deliverables, d)
	}
	markStacks(st.deliverables)
	return st
}

// runRecord is one row of `clerk runs`. Its name is the branch of the deliverable it built.
type runRecord struct {
	Run        string    `json:"run"`
	StartedAt  time.Time `json:"started_at"`
	FinishedAt time.Time `json:"finished_at"`
	Seconds    int       `json:"seconds"`
	Steps      []runStep `json:"steps"`
	Tasks      []runTask `json:"tasks"`
	Tokens     *struct {
		Output int `json:"output"`
		Turns  int `json:"turns"`
	} `json:"tokens"`
	Audit struct {
		Rounds []struct {
			Seconds  int     `json:"seconds"`
			Findings int     `json:"findings"`
			Cost     float64 `json:"cost_usd"`
		} `json:"rounds"`
		Findings   int            `json:"findings"`
		Cost       float64        `json:"cost_usd"`
		Severities map[string]int `json:"severities"`
	} `json:"audit"`
}

type runStep struct {
	Step    string    `json:"step"`
	Start   time.Time `json:"start"`
	Seconds *int      `json:"seconds"`
}

type runTask struct {
	Task    string `json:"task"`
	Seconds *int   `json:"seconds"`
}

func (r *runRecord) secondsOfTask(n int) (int, bool) {
	for _, t := range r.Tasks {
		if t.Task == strconv.Itoa(n) && t.Seconds != nil {
			return *t.Seconds, true
		}
	}
	return 0, false
}
