# Elastic Job and Scheduler interaction

This design check starts with two WorkloadSlices. A is the admitted
original. B is its pending scale-up probe. The job starts this slice
of the scenario suspended. The check asks if B can start it after the
user deactivates A.

The design comes from the [KEP change](https://github.com/kubernetes-sigs/kueue/pull/20249),
the [cancellation implementation](https://github.com/kubernetes-sigs/kueue/pull/19708),
and the [deactivation transfer](https://github.com/kubernetes-sigs/kueue/pull/20391).
The related [withdrawal race PR](https://github.com/kubernetes-sigs/kueue/pull/19709)
covers cancellation when the scale-up is withdrawn. The PR behavior here
is a design under review.

## Separate actions and a shared state

The following pseudocode shows two isolated checks. Each check has a
local copy of B's state.

```text
Scheduler check:   pending -> admitted
Reconciler check:  pending -> deleting -> deleted
```

With those local states, the scheduler can admit its B and the reconciler
can delete its B. Neither action can affect the other check.

The [interaction model](../tla-plus/ElasticJob/ElasticJobScheduler.tla)
uses the same B in both actions. It also tracks A and the observations
that the scheduler and reconciler use.

```text
Scheduler:   if B is still pending, reserve and admit B.
Reconciler:  if B is still pending, mark B for deletion.
Next:        allow either action, plus the reads and later writes.
```

If deletion wins, the scheduler's old admission request can no longer
commit. If admission wins, the old cancellation request can no longer
delete B. The two witness configurations show that both orders can
occur. This check uses B's phase to represent the conflict. It leaves out
unrelated writes that can also change the resource version.

The same model lets the informer deliver A's deactivation, the
scheduler finish A from its snapshot, and the reconciler copy the
deactivation to B. The scheduler's strict finish can fail if A changed
after it took the snapshot. It can succeed with an already inactive
snapshot if the cache retains inactive A.

## Reuse the handoff actions

[ElasticJobHandoff.tla](../tla-plus/ElasticJob/ElasticJobHandoff.tla)
defines three shared actions: reserve the replacement, admit a reserved
replacement, and finish the original. The existing scale-up check and
the interaction model both instantiate this module. The interaction
model maps the shared replacement state to its probe:

```tla
Handoff == INSTANCE ElasticJobHandoff WITH
    replacement <- probe,
    ReservationResults <- ReservationResults
```

The interaction model adds the snapshot guard and leaves its other
variables unchanged when it uses a shared action. The existing
scale-up model uses the same actions with its own local conditions.

The admission-check case uses this same interaction model. Its
configuration disables deactivation and makes the reservation leave B
unadmitted. TLC can then check whether the scheduler finishes A before
the Workload reconciler admits B. It treats the old Pod as running
throughout this handoff. The deactivation configurations use immediate
admission to match the original probe experiment.

## Configurations

| Configuration suffix | Expected result |
| --- | --- |
| `.cfg` | With the current cache behavior, the checked traces preserve deactivation. |
| `.finding-lost-deactivation.cfg` | When the cache retains inactive A, TLC can find a scheduler finish that loses the deactivation. |
| `.finding-restarts-deactivated-job.cfg` | The replacement can then start the Job. |
| `.control-finish-only-active.cfg` | With the scheduler finish guard, the checked traces preserve deactivation even if the cache retains A. |
| `.witness-copied-handoff.cfg` | The reconciler can still copy deactivation and finish the handoff under that guard. |
| `.witness-cancellation-wins.cfg` and `.witness-admission-wins.cfg` | Each side can win the conflict on B. |
| `.finding-finish-before-checks.cfg` | The scheduler can finish A before B is admitted. |
| `.control-finish-after-checks.cfg` | A guard that waits for admission prevents the early finish. |
| `.witness-admitted-handoff.cfg` | The guarded path still reserves B, admits it, and finishes A. |

Run the suite with `make check-ci`. To read the loss trace with TLC
when GitHub is unavailable, use:

```sh
make tlc CFG=tla-plus/ElasticJob/MCElasticJobScheduler.finding-lost-deactivation.cfg
```

The check omits extra slices, reactivation, quota contention, and Pod
ungating. It stops at the Job start. It checks the proposed transitions
and the modeled cache policies within those bounds.
