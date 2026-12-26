--------------------------- MODULE SchedulerPolicy --------------------------
EXTENDS Integers

\* Entries with lower borrowing height come first. At the same height,
\* higher priority comes first. The caller supplies the tie decision.
\* @code: pkg/scheduler.compareEntries
ClassicalEntryBefore(borrowA, priorityA, borrowB, priorityB, tieBefore) ==
    IF borrowA # borrowB THEN borrowA < borrowB
    ELSE IF priorityA # priorityB THEN priorityA > priorityB
    ELSE tieBefore

\* A candidate outside the preemptor's ClusterQueue must use borrowed
\* quota. The snapshot determines whether the preemptor has an advantage.
ClassicalCandidateClass(sameQueue, canReclaim, borrows(_), advantage(_), cq) ==
    IF sameQueue THEN "same"
    ELSE IF ~canReclaim \/ ~borrows(cq) THEN "none"
    ELSE IF advantage(cq) THEN "hierarchy"
    ELSE "priority"

\* Apply the quota and borrowing checks to one resource.
\* @code: pkg/scheduler/preemption.workloadQuotaFits
PreemptionQuotaFits(need, available, allowBorrowing, borrows) ==
    /\ allowBorrowing \/ ~borrows
    /\ need <= available

=============================================================================
