# Kueue math model

Formal models of [Kueue](https://github.com/kubernetes-sigs/kueue), to
verify the Kueue code with formal methods.

**Why this project exists:** more and more code, also in Kueue, is written
with AI. Code review and tests check the cases that a person thinks of. They
do not check every order of events. This project states the rules that
Kueue must keep as a formal model, and checks the model and its link to the
code with tools, not with trust.

The first models are in TLA+. The TLC model checker examines every order of
events in a small, finite configuration. The models find logic issues in
Kueue, especially when scheduling, scaling and controller updates come in
different orders.

This is an independent project. It is not an official Kubernetes or Kueue
project. It does not need the other repositories of the developer: links to
the Kueue code and to the
[Kueue LLM wiki](https://github.com/reruno/kueue-llm-wiki) are GitHub URLs.

## Status

| Level | Spec | State |
|---|---|---|
| 1. Contract | `tla-plus/Lifecycle/`: the Workload lifecycle, quota, eviction, deactivation, AdmissionChecks and their states (`Pending`, `Ready`, `Retry`, `Rejected`), job start and stop, Workload deletion, changes of the nominal quota, Jobs with an external controller (MultiKueue), one or more elastic Jobs with their slots, and reclaimable Pods of a batch Job. | Done. |
| 2. Controllers | `tla-plus/Controllers/`: the informer copy and the write kinds, the scheduler cache, the async admission patch, the Workload event handler, the lag of `status.active`, the deletion of a Workload and of the ClusterQueue, WaitForPodsReady deactivation, the AdmissionCheck states, the stop policies of two LocalQueues and the ClusterQueue, the restart of the manager and the change of the leader, the WaitForPodsReady backoff, and reclaimable Pods. Refines the contract. | In progress: 21 open findings, 11 model limits (see `docs/roadmap.md`). |
| 3. Features | `tla-plus/ElasticJob/`: elastic jobs (WorkloadSlices), the job reconciler, the ungater, the finish of the replaced slot, and the partial scale-up (gate `ElasticJobsViaWorkloadSlicesWithPartialReplicaScaleUp`), two elastic Jobs that compete for the quota. Refines the contract. Later: partial preemption of slots. | In progress: 8 open findings of `ElasticJob` (E1 to E4, E6 to E9), 9 model limits (see `docs/roadmap.md`). |
| 3. Features | `tla-plus/Scheduler/`: the quota decision of the Kueue scheduler for one cycle: Cohorts and hierarchical Cohorts, borrowing, `borrowingLimit`, `lendingLimit`, several ResourceFlavors, more than one resource in a resource group, flavor fungibility, partial admission, the decision NoFit, Fit or Preempt with the classical preemption targets of the shared module `PreemptionTargets` on the quota tree. Refines the contract (`docs/scheduler.md`). | In progress: 1 open finding (S1), 6 model limits. |
| 3. Features | `tla-plus/ConcurrentAdmission/`: Concurrent Admission (gate `ConcurrentAdmission`, Alpha): the variant controller, the Variant Workloads of each Parent Workload, the migration modes, the copy of the admission to the Parent, the eviction and the deactivation of Parents and Variants. Refines the contract (`docs/concurrent-admission.md`). | In progress: 5 open findings (CA1 to CA5), 7 model limits. |
| 3. Features | `tla-plus/Preemption/`: the preemption targets of the classical algorithm (`withinClusterQueue`, `reclaimWithinCohort`, `borrowWithinCohort`, the candidate order, the attempts, the fill-back), the overlap recompute, the eviction writes and the sticky preemptor. The queue of each ClusterQueue: the queue order, the inadmissible list, the bulk move, the requeue worker, BestEffortFIFO and StrictFIFO. Partial preemption of one elastic Workload (gate `PartialPreemption`). Fair Sharing: the target search of `fairPreemptionStrategy` with the DRS, the weights, the two strategies and the final check, and the entry order of the fair sharing iterator. Priority changes (`spec.priority`, `spec.priorityBoost`) with their effect on the queue order, the candidates and the policies. The classical target search is in the shared module `tla-plus/PreemptionTargets.tla`. Refines the contract (`docs/preemption.md`). | In progress: 4 open findings (S1 of `Scheduler`, also here; P1, the Fair Sharing loop of issue #21486; P2, a classical loop with `reclaimWithinCohort: Any`; P3, the release of a partial preemption does not retry the inadmissible Workloads), 9 model limits. |
| 3. Features | `tla-plus/TAS/`: Topology-Aware Scheduling: the topology assignment (required and preferred levels), the TAS cache with the residual Pods, the topology ungater, node failure and node replacement, the fail-fast eviction, and the spreading rule (`TASTopologySpreading`). Refines the contract (`docs/tas.md`). | In progress: 3 open findings (T1 to T3), 8 model limits. |
| 3. Features | `tla-plus/PodGroup/`: the plain Pod group integration: the group Workload, the scheduling gate `kueue.x-k8s.io/admission` and the finalizer `kueue.x-k8s.io/managed`, the creation of the Workload, the excess and the replaced Pods, the ungating, the eviction stop and the release, the finish, the Workload deletion, and single Pods (a Workload for each Pod, the orphan finish, the parked Workload), the informer lag of the Pods and the expectations of the job reconciler, fast admission, unretriable groups, and user deletion of single Pods. Refines the contract (`docs/pod-group.md`). Later: serving groups and several roles. | In progress: 3 open findings (PG1, PG2, PG3), 9 model limits. |
| 3. Features | `tla-plus/MultiKueue/`: MultiKueue with the `batch/v1` Job adapter: one manager and two workers, the AllAtOnce and the incremental dispatcher, the remote Workloads and Jobs, the order of `reconcileGroup`, the status copy, the eviction on the manager and on a worker, the out-of-sync deletion, and a lost worker. Refines the contract (`docs/multikueue.md`). | In progress: 5 open findings (MK1, MK4 to MK7), 9 model limits. |
| Conformance | Checks that tie the model to the code: the annotation lint and the drift of the `@code` fields (done), trace validation, test generation (`docs/conformance.md`). | Lint and drift done. Trace validation and test generation built for `Lifecycle`. CI checks the traces of Kueue main each night (`.github/workflows/trace.yml`). |
| Later | Gobra proofs for selected Go code. | Not started. |

The plan, the properties and the open questions are in
[docs/roadmap.md](docs/roadmap.md).

## Dependencies

| Dependency | Version | Use |
|---|---|---|
| Java (JRE or JDK) | 11 or later. Tested with OpenJDK 25. | Runs TLC. |
| GNU Make | any | Runs the checks. |
| `curl` | any | Downloads the TLA+ tools on the first run. |
| `sha256sum` (GNU coreutils) | any | Verifies the download. |
| TLA+ tools (`tla2tools.jar`) | v1.8.0, pinned in `Makefile` | TLC, the model checker. `make` downloads it into `tools/`. Do not install it. |
| Git | any | Optional. Reads the Kueue code at the pinned ref. |
| VS Code TLA+ extension (`tlaplus.vscode-ide`) | any | Optional. Syntax colors, and TLC runs from the editor. |

On macOS, install GNU coreutils for `sha256sum`, for example with
`brew install coreutils`.

## Run the checks

The rule: if GitHub is available, run the checks with `make check-ci`. If
GitHub is not available, run `make check`. This applies also while you
work.

```sh
make check-ci     # GitHub is available: in GitHub Actions
make check        # GitHub is not available: on this machine
```

`make check-ci` needs `gh` with push access to the repository. It pushes a
temporary branch `ci/...`, waits for the run (about 12 minutes), and
deletes the branch. If a job fails, it downloads the TLC logs with the
traces to `states/ci/<run>/`. `make check` runs the same checks on this
machine (about 21 minutes from an empty cache). Without GitHub, also use
`make check-quick SPEC=<Subsystem>` while you work and `make tlc` for one
trace. The first local run downloads the pinned `tla2tools.jar` and
verifies its SHA-256.

| Target | Action |
|---|---|
| `make check-quick` | Only if GitHub is not available: run the quick checks on this machine (about 13 minutes): the state search of each configuration without the liveness properties, all broken, witness and finding configurations, and a simulation of the long safety configurations. |
| `make check-ci` | The default check when GitHub is available, while you work and before each commit and each push: the checks of `make check` in GitHub Actions, one job for each configuration (about 10 minutes). It pushes HEAD and the changes of the tracked files to a temporary branch `ci/...`, waits for the run, and deletes the branch. Untracked files are not in the check. `MODE=full` runs all configurations except the deep ones, as `make check-full` does. `MODE=deep` runs only the deep configurations (see "The time of a CI job"), for hours. |
| `make check` | The checks of `make check-ci` on this machine: all checks except the long configurations (about 21 minutes from an empty cache). Use it if GitHub is not available. |
| `make check-full` | Run all checks, also the long configurations, but not the deep configurations (not measured on this machine after the split of 2026-12-24; in CI, `make check-ci MODE=full` takes about 16 minutes). CI runs it each night. Run it also before a bump of the pinned Kueue ref. |
| `make tla` | Run all TLA+ checks, but not the deep configurations. |
| `make tla-correct` | Run each correct configuration. TLC must find no error. |
| `make tla-broken` | Run each broken, witness and finding configuration. TLC must find a violation of the property in its first line. |
| `make tlc CFG=tla-plus/<Spec>/<file>.cfg` | Run one configuration, and show the full TLC output and the trace. |
| `make pool MODE=<quick\|check\|full\|deep> CFGS=<files>` | Run some configurations in one mode, without the lint. CI uses it. The mode `deep` runs only the deep configurations, and the other modes skip them. |
| `make list-cfgs` | Print the configurations of `MODE` as a JSON list. The check mode leaves out the long configurations. The modes check and full leave out the deep configurations, and the mode deep has only them. |
| `make ci-matrix` | Print the CI matrix of `MODE`: one job for each correct configuration, and the broken, witness and finding configurations in groups of about `CI_GROUP` (default 8). |
| `make lint` | Check the annotation fields against the Kueue code at the pinned ref (`docs/annotations.md`). |
| `make drift` | List the model steps whose Kueue code changed between the pinned ref and `HEAD` (default `upstream/main`), in `drift-report.md` (`docs/drift-detection.md`). |
| `make drift PR=<n>` | The same for the Kueue PR `<n>`: the head of the PR against its merge base on main. |
| `make coverage` | Show the Kueue writers of each fact and the steps that cover them, in `drift-coverage.md`. |
| `hack/bump-pin.sh <sha>` | Write a new pinned Kueue ref in each file that names the pin. |
| `hack/gate-changes.sh <old> <new>` | List the Kueue feature gates whose default changed between two refs. |
| `make tools` | Download the pinned tools only. |
| `make clean` | Delete the TLC output and the cache of results. |

Two variables make the checks shorter while you work on one part of the
model (see `docs/check-performance.md`):

- `SPEC=<Subsystem>` runs only the configurations of
  `tla-plus/<Subsystem>/`, for example `make check-quick SPEC=ElasticJob`.
- The cache of results is on by default. A configuration that passed with
  the same inputs (the configuration, the modules that it uses, the TLC
  version and `hack/tlc.sh`) does not run again, and the pool prints its
  old result with `(cached)`. `CACHE=0` runs all configurations again.

The checks run up to `JOBS` configurations at the same time
(`hack/tlc.sh`). These `Makefile` variables control the resources:

- `TLC_MEM`: the memory limit of all runs together, with no swap (default
  `7G`). The pool starts a run only if all heaps fit in this limit. If
  the memory is not sufficient, a run fails, and the machine stays safe.
- `JOBS`: the maximum number of runs at the same time (default `6`).
- `LIVE_HEAP`: the Java heap of a run that checks liveness properties
  (default `2800m`). A smaller heap makes the liveness check slower.
- `JOB_HEAP`: the Java heap of the other runs (default `1g`). A
  `\* heap:` line in a configuration replaces `LIVE_HEAP` and `JOB_HEAP`.
- `JOB_WORKERS`: the TLC threads of each run (default `6`).
- `SIM_SECONDS`: the time of each simulation in `make check-quick`
  (default `120`).

On a machine with less memory, use a smaller `TLC_MEM`, for example
`make check TLC_MEM=5G`. With a larger `TLC_MEM`, more liveness runs go at
the same time, and `make check-full` is faster. `make tlc` runs one
configuration with `TLC_HEAP` (default `3g`) and `TLC_WORKERS` (default
`16`). A lock file (`states.lock`) lets only one `make tlc` or one pool
run at a time.

`TLC_LOCK` is the path of this lock file (default `states.lock` in this folder).
If more than one worktree of this repository is on the same machine, give
all of them the same lock, so that only one TLC run or pool goes at a time
on the machine:

```sh
make check TLC_LOCK=/path/to/kueue-math-model/states.lock
```

There are five kinds of configuration:

- **Correct** (`MC<Spec>.cfg`, `MC<Spec>.<name>.cfg`): TLC checks the
  invariants, the step properties and the liveness properties over all
  reachable states. TLC must find no error.
- **Inductive** (`MC<Spec>.inductive.cfg`, `MC<Spec>.inductive-nochecks.cfg`):
  a correct configuration. TLC starts from every state that satisfies the
  inductive invariant, and checks that each step keeps it.
- **Broken** (`MC<Spec>.broken-<name>.cfg`): one operator is replaced with a
  deliberately wrong variant (or an override is left out). TLC must find a
  violation. This shows that the property can fail, so a pass is not
  vacuous. A broken inductive configuration removes one lemma, and shows
  that the lemma is necessary.
- **Witness** (`MC<Spec>.witness-<name>.cfg`): an invariant says "this
  scenario never happens". TLC must find a trace. This shows that the model
  reaches the scenario.
- **Finding** (`MC<Spec>.finding-<name>.cfg`): the code behavior of an open
  finding breaks the contract or a model requirement. TLC must find a
  violation. The correct configurations turn the finding off with a
  contract override in `MC<Spec>.tla`, or with a constant set to `FALSE`.
  If a finding configuration passes, Kueue or the model changed.

The first line of each broken, witness and finding configuration is
`\* expect: <Prop>`. `make tla-broken` fails if TLC reports a violation of
a different property.

The deadlock check is on in the correct configurations, but it is useful
only in the progress configurations. In `Spec` and `FairSpec`, a user can
always deactivate or reactivate a Workload, so every state has a
successor. The liveness properties check that nothing waits for good.

### The time of a CI job

The rule: **each CI job takes 15 minutes or less. Split a configuration
that takes longer.** Then `make check-ci MODE=full` takes about 15 to 20
minutes, and the nightly run does not wait for one long job. The `tlc`
jobs run on `ubuntu-24.04-arm` (4 CPUs, 16 GB). GitHub gives a runner
with a Neoverse-V3 CPU or with a Neoverse-N2 CPU, which is about 1.8 times
slower. Measure the time of a configuration on the slow runner (the CPU
is in the job log). The job limit is 30 minutes, so a configuration that
grows far above the rule fails in CI.

Split a configuration in this order (`docs/check-performance.md`,
step 11):

1. **By a start value that no step changes.** The parts check exactly the
   states of the configuration. Examples: `InitTwos(k)` in
   `MCControllers.tla` (the counts of the Workloads) and `ElasticStart(n)`
   in `MCElasticJob.tla` (the start count of the elastic Job). Each part
   has its own `.cfg` file with `INIT` and `NEXT`.
2. **By pairs of features.** If a part is still too long, check the
   larger bounds without one feature, and the feature with smaller
   bounds. Write what is not checked in the header of each part.
   Example: the deactivation by the user makes most of the states, so
   `MCControllers.three-active.cfg` has three Workloads at quota 3
   without it, and `MCControllers.three-deactivation-<counts>.cfg` have
   it at quota 2 (`AllActive` and `AtMostOneInactive` in
   `MCControllers.tla`).

Each part is a configuration, so `make list-cfgs` and `make ci-matrix`
find it. Give a part that takes more than about 5 minutes a `\* long:`
line with the measured time.

**The deep mode.** The split by pairs of features loses the combinations
of the features. The deep configurations check these combinations: each
one is the configuration before the split, with all its features
together. Their first line is `\* deep: <reason>`. The modes check, full
and quick skip them, and only the mode deep runs them
(`make pool MODE=deep`, `make check-ci MODE=deep`). The nightly drift
job (`.github/workflows/drift.yml`) runs them, with a limit of 350
minutes for each job, on `ubuntu-24.04-arm`. A failure there fails its
job, but it does not stop the automatic bump of the pin, and it blocks no
daily work. There are 3 deep configurations:

| Deep configuration | Parts of the split | Combinations that only the deep mode checks | Size |
|---|---|---|---|
| `MCControllers.three.cfg` | `three-active`, `three-deactivation-111`, `-122`, `-222` | Three Workloads with the deactivation: the counts 1, 1 and 2, quota 3, two inactive Workloads at the same time, and `IndInv` | More than 29 million states. The old run stopped after 109 minutes. |
| `MCElasticJob.cfg` | `start1`, `start2` | Two inactive slots at the same time with the start count 1 | 2,739,267 states, about 17 minutes on a slow runner |
| `MCElasticJob.errors.cfg` | `errors-start1`, `errors-start2` | The deactivation together with two scale steps or with patch errors | More than 7.9 million states. The old runs stopped at violations after 36 and 104 minutes. |

The sizes are from the old runs of 2026-12-24 (before the split, on
`ubuntu-latest`). The deep jobs run in parallel, so the nightly deep run
takes as long as the longest one. The expected time is about 1.5 to 4
hours, for `MCControllers.three.cfg` (`docs/check-performance.md`, "The
deep mode"; not measured yet). If a deep configuration grows above
350 minutes, it fails in the nightly run: make its bounds smaller or
split it again.

Results at the current commit (2026-12-24), on a machine with 24 threads
and the default variables. A correct configuration with a `\* long:` line
is a long configuration, and `make check` skips it. The tables below do
not list the deep configurations. There are 7 long
configurations: `MCControllers.three-deactivation-111.cfg` and
`MCControllers.three-deactivation-122.cfg`, `MCElasticJob.start1.cfg`,
`MCElasticJob.partial-start1.cfg`,
`MCConcurrentAdmission.two.cfg`, and `MCControllers.watch.cfg` and
`MCControllers.watch-checks.cfg`. On the slow CI runner, the longest
one takes about 13 minutes (see "The time of a CI job").
`MCElasticJob.small.cfg` checks the same bounds as
`MCElasticJob.start1.cfg` and `MCElasticJob.start2.cfg` in the runs of
at most 20 states. From an empty cache, `make
check` ran 110 configurations in 19 min 52 s. The longest runs were
`MCControllers.inductive-nochecks.cfg` (9 min 14 s) and
`MCControllers.inductive.cfg` (5 min 0 s). The counts of the long
configurations and of the parts of the split configurations are from CI
on 2026-12-24 (run 51647144921).
The safety configurations of `Controllers` use `SYMMETRY`, and each
liveness property gets only the fairness that it needs (see
`docs/check-performance.md`). Before these changes, `make check` ran 90
configurations in 44 min 3 s on the same machine. `make check-quick` took
13 min 45 s before these changes. It was not measured again.
`docs/informer-copy.md` has the numbers before and after the informer
copy.

`Lifecycle`:

| Configuration | Bounds | Distinct states | Result |
|---|---|---|---|
| `MCLifecycle.cfg` | 3 Workloads, quota 3, counts 1..2, no AdmissionChecks | 204,992 | No error: 7 invariants, 4 step properties, 3 liveness properties. |
| `MCLifecycle.checks.cfg` | the same, with AdmissionChecks | 266,112 | No error. |
| `MCLifecycle.progress.cfg` | the same, with AdmissionChecks, no disruptions | 1,737 | No error: `Progress`. |
| `MCLifecycle.inductive.cfg` | 2 Workloads, quota 2, counts 1..2, with AdmissionChecks | 16,356 start states | No error: `IndInv` is inductive. |
| `MCLifecycle.check-states.cfg` | 2 Workloads, quota 2, counts 1..2, one tracked AdmissionCheck (`CheckNames <- OneCheck`) | 59,904 | No error: the safety properties, `AdmittedOnlyWhenChecksReady`, `EvictionResetsChecks`, `RetryEvictsWorkload` and `RejectedDeactivates`. |
| `MCLifecycle.check-states-two.cfg` | 1 Workload, quota 2, counts 1..2, two tracked AdmissionChecks | 1,248 | No error. |
| `MCLifecycle.check-states-three.cfg` | 3 Workloads, quota 2, count 1, one tracked AdmissionCheck | 2,101,248 | No error: the safety properties. |
| `MCLifecycle.progress-check-states.cfg` | 3 Workloads, quota 3, counts 1..2, one tracked AdmissionCheck, no disruptions | 2,344 | No error: `Progress`. |
| `MCLifecycle.inductive-check-states.cfg` | 2 Workloads, quota 2, counts 1..2, one tracked AdmissionCheck | 261,696 | No error: `IndInv` is inductive. |
| `MCLifecycle.inductive-nochecks.cfg` | the same, no AdmissionChecks | 16,356 start states | No error. |
| `MCLifecycle.deletion.cfg` | 2 Workloads, quota 2, counts 1..2, no AdmissionChecks, Workload deletion | 24,656 | No error: all invariants and properties, and `DeletionFreesQuota`. With 3 Workloads, the liveness check takes more than 10 minutes. |
| `MCLifecycle.inductive-deletion.cfg` | 2 Workloads, quota 2, with AdmissionChecks, Workload deletion | 83,396 start states | No error. |
| `MCLifecycle.elastic.cfg` | one elastic Job with 2 slots, quota 2, counts 1..2, with AdmissionChecks | 101,192 | No error: all invariants and properties, also `SliceChainSound` and `SafeRetirement`. |
| `MCLifecycle.inductive-elastic.cfg` | the same | 136,702 start states | No error: `IndInv` with `ElasticJobLemma` is inductive. |
| `MCLifecycle.elastic-two-jobs.cfg` | two elastic Jobs (`ElasticSlices <- TwoJobs`): the Job `s` with 2 slots and the Job `t` with 1 slot, quota 2, counts 1..2, no AdmissionChecks, `Spec` | 10,001,024 | No error: the safety properties and `IndInv`, also `SliceChainSound` and `SafeRetirement` with two Jobs. |
| `MCLifecycle.elastic-two-jobs-liveness.cfg` | two elastic Jobs with 1 slot each (`TwoOneSlotJobs`), quota 2, with AdmissionChecks, `FairSpec` | 107,136 | No error: all invariants and properties, also the liveness properties. |
| `MCLifecycle.inductive-two-jobs.cfg` | the same; the start states are all states with all slots created that satisfy `IndInv` (`IndInitCreated`) | 403,216 (the start states and one step) | No error: `IndInv` is inductive with two Jobs. |
| `MCLifecycle.partial.cfg` | 3 Workloads, quota 3, counts 1..2, partial admission (`MinCount <- PartialMinCount`), no AdmissionChecks | 652,800 | No error: all invariants and properties. |
| `MCLifecycle.inductive-partial.cfg` | 2 Workloads, quota 2, with AdmissionChecks, partial admission | 74,116 start states | No error. |
| `MCLifecycle.external.cfg` | 3 Workloads, quota 3, counts 1..2, with AdmissionChecks, the Job of `w1` has an external controller (`ExternalJobs <- OneExternal`), `Spec` | 487,296 | No error: the safety properties and `IndInv`. |
| `MCLifecycle.inductive-external.cfg` | 2 Workloads, quota 2, with AdmissionChecks, partial admission, one Job with an external controller | 97,792 start states | No error. |
| `MCLifecycle.quota.cfg` | 3 Workloads, quota 3 at the start, counts 1..2, no AdmissionChecks, the quota changes to 1, 2 or 3 at any time (`QuotaValues <- QuotaOneToThree`), `Spec` | 614,976 | No error: `ReserveWithinQuota`, `CapacitySafety`, `IndInv` and the other safety properties, without `QuotaSafety`. |
| `MCLifecycle.quota-liveness.cfg` | 2 Workloads, quota 1 or 2, with AdmissionChecks, `FairSpec` | 7,488 | No error: `EvictionCompletes`, `JobCompletionFreesQuota`, `DeactivationFreesQuota`. |
| `MCLifecycle.inductive-quota.cfg` | 2 Workloads, quota 1 or 2, with AdmissionChecks | 32,712 start states | No error: `IndInv` is inductive. |
| 26 broken configurations | 2 or 3 Workloads, quota 2 | small to about 740,000 | Each fails on its own property, as expected. 4 of them remove one lemma of `IndInv`. |
| 23 witness configurations | 2 or 3 Workloads, quota 2 or 3 | small to about 230,000 | Each scenario is reachable, as expected. `witness-two-jobs-overcommit` shows the Pods of two Jobs above the quota after a scale-down in place (`ScaleDownFreed`). `witness-partial-run` shows a Job that runs with a partial admission. `witness-shrink-admission` shows a shrink of an admitted slot (`ShrinkAdmission`). `witness-external-complete` and `witness-external-rise` show the two copies of a Job with an external controller. `witness-over-quota` and `witness-pods-above-quota` show the usage and the Pods above the quota after a decrease. |

`Controllers` (all open findings turned off in the correct configurations):

| Configuration | Bounds | Distinct states | Result |
|---|---|---|---|
| `MCControllers.cfg` | 2 Workloads, quota 2, counts 1..2, no AdmissionChecks, patch failures, `SYMMETRY` | 140,272 | No error: the refinement `ContractSpec`, 11 invariants, 3 step properties. |
| `MCControllers.checks.cfg` | the same, with AdmissionChecks | 137,513 | No error. |
| `MCControllers.liveness.cfg` | the same as `MCControllers.cfg`, no symmetry | 280,128 | No error: 5 liveness properties of the contract and of the controllers, each with only the fairness that it needs (`...IfFair`). |
| `MCControllers.checks-liveness.cfg` | the same as `MCControllers.checks.cfg`, no symmetry | 274,612 | No error. |
| `MCControllers.terminating.cfg` | the same as `MCControllers.cfg`, with terminating Pods (`CONSTRAINT TerminatingBound`) | 534,483 | No error: the safety properties and `ContractSpec`, except `PodCapacitySafety` (open finding 7). |
| `MCControllers.terminating-liveness.cfg` | 2 Workloads, quota 1, count 1, no patch failures, terminating Pods | 82,034 | No error: the liveness properties. |
| `MCControllers.three-active.cfg` | 3 Workloads, quota 3, counts 1..2, no AdmissionChecks, no deactivation by the user (`CONSTRAINT AllActive`), `SYMMETRY` | 132,343 | No error: the safety properties, `IndInv` and `ContractSpec`. |
| `MCControllers.three-deactivation-111.cfg` (long) | 3 Workloads, quota 2, counts 1, 1 and 1, at most one inactive Workload (`CONSTRAINT AtMostOneInactive`), `SYMMETRY` | 1,798,277 | No error: the safety properties and `ContractSpec`, without `IndInv`. 9 min 3 s on a slow runner. |
| `MCControllers.three-deactivation-122.cfg` (long) | the same, counts 1, 2 and 2 | 1,005,649 | No error. 4 min 44 s on a slow runner. |
| `MCControllers.three-deactivation-222.cfg` | the same, counts 2, 2 and 2 | 352,811 | No error. |
| `MCControllers.progress.cfg` | 2 Workloads, with AdmissionChecks, no disruptions | 488 | No error: `Progress` of the contract. |
| `MCControllers.inductive.cfg` | 2 Workloads, quota 2, counts 1..2, with AdmissionChecks | 1,343,244 | No error: `IndInv` is inductive. |
| `MCControllers.inductive-nochecks.cfg` | the same, no AdmissionChecks | 1,864,932 | No error. |
| `MCControllers.deletion.cfg` | the same as `MCControllers.cfg`, with Workload deletion | 941,658 | No error: the safety properties, `IndInv` and `ContractSpec`. |
| `MCControllers.deletion-liveness.cfg` | 2 Workloads, quota 1, count 1, no patch failures, Workload deletion | 240,793 | No error: the liveness properties and `ContractDeletionFreesQuotaIfFair`. |
| `MCControllers.cqdeletion.cfg` | the same as `MCControllers.cfg`, with ClusterQueue deletion | 436,693 | No error: the safety properties, `IndInv`, `ContractSpec` and `NoReservationInDeletedCQ`. |
| `MCControllers.cqdeletion-liveness.cfg` | 2 Workloads, quota 1, count 1, no patch failures, ClusterQueue deletion | 130,132 | No error: the liveness properties. |
| `MCControllers.podsready.cfg` | the same as `MCControllers.cfg`, with WaitForPodsReady | 633,647 | No error: the safety properties, `IndInv`, `ContractSpec` and `DeactivationTargetKept`. |
| `MCControllers.podsready-liveness.cfg` | 2 Workloads, quota 1, count 1, no patch failures, WaitForPodsReady | 171,072 | No error: the liveness properties. |
| `MCControllers.watch.cfg` (long) | the same as `MCControllers.cfg`, the informer delivers each write as its own update (`WatchHistory = 1`) | 1,331,428 | No error: the safety properties, `IndInv` and `ContractSpec`. |
| `MCControllers.watch-checks.cfg` (long) | the same as `MCControllers.checks.cfg`, with `WatchHistory = 1` | 1,116,332 | No error. `make check-full` runs it. |
| `MCControllers.check-states.cfg` | 2 Workloads, quota 1, count 1, one tracked AdmissionCheck, patch failures, `SYMMETRY` | 2,060,828 | No error: the safety properties, `IndInv`, `ContractSpec`, `ContractAdmittedOnlyWhenChecksReady`, `ContractEvictionResetsChecks` and `DeactivationTargetKept`. About 8 minutes. |
| `MCControllers.check-states-two.cfg` | 1 Workload, quota 1, count 1, two tracked AdmissionChecks, patch failures | 27,317 | No error: the same, and the liveness properties, also `InadmissibleRetriedIfChecksFair`. With two Workloads, the liveness check took more than 17 minutes. |
| `MCControllers.inductive-check-states.cfg` | 1 Workload, quota 1, count 1, one tracked AdmissionCheck | 114,256 | No error: `IndInv` is inductive. 9 to 10 minutes. |
| `MCControllers.queue-stop.cfg` | 2 Workloads, quota 2, counts 1..2, with AdmissionChecks, patch failures, the stop policies of the LocalQueue and the ClusterQueue (`StopPolicies <- AllStopPolicies`), `SYMMETRY` | 1,324,188 | No error: the safety properties, `IndInv` and `ContractSpec`. |
| `MCControllers.queue-stop-liveness.cfg` | 2 Workloads, quota 1, count 1, no patch failures, the stop policies | 388,200 | No error: `DrainEvictsIfFair`, `StopReleasesIfFair`, `CacheReleasesQuotaIfFair` and `InadmissibleRetriedIfSchedulerFair`. |
| `MCControllers.inductive-queue-stop.cfg` | 1 Workload, quota 2, counts 1..2, with AdmissionChecks, the stop policies | 1,132,800 | No error: `IndInv` is inductive. |
| `MCControllers.queue-stop-two-lq.cfg` | 2 Workloads in two LocalQueues of the one ClusterQueue (`LocalQueues <- TwoLocalQueues`), quota 1, count 1, with AdmissionChecks, patch failures, the stop policies, no symmetry | 1,164,528 | No error: the safety properties, `IndInv` and `ContractSpec`. |
| `MCControllers.queue-stop-two-lq-liveness.cfg` | the same, no AdmissionChecks, no patch failures | 1,145,952 | No error: `InadmissibleRetriedIfSchedulerFair`, with finding 19 off. |
| `MCControllers.restart.cfg` | the bounds of `MCControllers.checks.cfg`, one restart of the manager or change of the leader (`MaxRestarts <- OneRestart`), `SYMMETRY` | 275,026 | No error: the safety properties, `CacheMatchesAPI`, `IndInv` and `ContractSpec` across the restart. |
| `MCControllers.restart-liveness.cfg` | 2 Workloads, quota 1, count 1, with AdmissionChecks, no patch failures, one restart | 81,274 | No error: `ContractEvictionCompletesIfFair`, `CacheReleasesQuotaIfFair` and `InadmissibleRetriedIfSchedulerFair`. |
| `MCControllers.inductive-restart.cfg` | 2 Workloads, quota 1, count 1, with AdmissionChecks, one restart | 697,727 | No error: `IndInv` is inductive, also for the restart. |
| `MCControllers.backoff.cfg` | 2 Workloads, quota 1, count 1, no AdmissionChecks, patch failures, WaitForPodsReady with `backoffLimitCount = 1` (`BackoffLimit <- OneBackoff`), `SYMMETRY` | 474,043 | No error: the safety properties, `BackoffBlocksReservation`, `RequeueCountBounded`, `IndInv`, `ContractSpec` and `DeactivationTargetKept`. |
| `MCControllers.backoff-liveness.cfg` | the same, no patch failures, no symmetry | 947,812 | No error: `BackoffEndsIfFair`, `InadmissibleRetriedIfSchedulerFair` and `CacheReleasesQuotaIfFair`. |
| `MCControllers.backoff-liveness-contract.cfg` | the same | 947,812 | No error: the liveness properties of the contract. With the six properties in one configuration, the run took 15 min 49 s in CI. |
| `MCControllers.inductive-backoff.cfg` | 1 Workload, quota 1, count 1, no AdmissionChecks, patch failures, `backoffLimitCount = 1` | 32,796 | No error: `IndInv` is inductive. |
| 26 broken configurations | 1 or 2 Workloads, quota 1 or 2 | small to about 290,000 | Each fails on its own property, as expected. 3 of them remove one lemma of `IndInv`. |
| 22 witness configurations | 1 or 2 Workloads, quota 1 or 2 | small to about 40,000 | Each scenario is reachable, as expected. |
| 22 finding configurations | 1 or 2 Workloads, quota 1 or 2 | small to about 1,500,000 | Each open finding breaks its rule, as expected. `finding-requeue-after-lq-stop` is a liveness check: 1,463,433 states, 8 min 4 s. |

`ElasticJob` (all open findings turned off in the correct configurations):

| Configuration | Bounds | Distinct states | Result |
|---|---|---|---|
| `MCElasticJob.small.cfg` | one elastic Job with 2 slots, quota 2, counts 1..2, no AdmissionChecks, no patch failures, 1 change of `parallelism`; the runs of at most 20 states (`CONSTRAINT ShortRun`, one TLC worker, so that the count is the same in each run) | 275,121 | No error: the refinement `ContractSpec`, 11 invariants (also `CacheCoversJobs` and `ContractSliceChainSound`), 4 step properties of the contract, and the step properties `FinishTargetsReplaced` and `UngateWithinGrant`. |
| `MCElasticJob.checks.cfg` | the same, with AdmissionChecks | 207,519 | No error. |
| `MCElasticJob.start1.cfg` (long) | the same as `MCElasticJob.small.cfg`, all runs, `parallelism` 1 at the start, at most one inactive slot (`CONSTRAINT AtMostOneInactive`) | 2,046,690 | No error. 7 min 16 s on a fast runner, about 13 minutes on a slow runner. |
| `MCElasticJob.start2.cfg` | the same as `MCElasticJob.small.cfg`, all runs, `parallelism` 2 at the start | 14,548 | No error. |
| `MCElasticJob.progress.cfg` | the same, no disruptions (`ElasticProgressSpec`) | 858 | No error: `ContractJobCompletionFreesQuota`, `ContractProgress` and no deadlock. |
| `MCElasticJob.errors-start1.cfg` | the same as `MCElasticJob.start1.cfg`, with patch failures and 2 changes of `parallelism`, no deactivation by the user (`CONSTRAINT AllActive`) | 146,925 | No error (1 min 1 s in CI run 51653410181). Before the fix of `KeptAdmission` (2026-12-24), it broke `ContractRunOnlyWithinAdmission` at depth 31: a preemption evicts the old slot, and Kueue finishes it while its Pods run. Upstream intends this order (PR #15661), so the contract changed (`docs/check-performance.md`, step 11). |
| `MCElasticJob.errors-start2.cfg` | the same, `parallelism` 2 at the start | 46,707 | No error. |
| `MCElasticJob.partial-start1.cfg` (long) | the partial scale-up (`PartialScaleUp = TRUE`): the elastic Job with 2 slots and the Workload `a` of another Job (count 1), quota 2, counts 1..2, 1 change of `parallelism`, `parallelism` 1 at the start, no deactivation by the user (`CONSTRAINT AllActive`) | 724,967 | No error: the same properties as `MCElasticJob.small.cfg`. 7 min 12 s in CI run 51660130419. |
| `MCElasticJob.partial-start2.cfg` | the same, `parallelism` 2 at the start | 33,596 | No error. |
| `MCElasticJob.inductive.cfg` | the bounds of `MCElasticJob.small.cfg` with patch failures; the start states are all states with one created slot that satisfy `ElasticIndInv`, and the first slot has no reservation (`IndInitPending`) | 124,374 (the start states and one step) | No error: each step from these states keeps `ElasticIndInv` (model limit 8). |
| `MCElasticJob.inductive-reserved.cfg` | the same, and the first slot has a reservation (`IndInitReserved`) | 83,734 | No error. |
| `MCElasticJob.converge.cfg` | the bounds of `MCElasticJob.progress.cfg`, 2 changes of `parallelism`, `ElasticRunSpec` (no disruptions, and the Job does not have to complete) | 4,368 | No error: `SlicesConverge` and `ReplacementResolves`. |
| `MCElasticJob.liveness-start2.cfg` | the bounds of `MCElasticJob.start2.cfg` with patch failures, all disruptions, `ElasticStart2Spec` with the fairness of each property (`ElasticReleaseFairness`) | 14,548 | No error: `ElasticEvictionCompletesIfFair`, `ElasticJobCompletionFreesQuotaIfFair`, `ElasticDeactivationFreesQuotaIfFair`. |
| `MCElasticJob.liveness-start1.cfg` | the same, `parallelism` 1 at the start (the scale-up), no deactivation by the user (`CONSTRAINT AllActive`) | 32,381 | No error. |
| 7 broken configurations | the bounds of `MCElasticJob.small.cfg`, `MCElasticJob.converge.cfg`, `MCElasticJob.liveness-start2.cfg` or `MCElasticJob.inductive-reserved.cfg` | about 300 to 240,000 | Each one fails on its property (`CacheCoversJobs`, `FinishTargetsReplaced`, `UngateWithinGrant`, `SlicesConverge`, `ReplacementResolves`, `ElasticEvictionCompletesIfFair`, `ElasticIndInv`), as expected. |
| 8 witness configurations | the bounds of `MCElasticJob.small.cfg`, 3 Pods for `witness-scale-down-replacement`, the bounds of `MCElasticJob.errors-start1.cfg` for `witness-take-over-evicted`, or the bounds of `MCElasticJob.partial-start1.cfg` for `witness-partial-scale-up` and `witness-probe-admitted` | 4 to 110,000 | Each scenario is reachable, as expected. `witness-partial-scale-up` shows a slot that the scheduler admits with fewer Pods. `witness-rejected-resize` shows a scale-down that the API server rejects. `witness-run-above-replaced` shows Pods that run above the admission of the replaced slot after a scale-up. |
| 8 finding configurations | the same, with 2 changes of `parallelism`, AdmissionChecks for E7 and E8, `ElasticProgressSpec` for E6, or the partial scale-up with quota 3 and counts 1..3 for E9 | about 650 to 570,000 | Each open finding breaks its rule, as expected. |

`Scheduler` (open finding S1 turned off in the correct configurations;
`docs/scheduler.md` explains the setups):

| Configuration | Bounds | Distinct states | Result |
|---|---|---|---|
| `MCScheduler.cfg` | `SetupFlat`: 2 ClusterQueues in a Cohort, 2 flavors, 3 Workloads, counts 1..2, evictions | 6,620 | No error: `CohortQuotaSafety`, `BorrowingLimitSafety`, `LendingLimitSafety`, `GrantWithinBounds`, `CacheCoversReservations`, `IndInv`, the contract invariants, `ContractSpec` and 2 step properties. |
| `MCScheduler.three.cfg` | `SetupThree`: 3 ClusterQueues, 1 flavor, 4 Workloads | 40,900 | No error. |
| `MCScheduler.tree.cfg` | `SetupTree`: a hierarchical Cohort | 2,720 | No error. |
| `MCScheduler.policies.cfg` | `SetupPolicies`: 2 ClusterQueues in a Cohort, 1 flavor, 3 Workloads, `LowerOrNewerEqualPriority` and a `maxPriorityThreshold` | 1,175 | No error. |
| `MCScheduler.resources.cfg` | `SetupRes`: 2 resources (cpu and memory), 2 ClusterQueues in a Cohort, 1 flavor, 3 Workloads with different dominant resources | 2,720 | No error. |
| `MCScheduler.inductive-resources.cfg` | `SetupRes` with 2 Workloads | 3,828 start states | No error: `IndInv` is inductive. |
| `MCScheduler.progress.cfg` | `SetupFlat`, no evictions, `FairSpec` | 424 | No error: `ContractProgress`. |
| `MCScheduler.inductive.cfg` | `SetupFlat` with 2 Workloads | 5,368 start states | No error: `IndInv` is inductive. |
| 6 broken configurations | `SetupFlat` or `SetupRes` | 2 to 34,549 | Each fails on its own property, as expected. 1 of them removes one lemma of `IndInv`. |
| 12 witness configurations | `SetupFlat`, `SetupTree`, `SetupPolicies`, `SetupRes` or `SetupResLend` | 2 to 49 | Each scenario is reachable, as expected. |
| 1 finding configuration | `SetupThree` | 12 | S1 breaks `CohortQuotaSafety`, as expected. |

`ConcurrentAdmission` (all open findings turned off in the correct
configurations; flavors `f1` and `f2` with quota 1 each, count 1):

| Configuration | Bounds | Distinct states | Result |
|---|---|---|---|
| `MCConcurrentAdmission.cfg` | 1 Parent, `TryPreferredFlavors`, no AdmissionChecks | 3,700 | No error: `FlavorQuotaSafety`, `FlavorCapacitySafety`, `RunsOnChargedVariant`, `AtMostOneAdmittedVariant`, `CAConsistent`, `IndInv`, the contract invariants, `ContractSpec` and 5 step properties. |
| `MCConcurrentAdmission.checks.cfg` | the same, with AdmissionChecks | 6,948 | No error. |
| `MCConcurrentAdmission.retain.cfg` | the same, with `RetainFirstAdmission` | 6,948 | No error. |
| `MCConcurrentAdmission.two-short.cfg` | 2 Parents, no AdmissionChecks, `SYMMETRY`; the runs of at most 16 states (`CONSTRAINT ShortRun`) | 477,192 | No error. |
| `MCConcurrentAdmission.two.cfg` (long) | the same, all runs | 4,862,978 | No error. 10 min 7 s on a slow runner. |
| `MCConcurrentAdmission.liveness.cfg` | 1 Parent, with AdmissionChecks, `FairSpec` | 6,948 | No error: 3 liveness properties of Concurrent Admission and 3 of the contract. |
| `MCConcurrentAdmission.progress.cfg` | 2 Parents, with AdmissionChecks, no disruptions | 9,327 | No error: `Progress`, `ContractJobCompletionFreesQuota` and no deadlock. |
| `MCConcurrentAdmission.inductive.cfg` | 1 Parent, with AdmissionChecks | 51,688 start states | No error: `IndInv` is inductive. |
| 9 broken configurations | 1 or 2 Parents | 36 to 197,767 | Each fails on its own property, as expected. 1 of them removes one lemma of `IndInv`. |
| 6 witness configurations | 1 or 2 Parents | 34 to 618 | Each scenario is reachable, as expected. |
| 5 finding configurations | 1 or 2 Parents | 47 to 1,482 | Each open finding breaks its rule, as expected. |

`Preemption` (open findings S1, P1, P2 and P3 turned off in the correct
configurations; `docs/preemption.md` explains the bounds):

| Configuration | Bounds | Distinct states | Result |
|---|---|---|---|
| `MCPreemption.cfg` | 1 ClusterQueue, 3 Workloads with 3 priorities, counts 1..2 | 15,584 | No error: `ContractSpec`, the contract invariants, `IndInv`, `PreemptsPerPolicy`, `PreemptionsStop`, `ContractEvictionCompletesIfFair`. |
| `MCPreemption.cohort.cfg`, `MCPreemption.cohort-any.cfg` | 2 ClusterQueues in a Cohort, 3 Workloads, two sets of policies | 9,820 and 7,350 | No error. |
| `MCPreemption.three.cfg` | 3 ClusterQueues, 4 Workloads, counts 1..3 | 1,400,360 | No error: the safety properties and `ContractSpec`. |
| `MCPreemption.inductive.cfg` | 2 ClusterQueues, 2 Workloads | 440,760 | No error: `IndInv` is inductive. |
| `MCPreemption.partial.cfg`, `MCPreemption.partial-cohort.cfg`, `MCPreemption.partial-three.cfg` | partial preemption (gate on) of the elastic Workload "w1": 1 ClusterQueue, a Cohort of 2, or counts 1..3 | 17,386, 10,504 and 63,562 | No error: also `RetainedWithinFloor` and `PartialPreemptionCompletesIfFair`. |
| `MCPreemption.partial-gate-off.cfg` | the same as `MCPreemption.partial.cfg`, gate off | 15,584 | No error: the same states as `MCPreemption.cfg`. |
| `MCPreemption.inductive-partial.cfg` | the inductive check with the gate on | 3,527,240 | No error: `IndInv` is inductive. |
| `MCPreemption.partial-retry.cfg` | partial preemption, 1 ClusterQueue (nominal quota 3), 4 Workloads, the release of a shrink requeues (P3 off) | 7,384 | No error: also `InadmissibleRetriedIfFair`. |
| `MCPreemption.fair.cfg`, `MCPreemption.fair-weights.cfg`, `MCPreemption.fair-zero-weight.cfg` | Fair Sharing, 2 ClusterQueues (nominal quota 1 each), 3 Workloads, the weights 1, 2 and 1, or 0 and 1, the default strategies | 7,308, 7,246 and 7,259 | No error: the properties of `MCPreemption.cfg` without `PreemptionsStop` (P1), and `FairTargetsJustified`. |
| `MCPreemption.fair-lender.cfg`, `MCPreemption.fair-lender-final.cfg` | Fair Sharing, "c" lends 4 to "a" and "b", 3 Workloads, counts 1..3, the default strategies or `LessThanOrEqualToFinalShare` only | 40,332 and 33,408 | No error. The second also checks `PreemptionsStop`. |
| `MCPreemption.fair-three.cfg` | Fair Sharing, the bounds of `MCPreemption.three.cfg` with counts 1..2 | 223,669 | No error: the safety properties, `ContractSpec`, `PreemptsPerPolicy`, `FairTargetsJustified`. |
| `MCPreemption.inductive-fair.cfg` | the inductive check with Fair Sharing | 440,760 | No error: `IndInv` is inductive. |
| `MCPreemption.priority.cfg`, `MCPreemption.priority-cohort.cfg`, `MCPreemption.priority-cohort-any.cfg`, `MCPreemption.priority-partial.cfg`, `MCPreemption.priority-fair.cfg` | priority changes (at most 2, or 1 for partial and Fair Sharing) on the bounds of `MCPreemption.cfg`, the two Cohorts, `MCPreemption.partial.cfg` and `MCPreemption.fair-lender-final.cfg` | 1,228,617, 634,177, 411,531, 226,291 and 361,182 | No error. `MCPreemption.priority-cohort-any.cfg` does not check `PreemptionsStop` (P2). |
| `MCPreemption.strict.cfg`, `MCPreemption.strict-cohort.cfg` | StrictFIFO on the bounds of `MCPreemption.cfg` and `MCPreemption.cohort.cfg` | 12,068 and 8,000 | No error: also `StrictFIFOOrder`. |
| `MCPreemption.inductive-priority.cfg` | the inductive check with 1 priority change | 2,599,952 | No error: `IndInv` is inductive. |
| 12 broken configurations | 2 or 3 Workloads | 102 to 4,721,481 | Each fails on its own property, as expected. 2 of them remove one lemma of `IndInv`. |
| 19 witness configurations | 2 or 3 Workloads | 22 to 11,653 | Each scenario is reachable, as expected. |
| 4 finding configurations | the same as `MCPreemption.three.cfg`, the Fair Sharing lender, `MCPreemption.cohort-any.cfg` with fixed priorities, or `MCPreemption.partial-retry.cfg` without the override | 29,826, 40,332, 7,852 and 6,984 | S1 breaks `ContractQuotaSafety`, P1 and P2 break `PreemptionsStop`, and P3 breaks `InadmissibleRetriedIfFair`, as expected. |

`TAS` (all open findings turned off in the correct configurations;
`docs/tas.md` explains the topologies). The counts are from a CI run on
2026-12-24:

| Configuration | Bounds | Distinct states | Result |
|---|---|---|---|
| `MCTAS.cfg` | 2 Workloads, counts 1..2, a required rack request, 3 nodes in 2 racks with 1 Pod slot each, 1 node failure | 317,472 | No error: `AssignmentShape`, `NodeCapacitySafety`, `PodsWithinAssignment`, `NoStaleUnhealthyNode`, `IndInv`, the contract invariants, `ContractSpec`, `SpreadingKept` and 3 step properties of the contract. |
| `MCTAS.checks.cfg` | 2 nodes in 2 racks with 2 Pod slots each, count 1, with AdmissionChecks | 182,120 | No error. |
| `MCTAS.preferred.cfg` | a preferred rack request, 2 nodes in 2 blocks, counts 1..2 | 67,984 | No error. |
| `MCTAS.spreading.cfg` | `TASTopologySpreading` with the share 1/2 at the rack level, 2 nodes with 2 Pod slots, count 1 | 95,304 | No error. |
| `MCTAS.liveness.cfg` | 2 nodes, count 1, with AdmissionChecks | 64,656 | No error: `NodeFailureResolvesIfFair`. |
| `MCTAS.progress.cfg` | the bounds of `MCTAS.cfg`, no disruptions, no node failures | 672 | No error: `Progress` and no deadlock. |
| `MCTAS.inductive.cfg` | 2 Workloads on 1 node, count 1, with AdmissionChecks | 41,644 | No error: `IndInv` is inductive. |
| `MCTAS.inductive-replace.cfg` | 1 Workload on 2 nodes in 2 racks | 6,912 | No error: `IndInv` is inductive for the node replacement. |
| 6 broken configurations | 2 Workloads | 11 to 199,421 | Each fails on its own property, as expected. 1 of them removes one lemma of `IndInv`. |
| 3 witness configurations | 2 Workloads | 2 to 32,261 | Each scenario is reachable, as expected. |
| 3 finding configurations | 2 Workloads, with AdmissionChecks and 2 Pod slots for T1, 3 Pod slots for T3 | 2,758 to 83,898 | Each open finding breaks its rule, as expected. |

`PodGroup` (all open findings turned off in the correct configurations;
`docs/pod-group.md` explains the abstraction). The counts are from CI runs
on 2026-12-25 (the last one is 51747805892):

| Configuration | Bounds | Distinct states | Result |
|---|---|---|---|
| `MCPodGroup.cfg` | 2 groups of count 1, quota 1, up to 2 Pods for each group, Pod and Workload deletion | 444,354 | No error: `UngatedWithinCount`, `IndInv`, the contract invariants, `ContractSpec`, `UngateOnlyWhenAdmitted` and 4 step properties of the contract. |
| `MCPodGroup.two-0.cfg` | 2 groups of count 1, quota 2, up to 2 Pods for each group, Workload deletion (a part of the split by the start counts) | 694,431 | No error. 7 min 54 s on a slow runner. |
| `MCPodGroup.two-1.cfg` | the same, one group of count 1 and one group of count 2 | 437,242 | No error. |
| `MCPodGroup.two-2.cfg` | the same, 2 groups of count 2 | 153,940 | No error. |
| `MCPodGroup.group.cfg` | 1 group, counts 1..3, up to 4 Pods, with AdmissionChecks, Pod and Workload deletion | 81,155 | No error. |
| `MCPodGroup.liveness.cfg` | 1 group, counts 1..2, up to 3 Pods, Pod and Workload deletion | 12,152 | No error: `FinalizersReleased`, `WorkloadCreated` and the 4 liveness properties of the contract. |
| `MCPodGroup.progress.cfg` | 2 groups and 1 single Pod, counts 1..2, quota 2, up to 3 Pods, no disruptions | 86,592 | No error: `Progress` and no deadlock. |
| `MCPodGroup.single.cfg` | 2 single Pods, quota 1, with AdmissionChecks and Workload deletion | 23,352 | No error: `DeletedSingleNotRequeued`, `IndInv`, the contract invariants and `ContractSpec`. |
| `MCPodGroup.mixed.cfg` | 1 group and 1 single Pod, counts 1..2, quota 2, up to 2 Pods, Pod and Workload deletion | 491,536 | No error. |
| `MCPodGroup.single-liveness.cfg` | 2 single Pods, quota 1 | 264 | No error: `StoppedSingleFinishes`, `FinalizersReleased`, `WorkloadCreated` and the 4 liveness properties of the contract. |
| `MCPodGroup.inductive-single.cfg` | 1 single Pod, with AdmissionChecks | 1,206 | No error: `IndInv` is inductive. |
| `MCPodGroup.inductive.cfg` | 1 group, counts 1..2, up to 2 Pods, with AdmissionChecks | 15,158 | No error: `IndInv` is inductive. |
| `MCPodGroup.lag.cfg` | 1 group, counts 1..2, quota 2, up to 3 Pods, Pod deletion, the informer lag of the Pods (`PodLag`) | 132,810 | No error: `UngatedWithinCount`, `IndInv`, the contract invariants, `ContractSpec` and the step properties. |
| `MCPodGroup.lag-liveness.cfg` | 1 group of count 1, up to 2 Pods, Pod deletion, `PodLag` | 5,589 | No error: `FinalizersReleased`, `WorkloadCreated` and 3 liveness properties of the contract. |
| `MCPodGroup.fast.cfg` | 1 group with fast admission, counts 1..3, up to 4 Pods, with AdmissionChecks, Pod and Workload deletion | 84,887 | No error. |
| `MCPodGroup.fast-liveness.cfg` | 1 group with fast admission, counts 1..2, up to 3 Pods, Pod and Workload deletion | 12,498 | No error: `FinalizersReleased`, `WorkloadCreated` and the 4 liveness properties of the contract. |
| `MCPodGroup.inductive-fast.cfg` | 1 group with fast admission, counts 1..2, up to 2 Pods, with AdmissionChecks | 15,158 | No error: `IndInv` is inductive. |
| 8 broken configurations | 1 group or 2 single Pods | 2 to 15,803 | Each fails on its own property, as expected. 1 of them removes one lemma of `IndInv`. |
| 10 witness configurations | 1 group or 2 single Pods | 3 to 296 | Each scenario is reachable, as expected. |
| 3 finding configurations | 1 or 2 groups, or 2 single Pods, quota 1 | 26 to 3,411 | PG1 breaks `ContractCapacitySafety`, PG2 breaks `PodCapacitySafety`, and PG3 breaks `ContractSpec`, as expected. |

`MultiKueue` (open findings MK4 to MK7 turned off in the safety
configurations, MK1 has no override; each manager Job has an external
controller, `ExternalJobs <- [Lifecycle] ManagerJobs`; `docs/multikueue.md`). One manager
Workload `j1`, count 1, manager quota 1, and workers `wk1` and `wk2` with
quota for one Pod each, unless the table says else. The counts are from
CI runs on 2026-12-25:

| Configuration | Bounds | Distinct states | Result |
|---|---|---|---|
| `MCMultiKueue.cfg` | the AllAtOnce dispatcher, no lost worker | 4,866 | No error: `WorkerQuotaSafety`, `WorkerCapacitySafety`, `AtMostOneWorkerRuns`, `DoneJobNotRerun`, `MKConsistent`, `IndInv`, the contract invariants, `ContractSpec` and 4 step properties of the contract. |
| `MCMultiKueue.incremental.cfg` | the incremental dispatcher | 11,766 | No error. |
| `MCMultiKueue.disconnects.cfg` | a worker can lose its connection | 975,744 | No error, without `AtMostOneWorkerRuns` and `DoneJobNotRerun` (a lost worker breaks them by design). |
| `MCMultiKueue.two-short.cfg` | 2 Workloads, manager quota 2, runs of at most 18 states | 76,211 | No error. |
| `MCMultiKueue.inductive.cfg` | 1 worker, all states of `IndInv` | 6,208 | No error: `IndInv` is inductive. |
| `MCMultiKueue.progress.cfg`, `MCMultiKueue.progress-incremental.cfg` | no disruptions, code behavior of all findings | 113 and 128 | No error: `Progress` and no deadlock. |
| `MCMultiKueue.liveness.cfg` | `FairSpec`, code behavior of all findings, `OrphanBound` | 312,666 | No error: `RemoteCleanup`, `ContractEvictionCompletes`, `ContractJobCompletionFreesQuota`, `ContractDeactivationFreesQuota` (7 min 17 s). |
| `MCMultiKueue.liveness-disconnects.cfg` | the same, 1 worker that can lose its connection | 17,580 | No error: the same properties as `StableConnections => P`. |
| 6 broken configurations | 1 or 2 Workloads | 119 to 67,152 | Each fails on its own property, as expected. 1 of them removes one lemma of `IndInv`. |
| 8 witness configurations | 1 Workload | 8 to 26,250 | Each scenario is reachable, as expected. |
| 5 finding configurations | 1 Workload | 350 to 5,846 | Each open finding breaks its rule, as expected. |

The deep configuration `MCMultiKueue.liveness-disconnects-two.cfg` (two
workers that can lose their connection) runs only in the deep mode.

The three extensions (`WorkloadDeletion`, `CQDeletion`, `WaitForPodsReady`)
are off in all other configurations, so their results do not change. The
inductive checks use the default constants. With an extension on, a
liveness configuration at quota 2 and count 2 takes 10 to 24 minutes
(measured on 2026-12-24, all passed; see `docs/check-performance.md`), so
the liveness configurations of the extensions use quota 1 and count 1. All
configurations have the informer lag: the model cannot turn it off. Only
the two `watch` configurations and one witness keep older objects in the
informer (`WatchHistory = 1`); the others use `WatchHistory = 0`.

A pass covers only the model within these bounds. A claim about the Kueue
code needs separate evidence, for example a Go integration test.

### Open findings

`Controllers` models the code. In 21 cases, the code breaks the
contract or a model requirement. `docs/roadmap.md` explains each case. The
reports are local drafts in `findings/`. Each trace below is the one that
TLC reports (quota 2; quota 1 for the findings 15 to 21).

| # | Finding configuration | Trace (sequence of events) | Rule that fails |
|---|---|---|---|
| 1 | `finding-deactivation-frees-cache` | w1 gets a reservation. The user deactivates w1, and the event handler removes w1 from the cache while w1 keeps its reservation. The scheduler admits w2. | `QuotaSafety` |
| 2 | `finding-patch-reserves-inactive` | The scheduler assumes w1. The user deactivates w1, and the event handler handles it. The admission patch then reserves quota for the inactive w1. | `InactiveNeverReserved` |
| 3 | `finding-ambiguous-patch-error` | The admission patch of w1 commits, but the scheduler gets an error and removes w1 from the cache. The scheduler admits w2. | `QuotaSafety` |
| 3 | `finding-ambiguous-patch-nofit` | The same start. The Job of w1 starts. The scheduler pops the old pending copy of w1, it does not fit, and the NoFit write removes the reservation of w1. A Pod of w1 starts. | `RunOnlyWithinAdmission` |
| 4 | `finding-job-status-lag` | The Job of w1 runs. Kueue evicts w1. A Pod starts, but `status.active` is still 0. The job reconciler stops the Job and releases the quota while the Pod runs. | `RunOnlyWithinAdmission` |
| 5 | `finding-evict-in-flight` | The preemptor evicts the assumed w1 from its cache copy. The job reconciler releases the quota. The scheduler admits w2. The late admission patch of w1 reserves the quota again. | `QuotaSafety` |
| 6 | `finding-reactivation-during-patch` | The scheduler assumes w1. The user deactivates w1, and the event handler removes the assumed entry. The user reactivates w1. The patch of w1 commits, and the scheduler admits w2. | `QuotaSafety` |
| 7 | `finding-terminating-pods` | Kueue evicts w1 and stops its Job. A Pod terminates, and `status.active` is 0. Kueue releases the quota, admits w1 again, and two new Pods start while the old Pod terminates. | `PodCapacitySafety` (model requirement) |
| 8 | `finding-workload-deletion` | Kubernetes before 1.36 (`StopWaitsForPods = FALSE`). w1 runs 2 Pods. A user deletes w1. The job reconciler suspends the Job and removes the finalizer in the same reconcile, while the 2 Pods still run. The cache forgets w1, and the scheduler admits w2. A Pod of w2 starts. | `CapacitySafety` |
| 9 | `finding-cq-deletion` | The scheduler pops w1. A user deletes the ClusterQueue, and the reconciler removes the finalizer because the cache is empty. The cache accepts the assumed w1 into the terminating ClusterQueue, and the patch commits. | `NoReservationInDeletedCQ` (model rule) |
| 10 | `finding-stale-preemption` | w1 is admitted. A PodsReady timeout sets `DeactivationTarget`. The preemptor evicts w1 from its older copy, and the apply removes `DeactivationTarget` while w1 is active. | `DeactivationTargetKept` (model rule) |
| 11 | `finding-job-reads-stale-copy` | w1 is admitted. The preemptor evicts w1. Before the informer delivers the eviction, the job reconciler reads the older copy of w1 (admitted, not evicted) and starts the Job. | `ContractSpec` |
| 12 | `finding-preempt-finished` | w1 is admitted. Its Job cannot start, and Kueue finishes w1. Before the informer delivers the write, the preemptor evicts w1 from its older cache copy, and the apply removes `Finished`. | `ContractSpec` |
| 13 | `finding-preempt-drops-admitted` | w1 is reserved, and its AdmissionChecks become Ready. Kueue admits w1. Before the informer delivers the write, the preemptor evicts w1 from its older cache copy, and the apply removes `Admitted`. | `ContractSpec` |
| 14 | `finding-preempt-after-queue-stop` | w1 has a reservation, and its AdmissionChecks are not Ready. A user stops the LocalQueue, and the Workload reconciler removes the reservation of w1. Before the informer delivers the write, the preemptor evicts w1 from its older cache copy, and the apply writes the reservation again. | `ContractSpec` |
| 15 | `finding-nofit-restores-retry` | One tracked check. w1 is evicted, and the check controller sets `Retry`. Kueue releases the quota and requeues w1 at once. The scheduler pops the copy with `Retry` and does not nominate w1. The Workload reconciler sets the check to `Pending`. The status write of the scheduler sets it to `Retry` again. | `ContractSpec` |
| 16 | `finding-patch-restores-ready` | One tracked check. w1 has a reservation, and the check is `Ready`. A queue stop removes the reservation; the check stays `Ready`. The scheduler pops w1. The user deactivates w1, Kueue evicts it and sets the check to `Pending`, and the user reactivates w1. The admission patch writes `Ready` again and sets `Admitted`. | `ContractSpec` |
| 17 | `finding-retry-stays-inadmissible` | The start of finding 15. The scheduler puts w1 in the inadmissible list. The Workload reconciler sets the check to `Pending`. The event does not move w1 back, and w1 waits while the quota is free. | `InadmissibleRetried` |
| 18 | `finding-nofit-removes-target` | One tracked check. w1 is evicted, and the check controller sets `Rejected`. Kueue releases the quota. The Workload reconciler sets `DeactivationTarget`. Before the informer delivers it, the scheduler pops the older copy, does not nominate w1, and its status write removes `DeactivationTarget`. | `DeactivationTargetKept` (model rule) |
| 19 | `finding-requeue-after-lq-stop` | Two LocalQueues: w1 uses lq1, w2 uses lq2. Quota 1. w1 is admitted. w2 does not fit and goes to the inadmissible list. A user stops lq1, and the queue manager removes lq1. w1 finishes. The event handler asks for a requeue, but the queue manager finds no LocalQueue for w1 and moves nothing. w2 waits while the quota is free. | `InadmissibleRetried` |
| 20 | `finding-takeover-lag` | The admission patch of w1 commits. The leader stops before the informer of the follower delivers the write. The follower takes the lease, and its scheduler starts at once: its cache does not charge w1. The scheduler admits w2. | `QuotaSafety` |
| 21 | `finding-late-patch-after-restart` | The scheduler assumes w1 and sends the admission patch. The manager restarts, and the new cache charges nothing. The new scheduler admits w2. The old patch of w1 then commits without a quota check. | `QuotaSafety` |

The override of finding 6 has two parts: `DropFromCacheKeepAssumed` and
`RequeueOnPatchFailAlways`. A fix that keeps the assumed entry must also
requeue the inadmissible Workloads when a failed patch removes the entry.
`MCControllers.broken-patch-fail-no-requeue.cfg` shows the wait without
the second part.

Findings 8, 9 and 10 also have envtest traces on a real kube-apiserver, in
a local test that is not upstream. The reports in `findings/` give the
details.

### Open findings of `ElasticJob`

`ElasticJob` models the code of the elastic jobs. In 8 cases, the code
breaks the contract or a model requirement. The header of
`tla-plus/ElasticJob/ElasticJob.tla` explains each case. The reports are
local drafts in `findings/`. Each trace uses the slots s1 and s2 of one
Job, with quota 2. The trace of E9 also uses the Workload a of another
Job, with quota 3.

| # | Finding configuration | Trace (sequence of events) | Rule that fails |
|---|---|---|---|
| E1 | `finding-ungate-suspended` | s1 is admitted, and the Job runs. s2 replaces s1. The preemptor evicts s1, and the scheduler assumes s2. The job reconciler suspends the Job. The patch of s2 commits, and the ungater removes the gate of a new Pod, because it does not check if the Job is suspended. | `ContractSpec` |
| E2 | `finding-finished-slot-revived` | s2 replaces s1. Kueue evicts s1, and the scheduler pops s1 again. The job reconciler finishes s1 (`normalizeActiveSlices`). The loose admission patch from the older copy of s1 removes `Finished`, and s1 has a reservation again. The NoFit write has the same problem. | `ContractSpec` |
| E3 | `finding-late-finish-replaced` | s2 replaces s1, and its admission patch commits. The preemptor evicts s2, and the job reconciler finishes s2. The user scales back, and the Job starts on s1. Then the goroutine of the admission finishes s1. The Job runs with no admitted slot. | `ContractRunOnlyWhenAdmitted` |
| E4 | `finding-ungate-stale-copy` | s1 is admitted. The preemptor evicts s1. Before the informer delivers the eviction, the ungater reads the older copy of s1 and removes the gate of a new Pod. | `ContractSpec` |
| E6 | `finding-done-job-keeps-slot` | s1 is admitted with an admission below its count, and the job reconciler creates s2 to replace it. The Job runs on s1 and completes. The job reconciler finishes s2, the slot that `EnsureWorkloadSlices` returns. Then it returns no slot, so it finishes nothing, and s1 keeps its quota for good. | `ContractJobCompletionFreesQuota` |
| E7 | `finding-unreserve-new-slot` | s1 is admitted, and the Job runs one Pod. s2 replaces s1 and gets a reservation, but its AdmissionChecks are not Ready. Kueue finishes s1 (finding E8). A user stops the LocalQueue, and the Workload reconciler removes the reservation of s2. The Pod still runs with no charged slot. | `ContractRunOnlyWithinAdmission` |
| E8 | `finding-finish-before-checks` | s1 is admitted, and the Job runs. The user scales the Job up, and the job reconciler creates s2 to replace s1. The admission patch of s2 reserves quota, but the AdmissionChecks of s2 are not Ready. The goroutine of the admission finishes s1. The Job runs, and no slot with a charge is admitted or evicted. The rule for elastic jobs is open upstream (https://github.com/kubernetes-sigs/kueue/issues/9015). | `ContractRunOnlyWhenAdmitted` |
| E9 | `finding-partial-floor-capped` | The gate of the partial scale-up is on. s1 is admitted with 3 Pods, and the ungater ungates 3 Pods. The user scales the Job down to 1, and the job reconciler changes the count of s1 in place: s1 now charges 1 unit, and 3 Pods still run. The scheduler assumes a (1 unit). The user scales the Job up to 3 before the Job controller deletes the 2 extra Pods. s2 (count 3, `minCount` 1) does not fit. The reducer floor is the granted count of s1, capped at its count: 1. The scheduler admits s2 with 2 Pods and finishes s1. 3 Pods run, and the Job has an admitted count of 2. | `ContractRunOnlyWithinAdmission` |

E5 is not a finding: a scale-down frees the quota at once, before the Job
controller deletes the extra Pods. This is the intent upstream (KEP-77,
Story 1; https://github.com/kubernetes-sigs/kueue/pull/6395). The contract
allows it: `CapacitySafety` adds the freed quota (`ScaleDownFreed`), and
`RunOnlyWithinAdmission` bounds the running Pods by the admitted count,
not by the charge. `MCLifecycle.witness-scale-down-overcommit.cfg` shows
that another Workload can use the freed quota while the extra Pods run.

### Open findings of `Scheduler` and `Preemption`

`Scheduler` models the quota decision of the scheduler. In 1 case, the
code breaks a rule. The header of `tla-plus/Scheduler/Scheduler.tla`
explains it. `Preemption` models the same fit check, so it has the same
finding S1 (header of `tla-plus/Preemption/Preemption.tla`). The reports
are local drafts in `findings/`. They have one root cause and need one
upstream issue. `Preemption` also has P1, a Fair Sharing loop. P1 is the
open upstream issue #21486, so it needs no new issue. `Preemption` also
has P2, a loop of the classical reclaim with the policy `Any`, and P3:
the release of a partial preemption frees quota, but the inadmissible
Workloads stay in the inadmissible list. Their reports are local drafts in
`findings/`.

| # | Finding configuration | Trace (sequence of events) | Rule that fails |
|---|---|---|---|
| S1 | `finding-fit-after-other-preemptions` | The Cohort has 4 units. The scheduler admits x (2) in cqA. In one cycle, e1 (1, cqA) preempts x and books 1. The fit checks of e0 (1, cqB) and e2 (2, cqC) remove x, so both fit, and the scheduler admits both. The cache charges 5 units while x still holds its quota. A Go unit test at the pinned ref gives the same result. | `CohortQuotaSafety` |
| S1 | `Preemption`: `finding-fit-uses-preempted-quota` | The same code behavior, for a reclaim in the Cohort. The Cohort has 4 units. w2 (3, cqA) borrows. In one cycle, w3 (1, cqB) fits, w4 (2, cqC) reclaims w2 and books 2, and w1 (1, cqA) fits in the snapshot without w2. The Cohort charges 5 units while w2 still holds its quota. | `ContractQuotaSafety` |
| P1 | `Preemption`: `finding-fair-share-loop` | Fair Sharing, the default strategies. "c" lends 4. w1 (2, priority 1) in a preempts w3 (3, priority 3) in b by `LessThanInitialShare` (500 < 750). w2 (3, priority 2) preempts w1 in a by priority. In the next cycle, w3 goes before w2 by priority and gets the quota. Then w1 preempts w3 again. This is the open upstream issue #21486 (setup 2). | `PreemptionsStop` |
| P2 | `Preemption`: `finding-reclaim-any-loop` | Classical preemption, `reclaimWithinCohort: Any`, `withinClusterQueue: LowerPriority`, no borrowing. w1 (1, priority 0) and w3 (2, priority 3) are in a, w2 (2, priority 4) is in b and borrows 1 from a. w1 fits in the nominal quota of a and preempts w2 by `Any`. w3 preempts w1 in a by priority and borrows 1. w2 goes before w3 by priority and takes the freed quota. w3 has no targets and goes to the inadmissible list, and w1 preempts w2 again. Each release sends the inadmissible Workload back to the heap. | `PreemptionsStop` |
| P3 | `Preemption`: `finding-shrink-stays-inadmissible` | Partial preemption on. One ClusterQueue with a nominal quota of 3. w1 (elastic, 2, priority 1) and w2 (1, priority 2) are admitted. w3 (1, priority 0) has no candidates and goes to the inadmissible list. w4 (1, priority 4) shrinks w1 to 1. w2 finishes, the requeue worker moves w3 back, w4 gets the freed quota, and w3 goes to the inadmissible list again. The ungater lowers the admission of w1 to 1. The quota is free, but no event moves w3 back. | `InadmissibleRetriedIfFair` |

### Open findings of `ConcurrentAdmission`

`ConcurrentAdmission` models the variant controller. In 5 cases, the code
breaks the contract or a rule of the spec. The header of
`tla-plus/ConcurrentAdmission/ConcurrentAdmission.tla` explains each case.
The reports are local drafts in `findings/`. Each trace uses the Parent
p1 and the flavors f1 (preferred) and f2.

| # | Finding configuration | Trace (sequence of events) | Rule that fails |
|---|---|---|---|
| CA1 | `finding-copy-to-inactive` | The Variant of f1 is admitted. The user deactivates p1. The variant controller deactivates the Variant, but it is still `Admitted`, so `syncAdmissionStatus` copies its admission to the inactive p1. The job reconciler can start the Job. | `ContractSpec` |
| CA2 | `finding-deactivation-frees-variant` | The Variant of p1 has a reservation on f1. The user deactivates p1, and the variant controller deactivates the Variant. The cache drops it at once, and the scheduler reserves f1 for the Variant of p2. The same root cause as finding 1 of `Controllers`. | `FlavorQuotaSafety` |
| CA3 | `finding-get-clears-running` | The Job of p1 runs on f1. The user deactivates p1. The variant controller deactivates the Variant, and the Workload reconciler evicts it. The Get in `deactivateVariant` sees the eviction and releases the reservation, while the Job still runs. | `RunsOnChargedVariant` |
| CA4 | `finding-two-admitted` | With AdmissionChecks, both Variants get a reservation, because the scheduler examines only the `Admitted` siblings. The checks of both become `Ready`, and the Workload reconciler admits both. | `AtMostOneAdmittedVariant` (KEP-8691) |
| CA5 | `finding-evict-for-other-variant` | With AdmissionChecks, both Variants get a reservation. The Variant of f1 is admitted, and p1 runs on f1. The Variant of f2 is evicted. `syncVariantEvictionStatus` evicts p1, because p1 has a reservation. | `NoNeedlessParentEviction` |

### Open findings of `TAS`

`TAS` models Topology-Aware Scheduling. In 3 cases, the code breaks a
rule of the spec. The header of `tla-plus/TAS/TAS.tla` explains each
case. The reports are local drafts in `findings/`. Each trace uses the
Workloads w1 and w2 and the nodes n1 to n3.

| # | Finding configuration | Trace (sequence of events) | Rule that fails |
|---|---|---|---|
| T1 | `finding-stale-unhealthy-node` | With AdmissionChecks, w1 runs its Pod on n1 and is evicted. The Pod terminates on n1, and Kueue releases the quota. The scheduler reserves n1 for w1 again, and w1 waits for its checks. n1 becomes NotReady. The node controller finds w1 through the terminating Pod and adds n1 to `status.unhealthyNodes`. A user stops the queue, and `markUnadmitted` removes the reservation but keeps the entry. The next reservation clears it. | `NoStaleUnhealthyNode` |
| T2 | `finding-late-pod-binds` | The ungater sends the Pod of w1 to n2. n2 becomes NotReady, and the node controller adds n2 to `status.unhealthyNodes` before it fails the pending Pod. The second pass moves the assignment to n1. n2 is Ready again, and kube-scheduler binds the Pod to n2, outside the assignment. | `PodsWithinAssignment` |
| T3 | `finding-covers-extra-pods` | Each node has 3 Pod slots. w1 runs 2 Pods on n3 and is evicted. The Pods terminate, and Kueue releases the quota. The scheduler admits w1 again with 1 Pod on n1 and 1 Pod on n3 (the model allows each placement that fits; the real algorithm splits the Pods only when no node fits all of them). The reservation covers both terminating Pods on n3, so the TAS cache charges 1 slot for them. The scheduler admits w2 with 2 Pods on n3: the node needs 4 slots. | `NodeCapacitySafety` |

### Open findings of `PodGroup`

`PodGroup` models the plain Pod group integration and single Pods. In 3
cases, the code breaks a rule of the spec. The header of
`tla-plus/PodGroup/PodGroup.tla` explains them. The reports are local
drafts in `findings/`.

| # | Finding configuration | Trace (sequence of events) | Rule that fails |
|---|---|---|---|
| PG1 | `finding-workload-deletion` | The Pod of g1 runs. The user deletes the Workload of g1. The job reconciler deletes the Pod, removes its finalizer, and removes the finalizer of the Workload in the same reconcile. The quota is free while the Pod still runs. The scheduler admits g2, and its Pod runs too. The same root cause as finding 8, but Kubernetes does not block it for Pods. | `ContractCapacitySafety` (model requirement) |
| PG2 | `finding-single-terminating` | The single Pod of s1 runs. The scheduler evicts s1. In one reconcile, the job reconciler deletes the Pod and releases the quota, because `Pod.IsActive` is always false for a single Pod. The scheduler admits s2, and its Pod runs while the deleted Pod of s1 still runs. The same class as finding 7. | `PodCapacitySafety` (model requirement) |
| PG3 | `finding-stale-release` | The job reconciler ungates the Pod of g1. The scheduler evicts g1 before the informer delivers the ungate, so the list of `Pod.Load` has the Pod as gated. `Pod.Stop` skips the Pod, `Pod.IsActive` is false, and the job reconciler releases the quota. The ungated Pod can run without quota. The same class as finding 4. | `ContractSpec` |

### Open findings of `MultiKueue`

`MultiKueue` models the MultiKueue AdmissionCheck controller with the
`batch/v1` Job adapter. In 5 cases, the code breaks the contract or a
rule of the spec. The header of `tla-plus/MultiKueue/MultiKueue.tla`
explains each case, and `docs/multikueue.md` lists the overrides. The
reports are local drafts in `findings/`. Each trace uses the manager
Workload j1 and the workers wk1 and wk2, each with quota for one Pod.

| # | Finding configuration | Trace (sequence of events) | Rule that fails |
|---|---|---|---|
| MK1 | `finding-release-before-remote-stops` | wk1 admits its copy, and the controller creates the remote Job. Kueue evicts j1. The manager Job is suspended with `status.active` 0, so the job reconciler releases the quota. Then wk1 starts the remote Job. | `RemoteRunsOnlyWhileCharged` (only this configuration checks it) |
| MK4 | `finding-orphan-pods` | The remote Job runs a Pod. A user deactivates j1, and branch 5 deletes the remote Job with background propagation. The user activates j1 before the delete of the remote Workload. `SyncJob` creates a new remote Job, and wk1 runs 2 Pods. | `WorkerCapacitySafety` |
| MK5 | `finding-finish-from-stale-remote` | After the release of MK1, the remote Job runs and completes, and wk1 finishes its copy. Branch 2 deletes the remote Job, but not yet the remote Workload. j1 gets the quota again. Branch 3 creates a new remote Job and finishes j1, while the manager Job never ran. | `ContractSpec` |
| MK6 | `finding-done-job-rerun` | The remote Job completes, and the manager Job gets `Complete`. Before j1 finishes, a user deactivates j1, and branch 5 deletes the done remote Job. The user activates j1, and `SyncJob` creates a new remote Job from the done manager Job. | `DoneJobNotRerun` |
| MK7 | `finding-sync-creates-on-evicted` | wk1 runs a remote Job for the evicted j1. wk2 admits and evicts its copy. Branch 4 calls `SyncJob` on wk2 and creates a remote Job there. wk2 admits its copy again, and both workers run the Job. | `AtMostOneWorkerRuns` |

MK2 and MK3 were gaps of the contract, not findings: `SyncJob` copies
the terminal condition while `status.active` of the manager Job is 0, and
it raises `status.active` of a suspended manager Job. This is the design
of MultiKueue (the manager Job has `spec.managedBy`). `Lifecycle` allows
both for a Job with an external controller (`ExternalJobs`,
`PodMayStart`, `CanComplete`).
The traces of MK4, MK5 and MK6 use two reconciles for the two delete
calls of `removeRemoteObjects` (for example, after an API error). MK4 and
MK6 also have longer traces without it (see the reports). MK5 needs it. A lost worker that keeps its Pods is not a
finding: `witness-lost-worker` shows it.

## What the models represent

- **Kueue ref:** `kubernetes-sigs/kueue` at
  [`e79c27d20973ccf21853e6f220e5789a8e42dab4`](https://github.com/kubernetes-sigs/kueue/tree/e79c27d20973ccf21853e6f220e5789a8e42dab4)
  (`main`, 2026-12-23).
- **Feature gates:** the defaults of that ref. `ElasticJobsViaWorkloadSlices`
  is Beta and on. All other `ElasticJobsViaWorkloadSlices*` gates are off.
  `ElasticJob` (the spec) checks
  `ElasticJobsViaWorkloadSlicesWithPartialReplicaScaleUp` (Alpha) in both
  states with the constant `PartialScaleUp`. Only the `partial-*`, the
  E9 finding and three witness configurations set it on.
  `ConcurrentAdmission` is Alpha and off by default. `ConcurrentAdmission`
  (the spec) models it on, because the subsystem exists only with the gate.
  `TopologyAwareScheduling` and the TAS gates of the node replacement and
  the residual Pods are Beta and on. `TAS` (the spec) models
  `TASTopologySpreading` (Alpha, off) as a constant. `docs/tas.md` lists
  the TAS gates in and out of the model.
- **Configuration:** one ClusterQueue, one ResourceFlavor, one resource, no
  Cohort, no TAS, no MultiKueue. Only `Lifecycle` changes the nominal
  quota (`QuotaValues`); the other specs keep it constant. `MultiKueue` has a manager and two
  workers, each with its own ClusterQueue (`docs/multikueue.md`). `TAS` has one TAS ResourceFlavor with
  racks, blocks and nodes (`docs/tas.md`). `Scheduler` has Cohorts and more than one
  ResourceFlavor (`docs/scheduler.md`). `ConcurrentAdmission` has two
  ResourceFlavors (`docs/concurrent-admission.md`). The AdmissionChecks
  are abstract: a check can become Ready, cause an eviction, or cause a
  deactivation. One Pod uses one unit of quota. Each Workload has one
  PodSet and its own batch/v1 Job. In `PodGroup`, each Workload belongs
  to a group of plain Pods (`docs/pod-group.md`).

Each step of `Controllers` has `@code` or `@env` fields, and each group of
variables has `@writes` fields (`docs/annotations.md`). `make lint` checks
the fields against the pinned ref. Each property has an `Origin:` comment.
Before you move the ref, run `make drift HEAD=<new ref>` and examine each
step in the report. The nightly drift job moves the ref to Kueue `main` by
itself if the report has no HIGH item, no default of a feature gate
changed, and the checks pass (`docs/drift-detection.md`, "The automatic
bump of the pin"). To move the ref by hand, run
`hack/bump-pin.sh <new ref>`.

## Layout

The layout follows the MongoDB TLA+ specs: one folder for each subsystem,
and a separate module for model checking. The folders follow the
subsystems, not the features or the PRs: a change of a subsystem goes into
the spec of that subsystem.

```text
tla-plus/                       TLA+ models.
  KueueUtils.tla                Shared modules: generic operators for all specs.
  PreemptionTargets.tla         The classical preemption target search (Preemption and Scheduler use it).
  <Subsystem>/                  One folder for each subsystem, for example Lifecycle/ or ElasticJob/.
    <Spec>.tla                  The protocol and its properties, with @code and Origin: comments.
    MC<Spec>.tla                For TLC only: contract overrides, broken variants, witnesses, the inductive start.
    MC<Spec>.cfg                A correct configuration. More: MC<Spec>.<name>.cfg.
    MC<Spec>.inductive.cfg      The inductive check.
    MC<Spec>.broken-<name>.cfg  A broken configuration: TLC must find a violation.
    MC<Spec>.witness-<name>.cfg A witness: TLC must find a trace to the scenario.
    MC<Spec>.finding-<name>.cfg An open finding: the code behavior breaks the contract.
gobra/                          Later: Gobra proofs of selected Go code.
docs/roadmap.md                 Levels, properties, scenarios and open questions.
docs/scheduler.md               The Scheduler subsystem: scope, abstraction, properties, finding S1.
docs/concurrent-admission.md    The ConcurrentAdmission subsystem: abstraction, mapping to the code, limits.
docs/preemption.md              The Preemption subsystem: the target search, properties, limits.
docs/tas.md                     The TAS subsystem: abstraction, mapping to the code, gates, limits.
docs/pod-group.md               The PodGroup subsystem: abstraction, mapping to the code, properties, limits.
docs/multikueue.md              The MultiKueue subsystem: abstraction, mapping to the code, findings, limits.
docs/stack-decision.md          Why TLA+ and TLC.
docs/conformance.md             The plan to keep the model in sync with the Kueue code.
.github/ISSUE_TEMPLATE/         Report templates: errata.md and finding.md.
errata/, findings/              Gitignored: local drafts of reports.
Makefile                        make check, pinned tool version.
hack/tlc.sh                     Runs the TLC configurations in parallel.
```

A spec folder can use a shared module from `tla-plus/` with `EXTENDS`, and
the module of another spec with `INSTANCE` (for example, `Controllers`
instantiates `Lifecycle`). The `Makefile` runs TLC in the spec folder. It
adds `tla-plus/` and every spec folder to the module search path
(`-DTLA-Library`, a list separated by `:`). To run TLC by hand, do the same:

```sh
cd tla-plus/Controllers
java -XX:+UseParallelGC -DTLA-Library="$PWD/..:$PWD/../Lifecycle" \
  -cp ../../tools/tla2tools-v1.8.0.jar \
  tlc2.TLC -difftrace -config MCControllers.cfg MCControllers.tla
```

`-difftrace` shows only the variables that change in each step of a trace.

## Read a counterexample

TLC prints a numbered list of states. State 1 is the initial state. Each
next state names the action that made it, for example `<Reserve(w2) ...>`.
Read the list as a sequence of events in Kueue. The last state breaks the
rule that TLC names in `Error: Invariant <name> is violated`.

## Report a problem

There are two kinds of report. Each one has an issue template in
`.github/ISSUE_TEMPLATE/`:

| Report | When | Template |
|---|---|---|
| Errata | The model is wrong about Kueue: an action, a guard, a step boundary, a `@code`, `@env` or `@writes` field, or an `Origin:`. | [errata.md](.github/ISSUE_TEMPLATE/errata.md) |
| Finding | TLC finds a counterexample, and the model is believed correct. The trace can show a logic issue in Kueue. | [finding.md](.github/ISSUE_TEMPLATE/finding.md) |

Each report needs proof: the Kueue code at a fixed commit, a TLC trace with
the command to reproduce it, or a test. To report, open an issue from the
template. The maintainer and the agents keep local drafts in `errata/` and
`findings/` (see `AGENTS.md`).
