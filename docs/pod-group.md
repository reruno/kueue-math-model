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
   deletes the excess Pods (`RemoveExcessBeforeCreate`).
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
| `jobDone` | `groupDone`: a history variable. It becomes `TRUE` when the group is finished for the first time (`JobComplete`). |
| `parallelism` | The total count. The spec has no partial admission. |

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

The `@code` fields in the spec name each function. `make lint` checks
them against the pinned ref.

## The feature gates

The defaults of the ref. `FinalizeTerminatingPodGroups`,
`PodIntegrationValidateGroupOwner`,
`DeclareWorkloadFailureOnUnretriablePodGroups`,
`PodGroupValidateTotalCountAnnotation` and
`SkipReassignmentForPodOwnedWorkloads` are Beta and on.
`FastQuotaReleaseInPodIntegration` is Alpha and off. The spec models
`FinalizeTerminatingPodGroups` (on). The other gates change only cases
that the spec does not have: a foreign Workload, an unretriable group, a
bad annotation, and a single Pod.

## The properties

| Property | Kind | Rule | Broken configuration |
|---|---|---|---|
| `UngatedWithinCount` | invariant | The ungated Pods of a group that can run, run or succeeded are at most the total count. | `broken-ungate-excess` (`BrokenKept`) |
| `UngateOnlyWhenAdmitted` | step property | Kueue removes the gate only for an admitted Workload that is not evicted, not finished and not deleted. | `broken-ungate-unadmitted` (`BrokenCanUngate`) |
| `FinalizersReleased` | liveness (`FairSpec`) | After the Workload is finished or deleted, no Pod of the group keeps the finalizer. | `broken-no-finalize` (`BrokenFinalizesFinished`) |
| `WorkloadCreated` | liveness (`FairSpec`) | A group that keeps the total count of Pods gets a Workload. | `broken-no-workload` (`BrokenHasAllPods`) |
| `Progress` | liveness (`ProgressSpec`) | Without disruptions, every group finishes, also when the groups compete for quota. | none (a model assumption) |
| `IndInv` | inductive invariant | The contract `IndBody`, `UngatedWithinCount`, and the lemmas `WorkloadLemma` and `PodLemma`. | `broken-inductive-lemma` (`BrokenPodLemma`) |

The contract properties: `ContractSpec`, the contract invariants, the step
properties of the contract, and the liveness properties
`ContractEvictionCompletes`, `ContractJobCompletionFreesQuota`,
`ContractDeactivationFreesQuota` and `ContractDeletionFreesQuota`.

The witnesses show that TLC reaches each important scenario:
`witness-replacement-runs` (a new Pod runs for a Failed Pod),
`witness-excess-pods` (a group has more active Pods than its count),
`witness-readmission` (a new admission runs a new Pod while a deleted Pod
of the earlier admission keeps the finalizer), `witness-workload-removed`
(the API server removes a deleted Workload) and `witness-finalized-finish`
(Kueue removes the finalizers of a finished group).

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

## The limits

The header of `PodGroup.tla` lists the model limits. The most important
ones:

1. Batch groups with one role only. No serving groups, no fast admission,
   no unretriable groups, no partial admission, no TAS, no prebuilt
   Workload, no owner (StatefulSet, LeaderWorkerSet).
2. Single Pods are out of scope. A group of count 1 is not a single Pod: a
   single Pod is never active (`Pod.IsActive`), its Workload is finished
   when the Pod ends, and Kueue removes its finalizer only with the
   Workload.
3. ReclaimablePods: the Succeeded Pods of a running group still use the
   quota. In Kueue, `reconcileReclaimablePods` frees it. The contract has
   no reclaimable Pods (limit 1 of `Lifecycle`).
4. No informer lag, no expectations, no API errors.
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
