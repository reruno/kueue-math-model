# Check performance: where the time goes and how to make it shorter

Status: steps 1 to 3 are done (2026-12-23). The other steps are proposals.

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

## Results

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

## Tested and rejected

- **More threads for the liveness check.** The temporal check runs its
  branches (about one for each temporal property) on at most `-workers`
  threads. `MCControllers.cqdeletion-liveness` has 9 branches, so 9
  workers looked better than 6. It was slower: more than 5 min 46 s for
  the temporal check with 9 workers, against 4 min 5 s with 6 workers,
  both with a heap of 1,200 MB and alone on the machine. `JOB_WORKERS`
  stays `6`.

## Measured, not changed yet

- **A smaller heap for the liveness runs.** The liveness runs use all of
  their heap (about 3 GB of memory with `LIVE_HEAP=2800m`), but they do
  not need it. `MCControllers.cqdeletion-liveness` with a heap of
  1,200 MB took 5 min 12 s (before: 6 min 25 s with 2,489 MB), and used
  1.4 GB of memory. But `MCControllers.cfg` (2,325,312 nodes in the
  liveness graph) ran out of memory in the liveness check with a heap of
  1,200 MB, after about 14 minutes. So `LIVE_HEAP` stays `2800m`. A
  `\* heap:` line can give a smaller heap to one small liveness
  configuration, so that the pool starts more runs at the same time.
  Measure each configuration before you add such a line.

## Next steps

Do them in this order, and measure each one.

1. **Split safety and liveness in `MCControllers.cfg` and
   `MCControllers.checks.cfg`.** Each one checks both, so it cannot use
   `SYMMETRY` (TLC supports symmetry only for safety). Check the safety
   properties and `ContractSpec` with symmetry at the current bounds.
   Check the liveness properties in their own configurations. Smaller
   bounds for liveness (quota 1, count 1, as in the extension
   configurations) save more time, but they also check fewer behaviors:
   decide this with the maintainer.
2. **Less fairness for each liveness property.** `CleanupFairness` has 11
   conditions for each Workload, 22 with 2 Workloads, and 8 of them use
   strong fairness (`SF_`). The split of `deletion-liveness` into 3
   configurations did not make each run much shorter (16 to 27 minutes
   each), so the cost probably comes from the fairness conditions, not
   from the number of properties. Give each property only the fairness
   that it needs, and use `WF_` where no other step can disable the
   action. A property that fails with less fairness is not a finding:
   add the condition back.
3. **Profile the state search of `ElasticJob`.** `MCElasticJob.small`
   checks about 1,000 states each second, and the `Controllers`
   configurations check 3,000 to 5,000. Run TLC with `-coverage` to find
   the costly expressions. On 2026-12-23, `-coverage` ran out of memory
   with a heap of 2 GB, so give it more heap.
4. **More memory.** Close other programs before `make check-full`, or run
   it in CI (step 3).
5. **Apalache for the inductive checks**, only if they stay slow. The
   inductive configurations take 3 to 4.5 minutes each, almost all of it
   to compute the start states. Apalache checks `IndInv` with an SMT
   solver and does not list the start states. It needs type annotations.
