---- MODULE WorkloadLifecycleObservation ----

\* One pinned scheduler or job-reconciler observation. The configuration
\* selects the status field and the later write. Each run starts when the
\* writer can take its snapshot. The enabling history is in the check map.
CONSTANT Scenario
VARIABLES
    \* Whether the API has the newer value in the selected status field.
    \* @writes: api kueue.x-k8s.io/Workload
    newer,
    \* Represent the captured copy and whether its writer has used it.
    \* @writes: none: Record the reader's position relative to the newer write.
    copied, wrote,
    \* Whether the Job reconciler starts the suspended Job.
    \* @writes: api batch/Job
    started,
    \* Record that an intervening status write occurred.
    \* @writes: none: Remember the fact even if another writer overwrites it.
    updated

vars == <<newer, copied, wrote, started, updated>>

Init ==
    /\ newer = FALSE /\ copied = FALSE /\ wrote = FALSE
    /\ started = FALSE /\ updated = FALSE

\* @code: pkg/scheduler.Scheduler.schedule
\* @code: pkg/controller/jobframework.JobReconciler.ReconcileGenericJob
\* @code: pkg/scheduler/preemption.Preemptor.IssuePreemptions
Capture ==
    /\ ~copied /\ ~updated /\ ~wrote
    /\ copied' = TRUE
    /\ UNCHANGED <<newer, wrote, started, updated>>

\* @code: pkg/workload.Evict
\* @code: pkg/workload.SetDeactivationTarget
\* @code: pkg/workload.Finish
\* @code: pkg/workload.SyncAdmittedCondition
\* @code: pkg/workload.UnsetQuotaReservationWithCondition
\* @code: pkg/workload/patching.SetAdmissionCheckState
UpdateStatus ==
    /\ ~updated
    /\ newer' = TRUE
    /\ updated' = TRUE
    /\ UNCHANGED <<copied, wrote, started>>

UseCurrentState == FALSE

\* A loose apply can replace the selected condition or check state with
\* the value in its old copy. The status field depends on the scenario.
\* @code: pkg/workload/patching.admissionStatusPatch
\* @code: pkg/workload/patching.prepareWorkloadPatch
WriteOldStatus ==
    /\ Scenario # "stale-job-start"
    /\ copied /\ ~wrote
    /\ newer' = IF UseCurrentState THEN newer ELSE FALSE
    /\ wrote' = TRUE
    /\ UNCHANGED <<copied, started, updated>>

\* @code: pkg/controller/jobframework.JobReconciler.startJob
StartOnOldAdmission ==
    /\ Scenario = "stale-job-start"
    /\ copied /\ ~wrote
    /\ wrote' = TRUE
    /\ started' = (~UseCurrentState \/ ~newer)
    /\ UNCHANGED <<newer, copied, updated>>

\* @env: model: Stop after the chosen write or its rejection.
Stop == UNCHANGED vars

Next == Capture \/ UpdateStatus \/ WriteOldStatus \/ StartOnOldAdmission \/ Stop

\* Origin: legacy Controllers checks for lost status writes.
NewerStatusSurvives == updated => newer
\* Origin: legacy Controllers finding 11. Only check the order where
\* eviction precedes the attempt to start.
EvictedJobStaysSuspended == ~(started /\ updated)

====
