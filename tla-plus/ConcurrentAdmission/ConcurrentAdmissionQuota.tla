---- MODULE ConcurrentAdmissionQuota ----

\* CA2 uses one unit of quota for one flavor and two Parents. The first
\* Variant starts admitted and uses the flavor. The other Variant waits.

VARIABLES
    \* Deactivation of the first Parent and its Variant.
    \* @writes: api kueue.x-k8s.io/Workload
    parentActive, variantActive,
    \* Reservations in the API server.
    \* @writes: api kueue.x-k8s.io/Workload
    firstReserved, otherReserved,
    \* The scheduler cache still accounts for the first Variant.
    \* @writes: call pkg/cache/scheduler.Cache.AddOrUpdateWorkload
    firstCached

vars == <<parentActive, variantActive, firstReserved, otherReserved, firstCached>>

Init ==
    /\ parentActive = TRUE
    /\ variantActive = TRUE
    /\ firstReserved = TRUE
    /\ otherReserved = FALSE
    /\ firstCached = TRUE

\* @env: user: Deactivate the first Parent.
DeactivateParent ==
    /\ parentActive
    /\ parentActive' = FALSE
    /\ UNCHANGED <<variantActive, firstReserved, otherReserved, firstCached>>

\* @code: pkg/controller/concurrentadmission.variantReconciler.deactivateVariant
DeactivateVariant ==
    /\ ~parentActive /\ variantActive
    /\ variantActive' = FALSE
    /\ UNCHANGED <<parentActive, firstReserved, otherReserved, firstCached>>

CanDropFromCache == ~variantActive \/ ~firstReserved

\* The cache uses active quota reservations.
\* @code: pkg/cache/scheduler.Cache.AddOrUpdateWorkload
\* @code: pkg/workload.HasActiveQuotaReservation
DropFromCache ==
    /\ firstCached /\ CanDropFromCache
    /\ firstCached' = FALSE
    /\ UNCHANGED <<parentActive, variantActive, firstReserved, otherReserved>>

\* This action represents cleanup after the Parent drains. The case
\* checks whether the cache can let another Variant in before this step.
\* @code: pkg/controller/concurrentadmission.variantReconciler.clearWorkloadAdmission
ReleaseFirst ==
    /\ ~variantActive /\ firstReserved
    /\ firstReserved' = FALSE
    /\ UNCHANGED <<parentActive, variantActive, otherReserved, firstCached>>

\* @code: pkg/scheduler.Scheduler.admit
ReserveOther ==
    /\ ~firstCached /\ ~otherReserved
    /\ otherReserved' = TRUE
    /\ UNCHANGED <<parentActive, variantActive, firstReserved, firstCached>>

\* @env: model: Keep the result once the second Variant fills the quota.
Done == otherReserved /\ UNCHANGED vars

Next == DeactivateParent \/ DeactivateVariant \/ DropFromCache \/ ReleaseFirst \/ ReserveOther \/ Done

\* Origin: the full model's FlavorQuotaSafety rule.
FlavorQuotaSafety == ~(firstReserved /\ otherReserved)

====
