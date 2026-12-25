package main

import (
	"encoding/json"
	"fmt"
	"maps"
	"slices"
	"strconv"
	"strings"
)

const (
	groupNameKey  = "kueue.x-k8s.io/pod-group-name"
	groupCountKey = "kueue.x-k8s.io/pod-group-total-count"
	fastGroupKey  = "kueue.x-k8s.io/pod-group-fast-admission"
	podGate       = "kueue.x-k8s.io/admission"
	podFinalizer  = "kueue.x-k8s.io/managed"
)

type schedulingGate struct {
	Name string `json:"name"`
}

type podObj struct {
	Metadata objectMeta `json:"metadata"`
	Spec     struct {
		NodeName        string           `json:"nodeName"`
		SchedulingGates []schedulingGate `json:"schedulingGates"`
	} `json:"spec"`
	Status struct {
		Phase string `json:"phase"`
	} `json:"status"`
}

func (p podObj) groupName() string {
	if name := p.Metadata.Annotations[groupNameKey]; name != "" {
		return name
	}
	return p.Metadata.Labels[groupNameKey]
}

// podState maps the Pod fields to PodGroup states for a trace without deletions.
func (p podObj) podState() (string, bool) {
	gated := slices.ContainsFunc(p.Spec.SchedulingGates, func(g schedulingGate) bool {
		return g.Name == podGate
	})
	var state string
	switch p.Status.Phase {
	case "", "Pending":
		switch {
		case gated:
			state = "G"
		case p.Spec.NodeName == "":
			state = "P"
		default:
			state = "R"
		}
	case "Running":
		state = "R"
	case "Succeeded":
		state = "S"
	case "Failed":
		state = "F"
	default:
		return "", false
	}
	if gated && state != "G" {
		return "", false
	}
	if !slices.Contains(p.Metadata.Finalizers, podFinalizer) {
		state += "0"
	}
	return state, true
}

type groupTrace struct {
	trace Trace
	state Line
	pods  map[string]string // Pod UID -> model state.
	wlUID string
	cut   bool
}

func (g *groupTrace) record(e event, kind, object string) {
	last := g.trace.Lines[len(g.trace.Lines)-1]
	if last.Exists == g.state.Exists && maps.Equal(last.State, g.state.State) && maps.Equal(last.Pods, g.state.Pods) {
		return
	}
	line := g.state
	line.RV = e.rv
	line.Write = auditWrite(e, kind, object)
	line.State = maps.Clone(line.State)
	line.Pods = maps.Clone(line.Pods)
	g.trace.Lines = append(g.trace.Lines, line)
}

func auditWrite(e event, kind, object string) string {
	if e.ObjectRef.Subresource != "" {
		kind += "/" + e.ObjectRef.Subresource
	}
	return fmt.Sprintf("%s %s %s", e.Verb, kind, object)
}

func (g *groupTrace) stop(reason string) {
	if !g.cut {
		g.trace.Header.Notes = append(g.trace.Header.Notes, "trace ends before "+reason)
		g.cut = true
	}
}

func convertPodGroups(prefix string, events []event) []Trace {
	groups := map[string]*groupTrace{}
	for _, e := range events {
		switch e.ObjectRef.Resource {
		case "pods":
			if e.deletedUID != "" {
				for _, g := range groups {
					if _, ok := g.pods[e.deletedUID]; ok {
						g.stop("a Pod deletion")
					}
				}
				continue
			}
			var p podObj
			if json.Unmarshal(e.ResponseObject, &p) != nil || p.groupName() == "" || p.Metadata.UID == "" {
				continue
			}
			object := key(p.Metadata.Namespace, p.groupName())
			g := groups[object]
			count, _ := strconv.Atoi(p.Metadata.Annotations[groupCountKey])
			fast := p.Metadata.Annotations[fastGroupKey] == "true"
			if g == nil && e.Verb == "create" {
				start := Line{Write: "init", State: map[string]wlState{"g": initState(count, object)}}
				g = &groupTrace{
					trace: Trace{
						Header: Header{Trace: prefix + "-" + p.Metadata.Namespace + "." + p.groupName(),
							Spec: "PodGroup", Workloads: []string{"g"}, Scope: "group", MaxCount: count, Quota: count, FastGroup: fast},
						Lines: []Line{start},
					},
					state: Line{State: maps.Clone(start.State), Pods: map[string]int{}},
					pods:  map[string]string{},
				}
				groups[object] = g
			}
			if g == nil || g.cut {
				continue
			}
			g.applyPod(e, p, count, fast)
		case "workloads":
			var w workloadObj
			if json.Unmarshal(e.ResponseObject, &w) != nil {
				continue
			}
			object := key(w.Metadata.Namespace, w.Metadata.Name)
			if g := groups[object]; g != nil && !g.cut {
				if e.deletedUID != "" && e.deletedUID == g.wlUID {
					g.stop("a Workload deletion")
					continue
				}
				g.applyWorkload(e, w, object)
			}
		case "namespaces":
			if e.Verb == "delete" {
				for object, g := range groups {
					if strings.HasPrefix(object, e.ObjectRef.Name+"/") {
						g.stop("namespace cleanup")
					}
				}
			}
		}
	}

	var out []Trace
	for _, object := range slices.Sorted(maps.Keys(groups)) {
		g := groups[object]
		if g.wlUID == "" {
			g.trace.Skip = "no group Workload before the end of the trace"
		}
		out = append(out, g.trace)
	}
	return out
}

func (g *groupTrace) applyPod(e event, p podObj, count int, fast bool) {
	if p.Metadata.Annotations["kueue.x-k8s.io/pod-group-serving"] == "true" ||
		p.Metadata.Annotations["kueue.x-k8s.io/retriable-in-group"] == "false" ||
		p.Metadata.Annotations["kueue.x-k8s.io/pod-suspending-parent"] != "" {
		g.stop("a Pod with a group policy outside the model")
		return
	}
	if count <= 0 || count != g.trace.Header.MaxCount || fast != g.trace.Header.FastGroup {
		g.stop("a Pod with inconsistent group metadata")
		return
	}
	if e.Verb == "delete" || p.Metadata.DeletionTimestamp != nil {
		g.stop("a Pod deletion")
		return
	}
	current, ok := p.podState()
	if !ok {
		g.stop("an unsupported Pod phase")
		return
	}
	old, seen := g.pods[p.Metadata.UID]
	if seen && old == current {
		return
	}
	if !seen {
		if e.Verb != "create" {
			g.stop("a Pod without a create record")
			return
		}
		g.trace.Header.PodBudget++
	}
	object := key(p.Metadata.Namespace, p.Metadata.Name)
	// Envtest can write a terminal phase without binding the Pod. Represent
	// this test write as Bind followed by PodEnd.
	if (old == "P" || old == "P0") && (strings.HasPrefix(current, "S") || strings.HasPrefix(current, "F")) {
		g.removePodState(old)
		old = "R" + strings.TrimPrefix(old, "P")
		g.state.Pods[old]++
		g.record(event{rv: e.rv, Verb: "envtest bind before"}, "Pod", object)
	}
	if old != "" {
		g.removePodState(old)
	}
	g.state.Pods[current]++
	g.pods[p.Metadata.UID] = current
	g.record(e, "Pod", object)
}

func (g *groupTrace) removePodState(state string) {
	g.state.Pods[state]--
	if g.state.Pods[state] == 0 {
		delete(g.state.Pods, state)
	}
}

func (g *groupTrace) applyWorkload(e event, w workloadObj, object string) {
	if w.Metadata.Annotations["kueue.x-k8s.io/is-group-workload"] != "true" || w.Metadata.UID == "" {
		g.stop("a Workload without group ownership")
		return
	}
	if g.wlUID != "" && g.wlUID != w.Metadata.UID {
		g.stop("a second Workload for the group")
		return
	}
	if e.Verb == "delete" || w.Metadata.DeletionTimestamp != nil {
		g.stop("a Workload deletion")
		return
	}
	if len(w.Status.AdmissionChecks) > 0 {
		g.stop("a Workload with AdmissionChecks")
		return
	}
	if g.wlUID == "" && e.Verb != "create" {
		g.stop("a Workload without a create record")
		return
	}
	state := g.state.State["g"]
	state.Active = w.Spec.Active == nil || *w.Spec.Active
	state.Reserved = condTrue(w.Status.Conditions, "QuotaReserved")
	state.Admitted = condTrue(w.Status.Conditions, "Admitted")
	state.Evicted = condTrue(w.Status.Conditions, "Evicted")
	state.Finished = condTrue(w.Status.Conditions, "Finished")
	if !state.Active || state.Evicted {
		g.stop("a Workload deactivation or eviction")
		return
	}
	total := 0
	for _, set := range w.Spec.PodSets {
		total += set.Count
	}
	if total != state.Count {
		g.stop("a Workload with a different Pod count")
		return
	}
	state.Admission = 0
	if a := w.Status.Admission; a != nil {
		for _, assignment := range a.PodSetAssignments {
			if assignment.Count == nil {
				g.stop("an admission without a Pod count")
				return
			}
			state.Admission += *assignment.Count
		}
		if state.Admission != total {
			g.stop("a partial admission")
			return
		}
	}
	g.wlUID = w.Metadata.UID
	g.state.Exists = true
	g.state.State["g"] = state
	g.record(e, "Workload", object)
}

var modelPodStates = strings.Fields("G G0 Gd P P0 Pd R R0 Rd Rx S S0 Sd F F0 Fd")

func podGroupModule(t Trace) string {
	var b strings.Builder
	h := t.Header
	fmt.Fprintf(&b, "---- MODULE TraceData ----\nEXTENDS TLC\n")
	fmt.Fprintf(&b, "TraceCount == %d\nTracePodBudget == %d\nTraceFast == %s\n", h.MaxCount, h.PodBudget, tlaBool(h.FastGroup))
	fmt.Fprintln(&b, "TraceLog == <<")
	for i, line := range t.Lines {
		w := line.State["g"]
		var bag []string
		for _, name := range modelPodStates {
			bag = append(bag, fmt.Sprintf("%s :> %d", tlaString(name), line.Pods[name]))
		}
		fmt.Fprintf(&b, "  [exists |-> %s, reserved |-> %s, admission |-> %d, admitted |-> %s, finished |-> %s,\n   pods |-> (%s)]",
			tlaBool(line.Exists), tlaBool(w.Reserved), w.Admission, tlaBool(w.Admitted), tlaBool(w.Finished), strings.Join(bag, " @@ "))
		if i+1 < len(t.Lines) {
			fmt.Fprint(&b, ",")
		}
		fmt.Fprintln(&b)
	}
	fmt.Fprintln(&b, ">>\n====")
	return b.String()
}
