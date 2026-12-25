package main

import (
	"encoding/json"
	"fmt"
	"path/filepath"
	"reflect"
	"slices"
	"strings"
)

const (
	managerSite       = "manager"
	multiKueueControl = "kueue.x-k8s.io/multikueue"
	multiKueueOrigin  = "kueue.x-k8s.io/multikueue-origin"
	prebuiltWorkload  = "kueue.x-k8s.io/prebuilt-workload-name"
)

var dispatchWorkers = []string{"worker1", "worker2"}

func dispatchSites(workers []string) []string {
	return append([]string{managerSite}, workers...)
}

type dispatchState struct {
	Exists    bool     `json:"exists"`
	Reserved  bool     `json:"reserved"`
	Admission int      `json:"admission"`
	Admitted  bool     `json:"admitted"`
	Finished  bool     `json:"finished"`
	Check     string   `json:"check"`
	Cluster   string   `json:"cluster"`
	Nominated []string `json:"nominated,omitempty"`
	Job       string   `json:"job"`
	Running   int      `json:"running"`
}

func dispatchStart(site string) dispatchState {
	s := dispatchState{Check: "Pending", Cluster: "none", Job: "None"}
	if site == managerSite {
		s.Job = "Suspended"
	}
	return s
}

func convertDispatchLogs(audit, out string) error {
	files, err := filepath.Glob(filepath.Join(audit, "audit-*.log"))
	if err != nil {
		return err
	}
	logs := make(map[string][]event)
	for _, f := range files {
		site := strings.TrimSuffix(strings.TrimPrefix(filepath.Base(f), "audit-"), ".log")
		if site != managerSite && site != "worker1" && site != "worker2" {
			return fmt.Errorf("MultiKueue needs named audit logs; unexpected file %s", f)
		}
		logs[site], err = readAudit(f, true)
		if err != nil {
			return fmt.Errorf("%s: %w", f, err)
		}
	}
	for _, site := range dispatchSites(dispatchWorkers) {
		if len(logs[site]) == 0 {
			return fmt.Errorf("MultiKueue needs a nonempty audit-%s.log", site)
		}
	}
	return writeTraces(out, convertDispatch(logs))
}

func convertDispatch(logs map[string][]event) []Trace {
	jobs := map[string]string{} // Job UID -> Job name.
	var traces []Trace
	for _, e := range logs[managerSite] {
		switch e.ObjectRef.Resource {
		case "jobs":
			var job jobObj
			if e.Verb == "create" && json.Unmarshal(e.ResponseObject, &job) == nil &&
				job.Spec.ManagedBy == multiKueueControl && job.Metadata.UID != "" {
				jobs[job.Metadata.UID] = job.Metadata.Name
			}
		case "workloads":
			var wl workloadObj
			if e.Verb != "create" || json.Unmarshal(e.ResponseObject, &wl) != nil {
				continue
			}
			for _, owner := range wl.Metadata.OwnerReferences {
				if name, ok := jobs[owner.UID]; ok && owner.Kind == "Job" && owner.APIVersion == "batch/v1" {
					traces = append(traces, dispatchTrace(logs, wl, name, owner.UID))
					break
				}
			}
		}
	}
	return traces
}

func dispatchTrace(logs map[string][]event, wl workloadObj, jobName, jobUID string) Trace {
	ns, name := wl.Metadata.Namespace, wl.Metadata.Name
	t := Trace{Header: Header{
		Trace: "mk-" + ns + "." + name, Spec: "MultiKueue", Workloads: []string{"w"},
		Scope: "dispatch", MaxCount: 1, Quota: 1, Workers: dispatchWorkers,
	}, Lines: []Line{{Write: "init"}}}
	if len(wl.Spec.PodSets) != 1 || wl.podSetCount() != 1 {
		t.Skip = "only a Job with one Pod is in scope"
		return t
	}
	for _, site := range dispatchSites(dispatchWorkers) {
		lines, reason := dispatchSite(logs[site], site, ns, name, jobName, jobUID)
		if reason != "" {
			t.Skip = site + ": " + reason
			return t
		}
		t.Lines = append(t.Lines, lines...)
	}
	if len(t.Lines) == 1 {
		t.Skip = "no dispatch writes"
	}
	return t
}

func dispatchSite(events []event, site, ns, wlName, jobName, managerUID string) ([]Line, string) {
	s := dispatchStart(site)
	manager := site == managerSite
	var lines []Line
	var wlUID, jobUID string
	for _, e := range events {
		r := e.ObjectRef
		if r.Resource == "namespaces" && r.Name == ns && e.Verb == "delete" {
			break
		}
		if r.Namespace != ns {
			continue
		}
		before := s
		var kind string
		switch {
		case r.Resource == "workloads" && r.Name == wlName:
			kind = "Workload"
			if e.deletedUID != "" && wlUID == e.deletedUID {
				if manager {
					return nil, "manager Workload deletion"
				}
				s.Exists, s.Reserved, s.Finished = false, false, false
				break
			}
			var w workloadObj
			if json.Unmarshal(e.ResponseObject, &w) != nil || w.Metadata.UID == "" {
				continue
			}
			if !manager && w.Metadata.Labels[multiKueueOrigin] == "" {
				return nil, "remote Workload without an origin"
			}
			if wlUID != "" && wlUID != w.Metadata.UID {
				return nil, "Workload recreation"
			}
			wlUID = w.Metadata.UID
			if len(w.Spec.PodSets) != 1 || w.podSetCount() != 1 {
				return nil, "Workload has more than one Pod"
			}
			if w.Spec.Active != nil && !*w.Spec.Active ||
				condTrue(w.Status.Conditions, "Evicted") || condTrue(w.Status.Conditions, "DeactivationTarget") {
				return nil, "Workload disruption"
			}
			if w.Metadata.DeletionTimestamp != nil {
				return nil, "asynchronous Workload deletion"
			}
			s.Finished = condTrue(w.Status.Conditions, "Finished")
			reserved := condTrue(w.Status.Conditions, "QuotaReserved")
			admitted := condTrue(w.Status.Conditions, "Admitted")
			if manager {
				s.Reserved, s.Admitted = reserved, admitted
				s.Admission = admissionCount(&w)
				s.Cluster = w.Status.ClusterName
				if s.Cluster == "" {
					s.Cluster = "none"
				}
				s.Nominated = slices.Clone(w.Status.NominatedClusters)
				slices.Sort(s.Nominated)
				if len(w.Status.AdmissionChecks) > 1 {
					return nil, "more than one AdmissionCheck"
				}
				if len(w.Status.AdmissionChecks) == 1 {
					s.Check = w.Status.AdmissionChecks[0].State
					if s.Check != "Pending" && s.Check != "Ready" {
						return nil, "AdmissionCheck disruption"
					}
				}
			} else {
				s.Exists = true
				s.Reserved = reserved && admitted
			}
		case r.Resource == "jobs" && r.Name == jobName:
			kind = "Job"
			if e.deletedUID != "" && jobUID == e.deletedUID {
				if manager {
					return nil, "manager Job deletion"
				}
				s.Job, s.Running = "None", 0
				break
			}
			var j jobObj
			if json.Unmarshal(e.ResponseObject, &j) != nil || j.Metadata.UID == "" {
				continue
			}
			if manager && j.Metadata.UID != managerUID ||
				!manager && j.Metadata.Labels[prebuiltWorkload] != wlName && j.Metadata.Annotations[prebuiltWorkload] != wlName {
				continue
			}
			if jobUID != "" && jobUID != j.Metadata.UID {
				return nil, "Job recreation"
			}
			jobUID = j.Metadata.UID
			if j.Metadata.DeletionTimestamp != nil {
				return nil, "asynchronous Job deletion"
			}
			if parallelism(&j) != 1 || j.Status.Active > 1 || !manager && j.Spec.ManagedBy != "" {
				return nil, "Job outside the one-Pod scope"
			}
			switch {
			case condTrue(j.Status.Conditions, "Complete") || condTrue(j.Status.Conditions, "Failed"):
				s.Job = "Done"
			case j.Spec.Suspend != nil && *j.Spec.Suspend:
				s.Job = "Suspended"
			default:
				s.Job = "Running"
			}
			s.Running = j.Status.Active
		default:
			continue
		}
		if !reflect.DeepEqual(before, s) {
			state := s
			lines = append(lines, Line{RV: e.rv, Write: auditWrite(e, kind, key(ns, r.Name)), Site: site, Dispatch: &state, ReceivedAt: e.RequestReceivedTimestamp, CompletedAt: e.StageTimestamp})
		}
	}
	return lines, ""
}

func dispatchModule(t Trace) string {
	var b strings.Builder
	fmt.Fprintln(&b, "---- MODULE TraceData ----\nEXTENDS TLC")
	fmt.Fprintf(&b, "TraceWorkerOrder == <<%s>>\n", tlaNames(t.Header.Workers))
	fmt.Fprintln(&b, "TraceLog ==")
	sites := dispatchSites(t.Header.Workers)
	bySite := make(map[string][]Line, len(sites))
	for _, line := range t.Lines[1:] {
		bySite[line.Site] = append(bySite[line.Site], line)
	}
	for i, site := range sites {
		if i > 0 {
			fmt.Fprintln(&b, "  @@")
		}
		fmt.Fprintf(&b, "  (%s :> <<\n    %s", tlaString(site), dispatchRecord(dispatchStart(site)))
		for _, line := range bySite[site] {
			fmt.Fprintf(&b, ",\n    %s", dispatchRecord(*line.Dispatch))
		}
		fmt.Fprintln(&b, "\n  >>)")
	}
	fmt.Fprintln(&b, "TraceBefore ==")
	for i, site := range sites {
		if i > 0 {
			fmt.Fprintln(&b, "  @@")
		}
		fmt.Fprintf(&b, "  (%s :> <<", tlaString(site))
		for j, line := range bySite[site] {
			if j > 0 {
				fmt.Fprint(&b, ", ")
			}
			var before []string
			for _, other := range sites {
				if site != other {
					before = append(before, fmt.Sprintf("%s :> %d", tlaString(other), dispatchPredecessor(line, bySite[other])))
				}
			}
			fmt.Fprintf(&b, "(%s)", strings.Join(before, " @@ "))
		}
		fmt.Fprintln(&b, ">>)")
	}
	fmt.Fprintln(&b, "====")
	return b.String()
}

// A response that precedes a request fixes the order of the two writes.
// All API servers of this envtest run use the same clock. Overlap gives
// no order. The returned index includes the initial state of the log.
func dispatchPredecessor(line Line, others []Line) int {
	index := 1
	for i, other := range others {
		if other.CompletedAt != "" && other.CompletedAt < line.ReceivedAt {
			index = i + 2
		}
	}
	return index
}

func tlaNames(names []string) string {
	quoted := make([]string, len(names))
	for i, name := range names {
		quoted[i] = tlaString(name)
	}
	return strings.Join(quoted, ", ")
}

func dispatchRecord(s dispatchState) string {
	return fmt.Sprintf("[exists |-> %s, reserved |-> %s, admission |-> %d, admitted |-> %s, finished |-> %s, check |-> %s, cluster |-> %s, nominated |-> {%s}, job |-> %s, running |-> %d]",
		tlaBool(s.Exists), tlaBool(s.Reserved), s.Admission, tlaBool(s.Admitted), tlaBool(s.Finished),
		tlaString(s.Check), tlaString(s.Cluster), tlaNames(s.Nominated), tlaString(s.Job), s.Running)
}
