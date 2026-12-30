---- MODULE ElasticJob ----

\* KEP-77, Story 2: one admitted batch Job grows from one Pod to two.
\* https://github.com/kubernetes-sigs/kueue/tree/e79c27d20973ccf21853e6f220e5789a8e42dab4/keps/77-dynamically-sized-jobs

Lifecycle == INSTANCE WorkloadDeactivation

VARIABLES
    \* One request raises Job parallelism from one to two.
    \* @writes: api batch/Job
    scaleRequested,
    \* The replacement is absent, pending, reserved, or admitted.
    \* The original WorkloadSlice starts admitted and can finish.
    \* @writes: api kueue.x-k8s.io/Workload
    replacement, originalFinished,
    \* The extra Pod can be absent, gated, or eligible for scheduling.
    \* @writes: api core/Pod
    extraPod,
    \* The user can hold the LocalQueue during the handoff.
    \* @writes: api kueue.x-k8s.io/LocalQueue
    queueHeld,
    \* The user can deactivate the original or replacement slice.
    \* @writes: api kueue.x-k8s.io/Workload
    originalActive, replacementActive,
    \* The scheduler's view of A and the status it saw when it picked B.
    \* @writes: none: Represent the informer and the scheduler snapshot.
    observedInactive, snapshot,
    \* The reason for cancellation when the reconciler read B as pending.
    \* @writes: none: Represent the reconciler's copy for conditional deletion.
    cancelRead,
    \* Whether the suspended Job has started on the replacement.
    \* @writes: api batch/Job
    startedOnReplacement,
    \* Eviction, quota release, and partial preemption of A.
    \* Also track the Job that ran before scale-up.
    \* @writes: api kueue.x-k8s.io/Workload
    \* @writes: api batch/Job
    drain,
    \* The finalizer, probe writes, and the reconciler's withdrawal request.
    \* @writes: api kueue.x-k8s.io/Workload
    withdrawal

interactionVars == <<originalActive, replacementActive, observedInactive,
                     snapshot, cancelRead, startedOnReplacement, drain, withdrawal>>

vars == <<scaleRequested, replacement, originalFinished, extraPod, queueHeld,
          originalActive, replacementActive, observedInactive, snapshot,
          cancelRead, startedOnReplacement, drain, withdrawal>>

WithdrawalInit ==
    [finalizer |-> TRUE, statusChanged |-> FALSE, recreated |-> FALSE,
     phase |-> "idle", read |-> <<>>, hadConflict |-> FALSE, staleDelete |-> FALSE]

InteractionStateInit(jobRunning) ==
    /\ originalActive = TRUE
    /\ replacementActive = TRUE
    /\ observedInactive = FALSE
    /\ snapshot = "none"
    /\ cancelRead = "none"
    /\ startedOnReplacement = FALSE
    /\ drain = [originalQuota |-> "held", originalJobRunning |-> jobRunning,
                reclaim |-> "none", selectedReclaim |-> "none"]
    /\ withdrawal = WithdrawalInit

Init ==
    /\ scaleRequested = FALSE
    /\ replacement = "absent"
    /\ originalFinished = FALSE
    /\ extraPod = "absent"
    /\ queueHeld = FALSE
    /\ InteractionStateInit(FALSE)

\* The user requests one additional Pod.
\* @env: user: Increase the Job parallelism to two.
RequestScaleUp ==
    /\ ~scaleRequested
    /\ scaleRequested' = TRUE
    /\ UNCHANGED <<replacement, originalFinished, extraPod, queueHeld, interactionVars>>

\* The Job reconciler creates a replacement WorkloadSlice.
\* @code: pkg/workloadslicing.Manager.EnsureWorkloadSlices
CreateReplacement ==
    /\ scaleRequested
    /\ replacement = "absent"
    /\ replacement' = "pending"
    /\ UNCHANGED <<scaleRequested, originalFinished, extraPod, queueHeld, interactionVars>>

\* The Job controller creates the extra Pod with the Kueue gate.
\* @env: kubernetes: Create the additional Pod with its scheduling gate.
CreateExtraPod ==
    /\ scaleRequested
    /\ extraPod = "absent"
    /\ extraPod' = "gated"
    /\ UNCHANGED <<scaleRequested, replacement, originalFinished, queueHeld, interactionVars>>

ReservationResults == {"reserved", "admitted"}

\* The scheduler reserves quota for the replacement. The same patch can
\* admit it when its AdmissionChecks are ready.
\* @code: pkg/scheduler.Scheduler.admit
\* @code: pkg/scheduler.Scheduler.patchWorkloadAdmission
ReserveReplacement ==
    /\ replacement = "pending"
    /\ replacement' \in ReservationResults
    /\ UNCHANGED originalFinished
    /\ UNCHANGED <<scaleRequested, extraPod, queueHeld, interactionVars>>

CanFinishOriginal == TRUE

\* The scheduler finishes the original WorkloadSlice in a separate write.
\* @code: pkg/scheduler.Scheduler.replaceWorkloadSlice
\* @code: pkg/workload.Finish
FinishOriginal ==
    /\ CanFinishOriginal
    /\ replacement \in {"reserved", "admitted"}
    /\ ~originalFinished
    /\ originalFinished' = TRUE
    /\ UNCHANGED replacement
    /\ UNCHANGED <<scaleRequested, extraPod, queueHeld, interactionVars>>

\* The Workload reconciler admits the replacement after its checks pass.
\* @code: pkg/workload.SyncAdmittedCondition
AdmitReplacement ==
    /\ ~queueHeld
    /\ replacement = "reserved"
    /\ replacement' = "admitted"
    /\ UNCHANGED originalFinished
    /\ UNCHANGED <<scaleRequested, extraPod, queueHeld, interactionVars>>

\* @env: user: Hold the LocalQueue while the replacement waits for admission.
HoldQueue ==
    /\ replacement = "reserved"
    /\ ~queueHeld
    /\ queueHeld' = TRUE
    /\ UNCHANGED <<scaleRequested, replacement, originalFinished, extraPod, interactionVars>>

CanReleaseReplacement == TRUE

\* @code: pkg/controller/core.WorkloadReconciler.reconcileOnLocalQueueActiveState
\* @code: pkg/controller/core.WorkloadReconciler.markUnadmitted
ReleaseReplacement ==
    /\ queueHeld
    /\ replacement = "reserved"
    /\ CanReleaseReplacement
    /\ replacement' = "released"
    /\ UNCHANGED <<scaleRequested, originalFinished, extraPod, queueHeld, interactionVars>>

CanUngate == replacement = "admitted"

\* The ungater removes the scheduling gate from the extra Pod.
\* @code: pkg/controller/elasticjobs.elasticJobUngater.podsToUngate
UngateExtraPod ==
    /\ extraPod = "gated"
    /\ CanUngate
    /\ extraPod' = "ungated"
    /\ UNCHANGED <<scaleRequested, replacement, originalFinished, queueHeld, interactionVars>>

\* This scenario ends after the WorkloadSlice handoff and Pod ungate.
\* @env: model: Keep the final state.
FinishScenario ==
    /\ replacement = "admitted"
    /\ originalFinished
    /\ extraPod = "ungated"
    /\ UNCHANGED vars

Next ==
    \/ RequestScaleUp
    \/ CreateReplacement
    \/ CreateExtraPod
    \/ ReserveReplacement
    \/ FinishOriginal
    \/ AdmitReplacement
    \/ UngateExtraPod
    \/ FinishScenario

\* Origin: the full model's RunOnlyWhenAdmitted contract. The original Pod
\* stays running throughout this slice. Upstream intent remains open.
OriginalPodHasAdmission == originalFinished => replacement = "admitted"

\* Origin: the full model's RunOnlyWithinAdmission contract. In this
\* scenario either the original or replacement slice must hold quota.
OriginalPodHasQuota ==
    originalFinished => replacement \in {"reserved", "admitted"}

\* Origin: KEP-77, Story 2.
UngateAfterAdmission == extraPod = "ungated" => replacement = "admitted"

\* Origin: model assumptions for one scale-up and no eviction.
IndInv ==
    /\ queueHeld = FALSE
    /\ InteractionStateInit(FALSE)
    /\ scaleRequested \in BOOLEAN
    /\ replacement \in {"absent", "pending", "reserved", "admitted"}
    /\ originalFinished \in BOOLEAN
    /\ extraPod \in {"absent", "gated", "ungated"}
    /\ (replacement # "absent" \/ extraPod # "absent") => scaleRequested
    /\ originalFinished => replacement \in {"reserved", "admitted"}
    /\ UngateAfterAdmission

\* Check deactivation during the scheduler handoff.

AllowDeactivation == TRUE

\* @env: user: Deactivate the original WorkloadSlice.
DeactivateOriginal ==
    /\ AllowDeactivation /\ ~originalFinished
    /\ Lifecycle!Deactivate(originalActive)
    /\ UNCHANGED <<scaleRequested, extraPod, queueHeld,
                   originalFinished, replacementActive, replacement,
                   observedInactive, snapshot, cancelRead, startedOnReplacement, drain, withdrawal>>

\* @env: kubernetes: Deliver the original slice's deactivation.
ObserveDeactivation ==
    /\ ~originalActive /\ ~observedInactive
    /\ observedInactive' = TRUE
    /\ UNCHANGED <<scaleRequested, extraPod, queueHeld,
                   originalActive, originalFinished, replacementActive, replacement,
                   snapshot, cancelRead, startedOnReplacement, drain, withdrawal>>

KeepInactiveInCache == FALSE

\* If the cache removed A, the scheduler can use ordinary quota fit for B.
\* This scenario gives B enough quota to fit without A.
\* @code: pkg/scheduler.Scheduler.schedule
\* @code: pkg/workloadslicing.ReplacedWorkloadSlice
SelectProbe ==
    /\ replacement = "pending" /\ snapshot = "none"
    /\ snapshot' = IF ~observedInactive THEN "active"
                   ELSE IF KeepInactiveInCache THEN "inactive" ELSE "absent"
    /\ drain' = [drain EXCEPT !.selectedReclaim = drain.reclaim]
    /\ UNCHANGED <<scaleRequested, extraPod, queueHeld,
                   originalActive, originalFinished, replacementActive, replacement,
                   observedInactive, cancelRead, startedOnReplacement, withdrawal>>

\* A pending partial-preemption request withdraws the probe of the
\* slice that still holds quota. Deactivation can cancel it after release.
\* @code: pkg/workloadslicing.Manager.EnsureWorkloadSlices
\* @code: pkg/workloadslicing.normalizeActiveSlices
ReadPendingProbeForCancellation ==
    /\ replacement = "pending" /\ cancelRead = "none"
    /\ ~originalActive
        \/ (drain.originalQuota = "held" /\ drain.reclaim = "pending")
    /\ cancelRead' = IF originalActive THEN "withdrawal" ELSE "deactivation"
    /\ UNCHANGED <<scaleRequested, extraPod, queueHeld,
                   originalActive, originalFinished, replacementActive, replacement,
                   observedInactive, snapshot, startedOnReplacement, drain, withdrawal>>

\* The conditional delete succeeds only while B is still pending.
\* Keep the finalizer until Kueue observes the deletion.
\* https://github.com/kubernetes-sigs/kueue/pull/19708
\* @code: pkg/workloadslicing.Manager.EnsureWorkloadSlices
RequestProbeDeletion ==
    /\ cancelRead # "none" /\ replacement = "pending"
    /\ replacement' = "deleting"
    /\ UNCHANGED <<scaleRequested, extraPod, queueHeld,
                   originalActive, originalFinished, replacementActive,
                   observedInactive, snapshot, cancelRead, startedOnReplacement, drain, withdrawal>>

\* @code: pkg/workloadslicing.Manager.EnsureWorkloadSlices
FinishProbeDeletion ==
    /\ replacement = "deleting"
    /\ replacement' = "deleted"
    /\ withdrawal' = [withdrawal EXCEPT !.finalizer = FALSE]
    /\ UNCHANGED <<scaleRequested, extraPod, queueHeld,
                   originalActive, originalFinished, replacementActive,
                   observedInactive, snapshot, cancelRead, startedOnReplacement, drain>>

\* A failed copy can leave this step pending. Model its successful write.
\* https://github.com/kubernetes-sigs/kueue/pull/20391
\* @code: pkg/workloadslicing.normalizeActiveSlices
CopyDeactivation ==
    /\ ~originalActive /\ ~originalFinished
    /\ replacement \in {"reserved", "admitted"}
    /\ Lifecycle!Deactivate(replacementActive)
    /\ UNCHANGED <<scaleRequested, extraPod, queueHeld,
                   originalActive, originalFinished, replacement,
                   observedInactive,
                   snapshot, cancelRead, startedOnReplacement, drain, withdrawal>>

CanReconcilerFinishOriginal == replacement \in {"reserved", "admitted"}

\* https://github.com/kubernetes-sigs/kueue/pull/20391
\* @code: pkg/workloadslicing.normalizeActiveSlices
\* @code: pkg/workloadslicing.FinishReplacedWorkloadSlices
ReconcilerFinishOriginal ==
    /\ CanReconcilerFinishOriginal /\ ~originalFinished
    /\ originalActive \/ ~replacementActive
    /\ originalFinished' = TRUE
    /\ UNCHANGED <<scaleRequested, extraPod, queueHeld,
                   originalActive, replacementActive, replacement,
                   observedInactive,
                   snapshot, cancelRead, startedOnReplacement, drain, withdrawal>>

\* https://github.com/kubernetes-sigs/kueue/pull/20391
\* @code: pkg/controller/jobframework.JobReconciler.reconcileSuspendedJob
StartOnProbe ==
    /\ replacement = "admitted" /\ originalFinished /\ replacementActive
    /\ ~drain.originalJobRunning /\ ~startedOnReplacement
    /\ startedOnReplacement' = TRUE
    /\ UNCHANGED <<scaleRequested, extraPod, queueHeld,
                   originalActive, originalFinished, replacementActive, replacement,
                   observedInactive, snapshot, cancelRead, drain, withdrawal>>

\* @env: model: Wait for another reconcile or keep the final state.
Wait == UNCHANGED vars

\* A strict patch uses the pending state of B. The strict finish uses
\* the activity of A that the scheduler saw in its snapshot.
InteractionNext ==
    \/ DeactivateOriginal \/ ObserveDeactivation \/ SelectProbe
    \/ (snapshot # "none" /\ ReserveReplacement)
    \/ AdmitReplacement
    \/ ReadPendingProbeForCancellation \/ RequestProbeDeletion \/ FinishProbeDeletion
    \/ CopyDeactivation
    \/ /\ snapshot = (IF originalActive THEN "active" ELSE "inactive")
       /\ drain.selectedReclaim = drain.reclaim
       /\ FinishOriginal
    \/ ReconcilerFinishOriginal \/ StartOnProbe \/ Wait

\* Origin: deactivation transfer in the Job reconciler.
DeactivationPreserved == (~originalActive /\ originalFinished) => ~replacementActive

\* Origin: the inactive slice check in reconcileSuspendedJob.
NoStartAfterDeactivation == startedOnReplacement => originalActive


JobStopped == ~drain.originalJobRunning /\ ~startedOnReplacement

\* The Workload reconciler sets Evicted before quota release.
\* @code: pkg/controller/core.WorkloadReconciler.reconcileInactive
EvictOriginal ==
    /\ ~originalActive /\ ~originalFinished
    /\ drain.originalQuota = "held"
    /\ drain' = [drain EXCEPT !.originalQuota = "evicted"]
    /\ UNCHANGED <<scaleRequested, extraPod, queueHeld, originalFinished,
                   originalActive, replacementActive, replacement, observedInactive,
                   snapshot, cancelRead, startedOnReplacement, withdrawal>>

\* @code: pkg/controller/core.WorkloadReconciler.reconcileInactive
EvictReplacement ==
    /\ ~replacementActive /\ replacement \in {"reserved", "admitted"}
    /\ replacement' = "evicted"
    /\ UNCHANGED <<scaleRequested, extraPod, queueHeld, originalFinished,
                   originalActive, replacementActive, observedInactive, snapshot,
                   cancelRead, startedOnReplacement, drain, withdrawal>>

\* Model the completion of Job suspension and Pod drain in one step.
\* @code: pkg/controller/jobframework.JobReconciler.stopJob
\* @code: pkg/controller/jobframework.JobReconciler.reconcileEvicted
StopDeactivatedJob ==
    /\ ~JobStopped
    /\ IF originalFinished THEN replacement = "evicted"
       ELSE drain.originalQuota = "evicted"
    /\ drain' = [drain EXCEPT !.originalJobRunning = FALSE]
    /\ startedOnReplacement' = FALSE
    /\ UNCHANGED <<scaleRequested, extraPod, queueHeld, originalFinished,
                   originalActive, replacementActive, replacement, observedInactive,
                   snapshot, cancelRead, withdrawal>>

\* @code: pkg/controller/jobframework.JobReconciler.clearAdmissionAfterEviction
ReleaseOriginalQuota ==
    /\ JobStopped /\ ~originalFinished /\ drain.originalQuota = "evicted"
    /\ drain' = [drain EXCEPT !.originalQuota = "released"]
    /\ UNCHANGED <<scaleRequested, extraPod, queueHeld, originalFinished,
                   originalActive, replacementActive, replacement, observedInactive,
                   snapshot, cancelRead, startedOnReplacement, withdrawal>>

\* The Job reconciler clears admission for the current slice. The
\* normalizer can finish an evicted replacement that lost the handoff.
\* @code: pkg/controller/jobframework.JobReconciler.clearAdmissionAfterEviction
\* @code: pkg/workloadslicing.normalizeActiveSlices
ReleaseReplacementQuota ==
    /\ JobStopped /\ replacement = "evicted"
    /\ replacement' = "released"
    /\ UNCHANGED <<scaleRequested, extraPod, queueHeld, originalFinished,
                   originalActive, replacementActive, observedInactive, snapshot,
                   cancelRead, startedOnReplacement, drain, withdrawal>>

DeactivationNext ==
    \/ InteractionNext
    \/ EvictOriginal \/ EvictReplacement \/ StopDeactivatedJob
    \/ ReleaseOriginalQuota \/ ReleaseReplacementQuota

\* A finished original no longer consumes quota in the scheduler.
\* A pending probe can still gain quota. Wait for deletion or release.
DeactivationComplete ==
    /\ JobStopped
    /\ originalFinished \/ drain.originalQuota = "released"
    /\ replacement \in {"deleted", "released"}

\* Origin: after deactivation, the Job stops and its slices release quota.
DeactivationDrainsQuota == (~originalActive) ~> DeactivationComplete

\* Start with a partial-preemption request on A that withdraws pending B.
\* Use the finalizer-first path in https://github.com/kubernetes-sigs/kueue/pull/19709.

WithdrawalUID == IF withdrawal.recreated THEN "second" ELSE "first"

\* These facts record all writes to B in this scenario.
WithdrawalVersion ==
    [recreated |-> withdrawal.recreated, finalizer |-> withdrawal.finalizer,
     statusChanged |-> withdrawal.statusChanged, replacement |-> replacement]

WithdrawalSnapshot == [uid |-> WithdrawalUID, version |-> WithdrawalVersion]
WithdrawalSnapshotCurrent == withdrawal.read = WithdrawalSnapshot
CanDeleteWithdrawnProbe == WithdrawalSnapshotCurrent

withdrawalContext ==
    <<scaleRequested, originalFinished, extraPod, queueHeld, originalActive,
      replacementActive, observedInactive, snapshot, cancelRead, startedOnReplacement, drain>>

\* @code: pkg/workloadslicing.normalizeActiveSlices
ReadWithdrawalProbe ==
    /\ withdrawal.phase = "idle" /\ replacement = "pending"
    /\ withdrawal' = [withdrawal EXCEPT !.phase = "remove-finalizer",
                      !.read = WithdrawalSnapshot]
    /\ UNCHANGED <<withdrawalContext, replacement>>

\* Update the version with the result of the finalizer write.
\* @code: pkg/workload.RemoveFinalizer
RemoveWithdrawalFinalizer ==
    /\ withdrawal.phase = "remove-finalizer"
    /\ LET hadFinalizer == withdrawal.read.version.finalizer
       IN IF hadFinalizer
          THEN /\ WithdrawalSnapshotCurrent
               /\ withdrawal' = [withdrawal EXCEPT !.finalizer = FALSE,
                                 !.phase = "delete",
                                 !.read = [WithdrawalSnapshot EXCEPT !.version.finalizer = FALSE]]
          ELSE withdrawal' = [withdrawal EXCEPT !.phase = "delete"]
    /\ UNCHANGED <<withdrawalContext, replacement>>

\* @env: model: Change the probe status without a quota reservation.
WritePendingProbeStatus ==
    /\ withdrawal.phase = "delete" /\ replacement = "pending"
    /\ ~withdrawal.statusChanged
    /\ withdrawal' = [withdrawal EXCEPT !.statusChanged = TRUE]
    /\ UNCHANGED <<withdrawalContext, replacement>>

\* @env: user: Delete the pending probe after the finalizer is gone.
DeletePendingProbeExternally ==
    /\ withdrawal.phase = "delete" /\ replacement = "pending"
    /\ ~withdrawal.finalizer /\ ~withdrawal.recreated
    /\ replacement' = "absent"
    /\ UNCHANGED <<scaleRequested, originalFinished, extraPod, queueHeld, interactionVars>>

\* @env: user: Create a pending probe with the same name and a different UID.
RecreateWithdrawalProbe ==
    /\ withdrawal.phase = "delete" /\ replacement = "absent"
    /\ ~withdrawal.recreated
    /\ replacement' = "pending"
    /\ withdrawal' = [withdrawal EXCEPT !.recreated = TRUE, !.finalizer = TRUE]
    /\ UNCHANGED withdrawalContext

\* @code: pkg/workloadslicing.normalizeActiveSlices
RetryWithdrawal ==
    /\ \/ /\ withdrawal.phase = "remove-finalizer"
          /\ withdrawal.read.version.finalizer
          /\ ~WithdrawalSnapshotCurrent
       \/ /\ withdrawal.phase = "delete"
          /\ ~CanDeleteWithdrawnProbe
    /\ withdrawal' = [withdrawal EXCEPT !.phase = "idle",
                      !.hadConflict = replacement # "absent"]
    /\ UNCHANGED <<withdrawalContext, replacement>>

\* The preconditions apply to the API write. Use its saved object version.
\* @code: pkg/workloadslicing.normalizeActiveSlices
DeleteWithdrawnProbe ==
    /\ withdrawal.phase = "delete" /\ replacement # "absent"
    /\ CanDeleteWithdrawnProbe
    /\ replacement' = IF withdrawal.finalizer THEN "deleting" ELSE "deleted"
    /\ withdrawal' = [withdrawal EXCEPT !.phase = "done",
                      !.staleDelete = ~WithdrawalSnapshotCurrent]
    /\ UNCHANGED withdrawalContext

WithdrawalNext ==
    \/ SelectProbe
    \/ (snapshot # "none" /\ ReserveReplacement)
    \/ AdmitReplacement
    \/ FinishOriginal \/ ReconcilerFinishOriginal
    \/ ReadWithdrawalProbe \/ RemoveWithdrawalFinalizer
    \/ WritePendingProbeStatus \/ DeletePendingProbeExternally \/ RecreateWithdrawalProbe
    \/ RetryWithdrawal \/ DeleteWithdrawnProbe \/ Wait

\* Origin: the delete request uses the saved UID and resource version.
WithdrawalDeleteUsesCurrentSnapshot == ~withdrawal.staleDelete

\* Origin: the reconciler removes a withdrawn pending probe or keeps a probe with quota.
WithdrawalSettles ==
    (replacement = "pending")
      ~> (replacement \in {"deleted", "absent"} \/ (replacement = "admitted" /\ originalFinished))


\* A partial preemption can request reclaim after a scale-up probe exists.
\* @code: pkg/scheduler/preemption.Preemptor.partiallyPreempt
RequestPartialPreemption ==
    /\ originalActive /\ ~originalFinished /\ drain.originalQuota = "held"
    /\ drain.reclaim = "none"
    /\ drain' = [drain EXCEPT !.reclaim = "pending"]
    /\ UNCHANGED <<scaleRequested, replacement, originalFinished, extraPod, queueHeld,
                   originalActive, replacementActive, observedInactive, snapshot,
                   cancelRead, startedOnReplacement, withdrawal>>

\* The Workload reconciler records quota release after the excess Pods drain.
\* @code: pkg/controller/core.WorkloadReconciler.reconcileScaleDown
CompletePartialPreemption ==
    /\ originalActive /\ ~originalFinished /\ drain.originalQuota = "held"
    /\ drain.reclaim = "pending"
    /\ drain' = [drain EXCEPT !.reclaim = "complete"]
    /\ UNCHANGED <<scaleRequested, replacement, originalFinished, extraPod, queueHeld,
                   originalActive, replacementActive, observedInactive, snapshot,
                   cancelRead, startedOnReplacement, withdrawal>>

CombinedNext ==
    \/ DeactivationNext
    \/ RequestPartialPreemption
    \/ CompletePartialPreemption

\* Origin: the Job reconciler withdraws a probe after partial preemption.
\* A reservation can win the conflict. A completed reclaim can end withdrawal.
PartialPreemptionResolvesProbe ==
    (originalActive /\ drain.reclaim = "pending" /\ replacement = "pending")
      ~> (~originalActive \/ drain.reclaim = "complete" \/ replacement = "deleted"
           \/ replacement \in {"reserved", "admitted"})

====
