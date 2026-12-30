package main

import (
	"bufio"
	"io/fs"
	"os"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"
)

// The annotation fields. See docs/annotations.md.
const (
	fCode       = "code"
	fEnv        = "env"
	fWrites     = "writes"
	fNotModeled = "not-modeled"
)

// Module is the content of one .tla file that the lint and the drift tool use.
type Module struct {
	Name       string
	Path       string // relative to the model directory
	Ops        map[string]*Op
	Order      []*Op
	Vars       []*Var
	NotModeled []*Field
	Instances  []string  // the modules that this module instantiates (INSTANCE)
	Legacy     []int     // the lines with an old "Code:" comment
	Problems   []Problem // format problems that the parser finds
}

// Op is one top-level operator definition.
type Op struct {
	Name   string
	Line   int
	Body   string   // the code of the definition, without comments and strings
	Fields []*Field // the fields in the comment lines directly above the definition
}

// Var is one variable in the VARIABLES block, with the @writes fields of its group.
type Var struct {
	Name   string
	Line   int
	Writes []*Field
}

// Field is one annotation line: \* @<name>: <value>.
type Field struct {
	Name  string
	Value string // the value, with the continuation lines
	Line  int
	Bad   string // a format error, or ""

	Ref    Ref    // code, not-modeled, writes call
	Actor  string // env
	Kind   string // writes: api, call, none
	Group  string // writes api: the API group ("core" for the core group)
	APIKnd string // writes api: the kind
	Text   string // env, writes none, not-modeled: the free text
}

// Problem is one lint result.
type Problem struct {
	Pos   string // <path>:<line>
	Level string // error, warning
	Rule  string
	Msg   string
}

var (
	fieldRe  = regexp.MustCompile(`^@([a-z][a-z-]*):\s*(.*)$`)
	defRe    = regexp.MustCompile(`^([A-Za-z_]\w*)\s*(\([^)]*\))?\s*==`)
	identRe  = regexp.MustCompile(`[A-Za-z_]\w*`)
	primeRe  = regexp.MustCompile(`[\w)\]}]'|\bUNCHANGED\b`)
	stringRe = regexp.MustCompile(`"[^"]*"`)
	// A symbol: <package path>.<Func> or <package path>.<Type>.<Method>,
	// for example pkg/scheduler.Scheduler.admit. Kueue has no dots in the
	// names of its directories.
	symPat     = `([a-z][\w-]*(?:/[\w-]+)*)\.([A-Za-z_]\w*(?:\.[A-Za-z_]\w*)?)`
	codeValRe  = regexp.MustCompile(`^` + symPat + `$`)
	instanceRe = regexp.MustCompile(`\bINSTANCE\s+([A-Za-z_]\w*)`)
	envValRe   = regexp.MustCompile(`^(user|kubernetes|api-server|model): (\S.*)$`)
	apiValRe   = regexp.MustCompile(`^api ([a-z0-9][a-z0-9.-]*)/([A-Z]\w*)$`)
	callValRe  = regexp.MustCompile(`^call ` + symPat + `$`)
	noneValRe  = regexp.MustCompile(`^none: (\S.*)$`)
	notModRe   = regexp.MustCompile(`^` + symPat + `: (\S.*)$`)
	// A package: the model leaves out all its code and its subpackages.
	notModPkgRe = regexp.MustCompile(`^([a-z][\w-]*(?:/[\w-]+)*): (\S.*)$`)
	legacyRe    = regexp.MustCompile(`^\s*\\\*\s*Code:`)
	contTextRe  = regexp.MustCompile(`^\s{2,}(\S.*)$`)
)

// textFields can continue on the next comment lines.
var textFields = map[string]bool{fEnv: true, fWrites: true, fNotModeled: true}

// ReadModules parses the specs in dir/tla-plus. It skips the MC*.tla files,
// because they hold only TLC configuration.
func ReadModules(dir string) ([]*Module, error) {
	var out []*Module
	err := filepath.WalkDir(filepath.Join(dir, "tla-plus"), func(path string, entry fs.DirEntry, err error) error {
		if err != nil {
			return err
		}
		if entry.IsDir() || filepath.Ext(path) != ".tla" || strings.HasPrefix(entry.Name(), "MC") ||
			strings.Contains(entry.Name(), "_TTrace_") {
			return nil
		}
		rel, err := filepath.Rel(dir, path)
		if err != nil {
			return err
		}
		module, err := ParseModule(path, filepath.ToSlash(rel))
		if err != nil {
			return err
		}
		out = append(out, module)
		return nil
	})
	return out, err
}

// line is one source line, split into code and comment.
type line struct {
	n       int
	raw     string
	code    string // without comments and strings
	comment string // the text after "\*", or ""
	full    bool   // the line is only a "\*" comment
	col     int    // the column of "\*" in a full comment line
}

// ParseModule parses one .tla file.
func ParseModule(path, rel string) (*Module, error) {
	f, err := os.Open(path)
	if err != nil {
		return nil, err
	}
	defer f.Close()
	m := &Module{Name: strings.TrimSuffix(filepath.Base(path), ".tla"), Path: rel, Ops: map[string]*Op{}}

	var lines []line
	depth := 0 // the depth of (* *) comments
	sc := bufio.NewScanner(f)
	sc.Buffer(make([]byte, 1<<20), 1<<20)
	for n := 1; sc.Scan(); n++ {
		raw := sc.Text()
		l := line{n: n, raw: raw}
		var code strings.Builder
		for i := 0; i < len(raw); i++ {
			switch {
			case depth > 0 && strings.HasPrefix(raw[i:], "*)"):
				depth--
				i++
			case strings.HasPrefix(raw[i:], "(*"):
				depth++
				i++
			case depth > 0:
			case strings.HasPrefix(raw[i:], `\*`):
				l.comment = raw[i+2:]
				l.full = strings.TrimSpace(code.String()) == ""
				l.col = i
				i = len(raw)
			default:
				code.WriteByte(raw[i])
			}
		}
		l.code = stringRe.ReplaceAllString(code.String(), `""`)
		for _, in := range instanceRe.FindAllStringSubmatch(l.code, -1) {
			m.Instances = append(m.Instances, in[1])
		}
		if depth > 0 || strings.Contains(raw, "(*") {
			if fieldRe.MatchString(strings.TrimSpace(strings.Trim(strings.TrimSpace(raw), "(*)"))) {
				m.Problems = append(m.Problems, problem(m, n, "error", "field-place",
					"Put the field in a line comment (\\*), not in a (* *) comment."))
			}
		}
		if legacyRe.MatchString(raw) {
			m.Legacy = append(m.Legacy, n)
		}
		lines = append(lines, l)
	}
	if err := sc.Err(); err != nil {
		return nil, err
	}

	// The fields. A continuation line has 2 or more spaces after "\*".
	fieldAt := map[int]*Field{}
	cont := map[int]bool{} // the continuation lines of text fields
	var last *Field
	for _, l := range lines {
		if !l.full {
			if l.comment != "" && fieldRe.MatchString(strings.TrimSpace(l.comment)) {
				m.Problems = append(m.Problems, problem(m, l.n, "error", "field-place",
					"Put the field on its own comment line, not after code."))
			}
			last = nil
			continue
		}
		if fm := fieldRe.FindStringSubmatch(strings.TrimSpace(l.comment)); fm != nil {
			last = &Field{Name: fm[1], Value: strings.TrimSpace(fm[2]), Line: l.n}
			fieldAt[l.n] = last
			continue
		}
		// last is not nil only if the line before is the field or its
		// continuation.
		if c := contTextRe.FindStringSubmatch(l.comment); c != nil && last != nil {
			if textFields[last.Name] {
				last.Value += " " + c[1]
				cont[l.n] = true
				continue
			}
			m.Problems = append(m.Problems, problem(m, l.n, "error", "field-format",
				"The field @"+last.Name+" has no free text. Put the text in a \"Note:\" line."))
		}
		last = nil
	}
	for _, fl := range fieldAt {
		checkFormat(m, fl)
	}

	// The operator definitions and the fields directly above them.
	used := map[int]bool{}
	for i, l := range lines {
		if l.raw == "" || l.raw[0] == ' ' || l.raw[0] == '\t' {
			continue
		}
		d := defRe.FindStringSubmatch(l.code)
		if d == nil {
			continue
		}
		op := &Op{Name: d[1], Line: l.n}
		body := []string{l.code[strings.Index(l.code, "==")+2:]}
		for j := i + 1; j < len(lines); j++ {
			r := lines[j].raw
			if r != "" && r[0] != ' ' && r[0] != '\t' {
				break
			}
			body = append(body, lines[j].code)
		}
		op.Body = strings.Join(body, "\n")
		for j := i - 1; j >= 0 && lines[j].full; j-- {
			if fl := fieldAt[lines[j].n]; fl != nil {
				op.Fields = append([]*Field{fl}, op.Fields...)
				used[fl.Line] = true
			}
		}
		if _, dup := m.Ops[op.Name]; !dup {
			m.Ops[op.Name] = op
			m.Order = append(m.Order, op)
		}
	}

	// The VARIABLES block. A comment line at the indentation of the
	// variables starts a new group. A deeper comment line continues the
	// comment of a variable.
	for i, l := range lines {
		if strings.TrimSpace(l.code) != "VARIABLES" || l.raw[0] == ' ' {
			continue
		}
		indent := -1
		var group []*Field
		prevWrites := false
		for j := i + 1; j < len(lines); j++ {
			v := lines[j]
			if strings.TrimSpace(v.raw) == "" || (v.raw[0] != ' ' && v.raw[0] != '\t') {
				break
			}
			if v.full {
				if fl := fieldAt[v.n]; fl != nil && fl.Name == fWrites {
					if !prevWrites {
						group = nil
					}
					group = append(group, fl)
					used[fl.Line] = true
					prevWrites = true
					continue
				}
				if cont[v.n] {
					continue
				}
				prevWrites = false
				if indent < 0 || v.col <= indent {
					group = nil // a comment that starts a new group
				}
				continue
			}
			prevWrites = false
			if indent < 0 {
				indent = len(v.raw) - len(strings.TrimLeft(v.raw, " \t"))
			}
			for _, id := range identRe.FindAllString(v.code, -1) {
				m.Vars = append(m.Vars, &Var{Name: id, Line: v.n, Writes: group})
			}
		}
	}

	for _, fl := range fieldAt {
		switch {
		case used[fl.Line]:
		case fl.Name == fNotModeled:
			m.NotModeled = append(m.NotModeled, fl)
		case fl.Name == fWrites:
			m.Problems = append(m.Problems, problem(m, fl.Line, "error", "field-place",
				"Put @writes in the VARIABLES block, before the variables of its group."))
		default:
			m.Problems = append(m.Problems, problem(m, fl.Line, "error", "field-place",
				"Put @"+fl.Name+" in the comment lines directly above an operator definition."))
		}
	}
	return m, nil
}

func checkFormat(m *Module, f *Field) {
	bad := func(msg string) {
		f.Bad = msg
		m.Problems = append(m.Problems, problem(m, f.Line, "error", "field-format", msg))
	}
	switch f.Name {
	case fCode:
		c := codeValRe.FindStringSubmatch(f.Value)
		if c == nil {
			bad("Write @code: <package path>.<Func> or <package path>.<Type>.<Method>, for example @code: pkg/scheduler.Scheduler.admit.")
			return
		}
		f.Ref = Ref{Pkg: c[1], Name: c[2]}
	case fEnv:
		c := envValRe.FindStringSubmatch(f.Value)
		if c == nil {
			bad("Write @env: <actor>: <text>. The actor is user, kubernetes, api-server or model.")
			return
		}
		f.Actor, f.Text = c[1], c[2]
	case fWrites:
		if c := apiValRe.FindStringSubmatch(f.Value); c != nil {
			f.Kind, f.Group, f.APIKnd = "api", c[1], c[2]
		} else if c := callValRe.FindStringSubmatch(f.Value); c != nil && strings.Contains(c[2], ".") {
			f.Kind, f.Ref = "call", Ref{Pkg: c[1], Name: c[2]}
		} else if c := noneValRe.FindStringSubmatch(f.Value); c != nil {
			f.Kind, f.Text = "none", c[1]
		} else {
			bad("Write @writes: api <group>/<Kind>, @writes: call <package path>.<Type>.<Method>, or @writes: none: <reason>.")
		}
	case fNotModeled:
		if c := notModRe.FindStringSubmatch(f.Value); c != nil {
			f.Ref, f.Text = Ref{Pkg: c[1], Name: c[2]}, c[3]
		} else if c := notModPkgRe.FindStringSubmatch(f.Value); c != nil {
			f.Ref, f.Text = Ref{Pkg: c[1]}, c[2]
		} else {
			bad("Write @not-modeled: <package path>.<Func or Type.Method>: <reason>, or @not-modeled: <package path>: <reason>.")
		}
	default:
		bad("Unknown field @" + f.Name + ". The fields are @code, @env, @writes and @not-modeled.")
	}
}

// Actions returns the actions of a module: on each path of operator
// references from a next-state operator (Next, or a name that ends in
// Next, as ElasticNext), the first operator that has a primed variable or
// UNCHANGED.
func (m *Module) Actions() []*Op {
	seen := map[string]bool{}
	var queue []*Op
	for _, op := range m.Order {
		if strings.HasSuffix(op.Name, "Next") {
			seen[op.Name] = true
			queue = append(queue, op)
		}
	}
	var out []*Op
	for len(queue) > 0 {
		op := queue[0]
		queue = queue[1:]
		for _, id := range identRe.FindAllString(op.Body, -1) {
			callee := m.Ops[id]
			if callee == nil || seen[id] {
				continue
			}
			seen[id] = true
			if primeRe.MatchString(callee.Body) {
				out = append(out, callee)
			} else {
				queue = append(queue, callee)
			}
		}
	}
	return out
}

func problem(m *Module, line int, level, rule, msg string) Problem {
	return Problem{Pos: m.Path + ":" + strconv.Itoa(line), Level: level, Rule: rule, Msg: msg}
}
