package main

import (
	"fmt"
	"strings"
)

// traceVars are the variables of Lifecycle that a trace line sets. The
// trace check derives created and replFor: the trace has no elastic Job.
var traceVars = []struct {
	name string
	get  func(wlState) string
}{
	{"count", func(s wlState) string { return fmt.Sprint(s.Count) }},
	{"active", func(s wlState) string { return tlaBool(s.Active) }},
	{"reserved", func(s wlState) string { return tlaBool(s.Reserved) }},
	{"admission", func(s wlState) string { return fmt.Sprint(s.Admission) }},
	{"admitted", func(s wlState) string { return tlaBool(s.Admitted) }},
	{"evicted", func(s wlState) string { return tlaBool(s.Evicted) }},
	{"finished", func(s wlState) string { return tlaBool(s.Finished) }},
	{"deleting", func(s wlState) string { return tlaBool(s.Deleting) }},
	{"suspended", func(s wlState) string { return tlaBool(s.Suspended) }},
	{"running", func(s wlState) string { return fmt.Sprint(s.Running) }},
	{"jobDone", func(s wlState) string { return tlaBool(s.JobDone) }},
	{"parallelism", func(s wlState) string { return fmt.Sprint(s.Parallelism) }},
}

func tlaBool(b bool) string {
	if b {
		return "TRUE"
	}
	return "FALSE"
}

func tlaString(s string) string {
	return `"` + strings.NewReplacer(`\`, `\\`, `"`, `\"`).Replace(s) + `"`
}

// TraceModule gives the module TraceData: the constants and the states of
// the trace t, for MCTraceLifecycle.
func TraceModule(t Trace) string {
	switch t.Header.Spec {
	case "MultiKueue":
		return dispatchModule(t)
	case "PodGroup":
		return podGroupModule(t)
	}
	var b strings.Builder
	h := t.Header
	fmt.Fprintf(&b, "---- MODULE TraceData ----\n")
	fmt.Fprintf(&b, "\\* Made by hack/tools/trace from the trace %s. Do not edit.\n", h.Trace)
	fmt.Fprintf(&b, "EXTENDS TLC\n\n")
	ws := make([]string, len(h.Workloads))
	for i, w := range h.Workloads {
		ws[i] = tlaString(w)
	}
	fmt.Fprintf(&b, "TraceWorkloads == {%s}\n", strings.Join(ws, ", "))
	fmt.Fprintf(&b, "TraceQuota == %d\n", h.Quota)
	fmt.Fprintf(&b, "TraceMaxCount == %d\n", h.MaxCount)
	fmt.Fprintf(&b, "TraceAdmissionChecks == %s\n", tlaBool(h.AdmissionChecks))
	fmt.Fprintf(&b, "TraceWorkloadDeletion == %s\n\n", tlaBool(h.Deletion))
	fmt.Fprintf(&b, "TraceLog == <<\n")
	for i, l := range t.Lines {
		fields := make([]string, len(traceVars))
		for k, v := range traceVars {
			parts := make([]string, len(h.Workloads))
			for j, w := range h.Workloads {
				parts[j] = fmt.Sprintf("%s :> %s", tlaString(w), v.get(l.State[w]))
			}
			fields[k] = fmt.Sprintf("%s |-> (%s)", v.name, strings.Join(parts, " @@ "))
		}
		sep := ","
		if i == len(t.Lines)-1 {
			sep = ""
		}
		fmt.Fprintf(&b, "  [%s]%s\n", strings.Join(fields, ",\n   "), sep)
	}
	fmt.Fprintf(&b, ">>\n\n")
	fmt.Fprintf(&b, "TraceWrite == <<\n")
	for i, l := range t.Lines {
		sep := ","
		if i == len(t.Lines)-1 {
			sep = ""
		}
		fmt.Fprintf(&b, "  %s%s\n", tlaString(fmt.Sprintf("%s (rv %d)", l.Write, l.RV)), sep)
	}
	fmt.Fprintf(&b, ">>\n====\n")
	return b.String()
}

// diff tells the variables that change from the state a to the state b.
func diff(h Header, a, b Line) []string {
	var out []string
	for _, w := range h.Workloads {
		for _, v := range traceVars {
			x, y := v.get(a.State[w]), v.get(b.State[w])
			if x != y {
				out = append(out, fmt.Sprintf("%s[%s]: %s -> %s", v.name, w, x, y))
			}
		}
	}
	return out
}
