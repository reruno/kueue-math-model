package main

import (
	"bufio"
	"fmt"
	"os"
	"regexp"
	"strings"
)

// graph is the state graph of a TLC run (-dump dot,actionlabels).
type graph struct {
	states map[string]map[string]string // node -> variable -> value (TLA+ text)
	init   []string
	edges  []edge
}

type edge struct {
	from, to, action string
}

var (
	nodeRe = regexp.MustCompile(`^(-?\d+) \[label="(.*)"(.*)\]$`)
	edgeRe = regexp.MustCompile(`^(-?\d+) -> (-?\d+) \[label="([^"]*)"`)
	varRe  = regexp.MustCompile(`^/\\ (\w+) = (.*)$`)
)

// readGraph reads the dot file that TLC writes with -dump dot,actionlabels.
// Each node label lists the variables, one "/\ name = value" line each.
// TLC fills the initial states (style = filled).
func readGraph(path string) (*graph, error) {
	f, err := os.Open(path)
	if err != nil {
		return nil, err
	}
	defer f.Close()
	g := &graph{states: map[string]map[string]string{}}
	sc := bufio.NewScanner(f)
	sc.Buffer(make([]byte, 1<<20), 64<<20)
	for sc.Scan() {
		line := strings.TrimSpace(sc.Text())
		if m := edgeRe.FindStringSubmatch(line); m != nil {
			g.edges = append(g.edges, edge{from: m[1], to: m[2], action: m[3]})
			continue
		}
		m := nodeRe.FindStringSubmatch(line)
		if m == nil {
			continue
		}
		vars := map[string]string{}
		label := strings.ReplaceAll(m[2], `\"`, `"`)
		for _, l := range strings.Split(label, `\n`) {
			l = strings.ReplaceAll(l, `\\`, `\`)
			if v := varRe.FindStringSubmatch(strings.TrimSpace(l)); v != nil {
				vars[v[1]] = v[2]
			}
		}
		g.states[m[1]] = vars
		if strings.Contains(m[3], "filled") {
			g.init = append(g.init, m[1])
		}
	}
	if len(g.states) == 0 {
		return nil, fmt.Errorf("%s: no states", path)
	}
	return g, sc.Err()
}

// fnRe matches one pair "k :> v" of a TLC function value.
var fnRe = regexp.MustCompile(`"?(\w+)"? :> ("[^"]*"|\w+)`)

// fn parses a function value of TLC, "(w1 :> 1 @@ w2 :> 2)", to a map.
func fn(v string) map[string]string {
	out := map[string]string{}
	for _, m := range fnRe.FindAllStringSubmatch(v, -1) {
		out[m[1]] = strings.Trim(m[2], `"`)
	}
	return out
}
