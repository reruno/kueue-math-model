# PodGroup: the plain Pod group integration

`tla-plus/PodGroup/PodGroup.tla` models the plain Pod group integration of
Kueue at the pinned ref (see `README.md`). It is a level 3 spec: it
refines the contract `Lifecycle` (`PROPERTY ContractSpec`) and keeps the
contract invariants.

The wiki pages are background (the code is the truth):
[pod-group.md](https://github.com/reruno/kueue-llm-wiki/blob/main/wiki/pod-group.md),
[integration-plain-pod.md](https://github.com/reruno/kueue-llm-wiki/blob/main/wiki/integration-plain-pod.md)
and
[job-framework-interface.md](https://github.com/reruno/kueue-llm-wiki/blob/main/wiki/job-framework-interface.md).

## What the spec models

A Pod group is a set of plain Pods with the same label
`kueue.x-k8s.io/pod-group-name` and the annotation
`kueue.x-k8s.io/pod-group-total-count`. Kueue makes one Workload for the
group, with the name of the group. In the spec, each group has one role
(one PodSet), and the group Workload is the Workload of the contract. The
Pods of the group are the Job of the contract.

These are the steps, in the order of a normal run:

1. The user creates the Pods (`CreatePod`). The Pod webhook adds the
   scheduling gate `kueue.x-k8s.io/admission` and the finalizer
   `kueue.x-k8s.io/managed`.
2. When the group has the total count of runnable Pods, the job
   reconciler creates the Workload (`CreateWorkload`). Before that, it
   removes the finalizer of the inactive Pods (`FinalizeBeforeCreate`) and
   deletes the excess Pods (`RemoveExcessBeforeCreate`). A group with fast
   admission (below) needs only one runnable Pod.
3. The scheduler reserves quota (`Reserve`). The Workload reconciler sets
   `Admitted` (`AdmitAfterChecks`, only with AdmissionChecks).
4. The job reconciler removes the gate of each Pod that it keeps for the
   Workload, one patch for each Pod (`Ungate`). kube-scheduler binds the
   Pod, and the Pod runs (`Bind`).
5. Each Pod succeeds or fails (`PodEnd`). When the count of Succeeded Pods
   is the total count, the job reconciler finishes the Workload
   (`MarkFinished`) and removes the finalizer of all Pods
   (`FinalizeFinished`).

The disruptions and their cleanup:

- A Pod fails, or the user deletes it (`DeletePod`, constant
  `UserDeletes`). The user can create a new Pod. The job reconciler
  deletes the excess Pods (`RemoveExcess`) and removes the finalizer of
  the inactive Pods that new Pods replace (`FinalizeReplaced`).
- An eviction or a deactivation (`Evict`, `EvictInactive`): the job
  reconciler deletes the ungated Pods that do not end (`StopPod`). It
  releases the quota when no Pod of the group runs
  (`ReleaseAfterEviction`). The deleted Pods keep the finalizer until new
  Pods replace them, or until the group is finished or deleted.
- The user deletes the Workload (`DeleteWorkload`, constant
  `WorkloadDeletion`): the job reconciler deletes all Pods
  (`DeletionStop`), removes their finalizer (`DeletionFinalize`), and
  removes the finalizer of the Workload (`RemoveWorkload`).
- All Pods of a group without a Workload are deleting: the job reconciler
  removes their finalizer (`FinalizeTerminatingGroup`,
  `FinalizeTerminatingPodGroups`).

### Fast admission

The annotation `kueue.x-k8s.io/pod-group-fast-admission: "true"` on the
Pods of a group (the constant `FastGroups`) changes one guard. The job
reconciler creates the Workload when the group has one runnable Pod
(`NeededPods`, `HasNeededPods`): `validatePodGroupMetadata` does not
check the count of Pods. `constructGroupPodSetsFast` gives the PodSet
the total count, so the Workload reserves the quota for all Pods. The
Pods that the user creates later get the gate removed after the
admission, as other Pods do. The condition
`WaitingForReplacementPods` (`countAbsentPods`) is not a fact of the
model.

### Single Pods

A single Pod has the label `kueue.x-k8s.io/queue-name` but no group
label. Kueue makes one Workload with count 1 for it. The constant
`Singles` names the Workloads of single Pods. The code path is not the
path of a group of count 1:

- `Pod.IsActive` is always `FALSE` for a single Pod, because `Pod.Load`
  returns before it lists the Pods. So `reconcileEvicted` deletes the Pod
  (`StopPod`) and releases the quota in the same reconcile
  (`ReleaseAfterEviction`). The model variable `stopping` keeps the two
  writes together: no other step of the job reconciler comes between them.
- `clearAdmissionAfterEviction` sets `Requeued=False` for a Workload that
  a single Pod owns (`SkipReassignmentForPodOwnedWorkloads`), when the Pod
  is not gated. The queue does not take the Workload again (`parked`).
- `Pod.Finished` is true when the Pod is Succeeded or Failed. One Failed
  Pod finishes the Workload.
- `Pod.Stop` never removes the finalizer of a single Pod. When the Pod is
  deleting, `Pod.Load` returns `ShouldFinalize`, and the job reconciler
  removes the finalizer (`FinalizeDeletedSingle`).
- The user can also delete a single Pod. `Load` detects the deletion
  timestamp and starts finalization.
- When the Pod is gone, `finalizeWorkloads` finishes the Workload with the
  reason `OwnerNotFound` (`FinishOrphan`, gate `FinishOrphanedWorkloads`),
  and removes the finalizer of a deleted Workload (`RemoveWorkload`).
- The single Pod has no excess Pods, no replaced Pods and no
  `FinalizeTerminatingGroup`.

### Unretriable groups

For a group in `UnretriableGroups`, every Pod has the annotation
`kueue.x-k8s.io/retriable-in-group: "false"`. Kueue needs this
annotation on at least one Pod in the list. `Pod.Finished` reports a
terminal group if each Pod in that list has phase Succeeded or Failed.
A Pod with a deletion timestamp can still be Pending or Running.
The default of `DeclareWorkloadFailureOnUnretriablePodGroups` makes the
Workload finish with reason `Failed` when too few Pods succeed.

`PendingPodFails` models a Pod that fails before it runs.
`ObserveUnretriableEnd` records the terminal Job before the job
reconciler sets the Workload to Finished. The model combines binding
and failure in `PendingPodFails`.

### The informer lag of the Pods

The job reconciler does not read the API server. `Pod.Load` lists the
Pods of the group from the informer cache of the manager, and each
decision of the reconcile uses that list. With the constant `PodLag`, the
list can be older than the API server:

- `lag[g]` is a bag of the Pods whose copy is old. Each element is
  `<<c, v, e>>`: the state `c` in the API server (or `Gone`), the copy `v`
  in the list (or `NotSeen` for a new Pod), and `e`, the expectation of
  the store `finalizedPods`. All other Pods have a current copy.
- `List(g)` is the list of Load. The guards of the job reconciler read it
  (`LNum`, `IsActive`, `IsSuspended`, `ListFinished`, the ranks of the
  excess Pods). The contract mapping reads the API server (`pods`).
- `HandleEvent` delivers the current version of one Pod. The Pod event
  handler marks the Pod as observed: every Pod that the store expects has
  no finalizer, or it is gone.
- The store `finalizedPods`: `removeExcessPods` and `finalizePods` expect
  the event of each Pod that they change (`ExpectUIDs`). Until the event
  handler observes all of them, `FindMatchingWorkloads` returns
  `errPendingOps`, and the reconcile of a group with a Workload stops
  (`PendingOps`).

The write kinds of the job reconciler on the Pods, from the code at the
pin:

| Write | Kind | Model |
|---|---|---|
| The removal of the gate (`Pod.Run`) | `clientutil.Patch`, strict, no retry | Only a Pod with a current copy (a conflict otherwise). |
| The removal of the finalizer (`removePodFinalizers`) | `clientutil.Patch`, strict, `WithRetryOnConflict` (the retry gets the Pod again from the cache) | Applies to the current Pod (`KueueUnfin`). |
| The deletion (`Pod.Stop`, `removeExcessPods`) | `client.Delete` without a precondition | Applies to the current Pod (`KueueDelete`, `KueueExcess`). |

The `PodLag` configurations do not delete the Workload. A Pod that the
list does not have yet would keep its finalizer after the deletion, and a
later reconcile would create a second Workload of the group. The model has
one Workload for each group.

## The abstraction

The spec does not name each Pod. Each Pod has a phase, a
`deletionTimestamp` and the finalizer, and the spec counts the Pods of a
group in each combination (`pods[g][s]`). The names of the states:

| State | Phase | Finalizer | Deleting |
|---|---|---|---|
| `G`, `G0`, `Gd` | Pending, gated | yes, no, yes | no, no, yes |
| `P`, `P0`, `Pd` | Pending, ungated, not bound | yes, no, yes | no, no, yes |
| `R`, `R0`, `Rd`, `Rx` | Running | yes, no, yes, no | no, no, yes, yes |
| `S`, `S0`, `Sd` | Succeeded | yes, no, yes | no, no, yes |
| `F`, `F0`, `Fd` | Failed | yes, no, yes | no, no, yes |

A deleting Pod without the finalizer that does not run is gone: the API
server removes it. kube-scheduler does not bind a deleting Pod.

The Pod order of `sortActivePods` (the Pods with the finalizer first, then
the ungated Pods, then the older Pods) becomes a rank of four classes
(`Rank`). The spec does not track the age, so Kueue keeps the oldest Pods
of a class first, and the newest Pod of a class is the excess Pod
(`Kept`, `IsExcess`).

The job reconciler runs `ReconcileGenericJob` for each event of the group.
Each step of the spec is one API write of one reconcile. The guard of each
step is the path of the reconcile to that write: for example,
`reconcileFinishedJob` comes before `reconcileEvicted`, so the release
after an eviction needs a group that is not finished (`PastFinishedJob`).

### The mapping to the contract

| Contract | PodGroup |
|---|---|
| The Workload facts (`reserved`, `admitted`, ...) | The same facts of the group Workload. |
| `running` | The Pods in the phase Running, also the terminating ones (`RunCount`). `Pod.IsActive` counts them too. |
| `suspended` | `~started`: a history variable. The first ungated Pod of an admission starts the group (`StartJob`). The model step `StopDone` stops it (`StopJob`), after the job reconciler deleted all ungated Pods that do not end. |
| `jobDone` | `groupDone`: the Job ends or `Load` finds that a single Pod is gone. The contract uses `JobComplete`, `JobEndsWithoutRunning` or `JobDeleted`. |
| `parallelism` | The total count. The spec has no partial admission. |
| `finished` | The Workload condition `Finished=True`. The contract sees an orphan finish after `JobDeleted`. |

For a single Pod, `running` counts only the Pods that are not deleting
(`CountedRunning`). A deleted single Pod that still runs is out of the
contract, as a terminating Pod of a batch/v1 Job is. The model
requirement `PodCapacitySafety` counts it (finding PG2).

The Workload object does not exist before `CreateWorkload` and after
`RemoveWorkload` (`exists`). For the contract, the Workload is pending
before it exists, and stays deleted without a reservation after it is
gone.

The steps of the scheduler and of the Workload reconciler reuse the
contract steps. The steps of the Pod integration write the facts
themselves, so that TLC checks them against the contract (see rule 3 of
`AGENTS.md`).

## Mapping to the code

| Step | Kueue code |
|---|---|
| `CreateWorkload`, `FinalizeBeforeCreate`, `RemoveExcessBeforeCreate` | `JobReconciler.handleJobWithNoWorkload`, `Pod.ConstructComposableWorkload` |
| `RemoveExcess`, `FinalizeReplaced` | `Pod.FindMatchingWorkloads`, `Pod.removeExcessPods`, `Pod.finalizePods` |
| `Ungate` | `JobReconciler.reconcileSuspendedJob`, `JobReconciler.startJob`, `Pod.Run` |
| `StopPod`, `ReleaseAfterEviction` | `JobReconciler.reconcileEvicted`, `JobReconciler.reconcileNotAdmittedJob`, `Pod.Stop`, `Pod.IsActive`, `JobReconciler.clearAdmissionAfterEviction` |
| `MarkFinished`, `FinalizeFinished` | `JobReconciler.reconcileFinishedJob`, `JobReconciler.reconcileFinishedWorkload`, `Pod.Finished`, `Pod.Finalize` |
| `DeletionStop`, `DeletionFinalize`, `RemoveWorkload` | `JobReconciler.reconcileDeletedWorkload`, `Pod.Stop`, `Pod.shouldFinalizeNow`, `workload.RemoveFinalizer` |
| `FinalizeTerminatingGroup` | `Pod.Load`, `JobReconciler.finalize`, `Pod.Finalize` |
| `FinalizeDeletedSingle` | `Pod.Load`, `JobReconciler.finalize`, `JobReconciler.finalizeJob`, `Pod.Finalize` |
| `ObserveSingleDeletion` | `Pod.Load` returns the missing Pod result. |
| `ObserveUnretriableEnd` | `Pod.Finished` reports a terminal group. |
| `FinishOrphan` | `JobReconciler.finalizeWorkloads`, `workload.FinishOrphanedWorkload` |

The `@code` fields in the spec name each function. `make lint` checks
them against the pinned ref.

## The feature gates

The defaults of the ref. `FinalizeTerminatingPodGroups`,
`PodIntegrationValidateGroupOwner`,
`DeclareWorkloadFailureOnUnretriablePodGroups`,
`PodGroupValidateTotalCountAnnotation` and
`SkipReassignmentForPodOwnedWorkloads` are Beta and on.
`FinishOrphanedWorkloads` is Beta and on.
`FastQuotaReleaseInPodIntegration` is Alpha and off. The spec models
`FinalizeTerminatingPodGroups`, `SkipReassignmentForPodOwnedWorkloads`,
`DeclareWorkloadFailureOnUnretriablePodGroups` and
`FinishOrphanedWorkloads` (on). The other gates affect a foreign Workload
or an incorrect annotation value.

## The properties

| Property | Kind | Rule | Broken configuration |
|---|---|---|---|
| `UngatedWithinCount` | invariant | The ungated Pods of a group that can run, run or succeeded are at most the total count. | `broken-ungate-excess` (`BrokenKept`) |
| `UngateOnlyWhenAdmitted` | step property | Kueue removes the gate only for an admitted Workload that is not evicted, not finished and not deleted. | `broken-ungate-unadmitted` (`BrokenCanUngate`) |
| `FinalizersReleased` | liveness (`FairSpec`) | After the Workload is finished or deleted, no Pod of the group keeps the finalizer. | `broken-no-finalize` (`BrokenFinalizesFinished`) |
| `WorkloadCreated` | liveness (`FairSpec`) | A group that keeps the total count of Pods (one Pod with fast admission) gets a Workload. | `broken-no-workload` (`BrokenExcessGone`), `broken-fast-waits` (`BrokenHasNeededPods`) |
| `Progress` | liveness (`ProgressSpec`) | Without disruptions, every group finishes, also when the groups compete for quota. | none (a model assumption) |
| `DeletedSingleNotRequeued` | invariant | The scheduler does not reserve quota again for the Workload of a single Pod that Kueue stopped (Origin: the comment of `clearAdmissionAfterEviction`). | `broken-single-requeue` (`BrokenInQueue`) |
| `NoRepeatedExcessRemoval` | invariant | The reconciler does not select the same excess Pod before the informer event confirms the first removal. | `broken-excess-expectations` (`BrokenCanRemoveExcess`) |
| `DeletedSingleFinishes` | liveness (`FairSpec`) | Kueue finishes or removes the Workload of a single Pod after the Pod is gone. | `broken-deleted-single-orphan` (`BrokenCanFinishOrphan`) |
| `UnretriableGroupFinishes` | liveness (`FairSpec`) | If an unretriable group stays terminal, Kueue finishes its Workload or the user deletes the Workload. | `broken-unretriable-finish` (`BrokenChecksUnretriableEnd`) |
| `StoppedSingleFinishes` | liveness (`FairSpec`) | A parked Workload of a single Pod becomes finished or gone. Without it, the Workload stays parked for ever. | `broken-single-orphan` (`BrokenCanFinishOrphan`) |
| `PodCapacitySafety` | invariant | The running Pods, also the deleted ones that still run, never exceed the quota (a model requirement). | `finding-single-terminating` (finding PG2) |
| `IndInv` | inductive invariant | The contract `IndBody`, `UngatedWithinCount`, `DeletedSingleNotRequeued`, and the lemmas `WorkloadLemma`, `PodLemma` and `SingleLemma`. | `broken-inductive-lemma` (`BrokenPodLemma`) |

The contract properties: `ContractSpec`, the contract invariants, the step
properties of the contract, and the liveness properties
`ContractEvictionCompletes`, `ContractJobCompletionFreesQuota`,
`ContractDeactivationFreesQuota` and `ContractDeletionFreesQuota`.

The witnesses show that TLC reaches each important scenario:
`witness-replacement-runs` (a new Pod runs for a Failed Pod),
`witness-excess-pods` (a group has more active Pods than its count),
`witness-readmission` (a new admission runs a new Pod while a deleted Pod
of the earlier admission keeps the finalizer), `witness-workload-removed`
(the API server removes a deleted Workload), `witness-finalized-finish`
(Kueue removes the finalizers of a finished group),
`witness-single-orphan` (Kueue finishes the Workload of a stopped single
Pod with `OwnerNotFound`),
`witness-single-failed` (a Failed single Pod finishes its Workload),
`witness-deleted-single-before-admission` (an orphan finish releases a
reservation before admission), `witness-unretriable-failure` (an
unretriable group finishes after failure), `witness-pending-ops` and
`witness-excess-removal-pending` (the store stops the next removal of
an excess Pod). `witness-stale-stop` shows that the job reconciler
deletes a Running Pod with a Pending copy. `witness-fast-partial`
checks that one Pod can run before all Pods of a group exist.

The configurations `single`, `mixed`, `single-liveness` and
`inductive-single` check the single Pods. `mixed` has a group and a single
Pod together. `progress` has two groups and one single Pod. The configurations `lag`
and `lag-liveness` check the informer lag (`PodLag = TRUE`). The
configurations `fast`, `fast-liveness` and `inductive-fast` check a
group with fast admission. The configurations `unretriable` and
`inductive-unretriable` check unretriable groups.

## The open findings

| # | Finding configuration | Trace (sequence of events) | Rule that fails |
|---|---|---|---|
| PG1 | `finding-workload-deletion` | The Pod of g1 runs. The user deletes the Workload of g1. The job reconciler deletes the Pod, removes its finalizer, and removes the finalizer of the Workload. The API server removes the Workload, and the quota is free while the Pod still runs. The scheduler admits g2, and its Pod runs too. | `ContractCapacitySafety` (model requirement) |

PG1 has the same root cause as finding 8 of `Controllers`
(`reconcileDeletedWorkload` does not wait for the Pods). For a batch/v1
Job, Kubernetes 1.36 and later block it: the API server rejects write 3
of `Job.Stop` while `status.active > 0`. A Pod group has no such write, so
Kubernetes does not block PG1. The draft report is
`findings/2026-12-25-podgroup-workload-deletion.md`.

| # | Finding configuration | Trace (sequence of events) | Rule that fails |
|---|---|---|---|
| PG2 | `finding-single-terminating` | The single Pod of s1 runs. The scheduler evicts s1. In one reconcile, the job reconciler deletes the Pod and releases the quota, because `Pod.IsActive` is `FALSE` for a single Pod. The scheduler admits s2, and its Pod runs while the deleted Pod of s1 still runs. | `PodCapacitySafety` (model requirement) |

PG2 is the same class as finding 7 of `Controllers` (the quota is free
while the Pods of an evicted Job terminate). For a single Pod, Kueue does
not wait at all: `Pod.IsActive` is `FALSE` also before the grace period
ends. The contract rule `CapacitySafety` does not count a deleted single
Pod, so the correct configurations check `PodCapacitySafety` only in
`finding-single-terminating`. The draft report is
`findings/2026-12-25-podgroup-single-terminating.md`.

| # | Finding configuration | Trace (sequence of events) | Rule that fails |
|---|---|---|---|
| PG3 | `finding-stale-release` | The job reconciler ungates the Pod of g1. The scheduler evicts g1 before the informer delivers the ungate, so the list of `Pod.Load` has the Pod as gated. `Pod.Stop` skips the Pod, `Pod.IsActive` is false, and the job reconciler releases the quota. The ungated Pod can run without quota. | `ContractSpec` (the release step of the contract needs `running = 0` and a Job that is not done) |

PG3 is a read-after-write window of the informer cache. The release after
eviction (`reconcileEvicted`) uses the list of `Pod.Load` for
`Pod.Stop` and `Pod.IsActive`, and it does not read the Pods again. Three
cases break the contract: a Pod that Kueue ungated is gated in the list
(`Pod.Stop` skips it), a Running Pod is Pending in the list (`Pod.Stop`
deletes it, but `Pod.IsActive` is `FALSE`), or the group succeeded and
the list does not show it. The description of the merged PR
https://github.com/kubernetes-sigs/kueue/pull/17053 names this window
for Pod groups and says that a fix is a separate change. The correct
`PodLag` configurations turn PG3 off with the override
`ReleaseReadsCurrent`. The draft report is
`findings/2026-12-25-podgroup-stale-release.md`.

## The limits

The header of `PodGroup.tla` lists the model limits. The most important
ones:

1. Batch groups with one role only. The model gives every Pod of an
   unretriable group the annotation and uses current informer copies.
   No serving groups, partial admission, TAS, prebuilt Workload or
   managed owner (StatefulSet, LeaderWorkerSet). A serving group
   (`kueue.x-k8s.io/pod-group-serving: "true"`) changes three code paths:
   `Pod.Finished` is always false, a deleting Pod that is Succeeded or
   Failed is not active (`IsPodRunnableOrSucceeded`), and `Pod.Stop`
   removes the finalizer of such a Pod for an eviction
   (`shouldFinalizeNow`). The spec does not model them yet.
2. A parked Workload of a single Pod stays parked after a reactivation. No prebuilt Workload and no Deployment or
   ReplicaSet owner.
3. ReclaimablePods: the Succeeded Pods of a running group still use the
   quota. In Kueue, `reconcileReclaimablePods` frees it. The contract has
   no reclaimable Pods (limit 1 of `Lifecycle`).
4. The informer lag (`PodLag`) covers the Pods of a group only. The job
   reconciler reads the current Workload. The informer delivers only the
   last version of a Pod. The Pods of a single Pod have no lag. With
   `PodLag`, the user does not delete the Workload. The model has no age
   of a Pod (`ExcessHandles`). No API errors.
5. A deleted Pod ends before its grace period ends. In Kueue, a Pod after
   its grace period is not active (`PodActivity`).
6. One step does the two API calls for one excess Pod.
7. The user creates at most `PodBudget` Pods for a group, and creates no
   Pod after the Workload deletion or after the group is finished.

## Open questions

1. A contract change for ReclaimablePods: the charge of a Workload would
   be `admission - reclaimable`, and the scheduler could admit other
   Workloads in the freed quota. `CapacitySafety` stays true, because a
   Succeeded Pod does not run. This needs a change of `Lifecycle`, so the
   spec does not do it now (limit 3).
2. A contract change for the Pods after the grace period
   (`PodActivity`): Kueue releases the quota of an evicted group while a
   Pod that is stuck in Terminating still runs. The contract counts the
   Pod as running. A model with the grace period needs a "stuck" state
   and a decision of the maintainer: is the release intended (the code
   comment says so), and is `CapacitySafety` then a model requirement
   only for Pods within the grace period?
3. Is PG1 the intended behavior? The same question as finding 8 of
   `Controllers`: the contract requirement for the deletion is a model
   requirement by analogy with the eviction.
