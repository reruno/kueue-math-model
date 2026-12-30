package main

import (
	"os"
	"path/filepath"
	"sort"
	"strconv"
	"strings"
	"testing"

	"github.com/google/go-cmp/cmp"
)

// The test specs have one correct example of each field and one example of
// each error. The text "<- rule" marks the line of each expected problem.

// baseSpec is a contract: specSpec instantiates it.
const baseSpec = `---- MODULE Base ----
VARIABLES x
\* Code: Scheduler.admit, pkg/scheduler/scheduler.go:1300 <- legacy
\* @code: pkg/scheduler.Scheduler.admit <- contract-field
A == x' = 1
Next == A
====
`

const specSpec = `---- MODULE Spec ----
EXTENDS Naturals
(* @code: pkg/scheduler.Scheduler.admit *) \* <- field-place
VARIABLES
    \* The Workload object.
    \* @writes: api kueue.x-k8s.io/Workload
    reserved,  \* reserved[w]: QuotaReserved=True.
               \* The comment of a variable continues here.
    \* The scheduler cache.
    \* @writes: call pkg/cache/scheduler.Cache.AddOrUpdateWorkload
    \* @writes: call pkg/cache/scheduler.Cache.DeleteWorkload <- code-name
    cache,
    \* A model helper.
    \* @writes: none: the model tracks the patch
    \*       that is in flight.
    inflight,
    \* @writes: api batch/Cronjob <- writes-api
    job,
    \* A group without @writes.
    orphan <- variable-writes

vars == <<reserved, cache, inflight, job, orphan>>
Contract == INSTANCE Base

\* @not-modeled: pkg/controller/core.WorkloadReconciler.handleCreate: Init puts
\*       each Workload in the queue.
\* @not-modeled: pkg/workload: the model leaves out the package.
\* @not-modeled: pkg/nope: no such package <- code-name

Init == reserved = FALSE /\ cache = "none" /\ inflight = FALSE /\ orphan = 0

\* The scheduler reserves quota.
\* @code: pkg/scheduler.Scheduler.admit
\* @code: pkg/workload.Evict
\* Note: free text stays in a Note line.
Reserve == reserved' = TRUE /\ UNCHANGED <<cache, inflight, job, orphan>>

\* @see: Reserve <- field-format
Again == Reserve

\* @env: user: the user deletes the Workload.
Delete == reserved' = FALSE /\ UNCHANGED <<cache, inflight, job, orphan>>

Missing == cache' = "x" /\ UNCHANGED <<reserved, inflight, job, orphan>> \* <- action-anchor

\* @code: Scheduler.admit (pkg/scheduler/scheduler.go:1300) <- field-format
OldForm == inflight' = TRUE /\ UNCHANGED <<reserved, cache, job, orphan>> \* <- action-anchor

\* @code: pkg/scheduler.Scheduler.nope <- code-name
\*       more text <- field-format
Unknown == orphan' = 1 /\ UNCHANGED <<reserved, cache, inflight, job>>

\* @env: alien: a step of nobody <- field-format
\* @writes: api batch/Job <- field-place
Weird == UNCHANGED vars \* <- action-anchor

\* @code: pkg/scheduler.Scheduler.admit
NotAnAction == reserved

Step == Reserve \/ Again \/ Delete \/ Missing
Next == Step \/ OldForm \/ Unknown \/ Weird

ExtraMissing == job' = 1 /\ UNCHANGED <<reserved, cache, inflight, orphan>> \* <- action-anchor

ExtraNext == Next \/ ExtraMissing
====
`

// writeSpec writes a spec without the markers, and returns the expected
// problems as "<Module>:<line> <rule>".
func writeSpec(t *testing.T, dir, module, src string) []string {
	t.Helper()
	var clean, want []string
	for i, l := range strings.Split(src, "\n") {
		if j := strings.Index(l, "<- "); j >= 0 {
			want = append(want, module+":"+strconv.Itoa(i+1)+" "+strings.TrimSpace(l[j+3:]))
			l = strings.TrimRight(strings.TrimSuffix(strings.TrimRight(l[:j], " "), `\*`), " ")
		}
		clean = append(clean, l)
	}
	path := filepath.Join(dir, "tla-plus", module, module+".tla")
	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(path, []byte(strings.Join(clean, "\n")), 0o644); err != nil {
		t.Fatal(err)
	}
	return want
}

func testFuncs() map[string]*Func {
	return map[string]*Func{
		"(*k/pkg/scheduler.Scheduler).admit":                       {File: "pkg/scheduler/scheduler.go", pkg: "scheduler", recv: "Scheduler", name: "admit"},
		"k/pkg/workload.Evict":                                     {File: "pkg/workload/evict.go", pkg: "workload", name: "Evict"},
		"(*k/pkg/cache/scheduler.Cache).AddOrUpdateWorkload":       {File: "pkg/cache/scheduler/cache.go", pkg: "scheduler", recv: "Cache", name: "AddOrUpdateWorkload"},
		"(*k/pkg/controller/core.WorkloadReconciler).handleCreate": {File: "pkg/controller/core/workload_controller.go", pkg: "core", recv: "WorkloadReconciler", name: "handleCreate"},
	}
}

func TestLint(t *testing.T) {
	dir := t.TempDir()
	want := append(writeSpec(t, dir, "Base", baseSpec), writeSpec(t, dir, "Spec", specSpec)...)
	mods, err := ReadModules(dir)
	if err != nil {
		t.Fatal(err)
	}
	apis := map[string]bool{"kueue.x-k8s.io/Workload": true, "batch/Job": true}

	var got []string
	for _, p := range Lint(mods, testFuncs(), apis) {
		file, line, _ := strings.Cut(p.Pos, ":")
		got = append(got, strings.TrimSuffix(filepath.Base(file), ".tla")+":"+line+" "+p.Rule)
	}
	sort.Strings(got)
	sort.Strings(want)
	if diff := cmp.Diff(want, got); diff != "" {
		t.Errorf("Lint (-want +got):\n%s", diff)
	}

	// The drift tool reads the same fields, and resolves them.
	actions, err := ParseModel(dir)
	if err != nil {
		t.Fatal(err)
	}
	var keys []string
	for _, e := range Resolve(actions, testFuncs()) {
		if e.Action == "Spec!Reserve" || e.Action == "Spec!Delete" {
			keys = append(keys, e.Action+" "+e.Key+" "+e.Status)
		}
	}
	wantKeys := []string{
		"Spec!Reserve (*k/pkg/scheduler.Scheduler).admit ok",
		"Spec!Reserve k/pkg/workload.Evict ok",
	}
	if diff := cmp.Diff(wantKeys, keys); diff != "" {
		t.Errorf("Resolve (-want +got):\n%s", diff)
	}
	for _, a := range actions {
		if a.ID == "Spec!Delete" && !a.None {
			t.Errorf("Spec!Delete: want an environment step")
		}
	}
}

func TestLintFormatOnly(t *testing.T) {
	// Without the Kueue source, the lint does not check the names.
	dir := t.TempDir()
	writeSpec(t, dir, "S", "---- MODULE S ----\nVARIABLES\n    \\* @writes: call pkg/x.Cache.Nope\n    x\n\n"+
		"\\* @code: pkg/x.Nope.nope\nA == x' = 1\n\nNext == A\n====\n")
	mods, err := ReadModules(dir)
	if err != nil {
		t.Fatal(err)
	}
	if ps := Lint(mods, nil, nil); len(ps) != 0 {
		t.Errorf("Lint without a tree: want no problems, got %v", ps)
	}
}

func TestParseScope(t *testing.T) {
	dir := t.TempDir()
	writeSpec(t, dir, "Base", baseSpec)
	writeSpec(t, dir, "Spec", specSpec)
	got, missing, err := ParseScope(dir, testFuncs())
	if err != nil {
		t.Fatal(err)
	}
	want := &Scope{
		Calls:      map[string]string{"(*k/pkg/cache/scheduler.Cache).AddOrUpdateWorkload": "cache"},
		APIKinds:   map[string]string{"kueue.x-k8s.io/Workload": "reserved", "batch/Cronjob": "job"},
		NotModeled: map[string]string{"(*k/pkg/controller/core.WorkloadReconciler).handleCreate": "Init puts each Workload in the queue."},
		Outside:    []string{"sigs.k8s.io/kueue/pkg/nope", "sigs.k8s.io/kueue/pkg/workload"},
		Inside:     []string{"sigs.k8s.io/kueue/pkg/cache/scheduler", "sigs.k8s.io/kueue/pkg/scheduler", "sigs.k8s.io/kueue/pkg/workload"},
	}
	if diff := cmp.Diff(want, got); diff != "" {
		t.Errorf("ParseScope (-want +got):\n%s", diff)
	}
	if diff := cmp.Diff([]string{"pkg/cache/scheduler.Cache.DeleteWorkload"}, missing); diff != "" {
		t.Errorf("ParseScope missing names (-want +got):\n%s", diff)
	}
}

func TestReadModulesFindsNestedSpecs(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join("tla-plus", "Scheduler", "TAS", "Spreading.tla")
	full := filepath.Join(dir, path)
	if err := os.MkdirAll(filepath.Dir(full), 0o755); err != nil {
		t.Fatal(err)
	}
	for _, name := range []string{"Spreading", "MCSpreading", "Spreading_TTrace_1"} {
		sibling := filepath.Join(filepath.Dir(full), name+".tla")
		if err := os.WriteFile(sibling, []byte("---- MODULE "+name+" ----\n====\n"), 0o644); err != nil {
			t.Fatal(err)
		}
	}
	modules, err := ReadModules(dir)
	if err != nil {
		t.Fatal(err)
	}
	if len(modules) != 1 || modules[0].Path != filepath.ToSlash(path) {
		t.Fatalf("ReadModules returned %v, want only %s", modules, path)
	}
}
