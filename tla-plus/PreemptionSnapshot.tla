------------------------ MODULE PreemptionSnapshot --------------------------
(* The target map used by the scheduler's fit check. A target maps to the *)
(* Pod count that it keeps. A count of zero means a full eviction.        *)

\* Treat every Workload in R as a full eviction.
Evictions(R) == [t \in R |-> 0]

\* Use the new target when both maps contain the same Workload.
\* @code: pkg/scheduler/preemption.PreemptedWorkloads.MergeWithTargets
\* @code: pkg/scheduler/preemption.PreemptedWorkloads.Insert
MergePreemptionTargets(earlier, new) ==
    [w \in DOMAIN earlier \cup DOMAIN new |->
        IF w \in DOMAIN new THEN new[w] ELSE earlier[w]]

\* The scheduler counts earlier targets as well as the new targets when
\* it simulates available quota. This also applies to an entry with no
\* targets of its own.
\* @code: pkg/scheduler.simulatePreemptions
FitPreemptionTargets(earlier, new) == MergePreemptionTargets(earlier, new)

=============================================================================
