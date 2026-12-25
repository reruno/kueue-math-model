-------------------------- MODULE PreemptionTargets --------------------------
(***************************************************************************)
(* The target search of the classical preemption algorithm of Kueue        *)
(* (Preemptor.getTargets with classicalPreemptionStrategy and the cache    *)
(* candidate iterator, gate ClassicalPreemptionCandidateOrderCache, Beta,  *)
(* on). Two specs use it (rule 4): Preemption and Scheduler. Each spec     *)
(* instantiates this module with its own quota tree and snapshot:          *)
(*                                                                         *)
(*   Classic == INSTANCE PreemptionTargets WITH ...                        *)
(*                                                                         *)
(* This module has no step. A search p is a value of the spec: the         *)
(* Workload of the preemptor in Preemption, or a record with the Workload, *)
(* the flavor and the count in Scheduler (Preemptor(p) gives the           *)
(* Workload). A snapshot S is a value of the spec too. The spec gives the  *)
(* operators that read it. The variable env is the state that these        *)
(* operators read (for example the cache entries), because TLA+ allows     *)
(* only constant operators as parameters: each one gets env as its first   *)
(* argument.                                                               *)
(*                                                                         *)
(* The parts of the search:                                                *)
(*   1. Variant: the preemption variant of a candidate                     *)
(*      (classifyPreemptionVariant). It uses the class of the ClusterQueue *)
(*      of the candidate (Class): the same ClusterQueue, a ClusterQueue    *)
(*      with a hierarchical advantage, a ClusterQueue of the priority      *)
(*      class, or none. The spec computes the class from its quota tree,   *)
(*      as collectSameQueueCQ and collectHierarchicalReclaimCQs do.        *)
(*   2. Orders: every order that the cache iterator can give: the six      *)
(*      segments (the evicted Workloads first; the hierarchy, the priority *)
(*      and the same ClusterQueue), then the lower priority first. The     *)
(*      model has no reservation time and no UID, so every order of the    *)
(*      candidates with the same key is possible.                          *)
(*   3. Attempts: the attempts with and without borrowing.                 *)
(*   4. EvictionWalk: the valid candidates (Valid, advanceToEligible) in   *)
(*      the order, until the preemptor fits (QuotaFits,                    *)
(*      workloadQuotaFits).                                                *)
(*   5. FillBackFrom: from the second-to-last target down to the first,    *)
(*      put a target back if the preemptor still fits                      *)
(*      (fillBackWorkloads).                                               *)
(*                                                                         *)
(* The links to the Kueue code (@code fields) are on the operators of the  *)
(* specs that use this module: the lint does not allow fields in a module  *)
(* that another module instantiates.                                       *)
(*                                                                         *)
(* Kueue ref: kubernetes-sigs/kueue                                        *)
(*   e79c27d20973ccf21853e6f220e5789a8e42dab4 (main, 2026-12-23).          *)
(***************************************************************************)
EXTENDS Integers, FiniteSets, Sequences, KueueUtils

CONSTANTS
    Workloads,             \* The Workloads.
    Preemptor(_),          \* Preemptor(p): the Workload of the search p.
    CQOf(_),               \* CQOf(w): the ClusterQueue of the Workload w.
    RankOf(_),             \* RankOf(w): the queue order timestamp of w.
    WithinCQPolicyOf(_),   \* withinClusterQueue of a ClusterQueue: "Never",
                           \* "LowerPriority" or "LowerOrNewerEqualPriority".
    ReclaimPolicyOf(_),    \* reclaimWithinCohort of a ClusterQueue: "Never",
                           \* "LowerPriority" or "Any".
    BorrowPolicyOf(_),     \* borrowWithinCohort.policy of a ClusterQueue:
                           \* "Never" or "LowerPriority".
    BorrowThresholdOf(_),  \* borrowWithinCohort.maxPriorityThreshold of a
                           \* ClusterQueue: {} if not set, else {k}.
    PrioOf(_, _),          \* PrioOf(env, w): the effective priority of w.
    IsEvicted(_, _),       \* IsEvicted(env, w): w has Evicted=True.
    InSnap(_, _, _, _),    \* InSnap(env, p, t, S): the Workload t is in the
                           \* snapshot S, and it uses the resources that need
                           \* preemption for p (WorkloadUsesResources).
    Class(_, _, _, _),     \* Class(env, p, t, S0): the class of the
                           \* ClusterQueue of t in the snapshot S0 at the
                           \* start of the search: "same", "hierarchy",
                           \* "priority" or "none".
    BucketValid(_, _, _, _, _), \* BucketValid(env, p, t, S0, S): for t of
                           \* another ClusterQueue, its ClusterQueue and each
                           \* Cohort between it and the lowest common
                           \* ancestor still use more than their quota in
                           \* the snapshot S.
    QuotaFits(_, _, _, _), \* QuotaFits(env, p, S, b): the preemptor fits in
                           \* S; b = FALSE also needs the fit without
                           \* borrowing.
    Without(_, _, _),      \* Without(env, S, R): the snapshot S without the
                           \* Workloads of the set R.
    UnderNominal(_, _, _)  \* UnderNominal(env, p, S0): the ClusterQueue of
                           \* the preemptor uses less than its nominal quota
                           \* of the resources that need preemption.

VARIABLE
    env                    \* The state that the operators above read.

Prio(w)    == PrioOf(env, w)
Evicted(w) == IsEvicted(env, w)

-----------------------------------------------------------------------------
(* The variant of a candidate                                              *)

\* The candidate t passes the preemption policy pol for the preemptor w
\* (policy.SatisfiesPreemptionPolicy).
SatisfiesPolicy(w, t, pol) ==
    CASE pol = "LowerPriority"             -> Prio(t) < Prio(w)
      [] pol = "LowerOrNewerEqualPriority" ->
             \/ Prio(t) < Prio(w)
             \/ Prio(t) = Prio(w) /\ RankOf(w) < RankOf(t)
      [] pol = "Any"                       -> TRUE
      [] OTHER                             -> FALSE

\* The candidate priority is not below the threshold of borrowWithinCohort
\* (classical.isAboveBorrowingThreshold). Without a threshold, only a
\* candidate with the same or a higher priority is above it.
AboveBorrowingThreshold(t, w) ==
    \/ Prio(t) >= Prio(w)
    \/ \E k \in BorrowThresholdOf(CQOf(w)) : Prio(t) > k

\* The variant of the candidate t for the search p: "WithinCQ",
\* "Hierarchy", "ReclaimWithoutBorrowing", "ReclaimWhileBorrowing" or
\* "Never" (classical.classifyPreemptionVariant).
Variant(p, t, S0) ==
    LET w   == Preemptor(p)
        c   == CQOf(w)
        cl  == Class(env, p, t, S0)
        pol == IF CQOf(t) = c THEN WithinCQPolicyOf(c) ELSE ReclaimPolicyOf(c)
    IN  IF cl = "none" \/ ~SatisfiesPolicy(w, t, pol) THEN "Never"
        ELSE IF CQOf(t) = c THEN "WithinCQ"
        ELSE IF cl = "hierarchy" THEN "Hierarchy"
        ELSE IF BorrowPolicyOf(c) = "Never" \/ AboveBorrowingThreshold(t, w)
        THEN "ReclaimWithoutBorrowing"
        ELSE "ReclaimWhileBorrowing"

\* The candidates of p: the Workloads of the snapshot (also the evicted
\* ones that keep their quota) whose variant is not "Never".
Candidates(p, S0) ==
    {t \in Workloads :
        /\ t # Preemptor(p) /\ InSnap(env, p, t, S0)
        /\ Variant(p, t, S0) # "Never"}

-----------------------------------------------------------------------------
(* The candidate order of the cache iterator                               *)
(* (classical.newCacheCandidateIterator, policy.CandidatesOrdering)        *)

\* The sort key of a candidate: the segment (the evicted Workloads first;
\* then the hierarchy class, the priority class and the same ClusterQueue),
\* then the lower priority first.
SortKey(p, t, S0) ==
    LET cl == Class(env, p, t, S0)
        g  == IF cl = "hierarchy" THEN 1 ELSE IF cl = "same" THEN 3 ELSE 2
    IN  <<IF Evicted(t) THEN g ELSE g + 3, Prio(t)>>

KeyLeq(a, b) == a[1] < b[1] \/ (a[1] = b[1] /\ a[2] <= b[2])

\* The orders in which the iterator can give the candidates of p.
Orders(p, S0) ==
    LET C == Candidates(p, S0) IN
    {s \in Perms(C) :
        \A i \in 1..(Len(s) - 1) : KeyLeq(SortKey(p, s[i], S0), SortKey(p, s[i + 1], S0))}

-----------------------------------------------------------------------------
(* The attempts and the walk                                               *)

\* The attempts of the strategy: allowBorrowing TRUE, FALSE, or both in an
\* order (classicalPreemptionStrategy).
Attempts(p, S0) ==
    LET C       == Candidates(p, S0)
        c       == CQOf(Preemptor(p))
        noOther == \A t \in C : CQOf(t) = c
        noHier  == \A t \in C : Variant(p, t, S0) # "Hierarchy"
    IN  IF noOther THEN <<TRUE>>
        ELSE IF BorrowPolicyOf(c) = "Never" /\ noHier /\ UnderNominal(env, p, S0)
             THEN <<FALSE, TRUE>>
             ELSE <<TRUE, FALSE>>

\* The iterator gives the candidate t in the attempt b, in the current
\* snapshot S: a candidate of the same ClusterQueue always; a candidate of
\* another ClusterQueue only while its bucket is valid (BucketValid), and
\* a ReclaimWithoutBorrowing candidate only if the attempt does not allow
\* borrowing (cacheCandidateIterator.advanceToEligible).
Valid(p, t, b, S0, S) ==
    \/ CQOf(t) = CQOf(Preemptor(p))
    \/ /\ ~(b /\ Variant(p, t, S0) = "ReclaimWithoutBorrowing")
       /\ BucketValid(env, p, t, S0, S)

\* p fits in S0 without the Workloads of R.
FitsWithout(p, S0, R, b) == QuotaFits(env, p, Without(env, S0, R), b)

RECURSIVE FillBackFrom(_, _, _, _, _, _)
\* The fill-back: from the second-to-last target down to the first, put a
\* target back if p still fits without its eviction. R is the target set
\* so far (fillBackWorkloads).
FillBackFrom(p, b, S0, tg, k, R) ==
    IF k < 1 THEN R
    ELSE IF FitsWithout(p, S0, R \ {tg[k]}, b)
         THEN FillBackFrom(p, b, S0, tg, k - 1, R \ {tg[k]})
         ELSE FillBackFrom(p, b, S0, tg, k - 1, R)

RECURSIVE EvictionWalk(_, _, _, _, _, _)
\* The walk of the search without partial preemption: take the valid
\* candidates of the order s from position i, until p fits. tg: the
\* candidates taken so far. The result is the walked candidates when p
\* fits, or <<>> if p never fits. p does not fit in S0, so a walk that
\* fits takes at least one candidate (PreemptionStrategy.searchTargets).
EvictionWalk(p, s, b, S0, i, tg) ==
    IF i > Len(s) THEN <<>>
    ELSE IF ~Valid(p, s[i], b, S0, Without(env, S0, Range(tg)))
         THEN EvictionWalk(p, s, b, S0, i + 1, tg)
         ELSE LET tg2 == Append(tg, s[i]) IN
              IF FitsWithout(p, S0, Range(tg2), b) THEN tg2
              ELSE EvictionWalk(p, s, b, S0, i + 1, tg2)

\* The targets of the walk after the fill-back; {} if p never fits.
EvictionTargets(p, b, S0, walked) ==
    IF walked = <<>> THEN {}
    ELSE FillBackFrom(p, b, S0, walked, Len(walked) - 1, Range(walked))

RECURSIVE SearchFrom(_, _, _, _, _)
\* The attempts from the position i: the first attempt that finds targets
\* wins (Preemptor.getTargets).
SearchFrom(p, s, S0, bs, i) ==
    IF i > Len(bs) THEN {}
    ELSE LET T == EvictionTargets(p, bs[i], S0, EvictionWalk(p, s, bs[i], S0, 1, <<>>))
         IN  IF T # {} THEN T ELSE SearchFrom(p, s, S0, bs, i + 1)

\* The target sets of the classical search without partial preemption, one
\* for each order of the candidates; {} in the set means no targets.
TargetSets(p, S0) == {SearchFrom(p, s, S0, Attempts(p, S0), 1) : s \in Orders(p, S0)}

=============================================================================
