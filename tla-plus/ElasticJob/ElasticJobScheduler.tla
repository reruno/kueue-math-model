---- MODULE ElasticJobScheduler ----

\* Scheduler and controller writes during a WorkloadSlice handoff.
\* Start with an admitted original A and a pending replacement B.
\* https://github.com/kubernetes-sigs/kueue/pull/20249

VARIABLES
    \* Workload status and activity. The original starts with quota.
    \* @writes: api kueue.x-k8s.io/Workload
    originalActive, originalFinished, probeActive, probe,
    \* The scheduler's view of A and the status it saw when it picked B.
    \* @writes: none: Represent the informer and the scheduler snapshot.
    observedInactive, snapshot,
    \* The reconciler has read B as pending and can request cancellation.
    \* @writes: none: Represent the reconciler's copy for conditional deletion.
    cancelRead,
    \* Whether the suspended Job has started on the replacement.
    \* @writes: api batch/Job
    startedOnProbe

vars == <<originalActive, originalFinished, probeActive, probe,
          observedInactive, snapshot, cancelRead, startedOnProbe>>

ReservationResults == {"reserved", "admitted"}
AllowDeactivation == TRUE

Handoff == INSTANCE ElasticJobHandoff WITH
    replacement <- probe,
    ReservationResults <- ReservationResults

Init ==
    /\ originalActive = TRUE
    /\ originalFinished = FALSE
    /\ probeActive = TRUE
    /\ probe = "pending"
    /\ observedInactive = FALSE
    /\ snapshot = "none"
    /\ cancelRead = FALSE
    /\ startedOnProbe = FALSE

\* @env: user: Deactivate the original WorkloadSlice.
DeactivateOriginal ==
    /\ AllowDeactivation /\ originalActive /\ ~originalFinished
    /\ originalActive' = FALSE
    /\ UNCHANGED <<originalFinished, probeActive, probe,
                   observedInactive, snapshot, cancelRead, startedOnProbe>>

\* @env: kubernetes: Deliver the original slice's deactivation.
ObserveDeactivation ==
    /\ ~originalActive /\ ~observedInactive
    /\ observedInactive' = TRUE
    /\ UNCHANGED <<originalActive, originalFinished, probeActive, probe,
                   snapshot, cancelRead, startedOnProbe>>

KeepInactiveInCache == FALSE

\* This is the scheduling snapshot used both to pick B and to finish A.
\* @code: pkg/scheduler.Scheduler.schedule
\* @code: pkg/workloadslicing.ReplacedWorkloadSlice
SelectProbe ==
    /\ probe = "pending" /\ snapshot = "none"
    /\ ~observedInactive \/ KeepInactiveInCache
    /\ snapshot' = IF observedInactive THEN "inactive" ELSE "active"
    /\ UNCHANGED <<originalActive, originalFinished, probeActive, probe,
                   observedInactive, cancelRead, startedOnProbe>>

\* The strict patch of B can commit only while B is unchanged. This
\* scenario models deletion as the only competing write to pending B.
\* https://github.com/kubernetes-sigs/kueue/pull/19708
\* @code: pkg/scheduler.Scheduler.patchWorkloadAdmission
ReserveProbe ==
    /\ snapshot # "none"
    /\ Handoff!ReserveReplacement
    /\ UNCHANGED <<originalActive, probeActive, observedInactive,
                   snapshot, cancelRead, startedOnProbe>>

\* @code: pkg/workload.SyncAdmittedCondition
AdmitProbe ==
    /\ Handoff!AdmitReplacement
    /\ UNCHANGED <<originalActive, probeActive, observedInactive,
                   snapshot, cancelRead, startedOnProbe>>

\* @code: pkg/workloadslicing.Manager.EnsureWorkloadSlices
ReadPendingProbeForCancellation ==
    /\ ~originalActive /\ probe = "pending" /\ ~cancelRead
    /\ cancelRead' = TRUE
    /\ UNCHANGED <<originalActive, originalFinished, probeActive, probe,
                   observedInactive, snapshot, startedOnProbe>>

\* The conditional delete succeeds only while B is still pending.
\* Keep the finalizer until Kueue observes the deletion.
\* https://github.com/kubernetes-sigs/kueue/pull/19708
\* @code: pkg/workloadslicing.Manager.EnsureWorkloadSlices
RequestProbeDeletion ==
    /\ cancelRead /\ probe = "pending"
    /\ probe' = "deleting"
    /\ UNCHANGED <<originalActive, originalFinished, probeActive,
                   observedInactive, snapshot, cancelRead, startedOnProbe>>

\* @code: pkg/workloadslicing.Manager.EnsureWorkloadSlices
FinishProbeDeletion ==
    /\ probe = "deleting"
    /\ probe' = "deleted"
    /\ UNCHANGED <<originalActive, originalFinished, probeActive,
                   observedInactive, snapshot, cancelRead, startedOnProbe>>

\* A failed copy can leave this step pending. Model its successful write.
\* https://github.com/kubernetes-sigs/kueue/pull/20391
\* @code: pkg/workloadslicing.normalizeActiveSlices
CopyDeactivation ==
    /\ ~originalActive /\ ~originalFinished
    /\ probe = "admitted" /\ probeActive
    /\ probeActive' = FALSE
    /\ UNCHANGED <<originalActive, originalFinished, probe, observedInactive,
                   snapshot, cancelRead, startedOnProbe>>

SchedulerMayFinish == TRUE

\* The scheduler writes Finished separately. Its strict write fails if
\* A changed after the snapshot. Deactivation is the only modeled change.
\* @code: pkg/scheduler.Scheduler.replaceWorkloadSlice
\* @code: pkg/workload.Finish
SchedulerFinishOriginal ==
    /\ snapshot = (IF originalActive THEN "active" ELSE "inactive")
    /\ SchedulerMayFinish
    /\ Handoff!FinishOriginal
    /\ UNCHANGED <<originalActive, probeActive, observedInactive,
                   snapshot, cancelRead, startedOnProbe>>

\* https://github.com/kubernetes-sigs/kueue/pull/20391
\* @code: pkg/workloadslicing.normalizeActiveSlices
ReconcilerFinishOriginal ==
    /\ probe = "admitted" /\ ~originalFinished
    /\ originalActive \/ ~probeActive
    /\ originalFinished' = TRUE
    /\ UNCHANGED <<originalActive, probeActive, probe, observedInactive,
                   snapshot, cancelRead, startedOnProbe>>

\* https://github.com/kubernetes-sigs/kueue/pull/20391
\* @code: pkg/controller/jobframework.JobReconciler.reconcileSuspendedJob
StartOnProbe ==
    /\ probe = "admitted" /\ originalFinished /\ probeActive
    /\ ~startedOnProbe
    /\ startedOnProbe' = TRUE
    /\ UNCHANGED <<originalActive, originalFinished, probeActive, probe,
                   observedInactive, snapshot, cancelRead>>

\* @env: model: Wait for another reconcile or keep the final state.
Wait == UNCHANGED vars

Next ==
    \/ DeactivateOriginal \/ ObserveDeactivation \/ SelectProbe
    \/ ReserveProbe \/ AdmitProbe \/ ReadPendingProbeForCancellation
    \/ RequestProbeDeletion \/ FinishProbeDeletion \/ CopyDeactivation
    \/ SchedulerFinishOriginal \/ ReconcilerFinishOriginal \/ StartOnProbe \/ Wait

\* Origin: proposed KEP-77 deactivation handoff.
DeactivationPreserved == (~originalActive /\ originalFinished) => ~probeActive

\* Origin: proposed KEP-77. The replacement cannot restart a deactivated Job.
NoStartAfterDeactivation == startedOnProbe => originalActive

\* Origin: the Workload lifecycle admission contract. Use this check when
\* the old Pod continues to run throughout the slice handoff.
OriginalPodHasAdmission == originalFinished => probe = "admitted"

====
