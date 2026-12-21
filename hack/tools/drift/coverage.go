package main

import (
	"fmt"
	"io"
	"sort"
	"strings"
)

// Coverage writes a Markdown map: for each group of sinks (the @writes
// fields), the Kueue functions that call a sink of the group, and what
// covers each function: the steps whose paths reach it, a @not-modeled
// field, or nothing (a gap).
func Coverage(w io.Writer, ents *Entries, idx *Index) {
	g := idx.Graph
	actionsOf := map[string][]string{}
	for _, e := range ents.Entries {
		if e.Key != "" {
			actionsOf[e.Key] = append(actionsOf[e.Key], strings.TrimPrefix(e.Action, "Controllers!"))
		}
	}
	steps := map[string]map[string]bool{} // the steps that reach each function
	for ek, wt := range g.Entries {
		for k := range wt.Path {
			for _, a := range actionsOf[ek] {
				if steps[k] == nil {
					steps[k] = map[string]bool{}
				}
				steps[k][a] = true
			}
		}
	}
	// The sink label is "[<label>] <key>": the variables of a call sink,
	// or "api <group>/<Kind>".
	writers := map[string]map[string]bool{}
	for k, sinks := range g.Writers {
		for _, s := range sinks {
			label := s[1:strings.Index(s, "]")]
			if writers[label] == nil {
				writers[label] = map[string]bool{}
			}
			writers[label][k] = true
		}
	}
	vars := map[string]string{"api ?": "(the tool cannot tell the kind of the object)"}
	for _, v := range ents.Scope.Calls {
		vars[v] = v
	}
	for gk, v := range ents.Scope.APIKinds {
		vars["api "+gk] = v
	}

	fmt.Fprintf(w, "# Coverage of the model\n\n- Ref: `%s`\n", idx.Ref)
	fmt.Fprintf(w, "- The tool does not examine the @not-modeled packages: %s\n\n", strings.Join(ents.Scope.Outside, ", "))
	fmt.Fprintf(w, "| Sinks | Variables | Writers | Covered by a step | @not-modeled | Gaps |\n|---|---|---|---|---|---|\n")
	labels := sortedKeys(writers)
	var body strings.Builder
	for _, l := range labels {
		var covered, notModeled, gaps int
		fmt.Fprintf(&body, "\n## %s\n\nVariables: %s\n\n", l, vars[l])
		for _, k := range sortedKeys(writers[l]) {
			line := fmt.Sprintf("- `%s` (%s): ", display(k), loc(idx.Funcs[k]))
			switch {
			case len(steps[k]) > 0:
				covered++
				line += "steps " + strings.Join(sortedKeys(steps[k]), ", ")
			case ents.Scope.NotModeled[k] != "":
				notModeled++
				line += "@not-modeled: " + ents.Scope.NotModeled[k]
			default:
				gaps++
				line += "**gap**"
			}
			body.WriteString(line + "\n")
		}
		fmt.Fprintf(w, "| %s | %s | %d | %d | %d | %d |\n", l, vars[l], len(writers[l]), covered, notModeled, gaps)
	}
	var none []string
	for l := range vars {
		if writers[l] == nil {
			none = append(none, l)
		}
	}
	sort.Strings(none)
	if len(none) > 0 {
		fmt.Fprintf(w, "\nNo Kueue function writes these sinks: %s\n", strings.Join(none, "; "))
	}
	io.WriteString(w, body.String())
}
