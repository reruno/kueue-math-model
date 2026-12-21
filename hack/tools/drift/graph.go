package main

import (
	"fmt"
	"go/types"
	"os"
	"sort"
	"strings"
	"time"

	"golang.org/x/tools/go/callgraph/cha"
	"golang.org/x/tools/go/callgraph/vta"
	"golang.org/x/tools/go/packages"
	"golang.org/x/tools/go/ssa"
	"golang.org/x/tools/go/ssa/ssautil"
)

// Config tells the graph where the paths end and which packages it skips.
// It comes from the fields of the model (see NewConfig).
type Config struct {
	// Sinks: the function key of each sink, with its label: "api" for the
	// API writes, or the variables that a "@writes: call" sink writes.
	Sinks map[string]string
	// APIKinds: the kinds that the model tracks, as <group>/<Kind>.
	APIKinds map[string]bool
	// Groups: the API group of each Go package of an API version.
	Groups map[string]string
	// Outside: the package paths that the model leaves out. The tool does
	// not follow calls into them or into their subpackages.
	Outside []string
	// Inside: the package paths that @code fields name. They are not
	// outside.
	Inside []string
}

// apiWriters are the methods of the controller-runtime client that write
// an object. The tool matches the method of the interface, so a call
// through any client (client.Client, client.StatusWriter) counts.
var apiWriters = map[string][]string{
	"sigs.k8s.io/controller-runtime/pkg/client.Writer":            {"Create", "Update", "Patch", "Delete", "DeleteAllOf", "Apply"},
	"sigs.k8s.io/controller-runtime/pkg/client.SubResourceWriter": {"Create", "Update", "Patch", "Apply"},
}

// NewConfig makes the configuration of the graph from the fields of the
// model and the API packages of the tree.
func NewConfig(sc *Scope, groups map[string]string) *Config {
	c := &Config{Sinks: map[string]string{}, APIKinds: map[string]bool{}, Groups: groups,
		Outside: sc.Outside, Inside: sc.Inside}
	for t, ms := range apiWriters {
		for _, m := range ms {
			c.Sinks["("+t+")."+m] = "api"
		}
	}
	for k, vars := range sc.Calls {
		c.Sinks[k] = vars
	}
	for gk := range sc.APIKinds {
		c.APIKinds[gk] = true
	}
	return c
}

func (c *Config) outside(key string) bool {
	pkg := keyPkg(key)
	for _, p := range c.Inside {
		if pkg == p {
			return false
		}
	}
	for _, p := range c.Outside {
		if pkg == p || strings.HasPrefix(pkg, p+"/") {
			return true
		}
	}
	return false
}

// sinkOf returns the label and the key of the sink that the call calls, or
// "". An API write is a sink only if the model tracks the kind of the
// object, or if the tool cannot tell the kind.
func (c *Config) sinkOf(call *ssa.CallCommon) string {
	var obj *types.Func
	if call.IsInvoke() {
		obj = call.Method
	} else if callee := call.StaticCallee(); callee != nil {
		obj, _ = callee.Object().(*types.Func)
	}
	if obj == nil {
		return ""
	}
	k := keyOf(obj)
	label := c.Sinks[k]
	if label != "api" {
		if label == "" {
			return ""
		}
		return "[" + label + "] " + k
	}
	gk := c.objectKind(call)
	switch {
	case gk == "":
		gk = "?"
	case !c.APIKinds[gk]:
		return ""
	}
	return "[api " + gk + "] " + k
}

// objectKind returns the <group>/<Kind> of the object that an API write
// sends, or "" if the static type does not tell it: for example an
// unstructured object, or a client.Object that a caller gives.
func (c *Config) objectKind(call *ssa.CallCommon) string {
	i := 1 // the arguments are (ctx, obj, ...)
	if !call.IsInvoke() {
		i = 2 // the receiver comes first
	}
	if len(call.Args) <= i {
		return ""
	}
	mi, ok := call.Args[i].(*ssa.MakeInterface)
	if !ok {
		return ""
	}
	t := mi.X.Type()
	if p, ok := t.(*types.Pointer); ok {
		t = p.Elem()
	}
	n, ok := types.Unalias(t).(*types.Named)
	if !ok || n.Obj().Pkg() == nil {
		return ""
	}
	o := n.Origin().Obj()
	if g, ok := c.Groups[o.Pkg().Path()]; ok {
		return g + "/" + o.Name()
	}
	if kind, ok := strings.CutSuffix(o.Name(), "ApplyConfiguration"); ok {
		for gk := range c.APIKinds {
			if strings.HasSuffix(gk, "/"+kind) {
				return gk
			}
		}
		return "other/" + kind
	}
	return ""
}

// keyPkg returns the package path of a function key.
func keyPkg(key string) string {
	k := strings.TrimPrefix(strings.TrimPrefix(key, "("), "*")
	if i := strings.Index(k, ")"); i >= 0 {
		k = k[:i]
	}
	return k[:strings.LastIndex(k, ".")]
}

// Graph is the result of the call graph analysis for one tree.
type Graph struct {
	// Writers: each Kueue function that calls a sink directly (its closures
	// included), with the sinks that it calls.
	Writers map[string][]string `json:"writers"`
	// Entries: for each entry key, the watched set and the low set.
	Entries map[string]*Watched `json:"entries"`
	// MissingSinks: the sinks that do not exist in this tree.
	MissingSinks []string `json:"missingSinks,omitempty"`
	Stats        string   `json:"stats"`
}

// Watched is the result for one entry.
type Watched struct {
	Found bool `json:"found"`
	// Path: each function on a path from the entry to a sink, with the
	// function before it on one shortest path. The entry has "".
	Path map[string]string `json:"path,omitempty"`
	// Low: the functions that the entry reaches but that reach no sink.
	Low []string `json:"low,omitempty"`
}

// BuildGraph loads the Kueue packages in tree and computes the watched sets.
func BuildGraph(tree string, cfg *Config, entryKeys []string) (*Graph, error) {
	t0 := time.Now()
	lcfg := &packages.Config{
		Mode: packages.NeedName | packages.NeedFiles | packages.NeedImports |
			packages.NeedTypes | packages.NeedSyntax | packages.NeedTypesInfo,
		Dir: tree,
		// The dependencies come from export data, so only the Kueue
		// packages have syntax in memory.
		Env: append(os.Environ(), "GOFLAGS=-mod=vendor -trimpath -p=2"),
	}
	pkgs, err := packages.Load(lcfg, "./pkg/...")
	if err != nil {
		return nil, err
	}
	if n := packages.PrintErrors(pkgs); n > 0 {
		return nil, fmt.Errorf("%d errors when loading the packages", n)
	}
	tLoad := time.Since(t0)

	prog := ssa.NewProgram(pkgs[0].Fset, ssa.InstantiateGenerics)
	created := map[*types.Package]bool{}
	for _, p := range pkgs {
		prog.CreatePackage(p.Types, p.Syntax, p.TypesInfo, false)
		created[p.Types] = true
	}
	var visit func(tp *types.Package)
	visit = func(tp *types.Package) {
		for _, imp := range tp.Imports() {
			if !created[imp] {
				created[imp] = true
				prog.CreatePackage(imp, nil, nil, true)
				visit(imp)
			}
		}
	}
	for _, p := range pkgs {
		visit(p.Types)
	}
	prog.Build()

	funcs := map[*ssa.Function]bool{}
	for fn := range ssautil.AllFunctions(prog) {
		if fn.Blocks != nil {
			funcs[fn] = true
		}
	}
	cg := vta.CallGraph(funcs, cha.CallGraph(prog))
	tGraph := time.Since(t0)

	g := &Graph{Writers: map[string][]string{}, Entries: map[string]*Watched{}}
	g.MissingSinks = missingSinks(created, cfg.Sinks)

	// The graph has one node for each SSA function: a closure is a node of
	// its own. The report uses the owner keys: a closure and a generic
	// instance belong to the declared function.
	owner := map[*ssa.Function]string{}
	for fn := range funcs {
		if k, ok := ownerKey(fn); ok && !cfg.outside(k) {
			owner[fn] = k
		}
	}
	succ := map[*ssa.Function][]*ssa.Function{}
	writes := map[*ssa.Function]bool{}
	writer := map[string]map[string]bool{}
	for fn, k := range owner {
		// Find the sinks in the instructions, not in the call graph: VTA
		// finds no callee for a client that comes from outside Kueue.
		for _, b := range fn.Blocks {
			for _, ins := range b.Instrs {
				call, ok := ins.(ssa.CallInstruction)
				if !ok {
					continue
				}
				// The body of a sink is not a writer: the sink is the write.
				if s := cfg.sinkOf(call.Common()); s != "" && cfg.Sinks[k] == "" {
					writes[fn] = true
					if writer[k] == nil {
						writer[k] = map[string]bool{}
					}
					writer[k][s] = true
				}
				// The call graph has no body for code outside Kueue. If
				// Kueue gives a function to such code (for example
				// wait.UntilWithContext(ctx, s.schedule)), count it as
				// called.
				if callee := call.Common().StaticCallee(); callee == nil || callee.Blocks == nil {
					for _, arg := range call.Common().Args {
						var f *ssa.Function
						switch v := arg.(type) {
						case *ssa.Function:
							f = v
						case *ssa.MakeClosure:
							f, _ = v.Fn.(*ssa.Function)
						}
						if f != nil {
							for _, c := range calleeFns(f, 0) {
								if _, ok := owner[c]; ok {
									succ[fn] = append(succ[fn], c)
								}
							}
						}
					}
				}
			}
		}
		if n := cg.Nodes[fn]; n != nil {
			for _, e := range n.Out {
				if cfg.sinkOf(e.Site.Common()) != "" {
					continue
				}
				for _, c := range calleeFns(e.Callee.Func, 0) {
					if _, ok := owner[c]; ok && cfg.Sinks[owner[c]] == "" {
						succ[fn] = append(succ[fn], c)
					}
				}
			}
		}
	}
	for k, s := range writer {
		g.Writers[k] = sortedKeys(s)
	}

	// For each owner key, its declared functions (more than one for a
	// generic function).
	roots := map[string][]*ssa.Function{}
	for fn, k := range owner {
		if fn.Parent() == nil {
			roots[k] = append(roots[k], fn)
		}
	}

	for _, ek := range entryKeys {
		w := &Watched{Path: map[string]string{}}
		g.Entries[ek] = w
		if len(roots[ek]) == 0 {
			continue
		}
		w.Found = true
		// A forward search from the entry. Follow a call into a closure
		// only after its owner is reached: the owner creates the closure.
		// VTA does not tell which caller gave a closure to a helper.
		from := map[*ssa.Function]*ssa.Function{}
		reached := map[string]bool{ek: true}
		parent := map[string]string{ek: ""} // the owner that first reached each owner
		pending := map[string][]*ssa.Function{}
		var queue []*ssa.Function
		visit := func(c, p *ssa.Function) {
			if _, ok := from[c]; ok {
				return
			}
			if c.Parent() != nil && !reached[owner[c]] {
				pending[owner[c]] = append(pending[owner[c]], c)
				return
			}
			from[c] = p
			queue = append(queue, c)
			if k := owner[c]; !reached[k] {
				reached[k] = true
				parent[k] = owner[p]
				for _, q := range pending[k] {
					if _, ok := from[q]; !ok {
						from[q] = p
						queue = append(queue, q)
					}
				}
				delete(pending, k)
			}
		}
		for _, r := range roots[ek] {
			visit(r, nil)
		}
		for len(queue) > 0 {
			fn := queue[0]
			queue = queue[1:]
			for _, c := range succ[fn] {
				visit(c, fn)
			}
		}
		// The watched functions reach a sink inside the reached graph.
		pred := map[*ssa.Function][]*ssa.Function{}
		for fn := range from {
			for _, c := range succ[fn] {
				if _, ok := from[c]; ok {
					pred[c] = append(pred[c], fn)
				}
			}
		}
		onPath := map[*ssa.Function]bool{}
		queue = queue[:0]
		for fn := range from {
			if writes[fn] {
				onPath[fn] = true
				queue = append(queue, fn)
			}
		}
		for len(queue) > 0 {
			fn := queue[0]
			queue = queue[1:]
			for _, p := range pred[fn] {
				if !onPath[p] {
					onPath[p] = true
					queue = append(queue, p)
				}
			}
		}
		for fn := range from {
			if onPath[fn] {
				w.Path[owner[fn]] = parent[owner[fn]]
			}
		}
		w.Path[ek] = ""
		for k := range reached {
			if _, ok := w.Path[k]; !ok {
				w.Low = append(w.Low, k)
			}
		}
		sort.Strings(w.Low)
	}
	g.Stats = fmt.Sprintf("packages %d, ssa functions %d, kueue functions %d, writers %d, load %s, call graph %s",
		len(pkgs), len(funcs), len(owner), len(writer), tLoad.Round(time.Second), (tGraph - tLoad).Round(time.Second))
	return g, nil
}

// ownerKey returns the key of the declared Kueue function that contains fn.
func ownerKey(fn *ssa.Function) (string, bool) {
	for fn.Parent() != nil {
		fn = fn.Parent()
	}
	if o := fn.Origin(); o != nil {
		fn = o
	}
	if fn.Synthetic != "" {
		return "", false
	}
	obj, ok := fn.Object().(*types.Func)
	if !ok || obj.Pkg() == nil || !strings.HasPrefix(obj.Pkg().Path(), "sigs.k8s.io/kueue/") {
		return "", false
	}
	return keyOf(obj), true
}

// calleeFns returns the Kueue functions for a callee. A synthetic wrapper
// (a bound method, a promoted method) is transparent.
func calleeFns(fn *ssa.Function, depth int) []*ssa.Function {
	if _, ok := ownerKey(fn); ok {
		return []*ssa.Function{fn}
	}
	if fn.Synthetic == "" || depth > 3 {
		return nil
	}
	var out []*ssa.Function
	for _, b := range fn.Blocks {
		for _, ins := range b.Instrs {
			if call, ok := ins.(ssa.CallInstruction); ok {
				if callee := call.Common().StaticCallee(); callee != nil {
					out = append(out, calleeFns(callee, depth+1)...)
				}
			}
		}
	}
	return out
}

// keyOf returns the function key: pkg.Func, (pkg.T).M or (*pkg.T).M.
func keyOf(f *types.Func) string {
	f = f.Origin()
	sig := f.Type().(*types.Signature)
	r := sig.Recv()
	if r == nil {
		if f.Pkg() == nil {
			return f.Name()
		}
		return f.Pkg().Path() + "." + f.Name()
	}
	t, star := r.Type(), ""
	if p, ok := t.(*types.Pointer); ok {
		t, star = p.Elem(), "*"
	}
	t = types.Unalias(t)
	if n, ok := t.(*types.Named); ok {
		o := n.Origin().Obj()
		pkg := ""
		if o.Pkg() != nil {
			pkg = o.Pkg().Path() + "."
		}
		return "(" + star + pkg + o.Name() + ")." + f.Name()
	}
	return "(" + star + types.TypeString(t, nil) + ")." + f.Name()
}

func missingSinks(created map[*types.Package]bool, sinks map[string]string) []string {
	have := map[string]bool{}
	byPath := map[string]*types.Package{}
	for p := range created {
		byPath[p.Path()] = p
	}
	for k := range sinks {
		pkg := byPath[keyPkg(k)]
		if pkg == nil {
			continue
		}
		name := strings.TrimPrefix(strings.TrimPrefix(k, "("), "*")
		name = name[strings.LastIndex(name[:strings.Index(name, ")")], ".")+1 : strings.Index(name, ")")]
		method := k[strings.LastIndex(k, ".")+1:]
		obj, _ := pkg.Scope().Lookup(name).(*types.TypeName)
		if obj == nil {
			continue
		}
		var t types.Type = obj.Type()
		if strings.HasPrefix(k, "(*") {
			t = types.NewPointer(t)
		}
		if m, _, _ := types.LookupFieldOrMethod(t, true, pkg, method); m != nil {
			have[k] = true
		}
	}
	var out []string
	for k := range sinks {
		if !have[k] {
			out = append(out, k)
		}
	}
	sort.Strings(out)
	return out
}

func sortedKeys[V any](m map[string]V) []string {
	out := make([]string, 0, len(m))
	for k := range m {
		out = append(out, k)
	}
	sort.Strings(out)
	return out
}
