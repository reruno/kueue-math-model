---- MODULE TASCapacity ----
EXTENDS Naturals

\* T3 uses two three-slot nodes in one required rack. Two unrelated Pods
\* occupy the other node. The target still holds two terminating Pods.
\* After quota release, neither node fits both new Pods on its own.

CONSTANTS
    \* Target node Pod slots and demand from the next Workload.
    NodeCap, NextRequest

VARIABLES
    \* The first Workload releases its old reservation and reserves again.
    \* @writes: api kueue.x-k8s.io/Workload
    reservation, nextReserved,
    \* The terminating Pods still bound on the target node.
    \* @writes: api core/Pod
    terminating

vars == <<reservation, nextReserved, terminating>>

Init ==
    /\ reservation = "old"
    /\ nextReserved = FALSE
    /\ terminating = 2

\* The next reservation places one Pod on each node.
TargetAssignments == CASE reservation = "old" -> 2
                       [] reservation = "new" -> 1
                       [] OTHER -> 0

\* The owner and hostname match. The cache considers every matching Pod
\* covered even though the new assignment uses only one slot.
\* @code: pkg/cache/scheduler.tasReservation.covers
\* @code: pkg/cache/scheduler.nonTasUsageCache.markResidualTASPod
ResidualCharge == IF TargetAssignments = 0 THEN terminating ELSE 0

\* @code: pkg/workload.ReleaseQuotaAfterEviction
ReleaseOldQuota ==
    /\ reservation = "old"
    /\ reservation' = "released"
    /\ UNCHANGED <<nextReserved, terminating>>

\* Fix the split assignment. Each node has one free slot in this state.
\* @code: pkg/scheduler.Scheduler.patchWorkloadAdmission
\* @code: pkg/cache/scheduler.TASFlavorSnapshot.FindTopologyAssignmentsForFlavor
ReadmitFirstWorkload ==
    /\ reservation = "released"
    /\ terminating = 2
    /\ reservation' = "new"
    /\ UNCHANGED <<nextReserved, terminating>>

\* @env: kubernetes: One terminating Pod on the target node leaves.
RemoveTerminatingPod ==
    /\ reservation = "new"
    /\ terminating > 0
    /\ terminating' = terminating - 1
    /\ UNCHANGED <<reservation, nextReserved>>

\* The other node has no free slot after the readmission.
\* @code: pkg/cache/scheduler.TASFlavorSnapshot.Fits
\* @code: pkg/scheduler.Scheduler.patchWorkloadAdmission
ReserveNextWorkload ==
    /\ reservation = "new"
    /\ ~nextReserved
    /\ TargetAssignments + ResidualCharge + NextRequest <= NodeCap
    /\ nextReserved' = TRUE
    /\ UNCHANGED <<reservation, terminating>>

\* @env: model: End after the next reservation.
FinishScenario == nextReserved /\ UNCHANGED vars

Next ==
    \/ ReleaseOldQuota
    \/ ReadmitFirstWorkload
    \/ RemoveTerminatingPod
    \/ ReserveNextWorkload
    \/ FinishScenario

\* Origin: the legacy TAS rule for physical node capacity.
PhysicalCharge ==
    IF terminating > TargetAssignments THEN terminating ELSE TargetAssignments

NodeCapacitySafety ==
    PhysicalCharge + (IF nextReserved THEN NextRequest ELSE 0) <= NodeCap

====
