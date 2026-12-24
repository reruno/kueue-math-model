package main

import (
	"fmt"
	"strings"
	"testing"
)

// auditLine gives one audit event of a committed write.
func auditLine(verb, group, resource, sub, ns, name, obj string) string {
	return fmt.Sprintf(`{"stage":"ResponseComplete","verb":%q,"objectRef":{"resource":%q,"namespace":%q,"name":%q,"apiGroup":%q,"subresource":%q},"responseStatus":{"code":200},"responseObject":%s}`,
		verb, resource, ns, name, group, sub, obj)
}

const (
	cqJSON  = `{"kind":"ClusterQueue","metadata":{"name":"cq","uid":"cq1","resourceVersion":"%d"},"spec":{"resourceGroups":[{"coveredResources":["cpu"],"flavors":[{"name":"f","resources":[{"name":"cpu","nominalQuota":"4"}]}]}]}}`
	lqJSON  = `{"kind":"LocalQueue","metadata":{"name":"lq","namespace":"ns","uid":"lq1","resourceVersion":"%d"},"spec":{"clusterQueue":"cq"}}`
	jobJSON = `{"kind":"Job","metadata":{"name":"j","namespace":"ns","uid":"j1","resourceVersion":"%d"},"spec":{"parallelism":2,"suspend":%t},"status":{"active":%d%s}}`
	wlJSON  = `{"kind":"Workload","metadata":{"name":"wl","namespace":"ns","uid":"u1","resourceVersion":"%d","ownerReferences":[{"apiVersion":"batch/v1","kind":"Job","name":"j","uid":"j1","controller":true}]},"spec":{"queueName":"lq","podSets":[{"name":"main","count":2,"template":{"spec":{"containers":[{"resources":{"requests":{"cpu":"2"}}}]}}}]},"status":{%s}}`
	nsJSON  = `{"kind":"Namespace","metadata":{"name":"ns","uid":"n1","resourceVersion":"%d","deletionTimestamp":"x"}}`
)

const reservedStatus = `"conditions":[{"type":"QuotaReserved","status":"True"},{"type":"Admitted","status":"True"}],"admission":{"clusterQueue":"cq","podSetAssignments":[{"count":2}]}`

func TestConvert(t *testing.T) {
	log := strings.Join([]string{
		auditLine("create", "kueue.x-k8s.io", "clusterqueues", "", "", "cq", fmt.Sprintf(cqJSON, 1)),
		auditLine("create", "kueue.x-k8s.io", "localqueues", "", "ns", "lq", fmt.Sprintf(lqJSON, 2)),
		auditLine("create", "batch", "jobs", "", "ns", "j", fmt.Sprintf(jobJSON, 3, true, 0, "")),
		auditLine("create", "kueue.x-k8s.io", "workloads", "", "ns", "wl", fmt.Sprintf(wlJSON, 4, "")),
		auditLine("patch", "kueue.x-k8s.io", "workloads", "status", "ns", "wl", fmt.Sprintf(wlJSON, 5, reservedStatus)),
		// A write that changes nothing: the API server gives back the old
		// resourceVersion. The converter drops it.
		auditLine("patch", "kueue.x-k8s.io", "workloads", "status", "ns", "wl", fmt.Sprintf(wlJSON, 5, reservedStatus)),
		auditLine("update", "batch", "jobs", "", "ns", "j", fmt.Sprintf(jobJSON, 6, false, 0, "")),
		auditLine("update", "batch", "jobs", "status", "ns", "j", fmt.Sprintf(jobJSON, 7, false, 2, "")),
		auditLine("delete", "", "namespaces", "", "", "ns", fmt.Sprintf(nsJSON, 8)),
		auditLine("update", "batch", "jobs", "status", "ns", "j", fmt.Sprintf(jobJSON, 9, false, 0, `,"conditions":[{"type":"Complete","status":"True"}]`)),
	}, "\n")
	events, err := parseAudit(strings.NewReader(log))
	if err != nil {
		t.Fatal(err)
	}
	traces := Convert("a1", events)
	if len(traces) != 1 {
		t.Fatalf("got %d traces, want 1", len(traces))
	}
	tr := traces[0]
	h := tr.Header
	if h.Scope != "full" || h.Quota != 2 || h.MaxCount != 2 || len(h.Workloads) != 1 {
		t.Errorf("header = %+v, want the full scope, quota 2 Pods, MaxCount 2, one Workload", h)
	}
	// The start state, the creation of the Workload, the reservation, the
	// start of the Job and its Pods. The trace ends at the deletion of the
	// namespace.
	var got []string
	for _, l := range tr.Lines {
		s := l.State["w1"]
		got = append(got, fmt.Sprintf("%s|r=%t a=%d adm=%t susp=%t run=%d", l.Write, s.Reserved, s.Admission, s.Admitted, s.Suspended, s.Running))
	}
	want := []string{
		"start|r=false a=0 adm=false susp=true run=0",
		"create Workload ns/wl|r=false a=0 adm=false susp=true run=0",
		"patch Workload/status ns/wl|r=true a=2 adm=true susp=true run=0",
		"update Job ns/j|r=true a=2 adm=true susp=false run=0",
		"update Job/status ns/j|r=true a=2 adm=true susp=false run=2",
	}
	if strings.Join(got, "\n") != strings.Join(want, "\n") {
		t.Errorf("lines:\n%s\nwant:\n%s", strings.Join(got, "\n"), strings.Join(want, "\n"))
	}
	if len(h.Notes) != 1 || !strings.Contains(h.Notes[0], "deletes the namespace") {
		t.Errorf("notes = %q, want the end at the namespace deletion", h.Notes)
	}
	mod := TraceModule(tr)
	if !strings.Contains(mod, `TraceWorkloads == {"w1"}`) || !strings.Contains(mod, `running |-> ("w1" :> 2)`) {
		t.Errorf("TraceData module:\n%s", mod)
	}
}

// stopJobJSON is jobJSON with the stopping annotation of Job.Stop.
const stopJobJSON = `{"kind":"Job","metadata":{"name":"j","namespace":"ns","uid":"j1","resourceVersion":"%d","annotations":{"kueue.x-k8s.io/stopping":"true"}},"spec":{"parallelism":2,"suspend":true},"status":{"active":%d}}`

const evictedStatus = `"conditions":[{"type":"QuotaReserved","status":"True"},{"type":"Admitted","status":"False"},{"type":"Evicted","status":"True"}],"admission":{"clusterQueue":"cq","podSetAssignments":[{"count":2}]}`

// TestConvertJobStop: the Job controller deletes the Pods between write 1
// and write 3 of Job.Stop. The trace shows the Pod stops after write 3.
func TestConvertJobStop(t *testing.T) {
	log := strings.Join([]string{
		auditLine("create", "kueue.x-k8s.io", "clusterqueues", "", "", "cq", fmt.Sprintf(cqJSON, 1)),
		auditLine("create", "kueue.x-k8s.io", "localqueues", "", "ns", "lq", fmt.Sprintf(lqJSON, 2)),
		auditLine("create", "batch", "jobs", "", "ns", "j", fmt.Sprintf(jobJSON, 3, true, 0, "")),
		auditLine("create", "kueue.x-k8s.io", "workloads", "", "ns", "wl", fmt.Sprintf(wlJSON, 4, reservedStatus)),
		auditLine("update", "batch", "jobs", "", "ns", "j", fmt.Sprintf(jobJSON, 5, false, 0, "")),
		auditLine("update", "batch", "jobs", "status", "ns", "j", fmt.Sprintf(jobJSON, 6, false, 2, "")),
		auditLine("patch", "kueue.x-k8s.io", "workloads", "status", "ns", "wl", fmt.Sprintf(wlJSON, 7, evictedStatus)),
		auditLine("update", "batch", "jobs", "", "ns", "j", fmt.Sprintf(stopJobJSON, 8, 2)),
		auditLine("update", "batch", "jobs", "status", "ns", "j", fmt.Sprintf(stopJobJSON, 9, 0)),
		auditLine("update", "batch", "jobs", "", "ns", "j", fmt.Sprintf(jobJSON, 10, true, 0, "")),
	}, "\n")
	events, err := parseAudit(strings.NewReader(log))
	if err != nil {
		t.Fatal(err)
	}
	traces := Convert("a1", events)
	if len(traces) != 1 {
		t.Fatalf("got %d traces, want 1", len(traces))
	}
	var got []string
	for _, l := range traces[0].Lines[4:] {
		s := l.State["w1"]
		got = append(got, fmt.Sprintf("%s|susp=%t run=%d", l.Write, s.Suspended, s.Running))
	}
	want := []string{
		"patch Workload/status ns/wl|susp=false run=2",
		"update Job ns/j|susp=false run=2",
		"update Job/status ns/j|susp=false run=2",
		"update Job ns/j (stop)|susp=true run=2",
		"update Job ns/j (Pods stopped during the stop)|susp=true run=0",
	}
	if strings.Join(got, "\n") != strings.Join(want, "\n") {
		t.Errorf("lines:\n%s\nwant:\n%s", strings.Join(got, "\n"), strings.Join(want, "\n"))
	}
}

func TestParseQuantity(t *testing.T) {
	for in, want := range map[string]float64{"5": 5, "500m": 0.5, "1Gi": 1 << 30, "2k": 2000} {
		got, err := parseQuantity(in)
		if err != nil || got != want {
			t.Errorf("parseQuantity(%q) = %v, %v; want %v", in, got, err, want)
		}
	}
}
