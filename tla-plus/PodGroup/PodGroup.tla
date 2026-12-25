------------------------------ MODULE PodGroup ------------------------------
(***************************************************************************)
(* The plain Pod group integration: level 3 of the model.                  *)
(*                                                                         *)
(* A Pod group is a set of plain Pods with the same label                  *)
(* kueue.x-k8s.io/pod-group-name and the annotation                        *)
(* kueue.x-k8s.io/pod-group-total-count. Kueue makes one Workload for the  *)
(* group, with the name of the group. Here each group has one role (one    *)
(* PodSet), and the Workload is the Workload of the contract: the Pods of  *)
(* the group are the Job of the contract.                                  *)
(*                                                                         *)
(* The steps:                                                              *)
(*   - The user creates the Pods (CreatePod). The Pod webhook adds the     *)
(*     scheduling gate kueue.x-k8s.io/admission and the finalizer          *)
(*     kueue.x-k8s.io/managed.                                             *)
(*   - When the group has the total count of runnable Pods, the job        *)
(*     reconciler creates the Workload (CreateWorkload). Before that, it   *)
(*     removes the finalizer of the inactive Pods (FinalizeBeforeCreate)   *)
(*     and deletes the excess Pods (RemoveExcessBeforeCreate).             *)
(*   - After the admission, the job reconciler removes the gate of the     *)
(*     Pods that it keeps for the Workload, one Pod for each API call      *)
(*     (Ungate). kube-scheduler binds the Pod, and the Pod runs (Bind).    *)
(*   - A Pod succeeds or fails (PodEnd). The user can create a new Pod     *)
(*     for a failed Pod. The job reconciler deletes the excess Pods        *)
(*     (RemoveExcess) and removes the finalizer of the replaced inactive   *)
(*     Pods (FinalizeReplaced).                                            *)
(*   - For an eviction, the job reconciler deletes the ungated Pods that   *)
(*     do not end (StopPod), and releases the quota when no Pod runs       *)
(*     (ReleaseAfterEviction).                                             *)
(*   - When the count of Succeeded Pods is the total count, the job        *)
(*     reconciler finishes the Workload (MarkFinished) and removes the     *)
(*     finalizer of all Pods (FinalizeFinished).                           *)
(*   - When the user deletes the Workload, the job reconciler deletes all  *)
(*     Pods (DeletionStop), removes their finalizer (DeletionFinalize),    *)
(*     and then removes the finalizer of the Workload (RemoveWorkload).    *)
(*   - When all Pods of a group without a Workload are deleted, the job    *)
(*     reconciler removes their finalizer (FinalizeTerminatingGroup).      *)
(*                                                                         *)
(* This spec refines Lifecycle directly (ContractSpec). The mapping:       *)
(*   - running: the Pods of the group in the phase Running, also the       *)
(*     terminating ones (RunCount). Kueue counts them too: Pod.IsActive.   *)
(*   - suspended: not started, a history variable. Kueue starts the group  *)
(*     with the first ungated Pod. The model step StopDone stops it after  *)
(*     the job reconciler deleted the ungated Pods.                        *)
(*   - jobDone: groupDone, a history variable. It becomes TRUE when the    *)
(*     group is finished (GroupFinished) for the first time.               *)
(*   - parallelism: the count. The model has no partial admission.         *)
(* The steps of the scheduler and of the Workload reconciler reuse the     *)
(* contract steps. The steps of the Pod integration write the facts        *)
(* themselves, so that TLC checks them against the contract.               *)
(*                                                                         *)
(* Open findings (the reports are drafts in findings/). The correct        *)
(* configurations turn each one off with an override from                  *)
(* MCPodGroup.tla:                                                         *)
(*   PG1. DeletionWaitsForPods: for a deleted Workload, the job reconciler *)
(*        deletes the Pods, removes their finalizer and then removes the   *)
(*        finalizer of the Workload. It does not wait until the deleted    *)
(*        Pods stop running. The quota is free while they run. The same    *)
(*        root cause as finding 8 of Controllers, but here Kubernetes does *)
(*        not block it. Override: NoRunningPods. Configuration:            *)
(*        finding-workload-deletion.                                       *)
(*                                                                         *)
(* Model limits (each one removes behaviors):                              *)
(*   1. One ClusterQueue, no Cohort, no preemption policy (Evict can       *)
(*      happen at any time), no node capacity: kube-scheduler can always   *)
(*      bind an ungated Pod.                                               *)
(*   2. Batch groups only: no serving groups (pod-group-serving), no fast  *)
(*      admission (pod-group-fast-admission), no groups with              *)
(*      retriable-in-group: false, one role for each group, no partial    *)
(*      admission, no TAS, no prebuilt Workload, no owner (StatefulSet,   *)
(*      LeaderWorkerSet). FailToStart has no step: the group start fails  *)
(*      for good only for a Pod that does not match its role.             *)
(*   3. Single Pods (without a group name) are out of scope. A group of    *)
(*      count 1 is not a single Pod: a single Pod is never active          *)
(*      (Pod.IsActive), its Workload is finished when the Pod ends, and   *)
(*      Kueue removes its finalizer only with the Workload.               *)
(*   4. ReclaimablePods: the Succeeded Pods of a running group still use   *)
(*      the quota. In Kueue, reconcileReclaimablePods frees it. The        *)
(*      contract has no reclaimable Pods (limit 1 of Lifecycle).          *)
(*   5. No informer lag: each reconcile reads the current Pods and the     *)
(*      current Workload, and the expectations of the excess Pods are     *)
(*      always satisfied. No API errors, no conflicts.                     *)
(*   6. Each terminating Pod ends before its grace period ends. In Kueue,  *)
(*      a Pod after its grace period is not active (PodActivity).          *)
(*   7. One step does the two API calls for one excess Pod: the removal of *)
(*      the finalizer and the deletion (removeExcessPods). The other       *)
(*      loops over the Pods of a group are one step for each Pod.          *)
(*   8. The user creates at most PodBudget Pods for a group, and creates   *)
(*      no Pod after the Workload deletion or after the group is finished. *)
(*      The user deletes only an unfinished Workload.                      *)
(*   9. No WaitForPodsReady, no MultiKueue, no AdmissionCheck controllers  *)
(*      (a check can only become Ready, as in the contract).               *)
(*                                                                         *)
(* Deadlock check: in Spec, Deactivate or Reactivate is always enabled for *)
(* a group with a Workload. A group without a Workload waits for Pods, or  *)
(* is gone (GroupIdle). MCPodGroup.progress.cfg checks ProgressSpec for a  *)
(* deadlock.                                                               *)
(*                                                                         *)
(* Kueue ref: kubernetes-sigs/kueue                                        *)
(*   e79c27d20973ccf21853e6f220e5789a8e42dab4 (main, 2026-12-23).          *)
(* Feature gates: the defaults of that ref. FinalizeTerminatingPodGroups,  *)
(* PodIntegrationValidateGroupOwner and                                    *)
(* DeclareWorkloadFailureOnUnretriablePodGroups are Beta and on.           *)
(* FastQuotaReleaseInPodIntegration is Alpha and off.                      *)
(* Wiki (background; the code is the truth):                               *)
(*   https://github.com/reruno/kueue-llm-wiki/blob/main/wiki/pod-group.md  *)
(*   https://github.com/reruno/kueue-llm-wiki/blob/main/wiki/              *)
(*   integration-plain-pod.md                                              *)
(***************************************************************************)
\* The Kueue code below writes a fact of this spec, and the spec has no
\* step for it on purpose.
\* @not-modeled: pkg/controller/jobframework.JobReconciler.stopJobWithoutMatchingWorkload:
\*       a group without a Workload has no ungated Pod in the model, so
\*       the group is always suspended there.
\* @not-modeled: pkg/controller/jobframework.JobReconciler.reconcileReclaimablePods:
\*       model limit 4.
\* @not-modeled: pkg/controller/jobframework.JobReconciler.finalizeWorkloads:
\*       Load finds no Pod of the group. In the model, the Pods of a group
\*       with an unfinished Workload are never all gone: Kueue removes a
\*       finalizer before the finish only for an excess Pod or a replaced
\*       Pod, and the deletion path removes the Workload itself.

EXTENDS Naturals, FiniteSets, KueueUtils

CONSTANTS
    \* The constants of the contract (see Lifecycle).
    Workloads,        \* The Pod groups. Each group has one Workload.
    Quota,            \* The nominal quota of the ClusterQueue, in Pods.
    MaxCount,         \* The largest total count of one group.
    AdmissionChecks,  \* TRUE if the ClusterQueue has AdmissionChecks.
    WorkloadDeletion, \* TRUE if the user can delete a Workload.
    ElasticSlices,    \* Must be <<>>: no elastic Job.
    \* The user.
    PodBudget,        \* The most Pods that the user creates for one group.
    UserDeletes       \* TRUE if the user can delete a Pod.

ASSUME
    /\ ElasticSlices = <<>>
    /\ MaxCount \in Nat \ {0}
    /\ PodBudget \in Nat
    /\ UserDeletes \in BOOLEAN

-----------------------------------------------------------------------------
(* The states of a Pod                                                     *)

\* A Pod has a phase, a deletionTimestamp (it is deleting) and the
\* finalizer kueue.x-k8s.io/managed. One name for each combination:
\*   G   gated (scheduling gate kueue.x-k8s.io/admission), Pending
\*   P   ungated, Pending, not bound
\*   R   bound, Running
\*   S   Succeeded
\*   F   Failed
\* The suffix: none = the finalizer, not deleting; "0" = no finalizer, not
\* deleting; "d" = the finalizer, deleting; "x" (R only) = no finalizer,
\* deleting. A deleting Pod without the finalizer that does not run is
\* gone: the API server removes it. kube-scheduler does not bind a
\* deleting Pod.
PodStates == {"G", "G0", "Gd", "P", "P0", "Pd", "R", "R0", "Rd", "Rx",
              "S", "S0", "Sd", "F", "F0", "Fd"}

\* The value for a Pod that the API server removed.
Gone == "gone"

Fin       == {"G", "Gd", "P", "Pd", "R", "Rd", "S", "Sd", "F", "Fd"}
Deleting  == {"Gd", "Pd", "Rd", "Rx", "Sd", "Fd"}
Gated     == {"G", "G0", "Gd"}
Ungated   == PodStates \ Gated
Running   == {"R", "R0", "Rd", "Rx"}
Succeeded == {"S", "S0", "Sd"}
Failed    == {"F", "F0", "Fd"}

\* The Pods that can run, run or succeeded: IsPodRunnableOrSucceeded. A
\* deleting Pod without a node cannot run. The others are inactive.
\* @code: pkg/controller/jobs/pod.IsPodRunnableOrSucceeded
Active   == PodStates \ {"Gd", "Pd", "F", "F0", "Fd"}
Inactive == PodStates \ Active

\* The ungated Pods that Pod.Stop deletes for an eviction: not deleting,
\* not gated, not Succeeded or Failed (podSuspended).
LiveUngated == {"P", "P0", "R", "R0"}

\* The state of a Pod after a deletion: the API server sets the
\* deletionTimestamp, or removes a Pod without the finalizer that does
\* not run.
DeleteOf(s) ==
    CASE s = "G"  -> "Gd" [] s = "P"  -> "Pd" [] s = "R"  -> "Rd"
      [] s = "S"  -> "Sd" [] s = "F"  -> "Fd" [] s = "R0" -> "Rx"
      [] s \in {"G0", "P0", "S0", "F0"} -> Gone

\* The state of a Pod after the removal of the finalizer.
UnfinOf(s) ==
    CASE s = "G"  -> "G0" [] s = "P"  -> "P0" [] s = "R"  -> "R0"
      [] s = "S"  -> "S0" [] s = "F"  -> "F0" [] s = "Rd" -> "Rx"
      [] s \in {"Gd", "Pd", "Sd", "Fd"} -> Gone

\* The state of a Pod after the removal of the gate.
UngateOf(s) == IF s = "G" THEN "P" ELSE "P0"

\* The state of a Pod after kube-scheduler binds it.
BindOf(s) == IF s = "P" THEN "R" ELSE "R0"

\* The states of a running Pod after its end. A terminating Pod without
\* the finalizer is gone after its end.
EndsOf(s) ==
    CASE s = "R"  -> {"S", "F"}
      [] s = "R0" -> {"S0", "F0"}
      [] s = "Rd" -> {"Sd", "Fd"}
      [] s = "Rx" -> {Gone}

\* The bag b of Pod states after one Pod moves from s to t.
Moved(b, s, t) ==
    IF t = Gone THEN [b EXCEPT ![s] = @ - 1]
    ELSE [b EXCEPT ![s] = @ - 1, ![t] = @ + 1]

\* A bag without Pods.
NoPods == [s \in PodStates |-> 0]

VARIABLES
    \* The Workload of the group (see Lifecycle). Its name is the name of
    \* the group.
    \* @writes: api kueue.x-k8s.io/Workload
    count,      \* count[g]: spec.podSets[0].count, the total count.
    active,     \* active[g]: spec.active.
    reserved,   \* reserved[g]: QuotaReserved=True.
    admission,  \* admission[g]: the Pod count in status.admission; 0 if
                \* unset.
    admitted,   \* admitted[g]: Admitted=True.
    evicted,    \* evicted[g]: Evicted=True.
    finished,   \* finished[g]: Finished=True.
    deleting,   \* deleting[g]: the Workload has a deletionTimestamp. It
                \* stays TRUE after the object is gone.
    created,    \* created[g]: always TRUE (no elastic Job).
    replFor,    \* replFor[g]: always NoSlice (no elastic Job).
    exists,     \* exists[g]: the Workload object exists in the API server.
    \* The Pods of the group.
    \* @writes: api core/Pod
    pods,       \* pods[g][s]: the count of the Pods of g in the state s.
    \* @writes: none: a bound of the model, not a fact of Kueue.
    made,       \* made[g]: the count of the Pods that the user created.
    \* @writes: none: history variables for the mapping to the contract.
    started,    \* started[g]: Kueue ungated a Pod for the admission, and
                \* did not stop the group after that (see StopDone).
    groupDone   \* groupDone[g]: the group was finished (GroupFinished)
                \* once.

wlVars  == <<count, active, reserved, admission, admitted, evicted, finished,
             deleting, created, replFor>>
grpVars == <<exists, pods, made, started, groupDone>>
vars    == <<wlVars, grpVars>>

-----------------------------------------------------------------------------
(* The Pods of a group                                                     *)

\* The count of the Pods of g with a state in S.
Num(g, S) == SumOver(pods[g], S)

\* The count of the Pods in the bag b with a state in S.
BagNum(b, S) == SumOver(b, S)

\* The group has a Pod in the phase Running that is not gated. The model
\* has no grace period (model limit 6).
\* @code: pkg/controller/jobs/pod.Pod.IsActive
\* @code: pkg/controller/jobs/pod.PodActivity
IsActive(g) == Num(g, Running) > 0

\* The group is suspended: a Pod is gated, Succeeded or Failed.
\* @code: pkg/controller/jobs/pod.Pod.IsSuspended
IsSuspended(g) == Num(g, Gated \cup Succeeded \cup Failed) > 0

\* The group is finished: the count of Succeeded Pods is the total count.
\* The model has only retriable batch groups (model limit 2).
\* @code: pkg/controller/jobs/pod.Pod.Finished
GroupFinished(g) == Num(g, Succeeded) = count[g]

\* The contract variable running.
RunCount == [g \in Workloads |-> Num(g, Running)]

\* The contract variable suspended.
Stopped == [g \in Workloads |-> ~started[g]]

Contract == INSTANCE Lifecycle
                WITH running <- RunCount, suspended <- Stopped,
                     nominalQuota <- Quota,
                     jobDone <- groupDone, parallelism <- count,
                     \* The spec does not track the AdmissionCheck states
                     \* (the default CheckNames = {} of Lifecycle): the
                     \* checks are abstract.
                     checks <- [w \in Workloads |-> [c \in {} |-> "Pending"]]

-----------------------------------------------------------------------------
(* The Pods that the job reconciler keeps                                  *)

\* The order of the active Pods (sortActivePods): the Pods with the
\* finalizer first, then the ungated Pods, then the older Pods. The model
\* does not track the age, so a rank is a class of Pods, and Kueue keeps
\* the oldest Pods of a class first.
\* @code: pkg/controller/jobs/pod.sortActivePods
Rank(s) ==
    CASE s \in {"P", "R", "Rd", "S", "Sd"} -> 1
      [] s = "G"                           -> 2
      [] s \in {"P0", "R0", "Rx", "S0"}    -> 3
      [] s = "G0"                          -> 4

\* The count of the Pods of g with a state in A and a rank below k.
RankedBelow(g, A, k) == Num(g, {t \in A : Rank(t) < k})

\* Kueue keeps a Pod of g in the state s, from the active Pods in A: the
\* Pods before it in the order are fewer than the total count.
Kept(g, s, A) == RankedBelow(g, A, Rank(s)) < count[g]

\* The newest Pod of g in the state s is an excess Pod: the Pods in A up
\* to its rank are more than the total count.
\* @code: pkg/controller/jobs/pod.Pod.FindMatchingWorkloads
IsExcess(g, s, A) == RankedBelow(g, A, Rank(s) + 1) > count[g]

\* The state of an excess Pod after removeExcessPods: no finalizer, and
\* deleting.
ExcessTo(s) ==
    LET u == IF s \in Fin THEN UnfinOf(s) ELSE s
    IN  IF u = Gone \/ u \in Deleting THEN u ELSE DeleteOf(u)

\* The count of the inactive Pods that Kueue finalizes for g because new
\* Pods replace them: min(inactive, inactive + active - count). The Pods
\* without the finalizer come last in sortInactivePods, so Kueue selects
\* them first, and their patch changes nothing.
\* @code: pkg/controller/jobs/pod.sortInactivePods
Replaced(g) ==
    LET i == Num(g, Inactive)
    IN  Min(i, i + Num(g, Active) - count[g])

-----------------------------------------------------------------------------
(* The path of the job reconciler (ReconcileGenericJob)                    *)

\* Load does not finalize the group: a Pod is not deleting, or the
\* Workload exists (FinalizeTerminatingPodGroups).
\* @code: pkg/controller/jobs/pod.Pod.Load
LoadsGroup(g) == exists[g] \/ Num(g, PodStates \ Deleting) > 0

\* The reconciler gets past reconcileFinishedWorkload and
\* reconcileDeletedWorkload with a Workload.
PastDeletion(g) == exists[g] /\ ~finished[g] /\ ~deleting[g]

\* The reconciler gets past reconcileFinishedJob.
PastFinishedJob(g) == PastDeletion(g) /\ ~GroupFinished(g)

\* The reconciler has no Workload and calls handleJobWithNoWorkload: the
\* group is not finished, and no Pod runs.
NoWorkloadPath(g) ==
    /\ ~exists[g] /\ LoadsGroup(g)
    /\ ~GroupFinished(g) /\ ~IsActive(g)

\* The Pods that ConstructComposableWorkload finalizes: the inactive Pods
\* and the deleting Pods that can run (dropTerminatingPods).
FinalizeFirst == {"Gd", "Pd", "F", "Fd", "Rd", "Sd"}

\* The active Pods that ConstructComposableWorkload counts.
CreateActive == Active \ Deleting

-----------------------------------------------------------------------------
(* Actions of the user                                                     *)

\* The user can create a Pod for g.
CanCreatePod(g) == made[g] < PodBudget /\ ~deleting[g] /\ ~groupDone[g]

\* @env: user: the user creates a Pod of the group. The Pod webhook of
\*       Kueue adds the gate kueue.x-k8s.io/admission and the finalizer
\*       kueue.x-k8s.io/managed (PodWebhook.Default).
CreatePod(g) ==
    /\ CanCreatePod(g)
    /\ pods' = [pods EXCEPT ![g]["G"] = @ + 1]
    /\ made' = [made EXCEPT ![g] = @ + 1]
    /\ UNCHANGED <<wlVars, exists, started, groupDone>>

\* @env: user: the user deletes a Pod of the group.
DeletePod(g, s) ==
    /\ UserDeletes
    /\ s \notin Deleting /\ pods[g][s] > 0
    /\ pods' = [pods EXCEPT ![g] = Moved(@, s, DeleteOf(s))]
    /\ UNCHANGED <<wlVars, exists, made, started, groupDone>>

\* @env: user: the user sets spec.active=false.
Deactivate(g) ==
    /\ exists[g]
    /\ UNCHANGED grpVars
    /\ Contract!Deactivate(g)

\* @env: user: the user sets spec.active=true.
Reactivate(g) ==
    /\ exists[g]
    /\ UNCHANGED grpVars
    /\ Contract!Reactivate(g)

\* @env: user: the user deletes the Workload. The finalizer
\*       kueue.x-k8s.io/resource-in-use keeps it.
DeleteWorkload(g) ==
    /\ exists[g]
    /\ UNCHANGED grpVars
    /\ Contract!DeleteWorkload(g)

-----------------------------------------------------------------------------
(* Actions of the Kueue scheduler and of the Workload reconciler           *)

\* The scheduler reserves quota for g. A deleted Workload is not in the
\* queue.
\* @code: pkg/scheduler.Scheduler.schedule
\* @code: pkg/scheduler.Scheduler.admit
\* @code: pkg/scheduler.Scheduler.patchWorkloadAdmission
Reserve(g) ==
    /\ exists[g] /\ ~deleting[g]
    /\ UNCHANGED grpVars
    /\ Contract!Reserve(g)

\* All AdmissionChecks of g are Ready. The Workload reconciler sets
\* Admitted.
\* @code: pkg/controller/core.WorkloadReconciler.syncAdmittedCondition
\* @code: pkg/workload.SyncAdmittedCondition
AdmitAfterChecks(g) ==
    /\ UNCHANGED grpVars
    /\ Contract!AdmitAfterChecks(g)

\* A component evicts g (see Lifecycle!Evict).
\* @code: pkg/controller/core.WorkloadReconciler.reconcileQuotaReserved
\* @code: pkg/workload.Evict
Evict(g) ==
    /\ UNCHANGED grpVars
    /\ Contract!Evict(g)

\* The Workload reconciler evicts an inactive Workload.
\* @code: pkg/controller/core.WorkloadReconciler.reconcileInactive
\* @code: pkg/workload.Evict
EvictInactive(g) ==
    /\ exists[g]
    /\ UNCHANGED grpVars
    /\ Contract!EvictInactive(g)

\* The Workload reconciler removes the reservation of g that is not
\* admitted, because its queue is stopped (see Lifecycle).
\* @code: pkg/controller/core.WorkloadReconciler.reconcileOnLocalQueueActiveState
\* @code: pkg/controller/core.WorkloadReconciler.reconcileOnClusterQueueActiveState
\* @code: pkg/controller/core.WorkloadReconciler.markUnadmitted
UnreserveOnQueueStop(g) ==
    /\ UNCHANGED grpVars
    /\ Contract!UnreserveOnQueueStop(g)

-----------------------------------------------------------------------------
(* Actions of the job reconciler: a group without a Workload               *)

\* All Pods of g are deleting, and no Workload has the name of the group.
\* Load returns ShouldFinalize, and the reconciler removes the finalizer
\* of each Pod (FinalizeTerminatingPodGroups).
\* @code: pkg/controller/jobs/pod.Pod.Load
\* @code: pkg/controller/jobframework.JobReconciler.finalize
\* @code: pkg/controller/jobs/pod.Pod.Finalize
FinalizeTerminatingGroup(g, s) ==
    /\ ~exists[g] /\ ~LoadsGroup(g)
    /\ s \in Fin /\ pods[g][s] > 0
    /\ pods' = [pods EXCEPT ![g] = Moved(@, s, UnfinOf(s))]
    /\ UNCHANGED <<wlVars, exists, made, started, groupDone>>

\* ConstructComposableWorkload removes the finalizer of an inactive Pod or
\* of a deleting Pod that can run, before it counts the Pods.
\* @code: pkg/controller/jobframework.JobReconciler.handleJobWithNoWorkload
\* @code: pkg/controller/jobs/pod.Pod.ConstructComposableWorkload
\* @code: pkg/controller/jobs/pod.Pod.finalizePods
FinalizeBeforeCreate(g, s) ==
    /\ NoWorkloadPath(g)
    /\ s \in FinalizeFirst /\ pods[g][s] > 0
    /\ pods' = [pods EXCEPT ![g] = Moved(@, s, UnfinOf(s))]
    /\ UNCHANGED <<wlVars, exists, made, started, groupDone>>

\* ConstructComposableWorkload has finalized the Pods of FinalizeFirst,
\* and the group has at least the total count of active Pods. With fewer
\* Pods, validatePodGroupMetadata returns an unretryable error.
ReadyToCreate(g) ==
    /\ NoWorkloadPath(g)
    /\ Num(g, FinalizeFirst) = 0
    /\ Num(g, CreateActive) >= count[g]

\* ConstructComposableWorkload removes the finalizer of an excess Pod and
\* deletes it (model limit 7).
\* @code: pkg/controller/jobs/pod.Pod.ConstructComposableWorkload
\* @code: pkg/controller/jobs/pod.Pod.removeExcessPods
RemoveExcessBeforeCreate(g, s) ==
    /\ ReadyToCreate(g)
    /\ s \in CreateActive /\ pods[g][s] > 0
    /\ IsExcess(g, s, CreateActive)
    /\ pods' = [pods EXCEPT ![g] = Moved(@, s, ExcessTo(s))]
    /\ UNCHANGED <<wlVars, exists, made, started, groupDone>>

\* The group has exactly the total count of active Pods: the excess Pods
\* are gone.
HasAllPods(g) == Num(g, CreateActive) = count[g]

\* The job reconciler creates the Workload of the group. The Workload is
\* pending.
\* @code: pkg/controller/jobframework.JobReconciler.handleJobWithNoWorkload
\* @code: pkg/controller/jobs/pod.Pod.ConstructComposableWorkload
\* @code: pkg/workload.Create
CreateWorkload(g) ==
    /\ ReadyToCreate(g)
    /\ HasAllPods(g)
    /\ exists' = [exists EXCEPT ![g] = TRUE]
    /\ UNCHANGED <<wlVars, pods, made, started, groupDone>>

-----------------------------------------------------------------------------
(* Actions of the job reconciler: FindMatchingWorkloads                    *)

\* FindMatchingWorkloads removes the finalizer of an excess active Pod
\* and deletes it (model limit 7). It runs for each reconcile of a group
\* with a Workload, also for a finished or deleted Workload.
\* @code: pkg/controller/jobframework.JobReconciler.ensureMatchingWorkload
\* @code: pkg/controller/jobs/pod.Pod.FindMatchingWorkloads
\* @code: pkg/controller/jobs/pod.Pod.removeExcessPods
RemoveExcess(g, s) ==
    /\ exists[g]
    /\ s \in Active /\ pods[g][s] > 0
    /\ s # "Rx"
    /\ IsExcess(g, s, Active)
    /\ pods' = [pods EXCEPT ![g] = Moved(@, s, ExcessTo(s))]
    /\ UNCHANGED <<wlVars, exists, made, started, groupDone>>

\* FindMatchingWorkloads removes the finalizer of an inactive Pod that a
\* new Pod replaces (finalizePods).
\* @code: pkg/controller/jobs/pod.Pod.FindMatchingWorkloads
\* @code: pkg/controller/jobs/pod.Pod.finalizePods
FinalizeReplaced(g, s) ==
    /\ exists[g]
    /\ s \in Inactive \cap Fin /\ pods[g][s] > 0
    /\ Replaced(g) > Num(g, Inactive \ Fin)
    /\ pods' = [pods EXCEPT ![g] = Moved(@, s, UnfinOf(s))]
    /\ UNCHANGED <<wlVars, exists, made, started, groupDone>>

-----------------------------------------------------------------------------
(* Actions of the job reconciler: start                                    *)

\* The job reconciler starts the group: the Workload is admitted, not
\* evicted, not finished and not deleted, and the group is not finished.
\* @code: pkg/controller/jobframework.JobReconciler.reconcileSuspendedJob
\* @code: pkg/workload.IsAdmitted
CanUngate(g) == PastFinishedJob(g) /\ ~evicted[g] /\ admitted[g]

\* Run removes the gate of a gated Pod that Kueue keeps for the Workload.
\* One patch for each Pod. The first ungated Pod of an admission starts
\* the group (StartJob of the contract).
\* @code: pkg/controller/jobframework.JobReconciler.startJob
\* @code: pkg/controller/jobs/pod.Pod.Run
Ungate(g, s) ==
    /\ s \in {"G", "G0"} /\ pods[g][s] > 0
    /\ CanUngate(g)
    /\ Kept(g, s, Active)
    /\ pods' = [pods EXCEPT ![g] = Moved(@, s, UngateOf(s))]
    /\ started' = [started EXCEPT ![g] = TRUE]
    /\ UNCHANGED <<wlVars, exists, made, groupDone>>

-----------------------------------------------------------------------------
(* Actions of the job reconciler: stop and release                         *)

\* The job reconciler stops the group of an evicted Workload
\* (reconcileEvicted), or of a Workload that is not admitted while no Pod
\* is suspended (reconcileNotAdmittedJob).
StopsGroup(g) ==
    /\ PastFinishedJob(g)
    /\ evicted[g] \/ (~admitted[g] /\ ~IsSuspended(g))

\* Pod.Stop deletes an ungated Pod that does not end. It skips the gated,
\* the Succeeded, the Failed and the deleting Pods. The Pod keeps its
\* finalizer.
\* @code: pkg/controller/jobframework.JobReconciler.reconcileEvicted
\* @code: pkg/controller/jobframework.JobReconciler.reconcileNotAdmittedJob
\* @code: pkg/controller/jobframework.JobReconciler.stopJob
\* @code: pkg/controller/jobs/pod.Pod.Stop
StopPod(g, s) ==
    /\ StopsGroup(g)
    /\ s \in LiveUngated /\ pods[g][s] > 0
    /\ pods' = [pods EXCEPT ![g] = Moved(@, s, DeleteOf(s))]
    /\ UNCHANGED <<wlVars, exists, made, started, groupDone>>

\* @env: model: the group is stopped (StopJob of the contract): Kueue
\*       deleted all ungated Pods that do not end, for an evicted, not
\*       admitted or deleted Workload. A history step: the release steps
\*       need it first.
StopDone(g) ==
    /\ started[g] /\ ~groupDone[g] /\ ~finished[g]
    /\ evicted[g] \/ ~admitted[g] \/ deleting[g]
    /\ Num(g, LiveUngated) = 0
    /\ started' = [started EXCEPT ![g] = FALSE]
    /\ UNCHANGED <<wlVars, exists, pods, made, groupDone>>

\* The release after eviction waits until no Pod of the group runs: the
\* group is not active.
\* @code: pkg/controller/jobs/pod.Pod.IsActive
ReleaseWaits(g) == ~IsActive(g)

\* After Pod.Stop, the group is not active, and the job reconciler
\* releases the quota. The same reconcile deleted the ungated Pods that do
\* not end (StopPod). The history guard ~started only orders this step
\* after StopDone.
\* @code: pkg/controller/jobframework.JobReconciler.reconcileEvicted
\* @code: pkg/controller/jobframework.JobReconciler.clearAdmissionAfterEviction
\* @code: pkg/workload.ReleaseQuotaAfterEviction
ReleaseAfterEviction(g) ==
    /\ PastFinishedJob(g) /\ evicted[g] /\ reserved[g]
    /\ Num(g, LiveUngated) = 0
    /\ ReleaseWaits(g)
    /\ ~started[g]
    /\ reserved'  = [reserved  EXCEPT ![g] = FALSE]
    /\ admission' = [admission EXCEPT ![g] = 0]
    /\ admitted'  = [admitted  EXCEPT ![g] = FALSE]
    /\ UNCHANGED <<count, active, evicted, finished, deleting, created, replFor,
                   grpVars>>

-----------------------------------------------------------------------------
(* Actions of the job reconciler: finish                                   *)

\* The group is finished, and the job reconciler finishes the Workload.
\* @code: pkg/controller/jobframework.JobReconciler.reconcileFinishedJob
\* @code: pkg/workload.Finish
MarkFinished(g) ==
    /\ PastDeletion(g) /\ GroupFinished(g)
    /\ finished' = [finished EXCEPT ![g] = TRUE]
    /\ UNCHANGED <<count, active, reserved, admission, admitted, evicted,
                   deleting, created, replFor, grpVars>>

\* The job reconciler removes the finalizer of the Pods of a finished
\* Workload.
FinalizesFinished(g) == exists[g] /\ finished[g]

\* finalizeJob removes the finalizer of each Pod of the group, one patch
\* for each Pod. reconcileFinishedJob does it after it finishes the
\* Workload, and reconcileFinishedWorkload does it again in each reconcile
\* of a finished Workload.
\* @code: pkg/controller/jobframework.JobReconciler.reconcileFinishedWorkload
\* @code: pkg/controller/jobframework.JobReconciler.finalizeJob
\* @code: pkg/controller/jobs/pod.Pod.Finalize
FinalizeFinished(g, s) ==
    /\ FinalizesFinished(g)
    /\ s \in Fin /\ pods[g][s] > 0
    /\ pods' = [pods EXCEPT ![g] = Moved(@, s, UnfinOf(s))]
    /\ UNCHANGED <<wlVars, exists, made, started, groupDone>>

-----------------------------------------------------------------------------
(* Actions of the job reconciler: Workload deletion                        *)

\* The reconciler is in reconcileDeletedWorkload.
InDeletion(g) == exists[g] /\ ~finished[g] /\ deleting[g]

\* Pod.Stop with the reason WorkloadDeleted deletes a Pod that is not
\* deleting: also a gated, a Succeeded or a Failed Pod.
\* @code: pkg/controller/jobframework.JobReconciler.reconcileDeletedWorkload
\* @code: pkg/controller/jobframework.JobReconciler.stopJob
\* @code: pkg/controller/jobs/pod.Pod.Stop
DeletionStop(g, s) ==
    /\ InDeletion(g)
    /\ s \notin Deleting /\ pods[g][s] > 0
    /\ pods' = [pods EXCEPT ![g] = Moved(@, s, DeleteOf(s))]
    /\ UNCHANGED <<wlVars, exists, made, started, groupDone>>

\* Pod.Stop removes the finalizer of a deleting Pod (shouldFinalizeNow is
\* TRUE for a deletion), also of a Pod that still runs.
\* @code: pkg/controller/jobs/pod.Pod.Stop
\* @code: pkg/controller/jobs/pod.Pod.shouldFinalizeNow
DeletionFinalize(g, s) ==
    /\ InDeletion(g)
    /\ s \in Deleting \cap Fin /\ pods[g][s] > 0
    /\ pods' = [pods EXCEPT ![g] = Moved(@, s, UnfinOf(s))]
    /\ UNCHANGED <<wlVars, exists, made, started, groupDone>>

\* The removal of the Workload finalizer waits for the Pods. Kueue does
\* not wait: it removes the finalizer right after Pod.Stop (open finding
\* PG1).
\* @code: pkg/controller/jobframework.JobReconciler.reconcileDeletedWorkload
DeletionWaitsForPods(g) == TRUE

\* After Pod.Stop, all Pods are deleting and have no finalizer. Only
\* the running ones are still there. The job reconciler removes the
\* finalizer of the Workload, and the API server removes the Workload. Its
\* quota is free. The history guard only orders this step after StopDone.
\* @code: pkg/controller/jobframework.JobReconciler.reconcileDeletedWorkload
\* @code: pkg/workload.RemoveFinalizer
RemoveWorkload(g) ==
    /\ InDeletion(g)
    /\ \A s \in PodStates \ {"Rx"} : pods[g][s] = 0
    /\ DeletionWaitsForPods(g)
    /\ ~started[g] \/ groupDone[g]
    /\ exists'    = [exists    EXCEPT ![g] = FALSE]
    /\ reserved'  = [reserved  EXCEPT ![g] = FALSE]
    /\ admission' = [admission EXCEPT ![g] = 0]
    /\ admitted'  = [admitted  EXCEPT ![g] = FALSE]
    /\ UNCHANGED <<count, active, evicted, finished, deleting, created, replFor,
                   pods, made, started, groupDone>>

-----------------------------------------------------------------------------
(* Actions of Kubernetes                                                   *)

\* @env: kubernetes: kube-scheduler binds an ungated Pending Pod that is
\*       not deleting, and the Pod runs (model limit 1).
Bind(g, s) ==
    /\ s \in {"P", "P0"} /\ pods[g][s] > 0
    /\ pods' = [pods EXCEPT ![g] = Moved(@, s, BindOf(s))]
    /\ UNCHANGED <<wlVars, exists, made, started, groupDone>>

\* @env: kubernetes: a running Pod ends: it succeeds or fails. A deleted
\*       Pod ends within its grace period (model limit 6). If the group is
\*       finished for the first time, this is JobComplete of the contract.
PodEnd(g, s, t) ==
    /\ s \in Running /\ pods[g][s] > 0
    /\ t \in EndsOf(s)
    /\ pods' = [pods EXCEPT ![g] = Moved(@, s, t)]
    /\ groupDone' = [groupDone EXCEPT ![g] =
                        @ \/ BagNum(Moved(pods[g], s, t), Succeeded) = count[g]]
    /\ UNCHANGED <<wlVars, exists, made, started>>

-----------------------------------------------------------------------------
(* Specification                                                           *)

Init ==
    /\ count     \in [Workloads -> 1..MaxCount]
    /\ active    = [g \in Workloads |-> TRUE]
    /\ reserved  = [g \in Workloads |-> FALSE]
    /\ admission = [g \in Workloads |-> 0]
    /\ admitted  = [g \in Workloads |-> FALSE]
    /\ evicted   = [g \in Workloads |-> FALSE]
    /\ finished  = [g \in Workloads |-> FALSE]
    /\ deleting  = [g \in Workloads |-> FALSE]
    /\ created   = [g \in Workloads |-> TRUE]
    /\ replFor   = [g \in Workloads |-> Contract!NoSlice]
    /\ exists    = [g \in Workloads |-> FALSE]
    /\ pods      = [g \in Workloads |-> NoPods]
    /\ made      = [g \in Workloads |-> 0]
    /\ started   = [g \in Workloads |-> FALSE]
    /\ groupDone = [g \in Workloads |-> FALSE]

\* The group g has nothing more to do: its Workload is finished, or it
\* has no Workload, the user creates no more Pods, and it has fewer gated
\* Pods than the total count.
GroupIdle(g) ==
    \/ finished[g]
    \/ /\ ~exists[g] /\ ~CanCreatePod(g)
       /\ \A s \in PodStates \ {"G"} : pods[g][s] = 0
       /\ pods[g]["G"] < count[g]

\* The expected terminal state.
Done == \A g \in Workloads : GroupIdle(g)

\* @env: model: all groups are idle, and TLC needs a step that stutters.
Terminate == Done /\ UNCHANGED vars

\* The steps of g without disruptions: the Pods only succeed.
ProgressStep(g) ==
    \/ CreatePod(g) \/ CreateWorkload(g)
    \/ Reserve(g) \/ AdmitAfterChecks(g) \/ MarkFinished(g)
    \/ \E s \in PodStates :
           \/ FinalizeBeforeCreate(g, s) \/ RemoveExcessBeforeCreate(g, s)
           \/ RemoveExcess(g, s) \/ FinalizeReplaced(g, s)
           \/ Ungate(g, s) \/ Bind(g, s) \/ FinalizeFinished(g, s)
           \/ \E t \in Succeeded : PodEnd(g, s, t)

\* The disruptions of g and their cleanup steps.
DisruptionStep(g) ==
    \/ Evict(g) \/ EvictInactive(g) \/ UnreserveOnQueueStop(g)
    \/ Deactivate(g) \/ Reactivate(g) \/ DeleteWorkload(g)
    \/ StopDone(g) \/ ReleaseAfterEviction(g) \/ RemoveWorkload(g)
    \/ \E s \in PodStates :
           \/ DeletePod(g, s) \/ StopPod(g, s)
           \/ DeletionStop(g, s) \/ DeletionFinalize(g, s)
           \/ FinalizeTerminatingGroup(g, s)
           \/ \E t \in Failed \cup {Gone} : PodEnd(g, s, t)

Next ==
    \/ \E g \in Workloads : ProgressStep(g) \/ DisruptionStep(g)
    \/ Terminate

Spec == Init /\ [][Next]_vars

\* Fairness: the job reconciler, the Workload reconciler and the kubelet
\* keep working. A deleted Pod ends (model limit 6). A running Pod that
\* is not deleted can run for ever. The user, the scheduler and the
\* evictors get no fairness.
Fairness(g) ==
    /\ WF_vars(\E s \in PodStates :
                   \/ FinalizeBeforeCreate(g, s) \/ RemoveExcessBeforeCreate(g, s)
                   \/ RemoveExcess(g, s) \/ FinalizeReplaced(g, s))
    /\ WF_vars(CreateWorkload(g))
    /\ WF_vars(\E s \in PodStates : StopPod(g, s))
    /\ WF_vars(StopDone(g))
    /\ WF_vars(ReleaseAfterEviction(g))
    /\ WF_vars(MarkFinished(g))
    /\ WF_vars(EvictInactive(g))
    /\ WF_vars(\E s \in PodStates : FinalizeFinished(g, s))
    /\ WF_vars(\E s \in PodStates : DeletionStop(g, s) \/ DeletionFinalize(g, s))
    /\ WF_vars(RemoveWorkload(g))
    /\ WF_vars(\E s \in PodStates : FinalizeTerminatingGroup(g, s))
    /\ WF_vars(\E s \in {"Rd", "Rx"} : \E t \in EndsOf(s) : PodEnd(g, s, t))

FairSpec == Spec /\ \A g \in Workloads : Fairness(g)

\* The runs without disruptions: the user creates the Pods, and every
\* component keeps working.
ProgressNext ==
    \/ \E g \in Workloads : ProgressStep(g)
    \/ Terminate

ProgressSpec ==
    /\ Init /\ [][ProgressNext]_vars
    /\ \A g \in Workloads : WF_vars(ProgressStep(g))

-----------------------------------------------------------------------------
(* Invariants                                                              *)

TypeOK ==
    /\ count     \in [Workloads -> 1..MaxCount]
    /\ active    \in [Workloads -> BOOLEAN]
    /\ reserved  \in [Workloads -> BOOLEAN]
    /\ admission \in [Workloads -> 0..MaxCount]
    /\ admitted  \in [Workloads -> BOOLEAN]
    /\ evicted   \in [Workloads -> BOOLEAN]
    /\ finished  \in [Workloads -> BOOLEAN]
    /\ deleting  \in [Workloads -> IF WorkloadDeletion THEN BOOLEAN ELSE {FALSE}]
    /\ created   = [g \in Workloads |-> TRUE]
    /\ replFor   = [g \in Workloads |-> Contract!NoSlice]
    /\ exists    \in [Workloads -> BOOLEAN]
    /\ pods      \in [Workloads -> [PodStates -> 0..PodBudget]]
    /\ made      \in [Workloads -> 0..PodBudget]
    /\ started   \in [Workloads -> BOOLEAN]
    /\ groupDone \in [Workloads -> BOOLEAN]

\* The ungated Pods of a group that can run, run or succeeded are at most
\* the total count. If this fails, Kueue starts more Pods than the
\* Workload admits.
\* Origin: upstream intent. FindMatchingWorkloads keeps at most the PodSet
\* count of active Pods ("Cleanup excess pods for each workload pod set
\* (role)"), and Run ungates only the kept Pods.
UngatedWithinCount ==
    \A g \in Workloads : Num(g, Active \cap Ungated) <= count[g]

-----------------------------------------------------------------------------
(* Properties of steps                                                     *)

\* Kueue removes the gate of a Pod only for an admitted Workload that is
\* not evicted, not finished and not deleted.
\* Origin: upstream intent (the scheduling gate kueue.x-k8s.io/admission
\* holds the Pods until the admission; wiki pod-group.md).
UngateOnlyWhenAdmitted ==
    [][\A g \in Workloads :
          Num(g, {"P", "P0"})' > Num(g, {"P", "P0"}) =>
              admitted[g] /\ ~evicted[g] /\ ~finished[g] /\ ~deleting[g]]_vars

-----------------------------------------------------------------------------
(* Temporal properties                                                     *)

\* No Pod of the group has the finalizer kueue.x-k8s.io/managed.
NoFinalizer(g) == Num(g, Fin) = 0

\* Under FairSpec: after the Workload is finished or deleted, Kueue
\* removes the finalizer of all Pods of the group.
\* Origin: upstream intent (the finalizer only keeps the Pods for the
\* accounting of the group; the job reconciler removes it in finalizeJob
\* and in Pod.Stop for a deletion).
FinalizersReleasedFor(g) == (finished[g] \/ deleting[g]) ~> NoFinalizer(g)

\* The group has at least the total count of runnable Pods that are not
\* deleting.
EnoughPods(g) == Num(g, CreateActive) >= count[g]

\* Under FairSpec: a group that keeps the total count of Pods gets a
\* Workload.
\* Origin: upstream intent (wiki pod-group.md: Kueue creates the Workload
\* when the group has pod-group-total-count Pods).
WorkloadCreatedFor(g) == <>[]EnoughPods(g) => <>exists[g]

\* Under ProgressSpec: every group finishes, also when the groups compete
\* for quota.
\* Origin: model assumption (each Pod succeeds once it runs).
Progress == <>(\A g \in Workloads : finished[g])

-----------------------------------------------------------------------------
(* The contract properties, for the configurations                         *)

ContractSpec                    == Contract!RefinementSpec
ContractQuotaSafety             == Contract!QuotaSafety
ContractCapacitySafety          == Contract!CapacitySafety
ContractRunOnlyWithinAdmission  == Contract!RunOnlyWithinAdmission
ContractRunOnlyWhenAdmitted     == Contract!RunOnlyWhenAdmitted
ContractConditionsConsistent    == Contract!ConditionsConsistent
ContractInactiveNeverReserved   == Contract!InactiveNeverReserved
ContractInactiveNeverAdmitted   == Contract!InactiveNeverAdmitted
ContractUnchargeOnlyWhenDrained == Contract!UnchargeOnlyWhenDrained
ContractFinishedIsTerminal      == Contract!FinishedIsTerminal

\* The liveness properties of the contract, for all groups.
ContractEvictionCompletes       == Contract!EvictionCompletes
ContractJobCompletionFreesQuota == Contract!JobCompletionFreesQuota
ContractDeactivationFreesQuota  == Contract!DeactivationFreesQuota
ContractDeletionFreesQuota      == Contract!DeletionFreesQuota

\* The liveness properties of this spec, for all groups.
FinalizersReleased == \A g \in Workloads : FinalizersReleasedFor(g)
WorkloadCreated    == \A g \in Workloads : WorkloadCreatedFor(g)

-----------------------------------------------------------------------------
(* The inductive invariant                                                 *)

\* The lemmas of IndInv about the Workload of g and its existence.
WorkloadLemma(g) ==
    \* Before the Workload exists, the contract Workload is pending, and
    \* the group has only gated Pods.
    /\ ~exists[g] /\ ~deleting[g] =>
           /\ ~reserved[g] /\ ~admitted[g] /\ ~evicted[g] /\ ~finished[g]
           /\ active[g] /\ ~started[g] /\ ~groupDone[g]
           /\ Num(g, Ungated) = 0
    \* After the removal of a deleted Workload, only running Pods without
    \* the finalizer are left.
    /\ ~exists[g] /\ deleting[g] =>
           /\ ~reserved[g] /\ ~finished[g]
           /\ ~started[g] \/ groupDone[g]
           /\ \A s \in PodStates \ {"Rx"} : pods[g][s] = 0
    \* The user created all Pods.
    /\ SumOver(pods[g], PodStates) <= made[g]
    \* The model has no FailToStart: only a finished group finishes its
    \* Workload.
    /\ finished[g] => groupDone[g]

\* The lemmas of IndInv about the Pods of g. Without the first one,
\* IndInv is not inductive (MCPodGroup.broken-inductive-lemma.cfg).
PodLemma(g) ==
    \* An ungated Pod that does not end belongs to a started group.
    /\ Num(g, LiveUngated) > 0 => started[g]
    \* The active Pods without the finalizer belong to a finished or a
    \* deleted Workload.
    /\ Num(g, {"G0", "P0", "R0", "Rx", "S0"}) > 0 => finished[g] \/ deleting[g]
    \* groupDone tells the truth while the Workload is not finished or
    \* deleted.
    /\ GroupFinished(g) => groupDone[g]
    /\ groupDone[g] /\ ~finished[g] /\ ~deleting[g] => GroupFinished(g)
    \* A finished group has no ungated Pending Pod: the Succeeded Pods
    \* fill the total count.
    /\ groupDone[g] => Num(g, {"P", "P0"}) = 0
    \* Kueue removes the finalizer of a Pending or Running Pod only for a
    \* finished group, and then the group has no such Pod.
    /\ pods[g]["P0"] = 0 /\ pods[g]["R0"] = 0

IndInv ==
    /\ TypeOK
    /\ Contract!IndBody
    /\ UngatedWithinCount
    /\ \A g \in Workloads : WorkloadLemma(g) /\ PodLemma(g)

=============================================================================
