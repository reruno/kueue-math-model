package main

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestKnownMismatches(t *testing.T) {
	path := filepath.Join(t.TempDir(), "known.txt")
	err := os.WriteFile(path, []byte(`# The test writes the reservation.
explains write \d+: update Workload/status core-[a-z0-9]{5}/.* \| reserved\[w\d\]: FALSE -> TRUE

`), 0o644)
	if err != nil {
		t.Fatal(err)
	}
	known, err := readKnown(path)
	if err != nil {
		t.Fatal(err)
	}
	if len(known) != 1 {
		t.Fatalf("readKnown: %d expressions, want 1", len(known))
	}
	for name, tc := range map[string]struct {
		detail []string
		known  bool
	}{
		"known": {[]string{
			"no step of Lifecycle explains write 4: update Workload/status core-x7k2p/job-a-1",
			"reserved[w1]: FALSE -> TRUE",
		}, true},
		"other namespace": {[]string{
			"no step of Lifecycle explains write 4: update Workload/status sched-x7k2p/job-a-1",
			"reserved[w1]: FALSE -> TRUE",
		}, false},
		"other variable": {[]string{
			"no step of Lifecycle explains write 4: update Workload/status core-x7k2p/job-a-1",
			"admitted[w1]: FALSE -> TRUE",
		}, false},
	} {
		if got := matchKnown(tc.detail, known) != ""; got != tc.known {
			t.Errorf("%s: known = %v, want %v", name, got, tc.known)
		}
	}
}

func TestSummaryCountsKnown(t *testing.T) {
	tr := Trace{Header: Header{Trace: "a1-cq", Scope: "full", Workloads: []string{"w1"}}, Lines: make([]Line, 3)}
	got := summary([]result{
		{trace: tr, ok: true},
		{trace: tr, detail: []string{"x | y"}, known: "x"},
		{trace: tr, detail: []string{"z"}},
	})
	if !strings.Contains(got, "3 traces (3 with the quota check), 6 writes, 2 mismatches (1 known, 1 new).") {
		t.Errorf("summary does not count the known mismatch:\n%s", got)
	}
	if !strings.Contains(got, "known (`x`): x \\| y") {
		t.Errorf("summary does not mark the known mismatch, or does not escape |:\n%s", got)
	}
}
