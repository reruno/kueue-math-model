package main

import (
	"encoding/json"
	"fmt"
	"math"
	"slices"
	"sort"
	"strconv"
	"strings"
)

// The annotations of the elastic Job (KEP-77). The Lifecycle trace check
// does not cover the elastic Job yet.
const (
	elasticJobAnnotation  = "kueue.x-k8s.io/elastic-job"
	replacementAnnotation = "kueue.x-k8s.io/workload-slice-replacement-for"
	stoppingAnnotation    = "kueue.x-k8s.io/stopping"
)

// wlState is the projection of one Workload and its Job on the variables of
// Lifecycle. The JSON names are the names of the variables.
type wlState struct {
	Count       int    `json:"count"`
	Active      bool   `json:"active"`
	Reserved    bool   `json:"reserved"`
	Admission   int    `json:"admission"`
	Admitted    bool   `json:"admitted"`
	Evicted     bool   `json:"evicted"`
	Finished    bool   `json:"finished"`
	Deleting    bool   `json:"deleting"`
	Suspended   bool   `json:"suspended"`
	Running     int    `json:"running"`
	JobDone     bool   `json:"jobDone"`
	Parallelism int    `json:"parallelism"`
	Object      string `json:"object"`
}

// initState is the state of a Workload in Lifecycle!Init. The converter
// gives it to a Workload before Kueue creates the object: in the model,
// a Workload that waits without a reservation and a Workload that does
// not exist yet have the same next steps.
func initState(count int, object string) wlState {
	return wlState{Count: count, Active: true, Suspended: true, Parallelism: count, Object: object}
}

// Line is one line of a trace file: the state of all Workloads of the
// trace after one committed write.
type Line struct {
	// RV is the resourceVersion of the write; 0 for the start state.
	RV uint64 `json:"rv"`
	// Write tells the write: "<verb> <Kind>[/<subresource>] <namespace>/<name>".
	Write string `json:"write"`
	// State maps the model name of each Workload (w1, w2, ...) to its state.
	State       map[string]wlState `json:"state"`
	Pods        map[string]int     `json:"pods,omitempty"`
	Exists      bool               `json:"exists,omitempty"`
	Site        string             `json:"site,omitempty"`
	Dispatch    *dispatchState     `json:"dispatch,omitempty"`
	ReceivedAt  string             `json:"receivedAt,omitempty"`
	CompletedAt string             `json:"completedAt,omitempty"`
}

// Header is the first line of a trace file: the constants of Lifecycle.
type Header struct {
	Trace           string   `json:"trace"`
	Spec            string   `json:"spec,omitempty"`
	PodBudget       int      `json:"podBudget,omitempty"`
	FastGroup       bool     `json:"fastGroup,omitempty"`
	Workers         []string `json:"workers,omitempty"`
	Workloads       []string `json:"workloads"`
	Quota           int      `json:"quota"`
	MaxCount        int      `json:"maxCount"`
	AdmissionChecks bool     `json:"admissionChecks"`
	Deletion        bool     `json:"workloadDeletion"`
	// Scope is "full" if the trace checks the quota, else "no-quota": the
	// quota is the sum of the counts, so that Fits is always true.
	Scope string `json:"scope"`
	// Notes tell why the scope is "no-quota" and where the trace ends.
	Notes []string `json:"notes,omitempty"`
}

// Trace is the writes of one ClusterQueue: the Workloads that go to it,
// and their Jobs.
type Trace struct {
	Header Header
	Lines  []Line
	// Skip is the reason why the trace is out of the scope of Lifecycle.
	Skip string
}

// wlRef is one Workload of a trace.
type wlRef struct {
	model   string // w1, w2, ...
	uid     string
	key     string // namespace/name
	job     string // namespace/name of its Job
	request float64
	created int // the index of the line that created it
	gone    bool
	// stopping is the value of status.active of the Job when Job.Stop
	// started (write 1). See project.
	stopping *int
}

type builder struct {
	name       string
	cq         *clusterQueueObj
	wls        []*wlRef
	byUID      map[string]*wlRef
	byJob      map[string]*wlRef
	namespaces map[string]bool
	lines      []Line
	cut        string
	skip       string
	deletion   bool
	notes      []string
	others     bool // a Workload of the ClusterQueue has no batch/v1 Job
}

type converter struct {
	prefix   string
	wls      map[string]*workloadObj // by namespace/name
	jobs     map[string]*jobObj
	lqs      map[string]string // namespace/name -> ClusterQueue name
	cqs      map[string]*clusterQueueObj
	builders map[string]*builder // by ClusterQueue UID
	order    []*builder
}

// Convert turns the committed writes of one API server into traces, one
// for each ClusterQueue object. prefix names the API server.
func Convert(prefix string, events []event) []Trace {
	c := &converter{
		prefix:   prefix,
		wls:      map[string]*workloadObj{},
		jobs:     map[string]*jobObj{},
		lqs:      map[string]string{},
		cqs:      map[string]*clusterQueueObj{},
		builders: map[string]*builder{},
	}
	for i := range events {
		c.apply(&events[i])
	}
	var out []Trace
	for _, b := range c.order {
		if len(b.wls) == 0 {
			continue
		}
		out = append(out, b.finish())
	}
	return out
}

func key(ns, name string) string { return ns + "/" + name }

func deleted(e *event, m objectMeta) bool {
	return e.Verb == "delete" || m.DeletionTimestamp != nil
}

func (c *converter) apply(e *event) {
	ref := e.ObjectRef
	switch {
	case ref.APIGroup == "" && ref.Resource == "namespaces":
		var o struct {
			Metadata objectMeta `json:"metadata"`
		}
		if json.Unmarshal(e.ResponseObject, &o) != nil || !deleted(e, o.Metadata) {
			return
		}
		for _, b := range c.order {
			if b.namespaces[o.Metadata.Name] {
				b.stop("the test deletes the namespace " + o.Metadata.Name)
			}
		}
	case ref.APIGroup == "kueue.x-k8s.io" && ref.Resource == "clusterqueues":
		o := &clusterQueueObj{}
		if json.Unmarshal(e.ResponseObject, o) != nil {
			return
		}
		if b := c.builders[o.Metadata.UID]; b != nil {
			b.cq = o
			if deleted(e, o.Metadata) {
				b.stop("the test deletes the ClusterQueue")
			}
		}
		c.cqs[o.Metadata.Name] = o
	case ref.APIGroup == "kueue.x-k8s.io" && ref.Resource == "localqueues":
		o := &localQueueObj{}
		if json.Unmarshal(e.ResponseObject, o) != nil {
			return
		}
		c.lqs[key(o.Metadata.Namespace, o.Metadata.Name)] = o.Spec.ClusterQueue
	case ref.APIGroup == "batch" && ref.Resource == "jobs":
		o := &jobObj{}
		if json.Unmarshal(e.ResponseObject, o) != nil {
			return
		}
		k := key(o.Metadata.Namespace, o.Metadata.Name)
		c.jobs[k] = o
		for _, b := range c.order {
			w := b.byJob[k]
			if w == nil || b.cut != "" {
				continue
			}
			switch {
			case deleted(e, o.Metadata):
				b.stop("the test deletes the Job " + k + " (Job deletion is out of scope)")
			case parallelism(o) != c.wls[w.key].podSetCount():
				b.stop("spec.parallelism of the Job " + k + " changes (a Job resize is out of scope)")
			default:
				b.record(c, e)
			}
		}
	case ref.APIGroup == "kueue.x-k8s.io" && ref.Resource == "workloads":
		o := &workloadObj{}
		if json.Unmarshal(e.ResponseObject, o) != nil {
			return
		}
		k := key(o.Metadata.Namespace, o.Metadata.Name)
		c.wls[k] = o
		c.applyWorkload(e, o, k)
	}
}

func parallelism(j *jobObj) int {
	if j.Spec.Parallelism == nil {
		return 1
	}
	return *j.Spec.Parallelism
}

func (w *workloadObj) podSetCount() int {
	if len(w.Spec.PodSets) == 0 {
		return 0
	}
	return w.Spec.PodSets[0].Count
}

// jobOwner gives the namespace/name of the batch/v1 Job that controls w, or "".
func (w *workloadObj) jobOwner() string {
	for _, r := range w.Metadata.OwnerReferences {
		if r.Kind == "Job" && r.APIVersion == "batch/v1" && r.Controller != nil && *r.Controller {
			return key(w.Metadata.Namespace, r.Name)
		}
	}
	return ""
}

// clusterQueueOf gives the ClusterQueue of w: from the admission, else from
// its LocalQueue.
func (c *converter) clusterQueueOf(w *workloadObj) string {
	if w.Status.Admission != nil {
		return w.Status.Admission.ClusterQueue
	}
	return c.lqs[key(w.Metadata.Namespace, w.Spec.QueueName)]
}

func (c *converter) builderFor(cqName string) *builder {
	id := "missing:" + cqName
	cq := c.cqs[cqName]
	if cq != nil {
		id = cq.Metadata.UID
	}
	b := c.builders[id]
	if b == nil {
		b = &builder{
			name:       fmt.Sprintf("%s-%s-%d", c.prefix, cqName, len(c.order)+1),
			cq:         cq,
			byUID:      map[string]*wlRef{},
			byJob:      map[string]*wlRef{},
			namespaces: map[string]bool{},
		}
		c.builders[id] = b
		c.order = append(c.order, b)
	}
	return b
}

func (c *converter) applyWorkload(e *event, o *workloadObj, k string) {
	// A Workload that is already in a trace stays in it.
	for _, b := range c.order {
		if w := b.byUID[o.Metadata.UID]; w != nil {
			if b.cut != "" {
				return
			}
			if cq := c.clusterQueueOf(o); cq != "" && b.cq != nil && cq != b.cq.Metadata.Name {
				b.stop("the Workload " + k + " moves to another ClusterQueue")
				return
			}
			b.check(o, k)
			if b.cut != "" {
				return
			}
			if o.Metadata.DeletionTimestamp != nil {
				b.deletion = true
				w.gone = len(o.Metadata.Finalizers) == 0
			}
			if e.Verb == "delete" && o.Metadata.DeletionTimestamp == nil {
				w.gone = true
			}
			b.record(c, e)
			return
		}
	}
	cqName := c.clusterQueueOf(o)
	if cqName == "" {
		return
	}
	b := c.builderFor(cqName)
	if b.cut != "" || b.skip != "" {
		return
	}
	job := o.jobOwner()
	if job == "" {
		// The model has no such Workload. It can still use the quota.
		b.others = true
		return
	}
	if prev := b.byJob[job]; prev != nil {
		b.stop("the job reconciler creates a second Workload for the Job " + job + " (out of scope)")
		return
	}
	w := &wlRef{
		model:   fmt.Sprintf("w%d", len(b.wls)+1),
		uid:     o.Metadata.UID,
		key:     k,
		job:     job,
		created: len(b.lines),
	}
	b.wls = append(b.wls, w)
	b.byUID[w.uid] = w
	b.byJob[job] = w
	b.namespaces[o.Metadata.Namespace] = true
	if b.cq != nil && len(b.cq.Spec.ResourceGroups) == 1 && len(b.cq.Spec.ResourceGroups[0].CoveredResources) == 1 {
		w.request = podRequest(o, b.cq.Spec.ResourceGroups[0].CoveredResources[0])
	}
	b.check(o, k)
	if b.cut != "" || b.skip != "" {
		return
	}
	b.record(c, e)
}

// check stops or skips the trace if w leaves the scope of Lifecycle.
func (b *builder) check(o *workloadObj, k string) {
	switch {
	case o.Metadata.Annotations[elasticJobAnnotation] != "" || o.Metadata.Annotations[replacementAnnotation] != "":
		b.skip = "the Workload " + k + " is a slice of an elastic Job (not covered yet)"
	case len(o.Spec.PodSets) != 1:
		b.skip = fmt.Sprintf("the Workload %s has %d PodSets (Lifecycle has one)", k, len(o.Spec.PodSets))
	case o.Status.Admission != nil && admissionCount(o) != o.podSetCount():
		b.stop(fmt.Sprintf("the Workload %s gets a partial admission (%d of %d Pods; out of scope)", k, admissionCount(o), o.podSetCount()))
	}
}

func admissionCount(o *workloadObj) int {
	a := o.Status.Admission
	if a == nil {
		return 0
	}
	if len(a.PodSetAssignments) > 0 && a.PodSetAssignments[0].Count != nil {
		return *a.PodSetAssignments[0].Count
	}
	return o.podSetCount()
}

func (b *builder) stop(reason string) {
	if b.cut == "" && b.skip == "" {
		b.cut = reason
	}
}

// record adds a line with the state of all Workloads of b after the write e.
func (b *builder) record(c *converter, e *event) {
	ref := e.ObjectRef
	kind := map[string]string{"workloads": "Workload", "jobs": "Job"}[ref.Resource]
	if ref.Subresource != "" {
		kind += "/" + ref.Subresource
	}
	line := Line{
		RV:    e.rv,
		Write: fmt.Sprintf("%s %s %s/%s", e.Verb, kind, ref.Namespace, ref.Name),
		State: map[string]wlState{},
	}
	split := false
	for _, w := range b.wls {
		s := c.project(w)
		line.State[w.model] = s
		if n := len(b.lines); n > 0 {
			p := b.lines[n-1].State[w.model]
			split = split || !p.Suspended && s.Suspended && s.Running < p.Running
		}
	}
	if split {
		// Write 3 of Job.Stop: show the merged StopJob first, and then the
		// Pod stops from the window of Job.Stop.
		first := Line{RV: e.rv, Write: line.Write + " (stop)", State: map[string]wlState{}}
		prev := b.lines[len(b.lines)-1].State
		for m, s := range line.State {
			if p := prev[m]; !p.Suspended && s.Suspended && s.Running < p.Running {
				s.Running = p.Running
			}
			first.State[m] = s
		}
		b.lines = append(b.lines, first)
		line.Write += " (Pods stopped during the stop)"
	}
	b.lines = append(b.lines, line)
}

// project maps the current objects of w and its Job to the Lifecycle
// variables. See the VARIABLES of Lifecycle.
func (c *converter) project(w *wlRef) wlState {
	o := c.wls[w.key]
	s := wlState{
		Count:     o.podSetCount(),
		Active:    o.Spec.Active == nil || *o.Spec.Active,
		Reserved:  condTrue(o.Status.Conditions, "QuotaReserved"),
		Admission: admissionCount(o),
		Admitted:  condTrue(o.Status.Conditions, "Admitted"),
		Evicted:   condTrue(o.Status.Conditions, "Evicted"),
		Finished:  condTrue(o.Status.Conditions, "Finished"),
		Deleting:  o.Metadata.DeletionTimestamp != nil,
		Object:    w.key,
	}
	if w.gone {
		// The API server removed the object after the job reconciler removed
		// the finalizer. Lifecycle!ReleaseDeleted keeps the object without a
		// reservation.
		s.Deleting, s.Reserved, s.Admission, s.Admitted = true, false, 0, false
	}
	j := c.jobs[w.job]
	if j == nil {
		s.Suspended, s.Parallelism = true, s.Count
		return s
	}
	suspend := j.Spec.Suspend != nil && *j.Spec.Suspend
	s.Suspended = suspend && j.Metadata.Annotations[stoppingAnnotation] != "true"
	s.Running = j.Status.Active
	// Lifecycle!StopJob merges the three writes of Job.Stop, and its
	// comment tells why no Kueue step depends on Pods that stop between
	// them. So the trace shows these Pod stops after the merged step: it
	// keeps status.active as it was at write 1 until write 3.
	if suspend && !s.Suspended {
		if w.stopping == nil {
			w.stopping = &s.Running
		}
		s.Running = *w.stopping
	} else {
		w.stopping = nil
	}
	s.JobDone = condTrue(j.Status.Conditions, "Complete") || condTrue(j.Status.Conditions, "Failed")
	s.Parallelism = parallelism(j)
	return s
}

// finish makes the trace: it fills the start state of each Workload
// before its creation, and computes the constants.
func (b *builder) finish() Trace {
	t := Trace{Skip: b.skip}
	h := Header{Trace: b.name, Deletion: b.deletion}
	if b.cut != "" {
		h.Notes = append(h.Notes, "the trace ends where "+b.cut)
	}
	first := map[string]wlState{}
	for _, w := range b.wls {
		h.Workloads = append(h.Workloads, w.model)
		first[w.model] = b.lines[w.created].State[w.model]
	}
	start := Line{Write: "start", State: map[string]wlState{}}
	lines := append([]Line{start}, b.lines...)
	for i := range lines {
		for _, w := range b.wls {
			if i <= w.created {
				f := first[w.model]
				lines[i].State[w.model] = initState(f.Count, w.key)
			}
		}
	}
	sum := 0
	for _, w := range b.wls {
		for _, l := range lines {
			h.MaxCount = max(h.MaxCount, l.State[w.model].Count)
		}
		sum += first[w.model].Count
	}
	h.MaxCount = max(h.MaxCount, 1)
	h.Quota, h.Scope = b.quota(sum, h.MaxCount, &h.Notes)
	if b.cq != nil {
		var ok bool
		h.AdmissionChecks, ok = admissionChecks(b.cq)
		if !ok && t.Skip == "" {
			t.Skip = "an AdmissionCheck applies only to some of the ResourceFlavors"
		}
	}
	t.Header = h
	t.Lines = lines
	return t
}

// admissionChecks tells if the Workloads of cq need AdmissionChecks. With
// onFlavors, the answer depends on the assigned ResourceFlavor. It is
// known only if cq has one ResourceFlavor (ok is false otherwise).
func admissionChecks(cq *clusterQueueObj) (checks, ok bool) {
	if len(cq.Spec.AdmissionChecks) > 0 {
		return true, true
	}
	if cq.Spec.AdmissionChecksStrategy == nil {
		return false, true
	}
	var flavors []string
	for _, rg := range cq.Spec.ResourceGroups {
		for _, f := range rg.Flavors {
			flavors = append(flavors, f.Name)
		}
	}
	for _, ac := range cq.Spec.AdmissionChecksStrategy.AdmissionChecks {
		if len(ac.OnFlavors) == 0 || len(flavors) == 1 && slices.Contains(ac.OnFlavors, flavors[0]) {
			return true, true
		}
	}
	return false, len(flavors) <= 1
}

// quota gives the nominal quota in Pods, if the ClusterQueue is in the
// scope of Lifecycle: one ResourceFlavor, one resource, no Cohort, and the
// same request for each Pod. Else it gives the sum of the counts, so that
// the trace checks all rules except the quota.
func (b *builder) quota(sum, maxCount int, notes *[]string) (int, string) {
	noQuota := func(why string) (int, string) {
		*notes = append(*notes, "no quota check: "+why)
		return max(sum, maxCount), "no-quota"
	}
	cq := b.cq
	switch {
	case cq == nil:
		return noQuota("the ClusterQueue does not exist")
	case cq.Spec.Cohort != "" || cq.Spec.CohortName != "":
		return noQuota("the ClusterQueue is in a Cohort")
	case len(cq.Spec.ResourceGroups) != 1 || len(cq.Spec.ResourceGroups[0].Flavors) != 1 ||
		len(cq.Spec.ResourceGroups[0].CoveredResources) != 1 || len(cq.Spec.ResourceGroups[0].Flavors[0].Resources) != 1:
		return noQuota("the ClusterQueue has more than one ResourceFlavor or resource")
	case b.others:
		return noQuota("a Workload of the ClusterQueue has no batch/v1 Job")
	}
	req := b.wls[0].request
	for _, w := range b.wls {
		if w.request != req || req <= 0 {
			return noQuota("the Pods of the Workloads do not have the same request")
		}
	}
	nominal, err := parseQuantity(cq.Spec.ResourceGroups[0].Flavors[0].Resources[0].NominalQuota)
	if err != nil {
		return noQuota(err.Error())
	}
	q := int(math.Floor(nominal/req + 1e-9))
	if q < maxCount {
		return noQuota(fmt.Sprintf("a Workload needs more than the quota (%d Pods)", q))
	}
	return q, "full"
}

// podRequest gives the request of one Pod of w for the resource res.
func podRequest(w *workloadObj, res string) float64 {
	if res == "pods" {
		return 1
	}
	total := 0.0
	for _, ct := range w.Spec.PodSets[0].Template.Spec.Containers {
		if v, ok := ct.Resources.Requests[res]; ok {
			q, err := parseQuantity(v)
			if err != nil {
				return 0
			}
			total += q
		}
	}
	return total
}

// parseQuantity parses the Kubernetes quantities that the tests use.
func parseQuantity(s string) (float64, error) {
	mult := map[string]float64{
		"m": 1e-3, "k": 1e3, "M": 1e6, "G": 1e9, "T": 1e12,
		"Ki": 1 << 10, "Mi": 1 << 20, "Gi": 1 << 30, "Ti": 1 << 40,
	}
	suffixes := make([]string, 0, len(mult))
	for k := range mult {
		suffixes = append(suffixes, k)
	}
	sort.Slice(suffixes, func(i, j int) bool { return len(suffixes[i]) > len(suffixes[j]) })
	for _, suf := range suffixes {
		if strings.HasSuffix(s, suf) {
			v, err := strconv.ParseFloat(strings.TrimSuffix(s, suf), 64)
			return v * mult[suf], err
		}
	}
	return strconv.ParseFloat(s, 64)
}
