---- MODULE TASSpreading ----
EXTENDS Naturals

\* Two Workloads from one group request one Pod in a rack with a required
\* spreading rule. The scheduler sees the first reservation in a snapshot
\* before placing the second. Both racks have room for two Pods.

CONSTANTS
    \* The alpha gate and the exact share as a fraction.
    SpreadEnabled, SpreadNum, SpreadDen,
    \* Two racks at the same topology level.
    Racks

VARIABLES
    \* The first placement is visible when the second Workload is placed.
    \* @writes: api kueue.x-k8s.io/Workload
    firstRack, secondRack

vars == <<firstRack, secondRack>>

Init == firstRack = "none" /\ secondRack = "none"

\* When one Workload counts, the selected rack or its sibling has count 1.
\* @code: pkg/util/tas.SpreadingRule.ExceedsShare
RackShareAllows(rack) ==
    \/ firstRack = "none"
    \/ (IF rack = firstRack THEN SpreadDen ELSE 0) <= SpreadNum

\* @code: pkg/cache/scheduler.TASFlavorSnapshot.bannedBySpreading
CanPlace(rack) == ~SpreadEnabled \/ RackShareAllows(rack)

\* @code: pkg/scheduler/flavorassigner.FlavorAssigner.AssignTopology
PlaceFirst ==
    /\ firstRack = "none"
    /\ firstRack' \in {rack \in Racks : CanPlace(rack)}
    /\ UNCHANGED secondRack

\* @code: pkg/scheduler/flavorassigner.FlavorAssigner.AssignTopology
PlaceSecond ==
    /\ firstRack # "none"
    /\ secondRack = "none"
    /\ secondRack' \in {rack \in Racks : CanPlace(rack)}
    /\ UNCHANGED firstRack

\* @env: model: End after both Workloads have placements.
FinishScenario == secondRack # "none" /\ UNCHANGED vars

Next == PlaceFirst \/ PlaceSecond \/ FinishScenario

\* Origin: the required share in KEP-13746.
RequiredSpreadingKept ==
    SpreadEnabled /\ secondRack # "none" => RackShareAllows(secondRack)

====
