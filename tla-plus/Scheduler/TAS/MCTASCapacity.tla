---- MODULE MCTASCapacity ----
EXTENDS TASCapacity

\* Charge the terminating Pods beyond the assigned count.
ChargeUncoveredSlots ==
    IF terminating > TargetAssignments THEN terminating - TargetAssignments ELSE 0

\* One terminating Pod remains after the next Workload gets its reservation.
NoAdmissionAfterPodExit == ~(nextReserved /\ terminating = 1)

====
