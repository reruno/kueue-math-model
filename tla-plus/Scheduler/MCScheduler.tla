---------------------------- MODULE MCScheduler ----------------------------
(***************************************************************************)
(* Model checking for Scheduler. This module holds only what TLC needs:    *)
(* the setups of the cluster, the broken variants, the witnesses and the   *)
(* start states of the inductive check.                                    *)
(***************************************************************************)
EXTENDS Scheduler, TLC

-----------------------------------------------------------------------------
(* Setups. A .cfg file has no records, so each configuration sets the      *)
(* constant Setup with an override (Setup <- <name>).                      *)

\* The same value for each flavor f1 and f2.
Both(x) == "f1" :> x @@ "f2" :> x

\* Two ClusterQueues cqA and cqB in the Cohort co, two flavors f1 and f2,
\* three Workloads. The total quota is 4.
\*   - cqA: nominal 1 of f1 and 1 of f2. It can borrow at most 1 of f1. It
\*     preempts lower priorities in its queue, and it reclaims any
\*     borrowed quota. It stops the scan at the first flavor that fits,
\*     also with borrowing, and tries the next flavor when it must preempt.
\*   - cqB: nominal 1 of f1 and 1 of f2. It lends nothing of f1
\*     (lendingLimit 0), and it cannot borrow f2 (borrowingLimit 0). It
\*     tries the next flavor when it must borrow, and it preempts lower
\*     priorities in the Cohort while it borrows.
\*   - w1 in cqA: count 2, minCount 1, priority 1.
\*   - w2 in cqB: count 2, no minCount, priority 1.
\*   - w3 in cqA: count 1, priority 0.
SetupFlat ==
    [workloads      |-> {"w1", "w2", "w3"},
     maxCount       |-> 2,
     cqs            |-> {"cqA", "cqB"},
     cohorts        |-> {"co"},
     flavors        |-> <<"f1", "f2">>,
     parent         |-> "cqA" :> "co" @@ "cqB" :> "co" @@ "co" :> NoParent,
     nominal        |-> "cqA" :> Both(1) @@ "cqB" :> Both(1) @@ "co" :> Both(0),
     borrowingLimit |-> "cqA" :> ("f1" :> {1} @@ "f2" :> {})
                        @@ "cqB" :> ("f1" :> {} @@ "f2" :> {0})
                        @@ "co" :> Both({}),
     lendingLimit   |-> "cqA" :> Both({})
                        @@ "cqB" :> ("f1" :> {0} @@ "f2" :> {})
                        @@ "co" :> Both({}),
     queue          |-> "w1" :> "cqA" @@ "w2" :> "cqB" @@ "w3" :> "cqA",
     count          |-> "w1" :> 2 @@ "w2" :> 2 @@ "w3" :> 1,
     minCount       |-> "w1" :> 1 @@ "w2" :> 2 @@ "w3" :> 1,
     priority       |-> "w1" :> 1 @@ "w2" :> 1 @@ "w3" :> 0,
     rank           |-> "w1" :> 1 @@ "w2" :> 2 @@ "w3" :> 3,
     whenCanBorrow  |-> "cqA" :> "MayStopSearch" @@ "cqB" :> "TryNextFlavor",
     whenCanPreempt |-> "cqA" :> "TryNextFlavor" @@ "cqB" :> "MayStopSearch",
     withinCQ       |-> "cqA" :> "LowerPriority" @@ "cqB" :> "Never",
     reclaim        |-> "cqA" :> "Any" @@ "cqB" :> "LowerPriority",
     borrowWithin   |-> "cqA" :> FALSE @@ "cqB" :> TRUE,
     borrowThreshold |-> "cqA" :> {} @@ "cqB" :> {},
     scanState      |-> TRUE,
     evictions      |-> TRUE]

\* SetupFlat without evictions: the components keep working, so every
\* Workload finishes (MCScheduler.progress.cfg).
SetupProgress == [SetupFlat EXCEPT !.evictions = FALSE]

\* SetupFlat with two Workloads, for the inductive check: w1 (minCount 1)
\* in cqA and w2 in cqB.
SetupInd == [SetupFlat EXCEPT !.workloads = {"w1", "w2"}]

\* Three ClusterQueues in the Cohort co, one flavor f1, four Workloads. The
\* total quota is 4.
\*   - cqA: nominal 2, borrowingLimit 0. It preempts lower priorities in
\*     its queue (withinClusterQueue: LowerPriority).
\*   - cqB and cqC: nominal 1, no preemption.
\*   - x in cqA: count 2, priority 0. e1 in cqA: count 1, priority 2.
\*   - e0 in cqB: count 1, priority 1. e2 in cqC: count 2, priority 1.
\* After x is admitted, a cycle with the heads e1, e0 and e2 can admit e0
\* and e2 while x still holds its quota (open finding S1).
SetupThree ==
    [workloads      |-> {"x", "e0", "e1", "e2"},
     maxCount       |-> 2,
     cqs            |-> {"cqA", "cqB", "cqC"},
     cohorts        |-> {"co"},
     flavors        |-> <<"f1">>,
     parent         |-> "cqA" :> "co" @@ "cqB" :> "co" @@ "cqC" :> "co" @@ "co" :> NoParent,
     nominal        |-> "cqA" :> ("f1" :> 2) @@ "cqB" :> ("f1" :> 1)
                        @@ "cqC" :> ("f1" :> 1) @@ "co" :> ("f1" :> 0),
     borrowingLimit |-> "cqA" :> ("f1" :> {0}) @@ "cqB" :> ("f1" :> {})
                        @@ "cqC" :> ("f1" :> {}) @@ "co" :> ("f1" :> {}),
     lendingLimit   |-> [n \in {"cqA", "cqB", "cqC", "co"} |-> ("f1" :> {})],
     queue          |-> "x" :> "cqA" @@ "e1" :> "cqA" @@ "e0" :> "cqB" @@ "e2" :> "cqC",
     count          |-> "x" :> 2 @@ "e1" :> 1 @@ "e0" :> 1 @@ "e2" :> 2,
     minCount       |-> "x" :> 2 @@ "e1" :> 1 @@ "e0" :> 1 @@ "e2" :> 2,
     priority       |-> "x" :> 0 @@ "e1" :> 2 @@ "e0" :> 1 @@ "e2" :> 1,
     rank           |-> "x" :> 1 @@ "e0" :> 2 @@ "e1" :> 3 @@ "e2" :> 4,
     whenCanBorrow  |-> [c \in {"cqA", "cqB", "cqC"} |-> "MayStopSearch"],
     whenCanPreempt |-> [c \in {"cqA", "cqB", "cqC"} |-> "MayStopSearch"],
     withinCQ       |-> "cqA" :> "LowerPriority" @@ "cqB" :> "Never" @@ "cqC" :> "Never",
     reclaim        |-> [c \in {"cqA", "cqB", "cqC"} |-> "Never"],
     borrowWithin   |-> [c \in {"cqA", "cqB", "cqC"} |-> FALSE],
     borrowThreshold |-> [c \in {"cqA", "cqB", "cqC"} |-> {}],
     scanState      |-> FALSE,
     evictions      |-> TRUE]

\* A hierarchical Cohort: cqA is in the Cohort sub, and sub and cqB are in
\* the Cohort root. One flavor f1. The total quota is 3.
\*   - cqA: nominal 1. It preempts lower priorities in its queue, and it
\*     reclaims any borrowed quota.
\*   - sub: no nominal quota. It can borrow at most 1 from root.
\*   - cqB: nominal 1, and it lends nothing (lendingLimit 0).
\*   - root: nominal 1 (the quota of the Cohort itself).
\*   - w1 in cqA: count 2, minCount 1, priority 1. w2 in cqB: count 1,
\*     priority 0. w3 in cqA: count 1, priority 0.
SetupTree ==
    [workloads      |-> {"w1", "w2", "w3"},
     maxCount       |-> 2,
     cqs            |-> {"cqA", "cqB"},
     cohorts        |-> {"sub", "root"},
     flavors        |-> <<"f1">>,
     parent         |-> "cqA" :> "sub" @@ "sub" :> "root" @@ "cqB" :> "root"
                        @@ "root" :> NoParent,
     nominal        |-> "cqA" :> ("f1" :> 1) @@ "cqB" :> ("f1" :> 1)
                        @@ "sub" :> ("f1" :> 0) @@ "root" :> ("f1" :> 1),
     borrowingLimit |-> "cqA" :> ("f1" :> {}) @@ "cqB" :> ("f1" :> {})
                        @@ "sub" :> ("f1" :> {1}) @@ "root" :> ("f1" :> {}),
     lendingLimit   |-> "cqA" :> ("f1" :> {}) @@ "cqB" :> ("f1" :> {0})
                        @@ "sub" :> ("f1" :> {}) @@ "root" :> ("f1" :> {}),
     queue          |-> "w1" :> "cqA" @@ "w2" :> "cqB" @@ "w3" :> "cqA",
     count          |-> "w1" :> 2 @@ "w2" :> 1 @@ "w3" :> 1,
     minCount       |-> "w1" :> 1 @@ "w2" :> 1 @@ "w3" :> 1,
     priority       |-> "w1" :> 1 @@ "w2" :> 0 @@ "w3" :> 0,
     rank           |-> "w1" :> 1 @@ "w2" :> 2 @@ "w3" :> 3,
     whenCanBorrow  |-> "cqA" :> "MayStopSearch" @@ "cqB" :> "MayStopSearch",
     whenCanPreempt |-> "cqA" :> "MayStopSearch" @@ "cqB" :> "MayStopSearch",
     withinCQ       |-> "cqA" :> "LowerPriority" @@ "cqB" :> "Never",
     reclaim        |-> "cqA" :> "Any" @@ "cqB" :> "LowerPriority",
     borrowWithin   |-> "cqA" :> FALSE @@ "cqB" :> FALSE,
     borrowThreshold |-> "cqA" :> {} @@ "cqB" :> {},
     scanState      |-> FALSE,
     evictions      |-> TRUE]

\* The preemption policies of the real API values: two ClusterQueues cqA
\* and cqB in the Cohort co, one flavor f1, nominal 1 each. The total
\* quota is 2.
\*   - cqA: withinClusterQueue LowerOrNewerEqualPriority, no reclaim.
\*   - cqB: no preemption in its queue; reclaimWithinCohort LowerPriority,
\*     borrowWithinCohort LowerPriority with maxPriorityThreshold 0.
\*   - w1 in cqA: count 1, priority 1, the oldest. w2 in cqA: count 2,
\*     priority 1. w3 in cqB: count 2, priority 2.
\* w1 can preempt w2 (the same priority, newer). w3 must borrow, and the
\* threshold keeps w2 (priority 1 > 0) out of ReclaimWhileBorrowing.
SetupPolicies ==
    [workloads      |-> {"w1", "w2", "w3"},
     maxCount       |-> 2,
     cqs            |-> {"cqA", "cqB"},
     cohorts        |-> {"co"},
     flavors        |-> <<"f1">>,
     parent         |-> "cqA" :> "co" @@ "cqB" :> "co" @@ "co" :> NoParent,
     nominal        |-> "cqA" :> ("f1" :> 1) @@ "cqB" :> ("f1" :> 1) @@ "co" :> ("f1" :> 0),
     borrowingLimit |-> [n \in {"cqA", "cqB", "co"} |-> ("f1" :> {})],
     lendingLimit   |-> [n \in {"cqA", "cqB", "co"} |-> ("f1" :> {})],
     queue          |-> "w1" :> "cqA" @@ "w2" :> "cqA" @@ "w3" :> "cqB",
     count          |-> "w1" :> 1 @@ "w2" :> 2 @@ "w3" :> 2,
     minCount       |-> "w1" :> 1 @@ "w2" :> 2 @@ "w3" :> 2,
     priority       |-> "w1" :> 1 @@ "w2" :> 1 @@ "w3" :> 2,
     rank           |-> "w1" :> 1 @@ "w2" :> 2 @@ "w3" :> 3,
     whenCanBorrow  |-> "cqA" :> "MayStopSearch" @@ "cqB" :> "MayStopSearch",
     whenCanPreempt |-> "cqA" :> "MayStopSearch" @@ "cqB" :> "MayStopSearch",
     withinCQ       |-> "cqA" :> "LowerOrNewerEqualPriority" @@ "cqB" :> "Never",
     reclaim        |-> "cqA" :> "Never" @@ "cqB" :> "LowerPriority",
     borrowWithin   |-> "cqA" :> FALSE @@ "cqB" :> TRUE,
     borrowThreshold |-> "cqA" :> {} @@ "cqB" :> {0},
     scanState      |-> FALSE,
     evictions      |-> TRUE]

-----------------------------------------------------------------------------
(* Overrides that turn the open findings off                               *)

\* Open finding S1 off: the fit check of an entry in the mode Fit does not
\* remove the targets of the earlier entries from the snapshot.
FitsRemovesIfPreempting(acc, e) ==
    IF e.mode = FitM THEN e.targets ELSE acc.preempted \cup e.targets

-----------------------------------------------------------------------------
(* Broken variants                                                         *)

\* The cycle does not book the usage of an entry in the snapshot, so the
\* later entries do not see it.
\* MCScheduler.broken-no-booking.cfg: CohortQuotaSafety must fail.
BookNothing(acc, e, q) == acc

\* The scheduler ignores the borrowingLimit.
\* MCScheduler.broken-borrowing-limit.cfg: BorrowingLimitSafety must fail.
NoBorrowingLimit(n, f) == {}

\* The scheduler ignores the lendingLimit: a ClusterQueue lends all its
\* quota. MCScheduler.broken-lending-limit.cfg: LendingLimitSafety must
\* fail.
KeepsNothing(n, f) == FALSE

\* The reducer goes down to 1 Pod, below the minCount.
\* MCScheduler.broken-below-mincount.cfg: GrantWithinBounds must fail.
ReduceFloorOne(w) == 1

\* IndInv without the lemma GrantWithinBounds (IndLemmas <- NoGrantLemma).
\* MCScheduler.broken-inductive-lemma.cfg: IndInv must fail.
NoGrantLemma == CacheCoversReservations

-----------------------------------------------------------------------------
(* Witnesses: each invariant is FALSE in a scenario that must be reachable *)

\* A ClusterQueue borrows: its usage is above its nominal quota.
NoBorrowing ==
    \A c \in CQs, f \in Flavors : CacheUsage[c][f] <= Setup.nominal[c][f]

\* A Workload gets a smaller count (partial admission).
NoPartialAdmission == \A w \in W : InCache(w) => grant[w] = CountOf(w)

\* A Workload gets the second flavor.
NoSecondFlavor == \A w \in W : flavor[w] # Setup.flavors[Len(Setup.flavors)]

\* The Job of a Workload with a partial admission runs.
NoPartialRun == ~\E w \in W : running[w] > 0 /\ admission[w] < CountOf(w)

\* A Cohort with a parent borrows from its parent.
NoCohortBorrowing ==
    \A k \in Cohorts, f \in Flavors :
        Parent(k) # NoParent => NodeUsage(CacheUsage, k, f) <= SQ[k][f]

\* The preemption oracle reclaims quota from another ClusterQueue, and a
\* target has the variant HierarchicalReclaim: the preemptor fits in its
\* own nominal quota (collectHierarchicalReclaimCQs).
NoHierarchyTarget ==
    ~\E w \in W :
        /\ Queued(w)
        /\ \E a \in Nominations(w) :
               /\ a.mode = ReclaimM
               /\ \E t \in a.targets :
                      Classic!Variant([w |-> w, f |-> a.f, n |-> a.n], t, Snap0) = "Hierarchy"

\* One cycle admits two Workloads. It is an action property.
NoTwoAdmissionsInOneCycle ==
    [][Cardinality({w \in W : grant[w] = 0 /\ grant'[w] > 0}) <= 1]_vars

\* The oracle selects a target of the same ClusterQueue with the same
\* priority: the policy LowerOrNewerEqualPriority, and the target is newer
\* than the preemptor.
NoNewerEqualTarget ==
    ~\E w \in W :
        /\ Queued(w)
        /\ \E a \in Nominations(w) :
               \E t \in a.targets : QueueOf(t) = QueueOf(w) /\ Prio(t) = Prio(w)

\* A candidate of another ClusterQueue with a lower priority than the
\* preemptor is ReclaimWithoutBorrowing only because of the
\* maxPriorityThreshold of borrowWithinCohort: the preemptor must borrow,
\* and its ClusterQueue allows the preemption while it borrows.
NoThresholdBlock ==
    ~\E w \in W, f \in Flavors, t \in W :
        /\ Queued(w) /\ InCache(t) /\ flavor[t] = f
        /\ QueueOf(t) # QueueOf(w) /\ Prio(t) < Prio(w)
        /\ Setup.borrowWithin[QueueOf(w)]
        /\ Classic!Variant([w |-> w, f |-> f, n |-> CountOf(w)], t, Snap0) = "ReclaimWithoutBorrowing"

-----------------------------------------------------------------------------
(* Inductive check *)

\* All states that satisfy IndInv. The conjuncts before IndInv follow from
\* IndInv. They come first, so that TLC does not enumerate all typed
\* states.
IndInit ==
    /\ reserved  \in [W -> BOOLEAN]
    /\ finished  \in [W -> BOOLEAN]
    /\ admission \in [W -> 0..MaxCount]
    /\ \A w \in W : (reserved[w] <=> admission[w] # 0)
                   /\ (reserved[w] => admission[w] \in MinCountOf(w)..CountOf(w))
    /\ grant     \in [W -> 0..MaxCount]
    /\ flavor    \in [W -> Flavors \cup {NoFlavor}]
    /\ IndLemmas
    /\ CohortQuotaSafety
    /\ evicted     \in [W -> BOOLEAN]
    /\ suspended   \in [W -> BOOLEAN]
    /\ jobDone     \in [W -> BOOLEAN]
    /\ running     \in [W -> 0..MaxCount]
    /\ parallelism \in [W -> 1..MaxCount]
    /\ IndInv

=============================================================================
