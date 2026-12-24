package main

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
)

// dotState gives a node of a TLC state graph for one Workload w1 with the
// changed values of the variables.
func dotState(id string, init bool, set map[string]string) string {
	vals := map[string]string{
		"count": "1", "active": "TRUE", "reserved": "FALSE", "admission": "0", "admitted": "FALSE",
		"evicted": "FALSE", "finished": "FALSE", "deleting": "FALSE", "created": "TRUE", "replFor": `"none"`,
		"suspended": "TRUE", "running": "0", "jobDone": "FALSE", "parallelism": "1",
	}
	for k, v := range set {
		vals[k] = v
	}
	var lines []string
	for _, k := range []string{"count", "active", "reserved", "admission", "admitted", "evicted", "finished",
		"deleting", "created", "replFor", "suspended", "running", "jobDone", "parallelism"} {
		lines = append(lines, `/\\ `+k+` = (w1 :> `+strings.ReplaceAll(vals[k], `"`, `\"`)+`)`)
	}
	// TLC ends the line of a state that is not initial with "];".
	end := "];"
	if init {
		end = ",style = filled]"
	}
	return id + ` [label="` + strings.Join(lines, `\n`) + `"` + end
}

func TestGenerate(t *testing.T) {
	reserved := map[string]string{"reserved": "TRUE", "admission": "1", "admitted": "TRUE"}
	started := map[string]string{"reserved": "TRUE", "admission": "1", "admitted": "TRUE", "suspended": "FALSE"}
	running := map[string]string{"reserved": "TRUE", "admission": "1", "admitted": "TRUE", "suspended": "FALSE", "running": "1"}
	done := map[string]string{"reserved": "TRUE", "admission": "1", "admitted": "TRUE", "suspended": "FALSE", "jobDone": "TRUE"}
	finished := map[string]string{"reserved": "TRUE", "admission": "1", "admitted": "TRUE", "suspended": "FALSE", "jobDone": "TRUE", "finished": "TRUE"}
	dot := strings.Join([]string{
		"strict digraph DiskGraph {",
		dotState("-1", true, nil),
		dotState("2", false, reserved),
		dotState("3", false, started),
		dotState("4", false, running),
		dotState("5", false, done),
		dotState("6", false, finished),
		`-1 -> 2 [label="Reserve(w1)",color="black",fontcolor="black"];`,
		`2 -> 3 [label="StartJob",color="black",fontcolor="black"];`,
		`3 -> 4 [label="PodStart",color="black",fontcolor="black"];`,
		`4 -> 5 [label="JobComplete",color="black",fontcolor="black"];`,
		`5 -> 6 [label="MarkFinished",color="black",fontcolor="black"];`,
		`6 -> 6 [label="Terminate",color="black",fontcolor="black"];`,
		"}",
	}, "\n")
	path := filepath.Join(t.TempDir(), "states.dot")
	if err := os.WriteFile(path, []byte(dot), 0o644); err != nil {
		t.Fatal(err)
	}
	g, err := readGraph(path)
	if err != nil {
		t.Fatal(err)
	}
	if len(g.states) != 6 || len(g.init) != 1 || len(g.edges) != 6 {
		t.Fatalf("graph: %d states, %d initial, %d edges; want 6, 1, 6", len(g.states), len(g.init), len(g.edges))
	}
	tests, _, err := generate(g, 10)
	if err != nil {
		t.Fatal(err)
	}
	// Kueue starts the Job by itself; the test starts a Pod and completes
	// the Job, and Kueue finishes the Workload.
	if len(tests) != 1 || len(tests[0].steps) != 2 {
		t.Fatalf("got %d tests, want 1 test with 2 steps: %+v", len(tests), tests)
	}
	tt := tests[0]
	if tt.start.want["w1"].Suspended {
		t.Errorf("start = %+v, want the started Job", tt.start.want["w1"])
	}
	if tt.steps[0].action != "PodStart" || tt.steps[1].action != "JobComplete" || !tt.steps[1].want["w1"].Finished {
		t.Errorf("steps = %+v", tt.steps)
	}
	src := goTestFile(tests, 1)
	if !strings.Contains(src, `ginkgo.Entry("t001 map[w1:1]: PodStart(w1), JobComplete(w1)"`) {
		t.Errorf("generated file:\n%s", src)
	}
}

// TestGenerateDeletedReserve: Lifecycle allows Reserve for a deleted
// Workload (an admission patch in flight). The generator does not wait
// for it, so the state after ReleaseDeleted is stable.
func TestGenerateDeletedReserve(t *testing.T) {
	deleted := map[string]string{"deleting": "TRUE"}
	again := map[string]string{"deleting": "TRUE", "reserved": "TRUE", "admission": "1"}
	dot := strings.Join([]string{
		"strict digraph DiskGraph {",
		dotState("-1", true, nil),
		dotState("2", false, deleted),
		dotState("3", false, again),
		`-1 -> 2 [label="DeleteWorkload(w1)",color="black",fontcolor="black"];`,
		`2 -> 3 [label="Reserve(w1)",color="black",fontcolor="black"];`,
		`3 -> 2 [label="ReleaseDeleted(w1)",color="black",fontcolor="black"];`,
		"}",
	}, "\n")
	path := filepath.Join(t.TempDir(), "states.dot")
	if err := os.WriteFile(path, []byte(dot), 0o644); err != nil {
		t.Fatal(err)
	}
	g, err := readGraph(path)
	if err != nil {
		t.Fatal(err)
	}
	tests, _, err := generate(g, 10)
	if err != nil {
		t.Fatal(err)
	}
	if len(tests) != 1 || len(tests[0].steps) != 1 || !tests[0].steps[0].want["w1"].Deleting || tests[0].steps[0].want["w1"].Reserved {
		t.Fatalf("got %+v, want one test: DeleteWorkload, then the deleted Workload without a reservation", tests)
	}
}
