---- MODULE ConcurrentAdmissionSiblings ----
EXTENDS Naturals, FiniteSets

\* CA4 and CA5 use two Variants of one Parent and distinct flavors.
\* Each Variant has quota available but needs its AdmissionCheck.

Variants == {"first", "second"}

VARIABLES
    \* A Variant can reserve quota, pass its check, be admitted, or be evicted.
    \* @writes: api kueue.x-k8s.io/Workload
    phase,
    \* The Variant whose admission the Parent copied.
    \* @writes: api kueue.x-k8s.io/Workload
    backing,
    \* The Variant that caused eviction of the Parent.
    \* @writes: none: Record the source of the Parent eviction for the check.
    evictedFor

vars == <<phase, backing, evictedFor>>

Init ==
    /\ phase = [v \in Variants |-> "pending"]
    /\ backing = "none"
    /\ evictedFor = "none"

AdmittedVariants == {v \in Variants : phase[v] = "admitted"}

\* A sibling with pending checks can hold quota without being Admitted.
\* @code: pkg/scheduler.Scheduler.findAdmittedSiblingMatching
\* @code: pkg/scheduler.Scheduler.admit
ReserveVariant(v) ==
    /\ phase[v] = "pending"
    /\ AdmittedVariants = {}
    /\ phase' = [phase EXCEPT ![v] = "reserved"]
    /\ UNCHANGED <<backing, evictedFor>>

\* @env: model: The AdmissionCheck controller reports Ready.
ReadyCheck(v) ==
    /\ phase[v] = "reserved"
    /\ phase' = [phase EXCEPT ![v] = "ready"]
    /\ UNCHANGED <<backing, evictedFor>>

CanAdmitVariant(v) == TRUE

\* The Workload reconciler checks the Variant's own reservation and check.
\* @code: pkg/controller/core.WorkloadReconciler.syncAdmittedCondition
AdmitVariant(v) ==
    /\ phase[v] = "ready"
    /\ CanAdmitVariant(v)
    /\ phase' = [phase EXCEPT ![v] = "admitted"]
    /\ UNCHANGED <<backing, evictedFor>>

\* These cases need a Parent with the first Variant's admission.
\* @code: pkg/controller/concurrentadmission.variantReconciler.syncAdmissionStatus
CopyFirstAdmission ==
    /\ phase["first"] = "admitted"
    /\ backing = "none"
    /\ backing' = "first"
    /\ UNCHANGED <<phase, evictedFor>>

\* The first Variant can lose its admission. The sibling can be evicted
\* with a reservation, before it ever becomes Admitted.
\* @code: pkg/workload.Evict
EvictVariant(v) ==
    /\ backing = "first"
    /\ phase[v] \in {"reserved", "ready", "admitted"}
    /\ phase' = [phase EXCEPT ![v] = "evicted"]
    /\ UNCHANGED <<backing, evictedFor>>

CanEvictParentFor(v) == backing # "none"

\* The eviction path checks the Parent reservation, even when the evicted
\* Variant has no connection to that reservation.
\* @code: pkg/controller/concurrentadmission.variantReconciler.syncVariantEvictionStatus
EvictParent(v) ==
    /\ phase[v] = "evicted"
    /\ evictedFor = "none"
    /\ CanEvictParentFor(v)
    /\ evictedFor' = v
    /\ UNCHANGED <<phase, backing>>

\* @env: model: Let the scheduler wait after a sibling becomes Admitted.
Wait == (AdmittedVariants # {} \/ evictedFor # "none") /\ UNCHANGED vars

Next ==
    \/ \E v \in Variants : ReserveVariant(v) \/ ReadyCheck(v) \/ AdmitVariant(v)
    \/ CopyFirstAdmission
    \/ \E v \in Variants : EvictVariant(v) \/ EvictParent(v)
    \/ Wait

\* Origin: KEP-8691 allows only one admitted Variant per Parent.
AtMostOneAdmittedVariant == Cardinality(AdmittedVariants) <= 1

\* Origin: the full model's NoNeedlessParentEviction rule.
NoNeedlessParentEviction == evictedFor # "none" => evictedFor = backing

====
