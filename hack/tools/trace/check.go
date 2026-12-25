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
	// known is the pattern of the allow-list that matches the mismatch, or
	// "" (see readKnown).
	known string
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
	knownFile := fs.String("known", "", "a file of known mismatches (see readKnown); a known mismatch does not fail the check")
	fs.Parse(args)
	var known []*regexp.Regexp
	if *knownFile != "" {
		var err error
		if known, err = readKnown(*knownFile); err != nil {
			return 0, err
		}
	}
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
			r.known = matchKnown(r.detail, known)
			status = "MISMATCH"
			if r.known != "" {
				status = "KNOWN"
			}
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
		if !r.ok && r.known == "" {
			return 1, nil
		}
	}
	return 0, nil
}

// readKnown reads a file of known mismatches: one Go regular expression on
// each line. Empty lines and lines that start with "#" are comments. A
// mismatch is known if one expression matches its detail lines, joined with
// " | ", for example:
//
//	no step of Lifecycle explains write 4: update Workload/status ns-x/wl | reserved[w1]: FALSE -> TRUE
func readKnown(path string) ([]*regexp.Regexp, error) {
	data, err := os.ReadFile(path)
	if err != nil {
		return nil, err
	}
	var out []*regexp.Regexp
	for i, l := range strings.Split(string(data), "\n") {
		l = strings.TrimSpace(l)
		if l == "" || strings.HasPrefix(l, "#") {
			continue
		}
		re, err := regexp.Compile(l)
		if err != nil {
			return nil, fmt.Errorf("%s:%d: %w", path, i+1, err)
		}
		out = append(out, re)
	}
	return out, nil
}

// matchKnown returns the first expression that matches the detail of a
// mismatch, or "".
func matchKnown(detail []string, known []*regexp.Regexp) string {
	text := strings.Join(detail, " | ")
	for _, re := range known {
		if re.MatchString(text) {
			return re.String()
		}
	}
	return ""
}

// checkOne runs TLC with the data of one trace.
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
	name := t.Header.Spec
	switch name {
	case "":
		name = "Lifecycle"
	case "Lifecycle", "PodGroup", "MultiKueue":
	default:
		return result{}, fmt.Errorf("unknown trace spec %q", name)
	}
	spec := filepath.Join(model, "tla-plus", name)
	module, config := "MCTrace"+name+".tla", "Trace"+name+".cfg"
	for _, name := range []string{module, config} {
		data, err := os.ReadFile(filepath.Join(spec, name))
		if err != nil {
			return result{}, err
		}
		if err := os.WriteFile(filepath.Join(dir, name), data, 0o644); err != nil {
			return result{}, err
		}
	}
	library := strings.Join([]string{filepath.Join(model, "tla-plus"), filepath.Join(model, "tla-plus", "Lifecycle"), spec}, string(os.PathListSeparator))
	cmd := exec.Command("java", "-Xmx"+heap, "-XX:+UseSerialGC",
		"-DTLA-Library="+library,
		"-cp", jar, "tlc2.TLC", "-workers", "1", "-cleanup",
		"-metadir", filepath.Join(dir, "states"),
		"-config", config, module)
	cmd.Dir = dir
	out, _ := cmd.CombinedOutput()
	if err := os.WriteFile(filepath.Join(dir, "tlc.out"), out, 0o644); err != nil {
		return result{}, err
	}
	outPath := filepath.Join(dir, "tlc.out")
	if name != "Lifecycle" {
		return interpretWitness(t, string(out), outPath), nil
	}
	return interpret(t, string(out), outPath), nil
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
	writes, bad, known, full := 0, 0, 0, 0
	for _, r := range results {
		writes += len(r.trace.Lines) - 1
		if !r.ok {
			bad++
		}
		if r.known != "" {
			known++
		}
		if r.trace.Header.Scope == "full" {
			full++
		}
	}
	fmt.Fprintf(&b, "\n# Trace check results\n\n")
	fmt.Fprintf(&b, "%d traces (%d with the quota check), %d writes, %d mismatches (%d known, %d new).\n\n", len(results), full, writes, bad, known, bad-known)
	fmt.Fprintf(&b, "| Trace | Scope | Workloads | Writes | Result |\n|---|---|---|---|---|\n")
	for _, r := range results {
		res := "ok"
		if !r.ok {
			res = strings.Join(r.detail, "<br>")
		}
		if r.known != "" {
			res = "known (`" + r.known + "`): " + res
		}
		res = strings.ReplaceAll(res, "|", "\\|")
		fmt.Fprintf(&b, "| %s | %s | %d | %d | %s |\n", r.trace.Header.Trace, r.trace.Header.Scope,
			len(r.trace.Header.Workloads), len(r.trace.Lines)-1, res)
	}
	return b.String()
}

// A partial trace passes if TLC finds a path through every observation.
// One hidden state can reach a dead end while another matches the trace.
func interpretWitness(t Trace, out, outPath string) result {
	r := result{trace: t}
	switch {
	case strings.Contains(out, "Error: Invariant TraceIncomplete is violated"):
		r.ok = true
	case strings.Contains(out, "Model checking completed. No error has been found."):
		last := 1
		for _, m := range traceProgressRe.FindAllStringSubmatch(out, -1) {
			n, err := strconv.Atoi(m[1])
			if err == nil && n <= len(t.Lines) && n > last {
				last = n
			}
		}
		if t.Header.Spec == "MultiKueue" {
			r.detail = []string{fmt.Sprintf("no path of MultiKueue matches all observations (%d of %d matched); see %s", last-1, len(t.Lines)-1, outPath)}
		} else if last < len(t.Lines) {
			l := t.Lines[last]
			r.detail = []string{fmt.Sprintf("no path of %s explains write %d: %s (rv %d)", t.Header.Spec, last, l.Write, l.RV)}
		} else {
			r.detail = []string{"TLC could not confirm the end of the trace; see " + outPath}
		}
	default:
		r.detail = []string{"TLC did not finish; see " + outPath}
	}
	return r
}

var traceProgressRe = regexp.MustCompile(`<<\s*"trace matched"\s*,\s*(\d+)\s*>>`)
