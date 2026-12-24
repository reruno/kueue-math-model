---------------------------- MODULE MCPreemption ----------------------------
(***************************************************************************)
(* Model checking for Preemption. This module holds only what TLC needs.   *)
(*                                                                         *)
(* - Bounds: the ClusterQueues, priorities and creation order of the       *)
(*   Workloads. The configurations name the Workloads and the              *)
(*   ClusterQueues with strings, so that this module can map them.         *)
(* - Broken variants: a MCPreemption.broken-<name>.cfg replaces one        *)
(*   operator of Preemption with a variant (Op <- BrokenOp). TLC must find *)
(*   a violation.                                                          *)
(* - Witnesses: a MCPreemption.witness-<name>.cfg checks a property that   *)
(*   says "this scenario never happens". TLC must find a violation.        *)
(* - IndInit: the start states of the inductive check.                     *)
(***************************************************************************)
EXTENDS Preemption

-----------------------------------------------------------------------------
(* Bounds *)

\* The priority of a Workload: its number ("w1" has priority 1).
PrioByName(w) == CASE w = "w1" -> 1 [] w = "w2" -> 2 [] w = "w3" -> 3 [] w = "w4" -> 4

\* All Workloads have the same priority.
PrioSame(w) == 1

\* The creation order: "w1" is the oldest.
RankByName(w) == CASE w = "w1" -> 1 [] w = "w2" -> 2 [] w = "w3" -> 3 [] w = "w4" -> 4

\* One ClusterQueue "a" for all Workloads.
CQOfOne(w) == "a"

\* Two ClusterQueues: "w2" is in "b", the other Workloads are in "a".
CQOfTwo(w) == IF w = "w2" THEN "b" ELSE "a"

\* Three ClusterQueues: "w1" and "w2" are in "a", "w3" is in "b", "w4" is
\* in "c".
CQOfThree(w) == CASE w = "w3" -> "b" [] w = "w4" -> "c" [] OTHER -> "a"

\* The nominal quota of each ClusterQueue.
NominalTwo(c) == 2
NominalOne(c) == 1
NominalThree(c) == IF c = "a" THEN 2 ELSE 1

-----------------------------------------------------------------------------
(* Contract overrides: each one turns an open finding off *)

\* S1: the scheduler reserves quota for an entry in the mode Fit only if it
\* fits with the quota that the targets of the cycle still hold. The
\* correct and witness configurations use it:
\* ReserveFits <- ReserveFitsWithTargets.
ReserveFitsWithTargets(e) == QuotaFits(e.w, {}, TRUE)

-----------------------------------------------------------------------------
(* Broken variants *)

\* The scheduler preempts any candidate, whatever its priority.
\* MCPreemption.broken-policy.cfg: PreemptsPerPolicy must fail.
\* MCPreemption.broken-loop.cfg: PreemptionsStop must fail (two Workloads
\* preempt each other).
SatisfiesAny(p, t, pol) == TRUE

\* A lemma of IndInv that a broken inductive configuration removes
\* (CycleLemma <- NoLemma). TLC must find a violation of IndInv.
NoLemma == TRUE

-----------------------------------------------------------------------------
(* Witnesses: each property is FALSE in a scenario that must be reachable *)

\* A preemptor gets its reservation after its targets released their quota.
\* An action property: the reservation clears the preemptor of the queue.
NoPreemptorReserved ==
    [][\A c \in CQs : sticky[c] # None => ~reserved'[sticky[c]]]_vars

\* A preemptor evicts a Workload of another ClusterQueue (reclaim within
\* the Cohort). An action property: the state after the step does not show
\* the preemptor.
NoReclaim ==
    [][\A t \in Workloads :
          ~evicted[t] /\ evicted'[t] => CQOf(t) = CQOf(issuer)]_vars

\* The nomination of an entry selects a target of the variant
\* ReclaimWhileBorrowing (borrowWithinCohort).
NoReclaimWhileBorrowing ==
    ~\E i \in DOMAIN cycle :
        \E t \in cycle[i].targets :
            /\ CQOf(t) # CQOf(cycle[i].w)
            /\ Prio(t) < Prio(cycle[i].w) /\ Prio(t) <= BorrowMaxPriority
            /\ ~Advantage(cycle[i].w, {})

\* The targets of the next entry overlap, and the entry fits after the
\* preemptions of an earlier entry of the cycle
\* (deferUntilPreemptionsComplete).
NoDeferredEntry == ~(EntryReady /\ Overlaps(Head(cycle)) /\ EntryFits(Head(cycle), {}))

\* The scheduler skips the eviction write of a target that finished.
NoSkippedEviction == ~\E t \in issuing : finished[t]

\* A Workload of another ClusterQueue gets the quota that a preemption
\* freed, while the preemptor still waits.
NoQuotaTakenFromPreemptor ==
    ~\E c \in CQs, w \in Workloads :
        /\ sticky[c] # None /\ Pending(sticky[c])
        /\ CQOf(w) # c /\ reserved[w] /\ ~evicted[w] /\ ~finished[w]
        /\ ~QuotaFits(sticky[c], {}, TRUE)
        /\ SimCQUsage(CQOf(w), {}) > Nominal(CQOf(w))

\* All Workloads finish.
NotAllFinished == ~Done

-----------------------------------------------------------------------------
(* Inductive check *)

\* All states that satisfy IndInv. TLC enumerates the variables of the
\* contract first, then each variable of the scheduler with its lemma, so
\* that it does not enumerate the states that a lemma excludes.
IndInit ==
    /\ Contract!TypeOK /\ Contract!IndBody
    /\ cycle \in CycleSeqs
    /\ booked \in SUBSET Workloads
    /\ cyclePreempted \in SUBSET Workloads
    /\ BookedLemma
    /\ CycleLemma
    /\ issuer \in Workloads \cup {None}
    /\ issuing \in SUBSET Workloads
    /\ IssuingLemma
    /\ sticky \in [CQs -> Workloads \cup {None}]
    /\ StickyLemma
    /\ TypeOK

=============================================================================
