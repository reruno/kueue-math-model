package main

import (
	"bytes"
	"crypto/sha256"
	"encoding/hex"
	"fmt"
	"go/ast"
	"go/parser"
	"go/printer"
	"go/token"
	"io/fs"
	"os"
	"path"
	"path/filepath"
	"sort"
	"strings"

	"golang.org/x/mod/modfile"
	"golang.org/x/tools/go/ast/astutil"
)

// Func is one function or method declaration in the Kueue source.
type Func struct {
	File string `json:"file"`
	Line int    `json:"line"`
	End  int    `json:"end"`
	Hash string `json:"hash"`
	pkg  string // the package name, for "workload.Evict"
	recv string // the receiver type name, empty for a function
	name string
}

// Entry is one resolved @code field: the model action and the function key.
type Entry struct {
	Action string `json:"action"`
	Ref    Ref    `json:"ref"`
	Key    string `json:"key,omitempty"`
	Status string `json:"status"` // statusOK or statusNotFound
	Note   string `json:"note,omitempty"`
}

const (
	statusOK       = "ok"
	statusNotFound = "not-found" // error: no function with the name
)

// IndexSource hashes all non-test functions under tree/pkg.
func IndexSource(tree string) (map[string]*Func, error) {
	data, err := os.ReadFile(filepath.Join(tree, "go.mod"))
	if err != nil {
		return nil, err
	}
	module := modfile.ModulePath(data)
	funcs := map[string]*Func{}
	err = filepath.WalkDir(filepath.Join(tree, "pkg"), func(path string, d fs.DirEntry, err error) error {
		if err != nil || d.IsDir() || !strings.HasSuffix(path, ".go") || strings.HasSuffix(path, "_test.go") {
			return err
		}
		rel, _ := filepath.Rel(tree, path)
		fset := token.NewFileSet()
		f, err := parser.ParseFile(fset, path, nil, parser.SkipObjectResolution)
		if err != nil {
			return err
		}
		pkgPath := module + "/" + filepath.ToSlash(filepath.Dir(rel))
		for _, decl := range f.Decls {
			fd, ok := decl.(*ast.FuncDecl)
			if !ok || fd.Name.Name == "init" || fd.Name.Name == "_" {
				continue
			}
			recv, star := recvName(fd)
			key := pkgPath + "." + fd.Name.Name
			if recv != "" {
				key = "(" + star + pkgPath + "." + recv + ")." + fd.Name.Name
			}
			fn := &Func{
				File: filepath.ToSlash(rel),
				Line: fset.Position(fd.Pos()).Line,
				End:  fset.Position(fd.End()).Line,
				Hash: hashFunc(fset, fd),
				pkg:  f.Name.Name,
				recv: recv,
				name: fd.Name.Name,
			}
			if old, ok := funcs[key]; ok {
				// The same key in two files with build tags: hash both.
				fn.Hash = combine(old.Hash, fn.Hash)
			}
			funcs[key] = fn
		}
		return nil
	})
	return funcs, err
}

func recvName(fd *ast.FuncDecl) (name, star string) {
	if fd.Recv == nil || len(fd.Recv.List) == 0 {
		return "", ""
	}
	t := fd.Recv.List[0].Type
	if s, ok := t.(*ast.StarExpr); ok {
		star, t = "*", s.X
	}
	switch x := t.(type) {
	case *ast.IndexExpr:
		t = x.X
	case *ast.IndexListExpr:
		t = x.X
	}
	if id, ok := t.(*ast.Ident); ok {
		return id.Name, star
	}
	return "?", star
}

// hashFunc prints the declaration without comments and hashes it. A change
// of a comment or of the empty lines does not change the hash. The closures are in the body, so
// they are in the hash. The statements that only log, record a metric or
// send an event are not in the hash (see quiet): they change no fact of the
// model, and Kueue changes them often.
func hashFunc(fset *token.FileSet, fd *ast.FuncDecl) string {
	c := *fd
	c.Doc = nil
	if c.Body != nil {
		c.Body = astutil.Apply(c.Body, func(cur *astutil.Cursor) bool {
			if s, ok := cur.Node().(ast.Stmt); ok && cur.Index() >= 0 && quiet(s) {
				cur.Delete()
				return false
			}
			return true
		}, nil).(*ast.BlockStmt)
	}
	var buf bytes.Buffer
	cfg := printer.Config{Mode: printer.UseSpaces | printer.TabIndent, Tabwidth: 8}
	if err := cfg.Fprint(&buf, fset, &c); err != nil {
		panic(err)
	}
	// go/printer keeps the line positions, so a comment line becomes an
	// empty line. Drop the empty lines and the indentation.
	h := sha256.New()
	for _, l := range strings.Split(buf.String(), "\n") {
		if l = strings.TrimSpace(l); l != "" {
			h.Write([]byte(l + "\n"))
		}
	}
	return hex.EncodeToString(h.Sum(nil)[:8])
}

// quiet tells if a statement only logs, records a metric or sends an
// event:
//   - log.V(3).Info(...), log.Error(...), and the assignments of a logger
//     (log := ctrl.LoggerFrom(ctx), ctx = ctrl.LoggerInto(ctx, log));
//   - metrics.<Func>(...), also a chain such as
//     metrics.X.WithLabelValues(...).Inc();
//   - recorder.Eventf(...).
//
// The check uses names only: the source has no types here.
func quiet(s ast.Stmt) bool {
	switch s := s.(type) {
	case *ast.ExprStmt:
		call, ok := s.X.(*ast.CallExpr)
		if !ok {
			return false
		}
		sel, ok := call.Fun.(*ast.SelectorExpr)
		if !ok {
			return false
		}
		switch sel.Sel.Name {
		case "Info", "Error":
			if logger(sel.X) {
				return true
			}
		case "Event", "Eventf", "AnnotatedEventf":
			if strings.Contains(strings.ToLower(lastName(sel.X)), "recorder") {
				return true
			}
		}
		return rootName(call) == "metrics"
	case *ast.AssignStmt:
		if len(s.Rhs) == 1 {
			if call, ok := s.Rhs[0].(*ast.CallExpr); ok {
				if sel, ok := call.Fun.(*ast.SelectorExpr); ok && sel.Sel.Name == "LoggerInto" {
					return true
				}
			}
		}
		for _, l := range s.Lhs {
			if !logger(l) {
				return false
			}
		}
		return true
	}
	return false
}

// logger tells if an expression is a logger: a name with "log" in it (log,
// logger, logV, s.log), or a call on a logger (log.V(3), log.WithValues),
// or ctrl.LoggerFrom(ctx).
func logger(e ast.Expr) bool {
	switch e := e.(type) {
	case *ast.Ident, *ast.SelectorExpr:
		return strings.Contains(strings.ToLower(lastName(e)), "log")
	case *ast.CallExpr:
		sel, ok := e.Fun.(*ast.SelectorExpr)
		if !ok {
			return false
		}
		switch sel.Sel.Name {
		case "V", "WithValues", "WithName":
			return logger(sel.X)
		case "LoggerFrom", "FromContextOrDiscard":
			return true
		}
	}
	return false
}

// lastName returns the last name of an identifier or a selector: "log" for
// s.log.
func lastName(e ast.Expr) string {
	switch e := e.(type) {
	case *ast.Ident:
		return e.Name
	case *ast.SelectorExpr:
		return e.Sel.Name
	}
	return ""
}

// rootName returns the first identifier of a chain of calls and
// selectors: "metrics" for metrics.X.WithLabelValues(...).Inc().
func rootName(e ast.Expr) string {
	for {
		switch x := e.(type) {
		case *ast.CallExpr:
			e = x.Fun
		case *ast.SelectorExpr:
			e = x.X
		case *ast.Ident:
			return x.Name
		default:
			return ""
		}
	}
}

func combine(a, b string) string {
	s := []string{a, b}
	sort.Strings(s)
	sum := sha256.Sum256([]byte(s[0] + s[1]))
	return hex.EncodeToString(sum[:8])
}

// Resolve maps each @code field of each action to a function key in funcs.
func Resolve(actions []Action, funcs map[string]*Func) []Entry {
	syms := symbolIndex(funcs)
	var out []Entry
	for _, a := range actions {
		for _, r := range a.Refs {
			e := resolveSymbol(r, syms)
			e.Action = a.ID
			out = append(out, e)
		}
	}
	return out
}

// symbolIndex maps each symbol "<dir>.<Func>" and "<dir>.<Type>.<Method>"
// to its function key.
func symbolIndex(funcs map[string]*Func) map[string]string {
	idx := map[string]string{}
	for k, f := range funcs {
		s := path.Dir(f.File) + "."
		if f.recv != "" {
			s += f.recv + "."
		}
		idx[s+f.name] = k
	}
	return idx
}

// resolveSymbol finds the function of an annotation: a package path and a
// name. Go allows only one function with a name in a package, and one
// method with a name on a type, so the match is exact.
func resolveSymbol(r Ref, idx map[string]string) Entry {
	e := Entry{Ref: r}
	if k, ok := idx[r.Pkg+"."+r.Name]; ok {
		e.Key, e.Status = k, statusOK
		return e
	}
	e.Status = statusNotFound
	e.Note = fmt.Sprintf("no function %s in the package %s", r.Name, r.Pkg)
	return e
}

// short removes the module path from a function key, for the report.
func short(key string) string {
	return strings.ReplaceAll(key, "sigs.k8s.io/kueue/", "")
}
