package main

import (
	"flag"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"sort"
	"strconv"
	"strings"
)

// result is the outcome of the trace check of one trace.
type result struct {
	trace  Trace
	ok     bool
	detail []string
}

var (
	lineRe      = regexp.MustCompile(`(?m)^/\\ line = (\d+)$`)
	invariantRe = regexp.MustCompile(`Error: Invariant (\S+) is violated`)
	propertyRe  = regexp.MustCompile(`Error: Action property (\S+) is violated`)
)

func cmdCheck(args []string) (int, error) {
	fs := flag.NewFlagSet("check", flag.ExitOnError)
	traces := fs.String("traces", "", "the directory with the trace files (.ndjson)")
	model := fs.String("model", ".", "the kueue-math-model directory")
	jar := fs.String("jar", "", "tla2tools.jar")
	heap := fs.String("heap", "512m", "the Java heap of each TLC run")
	work := fs.String("work", "", "the work directory (default: <traces>/tlc)")
	fs.Parse(args)
	if *work == "" {
		*work = filepath.Join(*traces, "tlc")
	}
	files, _ := filepath.Glob(filepath.Join(*traces, "*.ndjson"))
	if len(files) == 0 {
		return 0, fmt.Errorf("no trace files in %q", *traces)
	}
	sort.Strings(files)
	var results []result
	for _, f := range files {
		t, err := readTrace(f)
		if err != nil {
			return 0, err
		}
		r, err := checkOne(t, *model, *jar, *heap, *work)
		if err != nil {
			return 0, err
		}
		status := "ok"
		if !r.ok {
			status = "MISMATCH"
		}
		fmt.Printf("%-40s %-8s %3d writes  %s\n", t.Header.Trace, t.Header.Scope, len(t.Lines)-1, status)
		for _, d := range r.detail {
			fmt.Println("    " + d)
		}
		results = append(results, r)
	}
	report := summary(results)
	fmt.Print(report)
	if err := os.WriteFile(filepath.Join(*traces, "results.md"), []byte(report), 0o644); err != nil {
		return 0, err
	}
	for _, r := range results {
		if !r.ok {
			return 1, nil
		}
	}
	return 0, nil
}

// checkOne runs TLC on MCTraceLifecycle with the data of one trace.
func checkOne(t Trace, model, jar, heap, work string) (result, error) {
	dir, err := filepath.Abs(filepath.Join(work, t.Header.Trace))
	if err != nil {
		return result{}, err
	}
	if err := os.MkdirAll(dir, 0o755); err != nil {
		return result{}, err
	}
	if err := os.WriteFile(filepath.Join(dir, "TraceData.tla"), []byte(TraceModule(t)), 0o644); err != nil {
		return result{}, err
	}
	model, err = filepath.Abs(model)
	if err != nil {
		return result{}, err
	}
	spec := filepath.Join(model, "tla-plus", "Lifecycle")
	for _, name := range []string{"MCTraceLifecycle.tla", "TraceLifecycle.cfg"} {
		data, err := os.ReadFile(filepath.Join(spec, name))
		if err != nil {
			return result{}, err
		}
		if err := os.WriteFile(filepath.Join(dir, name), data, 0o644); err != nil {
			return result{}, err
		}
	}
	cmd := exec.Command("java", "-Xmx"+heap, "-XX:+UseSerialGC",
		"-DTLA-Library="+filepath.Join(model, "tla-plus")+":"+spec,
		"-cp", jar, "tlc2.TLC", "-workers", "1", "-cleanup",
		"-metadir", filepath.Join(dir, "states"),
		"-config", "TraceLifecycle.cfg", "MCTraceLifecycle.tla")
	cmd.Dir = dir
	out, _ := cmd.CombinedOutput()
	if err := os.WriteFile(filepath.Join(dir, "tlc.out"), out, 0o644); err != nil {
		return result{}, err
	}
	return interpret(t, string(out), filepath.Join(dir, "tlc.out")), nil
}

// interpret reads the TLC output of one trace check.
func interpret(t Trace, out, outPath string) result {
	r := result{trace: t}
	// The last state of the error trace: TraceLog[n] matched, the write
	// after it did not, or the state n breaks a rule.
	n := 0
	if m := lineRe.FindAllStringSubmatch(out, -1); len(m) > 0 {
		n, _ = strconv.Atoi(m[len(m)-1][1])
	}
	switch {
	case strings.Contains(out, "Model checking completed. No error has been found."):
		r.ok = true
	case strings.Contains(out, "Error: Deadlock reached."):
		r.detail = append(r.detail, fmt.Sprintf("no step of Lifecycle explains write %d: %s", n, t.Lines[n].Write))
		r.detail = append(r.detail, diff(t.Header, t.Lines[n-1], t.Lines[n])...)
	case invariantRe.MatchString(out):
		name := invariantRe.FindStringSubmatch(out)[1]
		if name == "StartIsInit" {
			r.detail = append(r.detail, "the start state is not a state of Lifecycle!Init")
			break
		}
		r.detail = append(r.detail, fmt.Sprintf("the state after write %d breaks %s: %s", n-1, name, t.Lines[n-1].Write))
	case propertyRe.MatchString(out):
		name := propertyRe.FindStringSubmatch(out)[1]
		r.detail = append(r.detail, fmt.Sprintf("write %d breaks %s: %s", n-1, name, t.Lines[n-1].Write))
	default:
		r.detail = append(r.detail, "TLC did not finish; see "+outPath)
	}
	return r
}

func summary(results []result) string {
	var b strings.Builder
	writes, bad, full := 0, 0, 0
	for _, r := range results {
		writes += len(r.trace.Lines) - 1
		if !r.ok {
			bad++
		}
		if r.trace.Header.Scope == "full" {
			full++
		}
	}
	fmt.Fprintf(&b, "\n# Trace check results\n\n")
	fmt.Fprintf(&b, "%d traces (%d with the quota check), %d writes, %d mismatches.\n\n", len(results), full, writes, bad)
	fmt.Fprintf(&b, "| Trace | Scope | Workloads | Writes | Result |\n|---|---|---|---|---|\n")
	for _, r := range results {
		res := "ok"
		if !r.ok {
			res = strings.Join(r.detail, "<br>")
		}
		fmt.Fprintf(&b, "| %s | %s | %d | %d | %s |\n", r.trace.Header.Trace, r.trace.Header.Scope,
			len(r.trace.Header.Workloads), len(r.trace.Lines)-1, res)
	}
	return b.String()
}
