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

ProbeSlot == "p1"

\* The priority of a Workload: its number ("w1" has priority 1).
PrioByName(w) == CASE w = "w1" -> 1 [] w = "w2" -> 2 [] w = "w3" -> 3 [] w = "w4" -> 4

\* The priorities of the open finding P2: w1 below w3 below w2.
PrioLoop(w) == CASE w = "w1" -> 0 [] w = "w2" -> 4 [] w = "w3" -> 3 [] w = "w4" -> 4

\* All Workloads have the same priority.
PrioSame(w) == 1

\* The priorities of the original P3 scenario: "w3" has the lowest priority, so
\* it has no candidates; "w4" has the highest.
PrioRetry(w) == CASE w = "w1" -> 1 [] w = "w2" -> 2 [] w = "w3" -> 0 [] w = "w4" -> 4

\* The start of MCPreemption.probe-restores-quota-use.cfg: "w1" (the elastic
\* Workload) has the count 2, the other Workloads have the count 1, and
\* the probe does not exist yet. A fixed count keeps the state space small;
\* the steps do not change a count.
InitRetry ==
    Init /\ count = [w \in Workloads |-> IF w = Probe THEN 0 ELSE IF w = "w1" THEN 2 ELSE 1]

\* The start and the priorities of the open finding P3 with the probe
\* (the variant of the envtest of the verification): "w1" (the elastic
\* Workload, priority 1) has the count 3, "w2" (priority 2) and "w4"
\* (priority 4) the count 2, "w3" (priority 0) and "w5" (priority 1) the
\* count 1. "w5" has a higher priority than the probe, so it goes first. No Workload of the count 1 can preempt "w1", so "w1"
\* shrinks at most once.
InitGap ==
    Init /\ count = [w \in Workloads |->
                         CASE w = Probe -> 0 [] w = "w1" -> 3 [] w = "w2" -> 2
                           [] w = "w4" -> 2 [] OTHER -> 1]
PrioGap(w) == CASE w = "w1" -> 1 [] w = "w2" -> 2 [] w = "w3" -> 0 [] w = "w4" -> 4 [] w = "w5" -> 2
NominalFive(c) == 5

\* In the finding scenario only the Job of w2 completes. Keep all
\* scheduler and controller steps, including the retry and probe steps.
NextGap ==
    /\ Next
    /\ \A j \in Jobs \ {"w2"} : jobDone'[j] = jobDone[j]

\* Only the bound on Job completion can add a terminal state. If the
\* full model could still take a step there, let this scenario stutter.
NextGapWithTerminal ==
    \/ NextGap
    \/ /\ ~ENABLED NextGap /\ ENABLED (Next /\ ~UNCHANGED vars)
       /\ UNCHANGED vars

\* The creation order: "w1" is the oldest. The probe "p1" has the latest
\* creation time of all Workloads (model limit 5).
RankByName(w) ==
    CASE w = "w1" -> 1 [] w = "w2" -> 2 [] w = "w3" -> 3 [] w = "w4" -> 4 [] w = "w5" -> 5
      [] w = "p1" -> 9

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
NominalThreeAll(c) == 3

\* A lender: "c" has a nominal quota of 4 and no Workloads; "a" and "b"
\* have no nominal quota, so each Workload of "a" or "b" borrows.
NominalLender(c) == IF c = "c" THEN 4 ELSE 0

\* Two ClusterQueues "a" and "b" that borrow, and the lender "c": "w1"
\* and "w2" are in "a", "w3" is in "b".
CQOfLender(w) == IF w = "w3" THEN "b" ELSE "a"

\* The fair-sharing weights of the ClusterQueues.
WeightOne(c) == 1
WeightTwoA(c) == IF c = "a" THEN 2 ELSE 1
WeightZeroB(c) == IF c = "b" THEN 0 ELSE 1

\* The fair-sharing strategies: the default (both, in this order), or
\* LessThanOrEqualToFinalShare only.
StrategiesDefault == <<"LessThanOrEqualToFinalShare", "LessThanInitialShare">>
StrategiesFinal   == <<"LessThanOrEqualToFinalShare">>

-----------------------------------------------------------------------------
(* Contract overrides: each one turns an open finding off *)

\* S1: the scheduler reserves quota for an entry in the mode Fit only if it
\* fits with the quota that the targets of the cycle still hold. The
\* correct and witness configurations use it:
\* ReserveFits <- ReserveFitsWithTargets.
ReserveFitsWithTargets(e) == QuotaFits(e.w, ChargeFn, TRUE)

\* P3: the release of the elastic ungater asks the requeue worker to move
\* the inadmissible Workloads back. The configurations that check
\* InadmissibleRetriedIfFair with the gate on use it:
\* ShrinkRequeues <- ShrinkRequeuesAlways.
ShrinkRequeuesAlways == TRUE

-----------------------------------------------------------------------------
(* Broken variants *)

\* The scheduler preempts any candidate, whatever its priority.
\* MCPreemption.broken-policy.cfg: PreemptsPerPolicy must fail.
\* MCPreemption.broken-loop.cfg: PreemptionsStop must fail (two Workloads
\* preempt each other).
SatisfiesAny(p, t, pol) == TRUE

\* A lemma of IndInv that a broken inductive configuration removes
\* (CycleLemma <- NoLemma, ElasticLemma <- NoLemma). TLC must find a
\* violation of IndInv.
NoLemma == TRUE

\* The plan shrinks a victim one Pod below its floor.
\* MCPreemption.broken-floor.cfg: RetainedWithinFloor must fail.
FloorBelow(v) == MinRetained - 1

\* The ungater lowers the admitted count to the retained count at once,
\* without a wait for the Pods above it.
\* MCPreemption.broken-release.cfg: ContractRunOnlyWithinAdmission must
\* fail.
ReleasedToTarget(w) == retained[w]

\* The ungater removes the gate of a Pod also above the retained count.
\* MCPreemption.broken-ungate-cap.cfg: PartialPreemptionCompletesIfFair
\* must fail: the Job controller creates the evicted Pods again, and they
\* run.
UngateAny(w) == TRUE

\* The final check of the fair-sharing targets is off (gate
\* FairSharingVerifyFinalTargets off).
\* MCPreemption.broken-fair-verify.cfg: FairTargetsJustified must fail.
FsVerifyNone(p, S0, F, rs) == TRUE

\* Each fair-sharing strategy passes, whatever the shares.
\* MCPreemption.broken-fair-strategy.cfg: PreemptionsStop must fail (two
\* ClusterQueues that borrow preempt each other).
StrategyAny(st, pNew, tOld, tNew) == TRUE

\* The bound of the model on the priority changes is gone: the priority of
\* a Workload can change again after each preemption. The counter stays at
\* PrioBudget, so the state space stays finite.
\* MCPreemption.broken-priority-flapping.cfg: PreemptionsStop must fail
\* (two Workloads preempt each other after each change). Kueue does not
\* limit this (KEP-7990, "Two Workloads can preempt each other
\* repeatedly"), so the property applies after the last change only.
PrioChangeAlways == TRUE

\* A NoFit head of a StrictFIFO ClusterQueue goes to the inadmissible
\* list, as with BestEffortFIFO.
\* MCPreemption.broken-strict-requeue.cfg: StrictFIFOOrder must fail.
NoFitToHeapNever == FALSE

\* The event handler of a finished Workload does not ask the requeue
\* worker to move the inadmissible Workloads back.
\* MCPreemption.broken-finish-no-requeue.cfg: InadmissibleRetriedIfFair
\* must fail: a holder finishes, and the inadmissible Workload waits while
\* the quota is free.
FinishRequeuesNever == FALSE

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

\* A preemptor asks the elastic Workload to shrink (partial preemption).
NoPartialPreemption == \A w \in Workloads : retained[w] = 0

\* A Workload gets its reservation while the elastic Workload stays
\* admitted with a lower admitted count after a partial preemption. An
\* action property.
NoReservationNextToShrunk ==
    [][\A p \in Workloads :
          ~reserved[p] /\ reserved'[p] =>
              ~\E v \in Workloads :
                  admitted'[v] /\ ~evicted'[v] /\ admission'[v] < count'[v]]_vars

\* The admitted probe takes over the running Pods and Kueue finishes
\* the old slice.
\* Origin: upstream behavior (replaceWorkloadSlice).
NoProbeTakeover ==
    ~(finished[Elastic] /\ admitted[Probe] /\ ~finished[Probe] /\
      ~evicted[Probe] /\ running[Elastic] > 0)

\* The nomination of an entry selects a target of the variant
\* ReclaimWhileBorrowing (borrowWithinCohort).
NoReclaimWhileBorrowing ==
    ~\E i \in DOMAIN cycle :
        \E t \in DOMAIN cycle[i].targets :
            /\ CQOf(t) # CQOf(cycle[i].w)
            /\ prio[t] < prio[cycle[i].w] /\ prio[t] <= BorrowMaxPriority
            /\ ~Advantage(cycle[i].w, ChargeFn)

\* The targets of the next entry overlap, and the entry fits after the
\* preemptions of an earlier entry of the cycle
\* (deferUntilPreemptionsComplete).
NoDeferredEntry ==
    ~\E i \in NextIdx : EntryReady /\ Overlaps(cycle[i]) /\ RecomputeFits(cycle[i])

\* With Fair Sharing, a nomination selects a target of another
\* ClusterQueue, and the preemptor still borrows after the preemption:
\* only the share comparison allows the target.
NoFairCrossTarget ==
    ~\E i \in DOMAIN cycle :
        \E t \in DOMAIN cycle[i].targets :
            /\ CQOf(t) # CQOf(cycle[i].w)
            /\ PBorrowing(cycle[i].w, Without(ChargeFn, DOMAIN cycle[i].targets))

\* With Fair Sharing, the scheduler processes an entry before an entry of
\* a higher priority in another ClusterQueue (the tournament order).
NoFairReorder ==
    ~\E i \in NextIdx, k \in DOMAIN cycle :
        EntryReady /\ k # i /\ prio[cycle[k].w] > prio[cycle[i].w]

\* With Fair Sharing, the final check rejects the targets of a search, and
\* the nomination has no targets.
NoRejectedTargets ==
    ~\E i \in DOMAIN cycle :
        /\ ~cycle[i].fit /\ cycle[i].targets = NoTargets
        /\ \E s \in FsOrders(cycle[i].w, ChargeFn) :
               FsSearch(cycle[i].w, s, ChargeFn, Candidates(cycle[i].w, ChargeFn)).rejected

\* The scheduler skips the eviction write of a target that finished.
NoSkippedEviction == ~\E t \in DOMAIN issuing : issuing[t] = 0 /\ finished[t]

\* A Workload of another ClusterQueue gets the quota that a preemption
\* freed, while the preemptor still waits.
NoQuotaTakenFromPreemptor ==
    ~\E c \in CQs, w \in Workloads :
        /\ sticky[c] # None /\ Pending(sticky[c])
        /\ CQOf(w) # c /\ reserved[w] /\ ~evicted[w] /\ ~finished[w]
        /\ ~QuotaFits(sticky[c], ChargeFn, TRUE)
        /\ SimCQUsage(CQOf(w), ChargeFn) > Nominal(CQOf(w))

\* All Workloads finish.
NotAllFinished == ~Done

\* A preemptor evicts a Workload that had a higher or the same priority
\* when both were created: only a priority change makes the target a
\* candidate (with withinClusterQueue: LowerPriority). An action property.
NoPreemptionAgainstCreationPriority ==
    [][\A t \in Workloads :
          ~evicted[t] /\ evicted'[t] => Prio(t) < Prio(issuer)]_vars

\* The queue keeps a preemptor at the head of its ClusterQueue, while a
\* pending Workload of the same ClusterQueue has a higher priority now: the
\* priority of the preemptor went down after it issued its preemptions.
NoStickyBelowPending ==
    ~\E c \in CQs :
        /\ sticky[c] # None /\ Pending(sticky[c])
        /\ \E w \in PendingIn(c) : w # sticky[c] /\ prio[w] > prio[sticky[c]]

\* With StrictFIFO, the head of a ClusterQueue does not fit and has no
\* candidates, while a newer pending Workload of the same ClusterQueue
\* fits the free quota: the head blocks it.
NoStrictBlock ==
    ~\E i \in DOMAIN cycle :
        /\ QueueingStrategy = "StrictFIFO"
        /\ ~cycle[i].fit /\ cycle[i].targets = NoTargets
        /\ \E v \in PendingIn(CQOf(cycle[i].w)) :
               v # cycle[i].w /\ QuotaFits(v, ChargeFn, TRUE)

\* With BestEffortFIFO, a Workload gets its reservation while a Workload of
\* the same ClusterQueue that comes first in the queue order waits in the
\* inadmissible list. An action property.
NoSkipOfInadmissible ==
    [][\A w \in Workloads :
          ~reserved[w] /\ reserved'[w] =>
              ~\E v \in inadm : CQOf(v) = CQOf(w) /\ QueueBefore(v, w)]_vars

\* The requeue worker ran after the pop of the cycle, and the next entry
\* is NoFit: it goes back to the heap, not to the inadmissible list.
NoRetryAfterPop ==
    ~(retried /\ \E i \in NextIdx : EntryReady /\ NoFitEntry(cycle[i]))

\* A Workload of the heap goes to the inadmissible list because a NoFit
\* head of its ClusterQueue has the same hash (the bulk move). An action
\* property: the Workload is pending, a user created it, and it is not an
\* entry of the cycle.
NoBulkMove ==
    [][\A v \in Workloads :
          /\ v \notin inadm /\ v \in inadm' /\ Arrived(v) /\ Pending(v)
          => \E i \in DOMAIN cycle : cycle[i].w = v]_vars

\* A Workload waits in the inadmissible list while the free quota covers
\* it (before the requeue worker moves it back).
NoFitWhileInadmissible == ~\E w \in inadm : FitsFree(w)

-----------------------------------------------------------------------------
(* Inductive check *)

\* The target maps on the Workloads of D.
MapsOn(D) ==
    {T \in UNION {[X -> 0..MaxCount] : X \in SUBSET D} :
        \A t \in DOMAIN T : T[t] \in KeepValues(t)}

\* The entries that BookedLemma and CycleLemma allow: a pending Workload
\* that did not book its usage; an entry that fits has no targets; the
\* targets have a reservation or are evicted.
IndEntries ==
    LET P == {w \in Workloads : Arrived(w) /\ Pending(w)} \ booked
        H == {t \in Workloads : reserved[t] \/ evicted[t]}
    IN  {[w |-> w, fit |-> TRUE, targets |-> NoTargets] : w \in P}
        \cup UNION {{[w |-> w, fit |-> FALSE, targets |-> T] : T \in MapsOn(H \ {w})} :
                    w \in P}

\* The cycles of these entries, at most one entry of each ClusterQueue.
IndCycles ==
    UNION {{s \in [1..n -> IndEntries] :
               \A i, k \in 1..n : i # k => CQOf(s[i].w) # CQOf(s[k].w)} :
           n \in 0..Cardinality(CQs)}

\* The inadmissible lists that QueueLemma allows: pending Workloads that a
\* user created and that are not entries of the cycle; none with
\* StrictFIFO.
IndInadm ==
    IF BestEffort
    THEN SUBSET ({w \in Workloads : Arrived(w) /\ Pending(w)} \ {cycle[i].w : i \in DOMAIN cycle})
    ELSE {{}}

\* The bulk-move maps that BulkLemma allows: the hashes of the inadmissible
\* Workloads, and, after the priority changes, at most one old hash of a
\* Workload for each change, and the hash of each finished slot.
IndBulk ==
    LET base  == {<<CQOf(v), Hash(v)>> : v \in inadm}
        bound == prioChanges + Cardinality(FinishedSlots)
        extra == {<<CQOf(v), Hash(v)>> : v \in FinishedSlots} \cup
                 IF prioChanges = 0 THEN {}
                 ELSE {<<CQOf(v), HashWith(v, q)>> : v \in Workloads, q \in Priorities}
    IN  IF BestEffort
        THEN {base \cup X : X \in {Y \in SUBSET extra : Cardinality(Y) <= bound}}
        ELSE {{}}

\* All states that satisfy IndInv. TLC enumerates the variables of the
\* contract first, then each variable of the scheduler with its lemma. The
\* cycle and the writes come only from the values that the lemmas allow,
\* so that TLC does not enumerate the states that a lemma excludes.
IndInit ==
    /\ Contract!TypeOK
    /\ \A w \in Jobs : count[w] # 0
    /\ SlotLemma
    /\ Contract!IndBody /\ ElasticLemma
    /\ retained \in [Workloads -> 0..MaxCount]
    /\ \A w \in Workloads : retained[w] \in RetainedValues(w)
    /\ RetainedWithinFloor
    /\ prio \in [Workloads -> Priorities]
    /\ prioChanges \in 0..PrioBudget
    /\ arrived \in 0..Cardinality(Jobs)
    /\ ArrivalLemma
    /\ ProbeLemma
    /\ booked \in SUBSET {w \in Workloads : Arrived(w) /\ Pending(w)}
    /\ cycle \in IndCycles
    /\ cyclePreempted \in MapsOn(Workloads)
    /\ BookedLemma
    /\ CycleLemma
    /\ issuer \in Workloads \cup {None}
    /\ issuing \in MapsOn({t \in Workloads : reserved[t]})
    /\ IssuingLemma
    /\ sticky \in [CQs -> Workloads \cup {None}]
    /\ StickyLemma
    /\ inadm \in IndInadm
    /\ bulkMoved \in IndBulk
    /\ retryReq \in BOOLEAN
    /\ retried \in IF cycle = <<>> THEN {FALSE} ELSE BOOLEAN
    /\ QueueLemma
    /\ BulkLemma
    /\ TypeOK

=============================================================================
