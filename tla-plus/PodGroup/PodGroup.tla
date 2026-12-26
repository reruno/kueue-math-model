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
(*     reconciler creates the Workload (CreateWorkload). With fast         *)
(*     admission (the annotation pod-group-fast-admission, the constant    *)
(*     FastGroups), one runnable Pod is enough, and the Workload has the   *)
(*     total count. Before that, it removes the finalizer of the inactive  *)
(*     Pods (FinalizeBeforeCreate) and deletes the excess Pods             *)
(*     (RemoveExcessBeforeCreate).                                         *)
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
(* Single Pods (the constant Singles): a Pod without the group name has    *)
(* its own Workload, with a count of 1. The code path differs from a group *)
(* of count 1:                                                             *)
(*   - Pod.IsActive is always FALSE, so the job reconciler releases the    *)
(*     quota of an evicted Pod in the reconcile that deletes the Pod       *)
(*     (StopPod, then ReleaseAfterEviction). The Workload is not requeued  *)
(*     (SkipReassignmentForPodOwnedWorkloads): it never gets a reservation *)
(*     again (parked).                                                     *)
(*   - The Workload is finished when the Pod is Succeeded or Failed.       *)
(*   - Pod.Stop does not remove the finalizer. A deleted Pod makes Load    *)
(*     return ShouldFinalize: the job reconciler removes the finalizer of  *)
(*     the Pod (FinalizeDeletedSingle), and of a deleted Workload          *)
(*     (RemoveWorkload). When the Pod is gone, it finishes the Workload    *)
(*     (FinishOrphan, reason OwnerNotFound).                               *)
(*                                                                         *)
(* This spec refines Lifecycle directly (ContractSpec). The mapping:       *)
(*   - running: the Pods of the group in the phase Running, also the       *)
(*     terminating ones (RunCount). Kueue counts them too: Pod.IsActive.   *)
(*     For a single Pod, only a Running Pod that is not deleting: Kueue    *)
(*     does not count a terminating single Pod, as status.active of a      *)
(*     batch/v1 Job does not (terminating Pods are out of the scope of     *)
(*     Lifecycle). PodCapacitySafety counts them (open finding PG2).       *)
(*   - finished: Finished=True, including the orphan finish of a single   *)
(*     Pod after JobDeleted.                                              *)
(*   - suspended: not started, a history variable. Kueue starts the group  *)
(*     with the first ungated Pod. The model step StopDone stops it after  *)
(*     the job reconciler deleted the ungated Pods.                        *)
(*   - jobDone: groupDone. The group ends or Load observes that the single *)
(*     Pod is gone.                                                       *)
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
(*   PG2. Single Pods: Pod.IsActive is always FALSE for a single Pod, so   *)
(*        the job reconciler releases the quota of an evicted single Pod,  *)
(*        or removes its deleted Workload, while the deleted Pod still     *)
(*        runs. It breaks the model requirement PodCapacitySafety, not a   *)
(*        contract rule (the same class as finding 7 of Controllers). The  *)
(*        correct configurations do not check PodCapacitySafety with       *)
(*        single Pods. Configuration: finding-single-terminating.          *)
(*   PG3. ReleaseFromList: with PodLag, the release after eviction reads   *)
(*        the list of Load, an informer copy. A Pod that the kubelet       *)
(*        started, or that the job reconciler ungated, can be Pending or   *)
(*        gated in the list. Pod.Stop deletes it or skips it, Pod.IsActive *)
(*        is FALSE, and Kueue releases the quota while the Pod runs. Or   *)
(*        the group succeeded, the list does not show it, and Kueue        *)
(*        releases the quota of a done group (the contract finishes it).   *)
(*        Override: ReleaseReadsCurrent. Configuration:                    *)
(*        finding-stale-release.                                           *)
(*                                                                         *)
(* Model limits (each one removes behaviors):                              *)
(*   1. One ClusterQueue, no Cohort, no preemption policy (Evict can       *)
(*      happen at any time), no node capacity: kube-scheduler can always   *)
(*      bind an ungated Pod.                                               *)
(*   2. Batch groups only. For an unretriable group, all its Pods have     *)
(*      retriable-in-group: false, and their informer copies are current. *)
(*      No serving groups, several roles, partial admission, TAS,        *)
(*      prebuilt Workload or owner (StatefulSet, LeaderWorkerSet).        *)
(*      FailToStart has no step: the group start fails for good only for a *)
(*      Pod that does not match its role.                                  *)
(*   3. A parked Workload of a single Pod stays parked after a            *)
(*      reactivation. The model has no eviction reason. No prebuilt       *)
(*      Workload or Deployment owner.                                     *)
(*   4. ReclaimablePods: the Succeeded Pods of a running group still use   *)
(*      the quota. In Kueue, reconcileReclaimablePods frees it. The        *)
(*      contract models reclaimable Pods for batch Jobs (limit 1).          *)
(*   5. The informer lag (PodLag): the job reconciler reads the Pods of a  *)
(*      group from an informer copy (List), and the store finalizedPods    *)
(*      stops it until it observes its own writes (PendingOps). Limits:   *)
(*      the job reconciler reads the current Workload; the informer        *)
(*      delivers only the last version of a Pod; the Pods of a single Pod  *)
(*      have no lag; with PodLag, the user does not delete the Workload   *)
(*      (a Pod that the list does not have yet would keep its finalizer,  *)
(*      and the model has no second Workload of a group). No API errors,  *)
(*      and a patch with a retry gets the current Pod. The model has no   *)
(*      age of a Pod: in one class of the list, the excess Pod is one that *)
(*      Kueue did not ungate after the copy, if the class has one          *)
(*      (ExcessHandles).                                                   *)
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
\* @not-modeled: pkg/controller/jobframework.JobReconciler.hasLiveManagedOwner:
\*       no owner (model limit 2): an empty group or a gone single Pod has
\*       no live owner that can create its Pods again.

EXTENDS Naturals, FiniteSets, KueueUtils

CONSTANTS
    \* The constants of the contract (see Lifecycle).
    Workloads,        \* The Pod groups and the single Pods. Each one has
                      \* one Workload.
    Quota,            \* The nominal quota of the ClusterQueue, in Pods.
    MaxCount,         \* The largest total count of one group.
    AdmissionChecks,  \* TRUE if the ClusterQueue has AdmissionChecks.
    WorkloadDeletion, \* TRUE if the user can delete a Workload.
    ElasticSlices,    \* Must be <<>>: no elastic Job.
    \* The user.
    PodBudget,        \* The most Pods that the user creates for one group.
    UserDeletes,      \* TRUE if the user can delete a Pod.
    Singles,          \* The members of Workloads that are single Pods: a
                      \* Pod without the label
                      \* kueue.x-k8s.io/pod-group-name. Its Workload has a
                      \* count of 1.
    FastGroups,       \* The groups with the annotation
                      \* kueue.x-k8s.io/pod-group-fast-admission: "true"
                      \* on their Pods.
    \* The informer.
    PodLag            \* TRUE if the informer of Kueue can deliver a Pod
                      \* write later: the job reconciler reads an old copy
                      \* of the Pods of a group (see lag).

\* Groups whose Pods have retriable-in-group: "false". By default, all
\* groups are retriable. Each configuration that enables unretriable
\* groups also enables the corresponding Lifecycle event.
UnretriableGroups == {}

ASSUME
    /\ ElasticSlices = <<>>
    /\ MaxCount \in Nat \ {0}
    /\ PodBudget \in Nat
    /\ UserDeletes \in BOOLEAN
    /\ Singles \subseteq Workloads
    /\ FastGroups \subseteq Workloads \ Singles
    /\ PodLag \in BOOLEAN
    \* With PodLag, the user does not delete a Workload (model limit 5).
    /\ PodLag => ~WorkloadDeletion /\ UnretriableGroups = {}
    /\ UnretriableGroups \subseteq Workloads \ Singles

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

\* The value for a Pod that the informer of Kueue did not deliver yet.
NotSeen == "none"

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
    parked,     \* parked[g]: Requeued=False after the release of an
                \* evicted single Pod whose Pod Kueue deleted
                \* (SkipReassignmentForPodOwnedWorkloads). The queue does
                \* not take the Workload back. Always FALSE for a group.
    \* The Pods of the group.
    \* @writes: api core/Pod
    pods,       \* pods[g][s]: the count of the Pods of g in the state s.
    \* @writes: none: the informer of Kueue keeps a copy of each Pod, and
    \*       the Pod event handler marks the expectations as observed
    \*       (HandleEvent).
    \* @writes: call pkg/util/expectations.Store.ExpectUIDs
    \* @writes: call pkg/util/expectations.Store.ObservedUID
    lag,        \* lag[g]: the Pods of g whose copy in the informer of
                \* Kueue is old, as a bag: lag[g][<<c, v, e>>] is the count
                \* of such Pods in the state c (or Gone) in the API server,
                \* with the copy v (or NotSeen). e: the store
                \* finalizedPods of the Pod reconciler expects the event of
                \* the Pod (removeExcessPods, finalizePods). The other Pods
                \* of pods[g] have a current copy. Always empty without
                \* PodLag, and for a single Pod.
    \* @writes: none: a bound of the model, not a fact of Kueue.
    made,       \* made[g]: the count of the Pods that the user created.
    \* @writes: none: history variables for the mapping to the contract.
    started,    \* started[g]: Kueue ungated a Pod for the admission, and
                \* did not stop the group after that (see StopDone).
    groupDone,  \* groupDone[g]: the group reached a terminal state, or
                \* Load observed that the single Pod was gone.
    \* @writes: none: the state of a reconcile in progress.
    stopping    \* stopping[g]: the job reconciler deleted the single Pod
                \* in reconcileEvicted, and releases the quota next in the
                \* same reconcile (Pod.IsActive is FALSE). No other step
                \* of the job reconciler for g comes between. Always FALSE
                \* for a group.

wlVars  == <<count, active, reserved, admission, admitted, evicted, finished,
             deleting, created, replFor, parked>>
grpVars == <<exists, pods, lag, made, started, groupDone, stopping>>
vars    == <<wlVars, grpVars>>

-----------------------------------------------------------------------------
(* The Pods of a group                                                     *)

\* The count of the Pods of g with a state in S.
Num(g, S) == SumOver(pods[g], S)

\* The count of the Pods in the bag b with a state in S.
BagNum(b, S) == SumOver(b, S)

\* g is a single Pod, not a group.
IsSingle(g) == g \in Singles

\* The most Pods that the user creates for g: one for a single Pod.
Budget(g) == IF IsSingle(g) THEN 1 ELSE PodBudget

-----------------------------------------------------------------------------
(* The informer copy of the Pods                                           *)

\* The Pods of g have an informer copy that can be old: a group with
\* PodLag. A single Pod has no lag (model limit 5).
Lags(g) == PodLag /\ ~IsSingle(g)

\* A bag without elements, and the bag b with one more and one less x.
NoLag == [x \in {} |-> 0]
BagAdd(b, x) ==
    [y \in DOMAIN b \cup {x} |->
        IF y = x THEN (IF x \in DOMAIN b THEN b[x] ELSE 0) + 1 ELSE b[y]]
BagRem(b, x) ==
    IF b[x] = 1 THEN [y \in DOMAIN b \ {x} |-> b[y]]
    ELSE [b EXCEPT ![x] = @ - 1]

\* The count of the Pods of lag[g] whose element satisfies P (index i of
\* the element is in S).
LagIn(g, i, S) == SumOver(lag[g], {x \in DOMAIN lag[g] : x[i] \in S})

\* The list of the Pods of g that the job reconciler reads from the
\* informer (Load lists the Pods with the field index of the group): a
\* bag of the states of the copies.
\* @code: pkg/controller/jobs/pod.Pod.Load
List(g) ==
    IF lag[g] = NoLag THEN pods[g]
    ELSE [s \in PodStates |-> pods[g][s] - LagIn(g, 1, {s}) + LagIn(g, 2, {s})]

\* The count of the Pods of g with a state in S in the list.
LNum(g, S) == SumOver(List(g), S)

\* The Pods of g as handles <<c, v, e>>: the state c in the API server,
\* the copy v, and the expectation e. A Pod with a current copy is
\* <<s, s, FALSE>>.
Handles(g) ==
    {<<s, s, FALSE>> : s \in {t \in PodStates : pods[g][t] > LagIn(g, 1, {t})}}
        \cup DOMAIN lag[g]

\* The handles of the Pods of g with h[i] = s: i = 1 for the state in the
\* API server, i = 2 for the copy in the list. Without lag, the handle of
\* the state s, if a Pod has it (TLC checks this case faster).
HandlesIn(g, i, s) ==
    IF lag[g] = NoLag THEN IF pods[g][s] > 0 THEN {<<s, s, FALSE>>} ELSE {}
    ELSE {h \in Handles(g) : h[i] = s}

\* The Pod h of g moves to the state t in the API server. The informer
\* copy becomes v, and e tells if the store expects the event. A Pod
\* with a current copy leaves lag[g]. Without lag, the copy is current.
MovePod(g, h, t, v, e) ==
    LET y    == <<t, v, e>>
        rest == IF h \in DOMAIN lag[g] THEN BagRem(lag[g], h) ELSE lag[g]
    IN  /\ pods' = [pods EXCEPT ![g] = Moved(@, h[1], t)]
        /\ IF Lags(g)
           THEN lag' = [lag EXCEPT ![g] =
                           IF y[1] = y[2] \/ (y[1] = Gone /\ y[2] = NotSeen)
                           THEN rest ELSE BagAdd(rest, y)]
           ELSE UNCHANGED lag

\* A step outside Kueue moves a Pod of g from the state s to t. The
\* informer copy and the expectation do not change.
EnvMove(g, s, t) ==
    \E h \in HandlesIn(g, 1, s) : MovePod(g, h, t, h[2], h[3])

\* The write kinds of the job reconciler on the Pod h, from its copy:
\*   - KueueUnfin: removePodFinalizers, a strict merge patch with
\*     RetryOnConflict. After a conflict, it gets the Pod again from the
\*     informer, so it applies to the current Pod when the informer
\*     delivered it in time. e: finalizePods and removeExcessPods expect
\*     the event (ExpectUIDs).
\*   - KueueDelete: client.Delete without a precondition. It applies to
\*     the current Pod.
\*   - KueueExcess: removeExcessPods, KueueUnfin and then KueueDelete
\*     (model limit 7).
\* A write that fails (the Pod is gone) or changes nothing is no step.
KueueUnfin(g, h, e) ==
    /\ h[1] \in Fin
    /\ MovePod(g, h, UnfinOf(h[1]), h[1], h[3] \/ e)

KueueDelete(g, h) ==
    /\ h[1] \in PodStates \ Deleting
    /\ MovePod(g, h, DeleteOf(h[1]), h[2], h[3])

\* The group has a Pod in the phase Running that is not gated, in the
\* list. The model has no grace period (model limit 6). For a single
\* Pod, always FALSE.
\* @code: pkg/controller/jobs/pod.Pod.IsActive
\* @code: pkg/controller/jobs/pod.PodActivity
IsActive(g) == ~IsSingle(g) /\ LNum(g, Running) > 0

\* The group is suspended: a Pod in the list is gated, Succeeded or
\* Failed.
\* @code: pkg/controller/jobs/pod.Pod.IsSuspended
IsSuspended(g) == LNum(g, Gated \cup Succeeded \cup Failed) > 0

\* The store finalizedPods expects the event of a Pod of g, so
\* FindMatchingWorkloads returns errPendingOps for a group with a
\* Workload, and the reconcile stops. Load checks the store before the
\* list.
\* @code: pkg/controller/jobs/pod.Pod.FindMatchingWorkloads
\* @code: pkg/util/expectations.Store.Satisfied
PendingOps(g) == exists[g] /\ \E x \in DOMAIN lag[g] : x[3]

\* The single Pod is Succeeded or Failed, and not deleting. A deleting
\* single Pod makes Load return ShouldFinalize, so the job reconciler
\* never asks Finished for it.
SingleEnded == (Succeeded \cup Failed) \ Deleting

\* A group finishes after all expected Pods succeed, or if it is
\* unretriable and every Pod has a terminal phase. An empty list has
\* no annotated Pod. A deletion timestamp alone is not a terminal phase.
\* @code: pkg/controller/jobs/pod.Pod.Finished
\* @code: pkg/controller/jobs/pod.Pod.isUnretriableGroup
\* @code: pkg/util/pod.IsTerminated
FinishedIn(g, b) ==
    IF IsSingle(g) THEN BagNum(b, SingleEnded) > 0
    ELSE \/ BagNum(b, Succeeded) = count[g]
         \/ /\ g \in UnretriableGroups
            /\ BagNum(b, Succeeded \cup Failed) > 0
            /\ BagNum(b, PodStates \ (Succeeded \cup Failed)) = 0

\* The group is finished in the API server, and in the list of the job
\* reconciler.
GroupFinished(g) == FinishedIn(g, pods[g])
ListFinished(g)  == FinishedIn(g, List(g))

\* The Running Pods that the contract counts for g: also the terminating
\* ones for a group, not for a single Pod (see the header).
CountedRunning(g) == IF IsSingle(g) THEN {"R", "R0"} ELSE Running

\* The contract variable running.
RunCount == [g \in Workloads |-> Num(g, CountedRunning(g))]

\* The contract variable suspended.
Stopped == [g \in Workloads |-> ~started[g]]

Contract == INSTANCE Lifecycle
                WITH running <- RunCount, suspended <- Stopped,
                     nominalQuota <- Quota,
                     jobDone <- groupDone, parallelism <- count,
                     \* The spec does not track the AdmissionCheck states
                     \* (the default CheckNames = {} of Lifecycle): the
                     \* checks are abstract.
                     checks <- [w \in Workloads |-> [c \in {} |-> "Pending"]],
                     \* The spec has no succeeded Pods (the default
                     \* ReclaimablePods = FALSE of Lifecycle).
                     reclaimable <- [w \in Workloads |-> 0],
                     succeeded <- [w \in Workloads |-> 0]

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
RankedBelow(g, A, k) == LNum(g, {t \in A : Rank(t) < k})

\* The newest Pod of g in the state s is an excess Pod: the Pods in A up
\* to its rank are more than the total count.
\* @code: pkg/controller/jobs/pod.Pod.FindMatchingWorkloads
IsExcess(g, s, A) == RankedBelow(g, A, Rank(s) + 1) > count[g]

\* The state of an excess Pod after removeExcessPods: no finalizer, and
\* deleting.
ExcessTo(s) ==
    LET u == IF s \in Fin THEN UnfinOf(s) ELSE s
    IN  IF u = Gone \/ u \in Deleting THEN u ELSE DeleteOf(u)

\* The handles of the Pods that sortActivePods puts last in the class s of
\* the list: the newest ones. The model has no age. A Pod that Kueue
\* ungated after the copy (gated in the list, ungated in the API server)
\* was kept, so it is older than a Pod of the class that is still gated:
\* the model takes the other Pods first (model limit 5).
\* @code: pkg/controller/jobs/pod.sortActivePods
UngatedAfterCopy(h) == h[2] \in Gated /\ h[1] \in Ungated
ExcessHandles(g, s) ==
    LET C == HandlesIn(g, 2, s)
    IN  IF \E h \in C : ~UngatedAfterCopy(h)
        THEN {h \in C : ~UngatedAfterCopy(h)} ELSE C

\* FindMatchingWorkloads removes the excess Pods of the list before Run,
\* in the same reconcile: no excess Pod of the list is left that
\* removeExcessPods changes. A Pod in the list as Running without the
\* finalizer and deleting (Rx) stays excess until it ends, and its removal
\* changes nothing. The model orders Run after the event of the removed
\* Pods (PendingOps).
ExcessRemoved(g, A) ==
    \/ LNum(g, A) <= count[g]
    \/ ~\E s \in A :
           /\ IsExcess(g, s, A)
           /\ \E h \in ExcessHandles(g, s) : h[1] \in PodStates /\ ExcessTo(h[1]) # h[1]

\* Kueue keeps a Pod of g in the state s, from the active Pods in A: the
\* Pods before it in the order are fewer than the total count, and the
\* reconcile removed the excess Pods first (ExcessRemoved).
Kept(g, s, A) == RankedBelow(g, A, Rank(s)) < count[g] /\ ExcessRemoved(g, A)

\* removeExcessPods on the Pod h: KueueUnfin, then KueueDelete (see the
\* write kinds above). The copy is current after the retry of the patch.
KueueExcess(g, h) ==
    /\ h[1] \in PodStates /\ ExcessTo(h[1]) # h[1]
    /\ MovePod(g, h, ExcessTo(h[1]), IF h[1] \in Fin THEN h[1] ELSE h[2], TRUE)

\* The count of the inactive Pods that Kueue finalizes for g because new
\* Pods replace them: min(inactive, inactive + active - count). The Pods
\* without the finalizer come last in sortInactivePods, so Kueue selects
\* them first, and their patch changes nothing.
\* @code: pkg/controller/jobs/pod.sortInactivePods
Replaced(g) ==
    LET i == LNum(g, Inactive)
    IN  Min(i, i + LNum(g, Active) - count[g])

-----------------------------------------------------------------------------
(* The path of the job reconciler (ReconcileGenericJob)                    *)

\* Load does not finalize the group: a Pod is not deleting, or the
\* Workload exists (FinalizeTerminatingPodGroups). For a single Pod: the
\* Pod exists and is not deleting.
\* @code: pkg/controller/jobs/pod.Pod.Load
LoadsGroup(g) ==
    \/ ~IsSingle(g) /\ exists[g]
    \/ LNum(g, PodStates \ Deleting) > 0

\* The reconciler gets past reconcileFinishedWorkload and
\* reconcileDeletedWorkload with a Workload.
PastDeletion(g) ==
    /\ exists[g] /\ ~PendingOps(g) /\ LoadsGroup(g)
    /\ ~finished[g] /\ ~deleting[g]

\* The reconciler gets past reconcileFinishedJob.
PastFinishedJob(g) == PastDeletion(g) /\ ~ListFinished(g)

\* The reconciler has no Workload and calls handleJobWithNoWorkload: the
\* group is not finished, and no Pod runs.
NoWorkloadPath(g) ==
    /\ ~exists[g] /\ LoadsGroup(g)
    /\ ~ListFinished(g) /\ ~IsActive(g)

\* The Pods that ConstructComposableWorkload finalizes: the inactive Pods
\* and the deleting Pods that can run (dropTerminatingPods).
FinalizeFirst == {"Gd", "Pd", "F", "Fd", "Rd", "Sd"}

\* The active Pods that ConstructComposableWorkload counts.
CreateActive == Active \ Deleting

-----------------------------------------------------------------------------
(* Actions of the user                                                     *)

\* The user can create a Pod for g.
CanCreatePod(g) == made[g] < Budget(g) /\ ~deleting[g] /\ ~groupDone[g]

\* @env: user: the user creates a Pod of the group. The Pod webhook of
\*       Kueue adds the gate kueue.x-k8s.io/admission and the finalizer
\*       kueue.x-k8s.io/managed (PodWebhook.Default).
CreatePod(g) ==
    /\ CanCreatePod(g)
    /\ pods' = [pods EXCEPT ![g]["G"] = @ + 1]
    /\ lag'  = [lag EXCEPT ![g] = IF Lags(g) THEN BagAdd(@, <<"G", NotSeen, FALSE>>)
                                 ELSE @]
    /\ made' = [made EXCEPT ![g] = @ + 1]
    /\ UNCHANGED <<wlVars, exists, started, groupDone, stopping>>

\* @env: user: the user deletes a Pod. The API server sets its deletion
\*       timestamp and the Pod keeps its finalizer.
DeletePod(g, s) ==
    /\ UserDeletes /\ ~stopping[g]
    /\ s \notin Deleting /\ pods[g][s] > 0
    /\ EnvMove(g, s, DeleteOf(s))
    /\ UNCHANGED <<wlVars, exists, made, started, groupDone, stopping>>

\* @env: user: the user sets spec.active=false.
Deactivate(g) ==
    /\ exists[g]
    /\ UNCHANGED <<grpVars, parked>>
    /\ Contract!Deactivate(g)

\* @env: user: the user sets spec.active=true.
Reactivate(g) ==
    /\ exists[g]
    /\ UNCHANGED <<grpVars, parked>>
    /\ Contract!Reactivate(g)

\* @env: user: the user deletes the Workload. The finalizer
\*       kueue.x-k8s.io/resource-in-use keeps it.
DeleteWorkload(g) ==
    /\ exists[g] /\ ~finished[g]
    /\ UNCHANGED <<grpVars, parked>>
    /\ Contract!DeleteWorkload(g)

-----------------------------------------------------------------------------
(* Actions of the Kueue scheduler and of the Workload reconciler           *)

\* The queue holds g: the Workload is not parked. The scheduler pops only
\* a Workload from the queue.
\* @code: pkg/cache/queue.ClusterQueue.backoffWaitingTimeExpired
InQueue(g) == ~parked[g]

\* The scheduler reserves quota for g. A deleted or finished Workload is
\* not in the queue.
\* @code: pkg/scheduler.Scheduler.schedule
\* @code: pkg/scheduler.Scheduler.admit
\* @code: pkg/scheduler.Scheduler.patchWorkloadAdmission
Reserve(g) ==
    /\ exists[g] /\ ~deleting[g] /\ ~finished[g]
    /\ InQueue(g)
    /\ UNCHANGED <<grpVars, parked>>
    /\ Contract!Reserve(g)

\* All AdmissionChecks of g are Ready. The Workload reconciler sets
\* Admitted.
\* @code: pkg/controller/core.WorkloadReconciler.syncAdmittedCondition
\* @code: pkg/workload.SyncAdmittedCondition
AdmitAfterChecks(g) ==
    /\ ~finished[g]
    /\ UNCHANGED <<grpVars, parked>>
    /\ Contract!AdmitAfterChecks(g)

\* A component evicts g (see Lifecycle!Evict).
\* @code: pkg/controller/core.WorkloadReconciler.reconcileQuotaReserved
\* @code: pkg/workload.Evict
Evict(g) ==
    /\ ~finished[g]
    /\ UNCHANGED <<grpVars, parked>>
    /\ Contract!Evict(g)

\* The Workload reconciler evicts an inactive Workload.
\* @code: pkg/controller/core.WorkloadReconciler.reconcileInactive
\* @code: pkg/workload.Evict
EvictInactive(g) ==
    /\ exists[g] /\ ~finished[g]
    /\ UNCHANGED <<grpVars, parked>>
    /\ Contract!EvictInactive(g)

\* The Workload reconciler removes the reservation of g that is not
\* admitted, because its queue is stopped (see Lifecycle).
\* @code: pkg/controller/core.WorkloadReconciler.reconcileOnLocalQueueActiveState
\* @code: pkg/controller/core.WorkloadReconciler.reconcileOnClusterQueueActiveState
\* @code: pkg/controller/core.WorkloadReconciler.markUnadmitted
UnreserveOnQueueStop(g) ==
    /\ ~finished[g]
    /\ UNCHANGED <<grpVars, parked>>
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
    /\ ~IsSingle(g)
    /\ ~exists[g] /\ ~LoadsGroup(g)
    /\ s \in Fin
    /\ \E h \in HandlesIn(g, 2, s) : KueueUnfin(g, h, FALSE)
    /\ UNCHANGED <<wlVars, exists, made, started, groupDone, stopping>>

\* ConstructComposableWorkload removes the finalizer of an inactive Pod or
\* of a deleting Pod that can run, before it counts the Pods. A single Pod
\* uses jobframework.ConstructWorkload, which finalizes no Pod.
\* @code: pkg/controller/jobframework.JobReconciler.handleJobWithNoWorkload
\* @code: pkg/controller/jobs/pod.Pod.ConstructComposableWorkload
\* @code: pkg/controller/jobs/pod.Pod.finalizePods
FinalizeBeforeCreate(g, s) ==
    /\ ~IsSingle(g) /\ NoWorkloadPath(g)
    /\ s \in FinalizeFirst
    /\ \E h \in HandlesIn(g, 2, s) : KueueUnfin(g, h, TRUE)
    /\ UNCHANGED <<wlVars, exists, made, started, groupDone, stopping>>

\* The active Pods that a group needs before the job reconciler creates
\* its Workload: the total count, or 1 with fast admission. The Workload
\* of a fast group has the total count also with fewer Pods
\* (constructGroupPodSetsFast).
\* @code: pkg/controller/jobs/pod.Pod.validatePodGroupMetadata
\* @code: pkg/controller/jobs/pod.Pod.fastAdmission
NeededPods(g) == IF g \in FastGroups THEN 1 ELSE count[g]

\* The list has at least NeededPods active Pods. With fewer Pods,
\* validatePodGroupMetadata returns an unretryable error.
HasNeededPods(g) == LNum(g, CreateActive) >= NeededPods(g)

\* ConstructComposableWorkload has finalized the Pods of FinalizeFirst,
\* and the group has the Pods that it needs.
ReadyToCreate(g) ==
    /\ NoWorkloadPath(g)
    /\ LNum(g, FinalizeFirst) = 0
    /\ HasNeededPods(g)

\* ConstructComposableWorkload removes the finalizer of an excess Pod and
\* deletes it (model limit 7).
\* @code: pkg/controller/jobs/pod.Pod.ConstructComposableWorkload
\* @code: pkg/controller/jobs/pod.Pod.removeExcessPods
RemoveExcessBeforeCreate(g, s) ==
    /\ ~IsSingle(g) /\ ReadyToCreate(g)
    /\ s \in CreateActive /\ List(g)[s] > 0
    /\ IsExcess(g, s, CreateActive)
    /\ \E h \in ExcessHandles(g, s) : KueueExcess(g, h)
    /\ UNCHANGED <<wlVars, exists, made, started, groupDone, stopping>>

\* The group has at most the total count of active Pods: the excess Pods
\* are gone.
ExcessGone(g) == LNum(g, CreateActive) <= count[g]

\* The job reconciler creates the Workload of the group. The Workload is
\* pending. For a single Pod, the Workload has a count of 1
\* (constructPodSets), and IsActive does not stop the creation.
\* @code: pkg/controller/jobframework.JobReconciler.handleJobWithNoWorkload
\* @code: pkg/controller/jobs/pod.Pod.ConstructComposableWorkload
\* @code: pkg/controller/jobframework.ConstructWorkload
\* @code: pkg/workload.Create
CreateWorkload(g) ==
    /\ ReadyToCreate(g)
    /\ ExcessGone(g)
    /\ exists' = [exists EXCEPT ![g] = TRUE]
    /\ UNCHANGED <<wlVars, pods, lag, made, started, groupDone, stopping>>

-----------------------------------------------------------------------------
(* Actions of the job reconciler: FindMatchingWorkloads                    *)

\* A Pod of class s can be selected as excess in the informer list.
CanSelectExcess(g, s) ==
    /\ ~IsSingle(g) /\ exists[g]
    /\ s \in Active \ {"Rx"} /\ List(g)[s] > 0
    /\ IsExcess(g, s, Active)

CanRemoveExcess(g, s) == CanSelectExcess(g, s) /\ ~PendingOps(g)

\* FindMatchingWorkloads removes the finalizer of an excess active Pod
\* and deletes it (model limit 7). It runs for each reconcile of a group
\* with a Workload, also for a finished or deleted Workload. For a single
\* Pod, it calls jobframework.FindMatchingWorkloads, which has no excess
\* Pods.
\* @code: pkg/controller/jobframework.JobReconciler.ensureMatchingWorkload
\* @code: pkg/controller/jobs/pod.Pod.FindMatchingWorkloads
\* @code: pkg/controller/jobs/pod.Pod.removeExcessPods
RemoveExcess(g, s) ==
    /\ CanRemoveExcess(g, s)
    /\ \E h \in ExcessHandles(g, s) : KueueExcess(g, h)
    /\ UNCHANGED <<wlVars, exists, made, started, groupDone, stopping>>

\* FindMatchingWorkloads removes the finalizer of an inactive Pod that a
\* new Pod replaces (finalizePods).
\* @code: pkg/controller/jobs/pod.Pod.FindMatchingWorkloads
\* @code: pkg/controller/jobs/pod.Pod.finalizePods
FinalizeReplaced(g, s) ==
    /\ ~IsSingle(g) /\ exists[g] /\ ~PendingOps(g)
    /\ s \in Inactive \cap Fin
    /\ Replaced(g) > LNum(g, Inactive \ Fin)
    /\ \E h \in HandlesIn(g, 2, s) : KueueUnfin(g, h, TRUE)
    /\ UNCHANGED <<wlVars, exists, made, started, groupDone, stopping>>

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
    /\ s \in {"G", "G0"} /\ pods[g][s] > LagIn(g, 1, {s})
    /\ CanUngate(g)
    /\ Kept(g, s, Active)
    /\ MovePod(g, <<s, s, FALSE>>, UngateOf(s), s, FALSE)
    /\ started' = [started EXCEPT ![g] = TRUE]
    /\ UNCHANGED <<wlVars, exists, made, groupDone, stopping>>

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
\* finalizer. For a single Pod in reconcileEvicted, the same reconcile
\* releases the quota next (stopping).
\* @code: pkg/controller/jobframework.JobReconciler.reconcileEvicted
\* @code: pkg/controller/jobframework.JobReconciler.reconcileNotAdmittedJob
\* @code: pkg/controller/jobframework.JobReconciler.stopJob
\* @code: pkg/controller/jobs/pod.Pod.Stop
StopPod(g, s) ==
    /\ StopsGroup(g)
    /\ s \in LiveUngated
    /\ \E h \in HandlesIn(g, 2, s) : KueueDelete(g, h)
    /\ stopping' = [stopping EXCEPT ![g] = IsSingle(g) /\ evicted[g]]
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
    /\ UNCHANGED <<wlVars, exists, pods, lag, made, groupDone, stopping>>

\* The release after eviction waits until no Pod of the group runs: the
\* group is not active. A single Pod is never active.
\* @code: pkg/controller/jobs/pod.Pod.IsActive
ReleaseWaits(g) == ~IsActive(g)

\* clearAdmissionAfterEviction sets Requeued=False for the Workload of a
\* single Pod that is not suspended (SkipReassignmentForPodOwnedWorkloads):
\* the Workload is parked. In the model, this is the case when the same
\* reconcile deleted the Pod (stopping): Stop deletes only a Pod that is
\* not suspended, and Load read the Pod before Stop.
\* @code: pkg/workload.OwnedBySinglePod
Parks(g) == stopping[g]

\* Pod.Stop deleted each Pod of the list that is ungated and does not end
\* (StopPod): such a Pod is deleting or gone in the API server. Stop does
\* not change the list, so a Pod with an old copy (for example, Pending
\* in the list and Running in the API server) counts as stopped.
StopIssued(g) ==
    IF lag[g] = NoLag THEN Num(g, LiveUngated) = 0
    ELSE ~\E h \in Handles(g) : h[2] \in LiveUngated /\ h[1] \in PodStates \ Deleting

\* The release reads the list of Load: Pod.Finished, Pod.Stop and
\* Pod.IsActive use the informer copy. The history guard ~started only
\* orders the release after StopDone, if no ungated Pod that does not end
\* is left in the API server. If the list is old, Kueue releases the
\* quota of a group that still runs, or of a group that is already
\* finished (open finding PG3).
\* @code: pkg/controller/jobframework.JobReconciler.reconcileEvicted
ReleaseFromList(g) == ~started[g] \/ Num(g, LiveUngated) > 0

\* After Pod.Stop, the group is not active in the list, and the job
\* reconciler releases the quota. The same reconcile deleted the ungated
\* Pods that do not end (StopPod). For a single Pod, the reconcile can be
\* the one that deleted the Pod (stopping): Load read the Pod before the
\* deletion.
\* @code: pkg/controller/jobframework.JobReconciler.reconcileEvicted
\* @code: pkg/controller/jobframework.JobReconciler.clearAdmissionAfterEviction
\* @code: pkg/workload.ReleaseQuotaAfterEviction
ReleaseAfterEviction(g) ==
    /\ PastFinishedJob(g) \/ stopping[g]
    /\ evicted[g] /\ reserved[g]
    /\ StopIssued(g)
    /\ ReleaseWaits(g)
    /\ ReleaseFromList(g)
    /\ reserved'  = [reserved  EXCEPT ![g] = FALSE]
    /\ admission' = [admission EXCEPT ![g] = 0]
    /\ admitted'  = [admitted  EXCEPT ![g] = FALSE]
    /\ parked'    = [parked    EXCEPT ![g] = Parks(g)]
    /\ stopping'  = [stopping  EXCEPT ![g] = FALSE]
    /\ UNCHANGED <<count, active, evicted, finished, deleting, created, replFor,
                   exists, pods, lag, made, started, groupDone>>

-----------------------------------------------------------------------------
(* Actions of the job reconciler: finish                                   *)

\* The group is finished, and the job reconciler finishes the Workload.
\* @code: pkg/controller/jobframework.JobReconciler.reconcileFinishedJob
\* @code: pkg/workload.Finish
MarkFinished(g) ==
    /\ PastDeletion(g) /\ ListFinished(g)
    /\ UNCHANGED <<parked, grpVars>>
    /\ Contract!MarkFinished(g)

\* The job reconciler removes the finalizer of the Pods of a finished
\* Workload.
FinalizesFinished(g) == exists[g] /\ ~PendingOps(g) /\ finished[g]

\* finalizeJob removes the finalizer of each Pod of the group, one patch
\* for each Pod. reconcileFinishedJob does it after it finishes the
\* Workload, and reconcileFinishedWorkload does it again in each reconcile
\* of a finished Workload.
\* @code: pkg/controller/jobframework.JobReconciler.reconcileFinishedWorkload
\* @code: pkg/controller/jobframework.JobReconciler.finalizeJob
\* @code: pkg/controller/jobs/pod.Pod.Finalize
FinalizeFinished(g, s) ==
    /\ FinalizesFinished(g)
    /\ s \in Fin
    /\ \E h \in HandlesIn(g, 2, s) : KueueUnfin(g, h, FALSE)
    /\ UNCHANGED <<wlVars, exists, made, started, groupDone, stopping>>

-----------------------------------------------------------------------------
(* Actions of the job reconciler: Workload deletion                        *)

\* The reconciler is in reconcileDeletedWorkload.
InDeletion(g) == exists[g] /\ ~PendingOps(g) /\ ~finished[g] /\ deleting[g]

\* Pod.Stop with the reason WorkloadDeleted deletes a Pod that is not
\* deleting: also a gated, a Succeeded or a Failed Pod.
\* @code: pkg/controller/jobframework.JobReconciler.reconcileDeletedWorkload
\* @code: pkg/controller/jobframework.JobReconciler.stopJob
\* @code: pkg/controller/jobs/pod.Pod.Stop
DeletionStop(g, s) ==
    /\ InDeletion(g)
    /\ s \in PodStates \ Deleting
    /\ \E h \in HandlesIn(g, 2, s) : KueueDelete(g, h)
    /\ UNCHANGED <<wlVars, exists, made, started, groupDone, stopping>>

\* Pod.Stop removes the finalizer of a deleting Pod (shouldFinalizeNow is
\* TRUE for a deletion), also of a Pod that still runs. Not for a single
\* Pod: shouldFinalizeNow is FALSE for it (see FinalizeDeletedSingle).
\* @code: pkg/controller/jobs/pod.Pod.Stop
\* @code: pkg/controller/jobs/pod.Pod.shouldFinalizeNow
DeletionFinalize(g, s) ==
    /\ ~IsSingle(g) /\ InDeletion(g)
    /\ s \in Deleting \cap Fin
    /\ \E h \in HandlesIn(g, 2, s) : KueueUnfin(g, h, FALSE)
    /\ UNCHANGED <<wlVars, exists, made, started, groupDone, stopping>>

\* The removal of the Workload finalizer waits for the Pods. Kueue does
\* not wait: it removes the finalizer right after Pod.Stop (open finding
\* PG1).
\* @code: pkg/controller/jobframework.JobReconciler.reconcileDeletedWorkload
DeletionWaitsForPods(g) == TRUE

\* Pod.Stop has deleted the Pods of g. For a group: all Pods have no
\* finalizer, and only the running ones are still there; Kueue does not
\* wait for them (DeletionWaitsForPods). For a single Pod: the Pod is
\* deleting or gone. reconcileDeletedWorkload removes the Workload
\* finalizer in the reconcile that deleted the Pod. In a later reconcile,
\* Load returns ShouldFinalize, and finalizeWorkloads removes it
\* (FinalizeOrphanedWorkload). Kueue does not wait for the Pod either: a
\* single Pod is never active (open finding PG2).
StoppedForDeletion(g) ==
    IF IsSingle(g)
    THEN Num(g, PodStates \ Deleting) = 0 /\ ~stopping[g]
    ELSE /\ \A s \in PodStates \ {"Rx"} : pods[g][s] = 0
         /\ DeletionWaitsForPods(g)

\* After Pod.Stop, the job reconciler removes the finalizer of the
\* Workload, and the API server removes the Workload. Its quota is free.
\* The history guard only orders this step after StopDone.
\* @code: pkg/controller/jobframework.JobReconciler.reconcileDeletedWorkload
\* @code: pkg/controller/jobframework.JobReconciler.finalizeWorkloads
\* @code: pkg/workload.FinalizeOrphanedWorkload
\* @code: pkg/workload.RemoveFinalizer
RemoveWorkload(g) ==
    /\ InDeletion(g)
    /\ StoppedForDeletion(g)
    /\ ~started[g] \/ groupDone[g]
    /\ exists'    = [exists    EXCEPT ![g] = FALSE]
    /\ reserved'  = [reserved  EXCEPT ![g] = FALSE]
    /\ admission' = [admission EXCEPT ![g] = 0]
    /\ admitted'  = [admitted  EXCEPT ![g] = FALSE]
    /\ UNCHANGED <<count, active, evicted, finished, deleting, created, replFor,
                   parked, pods, lag, made, started, groupDone, stopping>>

-----------------------------------------------------------------------------
(* Actions of the job reconciler: a deleted or gone single Pod             *)

\* The single Pod is deleting, so Load returns ShouldFinalize. finalize
\* removes the finalizer of the Pod (finalizeJob). It does not wait until
\* the Pod ends. No step comes between the deletion of the Pod and the
\* release in the reconcile that deleted it (~stopping).
\* @code: pkg/controller/jobs/pod.Pod.Load
\* @code: pkg/controller/jobframework.JobReconciler.finalize
\* @code: pkg/controller/jobframework.JobReconciler.finalizeJob
\* @code: pkg/controller/jobs/pod.Pod.Finalize
FinalizeDeletedSingle(g, s) ==
    /\ IsSingle(g) /\ ~stopping[g]
    /\ s \in Deleting \cap Fin
    /\ \E h \in HandlesIn(g, 2, s) : KueueUnfin(g, h, FALSE)
    /\ UNCHANGED <<wlVars, exists, made, started, groupDone, stopping>>

\* The user created the single Pod, and the API server removed it.
SingleGone(g) == IsSingle(g) /\ made[g] = 1 /\ Num(g, PodStates) = 0

\* Load observes that the single Pod is gone. This is JobDeleted of
\* the contract. The reconcile that stopped the Pod releases quota
\* before Load can observe the deletion.
\* @code: pkg/controller/jobs/pod.Pod.Load
ObserveSingleDeletion(g) ==
    /\ exists[g] /\ ~stopping[g] /\ SingleGone(g)
    /\ UNCHANGED <<exists, pods, lag, made, started, parked, stopping>>
    /\ Contract!JobDeleted(g)

\* finalizeWorkloads finishes the Workload of a gone single Pod
\* (FinishOrphanedWorkloads; the Workload has a controller reference to
\* the Pod).
\* @code: pkg/controller/jobframework.JobReconciler.finalizeWorkloads
CanFinishOrphan(g) == TRUE

\* The single Pod is gone, so Load returns ShouldFinalize without a Pod.
\* finalizeWorkloads finishes the Workload that is not deleting, with the
\* reason OwnerNotFound, and removes its finalizer. For a group, the Pods
\* with an unfinished Workload are never all gone in the model: Kueue
\* removes a finalizer before the finish only for an excess Pod or a
\* replaced Pod, and the deletion path removes the Workload itself.
\* @code: pkg/controller/jobframework.JobReconciler.finalizeWorkloads
\* @code: pkg/workload.FinalizeOrphanedWorkload
\* @code: pkg/workload.Finish
FinishOrphan(g) ==
    /\ IsSingle(g) /\ CanFinishOrphan(g)
    /\ exists[g] /\ ~deleting[g] /\ ~finished[g]
    /\ SingleGone(g)
    /\ UNCHANGED <<parked, grpVars>>
    /\ Contract!MarkFinished(g)

-----------------------------------------------------------------------------
(* Actions of Kubernetes                                                   *)

\* @env: kubernetes: kube-scheduler binds an ungated Pending Pod that is
\*       not deleting, and the Pod runs (model limit 1).
Bind(g, s) ==
    /\ s \in {"P", "P0"} /\ pods[g][s] > 0
    /\ EnvMove(g, s, BindOf(s))
    /\ UNCHANGED <<wlVars, exists, made, started, groupDone, stopping>>

\* @env: kubernetes: kube-scheduler binds an ungated Pod, and the
\*       kubelet fails it before it enters the Running phase.
PendingPodFails(g) ==
    /\ g \in UnretriableGroups /\ pods[g]["P"] > 0
    /\ EnvMove(g, "P", "F")
    /\ UNCHANGED <<wlVars, exists, made, started, groupDone, stopping>>

\* Pod.Finished also detects failure for an unretriable group.
ChecksUnretriableEnd(g) == g \in UnretriableGroups /\ ListFinished(g)

\* The job reconciler observes the terminal group before it writes
\* Finished. It can observe a terminal group with no running Pod.
\* @code: pkg/controller/jobs/pod.Pod.Finished
ObserveUnretriableEnd(g) ==
    /\ PastDeletion(g) /\ ChecksUnretriableEnd(g)
    /\ UNCHANGED <<exists, pods, lag, made, started, parked, stopping>>
    /\ Contract!JobEndsWithoutRunning(g)

\* A successful group and a single Pod that is not deleting map
\* directly to JobComplete. For unretriable groups whose Pods fail,
\* the reconcile observes the failure after the last Pod ends.
EndsGroup(g, s, t) ==
    IF IsSingle(g) THEN s \in {"R", "R0"}
    ELSE BagNum(Moved(pods[g], s, t), Succeeded) = count[g]

\* @env: kubernetes: a running Pod ends: it succeeds or fails. A deleted
\*       Pod ends within its grace period (model limit 6). If the group is
\*       finished for the first time, this is JobComplete of the contract.
PodEnd(g, s, t) ==
    /\ s \in Running /\ pods[g][s] > 0
    /\ t \in EndsOf(s)
    /\ EnvMove(g, s, t)
    /\ groupDone' = [groupDone EXCEPT ![g] = @ \/ EndsGroup(g, s, t)]
    /\ UNCHANGED <<wlVars, exists, made, started, stopping>>

\* The informer of Kueue delivers the current version of the Pod x of g
\* (an update, or a delete for a gone Pod). The event handler marks the
\* Pod as observed in the store finalizedPods: the Pod has no finalizer
\* (all Pods that the store expects lost it), or it is deleted. The
\* model delivers the last version only (model limit 5).
\* @code: pkg/controller/jobs/pod.podEventHandler.queueReconcileForPod
\* @code: pkg/controller/jobs/pod.podEventHandler.Delete
HandleEvent(g, x) ==
    /\ x \in DOMAIN lag[g]
    /\ lag' = [lag EXCEPT ![g] = BagRem(@, x)]
    /\ UNCHANGED <<wlVars, exists, pods, made, started, groupDone, stopping>>

-----------------------------------------------------------------------------
(* Specification                                                           *)

\* The total counts: 1 for a single Pod.
Counts == {c \in [Workloads -> 1..MaxCount] : \A g \in Singles : c[g] = 1}

Init ==
    /\ count     \in Counts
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
    /\ lag       = [g \in Workloads |-> NoLag]
    /\ made      = [g \in Workloads |-> 0]
    /\ started   = [g \in Workloads |-> FALSE]
    /\ groupDone = [g \in Workloads |-> FALSE]
    /\ parked    = [g \in Workloads |-> FALSE]
    /\ stopping  = [g \in Workloads |-> FALSE]

\* The group g has nothing more to do: its Workload is finished, or it
\* has no Workload, the user creates no more Pods, and it has fewer gated
\* Pods than NeededPods.
GroupIdle(g) ==
    \/ finished[g]
    \/ /\ ~exists[g] /\ ~CanCreatePod(g)
       /\ \A s \in PodStates \ {"G"} : pods[g][s] = 0
       /\ pods[g]["G"] < NeededPods(g)

\* The expected terminal state.
Done == \A g \in Workloads : GroupIdle(g)

\* @env: model: all groups are idle, and TLC needs a step that stutters.
Terminate == Done /\ UNCHANGED vars

\* The steps of g without disruptions: the Pods only succeed.
ProgressStep(g) ==
    \/ CreatePod(g) \/ CreateWorkload(g)
    \/ Reserve(g) \/ AdmitAfterChecks(g) \/ MarkFinished(g)
    \/ \E x \in DOMAIN lag[g] : HandleEvent(g, x)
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
    \/ ObserveSingleDeletion(g) \/ FinishOrphan(g)
    \/ PendingPodFails(g) \/ ObserveUnretriableEnd(g)
    \/ \E s \in PodStates :
           \/ DeletePod(g, s) \/ StopPod(g, s)
           \/ DeletionStop(g, s) \/ DeletionFinalize(g, s)
           \/ FinalizeTerminatingGroup(g, s) \/ FinalizeDeletedSingle(g, s)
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
    /\ WF_vars(\E s \in PodStates : FinalizeDeletedSingle(g, s))
    /\ WF_vars(ObserveSingleDeletion(g))
    /\ WF_vars(ObserveUnretriableEnd(g))
    /\ WF_vars(FinishOrphan(g))
    /\ WF_vars(\E x \in DOMAIN lag[g] : HandleEvent(g, x))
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

\* The bag lag[g]: each element is a Pod of pods[g] (or a gone Pod) with
\* an old copy. The copy is older than the Pod: the states of a Pod only
\* move forward (the model has no order of the states, so this lemma
\* only says that the copy differs).
LagOK(g) ==
    /\ ~Lags(g) => lag[g] = NoLag
    /\ \A x \in DOMAIN lag[g] :
           /\ x \in (PodStates \cup {Gone}) \X (PodStates \cup {NotSeen}) \X BOOLEAN
           /\ x[1] # x[2] /\ ~(x[1] = Gone /\ x[2] = NotSeen)
           /\ lag[g][x] \in 1..PodBudget
    /\ \A s \in PodStates : LagIn(g, 1, {s}) <= pods[g][s]

TypeOK ==
    /\ count     \in Counts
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
    /\ \A g \in Workloads : LagOK(g)
    /\ made      \in [Workloads -> 0..PodBudget]
    /\ \A g \in Singles : made[g] <= 1
    /\ started   \in [Workloads -> BOOLEAN]
    /\ groupDone \in [Workloads -> BOOLEAN]
    /\ parked    \in [Workloads -> BOOLEAN]
    /\ stopping  \in [Workloads -> BOOLEAN]

\* The API server removed or finalized this Pod after an excess removal.
\* The store still expects the Pod event, and the old copy is still
\* eligible for excess removal.
ExcessRemovalPending(g, s) ==
    /\ CanSelectExcess(g, s)
    /\ \E h \in ExcessHandles(g, s) :
           h[3] /\ (h[1] = Gone \/ h[1] = "Rx")

\* The reconciler does not select the same excess Pod before it
\* observes the first removal. This checks the attempt even if the
\* second API call would change nothing.
\* Origin: upstream intent. FindMatchingWorkloads returns errPendingOps
\* until Load observes the expected events.
NoRepeatedExcessRemoval ==
    \A g \in Workloads, s \in PodStates :
        ExcessRemovalPending(g, s) => ~CanRemoveExcess(g, s)

\* The ungated Pods of a group that can run, run or succeeded are at most
\* the total count. If this fails, Kueue starts more Pods than the
\* Workload admits.
\* Origin: upstream intent. FindMatchingWorkloads keeps at most the PodSet
\* count of active Pods ("Cleanup excess pods for each workload pod set
\* (role)"), and Run ungates only the kept Pods.
UngatedWithinCount ==
    \A g \in Workloads : Num(g, Active \cap Ungated) <= count[g]

\* After Kueue deleted a single Pod for an eviction and released the
\* quota, the Workload never gets a reservation again.
\* Origin: upstream intent. clearAdmissionAfterEviction: "A pod-owned
\* Workload dies with its pod; requeuing it would recompute an assignment
\* nothing can consume (placement drift)." (gate
\* SkipReassignmentForPodOwnedWorkloads,
\* https://github.com/kubernetes-sigs/kueue/pull/12980).
DeletedSingleNotRequeued ==
    \A g \in Singles : parked[g] => ~reserved[g]

\* The Pods in the phase Running, also the terminating ones, of all groups
\* and single Pods.
PodsRunning == SumOver([g \in Workloads |-> Num(g, Running)], Workloads)

\* The Pods in the phase Running, also the terminating ones, never exceed
\* the nominal quota. For a group, it is ContractCapacitySafety. For a
\* single Pod, it also counts a deleted Pod that still runs.
\* Origin: model requirement, not upstream intent (as PodCapacitySafety of
\* Controllers). For a group, Pod.IsActive counts a terminating Pod
\* within its grace period, "to prevent workloads from being blocked by
\* Pods that are stuck terminating", but for a single Pod it is always
\* FALSE. Open finding PG2.
PodCapacitySafety == PodsRunning <= Quota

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

\* The group has at least NeededPods runnable Pods that are not deleting.
EnoughPods(g) == Num(g, CreateActive) >= NeededPods(g)

\* Under FairSpec: a group that keeps the total count of Pods (1 Pod with
\* fast admission) gets a Workload.
\* Origin: upstream intent (wiki pod-group.md: Kueue creates the Workload
\* when the group has pod-group-total-count Pods, or with the first Pod
\* under pod-group-fast-admission).
WorkloadCreatedFor(g) == <>[]EnoughPods(g) => <>exists[g]

\* Under FairSpec: after Kueue deleted a single Pod for an eviction, the
\* Workload is finished, or the user deleted it and it is gone.
\* Origin: upstream intent (finalizeWorkloads: "Finished orphaned workload
\* to release quota", gate FinishOrphanedWorkloads).
StoppedSingleFinishesFor(g) == parked[g] ~> (finished[g] \/ ~exists[g])

\* Origin: observed behavior. Once Load reports a missing single Pod,
\* finalizeWorkloads finishes its Workload or removes its finalizer.
DeletedSingleFinishes ==
    \A g \in Singles : (SingleGone(g) /\ exists[g]) ~> (finished[g] \/ ~exists[g])

\* Origin: observed behavior. reconcileFinishedJob sets the Workload
\* to Finished when Finished reports an unretriable group is done.
UnretriableGroupFinishes ==
    \A g \in UnretriableGroups :
        (<>[](exists[g] /\ GroupFinished(g))) => <>(finished[g] \/ deleting[g])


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
FinalizersReleased    == \A g \in Workloads : FinalizersReleasedFor(g)
WorkloadCreated       == \A g \in Workloads : WorkloadCreatedFor(g)
StoppedSingleFinishes == \A g \in Workloads : StoppedSingleFinishesFor(g)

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
    \* the finalizer are left. For a single Pod: only a deleting Pod.
    /\ ~exists[g] /\ deleting[g] =>
           /\ ~reserved[g] /\ ~finished[g]
           /\ ~started[g] \/ groupDone[g]
           /\ IF IsSingle(g) THEN Num(g, PodStates \ Deleting) = 0
              ELSE \A s \in PodStates \ {"Rx"} : pods[g][s] = 0
    \* The user created all Pods.
    /\ SumOver(pods[g], PodStates) <= made[g]
    \* A Workload finishes only when its Job ends or the Pod is gone.
    /\ finished[g] => groupDone[g]

\* The lemmas of IndInv about the Pods of g. Without the first one,
\* IndInv is not inductive (MCPodGroup.broken-inductive-lemma.cfg).
PodLemma(g) ==
    \* An ungated Pod that does not end belongs to a started group.
    /\ Num(g, LiveUngated) > 0 => started[g]
    \* The active Pods without the finalizer belong to a finished or a
    \* deleted Workload. For a single Pod, see SingleLemma.
    /\ ~IsSingle(g) /\ Num(g, {"G0", "P0", "R0", "Rx", "S0"}) > 0 =>
           finished[g] \/ deleting[g]
    \* groupDone tells the truth while the Workload is not finished or
    \* deleted.
    /\ g \notin UnretriableGroups /\ GroupFinished(g) => groupDone[g]
    /\ groupDone[g] /\ ~finished[g] /\ ~deleting[g] =>
           \/ GroupFinished(g)
           \/ IsSingle(g) /\ Num(g, PodStates \ Deleting) = 0
           \* The API server can remove the last failed Pod after the
           \* reconcile observes the end of an unretriable group.
           \/ g \in UnretriableGroups /\ Num(g, PodStates) = 0
    \* A finished group has no ungated Pending Pod: the Succeeded Pods
    \* fill the total count.
    /\ groupDone[g] => Num(g, {"P", "P0"}) = 0
    \* Kueue removes the finalizer of a Pending or Running Pod only for a
    \* finished group, and then the group has no such Pod.
    /\ pods[g]["P0"] = 0 /\ pods[g]["R0"] = 0

\* The lemmas of IndInv about a single Pod g, and about parked and
\* stopping.
SingleLemma(g) ==
    /\ ~IsSingle(g) => ~parked[g] /\ ~stopping[g]
    /\ IsSingle(g) =>
           \* Kueue removes the finalizer of a single Pod that is not
           \* deleting only for a finished Workload.
           /\ Num(g, {"G0", "S0", "F0"}) > 0 => finished[g]
           \* The Pod can be deleting without a Workload eviction.
           /\ ~UserDeletes =>
                  /\ Num(g, Deleting) > 0 => deleting[g] \/ stopping[g] \/ parked[g]
                  /\ Num(g, {"Rx"}) > 0 \/ SingleGone(g) => deleting[g] \/ parked[g]
           \* A parked Workload: the Pod is deleted or gone, and the
           \* Workload has no reservation (DeletedSingleNotRequeued).
           /\ parked[g] =>
                  /\ ~started[g]
                  /\ made[g] = 1 /\ (exists[g] \/ deleting[g])
                  /\ Num(g, PodStates \ Deleting) = 0
           \* The reconcile that deleted the Pod for an eviction releases
           \* the quota next.
           /\ stopping[g] =>
                  /\ exists[g] /\ evicted[g] /\ reserved[g] /\ admitted[g]
                  /\ ~finished[g] /\ ~parked[g] /\ ~groupDone[g]
                  /\ Num(g, PodStates \ Deleting) = 0
                  /\ Num(g, Deleting \cap Fin) = 1

IndInv ==
    /\ TypeOK
    /\ Contract!IndBody
    /\ UngatedWithinCount
    /\ DeletedSingleNotRequeued
    /\ \A g \in Workloads : WorkloadLemma(g) /\ PodLemma(g) /\ SingleLemma(g)

=============================================================================
