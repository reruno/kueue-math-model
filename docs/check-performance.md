# Check performance: where the time goes and how to make it shorter

Status: steps 1 to 11 are done (2026-12-23 and 2026-12-24). The other
steps are proposals.

The time of the TLC runs limits the work on the model. This file records
where the time goes, the changes that make the checks shorter, the
measurements, and the next steps. Measure again after each change: a
guess about the speed of TLC is often wrong (see "Tested and rejected").

## Where the time goes

Measured from the TLC logs of `make check-full` (2026-12-22 and
2026-12-23), on a machine with 24 threads and 15 GB of memory.

| Cost | Evidence |
|---|---|
| The liveness check | `MCControllers.deletion-liveness-release`: the state search takes 73 s, and the check of the temporal properties takes 26 min 19 s. In each liveness configuration of `Controllers`, the temporal check is about 90% of the run. |
| The start of each run | Before step 1, each run of `Controllers` and `ElasticJob` needed 20 to 46 s to compute its initial states, also when it had only 4 of them. |
| The same runs again | `make check` ran all configurations after each change, also the configurations whose modules did not change. |
| The memory of the machine | The pool starts a liveness run only if its heap fits in `TLC_MEM` (default `7G`). With `LIVE_HEAP=2800m`, only 2 liveness runs go at the same time. Other programs on the machine can also use most of the memory: during the measurements of 2026-12-23, the machine used almost 10 GB of swap. |

## Done

### Step 1: no start cost for the inductive start states

`LocalStates` in `tla-plus/Controllers/MCControllers.tla` is the set of
the records of one Workload that satisfy the lemmas. Only the inductive
configurations use it, in `IndInit`.

TLC computes each constant definition without arguments when a run
starts, also when the configuration does not use it. So each run of
`Controllers` and `ElasticJob` (`MCElasticJob` extends `MCControllers`)
computed `LocalStates`. The change:

- `LocalStates` has a dummy argument, so TLC does not compute it at the
  start.
- `IndInit` computes it one time and gives it to `PickLocal` as an
  argument.

Do not call `LocalStates(0)` inside `PickLocal`: TLC does not keep the
value of an operator with arguments, so it would compute the set again at
each step of the recursion.

| Run (alone on the machine) | Before | After |
|---|---|---|
| `MCControllers.witness-deactivation-target` | 22 s | 1 s |
| `MCControllers.inductive` (1,105,671 start states, the same as before) | 3 min 27 s | 3 min 7 s |

In `make check-quick`, the runs changed as follows (the machine was under
memory pressure in the second run, see "Results"):

| Run | Before | After |
|---|---|---|
| `MCControllers.witness-deactivation-target` | 47 s | 2 s |
| `MCControllers.finding-stale-preemption` | 41 s | 2 s |
| `MCControllers.finding-terminating-pods` | 38 s | 10 s |
| `MCControllers.witness-drain-after-deletion` | 23 s | 3 s |
| The time to compute the initial states, all runs together | 1,176 s | 751 s (of which about 650 s are the inductive configurations, which need it) |

### Step 2: the cache of results

`hack/tlc.sh` keeps the result of each run that passed in
`states/cache/<name>.<key>`. The key is a hash of the inputs of the run:

- the configuration that TLC reads (in quick mode, the configuration
  without the liveness properties);
- each module that the configuration uses, through `EXTENDS` and
  `INSTANCE`;
- the extra TLC arguments (for example, the simulation);
- the TLC version and `hack/tlc.sh`.

If the key did not change, the pool prints the old result with
`(cached)` and does not start TLC. TLC is deterministic, so the same
inputs give the same result. A simulation is random, so a cached
simulation is one earlier sample, not a new one.

The modules decide which runs start again:

| Changed file | Configurations that run again |
|---|---|
| `tla-plus/KueueUtils.tla` or `tla-plus/Lifecycle/Lifecycle.tla` | all |
| `tla-plus/Lifecycle/MCLifecycle.tla` | the 37 of `Lifecycle` |
| `tla-plus/Controllers/Controllers.tla` or `MCControllers.tla` | the 49 of `Controllers` and the 12 of `ElasticJob` |
| `tla-plus/ElasticJob/ElasticJob.tla` or `MCElasticJob.tla` | the 12 of `ElasticJob` |
| one `.cfg` file | that configuration |
| `hack/tlc.sh` | all |

A change of a comment also changes the hash, so the runs of that module
start again.

- `CACHE=0` runs all configurations again, for example
  `make check CACHE=0`.
- `make clean` deletes the cache.
- CI does not use the cache (`CACHE=0`).

### Step 3: the checks of one subsystem, and the checks in CI

- `SPEC=<Subsystem>` runs only the configurations of
  `tla-plus/<Subsystem>/`, for example `make check-quick SPEC=ElasticJob`.
- `CFGS=<files>` runs only these configurations.
- `make pool MODE=<quick|check|full> CFGS=<files>` runs configurations
  without the lint and the findings check.
- `make list-cfgs` prints the configurations as a JSON list.
- `MEM_SCOPE` is the memory limit of the pool (`systemd-run`). CI sets it
  to empty, because a CI runner has no systemd session of the user.

`.github/workflows/check.yml` runs each configuration in its own job on a
standard GitHub runner (4 CPUs, 16 GB). The time of the checks is then the
time of the longest configuration, not the sum of all runs. On a push and
a pull request, it runs the lint, the findings check and the `check`
mode. Each night and on a manual run, it runs the `full` mode.

Caution: nobody has run this workflow yet. It starts when it is pushed to
`reruno/kueue-math-model`. Then measure the time of each job: a runner
has 4 CPUs, so the long configurations can take some hours.

### Step 4: safety with symmetry, liveness in its own configuration

`MCControllers.cfg` and `MCControllers.checks.cfg` checked the safety
properties and the liveness properties in one run. TLC supports
`SYMMETRY` only for safety, so these runs had no symmetry. The change:

- `MCControllers.cfg` and `MCControllers.checks.cfg` check the invariants,
  the step properties and `ContractSpec` with `SYMMETRY Symmetry`.
  `ContractSpec` has no fairness, so it is a safety property.
- `MCControllers.liveness.cfg` and `MCControllers.checks-liveness.cfg`
  check the liveness properties, with the same constants and no symmetry.

| Run (alone on the machine) | Before | After |
|---|---|---|
| `MCControllers.cfg`, safety | part of a 20 min 14 s run, 258,368 states | 19 s, 129,382 states |
| `MCControllers.checks.cfg`, safety | part of a 21 min 51 s run, 248,692 states | 19 s, 124,541 states |
| `MCControllers.liveness.cfg` (still `FairSpec`) | - | 25 min 30 s, 258,368 states |
| `MCControllers.checks-liveness.cfg` (still `FairSpec`) | - | 25 min 2 s, 248,692 states |

The split alone did not make the check shorter: the liveness runs took as
long as the old runs, because the temporal check was the cost. Step 5
removed this cost.

### Step 5: only the fairness that each liveness property needs

TLC puts the negation of `FairSpec => P` in disjunctive normal form. Each
`SF_` condition is a disjunction (`<>[]~ENABLED A \/ []<>A`), so `n`
conditions give up to `2^n` cases, and TLC checks the liveness graph for
each case. `CleanupFairness` had 8 to 10 `SF_` conditions with 2
Workloads.

The change: each property has a form for one Workload or one Job in
`Lifecycle.tla` (`EvictionCompletesFor(w)` and the others), with the same
meaning. `MCControllers.tla` checks `\A w : ReleaseFairness(w) =>
P(w)` under `Spec`, in the section "Liveness checks with less fairness".
`ReleaseFairness(w)` has 4 `WF_` conditions and one `SF_` condition of
the disjunction of the 4 steps that free the quota. `CleanupFairness`
implies `ReleaseFairness(w)`, because `SF_v(A) /\ SF_v(B)` implies
`SF_v(A \/ B)`. So a pass also shows `FairSpec => P`: the new check is
the same or stronger than the old check. Each fairness condition has a
comment that tells why the property needs it.

- `CacheReleasesQuotaIfFair` needs only `WF_vars(HandleEvent(w))`.
- `InadmissibleRetriedIfSchedulerFair` has its fairness in the property,
  so the configurations check it under `Spec`.
- `MCControllers.broken-release-never.cfg` shows that `ReleaseFairness`
  does not make the property true without the release steps.
  `broken-cache-leak` and `broken-patch-fail-no-requeue` also use `Spec`
  now, and they still fail on their properties.

| Configuration (alone on the machine) | Before (`FairSpec`) | After | Distinct states |
|---|---|---|---|
| `MCControllers.liveness` | 25 min 30 s | 1 min 24 s | 258,368, the same |
| `MCControllers.checks-liveness` | 25 min 2 s | 1 min 9 s | 248,692, the same |
| `MCControllers.cqdeletion-liveness` | 8 min 8 s | 39 s | 123,052, the same |
| `MCControllers.terminating-liveness` | 4 min 47 s | 24 s | 75,874, the same |
| `MCControllers.deletion-liveness` (long) | 22 min 12 s | 40 s | 206,621, the same |
| `MCControllers.deletion-liveness-release` (long) | 27 min 32 s | 38 s | 206,621, the same |
| `MCControllers.deletion-liveness-queue` (long) | 16 min 0 s | 20 s | 206,621, the same |
| `MCControllers.podsready-liveness` (long) | 18 min 26 s | 36 s | 159,972, the same |
| `MCControllers.podsready-liveness-queue` (long) | 10 min 51 s | 14 s | 159,972, the same |

The times before come from the logs of `make check` and `make check-full`
in the pool, so they are a little longer than a run alone.

### Step 6: merge the split liveness configurations

After step 5, the split of the liveness configurations of
`WorkloadDeletion` and `WaitForPodsReady` had no purpose. Step 6 merged
them again, with all their properties, and removed the `\* long:` lines:

| Configuration (alone on the machine) | After | Distinct states |
|---|---|---|
| `MCControllers.deletion-liveness` (6 properties, from 3 configurations) | 1 min 17 s | 206,621 |
| `MCControllers.podsready-liveness` (5 properties, from 2 configurations) | 47 s | 159,972 |

So `make check` now also checks these liveness properties. Before, only
`make check-full` checked them.

### Step 7: compute each value of the job reconciler of `ElasticJob` one time

TLC computes a definition without arguments again at each reference, but
a `LET` definition only one time for each state. The operators of the job
reconciler in `ElasticJob.tla` (`LatestRes`, `Sel`, `Proceeds`, `Kind`
and others) used the same values many times. They now bind each value in
a `LET`. `Selects` checks the cheap conditions first.

| Run | Before | After | Distinct states |
|---|---|---|---|
| `MCElasticJob.small` (alone) | 1 min 45 s | 59 s | 259,790, the same |
| `MCElasticJob.finding-late-finish-replaced` (in the pool) | 7 min 43 s | 1 min 35 s | the same |
| `MCElasticJob.cfg` (long, alone) | about 15 min (at commit `ac86981`, before the fixes of 2026-12-23) | 6 min 54 s | 2,483,231 (2,474,009 at `ac86981`, an older model) |

## Results

`make check CACHE=0` on 2026-12-24, before step 4 and after step 7, on
the same machine with the default variables:

| Measurement | Before | After |
|---|---|---|
| The time of the pool | 44 min 3 s | 16 min 40 s |
| The time of the command (with the lint and the findings check) | 2,664 s | 1,001 s |
| The configurations that ran | 90 (8 long skipped) | 95 (3 long skipped) |
| The sum of the times of all runs | 6,776 s | 3,223 s |
| The longest run | `MCControllers.checks.cfg`, 21 min 51 s | `MCElasticJob.finding-late-finish-replaced`, 4 min 27 s |
| The swap used (start, end) | 9.7 GB, 11.9 GB (13.4 GB at the peak) | 12.4 GB, 12.7 GB |

Other programs used most of the memory of the machine during both
measurements. The README gave 33 min 51 s for `make check` on
2026-12-23, with less swap.


`make check-quick` on 2026-12-23, after steps 1 and 2:

| Run | Time | Result |
|---|---|---|
| Cold cache (all 93 runs) | 15 min 32 s | 93 passed, 5 skipped (long), the same as before |
| Warm cache, no change | 12 s | 93 cached |
| Warm cache, one line added to `MCLifecycle.tla` | 2 min 56 s | 37 ran, 56 cached |

The README gives 13 min 45 s for `make check-quick` before the changes.
The cold run of 2026-12-23 took longer, although the small runs became
much shorter. The large runs were 40 to 70% slower than in the logs of
2026-12-22 (for example, `MCControllers.deletion` took 2 min 51 s, and
now 4 min 0 s), because the machine used almost 10 GB of swap. So
compare the single runs, not only the total.

## The extensions of 2026-12-24 (limits 3, 1 and 9)

The work on the model limits 3, 1 and 9 of `Controllers` adds steps and
lemmas. Each step makes the checks longer. This section records the
times after each commit.

| Commit | `make check` | Changed runs |
|---|---|---|
| Limit 3 and the queue stop (`UnreserveOnQueueStop`) | 15 min 8 s, 100 passed, 3 skipped (long). The 37 runs of `Lifecycle` came from the cache. | `MCControllers.inductive`: 1,595,074 start states (was 1,105,671), 6 min 31 s in the pool, 3 min 0 s alone. `MCControllers.inductive-nochecks`: 2,261,602 start states (was 1,258,991), 10 min 24 s in the pool, 4 min 29 s alone. It is now the longest run. |
| Limit 1 (more than one admission patch in flight) | 6 min 52 s, 101 passed, 3 skipped (long). 83 runs came from the cache of `make check-quick SPEC=Controllers` (9 min 30 s, 53 runs). | No change of the state counts of the correct configurations of `Controllers`: a second patch needs the code behavior of finding 1 or 6. `MCElasticJob.finding-late-finish-replaced`: 565,111 states (was 539,800). `MCElasticJob.finding-unreserve-new-slot`: 230,641 states (was 190,217). `RejectNoFit` is now possible while a patch is in flight. |
| Limit 9 (the informer delivers each write) | 5 min 38 s after a wait for the lock, 104 passed, 3 skipped (long), most runs from the cache. | The correct configurations keep `WatchHistory = 0`, and their state counts do not change. New: `MCControllers.watch` (1,233,478 states, 1 min 19 s alone, 9 min 30 s in the pool) and `MCControllers.watch-checks` (1,010,807 states, 1 min 6 s alone, 7 min 57 s in the pool). |

The inductive start states grow because the new variable `bulkMoved` and
the weaker lemmas of the inadmissible list allow more start states.

`make check` from an empty cache (`CACHE=0`) after the three commits:

| Run | Time | Configurations | Sum of the run times |
|---|---|---|---|
| Both `watch` configurations in `make check` | 25 min 13 s | 104 passed, 3 skipped | 4,971 s |
| `MCControllers.watch-checks` long | 23 min 27 s | 103 passed, 4 skipped | 4,542 s |
| Both `watch` configurations long | 21 min 5 s | 102 passed, 5 skipped | 4,020 s |

The last row is the current state. Before the three commits, the sum of
the run times was 3,223 s (see "Results"). Most of the growth comes from
the two inductive runs: `MCControllers.inductive-nochecks` took 11 min
49 s and `MCControllers.inductive` 6 min 10 s in the pool. The bounds of
the existing configurations did not change. Step 8 made the inductive
start states fewer again.

### Step 8: a stronger `BulkLemma` (2026-12-24)

The variable `stopping` of `Controllers` (the stop of a Job that waits
for its Pods) made the inductive start states 1.5 times more. The old
`BulkLemma` accepted in `bulkMoved` the hash of each Workload with a cache
entry. The new lemma accepts only the hash of a Workload with no cache
entry that is in the inadmissible list or deleted
(`BulkHolders` in `tla-plus/Controllers/Controllers.tla` tells why this is
enough). `AssignLocal` in `MCControllers.tla` makes only these sets.
Before the change, the reachable states of `MCControllers.cfg`,
`MCControllers.checks.cfg` and `MCControllers.deletion.cfg` satisfied the
new lemma. Then `IndInv` stayed inductive. The bounds did not change.
`MCControllers.broken-inductive-lemma` still fails on `IndInv`.

| Run (in a pool of 2 runs) | Start states before (`stopping`, old lemma) | After | Time before | After |
|---|---|---|---|---|
| `MCControllers.inductive` | 2,408,026 | 1,343,244 | 5 min 32 s | 3 min 25 s |
| `MCControllers.inductive-nochecks` | 3,435,562 | 1,864,932 | 8 min 22 s | 5 min 3 s |

For comparison, before `stopping` the counts were 1,595,074 and
2,261,602.

`make check` from an empty cache (`CACHE=0`, the default variables, 24
threads, other agents on the machine): 110 configurations passed, 5
skipped (long), in 19 min 52 s. Before (2026-12-23, 102 configurations):
21 min 5 s. The longest runs in the pool were
`MCControllers.inductive-nochecks` (9 min 14 s),
`MCControllers.inductive` (5 min 0 s) and `MCControllers.deletion`
(4 min 7 s).

### Step 9: the same count of states in each run of `MCElasticJob.small`

`CONSTRAINT ShortRun` uses `TLCGet("level")`: the length of the run in
which TLC found the state first. With more than one worker, a worker can
find a state first in a longer run, so two runs of the same model gave
259,790 and 259,123 distinct states. The result (no error) did not
change.

The change: a `\* workers: <n>` line in a configuration sets the TLC
threads of the run (`hack/tlc.sh`, else `JOB_WORKERS`).
`MCElasticJob.small.cfg` and `MCElasticJob.checks.cfg` have
`\* workers: 1`. With one worker, TLC searches level by level, and the
level is the length of the shortest run to the state.

| `MCElasticJob.small` (cold, 2026-12-24) | Distinct states | Time |
|---|---|---|
| 6 workers, in the pool of the cold `make check` | 265,898 (can change) | 1 min 31 s |
| 1 worker, alone, two runs | 265,898 and 265,898 | 5 min 20 s and 5 min 25 s |

The run is 3.5 times longer, but it uses one thread, and it ends before
the inductive runs (`MCControllers.inductive-nochecks` takes about
9 minutes in the pool).

Rejected: a variable that counts the steps (`depth' = depth + 1`, and
`CONSTRAINT depth <= 20`). It also gives the same count each time, but
TLC keeps one copy of a state for each length of a run to it, so the
count of states grows. Also, `MCElasticJob.tla` would declare the
variable, so each configuration of `ElasticJob` would need a start value
and a step for it, not only the two short configurations.

## Checks in GitHub Actions: `make check-ci` (2026-12-24)

The rule (`AGENTS.md`, "Workflow for a Kueue PR"): if GitHub is
available, run the checks with `make check-ci`, also while you work. If
GitHub is not available, run `make check`. It pushes HEAD and the changes of
the tracked files to a temporary branch `ci/...`, starts `check.yml` with
the mode `check`, waits, and deletes the branch (`hack/check-ci.sh`).

| Check | Where | Time |
|---|---|---|
| `make check-ci` (104 jobs, 2026-12-24) | GitHub Actions, one standard runner (4 CPUs, 16 GB) for each configuration, at most 20 jobs at a time | 10 min |
| `make check` (cold cache) | this machine, 24 CPUs, 15.7 GB, `TLC_MEM=7G` | 16 to 21 min |

The local check is slower because memory, not the CPUs, limits it: a
liveness run needs a heap of 2.8 GB, so only a few runs fit in 7 GB at the
same time. CI gives each configuration its own machine, so the time is
about the time of the longest configuration (`MCControllers.inductive-nochecks`,
about 11 minutes on 4 CPUs).

The first runs had one job for each configuration: 104 jobs, and 93
minutes of runner time for one run. 70 jobs took less than 30 seconds,
mostly for the setup (checkout, Java, the cache). GitHub runs at most 20
jobs of the account at the same time, so one run filled all places, and
the runs of two agents waited for each other. Now `make ci-matrix` gives
each correct configuration its own job and puts the broken, witness and
finding configurations in groups of about 8, which run 4 at a time in one
job: 36 jobs for the check mode.

`make check` stays a local check, and it does not start CI. CI and the
nightly jobs run the same checks inside GitHub, so a `make check` that
pushed a branch would start CI from CI. Also, `make check` works without a
network and without a GitHub login. Use it only if GitHub is not
available. The standard runners are free for a public repository, so
`make check-ci` costs nothing. If the repository becomes private, each run
uses about 2 to 3 hours of the runner quota.

## The time of a CI job (2026-12-24)

The rule (`README.md`, "The time of a CI job"): each CI job takes 15
minutes or less. Split a configuration that takes longer. Before this
work, `make check-ci MODE=full` took more than 1 hour 49 minutes, because
of 4 long configurations (run 51579161428, 4 CPUs, `ubuntu-latest`):

| Configuration | Distinct states | Time in CI |
|---|---|---|
| `MCControllers.three` | more than 29 million (sum of the parts) | more than 109 min, stopped |
| `MCElasticJob.errors` | more than 7.9 million | 36 min to a violation; 104 min to the next one |
| `MCElasticJob` | 2,739,267 (the sum of the parts) | 23 min |
| `MCConcurrentAdmission.two` | 4,862,978 | 20 min |

### The runners

GitHub gives a `ubuntu-24.04-arm` runner with a Neoverse-V3 CPU or with
a Neoverse-N2 CPU. It gives a `ubuntu-latest` runner with one of several
x64 CPUs (AMD EPYC 7763, 9V74 or 9V45, Intel 6975P or 8573C). The choice
is random. Measured in the same run, before step 10 (4 TLC workers):

| Configuration | ARM | x64 |
|---|---|---|
| `MCElasticJob.start1` without a bound (2,724,719 states, one scale step) | 12 min 42 s (Neoverse-V3) | 21 min 11 s (EPYC 7763) |
| `MCConcurrentAdmission.two` (4,862,978 states) | 14 min 5 s | 20 min 56 s |

The two ARM CPUs also differ. For `Controllers`, a V3 runner found about
230,000 to 400,000 distinct states each minute, and an N2 runner about
130,000 to 210,000. So the `tlc` jobs of `check.yml` and `drift.yml` use
`ubuntu-24.04-arm`, the job log shows the CPU, and the time of a part is
measured on N2, the slower runner.

### Step 10: the refinement check with `UNCHANGED vars` first

A profile with `-coverage` in CI (12 GB heap) showed where TLC spends
its work:

- In `MCControllers`, 63% of the evaluations were in the instance of
  `Lifecycle` (`ContractSpec`): TLC evaluated `Contract!Next` on each
  step. In `MCConcurrentAdmission.two-short`, it was 50%.
- `UnchargeOnlyWhenDrained` computed `JobAdmittedCount` for each step:
  about 15% of the evaluations in `MCControllers`.
- `IndInv` was 16% in `MCControllers` and 23% in `MCConcurrentAdmission`.

TLC evaluates `[A]_v` from left to right: first `A`, then `UNCHANGED v`.
Most steps of a lower-level spec do not change the variables of the
contract (the steps of the cache and of the queue), but TLC evaluated
`Contract!Next` first for each of them. The change:

- `Lifecycle!RefinementSpec == Init /\ [][UNCHANGED vars \/ Next]_vars`.
  It is equal to `Spec`, because `[A]_v` is `A \/ UNCHANGED v`. Each
  lower-level spec checks `ContractSpec == Contract!RefinementSpec`.
- `UnchargeOnlyWhenDrained` has `UNCHANGED wlVars` as its first
  disjunct: the admitted counts depend only on `wlVars`.

The counts of states did not change. Measured in the same job, one run
after the other:

| Configuration | Before | After |
|---|---|---|
| `MCControllers` (140,272 states), two runners | 35 s and 48 s | 27 s and 39 s |
| `MCConcurrentAdmission.two-short` (477,145 states) | 2 min 19 s | 1 min 41 s |
| `MCElasticJob.small` with 4 workers (275,121 states) | 2 min 56 s | 2 min 23 s |

The time of `UnchargeOnlyWhenDrained` alone was not measured. Not
changed yet: `IndInv` and the invariants that it contains are in the
lists of the correct configurations two times (for example `TypeOK`).
The profile gives them about 5% in `MCControllers` and about 20% in
`MCConcurrentAdmission`. The profile of `ElasticJob` ran out of memory
also with a heap of 12 GB.

### Step 11: the split of the long configurations

The methods, in this order:

1. **An exact split by a start value that no step changes.** In
   `Controllers` without an elastic Job, no step changes `count`, so the
   reachable states of two count vectors are disjoint. `InitTwos(k)` in
   `MCControllers.tla` is `Init` with exactly k Workloads of count 2. In
   `ElasticJob`, `ElasticStart(n)` is the start with
   `spec.parallelism = n`. With `MaxCount = 2`, the start count fixes the
   plan of the user (the counts alternate), so the parts are also
   disjoint. Each part has its own `.cfg` file with `INIT` and `NEXT`.
2. **Pairs of features, with the coverage that is lost written in the
   header of each part.** The exact split was not sufficient: each part
   of `MCControllers.three` with the counts 1, 1, 1 or 1, 1, 2 or 1, 2, 2
   had more than 6 million states. A profile of the actions showed that
   `Deactivate` and `Reactivate` (the user sets `spec.active`) found 52%
   of the new states of `MCControllers`. With three Workloads at quota 2
   and the counts 1, 1 and 2, TLC found 21,349 states without the
   deactivation, more than 3.2 million with it, and more than 2.3 million
   with at most one inactive Workload. So the larger bounds go without the deactivation
   (`CONSTRAINT AllActive`), and the deactivation goes with smaller bounds
   (`CONSTRAINT AtMostOneInactive`, quota 2, or one scale step).

Measured and rejected (each part on an N2 runner):

- A smaller quota alone. At quota 2, the parts of `MCControllers.three`
  with the counts 1, 1, 1 and 1, 1, 2 have about 3.1 and 3.6 million
  states (more than 15 minutes).
- `PatchErrors = FALSE`. It removes about 10% of the states of
  `MCControllers.three` at quota 2, and no state of `ElasticJob` (only
  steps).
- `StopWaitsForPods = FALSE`. It adds states (4,374,462 against about
  3.6 million).
- For `MCElasticJob.errors`: the first scale step only while a Pod runs
  (about 2.9 million states for each part), or the second scale step only
  while a replacement slot is pending (more than 2.6 million states).
  Both are larger than 15 minutes on N2, also with at most one inactive
  slot.

The result (run 51647144921, all on `ubuntu-24.04-arm`; the time of TLC,
without the setup of the job, which takes about 30 seconds):

| Before | After: parts | Distinct states | Time in CI (CPU) |
|---|---|---|---|
| `MCControllers.three` (long) | `three-active` | 132,343 | 33 s (V3) |
| | `three-deactivation-111` (long) | 1,798,277 | 9 min 3 s (N2) |
| | `three-deactivation-122` (long) | 1,005,649 | 4 min 44 s (N2) |
| | `three-deactivation-222` | 352,811 | 1 min 42 s (N2) |
| `MCElasticJob` (long) | `start1` (long) | 2,046,690 | 7 min 16 s (V3); 12 min 46 s (N2, run 51643419101) |
| | `start2` | 14,548 | 6 s (N2) |
| `MCElasticJob.errors` (long) | `errors-start1` | 146,925 | 1 min 1 s (run 51653410181, after the fix of `KeptAdmission`); before the fix, 110,528 states to the violation of `ContractRunOnlyWithinAdmission` |
| | `errors-start2` | 46,707 | 21 s (N2) |
| `MCConcurrentAdmission.two` (long) | not split | 4,862,978 | 10 min 7 s (N2) |

The longest job of the run was `MCConcurrentAdmission.two` (10 min 29 s
with the setup). The run had 84 jobs and took 16 minutes from the push
to the result, with 171 minutes of runner time. GitHub runs at most 20
jobs of the account at the same time, so `make ci-matrix` now puts the
long configurations first in the mode `full`.

`MCElasticJob.errors-start1` finds a new counterexample of
`ContractRunOnlyWithinAdmission` (depth 31): after two scale steps
(1 to 2 to 1), a preemption evicts the old slot (count 2, 2 Pods run)
while the smaller replacement slot waits for its admission patch. Then
the replacement is admitted, and the job reconciler finishes the old slot
while its 2 Pods still run.
`KeptAdmission` (`Lifecycle`) did not cover an evicted slot. Each step
matches the code, and upstream intends the order: an admitted replacement
takes over the Pods of an evicted slot (PR #15661). So `KeptAdmission`
now also covers an evicted slot, and the witness
`MCElasticJob.witness-take-over-evicted.cfg` reaches the order. The runs
of the old `MCElasticJob.errors` stopped at other counterexamples first
(fixed on 2026-12-24), so they did not show it.

Coverage that the split removes from the modes check and full (the
header of each part says it too). The deep mode keeps it: the deep
configurations `MCControllers.three.cfg`, `MCElasticJob.cfg` and
`MCElasticJob.errors.cfg` are the configurations before the split, with
the new constants (for example `StopWaitsForPods`). Only the nightly
drift job runs them (see "The deep mode" below).

- `MCControllers`: with three Workloads, the deactivation with the counts
  1, 1 and 2, the deactivation at quota 3, and two inactive Workloads at
  the same time. `IndInv` is not checked in the parts with the
  deactivation. The configurations with two Workloads check all of it.
- `ElasticJob`: the deactivation together with two scale steps or with
  patch errors. With one scale step and the start count 1, at most one
  slot is inactive at a time. `MCElasticJob.start2.cfg` and
  `MCElasticJob.small.cfg` (the runs of at most 20 states) check two
  inactive slots.

### The deep mode (2026-12-24)

The split keeps each job of the modes check and full at 15 minutes or
less, but it checks some features only in pairs (see the list above). The
deep mode checks the combinations again, so no real behavior is lost:

- The configurations before the split come back with a `\* deep:` line:
  `MCControllers.three.cfg`, `MCElasticJob.cfg` and
  `MCElasticJob.errors.cfg`. They have the constants of the parts, also
  `StopWaitsForPods = TRUE`, the `INIT` of all start values (`Spec` or
  `ElasticInit`), and no `AllActive` or `AtMostOneInactive` constraint.
  `MCControllers.three.cfg` also checks `IndInv`.
- `hack/tlc.sh` skips them in the modes quick, check and full. The mode
  `deep` runs only them. `make ci-matrix MODE=deep` gives one job for
  each of them, and no group of broken, witness and finding
  configurations.
- Only the nightly drift job runs them in CI
  (`.github/workflows/drift.yml`, the jobs `deep`), with a limit of 350
  minutes for each job. The bump of the pin does not wait for them. A
  manual run of `check.yml` with the mode `deep` (`make check-ci
  MODE=deep`) checks a change to them.

The expected time of the nightly deep run is the time of
`MCControllers.three.cfg`: more than 29 million states. A V3 runner finds
about 230,000 to 400,000 states of `Controllers` each minute, and an N2
runner about 130,000 to 210,000. So the run takes about 1.5 to 4 hours,
if the count of states is not much more than 29 million. If it grows
above 350 minutes, the job fails: make the bounds smaller.

The first manual run of the mode deep (run 51656708351, cancelled after
21 minutes on purpose):

| Deep configuration | Result | CPU |
|---|---|---|
| `MCElasticJob.cfg` | No error: 2,739,267 states (the sum of the parts), 8 min 19 s | Neoverse-V3 |
| `MCControllers.three.cfg` | No error in 21 minutes, cancelled | Neoverse-N2 |
| `MCElasticJob.errors.cfg` | No error in 21 minutes, cancelled | Neoverse-V3 |

The times of the other two are not measured yet: the first nightly runs
give them.

## Tested and rejected

- **More threads for the liveness check.** The temporal check runs its
  branches (about one for each temporal property) on at most `-workers`
  threads. `MCControllers.cqdeletion-liveness` has 9 branches, so 9
  workers looked better than 6. It was slower: more than 5 min 46 s for
  the temporal check with 9 workers, against 4 min 5 s with 6 workers,
  both with a heap of 1,200 MB and alone on the machine. `JOB_WORKERS`
  stays `6`.
- **A profile with `-coverage`.** TLC with `-coverage` ran out of memory
  before the initial states of `MCElasticJob.small`, with a heap of 4 GB
  and also with 6 GB. A larger heap breaks the memory limit of the
  machine. Step 7 used measurements of the runs before and after each
  change in its place. In CI with a heap of 12 GB, the profile of
  `Controllers` and `ConcurrentAdmission` works (step 10), but the
  profile of `ElasticJob` still runs out of memory.
- **`-Dtlc2.TLC.stopAfter` to stop a run early.** TLC uses it only for a
  simulation, not for the state search.
- **The split of safety and liveness without less fairness** (step 4
  alone). The liveness runs took as long as before.

## Measured, not changed yet

- **The liveness configurations of the extensions at quota 2 and count
  2** (2026-12-24). Copies of the 4 configurations with `Quota = 2` and
  `MaxCount = 2`, the other constants as before, `LIVE_HEAP=2800m`, 2 runs
  at the same time in `TLC_MEM=7G`. All passed. The pool took 46 min
  31 s.

  | Configuration | States at quota 1 | At quota 2 | Time at quota 1 (cold `make check`) | At quota 2 | Temporal check at quota 2 |
  |---|---|---|---|---|---|
  | `MCControllers.deletion-liveness` | 240,793 | 1,882,224 | 2 min 48 s | 23 min 19 s | 1 min 14 s |
  | `MCControllers.podsready-liveness` | 171,072 | 1,266,392 | 1 min 28 s | 23 min 37 s | 11 min 32 s |
  | `MCControllers.cqdeletion-liveness` | 130,132 | 871,920 | 1 min 10 s | 10 min 23 s | 50 s |
  | `MCControllers.terminating-liveness` | 82,034 | 1,068,140 | 48 s | 23 min 11 s | 11 min 35 s |

  Each of 3 runs alone is longer than 20 minutes, so `make check` cannot
  stay under 20 minutes with them. The configurations keep quota 1 and
  count 1. Each run used about 3 GB of memory (all of its heap). A
  `\* long:` copy at quota 2 for `make check-full` is possible, but it is
  not done.


- **The pool starts the liveness runs last.** If the first pending run
  (a liveness run with a heap of 2,800 MB) does not fit in `TLC_MEM`, the
  pool starts the next run that fits. Small runs fill the memory again,
  so the liveness runs often start at the end. Before step 5, this put
  the two 20-minute runs at the end of `make check`. Now the liveness runs
  take 1 to 2 minutes, so the effect is small. Since 2026-12-24, the pool
  orders the runs by the last measured time (`last_secs` in
  `hack/tlc.sh`), so the longest runs are first in the list. The rule
  "start the next run that fits" did not change.

- **A smaller heap for the liveness runs.** The liveness runs use all of
  their heap (about 3 GB of memory with `LIVE_HEAP=2800m`), but they do
  not need it. `MCControllers.cqdeletion-liveness` with a heap of
  1,200 MB took 5 min 12 s (before: 6 min 25 s with 2,489 MB), and used
  1.4 GB of memory. But `MCControllers.cfg` (2,325,312 nodes in the
  liveness graph) ran out of memory in the liveness check with a heap of
  1,200 MB, after about 14 minutes (before step 5, with `FairSpec`). So
  `LIVE_HEAP` stays `2800m`. A
  `\* heap:` line can give a smaller heap to one small liveness
  configuration, so that the pool starts more runs at the same time.
  Measure each configuration before you add such a line.

## Next steps

Do them in this order, and measure each one.

1. **Order the pool by the last measured time.** Done on 2026-12-24.
   `hack/tlc.sh` reads the time of each run from the newest line in
   `states/cache/`, else from `states/logs/<name>.log`. A line or a log
   of a quick run (a simulation, or a run without the liveness check)
   counts only in the mode `quick`. Without a measurement, the order is
   as before (the `\* long:` line, then liveness, inductive, the others).
   Not measured yet: the time of a cold `make check` with the new order.
2. **A smaller heap for the liveness runs.** After step 5, the liveness
   check uses less memory. Measure each liveness configuration with a
   smaller heap, and add a `\* heap:` line where it is sufficient.
3. **Liveness of the extensions at quota 2.** Measured on 2026-12-24 (see
   "Measured, not changed yet"): each run takes 10 to 24 minutes, so the
   configurations keep quota 1.
4. **More memory.** Close other programs before `make check-full`, or run
   it in CI (step 3).
5. **Apalache for the inductive checks**, only if they stay slow. The
   inductive configurations take 3 to 4.5 minutes each, almost all of it
   to compute the start states. Apalache checks `IndInv` with an SMT
   solver and does not list the start states. It needs type annotations.
