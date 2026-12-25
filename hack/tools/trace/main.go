// Command trace checks that the writes of Kueue to the API server are a
// behavior of the Lifecycle spec (docs/conformance.md, layer 3).
//
//	trace convert -audit <dir> -out <dir>   audit logs -> one <trace>.ndjson for each ClusterQueue
//	trace tla     -in <trace>.ndjson -out <dir>   ndjson -> TraceData.tla
//	trace check   -traces <dir> -model <repo> -jar <tla2tools.jar>   run TLC on each trace
//	trace gen     -dot <states.dot> -quota <n> -out <file>_test.go   state graph -> Go envtest tests (layer 4)
package main

import (
	"bufio"
	"encoding/json"
	"flag"
	"fmt"
	"os"
	"path/filepath"
	"sort"
	"strings"
)

func main() {
	if len(os.Args) < 2 {
		fmt.Fprintln(os.Stderr, "usage: trace convert|tla|check|gen [flags]")
		os.Exit(2)
	}
	var err error
	code := 0
	switch os.Args[1] {
	case "convert":
		err = cmdConvert(os.Args[2:])
	case "tla":
		err = cmdTLA(os.Args[2:])
	case "check":
		code, err = cmdCheck(os.Args[2:])
	case "gen":
		err = cmdGen(os.Args[2:])
	default:
		err = fmt.Errorf("unknown command %q", os.Args[1])
	}
	if err != nil {
		fmt.Fprintln(os.Stderr, "trace:", err)
		os.Exit(2)
	}
	os.Exit(code)
}

func cmdConvert(args []string) error {
	fs := flag.NewFlagSet("convert", flag.ExitOnError)
	audit := fs.String("audit", "", "a directory with audit logs (audit-*.log), one for each API server")
	out := fs.String("out", "", "the output directory for the trace files")
	spec := fs.String("spec", "Lifecycle", "the spec to check: Lifecycle, PodGroup or MultiKueue")
	fs.Parse(args)
	convert := Convert
	switch *spec {
	case "Lifecycle":
	case "PodGroup":
		convert = convertPodGroups
	case "MultiKueue":
		return convertDispatchLogs(*audit, *out)
	default:
		return fmt.Errorf("unknown trace spec %q", *spec)
	}

	logs, err := filepath.Glob(filepath.Join(*audit, "audit-*.log"))
	if err != nil || len(logs) == 0 {
		return fmt.Errorf("no audit-*.log in %q", *audit)
	}
	sort.Strings(logs)
	var traces []Trace
	for i, log := range logs {
		events, err := readAudit(log, *spec == "PodGroup")
		if err != nil {
			return fmt.Errorf("%s: %w", log, err)
		}
		traces = append(traces, convert(fmt.Sprintf("a%d", i+1), events)...)
	}
	return writeTraces(*out, traces)
}

func writeTraces(out string, traces []Trace) error {
	if err := os.MkdirAll(out, 0o755); err != nil {
		return err
	}
	var skipped []string
	n := 0
	for _, t := range traces {
		if t.Skip != "" {
			skipped = append(skipped, fmt.Sprintf("%s: %s", t.Header.Trace, t.Skip))
			continue
		}
		if err := writeTrace(filepath.Join(out, t.Header.Trace+".ndjson"), t); err != nil {
			return err
		}
		n++
	}
	fmt.Printf("%d traces in %s, %d traces out of scope\n", n, out, len(skipped))
	return os.WriteFile(filepath.Join(out, "skipped.txt"), []byte(strings.Join(append(skipped, ""), "\n")), 0o644)
}

// writeTrace writes the header, then one JSON line for each state.
func writeTrace(path string, t Trace) error {
	f, err := os.Create(path)
	if err != nil {
		return err
	}
	w := bufio.NewWriter(f)
	enc := json.NewEncoder(w)
	if err := enc.Encode(t.Header); err != nil {
		return err
	}
	for _, l := range t.Lines {
		if err := enc.Encode(l); err != nil {
			return err
		}
	}
	if err := w.Flush(); err != nil {
		return err
	}
	return f.Close()
}

func readTrace(path string) (Trace, error) {
	var t Trace
	f, err := os.Open(path)
	if err != nil {
		return t, err
	}
	defer f.Close()
	sc := bufio.NewScanner(f)
	sc.Buffer(make([]byte, 1<<20), 64<<20)
	first := true
	for sc.Scan() {
		if first {
			first = false
			if err := json.Unmarshal(sc.Bytes(), &t.Header); err != nil {
				return t, fmt.Errorf("%s: header: %w", path, err)
			}
			continue
		}
		var l Line
		if err := json.Unmarshal(sc.Bytes(), &l); err != nil {
			return t, fmt.Errorf("%s: %w", path, err)
		}
		t.Lines = append(t.Lines, l)
	}
	return t, sc.Err()
}

func cmdTLA(args []string) error {
	fs := flag.NewFlagSet("tla", flag.ExitOnError)
	in := fs.String("in", "", "a trace file (.ndjson)")
	out := fs.String("out", "", "the output directory")
	fs.Parse(args)
	t, err := readTrace(*in)
	if err != nil {
		return err
	}
	if err := os.MkdirAll(*out, 0o755); err != nil {
		return err
	}
	return os.WriteFile(filepath.Join(*out, "TraceData.tla"), []byte(TraceModule(t)), 0o644)
}
