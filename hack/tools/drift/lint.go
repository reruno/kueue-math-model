package main

import (
	"fmt"
	"io/fs"
	"os"
	"path/filepath"
	"regexp"
	"sort"
	"strconv"
	"strings"
)

// Lint checks the annotations of the modules (docs/annotations.md). If
// funcs is not nil, it also checks the names against the Kueue source at
// the pinned ref: funcs from IndexSource and apis from IndexAPIs.
func Lint(mods []*Module, funcs map[string]*Func, apis map[string]bool) []Problem {
	var ps []Problem
	syms := symbolIndex(funcs)
	resolve := func(m *Module, f *Field, what string) {
		if funcs == nil {
			return
		}
		if e := resolveSymbol(f.Ref, syms); e.Status != statusOK {
			ps = append(ps, problem(m, f.Line, "error", "code-name", fmt.Sprintf("%s: %s.", what, e.Note)))
		}
	}
	// A contract is a spec that another spec instantiates. It tells what
	// Kueue must guarantee, so it has no link to the code. The spec that
	// refines it has the links.
	contractOf := map[string]string{}
	for _, m := range mods {
		for _, in := range m.Instances {
			contractOf[in] = m.Name
		}
	}

	for _, m := range mods {
		ps = append(ps, m.Problems...)
		if by, ok := contractOf[m.Name]; ok {
			why := fmt.Sprintf("%s is a contract (%s instantiates it). Put the links to the code in %s.", m.Name, by, by)
			for _, n := range m.Legacy {
				ps = append(ps, problem(m, n, "warning", "legacy", `Remove the old "Code:" comment. `+why))
			}
			for _, f := range m.fields() {
				ps = append(ps, problem(m, f.Line, "error", "contract-field", "Remove the field @"+f.Name+". "+why))
			}
			continue
		}
		for _, n := range m.Legacy {
			ps = append(ps, problem(m, n, "warning", "legacy",
				`Convert the old "Code:" comment to @code or @env fields.`))
		}
		for _, op := range m.Actions() {
			if !anchored(op) {
				ps = append(ps, problem(m, op.Line, "error", "action-anchor",
					fmt.Sprintf("The action %s has no @code or @env field.", op.Name)))
			}
		}
		for _, op := range m.Order {
			for _, f := range op.Fields {
				if f.Bad != "" {
					continue
				}
				switch f.Name {
				case fCode:
					resolve(m, f, "@code")
				case fEnv:
				default:
					ps = append(ps, problem(m, f.Line, "error", "field-place",
						"Do not put @"+f.Name+" above an operator. See docs/annotations.md."))
				}
			}
		}
		for _, v := range m.Vars {
			if len(v.Writes) == 0 {
				ps = append(ps, problem(m, v.Line, "error", "variable-writes",
					"The variable "+v.Name+" has no @writes field. Put it before the variables of its group."))
			}
		}
		seen := map[int]bool{}
		for _, v := range m.Vars {
			for _, f := range v.Writes {
				if seen[f.Line] || f.Bad != "" {
					continue
				}
				seen[f.Line] = true
				switch {
				case f.Kind == "call":
					resolve(m, f, "@writes")
				case f.Kind == "api" && apis != nil && !apis[f.Group+"/"+f.APIKnd]:
					ps = append(ps, problem(m, f.Line, "error", "writes-api",
						fmt.Sprintf("No API kind %s in the group %s.", f.APIKnd, f.Group)))
				}
			}
		}
		for _, f := range m.NotModeled {
			switch {
			case f.Bad != "":
			case f.Ref.Name != "":
				resolve(m, f, "@not-modeled")
			case funcs != nil && !hasPackage(funcs, f.Ref.Pkg):
				ps = append(ps, problem(m, f.Line, "error", "code-name",
					"@not-modeled: no Go package "+f.Ref.Pkg+"."))
			}
		}
	}
	sort.SliceStable(ps, func(i, j int) bool { return posLess(ps[i].Pos, ps[j].Pos) })
	return ps
}

// hasPackage reports whether the source has the package dir or a
// subpackage of it.
func hasPackage(funcs map[string]*Func, dir string) bool {
	for _, f := range funcs {
		if strings.HasPrefix(f.File, dir+"/") {
			return true
		}
	}
	return false
}

func anchored(op *Op) bool {
	for _, f := range op.Fields {
		if f.Bad == "" && (f.Name == fCode || f.Name == fEnv) {
			return true
		}
	}
	return false
}

func posLess(a, b string) bool {
	fa, la, _ := strings.Cut(a, ":")
	fb, lb, _ := strings.Cut(b, ":")
	if fa != fb {
		return fa < fb
	}
	na, _ := strconv.Atoi(la)
	nb, _ := strconv.Atoi(lb)
	return na < nb
}

var (
	groupMarkerRe = regexp.MustCompile(`\+groupName=(\S*)`)
	groupConstRe  = regexp.MustCompile(`\bGroupName\s*=\s*"([^"]*)"|\bGroup:\s*"([^"]*)"`)
	structRe      = regexp.MustCompile(`(?m)^type ([A-Z]\w*) struct`)
	versionRe     = regexp.MustCompile(`^v\d+((alpha|beta)\d+)?$`)
)

// IndexAPIs returns the API kinds in the tree as "<group>/<Kind>": the
// Kueue APIs in apis/ and the APIs in the version folders of vendor/ (for
// example vendor/k8s.io/api/batch/v1). The core group is "core".
func IndexAPIs(tree string) (map[string]bool, error) {
	kinds, _, err := indexAPIPackages(tree)
	return kinds, err
}

// indexAPIPackages returns the API kinds as in IndexAPIs, and the API group
// of each Go package of an API version.
func indexAPIPackages(tree string) (map[string]bool, map[string]string, error) {
	out := map[string]bool{}
	groups := map[string]string{}
	for _, root := range []string{"apis", "vendor"} {
		err := filepath.WalkDir(filepath.Join(tree, root), func(path string, d fs.DirEntry, err error) error {
			if err != nil || !d.IsDir() {
				return err
			}
			// In vendor/, only the folders of an API version (v1, v1beta2).
			if root == "vendor" && !versionRe.MatchString(d.Name()) {
				return nil
			}
			files, _ := filepath.Glob(filepath.Join(path, "*.go"))
			group, found := "", false
			var kinds []string
			for _, f := range files {
				b := filepath.Base(f)
				if strings.HasSuffix(b, "_test.go") || strings.HasSuffix(b, ".pb.go") || strings.HasPrefix(b, "zz_generated") {
					continue
				}
				data, err := os.ReadFile(f)
				if err != nil {
					return err
				}
				if g := groupMarkerRe.FindSubmatch(data); g != nil {
					group, found = string(g[1]), true
				} else if g := groupConstRe.FindSubmatch(data); g != nil && !found {
					group, found = string(g[1])+string(g[2]), true
				}
				for _, k := range structRe.FindAllSubmatch(data, -1) {
					kinds = append(kinds, string(k[1]))
				}
			}
			if !found {
				return nil
			}
			if group == "" {
				group = "core"
			}
			rel, _ := filepath.Rel(tree, path)
			rel = filepath.ToSlash(rel)
			if pkg, ok := strings.CutPrefix(rel, "vendor/"); ok {
				groups[pkg] = group
			} else {
				groups[modulePath+"/"+rel] = group
			}
			for _, k := range kinds {
				out[group+"/"+k] = true
			}
			return nil
		})
		if err != nil {
			return nil, nil, err
		}
	}
	return out, groups, nil
}

// fields returns all valid fields of the module.
func (m *Module) fields() []*Field {
	var out []*Field
	seen := map[int]bool{}
	add := func(f *Field) {
		if f.Bad == "" && !seen[f.Line] {
			seen[f.Line] = true
			out = append(out, f)
		}
	}
	for _, op := range m.Order {
		for _, f := range op.Fields {
			add(f)
		}
	}
	for _, v := range m.Vars {
		for _, f := range v.Writes {
			add(f)
		}
	}
	for _, f := range m.NotModeled {
		add(f)
	}
	return out
}
