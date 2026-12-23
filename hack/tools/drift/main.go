// Command drift finds the Kueue changes that the model must follow.
// See docs/drift-detection.md.
//
//	drift entries -model . -tree <pinned-tree> -ref <sha> -out entries.json
//	drift index   -tree <tree> -ref <sha> -entries entries.json [-graph] -out <ref>.json
//	drift report  -entries entries.json -base base.json -head head.json [-git <kueue-repo>]
//	drift coverage -entries entries.json -index <pinned-ref>.json
//	drift lint    -model . [-tree <pinned-tree>] [-strict]
package main

import (
	"encoding/json"
	"flag"
	"fmt"
	"os"
	"path/filepath"
)

func main() {
	if len(os.Args) < 2 {
		fmt.Fprintln(os.Stderr, "usage: drift entries|index|report|coverage|lint [flags]")
		os.Exit(2)
	}
	var err error
	code := 0
	switch os.Args[1] {
	case "entries":
		err = cmdEntries(os.Args[2:])
	case "index":
		err = cmdIndex(os.Args[2:])
	case "report":
		code, err = cmdReport(os.Args[2:])
	case "lint":
		code, err = cmdLint(os.Args[2:])
	case "coverage":
		err = cmdCoverage(os.Args[2:])
	default:
		err = fmt.Errorf("unknown command %q", os.Args[1])
	}
	if err != nil {
		fmt.Fprintln(os.Stderr, "drift:", err)
		os.Exit(2)
	}
	os.Exit(code)
}

func cmdEntries(args []string) error {
	fs := flag.NewFlagSet("entries", flag.ExitOnError)
	model := fs.String("model", ".", "the kueue-math-model directory")
	tree := fs.String("tree", "", "a Kueue source tree at the pinned ref")
	ref := fs.String("ref", "", "the pinned ref")
	out := fs.String("out", "entries.json", "the output file")
	fs.Parse(args)

	actions, err := ParseModel(*model)
	if err != nil {
		return err
	}
	funcs, err := IndexSource(*tree)
	if err != nil {
		return err
	}
	scope, missing, err := ParseScope(*model, funcs)
	if err != nil {
		return err
	}
	if len(missing) > 0 {
		return fmt.Errorf("unknown names in @writes or @not-modeled (run make lint): %v", missing)
	}
	entries := Resolve(actions, funcs)
	byStatus := map[string]int{}
	for _, e := range entries {
		byStatus[e.Status]++
	}
	fmt.Fprintf(os.Stderr, "actions: %d, @code: %v, sink calls: %d, API kinds: %d, @not-modeled: %d functions and %d packages\n",
		len(actions), byStatus, len(scope.Calls), len(scope.APIKinds), len(scope.NotModeled), len(scope.Outside))
	return writeJSON(*out, &Entries{Ref: *ref, Actions: actions, Entries: entries, Scope: scope})
}

func cmdIndex(args []string) error {
	fs := flag.NewFlagSet("index", flag.ExitOnError)
	tree := fs.String("tree", "", "a Kueue source tree")
	ref := fs.String("ref", "", "the ref of the tree")
	entriesFile := fs.String("entries", "entries.json", "the output of drift entries")
	graph := fs.Bool("graph", false, "build the call graph (needs more memory)")
	out := fs.String("out", "", "the output file")
	fs.Parse(args)

	idx := &Index{Ref: *ref}
	var err error
	if idx.Funcs, err = IndexSource(*tree); err != nil {
		return err
	}
	if *graph {
		var ents Entries
		if err := readJSON(*entriesFile, &ents); err != nil {
			return err
		}
		if ents.Scope == nil {
			return fmt.Errorf("%s has no scope: run drift entries again", *entriesFile)
		}
		_, groups, err := indexAPIPackages(*tree)
		if err != nil {
			return err
		}
		keys := map[string]bool{}
		for _, e := range ents.Entries {
			if e.Key != "" {
				keys[e.Key] = true
			}
		}
		// The report checks that each @not-modeled function still
		// reaches a sink.
		for k := range ents.Scope.NotModeled {
			keys[k] = true
		}
		if idx.Graph, err = BuildGraph(*tree, NewConfig(ents.Scope, groups), sortedKeys(keys)); err != nil {
			return err
		}
		fmt.Fprintln(os.Stderr, idx.Graph.Stats)
	}
	return writeJSON(*out, idx)
}

func cmdReport(args []string) (int, error) {
	fs := flag.NewFlagSet("report", flag.ExitOnError)
	entriesFile := fs.String("entries", "entries.json", "the output of drift entries")
	baseFile := fs.String("base", "", "the index of the base ref")
	headFile := fs.String("head", "", "the index of the head ref")
	gitDir := fs.String("git", "", "a Kueue repository, for the commits of each change")
	fs.Parse(args)

	var ents Entries
	var base, head Index
	if err := readJSON(*entriesFile, &ents); err != nil {
		return 2, err
	}
	if ents.Scope == nil {
		return 2, fmt.Errorf("%s has no scope: run drift entries again", *entriesFile)
	}
	if err := readJSON(*baseFile, &base); err != nil {
		return 2, err
	}
	if err := readJSON(*headFile, &head); err != nil {
		return 2, err
	}
	if Report(os.Stdout, &ents, &base, &head, *gitDir) > 0 {
		return 1, nil
	}
	return 0, nil
}

func cmdCoverage(args []string) error {
	fs := flag.NewFlagSet("coverage", flag.ExitOnError)
	entriesFile := fs.String("entries", "entries.json", "the output of drift entries")
	indexFile := fs.String("index", "", "the index of the pinned ref, with the call graph")
	fs.Parse(args)

	var ents Entries
	var idx Index
	if err := readJSON(*entriesFile, &ents); err != nil {
		return err
	}
	if err := readJSON(*indexFile, &idx); err != nil {
		return err
	}
	if ents.Scope == nil || idx.Graph == nil {
		return fmt.Errorf("coverage needs the scope in %s and the call graph in %s", *entriesFile, *indexFile)
	}
	Coverage(os.Stdout, &ents, &idx)
	return nil
}

func writeJSON(path string, v any) error {
	data, err := json.MarshalIndent(v, "", " ")
	if err != nil {
		return err
	}
	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		return err
	}
	return os.WriteFile(path, data, 0o644)
}

func readJSON(path string, v any) error {
	data, err := os.ReadFile(path)
	if err != nil {
		return err
	}
	return json.Unmarshal(data, v)
}

func cmdLint(args []string) (int, error) {
	fs := flag.NewFlagSet("lint", flag.ExitOnError)
	model := fs.String("model", ".", "the kueue-math-model directory")
	tree := fs.String("tree", "", "a Kueue source tree at the pinned ref; without it, only the format is checked")
	strict := fs.Bool("strict", false, "exit with 1 if there is any problem")
	fs.Parse(args)

	mods, err := ReadModules(*model)
	if err != nil {
		return 2, err
	}
	var funcs map[string]*Func
	var apis map[string]bool
	if *tree != "" {
		if funcs, err = IndexSource(*tree); err != nil {
			return 2, err
		}
		if apis, err = IndexAPIs(*tree); err != nil {
			return 2, err
		}
	}
	ps := Lint(mods, funcs, apis)
	count := map[string]int{}
	for _, p := range ps {
		fmt.Printf("%s: %s: [%s] %s\n", p.Pos, p.Level, p.Rule, p.Msg)
		count[p.Level+" "+p.Rule]++
	}
	scope := "format and code"
	if *tree == "" {
		scope = "format only (no -tree)"
	}
	fmt.Printf("\n%d problems, checks: %s\n", len(ps), scope)
	for _, k := range sortedKeys(count) {
		fmt.Printf("  %-28s %d\n", k, count[k])
	}
	if *strict && len(ps) > 0 {
		return 1, nil
	}
	return 0, nil
}
