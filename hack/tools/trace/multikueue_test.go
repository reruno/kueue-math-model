package main

import (
	"fmt"
	"strings"
	"testing"
)

func TestDispatchWorkerProjection(t *testing.T) {
	const pending = `"conditions":[{"type":"QuotaReserved","status":"True"}]`
	const admitted = `"conditions":[{"type":"QuotaReserved","status":"True"},{"type":"Admitted","status":"True"}]`
	workload := func(rv int, verb, status, second string) string {
		obj := fmt.Sprintf(`{"kind":"Workload","metadata":{"name":"wl","namespace":"ns","uid":"remote","resourceVersion":"%d","labels":{"kueue.x-k8s.io/multikueue-origin":"origin"}},"spec":{"podSets":[{"count":1}]},"status":{%s}}`, rv, status)
		return strings.Replace(auditLine(verb, "kueue.x-k8s.io", "workloads", "", "ns", "wl", obj),
			`"stage":"ResponseComplete",`, `"stage":"ResponseComplete","stageTimestamp":"2026-12-25T13:00:`+second+`Z",`, 1)
	}
	deletion := func(uid, second string) string {
		return fmt.Sprintf(`{"stage":"ResponseComplete","verb":"delete","stageTimestamp":"2026-12-25T13:00:%sZ","responseStatus":{"code":200},"objectRef":{"resource":"workloads","name":"wl","namespace":"ns"},"responseObject":{"kind":"Status","status":"Success","details":{"uid":%q}}}`, second, uid)
	}
	log := strings.Join([]string{
		workload(10, "create", "", "01.000000"),
		workload(11, "patch", pending, "02.000000"),
		deletion("remote", "05.000000"),
		workload(12, "patch", admitted, "04.000000"),
		deletion("another-uid", "03.000000"),
	}, "\n")
	events, err := parseAuditLog(strings.NewReader(log), true)
	if err != nil {
		t.Fatal(err)
	}
	lines, reason := dispatchSite(events, "worker1", "ns", "wl", "job", "manager-uid")
	if reason != "" || len(lines) != 3 {
		t.Fatalf("got %d writes, reason %q, want create, admit and delete", len(lines), reason)
	}
	if !lines[0].Dispatch.Exists || lines[0].Dispatch.Reserved {
		t.Errorf("create: %+v", *lines[0].Dispatch)
	}
	if !lines[1].Dispatch.Exists || !lines[1].Dispatch.Reserved || lines[1].RV != 12 {
		t.Errorf("admit: %+v", *lines[1].Dispatch)
	}
	if lines[2].Dispatch.Exists || lines[2].Dispatch.Reserved || lines[2].RV != 0 {
		t.Errorf("delete: %+v", *lines[2].Dispatch)
	}
}

func TestDispatchPredecessor(t *testing.T) {
	other := []Line{
		{CompletedAt: "2026-12-25T12:00:01.000000Z"},
		{CompletedAt: "2026-12-25T12:00:03.000000Z"},
	}
	line := Line{ReceivedAt: "2026-12-25T12:00:02.000000Z"}
	if got := dispatchPredecessor(line, other); got != 2 {
		t.Errorf("last observation = %d, want 2 after the first response", got)
	}
	line.ReceivedAt = ""
	if got := dispatchPredecessor(line, other); got != 1 {
		t.Errorf("last observation = %d, want only the initial state", got)
	}
}
