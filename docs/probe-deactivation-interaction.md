# Elastic Job and Scheduler interaction

This design check starts with two WorkloadSlices. A is the admitted
original. B is its pending scale-up probe. The restart check starts
with a suspended Job. The quota check starts with a running Job.

The interaction follows the [cancellation implementation](https://github.com/kubernetes-sigs/kueue/pull/19708)
and the [deactivation transfer](https://github.com/kubernetes-sigs/kueue/pull/20391).
The [withdrawal race PR](https://github.com/kubernetes-sigs/kueue/pull/19709)
changes the same deletion code. The deactivation check uses the
delete-first path from the cancellation implementation.

## Separate actions and a shared state

The following pseudocode shows two isolated checks. Each check has a
local copy of B's state.

```text
Scheduler check:   pending -> admitted
Reconciler check:  pending -> deleting -> deleted
```

With those local states, the scheduler can admit its B and the reconciler
can delete its B. Neither action can affect the other check.

The [interaction model](../tla-plus/ElasticJob/ElasticJob.tla)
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
snapshot if the cache retains inactive A. If the cache removes A, a
fresh cycle can reserve quota for B through ordinary quota fit. In that
case the scheduler has no A in its snapshot to finish.

## Stop the Job and release quota

After deactivation, the check requires the Job to stop and both slices
to stop consuming quota. In the cancellation path, the Job reconciler
finishes deleting B and releases A's quota after the Job stops. If B
reserves quota first, the handoff transfers deactivation. The model
lets the controller evict B and release its quota. A finished slice
no longer consumes quota.

The check assumes that a controller step can eventually succeed if it
stays enabled. It also assumes that the Job's Pods eventually drain
after suspension and that the user leaves the slice inactive.

## Withdraw a pending scale-up probe

The [withdrawal PR at `fae33ae`](https://github.com/kubernetes-sigs/kueue/pull/19709/commits/fae33aeb9526a6482d134302561784908b327db4)
starts cancellation when a partial-preemption request on A withdraws
pending B. The Job reconciler reads B and removes its finalizer. It
then requests deletion with the UID and resource version from that
write. If the finalizer is already absent, the reconciler uses the
version from its read.

A quota reservation or another status write can make that request stale.
The model also lets a client delete and recreate B once under the same name.
On a conflict, the reconciler tries again with a fresh read. It can delete
a pending probe. If B has a reservation, the normal handoff can finish A
and admit B with its finalizer still absent.

The check assumes the withdrawal request persists. It assumes that
enabled controller steps and AdmissionChecks eventually succeed. The
survivor check stops at admission and handoff. It uses the finalizer-first
PR in isolation because the cancellation PR changes the same deletion
path to delete first.

## Combine deactivation and partial preemption

[The cancellation change](https://github.com/kubernetes-sigs/kueue/pull/19708)
uses the same delete-first order for withdrawal and deactivation.
The [transfer change](https://github.com/kubernetes-sigs/kueue/pull/20391)
lets a reservation that wins the race inherit deactivation.

`CombinedNext` lets TLC interleave both cancellation triggers with
scheduler nomination, quota reservation, admission, handoff, eviction,
and quota release. A partial-preemption request on A can arrive or
complete while a reconcile still holds a pending copy of B. A scheduler
finish based on an older partial-preemption state fails its version check.

The check assumes one partial-preemption request and one probe. It models
the request and its completion. Pod counts and delays in the scheduler
seeing partial-preemption updates are outside this check's bounds.
TLC checks whether B leaves pending while withdrawal stays active and
whether deactivation still stops the Job and releases quota.

## Reuse the handoff actions

The scale-up and integration checks use the same `ReserveReplacement`,
`AdmitReplacement`, and `FinishOriginal` actions in `ElasticJob.tla`.
The integration configurations select `InteractionNext`. It adds the
snapshot conditions for reservation and completion:

```tla
(snapshot # "none" /\ ReserveReplacement)
/\ snapshot = (IF originalActive THEN "active" ELSE "inactive")
/\ drain.selectedReclaim = drain.reclaim
/\ FinishOriginal
```

Both the reservation lifecycle check and the handoff use
[WorkloadDeactivation.tla](../tla-plus/WorkloadLifecycle/WorkloadDeactivation.tla).
It defines the change from an active Workload to an inactive Workload.
The callers keep their own guards.

The admission-check case uses this same interaction model. Its
configuration disables deactivation and makes the reservation leave B
unadmitted. TLC can then check whether the scheduler finishes A before
the Workload reconciler admits B. It treats the old Pod as running
throughout this handoff. The deactivation configurations use immediate
admission in the older race checks. The quota check lets the scheduler
reserve B with or without immediate admission.

## Configurations

| Configuration suffix | Expected result |
| --- | --- |
| `.scheduler.cfg` | With the current cache behavior, the checked traces preserve deactivation. |
| `.combined.cfg` | A pending withdrawal resolves. Deactivation still stops the Job and releases quota across the combined actions. |
| `.broken-combined-no-cancellation.cfg` | A pending withdrawal can stall if the controller cannot request deletion. |
| `.witness-combined-withdrawal-clears.cfg` | The partial-preemption request can clear while deletion is in progress. |
| `.witness-combined-deactivation-after-withdrawal.cfg` | After the controller reads a withdrawal, deactivation and reservation can race and still drain the Job. |
| `.withdrawal.cfg` | Conditional deletion protects changed probes. Withdrawal eventually deletes the pending probe or completes the admitted handoff. |
| `.broken-withdrawal-stale-delete.cfg` | Without the preconditions, a stale delete can succeed. |
| `.broken-withdrawal-no-delete.cfg` | If the reconciler cannot delete a pending probe, the progress property fails. |
| `.witness-withdrawal-status-write-retry.cfg` and `.witness-withdrawal-recreated-probe-retry.cfg` | The reconciler can retry after a stale delete and use a fresh read. |
| `.witness-withdrawal-reservation-survives.cfg` | The probe can reserve quota before deletion and complete handoff without the finalizer. |
| `.deactivation-drains-quota.cfg` | After deactivation, the Job stops and both slices stop consuming quota. |
| `.broken-deactivation-retain-quota.cfg` | With replacement quota release disabled, TLC finds a violation of the eventual release property. |
| `.witness-deactivation-cancellation-drains.cfg` and `.witness-deactivation-reservation-drains.cfg` | Both race outcomes can reach a stopped Job with its quota released. |
| `.witness-scheduler-fresh-reservation.cfg` | A fresh cycle can reserve B after the cache removes inactive A. |
| `.finding-scheduler-lost-deactivation.cfg` | When the cache retains inactive A, TLC can find a scheduler finish that loses the deactivation. |
| `.finding-scheduler-restarts-deactivated-job.cfg` | The replacement can then start the Job. |
| `.control-scheduler-finish-only-active.cfg` | With the scheduler finish guard, the checked traces preserve deactivation even if the cache retains A. |
| `.witness-scheduler-copied-handoff.cfg` | The reconciler can still copy deactivation and finish the handoff under that guard. |
| `.witness-scheduler-cancellation-wins.cfg` and `.witness-scheduler-admission-wins.cfg` | Each side can win the conflict on B. |
| `.finding-scheduler-finish-before-checks.cfg` | The scheduler can finish A before B is admitted. |
| `.control-scheduler-finish-after-checks.cfg` | A guard that waits for admission prevents the early finish. |
| `.witness-scheduler-admitted-handoff.cfg` | The guarded path still reserves B, admits it, and finishes A. |

Run the suite with `make check-ci`. To read the loss trace with TLC
when GitHub is unavailable, use:

```sh
make tlc CFG=tla-plus/ElasticJob/MCElasticJob.finding-scheduler-lost-deactivation.cfg
```

The check omits extra slices, reactivation, quota contention, and Pod
ungating. It checks the PR transitions and the cache policies within
those bounds.
