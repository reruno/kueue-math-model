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
    \* The reconciler has read B as pending and can request cancellation.
    \* @writes: none: Represent the reconciler's copy for conditional deletion.
    cancelRead,
    \* Whether the suspended Job has started on the replacement.
    \* @writes: api batch/Job
    startedOnReplacement

interactionVars == <<originalActive, replacementActive, observedInactive,
                     snapshot, cancelRead, startedOnReplacement>>

vars == <<scaleRequested, replacement, originalFinished, extraPod, queueHeld,
          originalActive, replacementActive, observedInactive, snapshot,
          cancelRead, startedOnReplacement>>

InteractionStateInit ==
    /\ originalActive = TRUE
    /\ replacementActive = TRUE
    /\ observedInactive = FALSE
    /\ snapshot = "none"
    /\ cancelRead = FALSE
    /\ startedOnReplacement = FALSE

Init ==
    /\ scaleRequested = FALSE
    /\ replacement = "absent"
    /\ originalFinished = FALSE
    /\ extraPod = "absent"
    /\ queueHeld = FALSE
    /\ InteractionStateInit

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
    /\ InteractionStateInit
    /\ scaleRequested \in BOOLEAN
    /\ replacement \in {"absent", "pending", "reserved", "admitted"}
    /\ originalFinished \in BOOLEAN
    /\ extraPod \in {"absent", "gated", "ungated"}
    /\ (replacement # "absent" \/ extraPod # "absent") => scaleRequested
    /\ originalFinished => replacement \in {"reserved", "admitted"}
    /\ UngateAfterAdmission

\* Check the proposed deactivation rules during the scheduler handoff.
\* https://github.com/kubernetes-sigs/kueue/pull/20249

AllowDeactivation == TRUE

\* @env: user: Deactivate the original WorkloadSlice.
DeactivateOriginal ==
    /\ AllowDeactivation /\ ~originalFinished
    /\ Lifecycle!Deactivate(originalActive)
    /\ UNCHANGED <<scaleRequested, extraPod, queueHeld,
                   originalFinished, replacementActive, replacement,
                   observedInactive, snapshot, cancelRead, startedOnReplacement>>

\* @env: kubernetes: Deliver the original slice's deactivation.
ObserveDeactivation ==
    /\ ~originalActive /\ ~observedInactive
    /\ observedInactive' = TRUE
    /\ UNCHANGED <<scaleRequested, extraPod, queueHeld,
                   originalActive, originalFinished, replacementActive, replacement,
                   snapshot, cancelRead, startedOnReplacement>>

KeepInactiveInCache == FALSE

\* This is the scheduling snapshot used both to pick B and to finish A.
\* @code: pkg/scheduler.Scheduler.schedule
\* @code: pkg/workloadslicing.ReplacedWorkloadSlice
SelectProbe ==
    /\ replacement = "pending" /\ snapshot = "none"
    /\ ~observedInactive \/ KeepInactiveInCache
    /\ snapshot' = IF observedInactive THEN "inactive" ELSE "active"
    /\ UNCHANGED <<scaleRequested, extraPod, queueHeld,
                   originalActive, originalFinished, replacementActive, replacement,
                   observedInactive, cancelRead, startedOnReplacement>>

\* @code: pkg/workloadslicing.Manager.EnsureWorkloadSlices
ReadPendingProbeForCancellation ==
    /\ ~originalActive /\ replacement = "pending" /\ ~cancelRead
    /\ cancelRead' = TRUE
    /\ UNCHANGED <<scaleRequested, extraPod, queueHeld,
                   originalActive, originalFinished, replacementActive, replacement,
                   observedInactive, snapshot, startedOnReplacement>>

\* The conditional delete succeeds only while B is still pending.
\* Keep the finalizer until Kueue observes the deletion.
\* https://github.com/kubernetes-sigs/kueue/pull/19708
\* @code: pkg/workloadslicing.Manager.EnsureWorkloadSlices
RequestProbeDeletion ==
    /\ cancelRead /\ replacement = "pending"
    /\ replacement' = "deleting"
    /\ UNCHANGED <<scaleRequested, extraPod, queueHeld,
                   originalActive, originalFinished, replacementActive,
                   observedInactive, snapshot, cancelRead, startedOnReplacement>>

\* @code: pkg/workloadslicing.Manager.EnsureWorkloadSlices
FinishProbeDeletion ==
    /\ replacement = "deleting"
    /\ replacement' = "deleted"
    /\ UNCHANGED <<scaleRequested, extraPod, queueHeld,
                   originalActive, originalFinished, replacementActive,
                   observedInactive, snapshot, cancelRead, startedOnReplacement>>

\* A failed copy can leave this step pending. Model its successful write.
\* https://github.com/kubernetes-sigs/kueue/pull/20391
\* @code: pkg/workloadslicing.normalizeActiveSlices
CopyDeactivation ==
    /\ ~originalActive /\ ~originalFinished
    /\ replacement = "admitted"
    /\ Lifecycle!Deactivate(replacementActive)
    /\ UNCHANGED <<scaleRequested, extraPod, queueHeld,
                   originalActive, originalFinished, replacement,
                   observedInactive,
                   snapshot, cancelRead, startedOnReplacement>>

\* https://github.com/kubernetes-sigs/kueue/pull/20391
\* @code: pkg/workloadslicing.normalizeActiveSlices
ReconcilerFinishOriginal ==
    /\ replacement = "admitted" /\ ~originalFinished
    /\ originalActive \/ ~replacementActive
    /\ originalFinished' = TRUE
    /\ UNCHANGED <<scaleRequested, extraPod, queueHeld,
                   originalActive, replacementActive, replacement,
                   observedInactive,
                   snapshot, cancelRead, startedOnReplacement>>

\* https://github.com/kubernetes-sigs/kueue/pull/20391
\* @code: pkg/controller/jobframework.JobReconciler.reconcileSuspendedJob
StartOnProbe ==
    /\ replacement = "admitted" /\ originalFinished /\ replacementActive
    /\ ~startedOnReplacement
    /\ startedOnReplacement' = TRUE
    /\ UNCHANGED <<scaleRequested, extraPod, queueHeld,
                   originalActive, originalFinished, replacementActive, replacement,
                   observedInactive, snapshot, cancelRead>>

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
    \/ (snapshot = (IF originalActive THEN "active" ELSE "inactive") /\ FinishOriginal)
    \/ ReconcilerFinishOriginal \/ StartOnProbe \/ Wait

\* Origin: proposed KEP-77 deactivation handoff.
DeactivationPreserved == (~originalActive /\ originalFinished) => ~replacementActive

\* Origin: proposed KEP-77. The replacement cannot restart a deactivated Job.
NoStartAfterDeactivation == startedOnReplacement => originalActive

====
