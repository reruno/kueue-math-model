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
// they are in the hash.
func hashFunc(fset *token.FileSet, fd *ast.FuncDecl) string {
	c := *fd
	c.Doc = nil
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
