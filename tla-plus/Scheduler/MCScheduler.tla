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

\* A quota table with one resource "cpu": x[n][f] becomes x[n][f]["cpu"].
Cpu(x) == [n \in DOMAIN x |-> [f \in DOMAIN x[n] |-> "cpu" :> x[n][f]]]

\* Each Pod of each Workload of S requests 1 "cpu".
OneCpu(S) == [w \in S |-> "cpu" :> 1]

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
     resources      |-> {"cpu"},
     parent         |-> "cqA" :> "co" @@ "cqB" :> "co" @@ "co" :> NoParent,
     nominal        |-> Cpu("cqA" :> Both(1) @@ "cqB" :> Both(1) @@ "co" :> Both(0)),
     borrowingLimit |-> Cpu("cqA" :> ("f1" :> {1} @@ "f2" :> {})
                        @@ "cqB" :> ("f1" :> {} @@ "f2" :> {0})
                        @@ "co" :> Both({})),
     lendingLimit   |-> Cpu("cqA" :> Both({})
                        @@ "cqB" :> ("f1" :> {0} @@ "f2" :> {})
                        @@ "co" :> Both({})),
     queue          |-> "w1" :> "cqA" @@ "w2" :> "cqB" @@ "w3" :> "cqA",
     count          |-> "w1" :> 2 @@ "w2" :> 2 @@ "w3" :> 1,
     request        |-> OneCpu({"w1", "w2", "w3"}),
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
     resources      |-> {"cpu"},
     parent         |-> "cqA" :> "co" @@ "cqB" :> "co" @@ "cqC" :> "co" @@ "co" :> NoParent,
     nominal        |-> Cpu("cqA" :> ("f1" :> 2) @@ "cqB" :> ("f1" :> 1)
                        @@ "cqC" :> ("f1" :> 1) @@ "co" :> ("f1" :> 0)),
     borrowingLimit |-> Cpu("cqA" :> ("f1" :> {0}) @@ "cqB" :> ("f1" :> {})
                        @@ "cqC" :> ("f1" :> {}) @@ "co" :> ("f1" :> {})),
     lendingLimit   |-> Cpu([n \in {"cqA", "cqB", "cqC", "co"} |-> ("f1" :> {})]),
     queue          |-> "x" :> "cqA" @@ "e1" :> "cqA" @@ "e0" :> "cqB" @@ "e2" :> "cqC",
     count          |-> "x" :> 2 @@ "e1" :> 1 @@ "e0" :> 1 @@ "e2" :> 2,
     request        |-> OneCpu({"x", "e0", "e1", "e2"}),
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
     resources      |-> {"cpu"},
     parent         |-> "cqA" :> "sub" @@ "sub" :> "root" @@ "cqB" :> "root"
                        @@ "root" :> NoParent,
     nominal        |-> Cpu("cqA" :> ("f1" :> 1) @@ "cqB" :> ("f1" :> 1)
                        @@ "sub" :> ("f1" :> 0) @@ "root" :> ("f1" :> 1)),
     borrowingLimit |-> Cpu("cqA" :> ("f1" :> {}) @@ "cqB" :> ("f1" :> {})
                        @@ "sub" :> ("f1" :> {1}) @@ "root" :> ("f1" :> {})),
     lendingLimit   |-> Cpu("cqA" :> ("f1" :> {}) @@ "cqB" :> ("f1" :> {0})
                        @@ "sub" :> ("f1" :> {}) @@ "root" :> ("f1" :> {})),
     queue          |-> "w1" :> "cqA" @@ "w2" :> "cqB" @@ "w3" :> "cqA",
     count          |-> "w1" :> 2 @@ "w2" :> 1 @@ "w3" :> 1,
     request        |-> OneCpu({"w1", "w2", "w3"}),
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
     resources      |-> {"cpu"},
     parent         |-> "cqA" :> "co" @@ "cqB" :> "co" @@ "co" :> NoParent,
     nominal        |-> Cpu("cqA" :> ("f1" :> 1) @@ "cqB" :> ("f1" :> 1) @@ "co" :> ("f1" :> 0)),
     borrowingLimit |-> Cpu([n \in {"cqA", "cqB", "co"} |-> ("f1" :> {})]),
     lendingLimit   |-> Cpu([n \in {"cqA", "cqB", "co"} |-> ("f1" :> {})]),
     queue          |-> "w1" :> "cqA" @@ "w2" :> "cqA" @@ "w3" :> "cqB",
     count          |-> "w1" :> 1 @@ "w2" :> 2 @@ "w3" :> 2,
     request        |-> OneCpu({"w1", "w2", "w3"}),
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

\* Two resources: cpu and memory ("mem") in one resource group. Two
\* ClusterQueues cqA and cqB in the Cohort co, one flavor f1.
\*   - cqA: nominal 2 cpu and 2 mem. It preempts lower priorities in its
\*     queue, and it reclaims lower priorities in the Cohort.
\*   - cqB: nominal 1 cpu and 1 mem, no Workloads. It lends its quota.
\*   - w1 in cqA: 1 cpu and 2 mem for each Pod, count 1, priority 1.
\*   - w2 in cqA: 1 cpu and 1 mem for each Pod, count 2, minCount 1,
\*     priority 2.
\*   - w3 in cqA: 1 cpu and no mem, count 1, priority 0.
\* Memory is the scarce resource of w1, and cpu of w3. w2 can preempt w1
\* for memory while its cpu fits, and w3 is never a candidate for memory.
SetupRes ==
    [workloads      |-> {"w1", "w2", "w3"},
     maxCount       |-> 2,
     cqs            |-> {"cqA", "cqB"},
     cohorts        |-> {"co"},
     flavors        |-> <<"f1">>,
     resources      |-> {"cpu", "mem"},
     parent         |-> "cqA" :> "co" @@ "cqB" :> "co" @@ "co" :> NoParent,
     nominal        |-> "cqA" :> ("f1" :> ("cpu" :> 2 @@ "mem" :> 2))
                        @@ "cqB" :> ("f1" :> ("cpu" :> 1 @@ "mem" :> 1))
                        @@ "co" :> ("f1" :> ("cpu" :> 0 @@ "mem" :> 0)),
     borrowingLimit |-> [n \in {"cqA", "cqB", "co"} |-> ("f1" :> ("cpu" :> {} @@ "mem" :> {}))],
     lendingLimit   |-> [n \in {"cqA", "cqB", "co"} |-> ("f1" :> ("cpu" :> {} @@ "mem" :> {}))],
     queue          |-> [w \in {"w1", "w2", "w3"} |-> "cqA"],
     count          |-> "w1" :> 1 @@ "w2" :> 2 @@ "w3" :> 1,
     request        |-> "w1" :> ("cpu" :> 1 @@ "mem" :> 2)
                        @@ "w2" :> ("cpu" :> 1 @@ "mem" :> 1)
                        @@ "w3" :> ("cpu" :> 1 @@ "mem" :> 0),
     minCount       |-> "w1" :> 1 @@ "w2" :> 1 @@ "w3" :> 1,
     priority       |-> "w1" :> 1 @@ "w2" :> 2 @@ "w3" :> 0,
     rank           |-> "w1" :> 1 @@ "w2" :> 2 @@ "w3" :> 3,
     whenCanBorrow  |-> "cqA" :> "MayStopSearch" @@ "cqB" :> "MayStopSearch",
     whenCanPreempt |-> "cqA" :> "MayStopSearch" @@ "cqB" :> "MayStopSearch",
     withinCQ       |-> "cqA" :> "LowerPriority" @@ "cqB" :> "Never",
     reclaim        |-> "cqA" :> "LowerPriority" @@ "cqB" :> "Never",
     borrowWithin   |-> "cqA" :> FALSE @@ "cqB" :> FALSE,
     borrowThreshold |-> "cqA" :> {} @@ "cqB" :> {},
     scanState      |-> FALSE,
     evictions      |-> TRUE]

\* One ClusterQueue has one CPU per flavor. Both PodSets of "pair"
\* request one CPU. "single" can hold one flavor while "pair" waits.
SetupTwoPodSets ==
    [workloads       |-> {"pair", "single"},
     maxCount        |-> 2,
     cqs             |-> {"cq"},
     cohorts         |-> {},
     flavors         |-> <<"f1", "f2">>,
     resources       |-> {"cpu"},
     parent          |-> "cq" :> NoParent,
     nominal         |-> Cpu("cq" :> Both(1)),
     borrowingLimit  |-> Cpu("cq" :> Both({})),
     lendingLimit    |-> Cpu("cq" :> Both({})),
     queue           |-> [w \in {"pair", "single"} |-> "cq"],
     count           |-> "pair" :> 2 @@ "single" :> 1,
     minCount        |-> "pair" :> 2 @@ "single" :> 1,
     secondCount     |-> "pair" :> 1 @@ "single" :> 0,
     request         |-> OneCpu({"pair", "single"}),
     priority        |-> "pair" :> 0 @@ "single" :> 0,
     rank            |-> "pair" :> 1 @@ "single" :> 2,
     whenCanBorrow   |-> "cq" :> "MayStopSearch",
     whenCanPreempt  |-> "cq" :> "MayStopSearch",
     withinCQ        |-> "cq" :> "Never",
     reclaim         |-> "cq" :> "Never",
     borrowWithin    |-> "cq" :> FALSE,
     borrowThreshold |-> "cq" :> {},
     scanState       |-> FALSE,
     evictions       |-> FALSE]

\* SetupRes, and cqB has 2 cpu. Then w1 can fit its cpu with borrowing
\* while w2 (count 2) and w3 run, and only its memory needs preemption.
SetupResLend == [SetupRes EXCEPT !.nominal["cqB"]["f1"]["cpu"] = 2]

\* SetupRes with two Workloads, for the inductive check: w1 (memory is
\* its dominant resource) and w2 (minCount 1).
SetupResInd == [SetupRes EXCEPT !.workloads = {"w1", "w2"}]

-----------------------------------------------------------------------------
(* Overrides that turn the open findings off                               *)

\* Open finding S1 off: the fit check of an entry in the mode Fit does not
\* remove the targets of the earlier entries from the snapshot.
FitsRemovesIfPreempting(acc, e) ==
    TargetsToRemove(IF e.mode = FitM THEN {} ELSE acc.preempted, e.targets)

-----------------------------------------------------------------------------
(* Broken variants                                                         *)

\* The cycle does not book the usage of an entry in the snapshot, so the
\* later entries do not see it.
\* MCScheduler.broken-no-booking.cfg: CohortQuotaSafety must fail.
BookNothing(acc, e, q) == acc

\* The scheduler ignores the borrowingLimit.
\* MCScheduler.broken-borrowing-limit.cfg: BorrowingLimitSafety must fail.
NoBorrowingLimit(n, fr) == {}

\* The scheduler ignores the lendingLimit: a ClusterQueue lends all its
\* quota. MCScheduler.broken-lending-limit.cfg: LendingLimitSafety must
\* fail.
KeepsNothing(n, fr) == FALSE

\* The reducer goes down to 1 Pod, below the minCount.
\* MCScheduler.broken-below-mincount.cfg: GrantWithinBounds must fail.
ReduceFloorOne(w) == 1

\* The flavor assigner checks only the quota of "cpu", not of the other
\* resources. The cache still charges all the requests.
\* MCScheduler.broken-one-resource.cfg: CohortQuotaSafety must fail.
CheckedResCpu(w) == ReqRes(w) \cap {"cpu"}

\* IndInv without the lemma GrantWithinBounds (IndLemmas <- NoGrantLemma).
\* MCScheduler.broken-inductive-lemma.cfg: IndInv must fail.
NoGrantLemma == CacheCoversReservations

-----------------------------------------------------------------------------
(* Witnesses: each invariant is FALSE in a scenario that must be reachable *)

\* A ClusterQueue borrows: its usage is above its nominal quota.
NoBorrowing ==
    \A c \in CQs, fr \in FRs : CacheUsage[c][fr] <= NominalOf(c, fr)

\* A Workload gets a smaller count (partial admission).
NoPartialAdmission == \A w \in W : InCache(w) => grant[w] = CountOf(w)

\* Broken: the second PodSet sees the snapshot of the first PodSet.
IgnoreFirstPodSet(sn, a) == sn

\* Both PodSets get a reservation, each in a different flavor.
NoSplitPodSetReservation ==
    ~(reserved["pair"] /\ flavor["pair"] = <<"f1", "f2">>)

\* One PodSet fits, but the other PodSet has no quota left.
NoSecondPodSetBlocked ==
    ~(InCache("single") /\ Queued("pair") /\
      (\E a \in ScanFrom(Snap0, "pair", 1, Setup.flavors, 1, NoAsg("pair", 1)) :
          a.mode = FitM) /\
      (\A a \in Nominations("pair") : ~CanFit(a)))

\* A Workload gets the second flavor.
NoSecondFlavor == \A w \in W : flavor[w] # <<Setup.flavors[Len(Setup.flavors)]>>

\* The Job of a Workload with a partial admission runs.
NoPartialRun == ~\E w \in W : running[w] > 0 /\ admission[w] < CountOf(w)

\* A Cohort with a parent borrows from its parent.
NoCohortBorrowing ==
    \A k \in Cohorts, fr \in FRs :
        Parent(k) # NoParent => NodeUsage(CacheUsage, k, fr) <= SQ[k][fr]

\* The preemption oracle reclaims quota from another ClusterQueue, and a
\* target has the variant HierarchicalReclaim: the preemptor fits in its
\* own nominal quota (collectHierarchicalReclaimCQs).
NoHierarchyTarget ==
    ~\E w \in W :
        /\ Queued(w)
        /\ \E a \in Nominations(w) :
               /\ a.mode = ReclaimM
               /\ \E t \in a.targets, r \in ReqRes(w) :
                      Classic!Variant(OracleSearch(w, a.f, a.n, r), t, Snap0) = "Hierarchy"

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
    ~\E w \in W, f \in Flavors, t \in W, r \in Res :
        /\ Queued(w) /\ InCache(t) /\ flavor[t] = <<f>> /\ Req(w, r) > 0
        /\ QueueOf(t) # QueueOf(w) /\ Prio(t) < Prio(w)
        /\ Setup.borrowWithin[QueueOf(w)]
        /\ Classic!Variant(OracleSearch(w, f, CountOf(w), r), t, Snap0) = "ReclaimWithoutBorrowing"

\* The flavor of an entry with targets needs preemption for one resource,
\* and another resource fits without preemption: the worst resource
\* decides the mode of the flavor.
NoPreemptWhileOtherFits ==
    ~\E w \in W :
        /\ Queued(w)
        /\ \E a \in Nominations(w) :
               /\ a.targets # {}
               /\ \E r \in DOMAIN a.res : a.res[r].mode = FitM

\* The planner selects other targets than the oracle of a resource: the
\* search of the whole assignment must fit all the resources.
NoPlannerTargets ==
    ~\E w \in W :
        /\ Queued(w)
        /\ \E a \in Nominations(w) :
               /\ a.targets # {}
               /\ \E r \in DOMAIN a.res :
                      a.res[r].targets # {} /\ a.res[r].targets # a.targets

\* A Workload of the same ClusterQueue with a lower priority is not a
\* candidate, because it does not use the resource that needs preemption
\* (WorkloadUsesResources).
NoUnusedResourceSkip ==
    ~\E w \in W, t \in W :
        /\ Queued(w) /\ InCache(t)
        /\ QueueOf(t) = QueueOf(w) /\ Prio(t) < Prio(w)
        /\ \E a \in Nominations(w) :
               /\ a.mode = NoCandM /\ flavor[t] = <<a.f>>
               /\ \A r \in NeedRes(a) : Req(t, r) = 0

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
    /\ flavor    \in [W -> CacheFlavors]
    /\ IndLemmas
    /\ CohortQuotaSafety
    /\ evicted     \in [W -> BOOLEAN]
    /\ suspended   \in [W -> BOOLEAN]
    /\ jobDone     \in [W -> BOOLEAN]
    /\ running     \in [W -> 0..MaxCount]
    /\ parallelism \in [W -> 1..MaxCount]
    /\ IndInv

=============================================================================
