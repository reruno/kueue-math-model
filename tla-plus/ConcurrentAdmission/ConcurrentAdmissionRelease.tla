---- MODULE ConcurrentAdmissionRelease ----

\* CA3 starts with one Parent Job running on one admitted Variant. The
\* Workload reconciler can evict the Variant between the Variant controller's
\* update of spec.active and its next Get.

VARIABLES
    \* The Parent and Variant are active at first.
    \* @writes: api kueue.x-k8s.io/Workload
    parentActive, variantActive,
    \* A Workload can be admitted, evicted with quota, or released.
    \* @writes: api kueue.x-k8s.io/Workload
    parentPhase, variantPhase,
    \* The Get returned an evicted Variant that still holds quota.
    \* @writes: none: Record the result of the Variant controller's Get.
    readEviction,
    \* The Job still runs Pods on the Variant's reservation.
    \* @writes: api batch/Job
    jobRunning

vars == <<parentActive, variantActive, parentPhase, variantPhase, readEviction, jobRunning>>

Init ==
    /\ parentActive = TRUE
    /\ variantActive = TRUE
    /\ parentPhase = "admitted"
    /\ variantPhase = "admitted"
    /\ readEviction = FALSE
    /\ jobRunning = TRUE

\* @env: user: Deactivate the Parent.
DeactivateParent ==
    /\ parentActive
    /\ parentActive' = FALSE
    /\ UNCHANGED <<variantActive, parentPhase, variantPhase, readEviction, jobRunning>>

\* The earlier eviction sync saw that the Variant had no eviction.
\* @code: pkg/controller/concurrentadmission.variantReconciler.deactivateVariant
DeactivateVariant ==
    /\ ~parentActive /\ variantActive
    /\ variantActive' = FALSE
    /\ UNCHANGED <<parentActive, parentPhase, variantPhase, readEviction, jobRunning>>

\* The Workload reconciler evicts the Variant after the update.
\* @code: pkg/controller/core.WorkloadReconciler.reconcileInactive
EvictVariant ==
    /\ ~variantActive /\ variantPhase = "admitted"
    /\ variantPhase' = "evicted"
    /\ UNCHANGED <<parentActive, variantActive, parentPhase, readEviction, jobRunning>>

\* @code: pkg/controller/concurrentadmission.variantReconciler.deactivateVariant
ReadEviction ==
    /\ variantPhase = "evicted" /\ ~readEviction
    /\ readEviction' = TRUE
    /\ UNCHANGED <<parentActive, variantActive, parentPhase, variantPhase, jobRunning>>

CanClearRead == TRUE

\* The Get branch clears the Variant's reservation.
\* @code: pkg/controller/concurrentadmission.variantReconciler.clearWorkloadAdmission
ClearRead ==
    /\ readEviction /\ variantPhase = "evicted" /\ CanClearRead
    /\ variantPhase' = "released"
    /\ UNCHANGED <<parentActive, variantActive, parentPhase, readEviction, jobRunning>>

\* Normal eviction sync can evict the Parent first and wait for cleanup.
\* @code: pkg/controller/concurrentadmission.variantReconciler.syncVariantEvictionStatus
EvictParent ==
    /\ variantPhase = "evicted" /\ parentPhase = "admitted"
    /\ parentPhase' = "evicted"
    /\ UNCHANGED <<parentActive, variantActive, variantPhase, readEviction, jobRunning>>

\* This action represents completion of Job stop after Parent eviction.
\* @code: pkg/controller/jobframework.JobReconciler.stopJob
StopJob ==
    /\ parentPhase = "evicted" /\ jobRunning
    /\ jobRunning' = FALSE
    /\ UNCHANGED <<parentActive, variantActive, parentPhase, variantPhase, readEviction>>

\* @code: pkg/workload.ReleaseQuotaAfterEviction
ReleaseParent ==
    /\ parentPhase = "evicted" /\ ~jobRunning
    /\ parentPhase' = "released"
    /\ UNCHANGED <<parentActive, variantActive, variantPhase, readEviction, jobRunning>>

\* @env: model: Keep the result of Variant cleanup.
Done == variantPhase = "released" /\ UNCHANGED vars

Next ==
    \/ DeactivateParent
    \/ DeactivateVariant
    \/ EvictVariant
    \/ ReadEviction
    \/ ClearRead
    \/ EvictParent
    \/ StopJob
    \/ ReleaseParent
    \/ Done

\* Origin: the full model's RunsOnChargedVariant rule.
RunsOnChargedVariant == jobRunning => variantPhase # "released"

====
