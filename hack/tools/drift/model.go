package main

import (
	"sort"
	"strconv"
	"strings"
)

// Action is one TLA+ operator with @code or @env fields.
type Action struct {
	ID    string `json:"id"`    // <Module>!<Operator>, for example Controllers!Reserve
	Where string `json:"where"` // the first field: tla-plus/Controllers/Controllers.tla:654
	Text  string `json:"text"`  // the fields in one line
	Refs  []Ref  `json:"refs,omitempty"`
	None  bool   `json:"none,omitempty"` // an @env field: Kueue does not do this step
}

// Ref names a Go function: a package path relative to the Kueue repository
// and a name, for example pkg/scheduler and Scheduler.admit. A package
// field of @not-modeled has no name.
type Ref struct {
	Pkg  string `json:"pkg"`
	Name string `json:"name,omitempty"`
}

func (r Ref) String() string {
	if r.Name == "" {
		return r.Pkg
	}
	return r.Pkg + "." + r.Name
}

// Scope is what the fields of the model say about the Kueue code, other
// than the steps: where the paths end, and the code that the model leaves
// out. The drift tool uses it instead of configuration files.
type Scope struct {
	// Calls: the function key of each "@writes: call" sink, with the
	// variables that it writes.
	Calls map[string]string `json:"calls"`
	// APIKinds: the kinds of "@writes: api", as <group>/<Kind>, with the
	// variables that they hold.
	APIKinds map[string]string `json:"apiKinds"`
	// NotModeled: the function key of each @not-modeled function, with
	// the reason.
	NotModeled map[string]string `json:"notModeled"`
	// Outside: the Go package paths of the @not-modeled packages. The
	// tool does not follow calls into them or into their subpackages.
	Outside []string `json:"outside"`
	// Inside: the Go package paths that @code fields name. They are not
	// outside, also if an outside package contains them.
	Inside []string `json:"inside"`
}

// ParseModel reads the @code and @env fields of the specs in dir/tla-plus.
func ParseModel(dir string) ([]Action, error) {
	mods, err := ReadModules(dir)
	if err != nil {
		return nil, err
	}
	var out []Action
	for _, m := range mods {
		for _, op := range m.Order {
			if a, ok := annotatedAction(m, op); ok {
				out = append(out, a)
			}
		}
	}
	return out, nil
}

// annotatedAction makes an Action from the @code and @env fields of op.
func annotatedAction(m *Module, op *Op) (Action, bool) {
	a := Action{ID: m.Name + "!" + op.Name}
	var text []string
	for _, f := range op.Fields {
		if f.Bad != "" {
			continue
		}
		switch f.Name {
		case fCode:
			a.Refs = append(a.Refs, f.Ref)
		case fEnv:
			a.None = true
		default:
			continue
		}
		if a.Where == "" {
			a.Where = m.Path + ":" + strconv.Itoa(f.Line)
		}
		text = append(text, "@"+f.Name+": "+f.Value)
	}
	a.Text = strings.Join(text, "; ")
	return a, a.Where != ""
}

// ParseScope reads the @writes and @not-modeled fields of the specs in dir
// and resolves the names in funcs (the Kueue source at the pinned ref).
// It returns the names that do not resolve: "make lint" reports them.
func ParseScope(dir string, funcs map[string]*Func) (*Scope, []string, error) {
	mods, err := ReadModules(dir)
	if err != nil {
		return nil, nil, err
	}
	sc := &Scope{Calls: map[string]string{}, APIKinds: map[string]string{}, NotModeled: map[string]string{}}
	syms := symbolIndex(funcs)
	var missing []string
	resolve := func(r Ref) string {
		e := resolveSymbol(r, syms)
		if e.Status != statusOK {
			missing = append(missing, r.String())
		}
		return e.Key
	}
	addVars := func(m map[string]string, k, vars string) {
		if m[k] != "" {
			vars = m[k] + ", " + vars
		}
		m[k] = vars
	}
	inside := map[string]bool{}
	for _, m := range mods {
		groups := map[*Field][]string{}
		var order []*Field
		for _, v := range m.Vars {
			for _, f := range v.Writes {
				if groups[f] == nil {
					order = append(order, f)
				}
				groups[f] = append(groups[f], v.Name)
			}
		}
		for _, f := range order {
			if f.Bad != "" {
				continue
			}
			vars := strings.Join(groups[f], ", ")
			switch f.Kind {
			case "call":
				if k := resolve(f.Ref); k != "" {
					addVars(sc.Calls, k, vars)
					inside[modulePath+"/"+f.Ref.Pkg] = true
				}
			case "api":
				addVars(sc.APIKinds, f.Group+"/"+f.APIKnd, vars)
			}
		}
		for _, f := range m.NotModeled {
			if f.Bad != "" {
				continue
			}
			if f.Ref.Name == "" {
				sc.Outside = append(sc.Outside, modulePath+"/"+f.Ref.Pkg)
				continue
			}
			if k := resolve(f.Ref); k != "" {
				sc.NotModeled[k] = f.Text
			}
		}
		for _, op := range m.Order {
			for _, f := range op.Fields {
				if f.Bad == "" && f.Name == fCode {
					inside[modulePath+"/"+f.Ref.Pkg] = true
				}
			}
		}
	}
	sort.Strings(sc.Outside)
	sc.Inside = sortedKeys(inside)
	return sc, missing, nil
}

// modulePath is the Go module path of Kueue.
const modulePath = "sigs.k8s.io/kueue"

// symbolOf returns the field name of a function key: (*sigs.k8s.io/kueue/pkg/x.T).m
// is pkg/x.T.m.
func symbolOf(key string) string {
	k := strings.TrimPrefix(strings.TrimPrefix(key, "("), "*")
	k = strings.Replace(k, ")", "", 1)
	return strings.TrimPrefix(k, modulePath+"/")
}
