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

\* Original proposal at https://github.com/kubernetes-sigs/kueue/commit/3c673f1fffbaee2a58c9a0d49946987305029136
\* The scheduler checks A before nomination. The delete has no preconditions.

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

\* @code: pkg/scheduler.Scheduler.schedule
\* @code: pkg/workloadslicing.ReplacedWorkloadSlice
SelectProbe ==
    /\ originalActive
    /\ snapshot' = "active"
    /\ UNCHANGED drain
    /\ replacement = "pending" /\ snapshot = "none"
    /\ UNCHANGED <<scaleRequested, extraPod, queueHeld,
                   originalActive, originalFinished, replacementActive, replacement,
                   observedInactive, cancelRead, startedOnReplacement, withdrawal>>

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

\* Origin: a deactivated Job must stay suspended.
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

\* A finished original no longer consumes quota in the scheduler.
\* A pending probe can still gain quota. Wait for deletion or release.
DeactivationComplete ==
    /\ JobStopped
    /\ originalFinished \/ drain.originalQuota = "released"
    /\ replacement \in {"deleted", "released"}

\* Origin: after deactivation, the Job stops and its slices release quota.
DeactivationDrainsQuota == (~originalActive) ~> DeactivationComplete

WithdrawalUID == IF withdrawal.recreated THEN "second" ELSE "first"

\* These facts record all writes to B in this scenario.
WithdrawalVersion ==
    [recreated |-> withdrawal.recreated, finalizer |-> withdrawal.finalizer,
     statusChanged |-> withdrawal.statusChanged, replacement |-> replacement]

WithdrawalSnapshot == [uid |-> WithdrawalUID, version |-> WithdrawalVersion]
WithdrawalSnapshotCurrent == withdrawal.read = WithdrawalSnapshot

withdrawalContext ==
    <<scaleRequested, originalFinished, extraPod, queueHeld, originalActive,
      replacementActive, observedInactive, snapshot, cancelRead, startedOnReplacement, drain>>

\* @code: pkg/workloadslicing.Manager.EnsureWorkloadSlices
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


\* @code: pkg/workloadslicing.Manager.EnsureWorkloadSlices
RetryWithdrawal ==
    /\ withdrawal.phase = "remove-finalizer"
    /\ withdrawal.read.version.finalizer
    /\ ~WithdrawalSnapshotCurrent
    /\ withdrawal' = [withdrawal EXCEPT !.phase = "idle",
                      !.hadConflict = replacement # "absent"]
    /\ UNCHANGED <<withdrawalContext, replacement>>

\* @code: pkg/workloadslicing.Manager.EnsureWorkloadSlices
DeleteWithdrawnProbe ==
    /\ withdrawal.phase = "delete" /\ replacement # "absent"
    /\ replacement' = IF withdrawal.finalizer THEN "deleting" ELSE "deleted"
    /\ withdrawal' = [withdrawal EXCEPT !.phase = "done",
                      !.staleDelete = ~WithdrawalSnapshotCurrent]
    /\ UNCHANGED withdrawalContext

\* Origin: the delete request uses the saved UID and resource version.
WithdrawalDeleteUsesCurrentSnapshot == ~withdrawal.staleDelete

====
