package main

import (
	"go/ast"
	"go/parser"
	"go/token"
	"strings"
	"testing"

	"github.com/google/go-cmp/cmp"
)

func TestHashIgnoresComments(t *testing.T) {
	hash := func(src string) string {
		fset := token.NewFileSet()
		f, err := parser.ParseFile(fset, "x.go", src, parser.SkipObjectResolution)
		if err != nil {
			t.Fatal(err)
		}
		return hashFunc(fset, f.Decls[0].(*ast.FuncDecl), importNames(f))
	}
	a := hash("package p\n\n// Doc.\nfunc F() int {\n\treturn 1 // one\n}\n")
	b := hash("package p\n\n\n\n// Other doc.\nfunc F() int {\n\t// A new comment.\n\treturn 1\n}\n")
	c := hash("package p\n\nfunc F() int {\n\treturn 2\n}\n")
	if a != b {
		t.Errorf("a change of comments changed the hash: %s != %s", a, b)
	}
	if a == c {
		t.Errorf("a change of the code did not change the hash")
	}
}

func TestHashIgnoresLogsMetricsEvents(t *testing.T) {
	hash := func(body string) string {
		src := "package p\n\nfunc F(ctx context.Context) error {\n" + body + "\n}\n"
		fset := token.NewFileSet()
		f, err := parser.ParseFile(fset, "x.go", src, parser.SkipObjectResolution)
		if err != nil {
			t.Fatal(err)
		}
		return hashFunc(fset, f.Decls[0].(*ast.FuncDecl), importNames(f))
	}
	base := hash(`if err := r.client.Status().Update(ctx, wl); err != nil {
	return err
}
return nil`)
	for name, body := range map[string]string{
		"log": `log := ctrl.LoggerFrom(ctx).WithValues("workload", wl.Name)
ctx = ctrl.LoggerInto(ctx, log)
if err := r.client.Status().Update(ctx, wl); err != nil {
	log.Error(err, "Failed")
	s.log.V(3).Info("failed", "err", err)
	return err
}
log.V(2).Info("Updated")
return nil`,
		"metrics": `if err := r.client.Status().Update(ctx, wl); err != nil {
	metrics.ReportEvictedWorkloads(cq, reason)
	return err
}
metrics.AdmittedWorkloadsTotal.WithLabelValues(cq).Inc()
return nil`,
		"event": `if err := r.client.Status().Update(ctx, wl); err != nil {
	r.recorder.Eventf(wl, corev1.EventTypeWarning, "Failed", "%v", err)
	return err
}
return nil`,
	} {
		if got := hash(body); got != base {
			t.Errorf("%s: a change of %s statements changed the hash", name, name)
		}
	}
	for name, body := range map[string]string{
		"write":     "if err := r.client.Status().Patch(ctx, wl); err != nil {\n\treturn err\n}\nreturn nil",
		"condition": "if err := r.client.Status().Update(ctx, wl); err == nil {\n\treturn err\n}\nreturn nil",
		"argument":  "if err := r.client.Status().Update(ctx, wl, log); err != nil {\n\treturn err\n}\nreturn nil",
	} {
		if got := hash(body); got == base {
			t.Errorf("%s: a change of the code did not change the hash", name)
		}
	}
}

func TestResolve(t *testing.T) {
	funcs := map[string]*Func{
		"(*k/pkg/scheduler.Scheduler).admit": {File: "pkg/scheduler/scheduler.go", Line: 1290, End: 1350, pkg: "scheduler", recv: "Scheduler", name: "admit"},
		"k/pkg/workload.Evict":               {File: "pkg/workload/evict.go", Line: 150, End: 170, pkg: "workload", name: "Evict"},
	}
	actions := []Action{
		{ID: "C!Assume", Refs: []Ref{{Pkg: "pkg/scheduler", Name: "Scheduler.admit"}, {Pkg: "pkg/scheduler", Name: "Scheduler.nope"}}},
		{ID: "C!Evict", Refs: []Ref{{Pkg: "pkg/workload", Name: "Evict"}}},
		{ID: "C!Pod", None: true},
	}
	var got []string
	for _, e := range Resolve(actions, funcs) {
		got = append(got, e.Action+" "+e.Key+" "+e.Status)
	}
	want := []string{
		"C!Assume (*k/pkg/scheduler.Scheduler).admit ok",
		"C!Assume  not-found",
		"C!Evict k/pkg/workload.Evict ok",
	}
	if diff := cmp.Diff(want, got); diff != "" {
		t.Errorf("Resolve (-want +got):\n%s", diff)
	}
}

func TestSymbolOf(t *testing.T) {
	for key, want := range map[string]string{
		"(*sigs.k8s.io/kueue/pkg/scheduler.Scheduler).admit":               "pkg/scheduler.Scheduler.admit",
		"(sigs.k8s.io/kueue/pkg/controller/jobs/job.Job).IsActive":         "pkg/controller/jobs/job.Job.IsActive",
		"sigs.k8s.io/kueue/pkg/controller/jobframework.evictPodForReclaim": "pkg/controller/jobframework.evictPodForReclaim",
	} {
		if got := symbolOf(key); got != want {
			t.Errorf("symbolOf(%q) = %q, want %q", key, got, want)
		}
	}
}

func TestOutside(t *testing.T) {
	c := &Config{
		Outside: []string{"k/pkg/controller/jobs", "k/pkg/controller/core/dqo"},
		Inside:  []string{"k/pkg/controller/jobs/job", "k/pkg/controller/core"},
	}
	for key, want := range map[string]bool{
		"(*k/pkg/controller/jobs/jobset.JobSet).Stop":     true,
		"(*k/pkg/controller/jobs/job.Job).Stop":           false,
		"k/pkg/controller/core/dqo.F":                     true, // an inside package does not cover its subpackages
		"(*k/pkg/controller/core.WorkloadReconciler).Rec": false,
		"k/pkg/controller/jobsextra.F":                    false,
	} {
		if got := c.outside(key); got != want {
			t.Errorf("outside(%q) = %v, want %v", key, got, want)
		}
	}
}

func TestDisplay(t *testing.T) {
	for key, want := range map[string]string{
		"(*sigs.k8s.io/kueue/pkg/scheduler.Scheduler).admit": "Scheduler.admit",
		"sigs.k8s.io/kueue/pkg/workload.Evict":               "workload.Evict",
	} {
		if got := display(key); got != want {
			t.Errorf("display(%q) = %q, want %q", key, got, want)
		}
	}
}

func TestReachesSink(t *testing.T) {
	g := &Graph{
		Writers: map[string][]string{"k.Finish": {"[api] kueue.x-k8s.io/Workload"}},
		Entries: map[string]*Watched{
			"k.FinishSlices": {Found: true, Path: map[string]string{"k.FinishSlices": "", "k.Finish": "k.FinishSlices"}},
			"k.List":         {Found: true, Path: map[string]string{"k.List": ""}},
		},
	}
	for key, want := range map[string]bool{
		"k.Finish":       true,  // a writer
		"k.FinishSlices": true,  // writes through k.Finish
		"k.List":         false, // reaches no sink
		"k.Gone":         false, // not in the graph
	} {
		if got := reachesSink(g, key); got != want {
			t.Errorf("reachesSink(%q) = %v, want %v", key, got, want)
		}
	}
}

func TestReportEntryAtNeitherRef(t *testing.T) {
	ents := &Entries{
		Actions: []Action{{ID: "C!A"}},
		Entries: []Entry{
			{Action: "C!A", Key: "k.Moved", Status: statusOK}, // at neither ref
			{Action: "C!A", Key: "k.Gone", Status: statusOK},  // at base only
			{Action: "C!A", Key: "k.Same", Status: statusOK},  // unchanged
		},
		Scope: &Scope{},
	}
	base := &Index{Funcs: map[string]*Func{"k.Gone": {Hash: "1"}, "k.Same": {Hash: "2"}}}
	head := &Index{Funcs: map[string]*Func{"k.Same": {Hash: "2"}}}
	var out strings.Builder
	if got := Report(&out, ents, base, head, ""); got != 1 {
		t.Errorf("Report found %d HIGH items, want 1 (k.Gone)\n%s", got, out.String())
	}
	if !strings.Contains(out.String(), "at neither ref (not compared): 1") {
		t.Errorf("the report does not count k.Moved:\n%s", out.String())
	}
}

func TestSplitKey(t *testing.T) {
	for key, want := range map[string][2]string{
		"(*sigs.k8s.io/kueue/pkg/scheduler.Scheduler).admit":       {"Scheduler", "admit"},
		"(sigs.k8s.io/kueue/pkg/controller/jobs/job.Job).IsActive": {"Job", "IsActive"},
		"sigs.k8s.io/kueue/pkg/workload.Evict":                     {"", "Evict"},
	} {
		if r, n := splitKey(key); r != want[0] || n != want[1] {
			t.Errorf("splitKey(%q) = %q, %q, want %q, %q", key, r, n, want[0], want[1])
		}
	}
}

func TestFuncHash(t *testing.T) {
	src := func(body string) []byte {
		return []byte("package p\n\ntype S struct{}\n\nfunc (s *S) F() int {\n" + body + "\n}\n\nfunc F() int { return 0 }\n")
	}
	a := funcHash(src("\tlog.V(3).Info(\"a\")\n\treturn 1"), "S", "F")
	b := funcHash(src("\tlog.V(3).Info(\"b\")\n\treturn 1"), "S", "F")
	c := funcHash(src("\treturn 2"), "S", "F")
	if a == "" || a != b {
		t.Errorf("a change of a log line changed the hash of S.F: %q, %q", a, b)
	}
	if a == c {
		t.Errorf("a change of the code did not change the hash of S.F")
	}
	if funcHash(src("\treturn 1"), "", "F") == a {
		t.Errorf("the function F has the hash of the method S.F")
	}
	if funcHash(src("\treturn 1"), "S", "G") != "" {
		t.Errorf("a missing function has a hash")
	}
}

func TestHashIgnoresImportAliases(t *testing.T) {
	hash := func(imports, fn string) string {
		src := "package p\n\nimport (\n" + imports + "\n)\n\n" + fn
		fset := token.NewFileSet()
		f, err := parser.ParseFile(fset, "x.go", src, parser.SkipObjectResolution)
		if err != nil {
			t.Fatal(err)
		}
		for _, d := range f.Decls {
			if fd, ok := d.(*ast.FuncDecl); ok {
				return hashFunc(fset, fd, importNames(f))
			}
		}
		t.Fatal("no function")
		return ""
	}
	// The rename of kubernetes-sigs/kueue#20590: "meta" to "apimeta", and
	// one alias to another.
	base := hash(`"k8s.io/apimachinery/pkg/api/meta"
	kueue "sigs.k8s.io/kueue/apis/kueue/v1beta2"`, `func F(wl *kueue.Workload) bool {
	return meta.IsStatusConditionTrue(wl.Status.Conditions, kueue.WorkloadAdmitted)
}`)
	for name, tc := range map[string]struct{ imports, fn string }{
		"new alias": {`apimeta "k8s.io/apimachinery/pkg/api/meta"
	kueue "sigs.k8s.io/kueue/apis/kueue/v1beta2"`, `func F(wl *kueue.Workload) bool {
	return apimeta.IsStatusConditionTrue(wl.Status.Conditions, kueue.WorkloadAdmitted)
}`},
		"other alias": {`"k8s.io/apimachinery/pkg/api/meta"
	kueuev1beta2 "sigs.k8s.io/kueue/apis/kueue/v1beta2"`, `func F(wl *kueuev1beta2.Workload) bool {
	return meta.IsStatusConditionTrue(wl.Status.Conditions, kueuev1beta2.WorkloadAdmitted)
}`},
	} {
		if got := hash(tc.imports, tc.fn); got != base {
			t.Errorf("%s: a rename of an import alias changed the hash", name)
		}
	}
	for name, tc := range map[string]struct{ imports, fn string }{
		"other package, same name": {`"k8s.io/apimachinery/pkg/api/meta"
	kueue "sigs.k8s.io/kueue/apis/kueue/v1beta1"`, `func F(wl *kueue.Workload) bool {
	return meta.IsStatusConditionTrue(wl.Status.Conditions, kueue.WorkloadAdmitted)
}`},
		"other function": {`"k8s.io/apimachinery/pkg/api/meta"
	kueue "sigs.k8s.io/kueue/apis/kueue/v1beta2"`, `func F(wl *kueue.Workload) bool {
	return meta.IsStatusConditionFalse(wl.Status.Conditions, kueue.WorkloadAdmitted)
}`},
	} {
		if got := hash(tc.imports, tc.fn); got == base {
			t.Errorf("%s: a change of the code did not change the hash", name)
		}
	}
}

func TestImportNames(t *testing.T) {
	src := `package p

import (
	"fmt"
	. "github.com/onsi/gomega"
	_ "embed"
	"gopkg.in/yaml.v3"
	"sigs.k8s.io/controller-runtime"
	corev1 "k8s.io/api/core/v1"
)
`
	f, err := parser.ParseFile(token.NewFileSet(), "x.go", src, parser.SkipObjectResolution)
	if err != nil {
		t.Fatal(err)
	}
	want := map[string]string{
		"fmt":               "fmt",
		"yaml":              "gopkg.in/yaml.v3",
		"controllerruntime": "sigs.k8s.io/controller-runtime",
		"corev1":            "k8s.io/api/core/v1",
	}
	if diff := cmp.Diff(want, importNames(f)); diff != "" {
		t.Errorf("importNames (-want +got):\n%s", diff)
	}
}
