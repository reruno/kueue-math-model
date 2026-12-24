package main

import (
	"flag"
	"fmt"
	"go/format"
	"os"
	"sort"
	"strconv"
	"strings"
)

// The actions of Lifecycle, by the actor that does them in a test.
var (
	// Kueue does these steps by itself, as soon as they are enabled. The
	// test also does PodStop as soon as it is enabled: it acts as the Job
	// controller, which deletes the Pods of a suspended Job at once. Write 3
	// of Job.Stop needs status.active = 0 (the API server makes the Pod
	// template mutable only then, on Kubernetes 1.36 and later), so Kueue
	// sees the Job as suspended only after these Pod stops.
	kueueActions = map[string]bool{
		"Reserve": true, "AdmitAfterChecks": true, "StartJob": true, "StopJob": true,
		"ReleaseAfterEviction": true, "MarkFinished": true, "EvictInactive": true, "ReleaseDeleted": true,
		"PodStop": true,
	}
	// The test does these steps: it acts as the user, the evictor, and the
	// Job controller with the kubelet. The value is the variable that the
	// step changes, to find its Workload.
	envActions = map[string]string{
		"Deactivate": "active", "Reactivate": "active", "Evict": "evicted",
		"PodStart": "running", "JobComplete": "jobDone",
		"DeleteWorkload": "deleting",
	}
	// A test cannot make these steps: FailToStart needs a permanent API
	// error, UnreserveOnQueueStop needs a stopped queue (the model has no
	// queue state, so it cannot tell when the test starts the queue
	// again), and Terminate is the stutter at the end.
	droppedActions = map[string]bool{"FailToStart": true, "UnreserveOnQueueStop": true, "Terminate": true}
)

// genStep is one step of a generated test: the test does action for the
// Workload w, then waits until Kueue reaches the state want. Kueue can
// also reach one of the states alt: the model allows it, but the test
// then stops, because its next steps need want.
type genStep struct {
	action, w string
	want      map[string]wlState
	alt       []map[string]wlState
}

type genTest struct {
	counts map[string]int
	start  genStep // the state after the creation of the Jobs
	steps  []genStep
}

// envEdge is a step of the test between two stable states: states where
// Kueue has no enabled step.
type envEdge struct {
	from, to  string
	action, w string
	alt       []string
}

func cmdGen(args []string) error {
	fs := flag.NewFlagSet("gen", flag.ExitOnError)
	dot := fs.String("dot", "", "the state graph of TLC (-dump dot,actionlabels)")
	out := fs.String("out", "", "the generated Go test file")
	quota := fs.Int("quota", 0, "the nominal quota of the configuration, in Pods")
	maxLen := fs.Int("max-steps", 10, "the maximum number of test steps in one test")
	fs.Parse(args)
	g, err := readGraph(*dot)
	if err != nil {
		return err
	}
	tests, stats, err := generate(g, *maxLen)
	if err != nil {
		return err
	}
	src, err := format.Source([]byte(goTestFile(tests, *quota)))
	if err != nil {
		return err
	}
	if err := os.WriteFile(*out, src, 0o644); err != nil {
		return err
	}
	fmt.Println(stats)
	return nil
}

func (g *graph) workloads() []string {
	for _, s := range g.states {
		var ws []string
		for w := range fn(s["count"]) {
			ws = append(ws, w)
		}
		sort.Strings(ws)
		return ws
	}
	return nil
}

// project gives the state of each Workload in the graph state s.
func (g *graph) project(s string) map[string]wlState {
	vars := g.states[s]
	get := func(name string) map[string]string { return fn(vars[name]) }
	num := func(v string) int { n, _ := strconv.Atoi(v); return n }
	out := map[string]wlState{}
	for _, w := range g.workloads() {
		out[w] = wlState{
			Count:       num(get("count")[w]),
			Active:      get("active")[w] == "TRUE",
			Reserved:    get("reserved")[w] == "TRUE",
			Admission:   num(get("admission")[w]),
			Admitted:    get("admitted")[w] == "TRUE",
			Evicted:     get("evicted")[w] == "TRUE",
			Finished:    get("finished")[w] == "TRUE",
			Deleting:    get("deleting")[w] == "TRUE",
			Suspended:   get("suspended")[w] == "TRUE",
			Running:     num(get("running")[w]),
			JobDone:     get("jobDone")[w] == "TRUE",
			Parallelism: num(get("parallelism")[w]),
		}
	}
	return out
}

// reservesDeleted tells if e reserves quota for a deleted Workload.
// Lifecycle allows it, because an admission patch in flight can do it
// (see Schedulable). The queue does not hold a deleted Workload, so Kueue
// does not do this step at once, and the generator does not wait for it.
func reservesDeleted(g *graph, e edge) bool {
	if actionName(e.action) != "Reserve" {
		return false
	}
	from, to := g.project(e.from), g.project(e.to)
	for w, s := range from {
		if s.Deleting && !s.Reserved && to[w].Reserved {
			return true
		}
	}
	return false
}

func actionName(label string) string {
	if i := strings.IndexByte(label, '('); i >= 0 {
		return label[:i]
	}
	return label
}

// generate makes one test for each step of the test between stable
// states: the shortest path from a start state, then the step. It drops
// a test that is the start of a longer test.
func generate(g *graph, maxLen int) ([]genTest, string, error) {
	kueueNext := map[string][]string{}
	var envEdges []edge
	for _, e := range g.edges {
		a := actionName(e.action)
		switch {
		case kueueActions[a]:
			if e.from != e.to && !reservesDeleted(g, e) {
				kueueNext[e.from] = append(kueueNext[e.from], e.to)
			}
		case envActions[a] != "":
			envEdges = append(envEdges, edge{e.from, e.to, a})
		case droppedActions[a]:
		default:
			return nil, "", fmt.Errorf("unknown action %q: add it to gen.go", e.action)
		}
	}
	stable := func(s string) bool { return len(kueueNext[s]) == 0 }
	// closure gives the stable states that Kueue can reach from s.
	closure := func(s string) []string {
		seen := map[string]bool{s: true}
		stack := []string{s}
		var out []string
		for len(stack) > 0 {
			x := stack[len(stack)-1]
			stack = stack[:len(stack)-1]
			if stable(x) {
				out = append(out, x)
			}
			for _, y := range kueueNext[x] {
				if !seen[y] {
					seen[y] = true
					stack = append(stack, y)
				}
			}
		}
		sort.Strings(out)
		return out
	}
	// The steps of the test from each stable state.
	steps := map[string][]envEdge{}
	nSteps := 0
	for _, e := range envEdges {
		if !stable(e.from) {
			continue
		}
		w := changedWorkload(g, e)
		outs := closure(e.to)
		for _, to := range outs {
			steps[e.from] = append(steps[e.from], envEdge{e.from, to, e.action, w, without(outs, to)})
			nSteps++
		}
	}
	// Breadth-first search from the start states.
	type node struct {
		state string
		start string // the initial state of the spec
		prev  *node
		via   *envEdge
		depth int
	}
	visited := map[string]*node{}
	var queue []*node
	sort.Strings(g.init)
	for _, i := range g.init {
		for _, s := range closure(i) {
			if visited[s] == nil {
				n := &node{state: s, start: i}
				visited[s] = n
				queue = append(queue, n)
			}
		}
	}
	for len(queue) > 0 {
		n := queue[0]
		queue = queue[1:]
		for i := range steps[n.state] {
			e := &steps[n.state][i]
			if visited[e.to] == nil && n.depth+1 < maxLen {
				m := &node{state: e.to, start: n.start, prev: n, via: e, depth: n.depth + 1}
				visited[e.to] = m
				queue = append(queue, m)
			}
		}
	}
	var tests []genTest
	reached := 0
	for _, from := range sortedKeys(steps) {
		n := visited[from]
		if n == nil {
			continue
		}
		for i := range steps[from] {
			reached++
			var path []*envEdge
			for m := n; m.via != nil; m = m.prev {
				path = append([]*envEdge{m.via}, path...)
			}
			path = append(path, &steps[from][i])
			first := n
			for first.prev != nil {
				first = first.prev
			}
			t := genTest{counts: map[string]int{}}
			for w, s := range g.project(first.start) {
				t.counts[w] = s.Count
			}
			starts := closure(first.start)
			t.start = genStep{want: g.project(first.state)}
			for _, s := range without(starts, first.state) {
				t.start.alt = append(t.start.alt, g.project(s))
			}
			for _, e := range path {
				st := genStep{action: e.action, w: e.w, want: g.project(e.to)}
				for _, s := range e.alt {
					st.alt = append(st.alt, g.project(s))
				}
				t.steps = append(t.steps, st)
			}
			tests = append(tests, t)
		}
	}
	tests = dropPrefixes(tests)
	stats := fmt.Sprintf("%d states, %d stable states, %d test steps between stable states, %d reachable within %d steps, %d tests",
		len(g.states), countStable(g, stable), nSteps, reached, maxLen, len(tests))
	return tests, stats, nil
}

func countStable(g *graph, stable func(string) bool) int {
	n := 0
	for s := range g.states {
		if stable(s) {
			n++
		}
	}
	return n
}

// changedWorkload gives the Workload whose variable the step e changes.
func changedWorkload(g *graph, e edge) string {
	v := envActions[e.action]
	a, b := fn(g.states[e.from][v]), fn(g.states[e.to][v])
	for _, w := range g.workloads() {
		if a[w] != b[w] {
			return w
		}
	}
	return ""
}

func without(xs []string, x string) []string {
	var out []string
	for _, y := range xs {
		if y != x {
			out = append(out, y)
		}
	}
	return out
}

func sortedKeys[V any](m map[string]V) []string {
	ks := make([]string, 0, len(m))
	for k := range m {
		ks = append(ks, k)
	}
	sort.Strings(ks)
	return ks
}

// dropPrefixes drops each test whose steps are the start of another test.
func dropPrefixes(tests []genTest) []genTest {
	key := func(t genTest) string {
		parts := []string{fmt.Sprint(t.counts), fmt.Sprint(t.start.want)}
		for _, s := range t.steps {
			parts = append(parts, s.action+" "+s.w+" "+fmt.Sprint(s.want))
		}
		return strings.Join(parts, "\n")
	}
	keys := make([]string, len(tests))
	for i, t := range tests {
		keys[i] = key(t)
	}
	var out []genTest
	seen := map[string]bool{}
	for i, t := range tests {
		if seen[keys[i]] {
			continue
		}
		seen[keys[i]] = true
		prefix := false
		for j := range tests {
			if i != j && len(keys[j]) > len(keys[i]) && strings.HasPrefix(keys[j], keys[i]+"\n") {
				prefix = true
				break
			}
		}
		if !prefix {
			out = append(out, t)
		}
	}
	return out
}
