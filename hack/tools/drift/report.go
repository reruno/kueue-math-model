package main

import (
	"fmt"
	"go/ast"
	"go/parser"
	"go/token"
	"io"
	"os/exec"
	"sort"
	"strings"
)

// Index is the result of "drift index" for one Kueue tree.
type Index struct {
	Ref   string           `json:"ref"`
	Funcs map[string]*Func `json:"funcs"`
	Graph *Graph           `json:"graph,omitempty"`
}

// Entries is the result of "drift entries": the model resolved at the pinned ref.
type Entries struct {
	Ref     string   `json:"ref"`
	Actions []Action `json:"actions"`
	Entries []Entry  `json:"entries"`
	Scope   *Scope   `json:"scope"`
}

type item struct {
	level string // HIGH, MEDIUM, LOW
	text  string
	key   string // the function, for the commits
}

// Report compares base and head and writes Markdown. It returns the number
// of HIGH items.
func Report(w io.Writer, ents *Entries, base, head *Index, gitDir string) int {
	counts := map[string]int{}
	funcs := map[string]map[string]bool{} // the distinct functions for each level
	var body strings.Builder

	// The @code fields that do not resolve at the pinned ref.
	var errs []string
	for _, e := range ents.Entries {
		if e.Status != statusOK {
			errs = append(errs, fmt.Sprintf("- `%s`: `@code: %s`: %s", e.Action, e.Ref, e.Note))
		}
	}
	counts["ERROR"] = len(errs)

	// The functions on the paths of the @code fields. The graph also has
	// the paths of the @not-modeled functions, but they cover nothing.
	absent := map[string]bool{} // the entries at neither ref
	// The steps of the HIGH and MEDIUM items of each commit. A person
	// triages each commit one time, not each item.
	steps := map[string]map[string]bool{}
	covered := map[string]bool{}
	if head.Graph != nil {
		for _, e := range ents.Entries {
			if w := head.Graph.Entries[e.Key]; w != nil {
				for k := range w.Path {
					covered[k] = true
				}
			}
		}
	}

	for _, a := range ents.Actions {
		var items []item
		seen := map[string]bool{}    // the items, by level and text
		entries := map[string]bool{} // the entries of the action
		add := func(it item) {
			if !seen[it.level+" "+it.text] {
				seen[it.level+" "+it.text] = true
				items = append(items, it)
				counts[it.level]++
				if funcs[it.level] == nil {
					funcs[it.level] = map[string]bool{}
				}
				funcs[it.level][strings.SplitN(it.text, "`", 3)[1]] = true
			}
		}
		for _, e := range ents.Entries {
			if e.Action != a.ID || e.Key == "" || entries[e.Key] {
				continue
			}
			bf, hf := base.Funcs[e.Key], head.Funcs[e.Key]
			switch {
			case bf == nil && hf == nil:
				// The function is at the pinned ref, but at neither ref of
				// a range before or after it (for example, a run on past
				// data, or a PR on an older main).
				absent[e.Key] = true
				continue
			case hf == nil:
				add(item{"HIGH", fmt.Sprintf("entry `%s` is missing at head", display(e.Key)), ""})
			case bf == nil:
				add(item{"HIGH", fmt.Sprintf("entry `%s` is new (not at base)", display(e.Key)), e.Key})
			case bf.Hash != hf.Hash:
				add(item{"HIGH", fmt.Sprintf("entry `%s` changed (%s:%d)", display(e.Key), hf.File, hf.Line), e.Key})
			}
			entries[e.Key] = true
			if base.Graph == nil || head.Graph == nil {
				continue
			}
			bw, hw := base.Graph.Entries[e.Key], head.Graph.Entries[e.Key]
			if bw == nil || hw == nil {
				continue
			}
			bs, hs := sinksOf(bw, base.Graph), sinksOf(hw, head.Graph)
			for _, s := range sortedKeys(hs) {
				if bw.Found && !bs[s] {
					add(item{"HIGH", fmt.Sprintf("new sink %s on a path from `%s`", s, display(e.Key)), ""})
				}
			}
			for _, k := range sortedKeys(union(bw.Path, hw.Path)) {
				if k == e.Key {
					continue
				}
				_, inB := bw.Path[k]
				_, inH := hw.Path[k]
				bf, hf := base.Funcs[k], head.Funcs[k]
				switch {
				case inB && inH && bf != nil && hf != nil && bf.Hash != hf.Hash:
					add(item{"MEDIUM", fmt.Sprintf("`%s` changed\n  path: %s", display(k), pathText(hw, head.Graph, k)), k})
				case inH && !inB && bw.Found:
					add(item{"MEDIUM", fmt.Sprintf("`%s` joined a path\n  path: %s", display(k), pathText(hw, head.Graph, k)), k})
				case inB && !inH && hw.Found:
					add(item{"MEDIUM", fmt.Sprintf("`%s` left the paths of `%s`", display(k), display(e.Key)), ""})
				}
			}
			for _, k := range hw.Low {
				bf, hf := base.Funcs[k], head.Funcs[k]
				if bf != nil && hf != nil && bf.Hash != hf.Hash {
					add(item{"LOW", fmt.Sprintf("`%s` changed (reached, no sink)", display(k)), ""})
				}
			}
		}
		if len(items) == 0 {
			continue
		}
		fmt.Fprintf(&body, "\n## %s (%s)\n\n", a.ID, a.Where)
		sort.SliceStable(items, func(i, j int) bool { return rank(items[i].level) < rank(items[j].level) })
		// The LOW items are many and rarely matter, so they are in a
		// collapsed block.
		low := 0
		for _, it := range items {
			if it.level == "LOW" {
				low++
			}
		}
		for i, it := range items {
			if it.level == "LOW" {
				if i == len(items)-low {
					fmt.Fprintf(&body, "\n<details><summary>LOW: %d changed functions that reach no sink</summary>\n\n", low)
				}
				fmt.Fprintf(&body, "- **LOW** %s\n", it.text)
				continue
			}
			fmt.Fprintf(&body, "- **%s** %s\n", it.level, strings.ReplaceAll(it.text, "\n", "\n  "))
			if it.key != "" {
				if cs := commits(gitDir, base.Ref, head.Ref, it.key, head.Funcs[it.key]); len(cs) > 0 {
					fmt.Fprintf(&body, "  commits: %s\n", strings.Join(cs, "; "))
					for _, c := range cs {
						if steps[c] == nil {
							steps[c] = map[string]bool{}
						}
						steps[c][a.ID] = true
					}
				}
			}
		}
		if low > 0 {
			fmt.Fprintf(&body, "\n</details>\n")
		}
	}

	// The reverse search: writers that no action covers and that no
	// @not-modeled field names.
	var writers, stale []string
	if head.Graph != nil {
		for k, s := range head.Graph.Writers {
			if covered[k] || ents.Scope.NotModeled[k] != "" {
				continue
			}
			writers = append(writers, fmt.Sprintf("- **HIGH** `%s` (%s) calls %s\n  Add a step, or add `@not-modeled: %s: <reason>`.",
				display(k), loc(head.Funcs[k]), strings.Join(s, ", "), symbolOf(k)))
		}
		for k := range ents.Scope.NotModeled {
			if !reachesSink(head.Graph, k) {
				stale = append(stale, fmt.Sprintf("- `@not-modeled: %s`", symbolOf(k)))
			}
		}
		sort.Strings(stale)
		sort.Strings(writers)
		counts["HIGH"] += len(writers)
		if funcs["HIGH"] == nil {
			funcs["HIGH"] = map[string]bool{}
		}
		for _, wr := range writers {
			funcs["HIGH"][wr] = true
		}
	}

	fmt.Fprintf(w, "# Drift report\n\n")
	fmt.Fprintf(w, "- Base: `%s`\n- Head: `%s`\n- Links of the model resolved at: `%s`\n", base.Ref, head.Ref, ents.Ref)
	if len(absent) > 0 {
		fmt.Fprintf(w, "- `@code` functions at neither ref (not compared): %d\n", len(absent))
	}
	if head.Graph != nil {
		fmt.Fprintf(w, "- Call graph (head): %s\n", head.Graph.Stats)
	}
	fmt.Fprintf(w, "\n| Level | Items (for each action) | Distinct functions |\n|---|---|---|\n")
	for _, l := range []string{"ERROR", "HIGH", "MEDIUM", "LOW"} {
		n := len(funcs[l])
		if l == "ERROR" {
			n = counts[l]
		}
		fmt.Fprintf(w, "| %s | %d | %d |\n", l, counts[l], n)
	}
	if len(steps) > 0 {
		cs := sortedKeys(steps)
		sort.SliceStable(cs, func(i, j int) bool { return len(steps[cs[i]]) > len(steps[cs[j]]) })
		fmt.Fprintf(w, "\n## Commits\n\nThe commits that changed the functions of the HIGH and MEDIUM items. Triage each commit one time.\n\n| Commit | Steps |\n|---|---|\n")
		for _, c := range cs {
			fmt.Fprintf(w, "| %s | %d |\n", strings.ReplaceAll(c, "|", "\\|"), len(steps[c]))
		}
	}
	if len(errs) > 0 {
		fmt.Fprintf(w, "\n## Errors in @code fields\n\n%s\n", strings.Join(errs, "\n"))
	}
	if head.Graph != nil && len(head.Graph.MissingSinks) > 0 {
		fmt.Fprintf(w, "\n## Sinks missing at head\n\n- %s\n", strings.Join(head.Graph.MissingSinks, "\n- "))
	}
	io.WriteString(w, body.String())
	if head.Graph != nil {
		fmt.Fprintf(w, "\n## New writers\n\n")
		if len(writers) == 0 {
			fmt.Fprintf(w, "None.\n")
		} else {
			fmt.Fprintf(w, "No model action covers these functions, and no @not-modeled field names them.\n\n%s\n",
				strings.Join(writers, "\n"))
		}
		if len(stale) > 0 {
			fmt.Fprintf(w, "\n## @not-modeled functions that write no fact of the model at head\n\nNo path from these functions reaches a sink. Remove these fields, or examine why the write moved.\n\n%s\n",
				strings.Join(stale, "\n"))
		}
	}
	return counts["HIGH"]
}

func rank(l string) int {
	return map[string]int{"HIGH": 0, "MEDIUM": 1, "LOW": 2}[l]
}

func union(a, b map[string]string) map[string]bool {
	out := map[string]bool{}
	for k := range a {
		out[k] = true
	}
	for k := range b {
		out[k] = true
	}
	return out
}

// reachesSink tells if the function k calls a sink, directly or on a path.
// A @not-modeled function often writes through a helper (for example
// workload.Finish).
func reachesSink(g *Graph, k string) bool {
	if _, ok := g.Writers[k]; ok {
		return true
	}
	w := g.Entries[k]
	return w != nil && len(sinksOf(w, g)) > 0
}

func sinksOf(w *Watched, g *Graph) map[string]bool {
	out := map[string]bool{}
	for k := range w.Path {
		for _, s := range g.Writers[k] {
			out[s] = true
		}
	}
	return out
}

// pathText shows the shortest path from the entry to k, then the sinks of
// the first writer at or after k.
func pathText(w *Watched, g *Graph, k string) string {
	var chain []string
	for cur := k; cur != ""; cur = w.Path[cur] {
		chain = append([]string{display(cur)}, chain...)
	}
	s := strings.Join(chain, " -> ")
	if sinks := g.Writers[k]; len(sinks) > 0 {
		s += " -> " + strings.Join(sinks, ", ")
	}
	return s
}

// display shortens a function key: Scheduler.admit, workload.Evict.
func display(key string) string {
	if strings.HasPrefix(key, "(") {
		i := strings.Index(key, ")")
		t := key[1:i]
		return t[strings.LastIndex(t, ".")+1:] + key[i+1:]
	}
	i := strings.LastIndex(key, ".")
	pkg := key[:i]
	return pkg[strings.LastIndex(pkg, "/")+1:] + key[i:]
}

func loc(f *Func) string {
	if f == nil {
		return "?"
	}
	return fmt.Sprintf("%s:%d", f.File, f.Line)
}

// commits lists the commits between base and head that changed the hash
// of the function key, as "<short hash> <subject>". git log -L finds the
// commits that changed the lines of the function at head. A commit stays
// in the list only if it changed the hash, so a commit that changed only
// a log line or a comment of the function is not in the list.
func commits(gitDir, base, head, key string, f *Func) []string {
	if gitDir == "" || f == nil {
		return nil
	}
	out, err := exec.Command("git", "-C", gitDir, "log", "-s", "--format=%h %s",
		base+".."+head, fmt.Sprintf("-L%d,%d:%s", f.Line, f.End, f.File)).Output()
	if err != nil {
		return nil
	}
	recv, name := splitKey(key)
	var lines []string
	for _, l := range strings.Split(strings.TrimSpace(string(out)), "\n") {
		if l != "" && changedHash(gitDir, strings.Fields(l)[0], f.File, recv, name) {
			lines = append(lines, l)
		}
	}
	return lines
}

// changedHash tells if commit c changed the hash of the function recv.name
// in file. If the file is not at c or at its parent, the answer is true.
func changedHash(gitDir, c, file, recv, name string) bool {
	before, err1 := exec.Command("git", "-C", gitDir, "show", c+"^:"+file).Output()
	after, err2 := exec.Command("git", "-C", gitDir, "show", c+":"+file).Output()
	if err1 != nil || err2 != nil {
		return true
	}
	return funcHash(before, recv, name) != funcHash(after, recv, name)
}

// funcHash returns the hash of the function recv.name in the Go source, or
// "" if the source has no such function.
func funcHash(src []byte, recv, name string) string {
	fset := token.NewFileSet()
	f, err := parser.ParseFile(fset, "", src, parser.SkipObjectResolution)
	if err != nil {
		return ""
	}
	for _, d := range f.Decls {
		if fd, ok := d.(*ast.FuncDecl); ok && fd.Name.Name == name {
			if r, _ := recvName(fd); r == recv {
				return hashFunc(fset, fd, importNames(f))
			}
		}
	}
	return ""
}

// splitKey returns the receiver type and the name of a function key:
// "Scheduler", "admit" for (*sigs.k8s.io/kueue/pkg/scheduler.Scheduler).admit.
func splitKey(key string) (recv, name string) {
	if strings.HasPrefix(key, "(") {
		i := strings.Index(key, ")")
		t := key[1:i]
		return t[strings.LastIndex(t, ".")+1:], key[i+2:]
	}
	return "", key[strings.LastIndex(key, ".")+1:]
}
