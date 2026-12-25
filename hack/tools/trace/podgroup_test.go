package main

import (
	"fmt"
	"strings"
	"testing"
)

func TestPodGroupProjection(t *testing.T) {
	pod := func(rv int, name, verb, phase, gates, finalizers string) string {
		obj := fmt.Sprintf(`{"kind":"Pod","metadata":{"name":%q,"namespace":"ns","uid":%q,"resourceVersion":"%d","labels":{"kueue.x-k8s.io/pod-group-name":"ignored"},"annotations":{"kueue.x-k8s.io/pod-group-name":"group","kueue.x-k8s.io/pod-group-total-count":"2","kueue.x-k8s.io/pod-group-fast-admission":"true"},"finalizers":%s},"spec":{"schedulingGates":%s},"status":{"phase":%q}}`,
			name, name, rv, finalizers, gates, phase)
		return auditLine(verb, "", "pods", "", "ns", name, obj)
	}
	workload := func(rv int, verb, status string) string {
		obj := fmt.Sprintf(`{"kind":"Workload","metadata":{"name":"group","namespace":"ns","uid":"w","resourceVersion":"%d","annotations":{"kueue.x-k8s.io/is-group-workload":"true"}},"spec":{"podSets":[{"count":2}]},"status":{%s}}`, rv, status)
		return auditLine(verb, "kueue.x-k8s.io", "workloads", "", "ns", "group", obj)
	}
	gate, finalizer := `[{"name":"kueue.x-k8s.io/admission"}]`, `["kueue.x-k8s.io/managed"]`
	log := strings.Join([]string{
		// Record order can differ from resourceVersion order.
		workload(2, "create", ""),
		pod(1, "p1", "create", "Pending", gate, finalizer),
		workload(3, "patch", reservedStatus),
		pod(4, "p1", "patch", "Pending", "[]", finalizer),
		pod(5, "p2", "create", "Pending", gate, finalizer),
		pod(6, "p1", "update", "Succeeded", "[]", finalizer),
		pod(7, "p1", "delete", "Succeeded", "[]", finalizer),
		pod(8, "p2", "patch", "Pending", "[]", finalizer),
	}, "\n")
	events, err := parseAudit(strings.NewReader(log))
	if err != nil {
		t.Fatal(err)
	}
	traces := convertPodGroups("a1", events)
	if len(traces) != 1 {
		t.Fatalf("got %d traces, want 1", len(traces))
	}
	tr := traces[0]
	if h := tr.Header; tr.Skip != "" || !h.FastGroup || h.PodBudget != 2 || h.Trace != "a1-ns.group" {
		t.Fatalf("got header %+v, skip %q", h, tr.Skip)
	}
	if len(tr.Lines) != 8 {
		t.Fatalf("got %d states, want 8", len(tr.Lines))
	}
	if l := tr.Lines[2]; !l.Exists || l.Pods["G"] != 1 {
		t.Errorf("Workload create: %+v", l)
	}
	if l := tr.Lines[3]; !l.State["g"].Admitted || l.State["g"].Admission != 2 {
		t.Errorf("admission: %+v", l)
	}
	if l := tr.Lines[6]; l.Pods["R"] != 1 || l.Pods["G"] != 1 || l.RV != 6 {
		t.Errorf("inferred bind: %+v", l)
	}
	if l := tr.Lines[7]; l.Pods["S"] != 1 || l.Pods["G"] != 1 || l.RV != 6 {
		t.Errorf("terminal phase: %+v", l)
	}
}

func TestPartialTraceResult(t *testing.T) {
	tr := Trace{Header: Header{Spec: "PodGroup"}, Lines: []Line{
		{Write: "init"}, {Write: "create Workload"}, {Write: "patch Pod", RV: 10},
	}}
	ok := interpretWitness(tr, "Error: Invariant TraceIncomplete is violated.", "tlc.out")
	if !ok.ok {
		t.Fatalf("witness did not pass: %+v", ok)
	}
	bad := interpretWitness(tr, "<<\"trace matched\", 2>>\nModel checking completed. No error has been found.", "tlc.out")
	if bad.ok || len(bad.detail) != 1 || !strings.Contains(bad.detail[0], "write 2: patch Pod (rv 10)") {
		t.Fatalf("missing witness accepted or lacks detail: %+v", bad)
	}
}
