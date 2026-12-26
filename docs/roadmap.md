# Roadmap

## The plan: three levels

The features to model later are elastic jobs, partial admission, partial
scale-up, partial preemption, Concurrent Admission and TAS. They all change
the same base facts: the count that a Workload asks for, the count that the
admission grants, the quota that the cache charges, and the Pods that run.
So the models build in three levels. Each level must keep the properties of
the level below it.

| Level | Spec | Question | State |
|---|---|---|---|
| 1. Contract | `tla-plus/Lifecycle/` | What must Kueue guarantee for every Workload? | Done. |
| 2. Controllers | `tla-plus/Controllers/` | Does the real architecture keep the contract, with stale caches and separate writes? | In progress: 21 open findings, 11 model limits. |
| 3. Features | `tla-plus/ElasticJob/`, then the others | Does the feature keep the contract and its own rules? | In progress: elastic jobs and the partial scale-up, 8 open findings (E1 to E4, E6 to E9), 9 model limits. |
| 3. Features | `tla-plus/Scheduler/` | Does the quota decision of the scheduler keep the quota of the Cohort, the limits and the contract? | In progress: 1 open finding (S1), 6 model limits (`docs/scheduler.md`). |
| 3. Features | `tla-plus/Preemption/` | Does the preemptor evict only what the policies allow, without a loop, also when priorities change, and keep the contract? | In progress: 4 open findings (S1, the same code as in `Scheduler`; P1, the Fair Sharing loop; P2, a classical loop with `reclaimWithinCohort: Any`; P3, the release of a partial preemption does not retry the inadmissible Workloads), 9 model limits (`docs/preemption.md`). |

### Level 1: the contract (done)

`Lifecycle.tla` models the Workload lifecycle at the level of atomic steps:
reservation, AdmissionChecks, eviction, deactivation, job start and stop,
Pod start and stop, completion, a Job that cannot start, and the deletion
of a Workload by a user (constant `WorkloadDeletion`). Each component sees
the current state.

| Property | Kind | Rule |
|---|---|---|
| `QuotaSafety` | invariant | The charged quota never exceeds the nominal quota. Only without quota changes. |
| `CapacitySafety` | invariant | The running Pods never exceed the nominal quota, or the charged quota after a decrease of the quota. |
| `ReserveWithinQuota` | step property | The charged quota rises only to a value within the current nominal quota. With quota changes, this replaces `QuotaSafety`. |
| `RunOnlyWithinAdmission` | invariant | Pods run only while their quota is charged, up to the admitted count. |
| `RunOnlyWhenAdmitted` | invariant | A Job runs only for an admitted Workload, or while Kueue stops it after an eviction. |
| `ConditionsConsistent` | invariant | `Admitted` needs `QuotaReserved`; `QuotaReserved` and `status.admission` agree. `Finished` does not need a done Job: a permanent start failure sets `Finished` (reason `FailedToStart`). |
| `IndInv` | inductive invariant | All of the above plus lemmas. Each step keeps it. |
| `FinishedIsTerminal` | step property | A finished Workload never gets a new reservation. |
| `InactiveNeverReserved` | step property | An inactive Workload never gets a new reservation (issue #6711). |
| `InactiveNeverAdmitted` | step property | An inactive Workload never becomes `Admitted`. |
| `UnchargeOnlyWhenDrained` | step property | Quota becomes free only when the Job has no running Pods. |
| `EvictionCompletes` | liveness | An evicted Workload eventually frees its quota. |
| `JobCompletionFreesQuota` | liveness | The quota of a done Job is eventually free. |
| `DeactivationFreesQuota` | liveness | A Workload that stays inactive eventually frees its quota. |
| `DeletionFreesQuota` | liveness | A deleted Workload eventually frees its quota. Kueue releases it only when the Job is stopped and has no running Pods (`CanRemove`). |
| `Progress` | liveness | Without disruptions, every Workload finishes, also under contention. |
| `AdmittedOnlyWhenChecksReady` | step property | A Workload becomes `Admitted` only when all its AdmissionChecks are `Ready` (with the tracked check states, `CheckNames`). |
| `EvictionResetsChecks` | step property | Each eviction sets all AdmissionChecks to `Pending` (`ResetChecksOnEviction`). |
| `RetryEvictsWorkload` | liveness | A reserved Workload with a `Retry` check is eventually evicted, unless the check changes. |
| `RejectedDeactivates` | liveness | An active Workload with a `Rejected` check and a reservation or an eviction is eventually deactivated. |

Quota changes (`QuotaValues`, default `{Quota}`): the variable
`nominalQuota` is the nominal quota of the ClusterQueue now. A user, or a
DynamicQuotaOrchestrator through `status.effectiveQuotas`, sets a value
of `QuotaValues` at any time (`ChangeQuota`). `Fits` uses the current
value. Kueue does not evict an admitted Workload when the quota goes
below the usage: the ClusterQueue event handler only updates the cache
and requeues the inadmissible Workloads (`ClusterQueueReconciler.Update`,
the integration test "Should reclaim quota only through preemption after
nominal quota is reduced below usage", PR #15620, and PR #14598). So
`QuotaSafety` holds only without quota changes. The rules with quota
changes are `ReserveWithinQuota` (a new reservation fits the current
quota) and `CapacitySafety` (the running Pods stay within the nominal
quota or within the charged quota). `IndInv` bounds the usage by the
largest value of the quota (`UsageBound`). The configurations
`MCLifecycle.quota.cfg`, `MCLifecycle.quota-liveness.cfg` and
`MCLifecycle.inductive-quota.cfg` check it. The lower-level and feature
specs keep the quota constant (`nominalQuota <- Quota`).

A Job with an external controller (`ExternalJobs`, default `{}`): the
Job has `spec.managedBy: kueue.x-k8s.io/multikueue`, so its Pods run in a
worker cluster, and `running` is the copy of `status.active` of the remote
Job. For such a Job, the contract allows two more steps, and keeps all
rules for the other Jobs:

- `PodMayStart`: the copy of `status.active` can rise while the Job is
  suspended, up to the admitted count. The quota must be charged.
- `CanComplete`: the copy of the terminal condition can come while
  `status.active` is 0, while the quota is charged.

To keep `RunOnlyWithinAdmission`, `FailToStart` and `UnreserveOnQueueStop`
wait for a copy of 0 (`ExternalDrained`, a model requirement). The lemma of
`IndInv` about a Workload that is not admitted, and `DrainLemma`, do not
apply to such a Job. `MCLifecycle.external.cfg` (safety) and
`MCLifecycle.inductive-external.cfg` check it, with one external Job and
normal Jobs. The liveness of such a Job depends on the worker cluster, so
`MultiKueue` checks it.

For deactivation, `QuotaSafety` and `CapacitySafety` are model
requirements, not confirmed upstream intent. The scheduler cache drops an
inactive Workload at once, on purpose
(`pkg/cache/scheduler/cache.go:1009`), and issue #7480
(<https://github.com/kubernetes-sigs/kueue/issues/7480>) calls
deactivation a quota release. For eviction and preemption, they are
upstream intent (`reconcileEvicted`, PR #15661).

Model limits of level 1. Each limit removes behaviors:

1. The `ReclaimablePods` gate (Beta, on by default) applies only in the
   reclaim configurations (`ReclaimablePods <- ReclaimablePodsOn`). There,
   a Pod of a running batch/v1 Job succeeds one at a time, and Kueue
   writes `status.reclaimablePods` in a separate step. The charge is the smaller
   of the admitted count and the PodSet count minus the reclaimable count. The other configurations
   keep the old behavior: all Pods complete in one step, and the quota
   stays charged at the full count until `Finished`. The reclaim
   configurations have no partial admission in `Controllers`, no Indexed
   Jobs, no elastic slots and no Pod groups. The `Controllers` inductive
   check with reclaim uses one Workload. The queue liveness check uses
   two Jobs with no disruptions. A separate liveness check uses one Job
   and includes eviction.
2. The Job gets `Complete` in the step in which its last active Pod ends.
   In Kubernetes, a suspended Job gets `SuccessCriteriaMet` first, and
   `Complete` only after its terminating Pods are gone. Then Kueue can
   release the quota before the Job is `Complete`. This belongs to the
   terminating Pods, which the contract does not count.
3. `StopJob` is write 1 of `Job.Stop` (batch/v1 does three API writes).
   The contract does not track write 3, after which Kueue sees the Job as
   suspended. On Kubernetes 1.36 and later, write 3 waits for
   `status.active = 0`; `Controllers` models it (`StopWaitsForPods`). The
   contract allows the steps of Kueue already after write 1, which is
   more than Kueue does.
4. Workload deletion: the Job stays, and the job reconciler does not
   create a new Workload for it. A user cannot delete a finished Workload.
   A deleted Workload can still get a reservation from an admission patch
   in flight; the contract allows this, and `CanStart` keeps its Job
   suspended. `MCLifecycle.deletion.cfg` uses two Workloads: with three,
   the liveness check takes more than 10 minutes.

### Level 2: the controllers (in progress)

`tla-plus/Controllers/Controllers.tla` splits the state into what each
component sees and writes:

- The API server holds the Workload and the Job. These variables have the
  same names as in `Lifecycle`.
- The informer holds one copy of each Workload (`seen`), and every
  controller reads it. The informer delivers the writes later
  (`HandleEvent`). Then the Workload event handler
  (`WorkloadReconciler.handleUpdate`) updates the scheduler cache and the
  queue. Writes can stack before the informer delivers them. The design
  is in `docs/informer-copy.md`.
- The scheduler pops a Workload and checks the quota in its snapshot
  (`Pop`). It assumes the Workload in the cache (`Assume`). A goroutine
  then sends the admission patch. The patch can fail before or after the
  API server commits it.
- A Workload that does not fit goes to the inadmissible list of the
  ClusterQueue (`RejectNoFit`). The scheduler then writes
  `QuotaReserved=False` from its copy. The event handler moves the
  inadmissible Workloads back to the heap when another Workload finishes,
  becomes inactive, or goes back to pending.
- The preemptor evicts a Workload from its cache copy (`Preempt`). It
  does not evict the same Workload again until it observes the eviction
  (`preemptExpected`, the store `preemptionExpectations`): the preemptor
  sees the evicted copy (`ObservePreemption`), the event handler adds the
  Workload to the queue or deletes it, or the admission patch of the
  Workload succeeds.
- The job reconciler releases the quota when `status.active` of the Job is
  0. The Job controller can write `status.active` later than the Pods
  change. Deleted Pods can terminate for some time.
- `Job.Stop` keeps the stopping annotation until its write 3 succeeds
  (`stopping`). With `StopWaitsForPods` (Kubernetes 1.36 and later, the
  default of the model), the API server rejects write 3 while
  `status.active > 0`, so Kueue sees the Job as suspended (`IsSuspended`)
  only after its Pods stop.

With the default gates, every status write of Kueue to a Workload is a
Server-Side Apply with the field manager `kueue-admission`. A strict write
has the resourceVersion of the copy, so the API server rejects it if the
Workload changed after the copy. The Workload reconciler and the job
reconciler write this way. A loose write has no resourceVersion: the
admission patch, the NoFit write and the eviction of the preemptor. A
loose write applies also when the Workload changed after the copy, and it
sets all admission conditions to the values of the copy. Findings 2, 3
(second outcome), 5, 6, 10, 12, 13 and 14 come from this. Finding 11 comes
from a read of the copy before a write to another object (the Job).

The refinement check (`PROPERTY ContractSpec`, with
`Contract == INSTANCE Lifecycle`) shows that each step of the controllers is
a step of the contract. The key lemma is `CacheCoversReservations`: the
cache charges every Workload that has a reservation in the API server.
With `SnapshotQuotaSafety`, it gives the contract `QuotaSafety`, although
the scheduler never reads the API server. `QueueHoldsAdmissible` checks
that the queue never loses an admissible Workload: it is in the heap or in
the inadmissible list. `InadmissibleRetried` checks that a Workload does
not wait in the inadmissible list for good while the free quota in the
cache covers it. It needs `SchedulerFairness` (the scheduler keeps popping
the heap), so the correct configurations check
`InadmissibleRetriedIfSchedulerFair` (`SchedulerFairness =>
InadmissibleRetried`) under `Spec`. The other liveness properties of
`Controllers` also have the fairness that they need in the property, not
in the specification (`ReleaseFairness` in `MCControllers.tla`): with all
of `FairSpec`, the liveness check took up to 27 minutes for each
configuration (`docs/check-performance.md`).

The deadlock check is vacuous under `Spec` and `FairSpec`, in both specs.
In `Lifecycle`, `Deactivate(w)` or `Reactivate(w)` is enabled in every
state. In `Controllers`, `HandleEvent(w)` is enabled if `stale[w]`, and
`Deactivate(w)` or `Reactivate(w)` is enabled. Only the progress configurations get a
useful deadlock check. The liveness properties check the waits.

`MCControllers.terminating.cfg` checks the refinement and the safety
properties with `TerminatingPods = TRUE`.
`MCControllers.terminating-liveness.cfg` checks the liveness properties
with smaller bounds (quota 1, count 1, no patch failures). Their
constraint `TerminatingBound` cuts the runs where a Job runs and stops
again while more than `MaxCount` Pods of the Job terminate.

Three extensions have their own constant. All other configurations set
them to `FALSE`, so their results do not change. The fairness of each
extension (`ExtensionFairness`) applies only if its constant is `TRUE`.
TLC evaluates the constant first, so an extension that is off does not make
the liveness check slower.

- `WorkloadDeletion`: a user deletes a Workload. `ReleaseDeleted` removes
  the finalizer, and the delete event removes the Workload from the cache
  and from the queue (`gone`). `MCControllers.deletion.cfg` checks the
  safety properties, and `MCControllers.deletion-liveness.cfg` checks the
  liveness properties and `ContractDeletionFreesQuotaIfFair`.
- `CQDeletion`: a user deletes the ClusterQueue. The ClusterQueue
  reconciler marks the ClusterQueue as terminating and removes the
  finalizer when the cache has no Workload of it. The delete event removes
  the ClusterQueue from the cache and from the queue manager.
  `MCControllers.cqdeletion.cfg` checks all properties and
  `NoReservationInDeletedCQ`.
- `WaitForPodsReady`: with `backoffLimitCount = 0`, a PodsReady timeout
  sets `DeactivationTarget` (`TriggerDeactivation`), and the Workload
  reconciler deactivates the Workload (`DeactivateByTarget`). The
  preemptor can evict from an older copy without `DeactivationTarget`
  (`Preempt`, finding 10).
  `MCControllers.podsready.cfg` checks all properties and
  `DeactivationTargetKept`.
- `StopPolicies` (an operator; the default `{}` turns it off): a user
  changes the stop policy of the LocalQueue or of the ClusterQueue
  (`SetLQStop`, `SetCQStop`). The queue manager, the scheduler and the
  Workload reconciler act on it (model limit 7).
  `MCControllers.queue-stop.cfg` checks the safety properties,
  `MCControllers.queue-stop-liveness.cfg` checks `DrainEvictsIfFair`
  (`HoldAndDrain` evicts the admitted Workloads) and `StopReleasesIfFair`
  (a stopped queue releases the reservations of the Workloads that are
  not admitted), and `MCControllers.inductive-queue-stop.cfg` checks that
  `IndInv` is inductive. `MCControllers.queue-stop-two-lq.cfg` and
  `MCControllers.queue-stop-two-lq-liveness.cfg` use two LocalQueues of
  the one ClusterQueue (`LocalQueues <- TwoLocalQueues`): a stop of one
  LocalQueue changes only its own Workloads (finding 19).
- `MaxRestarts` (an operator; the default 0 turns it off): the Kueue
  manager restarts, or the leader changes (`Restart`). The new manager
  lists all objects again: its cache charges the Workloads with a
  reservation, and its queue holds the admissible Workloads
  (`RestartCacheEntry`, `RestartQueueEntry`). The scheduler state in
  memory is lost (the queue, the cache, the patches in flight, the
  preemption expectations). The admission patches that the old manager
  sent can still commit or fail at the API server (`orphan`,
  `OrphanPatchCommits`, `OrphanPatchEnds`, finding 21). A warm follower
  can take the lease with an informer that lags (`Restart(FALSE)`,
  finding 20). The new property is `CacheMatchesAPI`: after the sync, the
  cache charges a Workload exactly when the API server does.
  `MCControllers.restart.cfg` checks the safety properties, `IndInv` and
  `ContractSpec` across the restart, `MCControllers.restart-liveness.cfg`
  checks that no Workload is lost from the queue
  (`InadmissibleRetriedIfSchedulerFair`, with `QueueHoldsAdmissible`), and
  `MCControllers.inductive-restart.cfg` checks that `IndInv` is
  inductive.
- `BackoffLimit` (an operator; the default 0 keeps the deactivation at the
  first timeout): `requeuingStrategy.backoffLimitCount` of
  `WaitForPodsReady`. A PodsReady timeout under the limit evicts the
  Workload, adds 1 to `requeueState.count` and sets `requeueAt`
  (`TimeoutEvict`). The release sets `Requeued=False`. The queue keeps
  the Workload in the inadmissible list (`Parked`), and every move back to
  the heap skips it, also the move of `RequeueOnPatchFailAlways`. After
  the time passes `requeueAt`, the Workload reconciler clears it
  (`ClearRequeueAt`), then sets `Requeued=True` (`SetRequeuedActive`), and
  the event takes the Workload back to the heap. At the limit, the
  timeout sets `DeactivationTarget`. The deactivation clears
  `requeueState` (`EvictInactive`). The new properties are
  `BackoffBlocksReservation` (no reservation before the backoff ends),
  `RequeueCountBounded` (the loop of evictions and requeues ends),
  `BackoffEndsIfFair` and `InadmissibleRetriedIfSchedulerFair` (with
  `RequeueFairness`).
  `MCControllers.backoff.cfg`, `MCControllers.backoff-liveness.cfg`,
  `MCControllers.backoff-liveness-contract.cfg` and
  `MCControllers.inductive-backoff.cfg` check them with
  `backoffLimitCount = 1`.

The inductive checks use the default constants (all three extensions
off), except `MCControllers.inductive-queue-stop.cfg`,
`MCControllers.inductive-check-states.cfg`,
`MCControllers.inductive-restart.cfg` and
`MCControllers.inductive-backoff.cfg`. The correct configurations of the extensions check `IndInv` as an
invariant of the reachable states.

#### Open findings

The spec models the code. In 21 cases the code breaks the contract or
a model requirement. The correct configurations turn each case off, with a
contract override in `MCControllers.tla` or with a constant set to
`FALSE`. Each case has a finding configuration that keeps the code
behavior of that case only, and must fail. The reports are drafts in
`findings/` (gitignored). On 2026-12-21, a review confirmed cases 1 to 10
against the code at `228b26ad`, the pin before the current one. The index
of the evidence is `findings/evidence/INDEX.md`. Cases 11 to 13 came from
the informer copy (`docs/informer-copy.md`). Case 14 came from the fix of
the errata about the release for a stopped queue (`UnreserveOnQueueStop`,
2026-12-24). They have TLC traces and a check against the code at the
pin, but no envtest trace yet.
Cases 15 to 18 came from the tracked AdmissionCheck states (2026-12-25,
model limit 4). They need the tracked check states (`CheckNames`), so
only the configurations that track the states turn them off. They have TLC
traces and a check against the code at the pin, but no envtest trace yet.
Case 19 came from the second LocalQueue (2026-12-25, model limit 7), and
cases 20 and 21 from the restart of the manager (2026-12-25, model limit
10). They have TLC traces and a check against the code at the pin, but no
envtest trace yet.

| # | Finding | Code | Turned off by | Finding configuration | Rule that fails |
|---|---|---|---|---|---|
| 1 | The event handler removes an inactive Workload with a reservation from the cache at once. The Job still runs. The scheduler admits another Workload into the freed quota. | `handleUpdate`, `pkg/controller/core/workload_controller.go:1711`; `addOrUpdateWorkloadWithoutLock`, `pkg/cache/scheduler/cache.go:1001` | `DropFromCacheKeepReserved` | `finding-deactivation-frees-cache` | `QuotaSafety` |
| 2 | The scheduler pops a Workload. The user deactivates it. The first-pass admission patch is an SSA without a resourceVersion, so it reserves quota for the inactive Workload, and removes its `Evicted` condition. | `patchWorkloadAdmission`, `pkg/scheduler/scheduler.go:1382`; `patchStatus`, `pkg/workload/patching/patching.go:284` | `PatchAppliesIfActive` | `finding-patch-reserves-inactive` | `InactiveNeverReserved` |
| 3 | The API server commits the admission patch, but the scheduler gets an error. The scheduler removes the assumed Workload from the cache, and admits another Workload before the event arrives. Second outcome: a pop of the old pending copy that does not fit removes the committed reservation without an eviction, also while the Job runs. | `Scheduler.admit`, `pkg/scheduler/scheduler.go:1351`; `requeueAndUpdate`, `scheduler.go:1566` | `AmbiguousErrors = FALSE` | `finding-ambiguous-patch-error`, `finding-ambiguous-patch-nofit` | `QuotaSafety`; `RunOnlyWithinAdmission` |
| 4 | The Job controller creates a Pod, but `status.active` is still 0. Kueue evicts the Workload and releases the quota while the Pod runs. | `reconcileEvicted`, `pkg/controller/jobframework/reconciler.go:801`; `Job.IsActive`, `pkg/controller/jobs/job/job_controller.go:168` | `JobStatusLag = FALSE` | `finding-job-status-lag` | `RunOnlyWithinAdmission` |
| 5 | The preemptor evicts an assumed Workload from its cache copy. The eviction write also writes the reservation. Kueue releases it, and the late admission patch reserves the quota again without a quota check. Upstream issue #11480, scenario 2. | `Preemptor.IssuePreemptions`, `pkg/scheduler/preemption/preemption.go:533` | `EvictInFlight = FALSE` | `finding-evict-in-flight` | `QuotaSafety` |
| 6 | A Workload becomes inactive while its admission patch is in flight. The event handler deletes its assumed entry. The user reactivates it, the patch commits, and the cache does not charge it. | `handleFinishedOrInactiveWorkload`, `pkg/controller/core/workload_controller.go:1785`; `deleteWorkloadWithoutLock`, `pkg/cache/scheduler/cache.go:1079` | `DropFromCacheKeepAssumed` with `RequeueOnPatchFailAlways` | `finding-reactivation-during-patch` | `QuotaSafety` |
| 7 | `status.active` does not count terminating Pods. Kueue releases the quota while the Pods of an evicted Job terminate. | `Job.IsActive`, `pkg/controller/jobs/job/job_controller.go:168` | `TerminatingPods = FALSE` | `finding-terminating-pods` | `PodCapacitySafety` (model requirement) |
| 8 | A user deletes a Workload. The job reconciler suspends the Job and removes the finalizer in the same reconcile, without a wait for the Pods. The delete event frees the quota in the cache, and the scheduler admits another Workload while the Pods run. The same shape: `ensureMatchingWorkload` for a Job that no Workload matches. | `reconcileDeletedWorkload`, `pkg/controller/jobframework/reconciler.go:695`; `ensureMatchingWorkload`, `reconciler.go:1507` and `:1513` | `StopWaitsForPods = TRUE` (with `WorkloadDeletion`; the finding needs Kubernetes before 1.36) | `finding-workload-deletion` | `CapacitySafety` |
| 9 | The scheduler pops a Workload from the active ClusterQueue. The ClusterQueue reconciler sees an empty cache and removes the finalizer of the deleted ClusterQueue. The cache accepts the assumed Workload into the terminating ClusterQueue, and the admission patch commits a reservation in a ClusterQueue that is gone. | `assumeWorkload`, `pkg/scheduler/scheduler.go:1445`; `addOrUpdateWorkloadWithoutLock`, `pkg/cache/scheduler/cache.go:1001`; `Reconcile`, `pkg/controller/core/clusterqueue_controller.go:164` | `CQAcceptsAssumeIfActive` (with `CQDeletion`) | `finding-cq-deletion` | `NoReservationInDeletedCQ` (model rule) |
| 10 | A PodsReady timeout sets `DeactivationTarget`. The preemptor evicts the Workload from its older cache copy with a loose SSA of the same field manager, and the apply removes `DeactivationTarget`. The Workload stays active, and Kueue admits it again. The same apply also removes `requeueState` (the PodsReady backoff); the step `Preempt` does not remove it (model limit 8). | `Preemptor.IssuePreemptions`, `pkg/scheduler/preemption/preemption.go:584`; `admissionStatusPatch`, `pkg/workload/patching/patching.go:109`; `triggerDeactivation`, `pkg/controller/core/workload_controller.go:1619` | `PreemptKeepsDT` (with `WaitForPodsReady`) | `finding-stale-preemption` | `DeactivationTargetKept` (model rule) |
| 11 | The preemptor evicts an admitted Workload. Before the informer delivers the eviction, the job reconciler reads the older copy (admitted, not evicted) and starts the Job. The Job write is strict on the Job only, so the API server accepts it. The next event stops the Job again. | `reconcileSuspendedJob`, `pkg/controller/jobframework/reconciler.go:820`; `startJob`, `reconciler.go:822` | `JobReadsCurrent` | `finding-job-reads-stale-copy` | `ContractSpec` (`CanStart`) |
| 12 | The job reconciler finishes a Workload (after a permanent start error, or after the Job completes). Before the informer delivers the write, the preemptor evicts the Workload from its older cache copy. The loose SSA of the same field manager removes `Finished` and sets `Evicted`. | `Preemptor.IssuePreemptions`, `pkg/scheduler/preemption/preemption.go:590`; `Finish`, `pkg/workload/finish.go:46` | `PreemptAppliesIfNotFinished` | `finding-preempt-finished` | `ContractSpec` (`Finished` is final) |
| 13 | With AdmissionChecks, the Workload reconciler admits a Workload after its checks are Ready. Before the informer delivers the write, the preemptor evicts the Workload from its older cache copy (not admitted). The loose SSA of the same field manager removes `Admitted`. | `Preemptor.IssuePreemptions`, `pkg/scheduler/preemption/preemption.go:590`; `syncAdmittedCondition`, `pkg/controller/core/workload_controller.go:837` | `PreemptKeepsAdmitted` | `finding-preempt-drops-admitted` | `ContractSpec` (`Evict` keeps `Admitted`) |
| 14 | With AdmissionChecks, a Workload has a reservation and is not admitted. A user stops its queue, and the Workload reconciler removes the reservation without an eviction. Before the informer delivers the write, the preemptor evicts the Workload from its older cache copy. The loose SSA of the same field manager writes `status.admission` and `QuotaReserved=True` again, with `Evicted`. | `Preemptor.IssuePreemptions`, `pkg/scheduler/preemption/preemption.go:584`; `markUnadmitted`, `pkg/controller/core/workload_controller.go:1459` | `PreemptAppliesIfReserved` | `finding-preempt-after-queue-stop` | `ContractSpec` (only `Reserve` reserves quota) |
| 15 | With the tracked check states, a check controller sets `Retry` on an evicted Workload. Kueue releases the quota and requeues the Workload at once. The scheduler pops the copy with `Retry` and does not nominate it. Before its status write, the Workload reconciler sets the check to `Pending`. The loose SSA of the same field manager writes `Retry` again from the copy. | `nominateWorkload`, `pkg/scheduler/scheduler.go:1078`; `requeueAndUpdate`, `scheduler.go:1596`; `prepareWorkloadPatch`, `pkg/workload/patching/patching.go:150` | `NoFitKeepsChecks` | `finding-nofit-restores-retry` | `ContractSpec` (only a check controller sets a state other than `Pending`) |
| 16 | With the tracked check states, a Workload with `Ready` checks loses its reservation for a stopped queue, and the checks stay `Ready`. The scheduler pops the copy. A user deactivates the Workload, the Workload reconciler evicts it and sets the checks to `Pending`, and the user reactivates it. The late admission patch writes the `Ready` checks of the copy again and sets `Admitted`. | `prepareWorkload`, `pkg/scheduler/scheduler.go:1427`; `patchWorkloadAdmission`, `scheduler.go:1372`; `admissionChecksStatusPatch`, `pkg/workload/patching/patching.go:141` | `PatchKeepsChecks` | `finding-patch-restores-ready` | `ContractSpec` (`ReserveAdmits`) |
| 17 | With the tracked check states, the scheduler puts an evicted Workload with a `Retry` check in the inadmissible list. The Workload reconciler sets the check to `Pending`. Without `requeueAfterSeconds`, no other status field changes, and `PushOrUpdate` keeps the Workload in the inadmissible list while the quota is free. | `PushOrUpdate`, `pkg/cache/queue/cluster_queue.go:412`; `admissibilityStatusChanged`, `cluster_queue.go:447` | `InadmissibleLeavesOnCheckReset` | `finding-retry-stays-inadmissible` | `InadmissibleRetried` |
| 18 | With the tracked check states, a check controller rejects an evicted Workload. After the release, the Workload reconciler sets `DeactivationTarget` (`reconcileBackoff`). Before the informer delivers the write, the scheduler pops the older copy and does not nominate it. Its loose SSA of the same field manager removes `DeactivationTarget`. | `reconcileBackoff`, `pkg/controller/core/workload_controller.go:1013`; `requeueAndUpdate`, `pkg/scheduler/scheduler.go:1596`; `admissionStatusPatch`, `pkg/workload/patching/patching.go:123` | `NoFitKeepsDT` | `finding-nofit-removes-target` | `DeactivationTargetKept` (model rule) |
| 19 | With two LocalQueues, a user stops one of them, and the queue manager removes it. A Workload of the stopped LocalQueue then frees quota (it finishes, is deactivated, is released or is deleted). The event handler asks for a requeue, but the queue manager returns early because it finds no LocalQueue for the Workload. The inadmissible Workloads of the other LocalQueue wait while the quota is free. The same root cause as the open upstream issue #16526 (there, for a deleted LocalQueue). | `QueueAssociatedInadmissibleWorkloadsAfter`, `pkg/cache/queue/manager.go:1043`; `LocalQueueReconciler.Update`, `pkg/controller/core/localqueue_controller.go:333` | `RequeueFindsCQAlways` (with `StopPolicies`) | `finding-requeue-after-lq-stop` | `InadmissibleRetried` |
| 20 | The leader commits a reservation and stops. A warm follower takes the lease before its informer delivers the write. Its scheduler does not wait for a sync ("On a replica that was already running as a follower ... there is no wait"), so its cache does not charge the reservation, and it admits another Workload into the same quota. | `Scheduler.Start`, `pkg/scheduler/scheduler.go:269`; `Cache.WaitForInitialSync`, `pkg/cache/scheduler/initial_sync.go:46` | `TakeoverLagsNever` (with `MaxRestarts`) | `finding-takeover-lag` | `QuotaSafety` |
| 21 | The scheduler sends an admission patch, and the manager restarts before the API server processes it. The new manager admits another Workload. The old patch then commits: it is a loose SSA without a resourceVersion and without a quota check. | `Scheduler.admit`, `pkg/scheduler/scheduler.go:1317`; `patchWorkloadAdmission`, `scheduler.go:1386` | `OrphanPatchesStayNever` (with `MaxRestarts`) | `finding-late-patch-after-restart` | `QuotaSafety` |

The override of finding 6 has two parts. A fix that keeps the assumed
entry of an inactive Workload until the patch result must also requeue the
inadmissible Workloads when a failed patch removes the entry. Today, the
event handler of the deactivation removes the entry and requeues them in
the same step. A failed patch requeues nothing
(`Scheduler.admit`, `pkg/scheduler/scheduler.go:1354`: only
`NotifyWorkloadUpdateWatchers`, which starts status reconciles; no timer
requeues them either). Without the second part, a Workload waits in the
inadmissible list for good while the quota is free:
`MCControllers.broken-patch-fail-no-requeue.cfg`.

Finding 7 breaks no contract rule: the contract does not count
terminating Pods. `PodCapacitySafety` counts them. Its origin is a model
requirement, not upstream intent. KEP-10076 (provisional at the ref, not
implemented,
<https://github.com/kubernetes-sigs/kueue/tree/e79c27d20973ccf21853e6f220e5789a8e42dab4/keps/10076-quota-release-strategy>)
proposes to make the release point configurable.

Findings 8, 9 and 10 have envtest traces on a real kube-apiserver in a
local test (not upstream): the reports in `findings/` name the specs. For
finding 8, the restore of the Pod template in `Job.Stop` fails
while `status.active > 0` if the kube-apiserver gate
`MutableSchedulingDirectivesForSuspendedJobs` is on (Beta, on by default
from Kubernetes 1.36). This blocks the finding by accident, for
`batch/v1` Jobs only. The model has this rule since 2026-12-24
(`StopWaitsForPods`, on in the correct configurations), so
`finding-workload-deletion` sets it to `FALSE`, and the correct deletion
configurations check the code behavior of `FinalizerRemovable` itself. For finding 9, a ClusterQueue that a user creates
again charges the Workload again (`AddClusterQueue`,
`pkg/cache/scheduler/cache.go:546`), so a recreate does not overcommit.
The model does not create the ClusterQueue again.

#### Model limits, and the next steps for level 2

Each limit removes behaviors, so TLC can miss an issue. Remove them one at
a time, from the top:

1. Admission patches (2026-12-24): more than one patch of a Workload can
   be in flight. The scheduler pops a Workload again when the cache has
   no entry of it (`dropIfAlreadyAccounted`), also while a patch is in
   flight. Then the patch in flight becomes an older patch (`older`), and
   each older patch keeps its own copy of `DeactivationTarget`. The steps
   `OlderPatchSucceeds`, `OlderPatchFails` and
   `OlderPatchCommitsWithError` end an older patch. An older patch does
   not change the cache: `DeleteWorkloadIfUnchanged` compares the
   resourceVersion. After an error, `requeueWorkloadLocked` ends the
   checkout of the Workload (`forgetInflight`), also the checkout of a
   newer pop. The cache keeps the assumed entry until the event or the
   patch result removes it, so a second patch needs the code behavior of
   finding 1 or 6. `AtMostOnePatchInFlight` holds in the correct
   configurations, and `MCControllers.broken-two-patches.cfg` shows the
   second patch with the code behavior of finding 6. Still limits:
   - Older patches with the same copy are one element of `older`.
   - The older patches have no fairness.
   - An older patch does not end while the scheduler holds the Workload
     in a cycle (`queue = "nom"`).
   - `ElasticJob` keeps one patch for each slot (`ElasticPop`).
2. The liveness properties use two Workloads only, and smaller bounds
   with an extension (`WorkloadDeletion`, `CQDeletion`,
   `WaitForPodsReady`, `TerminatingPods`). The safety properties and the
   refinement also use three Workloads, with the symmetry of the
   Workloads: `MCControllers.three-active.cfg` (quota 3, no deactivation
   by the user) and `MCControllers.three-deactivation-<counts>.cfg`
   (quota 2, at most one inactive Workload at a time). All configurations
   have the informer lag.
3. The queue models BestEffortFIFO only. Two kinds of events move the
   inadmissible Workloads back to the heap: the Workload event handler,
   and `RetryInadmissible` (2026-12-24): a user changes the ClusterQueue
   (`clusterQueueSpecOrQuotaUpdated`), a ResourceFlavor
   (`flavorSchedulingFieldsChanged`), a Namespace or a LimitRange. In
   Kueue, a worker moves them some time after the request
   (`NotifyRetryInadmissible`, `workqueueRequeuer`); the model moves them
   at once. `SchedulingEquivalenceHashing` (Beta, on by default) is in the
   model since 2026-12-24: a NoFit moves the Workloads in the heap with
   the same scheduling hash to the inadmissible list (`bulkMoved`), and
   the queue puts a Workload with such a hash there until the next move
   back. In this scope, the hash is the count and the annotation
   `replacement-for` (`Hash`). Still out of scope:
   - The triggers that need state that the model does not have: a
     ClusterQueue that becomes active (a ResourceFlavor, an AdmissionCheck
     or a Topology that a user creates or deletes), Cohorts, the
     configurable preemption (`ConfigurablePreemptions`, Alpha, off), DRA
     and TAS.
   - The requeue backoff (`backoffWaitingTimeExpired`, `requeueState`),
     the namespace selector of the ClusterQueue, and the delay of the
     worker. The pop cycle of a NoFit is one step (`RejectNoFit`), so a
     move back during the cycle of the NoFit is not modeled.
   No periodic timer moves the Workloads back at the ref.
   `MCControllers.broken-no-requeue-trigger.cfg` shows that `Progress`
   depends on the event handler triggers: `RetryInadmissible` is a user
   step, so it has no fairness and is not in `ProgressNext`.
4. The AdmissionCheck states (2026-12-25): by default, the model does not
   track them (`CheckNames = {}` in `Lifecycle`). The reservation write
   then never sets `Admitted`, and only `AdmitAfterChecks` sets it. The
   configurations `MCControllers.check-states*.cfg` track one or two
   checks (`CheckNames <- [Lifecycle] OneCheck`): a generic check
   controller sets any state of a reserved Workload (`SetCheckState`); the
   Workload reconciler admits, evicts for `Retry` (`EvictOnRetry`), resets
   a late `Retry` (`ResetRetryChecks`) and deactivates for `Rejected`
   (`TargetOnReject`); the scheduler does not nominate a copy with a
   `Retry` or `Rejected` check (`RejectFailedChecks`), and the admission
   patch sets `Admitted` when all checks of its copy are `Ready`. This
   found the open findings 15 to 18. The liveness check of
   `InadmissibleRetried` with the tracked checks
   (`InadmissibleRetriedIfChecksFair`) assumes that a user eventually
   stops changing `spec.active` (`ActiveSettles`), and it uses one
   Workload: with two, the run took more than 17 minutes. Still limits: the
   duration of the requeue backoff of a `Retry` check
   (`requeueAfterSeconds`, `RequeueAt`) is not modeled. The release after
   a `Retry` eviction sets `Requeued=False`, and the Workload reconciler
   sets `Requeued=True` after the checks are reset (`SetRequeuedActive`).
   The checks of a
   ClusterQueue do not change (`reconcileSyncAdmissionChecks`), and the
   `onFlavors` filter is not modeled. The built-in check controllers
   (ProvisioningRequest, MultiKueue) and the admission gate annotation
   (`AdmissionGatedBy`, Beta) are not modeled. `ElasticJob`, `TAS`,
   `Preemption`, `Scheduler` and `ConcurrentAdmission` use the abstract
   check states. The inductive check with the tracked states uses one
   Workload.
5. With `TerminatingPods`, the Pods that a suspended Job deletes in the
   step `JobComplete` do not terminate first.
6. Workload deletion: the job reconciler does not create a new Workload
   for the Job (`handleJobWithNoWorkload`). The stop of the Job
   (2026-12-24): with the constant `StopWaitsForPods` (Kubernetes 1.36
   and later, the gate `MutableSchedulingDirectivesForSuspendedJobs` on),
   the API server rejects write 3 of `Job.Stop` while `status.active > 0`
   (https://github.com/kubernetes-sigs/kueue/issues/18004). The Job keeps
   the stopping annotation (`stopping`), Kueue does not see it as
   suspended (`IsSuspended`), and `StopJob` runs again after the Pods
   stop. So the finalizer of a deleted Workload stays until
   `status.active = 0`, and finding 8 needs `StopWaitsForPods = FALSE`.
   The correct configurations set `TRUE`, the version of the pin
   (Kubernetes 1.37). `MCControllers.witness-stop-waits-for-pods.cfg`
   shows the Pods that stop while the Job keeps the annotation. Still
   limits:
   - Write 2 of `Job.Stop` (`status.startTime`) is part of write 1.
   - The model has only `batch/v1` Jobs. The rule does not apply to the
     other integrations (JobSet, Pod groups).
   - The open PR https://github.com/kubernetes-sigs/kueue/pull/18005
     changes the order of the writes. When it merges, port it.
7. Queues: one ClusterQueue, and one LocalQueue by default (the
   configurations `MCControllers.queue-stop-two-lq*.cfg` and
   `finding-requeue-after-lq-stop` have two). The ClusterQueue is
   not created again after its deletion. By default, the stop policy
   (`Hold`, `HoldAndDrain`) is not a variable: the Workload reconciler
   can write a stop to a Workload at any time (`UnreserveOnQueueStop` for
   a Workload that is not admitted, and `Evict` for an admitted Workload
   with `HoldAndDrain`). Since 2026-12-25, the configurations
   `MCControllers.queue-stop*.cfg` track the stop policies of both queues
   (`StopPolicies <- AllStopPolicies`). A user changes them at any time
   (`SetLQStop`, `SetCQStop`). The queue manager removes the Workloads of
   a stopped LocalQueue and adds them again at the restart
   (`ResumeQueue`). The scheduler takes no head from a stopped
   ClusterQueue. The Workload reconciler removes the reservation only for
   a stopped or deleted queue (`QueueBlocks`), and evicts an admitted
   Workload for `HoldAndDrain` (`DrainOnQueueStop`). The new properties
   are `DrainEvicts` and `StopReleases` (liveness), and
   `QueueHoldsAdmissible` while the LocalQueue is not stopped. Still
   limits:
   - Since 2026-12-25, the model tracks the `Requeued` condition after a
     `HoldAndDrain` eviction (`bo` is `"lq"` or `"cq"`). After the restart
     of the queue, the Workload reconciler sets `Requeued=True`
     (`SetRequeuedLQ`, `SetRequeuedCQ`), and only then does the queue pop
     the Workload.
   - No deletion of the LocalQueue, and no stop of a deleted ClusterQueue.
   - The configurations with the stop policies do not track the check
     states, and the inductive check uses one Workload.
   - The nominal quota of the ClusterQueue is constant
     (`nominalQuota <- Quota`). `Lifecycle` models a change of the quota
     (`ChangeQuota`). In `Controllers`, a change needs the quota in the
     API server and in the scheduler cache (the ClusterQueue event handler
     updates the cache), and the requeue of the inadmissible Workloads on
     each change of the quota (`ClusterQueueReconciler.Update`,
     `Manager.UpdateClusterQueue`). The new variable touches each step of
     the spec, so it is not done yet. The feature specs also keep the
     quota constant.
8. WaitForPodsReady: by default, `backoffLimitCount = 0`, so a PodsReady
   timeout sets `DeactivationTarget` and never evicts. Since 2026-12-25,
   the configurations `MCControllers.backoff*.cfg` set
   `backoffLimitCount = 1` (`BackoffLimit`, see the list of extensions).
   Still limits:
   - The model does not track `PodsReady`: a timeout can happen at any
     time for an admitted Workload.
   - The model has no time: the end of a backoff is a step
     (`ClearRequeueAt`). The backoff duration, the timestamp mode
     `Creation`, a null `backoffLimitCount` (no limit), `recoveryTimeout`
     and `maximumExecutionTimeSeconds` are not modeled.
   - Since 2026-12-25, the model tracks `Requeued=False` after each
     eviction that is not a preemption (`EvictFor`; errata draft
     `2026-12-25-controllers-requeue-after-check-eviction`). Only a
     preemption requeues at once (`IsRequeuedOnEviction`). The reason
     `NodeFailures` is not modeled. For a reserved Workload, `bo` holds
     the value that the release will write, not the current condition.
   - The loose apply of the preemptor from an older copy does not remove
     `requeueState` in the model (see finding 10).
   - The backoff configurations have no AdmissionChecks, stop policies,
     deletion or restart, and the inductive check uses one Workload.
9. The informer (2026-12-24): with the constant `WatchHistory` above 0,
   the informer delivers each write of a Workload as its own update, as a
   watch without errors does (client-go `DeltaFIFO` and
   `sharedIndexInformer.HandleDeltas`). `hist[w]` keeps at most
   `WatchHistory` older objects. If a write finds `hist[w]` full, the
   informer delivers the writes before and after it as one update, as
   after a relist. `WatchRelist` drops all older objects, as a relist
   after a watch error does. `MCControllers.watch.cfg` and
   `MCControllers.watch-checks.cfg` check the safety properties, `IndInv`
   and `ContractSpec` with `WatchHistory = 1`. Both are long: only `make
   check-full` runs them. `make check` runs
   `MCControllers.witness-event-from-history.cfg`, which shows an update
   from an older object. Still limits:
   - The other configurations use `WatchHistory = 0`, and the inductive
     check covers only that value.
   - `WatchRelist` drops all older objects. It does not keep the objects
     that the `DeltaFIFO` already holds.
   - The informer store and the handler change in one step: no
     controller reads a store that is newer than the last handled event.

10. The restart of the manager (2026-12-25, `MaxRestarts`): at most one
   restart in a run. Only the admission patches outlive the old manager
   (`orphan`); its other writes are done before it stops. The new leader
   of a change of the leader gets the copies of the old leader, as one
   possible lag: the model does not have two separate informers. The
   restart configurations have no stop policies, deletion,
   WaitForPodsReady or tracked check states. `ElasticJob` has no restart.

The informer copy removed four earlier limits: the handler handled each
write before the next write; the reconcilers read the current state; the
snapshot was the current cache (except with `CQDeletion`); and the writes
from a copy kept `Finished`. `docs/informer-copy.md` lists them.

### Level 3: the features

Each feature spec extends level 2 and checks its own rules plus the
contract. Some features need the contract to grow first:

| Feature | Needs in the contract |
|---|---|
| Elastic jobs (first) | A count that changes after admission; several Workloads (slices) for one Job. |
| Partial admission | An admitted count between `minCount` and `count`. Done for `Scheduler` (`MinCount`). |
| Partial scale-up | Both of the above. |
| Partial preemption | Priorities, a preemption policy, and a shrink of an admitted count. The priorities and the policies are in `Preemption`, not in the contract. The shrink is the contract step `ShrinkAdmission`; the eviction of a Pod reuses `PodFail` (`docs/preemption.md`). |
| Concurrent Admission | Several ResourceFlavors; Variant Workloads for one Parent Workload. |
| TAS | A Pod that fails while the Job runs (`PodFail`). The topology domains and the node capacity stay in the TAS spec. |

Grow the contract only when the first feature needs it.

### Level 3: elastic jobs (in progress)

The contract grew for the elastic jobs (`tla-plus/Lifecycle/Lifecycle.tla`):

- The constant `ElasticSlices` is a sequence of sequences of slots:
  `ElasticSlices[k]` lists the Workloads (slices) of the elastic Job `k`,
  in creation order. `ElasticJobs` is the set of the elastic Jobs (the
  first slot of each one), `JobOf(w)` is the first slot of the sequence
  of `w`, and `SlicesOf(j)` gives the slots of the Job `j`. The other
  Workloads keep the behavior of level 1. The configurations without
  elastic jobs use `NoElasticSlices`, and their state counts do not
  change.
- New variables: `created` (the slot exists), `replFor` (the annotation
  `workload-slice-replacement-for`) and `parallelism` (the Pod count that
  the user asks for).
- New steps: `Scale` (the user changes `parallelism`), `CreateSlice`,
  `ResizeSlice` and `RetireSlice` (Kueue finishes a slot).
- The charge of a slot is its admitted count, capped at its current
  count. The charge of the Job (`JobCharge`) is the largest charge of its
  slots, not the sum. `Usage` adds the charge of each elastic Job: the
  slice tracker of the cache keys a chain by the owner of the slots
  (`sliceChainKey`).
- A scale-down of a slot with a reservation lowers the charge at once,
  before the Job controller deletes the extra Pods (`CanResize`). This is
  the intent upstream (KEP-77, Story 1; PR #6395, issue #6384). So the
  running Pods of a Job are bounded by its admitted count
  (`JobAdmittedCount`), not by its charge, and `CapacitySafety` allows
  the quota that a scale-down freed (`ScaleDownFreed`). Without an
  elastic Job, these rules do not change.
- A slot starts the Job only if each other evicted slot with a
  reservation is the slot that it replaces (`SliceMayStart`).
- New properties: `SliceChainSound` (the annotation names an older slot
  of the same Job) and `SafeRetirement` (a finish never leaves running Pods without a
  charge). `ElasticJobLemma` is the new lemma of `IndInv`.

`tla-plus/ElasticJob/ElasticJob.tla` extends `Controllers` and refines the
contract (`ContractSpec`):

- The job reconciler selects a slot from its informer copy, as
  `EnsureWorkloadSlices` does. Then it resizes the slot, creates a new
  slot, finishes the extra slots (`normalizeActiveSlices`), or does the
  steps of `ReconcileGenericJob` on the selected slot.
- The scheduler cache charges only the covering slot of a chain
  (`CacheCharge`, the slice tracker). The snapshot gives the charge of the
  replaced slot as a credit (`ReplacedCredit`).
- After the admission patch, the goroutine of the scheduler finishes the
  replaced slot with a strict write (`FinishReplaced`). It and the job
  reconciler finish the replaced slot after the quota reservation of the
  new slot, also before its AdmissionChecks are Ready
  (`FinishOnReservation`, open finding E8).
- For a done Job, the job reconciler finishes the slot that
  `EnsureWorkloadSlices` returns (`FinishDoneJob`, open finding E6).
- The event handler moves the inadmissible Workloads back to the heap
  after a scale-down in place (`ScaledDownWhileReserved`).
- The Job controller creates gated Pods. The ungater removes the gate up
  to the admitted count of the active slot (`Ungate`).
- The partial scale-up (gate
  `ElasticJobsViaWorkloadSlicesWithPartialReplicaScaleUp`, Alpha, off;
  the constant `PartialScaleUp`). A slot gets a `minCount`
  (`NewMinCount`). If the full count of a new slot does not fit, the
  scheduler admits the largest count down to a floor (`PartialFits`,
  `ReducerFloor`). A partially admitted slot gets a probe slot (the
  `create` step), with a name suffix (`probeLvl`). A scale-down
  of a slot that is not admitted and replaces no slot keeps its
  `minCount`, so the API server rejects it (`ResizeAccepted`). The
  contract does not change: it already allows an admitted count from 1 to
  the count of a slot.

The open findings E1 to E4 and E6 to E9, and the model limits 1 to 9 are in
the header of `ElasticJob.tla`. The README has a summary of the findings.
E5 (a scale-down frees the quota before the extra Pods stop) is the
intended behavior, so the contract changed instead.

The configurations:

- `MCElasticJob.small.cfg` checks the safety properties and
  `ContractSpec` in the runs of at most 20 states.
  `MCElasticJob.start1.cfg` (long) and `MCElasticJob.start2.cfg` check
  all runs with the same bounds, one part for each start count. The part
  with the start count 1 allows at most one inactive slot at a time.
- `MCElasticJob.errors-start1.cfg` and `MCElasticJob.errors-start2.cfg`
  check two scale steps and patch errors, without the deactivation by the
  user.
- `MCElasticJob.checks.cfg` checks the same as `MCElasticJob.small.cfg`
  with AdmissionChecks, and with the overrides of E7 and E8.
- `MCElasticJob.progress.cfg` checks `ContractJobCompletionFreesQuota`,
  `ContractProgress` and the deadlock under `ElasticProgressSpec` (no
  disruptions). In `ElasticSpec`, a deactivation is always possible, so
  the deadlock check cannot find a stuck state there.
- `MCElasticJob.partial-start1.cfg` and `MCElasticJob.partial-start2.cfg`
  check the partial scale-up with the gate on, one part for each start
  count. A second Workload `a` (count 1) competes for the quota, because
  a full slot always fits without it. All other configurations set the
  gate off.
- `MCElasticJob.inductive.cfg` checks that `ElasticIndInv` is
  inductive for the start states with one created slot.
  `MCElasticJob.broken-inductive-status-lemma.cfg` shows that
  `ElasticStatusLemma` is necessary.
- The safety configurations also check `FinishTargetsReplaced`
  (normalizeActiveSlices never finishes the head of the slice chain while
  the Job runs) and `UngateWithinGrant` (the ungater never lets more Pods
  run than the admitted slots grant).
- `MCElasticJob.converge.cfg` checks `SlicesConverge` and
  `ReplacementResolves` under `ElasticRunSpec`: without disruptions, and
  without the completion of the Job.
- `MCElasticJob.liveness-start1.cfg` and `MCElasticJob.liveness-start2.cfg`
  check the release of the quota with the disruptions: each liveness
  property of a slot has only the fairness that it needs
  (`ElasticReleaseFairness`).

Not done yet:

- An inductive check of `ElasticIndInv` for the start states with two
  created slots (model limit 8). The inductive configuration checks the
  start states with one created slot.
- The deactivation in the liveness check of the scale-up (model limit 9).
- A second elastic Job with two slots, and two elastic Jobs together
  with the deactivation, patch errors or AdmissionChecks (see "Two
  elastic Jobs" below).
- A progress configuration with the partial scale-up. With two slots, a
  partially admitted slot cannot get its probe slot (model limit 1).
- A check of the deactivation together with two scale steps or with
  patch errors. With the deactivation, each part has more than 2.2
  million states (more than 15 minutes on a slow runner).

#### Two elastic Jobs

The contract and `ElasticJob` have more than one elastic Job. The design
note of 2026-12-24 proposed these steps, and the model follows them:

1. `Lifecycle`: `ElasticSlices` is a sequence of sequences, one for each
   elastic Job. `JobOf(w)` gives the first slot of the sequence of `w`,
   and `SlicesOf(j)` the slots of the Job `j`. `Usage` adds
   `JobCharge(j)` for each elastic Job, and `CapacitySafety` adds
   `ScaleDownFreed(j)` for each Job. `SliceChainSound` also requires
   that a slot replaces a slot of the same Job. `NoElasticSlices` and
   the one-Job case did not change, so the state counts of the other
   configurations did not change.
2. `ElasticJob`: the selection of the job reconciler (`Listed`, `Sel`,
   `Kind`, `NormFinish`, `StartTarget`), the ungater (`UngaterActive`,
   `UngaterGrant`) and the steps of the job reconciler and of the Pods
   take the Job `j` as a parameter, because Kueue lists the slots of one
   Job (the owner index) and keys the ungater by the chain of one Job.
   `scales` stays one counter for all Jobs: it is a bound of the model,
   not a fact of Kueue. In `ElasticProgressSpec` and `ElasticRunSpec`,
   each Job has its own fairness.
3. The configurations with two Jobs (`TwoJobs`: the Job `s` with two
   slots and the Job `t` with one slot, quota 2): one part for each pair
   of start counts (`MCElasticJob.two-jobs-21.cfg` and `-22`), and four
   parts for each of the start counts 1-1 and 1-2, split by the state at
   the scale step (`two-jobs-11-scale-*` and `two-jobs-12-scale-*`,
   `ScaleWhen`), all without the deactivation by the user;
   `MCElasticJob.two-jobs-progress.cfg` (no disruptions); a broken
   configuration (`broken-cover-other-job`: the slice tracker keys a
   chain without the owner); and two witnesses
   (`witness-scale-up-beside-other-job` and
   `witness-overcommit-across-jobs`). `Lifecycle` has
   `MCLifecycle.elastic-two-jobs.cfg` (without the deactivation),
   `elastic-two-jobs-liveness.cfg`, `inductive-two-jobs.cfg`, two broken
   configurations (`broken-one-charge`, `broken-chain-other-job`) and one
   witness (`witness-two-jobs-overcommit`).
4. In `ElasticProgressSpec` and `ElasticRunSpec`, the event handler has
   its own fairness (`ElasticEventFairness`). With two Jobs, TLC found a
   run in which the scheduler pops a finished slot again and again and
   the other Job never gets a turn: the fairness of the Workload step
   allowed the event handler to wait for good. This was a mistake of the
   model, not a behavior of Kueue.

Limits of the two-Job check:

- The Job `t` has one slot, so it cannot scale up. With two slots for
  each Job, a part has too many states for a CI job.
- No deactivation by the user, no patch errors, no AdmissionChecks and
  one scale step for both Jobs together. The configurations with one
  elastic Job check these features. In `Lifecycle`, only
  `MCLifecycle.elastic-two-jobs-liveness.cfg` (two Jobs with one slot
  each) checks the deactivation with two Jobs.
- In `MCElasticJob.two-jobs-progress.cfg`, a Job scales up only while it
  has a slot that Kueue did not create (`ScaleUpWithFreeSlot`). Else the
  Job `t` (one slot) never starts after a scale-up: a deadlock of the
  model, not of Kueue, which creates a new slot.
- `ElasticIndInv` is inductive only for one elastic Job (model limit 8);
  the two-Job parts check it as an invariant in all reachable states.
  `MCLifecycle.inductive-two-jobs.cfg` checks the contract `IndInv` for
  two Jobs with one slot each.
- Under `ElasticRunSpec` (a Job does not have to complete),
  `SlicesConverge` and `ReplacementResolves` do not hold with two Jobs:
  a Job that runs for good keeps its quota, and a scale-up of the other
  Job waits for good. This is the intended behavior (no preemption
  policy in the scope). `MCElasticJob.two-jobs-progress.cfg` checks both
  properties under `ElasticProgressSpec`, where each Job completes.

### Level 3: the scheduler (in progress)

`tla-plus/Scheduler/Scheduler.tla` models the quota decision of the Kueue
scheduler for one scheduling cycle: the heads, the flavor assigner, the
order of the entries and `processEntry`. It refines the contract. The
details, the properties and the configurations are in
`docs/scheduler.md`.

The contract grew for partial admission (`tla-plus/Lifecycle/Lifecycle.tla`):

- The operator `MinCount(w)` is the smallest count that the scheduler can
  admit. It is `count[w]` by default, so the state counts of the other
  configurations do not change.
- A reservation can have an admission from `MinCount(w)` to `count[w]`.
- `StartJob` sets `parallelism` to the admitted count
  (`Job.RunWithPodSetsInfo`), and `StopJob` restores the count
  (`Job.RestorePodSetsInfo`). Elastic slots keep their old behavior.
- `TypeOK` and `AdmissionLemma` allow and check the new values.
- New configurations: `MCLifecycle.partial.cfg`,
  `MCLifecycle.inductive-partial.cfg` and
  `MCLifecycle.witness-partial-run.cfg`.

The open finding S1 and the model limits 1 to 6 are in the header of
`Scheduler.tla`.

Not done yet:

- PodSet groups and partial admission across PodSets. The model checks
  two independent, fixed-count PodSets in `MCScheduler.two-podsets.cfg`.
- The fair sharing order of the entries (the hierarchical tournament;
  `Preemption` has it for one Cohort level), the refill pass and the
  preemption limits.
- The quota tree and patch errors in the same check. The
  `MCControllers.scheduler-copy.cfg` case checks the Scheduler decision
  with a stale cache entry in one ClusterQueue.

### Level 3: Concurrent Admission (in progress)

`tla-plus/ConcurrentAdmission/ConcurrentAdmission.tla` models the variant
controller, the Variant Workloads and their Parent Workloads, with the
feature gate `ConcurrentAdmission` on (Alpha). `docs/concurrent-admission.md`
explains the abstraction, the mapping to the code and the limits.

- The spec is standalone at the level of detail of `Lifecycle`: each step
  is one write of one component, and each component reads the current
  state. It does not extend `Controllers`.
- The contract did not change. The Parents are the Workloads of the
  contract, and the quota of the contract is the sum of the quotas of the
  flavors. The spec adds the quota of each flavor (`FlavorQuotaSafety`,
  `FlavorCapacitySafety`, `RunsOnChargedVariant`).
- New rules: `AtMostOneAdmittedVariant` (KEP-8691),
  `NoNeedlessParentEviction`, and three liveness properties
  (`VariantEvictionCompletes`, `FinishedParentFinishesVariants`,
  `InactiveParentFreesVariants`). `ParentBackedLemma` is the new lemma of
  `IndInv`.
- The open findings CA1 to CA5 are in the header of the spec and in the
  README.

Not done yet:

- The AdmissionCheck states (`Rejected` sets `DeactivationTarget`; the
  variant controller can activate the Variant again).
- A change of the flavors or of the policy of the ClusterQueue
  (`deleteStaleVariants`, `cleanupParentAndVariants`,
  `lastAcceptableFlavorName`), the preemption gates, and the queue order.

### Level 3: preemption (in progress)

`tla-plus/Preemption/Preemption.tla` models how the Kueue scheduler
selects and evicts preemption targets: the classical target search, the
scheduling cycle with the overlap recompute and the deferred fit, the
eviction writes, the sticky preemptor, and the queue of each
ClusterQueue (the queue order, the inadmissible list of BestEffortFIFO,
the bulk move, the requeue worker, and StrictFIFO). It refines the
contract directly, as `Controllers` does. The details, the properties and
the configurations are in `docs/preemption.md`.

Partial preemption (gate `PartialPreemption`, Alpha, off) grew the
contract by one step: `ShrinkAdmission` (`Lifecycle.tla`). It lowers the
admitted count of an admitted elastic slot, and the running Pods must
stay within the new count. The Kueue eviction of a Pod above the retained
count reuses the contract step `PodFail`. The upstream evidence is PR
#14590 and its integration test, which drains the excess Pods and then
lowers the admitted count. `MCLifecycle.witness-shrink-admission.cfg`
shows that the contract reaches the step.

The split with `Scheduler`: `Scheduler` has the flavor assigner, the
quota tree and the limits. `Preemption` has one flavor and one Cohort
level, the eviction writes, partial preemption, Fair Sharing and priority
changes. Both specs use the classical target search of the shared module
`tla-plus/PreemptionTargets.tla`: each spec gives the classes of the
ClusterQueues, the bucket check and the fit from its own quota tree. Both
specs model the same fit check of `processEntry`, so both have the open
finding S1.

Priority changes: the effective priority (`spec.priority` and, with the
gate `PriorityBoost`, `spec.priorityBoost`) is state in `Preemption`. The
job reconciler, the WorkloadPriorityClass reconciler or an external
controller (KEP-7990) changes it between two cycles, a bounded number of
times. `PreemptionsStop` checks that a finite number of changes starts
only a finite number of preemptions.

The inadmissible list: `InadmissibleRetriedIfFair` checks that a Workload
in the inadmissible list does not wait there for good while the free
quota covers it (`InadmissibleRetried` of `Controllers` checks the same
rule with the informer copy). With partial preemption, TLC found the open
finding P3: the elastic ungater lowers `status.admission`, and
`shouldRequeueInadmissibleWorkloads` compares only the counts of
`spec.podSets`, so no event moves the inadmissible Workloads back.

Not done yet:

- Partial preemption with more than one opted-in Workload, the re-growth
  through a scale-up slice, a floor of 0 (a second PodSet), and the Fair
  Sharing plan (PR #18851). The model limits are in `docs/preemption.md`.
- Fair Sharing: done for one Cohort level and one resource (the target
  search of `fairPreemptionStrategy`, the final check, the fallback, and
  the entry order of the fair sharing iterator). TLC found the open
  finding P1 (upstream issue #21486). Not done: a hierarchical Cohort,
  more than one resource, `FairSharingRefill`, Fair Sharing together
  with partial preemption, and Admission Fair Sharing (the design note
  is in `docs/preemption.md`).
- The preemption limits and a hierarchical Cohort.
- The target search in `Scheduler`: done for the classical algorithm
  (the shared module `PreemptionTargets`), with all the policies of the
  API in `Setup` (`LowerOrNewerEqualPriority` and the
  `maxPriorityThreshold`, `MCScheduler.policies.cfg`). Not done: fair
  sharing and partial preemption in `Scheduler`, and a hierarchical
  Cohort in `Preemption`.
- Priority changes in `Scheduler`, and the gate
  `PrioritizePreemptorWorkloads` (Alpha, off).
- The queue in `Preemption`: done for one queueing strategy for all
  ClusterQueues. Not done: the requeue backoff, the second pass, the
  namespace selector, an inactive ClusterQueue, the deletion of a
  Workload, and the order of Admission Fair Sharing (model limit 9 in
  `docs/preemption.md`).

### Level 3: TAS (in progress)

`tla-plus/TAS/TAS.tla` models Topology-Aware Scheduling. `docs/tas.md`
explains the abstraction, the mapping to the code and the gates. The
spec refines the contract directly, and does not extend `Controllers`:
the TAS rules do not need the informer copy or the async admission patch.

The contract grew by one step: `PodFail` (`Lifecycle.tla`). A Pod of a
running Job leaves `status.active` without a stop of the Job: the kubelet
fails it, or the taint manager deletes it after a node failure. The Job
controller creates a new Pod later (`PodStart`). The contract does not
count the failures (no `backoffLimit`). `PodFail` only lowers `running`,
so all contract invariants and `IndInv` stay true.

What the spec has:

- The topology assignment in `status.admission` at the hostname level,
  and the choice of any assignment that the TAS algorithm can return
  (`Placements`): a required or preferred level, the free capacity of
  the TAS cache, and the spreading rule (`TASTopologySpreading`).
- The TAS cache as derived state: the usage of the assignments and the
  residual Pods (`TASResidualPodAccounting`).
- The gated, pending, running and terminating Pods on each node, the
  ungater, and kube-scheduler.
- Node failure and recovery, the node controller (`unhealthyNodes`, late
  Pods), the second pass of the scheduler (`ReplaceNode`), and the
  fail-fast eviction.

The `MCControllers.tas-copy.cfg` case checks first-pass placement with a
stale cache entry on one hostname. It checks topology capacity when
ClusterQueue quota fits the head.

The open findings T1 to T3 and the model limits are in the header of
`TAS.tla`.

Not done yet:

- Node taints (`TASReplaceNodeOnNodeTaints`), node deletion, and
  `TASKeepNodeWithSucceededPods`.
- PodSet groups, slices and several PodSets.
- Preemption that frees topology domains.
- The informer lag of the node controller and the ungater (a TAS spec
  that extends `Controllers`).

### Level 3: Pod groups (in progress)

`tla-plus/PodGroup/PodGroup.tla` models the plain Pod group integration.
`docs/pod-group.md` explains the abstraction, the mapping to the contract
and to the code, and the limits. The spec refines the contract directly:
the group Workload is the contract Workload, and the Pods of the group
are the contract Job. Two history variables (`started`, `groupDone`)
map the Pods to `suspended` and `jobDone` of the contract. The contract
allows the Job to end without a running Pod (`JobEndsWithoutRunning`) or
to disappear (`JobDeleted`). PodGroup enables these events for
unretriable groups and single Pods, respectively.

What the spec has:

- The Pods of each group as counts of 16 states (phase, deletion, the
  finalizer `kueue.x-k8s.io/managed`, the gate `kueue.x-k8s.io/admission`).
- The creation of the group Workload when the group has its total count
  of Pods, with the cleanup before it.
- `FindMatchingWorkloads`: the excess Pods (the order of
  `sortActivePods` as ranks) and the replaced inactive Pods.
- `Run` (ungating of the kept Pods), the eviction stop and the release
  that waits for the running Pods (`Pod.IsActive`), the finish
  (`Pod.Finished`, `Pod.Finalize`), the Workload deletion, and the
  finalization of a group whose Pods are all deleting
  (`FinalizeTerminatingPodGroups`).
- Single Pods (the constant `Singles`): a Workload for each Pod,
  `Pod.IsActive` always false, the parked Workload
  (`SkipReassignmentForPodOwnedWorkloads`), the finalizer of a deleted
  Pod, and the orphan finish (`FinishOrphanedWorkloads`). The user can
  delete the Pod before admission.
- Unretriable groups. The job reconciler can finish a group if every
  Pod in its list has a terminal phase.
- The informer lag of the Pods of a group (the constant `PodLag`): the
  job reconciler reads an informer copy of the Pods, the write kinds of
  the Pod writes, and the store `finalizedPods` of the expectations
  (`PendingOps`).
- Fast admission (the constant `FastGroups`): the job reconciler creates
  the Workload with the first runnable Pod.
- The properties `UngatedWithinCount`, `UngateOnlyWhenAdmitted`,
  `FinalizersReleased`, `WorkloadCreated`, `DeletedSingleNotRequeued`,
  `StoppedSingleFinishes`, `DeletedSingleFinishes`,
  `UnretriableGroupFinishes`, `NoRepeatedExcessRemoval` and
  `PodCapacitySafety`, and all contract properties.

The open findings PG1, PG2 and PG3 and the model limits are in the header of
`PodGroup.tla`.

Not done yet:

- Serving groups, several roles.
- ReclaimablePods for Pod groups. The contract covers the reclaimable
  count for batch/v1 Jobs (gate `ReclaimablePods`).
  `PodGroup` maps the reclaimable count to 0.
- The grace period of a terminating Pod (`PodActivity`). It needs a
  decision about `CapacitySafety` for Pods that are stuck in Terminating
  (an open question in `docs/pod-group.md`).
- The informer lag of the Workload in the job reconciler, the
  intermediate versions of a Pod in the informer, and the informer lag
  of a single Pod.

### Level 3: MultiKueue (in progress)

`tla-plus/MultiKueue/MultiKueue.tla` models MultiKueue with the
`batch/v1` Job adapter: one manager cluster and two worker clusters, each
with its own Kueue. `docs/multikueue.md` explains the abstraction, the
mapping to the code, the findings and the limits.

- The spec is standalone at the level of detail of `Lifecycle`: each step
  is one write of one component, and each component reads the current
  state. The guards follow the order of the branches of
  `reconcileGroup`.
- The manager Workloads and Jobs are the Workloads and Jobs of
  `Lifecycle`, with `AdmissionChecks = TRUE`. The running Pods of the
  contract are `status.active` of the manager Job: the copy of the remote
  Job. Each manager Job has an external controller
  (`ExternalJobs <- [Lifecycle] ManagerJobs` in each configuration).
- New rules: `WorkerQuotaSafety`, `WorkerCapacitySafety`,
  `AtMostOneWorkerRuns`, `DoneJobNotRerun`, `RemoteRunsOnlyWhileCharged`
  (only in the finding configuration of MK1), `MKConsistent`, and the liveness property
  `RemoteCleanup`. `RemoteLemma` and `ManagerLemma` are the new lemmas of
  `IndInv`.
- The open findings MK1 and MK4 to MK7 are in the header of the spec and
  in the README. MK2 and MK3 were gaps of the contract. The contract now
  allows them for a Job with an external controller (`ExternalJobs`), and
  their drafts are rejected.

Not done yet:

- The preemption gates of `MultiKueueOrchestratedPreemption`, and the
  preemption policy of the workers.
- A change of the MultiKueueConfig or of the MultiKueueClusters, the
  garbage collector of the remote objects, and Workload deletion.
- The sync failures (`OutOfSync`, `OwnerNotFound`), the elastic Job, and
  other job adapters.
- The AdmissionCheck states of the contract: another track changes
  `Lifecycle`. MultiKueue then can use the contract state of the check.
- The liveness check with a lost worker and two workers: about 2 million
  states. Only the deep mode runs it
  (`MCMultiKueue.liveness-disconnects-two.cfg`); the check mode uses one
  worker.

## Quality checks for each spec

Each spec has these configurations. `make check-full` runs all of them.
`make check` skips the long configurations (a `\* long:` line).

| Configuration | Check |
|---|---|
| `MC<Spec>.cfg` and others | Invariants, step properties and liveness over all reachable states. |
| `MC<Spec>.inductive.cfg` | The inductive invariant: TLC starts from every state that satisfies it and checks each step. |
| `MC<Spec>.broken-<name>.cfg` | One deliberately wrong operator. TLC must find a violation, so the property can fail. |
| `MC<Spec>.witness-<name>.cfg` | An invariant "this never happens". TLC must find a trace, so the model reaches the scenario. |
| `MC<Spec>.finding-<name>.cfg` | Lower levels only. The code behavior of an open finding. TLC must find a violation of the contract. |

TLC checks finite models only. A pass is exhaustive within the bounds of
the configuration, but it is not a proof for all sizes. The inductive check
is the base for a full proof with TLAPS (the TLA+ proof system), if a
property needs one later.

## Elastic job scenarios

| # | Scenario |
|---|---|
| 1 | An elastic Job grows from 2 to 4 with enough quota and replaces its slice. |
| 2 | The same growth competes with a second Workload. The old slice stays authorized. When the competitor finishes, the growth proceeds. |
| 3 | The target changes again, or shrinks, while the replacement is pending. |
| 4 | The job finishes while the replacement is pending. Late work arrives. |

## Properties for the elastic model

| Property | A failing trace shows |
|---|---|
| Ownership soundness | A slice with an unknown owner or predecessor, or a stale action on a different slice. |
| Quota safety and conservation | Charged reservations exceed the quota, a double charge during overlap, or a release of the wrong reservation. |
| Authorization by admission | The ungater releases Pods above the count of the admitted slice. |
| Old work stays during blocked growth | A pending replacement removes the authorization of the admitted slice. |
| One effective slice, safe retirement | Two slices authorize Pods, or a late reconcile finishes the current slice instead of its predecessor. |
| Cleanup and retry safety | A finished job starts Pods from a stale slice, or quota is released two times. |

## Open questions

1. Done: `ElasticJob` uses the scheduler cache of level 2 (assume, then
   async patch). See `pkg/scheduler/scheduler.go:1313`.
2. Done: `ElasticJob` models the window between the admission of the new
   slice and the finish of the old slice (`FinishReplaced`, open
   finding E3). `pkg/cache/scheduler/workload_slice_tracker.go` charges
   only one of the two slices.
3. Done: `normalizeActiveSlices` is a separate step of the job reconciler
   (`NormalizeFinish`). PR #13489 fixed a race there
   (<https://github.com/kubernetes-sigs/kueue/pull/13489>).
4. Keep TAS and ProvisioningRequest out of the baseline. Use issue #20859
   (<https://github.com/kubernetes-sigs/kueue/issues/20859>) as a later
   regression candidate.
5. Add model-based tests against Kueue Go code? Decide after the elastic baseline.
   See `docs/stack-decision.md`.

## Code to read for the elastic milestone

Read this code at the Kueue ref before you add the elastic actions. The wiki
page is <https://github.com/reruno/kueue-llm-wiki/blob/main/wiki/elastic-jobs.md>. When an action uses this code,
add a `@code` field for the function to that step in
`tla-plus/<Spec>/<Spec>.tla`.

| Code | Role |
|---|---|
| `pkg/workloadslicing/manager.go:51` (`EnsureWorkloadSlices`) | The job reconciler selects, resizes or normalizes the slices of a job. |
| `pkg/workloadslicing/manager.go:126` (`resizeExistingSlice`) | In-place update for a scale-down or an unadmitted slice. Else a signal to create a new slice. |
| `pkg/controller/jobframework/reconciler.go:2432` (`prepareWorkloadSlice`) | Sets the slice-name and `workload-slice-replacement-for` annotations on a new slice. |
| `pkg/workloadslicing/workloadslicing.go:359` (`normalizeActiveSlices`) | Keeps one admitted slice and at most one pending replacement. Finishes the others. |
| `pkg/workloadslicing/workloadslicing.go:474` (`ReplacedWorkloadSlice`) | The scheduler finds the replaced slice in the snapshot and gives its quota as credit. |
| `pkg/scheduler/scheduler.go:1344` | After the admission patch succeeds, the scheduler finishes the old slice (`replaceWorkloadSlice`, `pkg/scheduler/scheduler.go:1700`). This is a separate write. If it fails, the job reconciler recovers. |
| `pkg/cache/scheduler/workload_slice_tracker.go` | The cache charges only the covering slice of a chain (non-TAS). |
| `pkg/controller/elasticjobs/elastic_job_ungater.go:126` | Removes the `kueue.x-k8s.io/elastic-job` scheduling gate when the active slice is admitted. |
| `pkg/features/kube_features.go:1250` | `ElasticJobsViaWorkloadSlices`: Beta, on since v0.18. |
| `test/integration/singlecluster/controller/jobs/job/job_controller_test.go` | Integration tests for elastic `batch/v1` Jobs. |
