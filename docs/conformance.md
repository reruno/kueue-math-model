# Conformance: keep the model in sync with Kueue

Status: layers 1 and 2 are done. Layer 3 (trace validation) is built for
`Lifecycle`, and layer 4 (test generation) is built for `Lifecycle` with
one Workload. Layer 5 is not started. The open decisions are at the end.

## The problem

A model is useful only if it describes the code that runs. Kueue changes
every day, and a large part of the new code is written with AI. A clean TLC
run says nothing about Kueue if the model describes an older or a different
behavior. So the project needs checks that tie the model to the code, and
that run without a person who remembers to do them.

## Inspiration: MongoDB

[Conformance Checking at MongoDB](https://www.mongodb.com/company/blog/engineering/conformance-checking-at-mongodb-testing-our-code-matches-our-tla-specs)
(A. Jesse Jiryu Davis, 2025, about experiments from 2020) describes two
techniques:

| Technique | Direction | MongoDB result |
|---|---|---|
| Trace checking: log the state of the running system, and check with TLC that the log is a behavior of the spec. | The code does only what the spec allows. | Failed for RaftMongo after about 10 weeks. A consistent snapshot of multithreaded internal state took about a month. The spec did one step where the code did two, and post-processing of the traces did not repair it. |
| Test generation: enumerate the behaviors of a small finite model, and generate one test for each behavior. | The code can do everything that the spec allows. | Worked for the Mobile SDK: 4,913 tests, 100% branch coverage (handwritten tests: 21%), and a real infinite-recursion bug. |

The newer work that the article lists: partial traces where TLC infers the
variables that the log does not have
([arXiv 2404.16075](http://arxiv.org/pdf/2404.16075v2), used by etcd raft
and CCF), Mocket, SandTable, and multi-grained specs.

## Why Kueue is a good case for trace checking

- The API server puts every committed write in one total order
  (`resourceVersion`). Kueue does not need a global lock or a snapshot.
- All variables of `Lifecycle` are fields of API objects (Workload, Job,
  Pod). A trace of API writes is a trace of `Lifecycle`. No change to Kueue
  is necessary.
- Rule 8 of `AGENTS.md` (one action for one API write) prevents the step
  mismatch that broke the MongoDB attempt.
- `Controllers` adds in-memory state (cache, queue). For that level, TLC can
  infer the hidden variables from a partial trace.

## The layers

Each layer costs more than the layer before it. Build them in this order.

### Layer 1: drift of the code references (daily)

Status: done (`hack/tools/drift/`). Each step has `@code` fields that name
Go functions (`docs/annotations.md`).

1. `make lint` reads all fields in `tla-plus/`. At the pinned ref, it checks
   that each function exists.
2. `make drift HEAD=<ref>` compares each function on a path from a `@code`
   entry to a `@writes` sink between the pinned ref and `<ref>`.
3. It writes a report: the model steps whose code changed, and the new
   writers that no step covers.

A ref bump follows a checklist: examine each step in the report, update
the fields, run `make check`, and change the ref in `README.md`.

The detailed design is in `docs/drift-detection.md`. It also follows the
call paths from each function to the writes that the model tracks, and it
finds new writers that no action covers.

### Layer 2: finding configurations (exists)

Each open finding has an `MC<Spec>.finding-<name>.cfg` that must fail. If
Kueue fixes the finding, the configuration passes and `make check` fails.
This is a signal to update the spec.

### Layer 3: trace validation (nightly)

The nightly job checks `Lifecycle`. See "Results of layers 3 and 4".
Use `TRACE_SPEC=PodGroup` or `TRACE_SPEC=MultiKueue` for the focused checks below.

The check has four parts:

1. `hack/conformance/kueue-audit.patch` adds an audit log to the envtest
   API server of Kueue (`test/integration/framework/framework.go`). If
   `KUEUE_AUDIT_DIR` is set, each API server writes one `audit-*.log`
   there. The policy `hack/conformance/audit-policy.yaml` logs each write
   of Workloads, Jobs, Pods, LocalQueues, ClusterQueues and Namespaces at
   the level `RequestResponse`. The Kueue code does not change.
2. `hack/tools/trace convert` reads the committed writes (stage
   `ResponseComplete`, a 2xx code) in `resourceVersion` order. A write
   that changes nothing gives back the old `resourceVersion`, so the
   converter keeps only the first event of each `resourceVersion`. It
   makes one trace for each ClusterQueue object: the Workloads that go to
   it (`w1`, `w2`, ... in creation order) and their Jobs. After each write
   of one of these objects, it writes one JSON line with the state of all
   Workloads of the trace. The first line of the file has the constants.
3. `hack/tools/trace check` writes the module `TraceData` for each trace
   and runs TLC on `tla-plus/Lifecycle/MCTraceLifecycle.tla`. The start
   state must be a state of `Init`. Each write must be one step of
   `Next`, a write that changes no variable, or a merged sequence of Job
   controller steps (see below). TLC also checks the invariants and the
   step properties of `Lifecycle` on each state, because a trace can have
   more Workloads and a larger quota than the MC configurations.
4. The check prints the result of each trace and writes `results.md`. For
   a mismatch, it prints the write and the variables that the write
   changes.

`TraceLifecycle.cfg` does not match `MC*.cfg`, so `make check` does not
run it: the module `TraceData` exists only after a test run.

#### The projection

| Variable | Field |
|---|---|
| `count[w]` | `spec.podSets[0].count` of the Workload. |
| `active[w]` | `spec.active`. Empty is `TRUE`. |
| `reserved[w]` | The condition `QuotaReserved` is `True`. |
| `admission[w]` | `status.admission.podSetAssignments[0].count`. 0 without `status.admission`. |
| `admitted[w]`, `evicted[w]`, `finished[w]` | The conditions `Admitted`, `Evicted`, `Finished` are `True`. |
| `deleting[w]` | `metadata.deletionTimestamp` is set. After the API server removes the object, `reserved`, `admission` and `admitted` are `FALSE` and 0, as in `ReleaseDeleted`. |
| `suspended[j]` | `spec.suspend` of the Job, and no annotation `kueue.x-k8s.io/stopping: "true"` (`Job.IsSuspended`). |
| `running[j]` | `status.active` of the Job. |
| `jobDone[j]` | The Job condition `Complete` or `Failed` is `True`. |
| `parallelism[j]` | `spec.parallelism` of the Job. Empty is 1. |

Before Kueue creates a Workload, the trace gives it the state of `Init`
with its count. In the model, a Workload that waits without a reservation
and a Workload that does not exist yet have the same next steps.

#### The scope of a trace

- The trace checks the quota (scope `full`) only if the ClusterQueue has
  one ResourceFlavor, one resource and no Cohort, all Pods have the same
  request, and all Workloads of the ClusterQueue belong to batch/v1 Jobs.
  The quota in Pods is the nominal quota divided by the request of one
  Pod. Else the scope is `no-quota`: the quota is the sum of the counts,
  so `Fits` is always true, and the trace checks all other rules.
- The trace ends before the first write that is out of the scope of
  `Lifecycle`: the deletion of the namespace (the cleanup of the test), of
  the ClusterQueue or of a Job, a change of `spec.parallelism` (a Job
  resize), a second Workload for one Job, a partial admission, or a move
  of a Workload to another ClusterQueue. The header of the trace tells
  where it ends.
- The converter skips a trace that has a slice of an elastic Job or a
  Workload with more than one PodSet (`skipped.txt`).

#### Merged steps of the Job controller

The Job controller writes `status.active` one time for all Pod events of
one sync. So one write can be several Pod steps, and Kueue does no step
between them, because Kueue sees only the write. `MCTraceLifecycle` allows
two such sequences: `PodSteps(j)` (two or more `PodStart(j)` or
`PodStop(j)` steps) and `PodsThenJobComplete(j)` (Pods start, and the Job
completes in the same sync). Each one is exactly a sequence of `Lifecycle`
steps, so it adds no behavior to `Lifecycle`.

`Lifecycle!StopJob` merges the three writes of `Job.Stop`. Its comment
tells why: after write 1 (`spec.suspend=true` and the stopping
annotation), the Job controller can delete Pods, but no Kueue step
depends on them until write 3. The trace shows this order: between write
1 and write 3, the converter keeps `running[j]` at its value of write 1.
At write 3, it adds two lines: first the merged `StopJob`, and then the
Pod stops of the window (`PodSteps`).

#### Run it

```sh
# A Kueue tree at the pinned ref, with the patch and the CRDs.
make trace-tree KUEUE=<kueue repo>
# Run the tests with the audit log, convert the logs, check the traces.
make trace KUEUE=<kueue repo>
# Only convert and check the audit logs in states/trace/audit.
make trace-check
# The unit tests of the converter and of the generator.
make trace-test
```

`make trace-tree` copies Kueue at `TRACE_REF` (default: the pinned ref)
from the repository `KUEUE` with `git archive`, applies the patch, and
compiles the CRDs. The default tree is
`$(DRIFT_DIR)/trace-trees/<sha>` (`~/.cache/kueue-drift/trace-trees/`).
The path does not depend on the checkout of this repository, so the same
command works in the main checkout, in a worktree and in CI. Each commit
gets its own tree, so a tree never stays at an old pin. If the patch does
not apply, the target fails and names the commit. `TRACE_TREE=<path>`
uses another tree, for example a Kueue worktree with the patch. A relative
path is relative to the root of this repository. A tree takes about
175 MB: delete the old trees in `~/.cache/kueue-drift/trace-trees/` from
time to time.

The variables `TRACE_PKG`, `TRACE_FOCUS` and `TRACE_LABELS` select the
tests (default: the batch/v1 Job package, the tests "Interacting with
scheduler" without the label `slow`). `TRACE_OUT` is the output folder
(default `states/trace`). The test run and the TLC runs wait for
`TLC_LOCK`, like the TLC checks. The Go build of the tests keeps its
temporary files in `$(DRIFT_DIR)/tmp`, not in `/tmp`.

`hack/conformance/known-mismatches.txt` lists the known mismatches: one
Go regular expression on each line, which matches the detail of the
mismatch (its lines joined with " | "). A known mismatch shows as `KNOWN`
and does not fail `make trace-check`. `TRACE_KNOWN=` shows each mismatch
as a failure.

#### The nightly job

`.github/workflows/trace.yml` runs each night at 05:00 UTC, and on a
manual run with an optional Kueue branch or commit (default `main`). It
needs no write permission. The job:

1. Fetches Kueue `main` (one commit, `--depth=1`).
2. Runs `make trace-tree TRACE_REF=<sha>`. If the patch does not apply,
   the job fails with an error that names the commit: update
   `hack/conformance/kueue-audit.patch`.
3. Gets the envtest binaries with the `envtest` target of the Kueue
   Makefile, for the Kubernetes version that Kueue uses
   (`ENVTEST_K8S_VERSION`).
4. Runs all tests of the batch/v1 Job package without the label `slow`
   (`TRACE_FOCUS=`), with the audit log. A failed test gives a warning and
   a list of the failed tests in the job summary: the job still checks the
   traces of the other tests. Kueue tests can be flaky, and Kueue CI
   reports its own failures.
5. Runs `make trace-check`, and adds `results.md` and the list of the
   skipped traces to the job summary.
6. Uploads the trace file and the TLC output of each mismatch, known or
   new, as the artifact `trace-mismatches`.

The job fails if a trace has a new mismatch, or if the check does not
run (for example, no audit log). A known mismatch does not fail the job.
The reason: the known mismatches come from writes of the tests, not of
Kueue (see "Results of layers 3 and 4"). A job that always fails hides a
new failure. The allow-list keeps the job green until a new mismatch
appears.

`hack/conformance/known-mismatches.txt` has two expressions: one for the
29 traces where a test writes the reservation without `Admitted`, and one
for the 2 traces where a test removes the reservation of an admitted
Workload. Each expression names the namespace prefix of these tests
(`core-`, `unscheduled-`) and all the variables that the write changes.
So another write of the same tests, for example a reservation that a
test removes from a Workload that is not admitted, is still a new
mismatch. A filter on the writer would be more exact, but the tests and
Kueue use the same client (see "What remains").

The local run of the nightly steps on 2026-12-24, with Kueue `main` at
`e79c27d20973ccf21853e6f220e5789a8e42dab4` (the pin), envtest 1.37.0:

| Item | Value |
|---|---|
| Tests | The package passed in 386 s. |
| Traces | 79: 47 checked (32 with the quota check), 32 skipped. |
| Writes checked | 478. |
| Result | 16 traces pass, 31 known mismatches, 0 new mismatches. |
| Time of the trace check | 42 s. |

The job checks Kueue `main`, but the model stays at the pin. So a
mismatch can also mean that `main` changed after the pin: compare it with
the drift report of the same night.

#### Limits

- The check covers only the behaviors that the tests do.
- envtest has no Job controller and no kubelet. The handwritten tests
  seldom write the Job status, so their traces have few Pod steps. Layer 4
  adds them.
- Most handwritten tests use a ClusterQueue with a Cohort or with several
  ResourceFlavors, so their traces do not check the quota.
- The check examines the states, not the writer. A test that writes a
  Workload status itself (for example a quota reservation without the
  scheduler) counts like a write of Kueue.
- `Controllers` still needs a partial trace check. Its cache and queue
  are hidden.
- The elastic Job is not covered yet: its slices need `ElasticSlices`, the
  annotation `replacement-for` and the gated Pods in the projection.

#### Pod groups

Run the Pod integration tests with the scheduler. Then check their logs
against `PodGroup`.

```sh
make trace-run TRACE_OUT="$PWD/states/podgroups" \
  TRACE_PKG=./test/integration/singlecluster/controller/jobs/pod \
  TRACE_FOCUS='Should schedule pod groups as they fit|shouldn.t re-admit workload with WaitingForReplacementPods=True and fast admission'
make trace-check TRACE_SPEC=PodGroup TRACE_OUT="$PWD/states/podgroups"
```

The converter uses one trace per group. It identifies the group by its
namespace and group name. The annotation takes precedence over the label
with the default feature gates. The group Workload has the same name
and has the group Workload annotation. The trace tracks the Workload
conditions and each Pod's phase, admission gate and Kueue finalizer.
It sums the counts of the PodSets. The check covers group totals only.
The quota bound is the total count of the group.

The trace starts with an empty group. It covers creation, reservation,
ungating, completion and finalizer removal. It can also record a Pod
failure or replacement without an eviction. The header records the
reason when the converter cuts the trace. The converter cuts at
deletion, eviction, deactivation, AdmissionChecks and other behavior
outside this scope. It skips groups without a Workload creation in the
trace. It does not cover standalone Pods or prebuilt Workloads.

TLC searches for a path of `PodGroup` through the projected API writes.
It can deliver informer events between those writes. One path through
all observations passes the check. The audit log does not show which
informer copy the controller used. If a test writes a terminal Pod phase
directly from ungated Pending, the converter adds the model's `Bind`
step before that write. The audit log does not show a real Pod bind in
this case.

Tests that set a reservation directly can produce a mismatch. For
example, two unscheduled Pod integration tests write `QuotaReserved`
before `Admitted` despite the absence of an AdmissionCheck. The check
reports these writes.

#### MultiKueue dispatch

This check covers one managed batch/v1 Job with one Pod. It uses two
connected workers and the `AllAtOnce` dispatcher. Each API server needs
its own log. The file names identify the manager and the workers
independently of the Workload status.

Create a separate tree at the pin. Apply the optional patch to name the
three audit logs. Install the external CRDs for the MultiKueue suite.

```sh
run_dir=$(mktemp -d)
make trace-tree TRACE_TREE="$run_dir/kueue"
git -C "$run_dir/kueue" apply "$PWD/hack/conformance/kueue-multikueue-audit.patch"
make -C "$run_dir/kueue" dep-crds
make trace-run TRACE_TREE="$run_dir/kueue" TRACE_OUT="$run_dir/trace" \
  TRACE_PKG=./test/integration/multikueue \
  TRACE_FOCUS='MultiKueue Job admission and cleanup.*Should run a job on worker if admitted \(ManagedBy\)'
make trace-check TRACE_SPEC=MultiKueue TRACE_OUT="$run_dir/trace"
```

The converter pairs the manager Job and Workload by owner UID. It pairs
each worker Workload by namespace, name and origin label. The prebuilt
Workload identifier pairs the worker Job with its Workload. The check
covers nomination, remote Workload and Job creation, the choice of
worker, the check state, the Job status copy and remote cleanup. It
represents a worker Workload as reserved when both `QuotaReserved` and
`Admitted` are true. This lets the test write a reservation before the
worker reconciler sets `Admitted`.

TLC searches for a path of `MultiKueue` through the three logs.
The converter keeps each log in local `resourceVersion` order.
A synchronous delete can return a UID without a version. The converter
places it by response time and matches it by UID. All servers in this
envtest run share a clock. A response before another server's request
gives an order. TLC can try different orders for requests that overlap.

The check uses worker Job `status.active` as the count of running Pods.
It cannot see orphan Pods or the manager's connection state. It assumes
the workers stay connected. It skips evictions, retries, object
recreation and asynchronous deletion. It checks one Job at a time
and does not verify quota across Jobs. It does not check dispatch modes
other than `AllAtOnce`.

### Layer 4: test generation (weekly)

Status: built, the smallest slice: `Lifecycle` with one Workload
(2026-12-24). The elastic Job model needs layer 3 for its slices first.

The generation has six parts:

1. TLC writes the state graph of `tla-plus/Lifecycle/TestgenLifecycle.cfg`
   (`MCLifecycle` with one Workload, quota 2, `MaxCount` 2, Workload
   deletion on, no AdmissionChecks) with `-dump dot,actionlabels`.
2. `hack/tools/trace gen` puts each action in one group:
   - Steps that happen by themselves: the Kueue steps `Reserve`,
     `AdmitAfterChecks`, `StartJob`, `StopJob`, `ReleaseAfterEviction`,
     `MarkFinished`, `EvictInactive`, `ReleaseDeleted`, and `PodStop`.
     The test does `PodStop` at once when `spec.suspend` is set, as the
     Job controller does (see below).
   - Test steps: `Deactivate`, `Reactivate`, `Evict`, `PodStart`,
     `JobComplete`, `DeleteWorkload`.
   - Steps that a test cannot make: `FailToStart` (it needs a permanent
     API error), `UnreserveOnQueueStop` (it needs a stopped queue, and
     the model has no queue state) and `Terminate`.
   An unknown action stops the generator, so that a new action of the spec
   gets a group. `Reserve` of a deleted Workload is not a Kueue step for
   the generator: `Lifecycle` allows it for an admission patch in flight,
   but the queue does not hold a deleted Workload. The generator names the
   states in the order of their values, so the same graph always gives the
   same tests.
3. A stable state is a state where no Kueue step is enabled. Kueue does
   its steps as soon as they are enabled, so a test can do its steps only
   in stable states. The generator makes the graph of the test steps
   between stable states: one test step, then Kueue steps until a stable
   state.
4. For each test step, it makes one test: the shortest path from a start
   state to the step, then the step. It drops a test that is the start of
   another test.
5. It writes the tests as one Ginkgo table
   (`zz_conformance_generated_test.go` in the batch/v1 Job package of
   Kueue). Each test makes a ClusterQueue with the resource `pods`, a
   LocalQueue and the Job. Then it waits until the observed state is the
   expected stable state, and for each step it does the test step and waits
   again. If Kueue reaches another state that the model allows, the test
   skips. The test follows the first Workload of each Job by its UID. When
   a deleted Workload is gone, the test ends: the job reconciler then
   creates a new Workload, and `Lifecycle` does not model it.
6. `make testgen-run` runs the generated tests with the audit log and the
   coverage on, and layer 3 checks their traces.

The test does each test step with one write:

| Step | Write of the test |
|---|---|
| `Deactivate`, `Reactivate` | `spec.active` of the Workload. |
| `Evict` | The condition `Evicted=True` (reason `Preempted`) on the Workload status, as an evictor does. |
| `DeleteWorkload` | Delete the Workload (the finalizer keeps it). |
| `PodStart` | `status.active` of the Job plus 1, as the Job controller does. |
| `JobComplete` | The Job status: `active` 0, `succeeded`, `completionTime`, the conditions `SuccessCriteriaMet` and `Complete`. |

Before each check of the state, the test acts as the Job controller: if
a Job has `spec.suspend=true` and `status.active` > 0, it sets
`status.active` to 0 (all `PodStop` steps). This is necessary because
`Job.Stop` cannot end before it: on Kubernetes 1.36 and later, the API
server rejects write 3 of `Job.Stop` while `status.active` > 0 (the
feature gate `MutableSchedulingDirectivesForSuspendedJobs`). So the
state `suspended /\ running > 0` of `Lifecycle` is not reachable, and
the generator does not wait for it.

```sh
make testgen TRACE_TREE=<path>       # the state graph and the Go test file
make testgen-run TRACE_TREE=<path>   # run the tests, the coverage, layer 3
```

### Results of layers 3 and 4

The runs of 2026-12-24 used Kueue at the pinned ref
`1c6106b674cd90b44b79c2f9f45ea7ffcb5de5fe`, envtest 1.37.0, and the
batch/v1 Job package `test/integration/singlecluster/controller/jobs/job`.
The machine had 16 GB of memory. All runs held `TLC_LOCK`.

#### Layer 3: the handwritten tests

The run of all tests without the label `slow`, with the audit log and the
coverage on:

| Item | Value |
|---|---|
| Tests | 126 passed, 0 failed. |
| Time and memory of the test run | 6 min 26 s, 448 MB (the test process with envtest). |
| Traces | 79: 47 checked (32 with the quota check), 32 skipped (31 with a slice of an elastic Job, 1 with an AdmissionCheck on some ResourceFlavors only). |
| Writes checked | 478. |
| Result | 16 traces pass. 31 traces do not match. |
| Time of the trace check | 32 s for the 47 traces, 180 MB at most. TLC runs one time for each trace (`-Xmx512m`, one worker). |

All 31 mismatches come from writes of the tests, not from Kueue:

- 29 traces: the test writes `QuotaReserved` without `Admitted`, and then
  the Workload reconciler writes `Admitted`. These tests run without the
  Kueue scheduler (the `Describe` blocks with the namespaces `core-` and
  `unscheduled-`). The Kueue scheduler writes both conditions in one patch
  (`Reserve`), and the traces of the tests with the scheduler show it.
- 2 traces: the test removes the reservation
  (`integration.SetQuotaReservation(..., nil)`, or the reason
  `EvictedByTest`).

The first runs also found two problems of the converter. They are fixed:

- The Pods of a Job stop between write 1 and write 3 of `Job.Stop`. The
  converter shows them after the merged `StopJob` (see "Merged steps of
  the Job controller").
- A ClusterQueue can limit an AdmissionCheck to some ResourceFlavors
  (`admissionChecksStrategy.admissionChecks[].onFlavors`). The converter
  takes the ResourceFlavor into account, or skips the trace if the
  ClusterQueue has more than one ResourceFlavor.

#### Layer 4: the generated tests

| Item | Value |
|---|---|
| State graph | 182 distinct states, 61 stable states. TLC needs less than 1 s and 200 MB. |
| Generation | 79 test steps between stable states, 35 reachable from the start, 20 tests after the removal of prefixes. |
| Tests | 20 passed, 0 failed, 0 skipped (Kueue always reached the expected state). |
| Time and memory of the test run | 38 s, 346 MB. The build with coverage takes 6 s with a warm cache and 2.4 GB. |
| Layer 3 on their traces | 20 traces (all with the quota check), 215 writes, 0 mismatches. |

The first generation waited for the state `suspended /\ running > 0`
after `StopJob`. On Kubernetes 1.36 and later, Kueue does not reach this
state (see the errata below), and 59 of 68 tests failed. Layer 3 accepted
all 68 traces of that run: Kueue did only steps of `Lifecycle`, but not all
the steps that `Lifecycle` allows. The generator now does `PodStop` as the
Job controller.

The second generation had no test for the deletion of a Workload with
running Pods, because `Reserve` of the deleted Workload made a cycle
without a stable state (see the rules of the generator). With the rule,
the 4 new deletion tests failed first: after the API server removes the
Workload, the job reconciler creates a new Workload for the Job. This is a
model limit of `Lifecycle` ("After a Workload deletion, the Job keeps no
Workload"). The test now follows the first Workload by its UID, and it
ends when that Workload is gone.

The statement coverage of `COVER_PKGS` (Go coverage blocks):

| Package | Statements | 20 generated tests | 126 handwritten tests | Only the generated tests |
|---|---|---|---|---|
| `pkg/controller/core` | 2641 | 43.5% | 56.3% | 0 |
| `pkg/controller/jobframework` | 2282 | 27.4% | 51.1% | 1 |
| `pkg/controller/jobs/job` | 564 | 21.1% | 29.3% | 3 |
| `pkg/scheduler` | 1304 | 33.1% | 48.2% | 0 |
| `pkg/workload` | 1304 | 43.8% | 68.8% | 0 |
| Total | 8095 | 35.8% | 53.6% | 4 |

The 20 generated tests cover two thirds of the statements of the 126
handwritten tests in a tenth of the time. The 4 new statements:

- Write 2 of `Job.Stop`, the reset of `status.startTime`
  (`pkg/controller/jobs/job/job_controller.go` line 197). No handwritten
  test stops a Job with a start time.
- The error path of `reconcileDeletedWorkload`
  (`pkg/controller/jobframework/reconciler.go` line 699): `stopJob`
  fails, because the API server rejects write 3 of `Job.Stop` while
  `status.active` > 0.

#### Reports

The runs gave two errata drafts for `Lifecycle` (local drafts of the
maintainer in the gitignored folder `errata/`) and no finding:

- `errata/2026-12-24-lifecycle-stopjob-waits-for-pods.md`: on Kubernetes
  1.36 and later, the API server rejects write 3 of `Job.Stop` while
  `status.active` > 0. So `StopJob` happens only after the Pods stop. The
  model allows more orders of events. The Kueue issue
  https://github.com/kubernetes-sigs/kueue/issues/18004 reports the same
  errors.
- `errata/2026-12-24-lifecycle-unreserve-stopped-queue.md`: the Workload
  reconciler removes the reservation of a Workload that is not admitted,
  without an eviction, if its LocalQueue or ClusterQueue is stopped,
  terminating or missing. `Lifecycle` has no such step. The review of the
  writers of the trace check found it. No test of the package reached it.

The generated tests do not show the finding
`findings/2026-12-21-controllers-workload-deletion.md` (Kueue removes the
finalizer of a deleted Workload without a wait for the Pods). On
Kubernetes 1.36 and later, `reconcileDeletedWorkload` returns the error
of write 3 of `Job.Stop` and removes the finalizer only in a later
reconcile, after `status.active` is 0. So the rule of the API server hides
the finding, but only for `status.active`: Pods that terminate are not
active. A test with terminating Pods is still to do.

#### What remains

- The elastic Job: the projection of the slices (`ElasticSlices`, the
  annotation `replacement-for`, the gated Pods) in layer 3, and then the
  generation from `MCElasticJob`.
- Two or more Workloads in the generation: the quota and `Fits` between
  Workloads. The state graph grows fast. A bound on the steps, or a TLC
  simulation for random paths, can keep it small.
- AdmissionChecks in the generation: the test must act as the check
  controller.
- A selection of the handwritten tests with the Kueue scheduler, or the
  writer of each write in the trace (the audit `user`, if Kueue and the
  tests use different clients), so that the writes of the tests do not
  count as writes of Kueue.
- `Controllers`: a partial trace, because the cache and the queue are
  hidden variables.
- The pipeline: the weekly job of layer 4. The nightly job of layer 3 is
  built (see "The nightly job").

### Layer 5: deductive proofs (later)

Gobra proofs for selected Go functions. Not planned in detail yet.

## Pipeline

| When | Job | Fails if |
|---|---|---|
| Each push and PR | `make check` (all configurations except the long ones) | A configuration does not give its expected result. |
| Nightly | `make check-full` (all configurations) | A configuration does not give its expected result. |
| Nightly | Layer 1 against `kubernetes-sigs/kueue` `main` (`.github/workflows/drift.yml`) | The tool cannot make the report. A HIGH item gives a warning. If the report is safe, the job bumps the pin. |
| Nightly | Layer 3 against `main` (`.github/workflows/trace.yml`) | A trace has a mismatch that `hack/conformance/known-mismatches.txt` does not list, or the patch does not apply. |
| Weekly | Layer 4 against `main` | A generated test fails, or its trace fails layer 3. |

The pipeline runs in GitHub Actions of `reruno/kueue-math-model`. A failure
opens nothing upstream: the maintainer reads the report and writes an
errata report or a finding.

## Manual audits

Layer 3 covers only the behaviors that the tests exercise within the
trace scope. Reviewers audit the other behavior. Each reviewer gets one area of the model, reads the code at
`upstream/main`, and writes an errata report for each mismatch.

## Open decisions

Decided on 2026-12-24 for layers 3 and 4:

1. The source of traces: envtest integration tests.
2. The recorder: the API server audit log. Kueue needs no change. The
   test framework needs a small patch (`hack/conformance/kueue-audit.patch`).
3. The order: layer 3 on `Lifecycle` first, then layer 4 on `Lifecycle`
   with one Workload. The elastic Job model needs the projection of the
   slices first (see "What remains").

4. Run layer 3 against `main` nightly (2026-12-24): the job applies the
   patch of the test framework and compiles the CRDs of `main` on each
   run (see "The nightly job").

Open:

5. Finding 1 (deactivation frees the cache at once): change the contract,
   or treat it as a bug.
