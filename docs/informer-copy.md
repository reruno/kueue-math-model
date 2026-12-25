# The informer copy in the Controllers spec

Status: in use in `tla-plus/Controllers/`. Kueue ref:
`e79c27d20973ccf21853e6f220e5789a8e42dab4`.

## Why the model needs it

Kueue does not read the API server. Each controller reads the Workload from
the informer cache of its manager, and the scheduler keeps the copies that
the Workload event handler gave to the queue and to the cache. A copy can be
older than the object in the API server. Each write of Kueue is based on
such a copy.

Before this change, the spec had separate pieces for old copies: a flag
`stale[w]` that allowed one unhandled write at a time, a copy of one
condition (`dtCopy[w]`), a guess of a second condition (`CopyEvicted`, a
`BOOLEAN`), two read sets of the queue manager (`{"heap", "none"}`), and the
steps `PreemptStale` and `EvictAssumed` for two special cases. The Pop and
Assume steps were separate only with `CQDeletion`. Each piece covered the
case of one finding, and the other cases stayed out of the model (model
limits 1, 2, 4 and 7 in `docs/roadmap.md`).

Now one mechanism gives every reader its copy, and every write applies to
the API server by its kind.

## The mechanism

### The state

| Variable | Fact |
|---|---|
| `seen[w]` | The Workload `w` as the informer last delivered it to the event handler. It is a record of the fields of `Obj(w)`: `active`, `reserved`, `admitted`, `evicted`, `finished`, `deleting`, `gone`, `dt`. The count is not in it, because it never changes. The admission is not in it, because it is the count if `reserved`, else 0. |
| `stale[w]` | The API server has a write to `w` that the informer did not deliver yet. The resourceVersion of `seen[w]` is old. |
| `copyDT[w]` | `DeactivationTarget` in the copy that the scheduler popped. The admission patch and the assumed cache entry write it. It is `FALSE` while the scheduler holds no copy of `w`. |

The model needs `stale[w]` in addition to `seen[w]`. Two writes can give
back the old fields: for example, a user sets `spec.active=false`, then
`spec.active=true`. Then `seen[w] = Obj(w)`, but the informer still
delivers two events, and the second event puts the Workload back in the
queue. A model that only compares the fields loses the Workload from the
queue. The first prototype had this mistake, and TLC found it at once: the
lemma of `IndInv` "an admissible Workload that no write waits for is in
the queue" failed.

`copyDT[w]` is the only field of the popped copy that a write uses and that
can differ from `seen[w]` at the time of the write. The other fields that
the admission patch writes come from the scheduler itself
(`SetQuotaReservation`), or they are the same in every pending copy (no
`Finished`). Without `WaitForPodsReady`, `copyDT[w]` is always `FALSE`.

### The informer step

`HandleEvent(w)` is the only step that changes `seen[w]`. It is enabled
when `stale[w]`. It sets `seen[w]` to `Obj(w)`, clears `stale[w]`, and runs
the event handler of `WorkloadReconciler` with the old object `seen[w]` and
the new object `Obj(w)`:

- deleted: the cache and the queue forget `w`, and the inadmissible
  Workloads move back to the heap;
- new finished or inactive: `handleFinishedOrInactiveWorkload`;
- pending to pending: `handlePendingWorkload`;
- pending to reserved: the queue deletes `w`, the cache adds it;
- reserved to pending: `handleBackToPendingWorkload`;
- other: `cache.AddOrUpdateWorkload`.

The handler compares the old and the new object directly. It does not
derive the old status from the cache entry, as the model did before.

### The readers

| Reader | Copy | Code |
|---|---|---|
| The queue (heap, inadmissible list) | `seen[w]` (the object of the last event) | `Manager.AddOrUpdateWorkload` in the event handler |
| The queue manager, at a requeue | `seen[w]` | `Manager.requeueWorkloadLocked` reads the cached client |
| The scheduler, at Pop | the queue copy (`seen[w]`), and the cache snapshot | `Scheduler.schedule`, `Manager.heads` |
| The admission patch | the popped copy (`copyDT[w]`) | `Scheduler.admit`, `prepareWorkload` |
| The preemptor | the cache copy: `seen[w]`, or the popped copy for an assumed entry (`CacheCopy`) | `Preemptor.IssuePreemptions` |
| The preemptor, at its next eviction of the same target | `preemptExpected[w]`: the store `preemptionExpectations` | `Preemptor.IssuePreemptions` skips a target until it observes the last eviction |
| The job reconciler | `seen[w]` (`JobCopy`) | `JobReconciler.ensureOneWorkload` lists from the cached client |
| The Workload reconciler | `seen[w]` | `WorkloadReconciler.Reconcile` calls `client.Get` (cached) |

The Workload reconciler writes only with strict writes (see below), so its
writes succeed only when `seen[w]` is current. The model therefore writes
its guards on the current fields, with the conjunct `~stale[w]`.

### The write kinds

Each write of the model has one of these kinds:

- **Strict.** The write has the resourceVersion of the copy: a Server-Side
  Apply with `resourceVersion`, a merge patch with `resourceVersion`, or an
  update. The API server rejects it with a conflict if the Workload changed
  after the copy. The model has only the writes that succeed, so the step
  needs `~stale[w]` (`StrictWrite`). A write that fails changes nothing, and
  the controller tries again in a later reconcile.
- **Loose.** A Server-Side Apply without `resourceVersion`, with the field
  manager `kueue-admission` and `ForceOwnership`. The apply has the
  admission and all conditions of `admissionManagedConditions` of the copy.
  It applies to the current object, also when the copy is old. A condition
  that the same field manager wrote before and that the copy does not have
  is removed. So the write sets `reserved`, `admitted`, `evicted`,
  `finished` and `dt` to the values of the copy after the update function.
  `metadata.generation` in the apply is not a precondition (local envtest
  `TestModelFindingPatchReservesInactive`).
- **User.** A write of a user or of the garbage collector. It applies to the
  current object (`UserWrite`).
- **Job.** The job reconciler writes the Job, with the resourceVersion of the
  Job. The Job write does not check the Workload, so the copy of the
  Workload can be old.

`MarkWrite(w)` sets `stale[w]` after each write that changes a field of
`Obj(w)`. A write that changes no field of the model is the same as no
write: the API server stores nothing new if the write changes nothing, and
else the event does not change the cache or the queue.

### The feature gates

`WorkloadRequestUseMergePatch` is Alpha and off at the ref
(`pkg/features/kube_features.go`). With the gate off, `patchStatus` uses
Server-Side Apply, and the options `WithLooseOnApply` and
`WithStrictApply` decide the kind. `WithRetryOnConflict` has an effect only
on the merge patch, so it changes nothing with the default gates. With the
gate on, a loose write is a merge patch: it sends only the changed fields,
and it retries a conflict from a new read. The model does not cover the gate
on.

## The steps

"Copy" means `seen[w]` or a copy derived from it. "Current" means the fields
of the API server, which the step can read only because it is a strict
write. Each write kind is checked against the code at the ref.

| Step | Reads | Write kind | Code that proves the kind | Checked |
|---|---|---|---|---|
| `Pop` | queue copy, cache snapshot | none (memory) | `pkg/scheduler.Scheduler.schedule` | yes |
| `Assume` | popped copy | none (memory) | `pkg/scheduler.Scheduler.assumeWorkload` | yes |
| `AssumeFails` | copy (requeue) | none (memory) | `pkg/scheduler.Scheduler.requeueAndUpdate`, `pkg/cache/queue.Manager.requeueWorkloadLocked` | yes |
| `DropAccounted` | cache | none (memory) | `pkg/scheduler.Scheduler.dropIfAlreadyAccounted` | yes |
| `RejectNoFit` | queue copy; copy (requeue) | loose | `pkg/scheduler.Scheduler.requeueAndUpdate`: `PatchAdmissionStatus(..., WithLooseOnApply(), WithRetryOnConflict())` | yes |
| `PatchSucceeds`, `PatchFails`, `PatchCommitsWithError` | popped copy (`copyDT`); copy (requeue) | loose | `pkg/scheduler.Scheduler.patchWorkloadAdmission`: `WithRetryOnConflict(), WithLooseOnApply()`; strict only if `NeedsSecondPass` (TAS, out of scope) | yes |
| `Preempt` | cache copy (`CacheCopy`) | loose | `pkg/scheduler/preemption.Preemptor.IssuePreemptions`: `workload.Evict(..., WithEvictLooseOnApply(), WithEvictRetryOnConflict())` | yes |
| `HandleEvent` | `seen[w]` and current | none (memory) | `pkg/controller/core.WorkloadReconciler.handleUpdate`, `handleDelete` | yes |
| `AdmitAfterChecks` | copy = current | strict | `pkg/controller/core.WorkloadReconciler.syncAdmittedCondition`: `PatchAdmissionStatus` with the default options | yes |
| `Evict` | copy = current | strict | `pkg/controller/core.WorkloadReconciler.reconcileQuotaReserved`: `workload.Evict` with the default options (`StrictApply: true` in `defaultEvictOptions`) | yes |
| `UnreserveOnQueueStop` | copy = current | strict | `pkg/controller/core.WorkloadReconciler.markUnadmitted`: `PatchAdmissionStatus` with the default options | yes |
| `EvictInactive` | copy = current | strict | `pkg/controller/core.WorkloadReconciler.reconcileInactive`: `workload.Evict` with the default options, or `clientutil.PatchStatus` (strict by default) | yes |
| `TriggerDeactivation` | copy = current | strict | `pkg/controller/core.WorkloadReconciler.triggerDeactivation`: `PatchAdmissionStatus` with the default options | yes |
| `DeactivateByTarget` | copy = current | strict | `pkg/controller/core.WorkloadReconciler.reconcileActive`: `clientutil.Patch` (strict by default) | yes |
| `Deactivate`, `Reactivate`, `DeleteWorkload` | none | user | `@env: user` | n/a |
| `StartJob` | job copy (`JobCopy`) | Job | `pkg/controller/jobframework.JobReconciler.startJob`: `clientutil.Patch` of the Job | yes |
| `StopJob` | job copy (`JobCopy`) | Job | `pkg/controller/jobs/job.Job.Stop`: `clientutil.Patch` of the Job | yes |
| `FailToStart` | copy = current | strict | `pkg/workload.Finish`: `PatchAdmissionStatus` with the default options | yes |
| `MarkFinished` | copy = current | strict | `pkg/workload.Finish` | yes |
| `ReleaseAfterEviction` | copy = current | strict | `pkg/controller/jobframework.JobReconciler.clearAdmissionAfterEviction`: `PatchAdmissionStatus` with the default options | yes |
| `ReleaseDeleted` | copy = current | strict | `pkg/workload.RemoveFinalizer`: `client.Update` | yes |
| `DeleteCQ`, `ReconcileDeletedCQ`, `HandleCQDelete` | ClusterQueue, cache | not a Workload write | `pkg/controller/core.ClusterQueueReconciler.Reconcile` | yes |
| Job controller and kubelet steps | Job, Pods | not a Workload write | `@env: kubernetes` | n/a |

The job reconciler and the Workload reconciler read the current Job. The Job
writes are strict on the Job, so a Job write from an old copy of the Job
fails, but a read of `status.active` can still be old (see "What stays out").

## Scheduler and TAS fit checks

The quota and TAS checks share the Controllers event path. Each check
compares a scheduler decision with the state that the API already holds.
The witnesses require a rejection after a finish write and before its
event. The correct configurations check that both Workloads finish.

- `MCControllers.scheduler-copy.cfg` makes quota the limit. See
  [Quota decisions with a stale Workload copy](scheduler.md#quota-decisions-with-a-stale-workload-copy).
- `MCControllers.tas-copy.cfg` gives enough quota and limits the node to
  one slot. See [First-pass placement with a stale Workload copy](tas.md#first-pass-placement-with-a-stale-workload-copy).

## What the mechanism removes

- Model limit 1 (one handled event per write): writes can stack before
  `HandleEvent`. The handler then gets one event for all of them, or one
  event for each write that `hist[w]` keeps (see "What stays out").
- Model limit 2 (the job reconciler and the Workload reconciler read the
  current state): they read `seen[w]`. The Workload reconciler writes only
  strict writes, so this changes the result only for the job reconciler.
- Model limit 4 (the snapshot is the current cache, except with
  `CQDeletion`): `Pop` takes the snapshot in all configurations, and
  `Assume` comes in a later step.
- Model limit 7 (stale writes keep `Finished`): every loose write sets
  `finished` and `dt` from its copy.

## New findings

The mechanism made three new orders of events reachable in the correct
configurations. All three come from the code, not from the mechanism:

- Finding 11 (`JobCopy`): the job reconciler starts the Job of a Workload
  that the preemptor evicted, from an admitted copy that is older than the
  eviction. The contract (`Lifecycle!StartJob`) needs an admitted Workload
  that is not evicted. Override: `JobReadsCurrent`.
- Finding 12 (`PreemptApplies`): the preemptor evicts a Workload that
  finished after its cache copy. The loose apply removes `Finished` (the
  same field manager wrote it), and the quota counts again. Override:
  `PreemptAppliesIfNotFinished`.
- Finding 13 (`PreemptAdmitted`): with AdmissionChecks, the preemptor
  evicts a Workload that the Workload reconciler admitted after the cache
  copy. The loose apply removes `Admitted` (`syncAdmittedCondition` wrote
  it with the same field manager). The contract keeps `Admitted` in an
  eviction (`Lifecycle!Evict`). Override: `PreemptKeepsAdmitted`.

Each finding has a finding configuration that keeps the code behavior and
fails on `ContractSpec`: `finding-job-reads-stale-copy`,
`finding-preempt-finished` and `finding-preempt-drops-admitted`. The
reports are drafts in `findings/`.

## The inductive invariant

`IndInv` has a second group of lemmas for each Workload, `CopyLemmas`.
They say how `seen[w]` relates to the object:

- If `~stale[w]`, then `seen[w] = Obj(w)`.
- A pending copy: only the admission patch reserves quota (then the cache
  entry is assumed and no patch is in flight), and only the strict
  eviction of an inactive Workload sets `Evicted`.
- A copy with a reservation: the cache charges `w` (`CacheLemma`), no
  patch is in flight, and only a release or the removal of the finalizer
  removes the reservation.
- A finished copy: the object is finished, with the same reservation,
  `Admitted` and `Evicted`.
- An assumed cache entry has a pending copy, and a synced entry has a copy
  with a reservation. A Workload in the heap or in the inadmissible list
  has an admissible copy.

The old lemma "the cache charges every reserved Workload" follows from
these lemmas. `CacheLemma` now says "the cache charges every Workload whose
copy has a reservation", and `MCControllers.broken-inductive-lemma.cfg`
shows that it is necessary. A global lemma says that a popped Workload
fits in the snapshot: no step adds usage to the cache between `Pop` and
`Assume`.

`MCControllers.tla` builds the start states in two parts: first the
records without the copy that satisfy `ObjInv`, then each copy and
`stale` value. This keeps the start states small (586,075 without
AdmissionChecks and 483,315 with them, after symmetry).

## What stays out

- With `WatchHistory = 0` (all configurations except the two `watch`
  configurations and their witness), the handler gets one event
  for all writes since `seen[w]`. In Kueue, the informer delivers one
  event for each write; only a relist gives one event for several writes.
  With `WatchHistory = 1`, the informer keeps one older object in
  `hist[w]` and delivers it first (`Delivered`). A write that finds
  `hist[w]` full joins the writes before and after it, and `WatchRelist`
  drops `hist[w]`.
- The informer store and the event handler move together. In Kueue, the
  store moves first, so a direct read can return a newer object than the
  handler got.
- The job reconciler reads the current Job: no informer copy of the Job.

The first two items are model limit 9 in `docs/roadmap.md`.

## Measurements

All runs use `make tlc` with `TLC_HEAP=3g` and `TLC_WORKERS=8`, one run at
a time, on 2026-12-21. "Before" is the model at the commit before this
change. "Lag" is the value of the constant `InformerLag` at that time.
A later change deleted the constant (see "The lag in all
configurations").

| Configuration | Before: distinct states | After: distinct states | Lag | After: time |
|---|---|---|---|---|
| `MCControllers.cfg` | 32,376 (43 s) | 145,876 | TRUE | 5 min 34 s |
| `MCControllers.checks.cfg` | 31,549 | 127,732 | TRUE | 5 min 1 s |
| `MCControllers.progress.cfg` | 540 | 488 | TRUE | 1 s |
| `MCControllers.terminating.cfg` | 134,496 (with liveness) | 529,600 (safety only) | TRUE | 22 s |
| `MCControllers.terminating-liveness.cfg` | new | 43,322 | TRUE | 69 s |
| `MCControllers.three.cfg` | 6,826,996 (about 7 min) | 11,504,048 | FALSE | 8 min 13 s |
| `MCControllers.deletion.cfg` | 134,221 | 958,148 | TRUE | 76 s |
| `MCControllers.cqdeletion.cfg` | 116,396 | 454,500 | TRUE | 15 s |
| `MCControllers.podsready.cfg` | 128,501 | 620,776 | TRUE | 27 s |
| `MCControllers.deletion-liveness.cfg` | 25,848 | 38,588 | FALSE | 4 min 1 s |
| `MCControllers.cqdeletion-liveness.cfg` | 22,156 | 23,717 | FALSE | 34 s |
| `MCControllers.podsready-liveness.cfg` | 23,633 | 27,900 | FALSE | 2 min 10 s |
| `MCControllers.inductive.cfg` | 334,714 start states (4 to 9 min) | 483,315 start states | TRUE | 1 min 17 s |
| `MCControllers.inductive-nochecks.cfg` | 334,714 start states | 586,075 start states | TRUE | 1 min 27 s |

`MCControllers.cfg` grows about 4.5 times. Most of its time is the
liveness check.

The full `make check` (72 configurations) took 2,350 s (39 min 10 s). Before
this change, the sum of the single runs was about 46 minutes (68
configurations).

## The lag in all configurations

On 2026-12-22, a later change deleted the constant `InformerLag`. All
configurations now have the informer lag, because it is Kueue behavior.
The same change added the preemption expectations (`preemptExpected`),
which make the liveness configurations about 65% larger.

To keep each run short, the change did these steps:

- `MCControllers.three.cfg` uses `SYMMETRY Symmetry`. It checks only
  safety properties and the refinement, and no step depends on the name
  of a Workload. Without the symmetry, the run did not end in 30 minutes
  (33 million states, 4.9 million on the queue).
- The liveness properties of `WorkloadDeletion` are in 3 configurations,
  and the ones of `WaitForPodsReady` are in 2. In one configuration, the
  liveness check of `WorkloadDeletion` did not end in 36 minutes.
- TLC uses 16 workers and `-lncheck final` (the liveness check runs one
  time, after the state search).
- `make check` skips the 6 long configurations. `make check-full` runs
  all 75 configurations.

| Configuration | Distinct states | Time |
|---|---|---|
| `MCControllers.cfg` | 258,368 | 8 min 43 s |
| `MCControllers.checks.cfg` | 248,692 | 8 min 31 s |
| `MCControllers.three.cfg` (long) | 27,268,012 | 27 min 25 s |
| `MCControllers.deletion-liveness.cfg` (long) | 206,621 | 16 min 38 s |
| `MCControllers.deletion-liveness-queue.cfg` (long) | 206,621 | 11 min 47 s |
| `MCControllers.deletion-liveness-release.cfg` (long) | 206,621 | 18 min 52 s |
| `MCControllers.podsready-liveness.cfg` (long) | 159,972 | 13 min 58 s |
| `MCControllers.podsready-liveness-queue.cfg` (long) | 159,972 | 8 min 5 s |
| `MCControllers.cqdeletion-liveness.cfg` | 123,052 | 3 min 31 s |
| `MCControllers.terminating-liveness.cfg` | 75,874 | 1 min 57 s |
