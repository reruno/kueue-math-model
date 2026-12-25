----------------------------- MODULE Scheduler -----------------------------
(***************************************************************************)
(* The quota decision of the Kueue scheduler: level 3 of the model.        *)
(*                                                                         *)
(* One scheduling cycle (Scheduler.schedule) takes the heads of the        *)
(* ClusterQueues, takes a snapshot of the scheduler cache, computes a      *)
(* flavor assignment for each head (nominate), sorts the entries, and      *)
(* processes them in order (processEntry). An entry in the mode Fit gets   *)
(* the usage of its assignment booked in the snapshot, and the scheduler   *)
(* assumes it in the cache. An entry in the mode Preempt books its usage   *)
(* too, but it waits for its preemption targets. Later entries of the      *)
(* same cycle see the booked usage. The admission patch writes the         *)
(* reservation to the API server later (Patch).                            *)
(*                                                                         *)
(* The spec covers:                                                        *)
(*   - ClusterQueues in a Cohort, and a hierarchical Cohort (the quota     *)
(*     tree of pkg/cache/scheduler/resource_node.go): nominal quota,       *)
(*     borrowing, borrowingLimit and lendingLimit;                         *)
(*   - more than one ResourceFlavor, flavor assignment and flavor          *)
(*     fungibility (whenCanBorrow, whenCanPreempt; gate FlavorFungibility, *)
(*     Beta, on);                                                          *)
(*   - partial admission (gate PartialAdmission, Beta, on): a PodSet with  *)
(*     a minCount gets a smaller count if the full count cannot fit        *)
(*     (the binary search of PodSetReducer);                               *)
(*   - the decision NoFit, Fit or Preempt. The preemption targets come     *)
(*     from the classical target search of Kueue (PreemptionTargets, also  *)
(*     used by the Preemption spec) on the quota tree of this spec (model  *)
(*     limit 2).                                                           *)
(*                                                                         *)
(* Abstraction (why this level):                                           *)
(*   - A scheduling cycle is one atomic step. The scheduler reads a        *)
(*     snapshot, and only the scheduler adds usage to the cache. Other     *)
(*     events in the cycle only free quota, and the snapshot does not see  *)
(*     them. So an atomic cycle covers the quota decisions of all          *)
(*     interleavings.                                                      *)
(*   - Each component sees the current state, as in Lifecycle. The         *)
(*     informer lag, patch errors, deactivation and the event handler are  *)
(*     in Controllers. This spec does not extend Controllers, because its  *)
(*     state space is large, and the quota decision does not need it.      *)
(*   - The scheduler cache is derived: grant[w] and flavor[w] give the     *)
(*     entry of w (assumed or reserved). The usage of a ClusterQueue and   *)
(*     of a Cohort is derived from the entries (rule 9).                   *)
(*                                                                         *)
(* The spec refines Lifecycle (ContractSpec). The contract has one         *)
(* ClusterQueue and one flavor: its Quota is the sum of the nominal quota  *)
(* of all nodes and flavors (TotalQuota). The configurations replace the   *)
(* contract operator MinCount with MinCountOf (MinCount <- [Lifecycle]     *)
(* MinCountOf), so that the contract allows partial admission.             *)
(*                                                                         *)
(* Open findings. The correct configurations turn each one off with an     *)
(* override from MCScheduler.tla. The reports are drafts in findings/.     *)
(*   S1. FitsRemoves: the fit check of an entry in the mode Fit also       *)
(*       removes the targets of the earlier entries of the cycle. A        *)
(*       later Fit entry then uses quota that a victim still holds,        *)
(*       and the cache usage goes above the quota of the Cohort.           *)
(*       Override: FitsRemovesIfPreempting. Configuration:                 *)
(*       finding-fit-after-other-preemptions.                              *)
(*                                                                         *)
(* Model limits (each one removes or adds behaviors):                      *)
(*   1. One resource, one PodSet, one resource group: one Pod uses one     *)
(*      unit of quota of its flavor. All ClusterQueues list the flavors    *)
(*      in the same order (Setup.flavors).                                 *)
(*   2. The preemption targets come from the classical search              *)
(*      (PreemptionTargets): the hierarchical classes of the ClusterQueues *)
(*      (collectHierarchicalReclaimCQs), the candidate order, the attempts *)
(*      with and without borrowing, the bucket checks and the fill-back.   *)
(*      The policies come from Setup: withinClusterQueue (also             *)
(*      LowerOrNewerEqualPriority, with the creation order Setup.rank as   *)
(*      the queue order timestamp), reclaimWithinCohort, and               *)
(*      borrowWithinCohort with its maxPriorityThreshold. The candidate    *)
(*      order has no timestamps, so every order of the candidates with the *)
(*      same key is possible. Not modeled: fair sharing, partial           *)
(*      preemption and priority changes (the Preemption spec has them for  *)
(*      one Cohort level). The                                             *)
(*      oracle and the final targets of an entry use the same order. The   *)
(*      scheduler issues the evictions; this spec has the generic Evict    *)
(*      step of the contract instead.                                      *)
(*   3. The heads: any non-empty set of queued Workloads with at most one  *)
(*      for each ClusterQueue. This is a superset of the queue orders      *)
(*      (BestEffortFIFO, StrictFIFO, the inadmissible lists). The order of *)
(*      the entries: the borrowing level, then the priority. The FIFO      *)
(*      timestamps are free (any order for a tie).                         *)
(*   4. The flavor scan state of a Workload (FlavorScanState, gate         *)
(*      FlavorFungibilityPreserveScanProgress, Beta, on) is free: with     *)
(*      Setup.scanState, the scan can skip any proper subset of the        *)
(*      flavors. This is a superset of the code.                           *)
(*   5. Not modeled: fair sharing, TAS, DRA, second passes, Concurrent    *)
(*      Admission, elastic jobs, AdmissionChecks, deactivation, Workload   *)
(*      deletion, WaitForPodsReady, preemption limits, the refill pass     *)
(*      (gate FairSharingRefill, Alpha, off), Cohorts with their own quota *)
(*      cycles, and a failed admission patch. With fair sharing, Kueue     *)
(*      orders the entries by the DRS with the hierarchical tournament     *)
(*      (fairSharingIterator); this spec has only the classical order      *)
(*      (Orders). The Preemption spec models the tournament for one Cohort *)
(*      level. Admission Fair Sharing changes only the order of the queue  *)
(*      of a ClusterQueue, and limit 3 covers it.                          *)
(*   6. A Job cannot fail to start (no FailToStart), and the LocalQueue    *)
(*      is never stopped (no UnreserveOnQueueStop).                        *)
(*                                                                         *)
(* Kueue ref: kubernetes-sigs/kueue                                        *)
(*   e79c27d20973ccf21853e6f220e5789a8e42dab4 (main, 2026-12-23).          *)
(* Wiki (background; the code is the truth):                               *)
(*   https://github.com/reruno/kueue-llm-wiki/blob/main/wiki/cohort.md     *)
(*   https://github.com/reruno/kueue-llm-wiki/blob/main/wiki/              *)
(*   resource-flavor.md                                                    *)
(***************************************************************************)
\* The Kueue code below writes a fact of this spec, and the spec has no
\* step for it on purpose.
\* @not-modeled: pkg/scheduler.Scheduler.requeueAndUpdate: it writes
\*       QuotaReserved=False with a reason for an entry that the cycle did
\*       not admit. The Workload has no reservation, so no fact of this
\*       spec changes.
\* @not-modeled: pkg/scheduler/preemption.Preemptor.IssuePreemptions: the
\*       Preemption spec models the evictions of the targets. This spec
\*       has the generic Evict step (model limit 2).
\* @not-modeled: pkg/cache/scheduler.Cache.DeleteWorkloadIfUnchanged: a
\*       failed admission patch is not modeled here (Controllers has it).

EXTENDS Integers, FiniteSets, Sequences, KueueUtils

CONSTANT
    \* The cluster and the Workloads, as one record, because a .cfg file has
    \* no functions. A configuration sets it with an override
    \* (Setup <- <name>, see MCScheduler.tla). The fields:
    \*   workloads: the Workloads. Each one has its own batch/v1 Job.
    \*   maxCount: the largest Pod count of a Workload.
    \*   cqs, cohorts: the ClusterQueues and the Cohorts.
    \*   flavors: the ResourceFlavors of the resource group, in the order
    \*     of the ClusterQueue (spec.resourceGroups[0].flavors).
    \*   parent[n]: the parent Cohort of the node n, or NoParent.
    \*   nominal[n][f]: the nominal quota of the node n for the flavor f.
    \*   borrowingLimit[n][f], lendingLimit[n][f]: {} if not set, else
    \*     {k} for the limit k.
    \*   queue[w]: the ClusterQueue of w (through its LocalQueue).
    \*   count[w], minCount[w]: spec.podSets[0].count and minCount. Without
    \*     a minCount, minCount[w] = count[w].
    \*   priority[w]: the priority of w.
    \*   rank[w]: the creation order of w (a lower rank is older). It is the
    \*     queue order timestamp (GetQueueOrderTimestamp): the spec has no
    \*     eviction by a PodsReady timeout or an AdmissionCheck, which
    \*     changes it.
    \*   whenCanBorrow[c], whenCanPreempt[c]: the flavor fungibility of c,
    \*     "MayStopSearch" or "TryNextFlavor".
    \*   withinCQ[c]: preemption.withinClusterQueue: "Never",
    \*     "LowerPriority" or "LowerOrNewerEqualPriority".
    \*   reclaim[c]: preemption.reclaimWithinCohort: "Never",
    \*     "LowerPriority" or "Any".
    \*   borrowWithin[c]: preemption.borrowWithinCohort.policy is
    \*     LowerPriority (TRUE) or Never (FALSE).
    \*   borrowThreshold[c]: preemption.borrowWithinCohort.
    \*     maxPriorityThreshold: {} if not set, else {k}.
    \*   scanState: TRUE if a flavor scan can resume from a saved state
    \*     (model limit 4). FALSE: each scan starts at the first flavor.
    \*   evictions: TRUE if a component can evict a Workload (Evict).
    Setup

W        == Setup.workloads
CQs      == Setup.cqs
Cohorts  == Setup.cohorts
Nodes    == CQs \cup Cohorts
Flavors  == {Setup.flavors[i] : i \in DOMAIN Setup.flavors}
MaxCount == Setup.maxCount

\* The value of parent[n] for a node without a parent, and of flavor[w]
\* for a Workload without a cache entry.
NoParent == "none"
NoFlavor == "none"

ASSUME
    /\ W # {} /\ CQs # {}
    /\ CQs \cap Cohorts = {}
    /\ MaxCount \in Nat \ {0}
    /\ \A w \in W : Setup.queue[w] \in CQs
                    /\ Setup.count[w] \in 1..MaxCount
                    /\ Setup.minCount[w] \in 1..Setup.count[w]
    /\ \A n \in Nodes : Setup.parent[n] \in Cohorts \cup {NoParent}
    /\ \A v, w \in W : v # w => Setup.rank[v] # Setup.rank[w]
    /\ \A c \in CQs :
           /\ Setup.withinCQ[c] \in {"Never", "LowerPriority", "LowerOrNewerEqualPriority"}
           /\ Setup.reclaim[c] \in {"Never", "LowerPriority", "Any"}
           /\ Setup.borrowThreshold[c] \subseteq Int /\ Cardinality(Setup.borrowThreshold[c]) <= 1

Parent(n)  == Setup.parent[n]
Children(n) == {m \in Nodes : Parent(m) = n}
QueueOf(w) == Setup.queue[w]
Prio(w)    == Setup.priority[w]
CountOf(w) == Setup.count[w]

\* The smallest count that the scheduler can admit for w. The
\* configurations replace the contract operator MinCount with it.
MinCountOf(w) == Setup.minCount[w]

\* A limit: {} if it is not set, else {k}.
HasLimit(L) == L # {}
LimitOf(L)  == CHOOSE k \in L : TRUE

\* The largest number of the finite set S; 0 if S is empty.
MaxSet(S) == IF S = {} THEN 0 ELSE CHOOSE m \in S : \A k \in S : k <= m

VARIABLES
    \* The Workload object.
    \* @writes: api kueue.x-k8s.io/Workload
    reserved,    \* reserved[w]: QuotaReserved=True. There are no
                 \* AdmissionChecks, so Admitted=True is the same fact.
    admission,   \* admission[w]: the Pod count in status.admission; 0 if
                 \* unset.
    evicted,     \* evicted[w]: Evicted=True.
    finished,    \* finished[w]: Finished=True.
    \* The Job object j (one for each Workload).
    \* @writes: api batch/Job
    suspended,   \* suspended[j]: the Job is stopped, as Kueue sees it.
    jobDone,     \* jobDone[j]: the Job has a terminal condition.
    parallelism, \* parallelism[j]: spec.parallelism of the Job. The job
                 \* reconciler sets it to the admitted count at the start.
    \* The Pods of the Job.
    \* @writes: api core/Pod
    running,     \* running[j]: the active Pods of the Job.
    \* The entry of w in the scheduler cache: assumed by the scheduler, or
    \* added by the event handler for a reservation. Release and Finish
    \* remove it.
    \* @writes: call pkg/cache/scheduler.Cache.AddOrUpdateWorkload
    \* @writes: call pkg/cache/scheduler.Cache.DeleteWorkload
    grant,       \* grant[w]: the Pod count of the entry; 0 if w has no
                 \* entry.
    flavor       \* flavor[w]: the flavor of the entry, or NoFlavor.

wlVars    == <<reserved, admission, evicted, finished>>
jobVars   == <<suspended, jobDone, parallelism, running>>
schedVars == <<grant, flavor>>
vars      == <<wlVars, jobVars, schedVars>>

-----------------------------------------------------------------------------
(* The quota tree (pkg/cache/scheduler/resource_node.go). The constant     *)
(* parts (SubtreeQuota, localQuota, the potential capacity) are functions, *)
(* so that TLC computes them only one time.                                *)

\* The borrowingLimit of the node n for the flavor f, as the scheduler
\* reads it ({} if not set). It is a named guard.
BorrowingLimitOf(n, f) == Setup.borrowingLimit[n][f]

\* The node n keeps a part of its quota for f (a lendingLimit is set). It
\* is a named guard.
KeepsQuota(n, f) == HasLimit(Setup.lendingLimit[n][f])

\* The subtree quota of the node n for the flavor f: its nominal quota and
\* what its children lend (updateCohortResourceNode, accumulateFromChild).
\* The local quota of n: the part of its subtree quota that n does not lend
\* (resourceNode.localQuota). Without a lendingLimit, it is 0.
RECURSIVE SubtreeQuotaOf(_, _), LocalQuotaOf(_, _)
SubtreeQuotaOf(n, f) ==
    Setup.nominal[n][f]
    + SumOver([m \in Children(n) |-> SubtreeQuotaOf(m, f) - LocalQuotaOf(m, f)],
              Children(n))
LocalQuotaOf(n, f) ==
    IF KeepsQuota(n, f)
    THEN Max(0, SubtreeQuotaOf(n, f) - LimitOf(Setup.lendingLimit[n][f]))
    ELSE 0

SQ == [n \in Nodes |-> [f \in Flavors |-> SubtreeQuotaOf(n, f)]]
LQ == [n \in Nodes |-> [f \in Flavors |-> LocalQuotaOf(n, f)]]

\* The largest request that the node n can ever admit for f
\* (potentialAvailable).
RECURSIVE PotentialOf(_, _)
PotentialOf(n, f) ==
    IF Parent(n) = NoParent THEN SQ[n][f]
    ELSE LET a  == LQ[n][f] + PotentialOf(Parent(n), f)
             bl == BorrowingLimitOf(n, f)
         IN  IF HasLimit(bl) THEN Min(SQ[n][f] + LimitOf(bl), a) ELSE a

PotentialAvailable == [n \in Nodes |-> [f \in Flavors |-> PotentialOf(n, f)]]

\* The height of the node n (getNodeHeight): 0 for a ClusterQueue.
RECURSIVE HeightOf(_)
HeightOf(n) ==
    IF n \in CQs THEN 0
    ELSE Max(IF Children(n) = {} THEN 0 ELSE 1,
             MaxSet({HeightOf(m) + 1 : m \in Children(n) \cap Cohorts}))

\* The root of the tree of the node n.
RECURSIVE RootOf(_)
RootOf(n) == IF Parent(n) = NoParent THEN n ELSE RootOf(Parent(n))

\* The nodes of the tree of the node n.
TreeOf(n) == {m \in Nodes : RootOf(m) = RootOf(n)}

\* The sum of the nominal quota for the flavor f of all nodes of the tree
\* of n.
TreeNominal(n, f) == SumOver([m \in TreeOf(n) |-> Setup.nominal[m][f]], TreeOf(n))

\* The capacity of the contract: the nominal quota of all nodes and
\* flavors.
TotalQuota ==
    SumOver([n \in Nodes |-> SumOver(Setup.nominal[n], Flavors)], Nodes)

ASSUME MaxCount <= TotalQuota

-----------------------------------------------------------------------------
(* The usage in a snapshot. A snapshot is a record: u[c][f] is the usage   *)
(* of the ClusterQueue c for the flavor f, and gone is the set of the      *)
(* Workloads that a simulation removed (SimulateWorkloadRemoval).          *)

\* w has an entry in the scheduler cache.
InCache(w) == grant[w] > 0

\* The usage of the ClusterQueues in the scheduler cache. A finished
\* Workload has no entry.
CacheUsage ==
    [c \in CQs |-> [f \in Flavors |->
        SumOver(grant, {w \in W : InCache(w) /\ QueueOf(w) = c /\ flavor[w] = f})]]

\* The snapshot of the cache at the start of a cycle.
Snap0 == [u |-> CacheUsage, gone |-> {}]

\* The usage of the node n for f in the snapshot usage u: for a Cohort, the
\* usage of its children above their local quota (accumulateFromChild).
RECURSIVE NodeUsage(_, _, _)
NodeUsage(u, n, f) ==
    IF n \in CQs THEN u[n][f]
    ELSE SumOver([m \in Children(n) |-> Max(0, NodeUsage(u, m, f) - LQ[m][f])],
                 Children(n))

\* The free local quota of n (LocalAvailable).
LocalAvailable(u, n, f) == Max(0, LQ[n][f] - NodeUsage(u, n, f))

\* What the parent of the node n can give to n for f, if the parent has pa
\* free: pa, capped by the borrowingLimit of n.
ParentShare(u, n, f, pa) ==
    LET bl == BorrowingLimitOf(n, f)
        lq == LQ[n][f]
    IN  IF HasLimit(bl)
        THEN Min((SQ[n][f] - lq) - Max(0, NodeUsage(u, n, f) - lq) + LimitOf(bl), pa)
        ELSE pa

\* The capacity that the node n can still use for f (available): its free
\* local quota and what its parent can give (ParentShare).
RECURSIVE AvailableOf(_, _, _)
AvailableOf(u, n, f) ==
    IF Parent(n) = NoParent THEN SQ[n][f] - NodeUsage(u, n, f)
    ELSE LocalAvailable(u, n, f) + ParentShare(u, n, f, AvailableOf(u, Parent(n), f))

\* ClusterQueueSnapshot.Available: never below 0.
\* @code: pkg/cache/scheduler.ClusterQueueSnapshot.Available
Available(u, c, f) == Max(0, AvailableOf(u, c, f))

\* The node n borrows if it gets val more (BorrowingWith).
BorrowingWith(u, n, f, val) == SQ[n][f] < NodeUsage(u, n, f) + val

RECURSIVE Climb(_, _, _, _)
\* The height of the lowest subtree that fits val more of f for the
\* ClusterQueue c, and if this subtree is smaller than the whole tree
\* (FindHeightOfLowestSubtreeThatFits). The result is a pair.
\* @code: pkg/scheduler/preemption/classical.FindHeightOfLowestSubtreeThatFits
Climb(u, k, f, rem) ==
    IF ~BorrowingWith(u, k, f, rem) THEN <<HeightOf(k), Parent(k) # NoParent>>
    ELSE IF Parent(k) = NoParent THEN <<HeightOf(k), FALSE>>
    ELSE Climb(u, Parent(k), f, rem - LocalAvailable(u, k, f))

LowestSubtree(u, c, f, val) ==
    IF ~BorrowingWith(u, c, f, val) \/ Parent(c) = NoParent
    THEN <<0, Parent(c) # NoParent>>
    ELSE Climb(u, Parent(c), f, val - LocalAvailable(u, c, f))

\* The state that the snapshot operators read besides the snapshot: the
\* cache entries and the Evicted condition. The operators with the suffix
\* In take it as an argument, so that the target search of
\* PreemptionTargets can use them (Classic).
SchedEnv == [grant |-> grant, flavor |-> flavor, evicted |-> evicted]

\* The snapshot without the usage of the Workloads in S.
\* @code: pkg/cache/scheduler.Snapshot.SimulateWorkloadRemoval
SimRemoveIn(e, sn, S) ==
    [u    |-> [c \in CQs |-> [f \in Flavors |->
                 sn.u[c][f] - SumOver(e.grant, {v \in S \ sn.gone :
                                                  QueueOf(v) = c /\ e.flavor[v] = f})]],
     gone |-> sn.gone \cup S]

SimRemove(sn, S) == SimRemoveIn(SchedEnv, sn, S)

-----------------------------------------------------------------------------
(* The target search of the classical algorithm (PreemptionTargets), with  *)
(* the quota tree of this spec. A search p is a record: the preemptor w,   *)
(* the flavor f and the count n that need preemption. One resource and one *)
(* PodSet: the flavor f is the only flavor resource that needs preemption. *)

\* The ancestors of the node n, from its parent to the root
\* (PathParentToRoot).
RECURSIVE PathUp(_)
PathUp(n) == IF Parent(n) = NoParent THEN <<>> ELSE <<Parent(n)>> \o PathUp(Parent(n))

Path == [n \in Nodes |-> PathUp(n)]

\* The position of the node a in the sequence s.
PosIn(s, a) == CHOOSE i \in DOMAIN s : s[i] = a

\* The position in Path[c] of the lowest common ancestor of the
\* ClusterQueues c and d; 0 if they are in different trees.
LcaPos(c, d) ==
    LET I == {i \in DOMAIN Path[c] : Path[c][i] \in Range(Path[d])}
    IN  IF I = {} THEN 0 ELSE CHOOSE i \in I : \A k \in I : i <= k

Lca == [c \in CQs |-> [d \in CQs |-> LcaPos(c, d)]]

\* The node n uses more than its subtree quota of f in the snapshot usage u
\* (it is not IsWithinNominalInResources).
\* @code: pkg/cache/scheduler.IsWithinNominalInResources
OverNominal(u, n, f) == SQ[n][f] < NodeUsage(u, n, f)

\* The ClusterQueue d and each Cohort on its path below the ancestor a use
\* more than their quota of f.
BelowOver(u, d, a, f) ==
    /\ OverNominal(u, d, f)
    /\ \A k \in 1..(PosIn(Path[d], a) - 1) : OverNominal(u, Path[d][k], f)

RECURSIVE AdvAt(_, _, _, _, _)
\* The hierarchical advantage and the remaining request of the search for
\* n of f from the ClusterQueue c, after the first i ancestors of c. The
\* advantage starts with the fit in the quota of c, and it stays once an
\* ancestor fits the remaining request (QuantitiesFitInQuota). The result
\* is a pair.
\* @code: pkg/cache/scheduler.QuantitiesFitInQuota
AdvAt(u, c, f, n, i) ==
    IF i = 0 THEN <<SQ[c][f] >= u[c][f] + n, Max(0, n - LocalAvailable(u, c, f))>>
    ELSE LET prev == AdvAt(u, c, f, n, i - 1)
             a    == Path[c][i]
         IN  <<prev[1] \/ SQ[a][f] >= NodeUsage(u, a, f) + prev[2],
               Max(0, prev[2] - LocalAvailable(u, a, f))>>

\* The class of the ClusterQueue of the candidate t for the search p in
\* the snapshot S0. The walk goes from the parent of the preemptor
\* ClusterQueue c to the root. At each ancestor, it collects the
\* ClusterQueues of the subtree that use more than their quota, through
\* Cohorts that use more than their quota, and it skips the subtree of the
\* previous ancestor. So the ClusterQueue d of t is collected at the
\* lowest common ancestor of c and d. Its class is "hierarchy" if p has
\* the advantage before this ancestor, else "priority".
\* @code: pkg/scheduler/preemption/classical.collectSameQueueCQ
\* @code: pkg/scheduler/preemption/classical.collectHierarchicalReclaimCQs
\* @code: pkg/scheduler/preemption/classical.collectSubtreeCQs
ClassIn(e, p, t, S0) ==
    LET c == QueueOf(p.w)
        d == QueueOf(t)
        i == Lca[c][d]
    IN  IF d = c THEN "same"
        ELSE IF i = 0 \/ Setup.reclaim[c] = "Never" THEN "none"
        ELSE IF ~BelowOver(S0.u, d, Path[c][i], p.f) THEN "none"
        ELSE IF AdvAt(S0.u, c, p.f, p.n, i - 1)[1] THEN "hierarchy"
        ELSE "priority"

\* The bucket of the ClusterQueue of t is still valid in the snapshot S:
\* the ClusterQueue and each Cohort below the lowest common ancestor still
\* use more than their quota.
\* @code: pkg/scheduler/preemption/classical.isAnyNodeBelowAncestorWithinNominal
BucketValidIn(e, p, t, S0, S) ==
    LET c == QueueOf(p.w)
        d == QueueOf(t)
    IN  BelowOver(S.u, d, Path[c][Lca[c][d]], p.f)

\* The preemptor fits in the snapshot S: n is available to its
\* ClusterQueue, and if the attempt does not allow borrowing (b = FALSE),
\* the ClusterQueue does not borrow with n more.
\* @code: pkg/scheduler/preemption.workloadQuotaFits
QuotaFitsIn(e, p, S, b) ==
    LET c == QueueOf(p.w) IN
    /\ b \/ ~BorrowingWith(S.u, c, p.f, p.n)
    /\ p.n <= Available(S.u, c, p.f)

\* The search of the classical algorithm with the rules of this spec. The
\* preemption policies, the maxPriorityThreshold of borrowWithinCohort and
\* the queue order timestamps (for LowerOrNewerEqualPriority) come from
\* Setup.
\* @code: pkg/scheduler/preemption/policy.SatisfiesPreemptionPolicy
\* @code: pkg/scheduler/preemption/classical.isAboveBorrowingThreshold
\* @code: pkg/scheduler/preemption/classical.IsBorrowingWithinCohortForbidden
\* @code: pkg/workload.Ordering.GetQueueOrderTimestamp
Classic == INSTANCE PreemptionTargets WITH
    Workloads         <- W,
    Preemptor         <- LAMBDA p : p.w,
    CQOf              <- QueueOf,
    RankOf            <- LAMBDA w : Setup.rank[w],
    WithinCQPolicyOf  <- LAMBDA c : Setup.withinCQ[c],
    ReclaimPolicyOf   <- LAMBDA c : Setup.reclaim[c],
    BorrowPolicyOf    <- LAMBDA c : IF Setup.borrowWithin[c] THEN "LowerPriority" ELSE "Never",
    BorrowThresholdOf <- LAMBDA c : Setup.borrowThreshold[c],
    PrioOf            <- LAMBDA e, w : Prio(w),
    IsEvicted         <- LAMBDA e, w : e.evicted[w],
    InSnap            <- LAMBDA e, p, t, S : e.grant[t] > 0 /\ t \notin S.gone /\ e.flavor[t] = p.f,
    Class             <- ClassIn,
    BucketValid       <- BucketValidIn,
    QuotaFits         <- QuotaFitsIn,
    Without           <- SimRemoveIn,
    UnderNominal      <- LAMBDA e, p, S0 : Setup.nominal[QueueOf(p.w)][p.f] > S0.u[QueueOf(p.w)][p.f],
    env               <- SchedEnv

\* The target sets of the classical search for n Pods of w in the flavor f,
\* one for each order of the candidates; {} in the set means no targets.
\* @code: pkg/scheduler/preemption.Preemptor.getTargets
\* @code: pkg/scheduler/preemption.classicalPreemptionStrategy
\* @code: pkg/scheduler/preemption/classical.classifyPreemptionVariant
\* @code: pkg/scheduler/preemption/classical.newCacheCandidateIterator
\* @code: pkg/scheduler/preemption/classical.cacheCandidateIterator.advanceToEligible
\* @code: pkg/scheduler/preemption.PreemptionStrategy.searchTargets
\* @code: pkg/scheduler/preemption.fillBackWorkloads
TargetSets(sn, w, f, n) == Classic!TargetSets([w |-> w, f |-> f, n |-> n], sn)

-----------------------------------------------------------------------------
(* The flavor assigner (pkg/scheduler/flavorassigner).                     *)

\* The preemption modes of a flavor (preemptionMode). A higher number is a
\* better mode.
NoFitM    == 0
NoCandM   == 1  \* noPreemptionCandidates
PreemptM  == 2
ReclaimM  == 3
FitM      == 4
PreemptModes == {PreemptM, ReclaimM}

\* An assignment: the flavor, the Pod count, the mode, the borrowing level
\* and the preemption targets.
Asg(w, f, n, m, b, T) == [w |-> w, f |-> f, n |-> n, mode |-> m, borrow |-> b, targets |-> T]

\* The result of the preemption oracle for the flavor f
\* (PreemptionOracle.SimulatePreemption): one result for each order of the
\* candidates. strict: no targets give NoFit, not NoCandidates (the call
\* for canPreemptWithinClusterQueue).
\* @code: pkg/scheduler/preemption.PreemptionOracle.SimulatePreemption
Oracle(sn, w, f, n, strict) ==
    LET c == QueueOf(w) IN
    {IF T = {}
     THEN Asg(w, f, n, IF strict THEN NoFitM ELSE NoCandM, LowestSubtree(sn.u, c, f, n)[1], {})
     ELSE Asg(w, f, n, IF \E v \in T : QueueOf(v) = c THEN PreemptM ELSE ReclaimM,
              LowestSubtree(SimRemove(sn, T).u, c, f, n)[1], T)
     : T \in TargetSets(sn, w, f, n)}

\* The possible results for n Pods of w in the flavor f (fitsResourceQuota).
\* @code: pkg/scheduler/flavorassigner.FlavorAssigner.fitsResourceQuota
\* @code: pkg/scheduler/flavorassigner.FlavorAssigner.fitsMaxCapacity
FlavorResults(sn, w, f, n) ==
    LET c  == QueueOf(w)
        hb == LowestSubtree(sn.u, c, f, n)
    IN  IF n > PotentialAvailable[c][f] THEN {Asg(w, f, n, NoFitM, 0, {})}
        ELSE IF n <= Available(sn.u, c, f) THEN {Asg(w, f, n, FitM, hb[1], {})}
        ELSE IF Setup.nominal[c][f] >= n \/ hb[2] \/ Setup.borrowWithin[c]
             THEN Oracle(sn, w, f, n, FALSE)
        ELSE IF Setup.withinCQ[c] # "Never" THEN Oracle(sn, w, f, n, TRUE)
        ELSE {Asg(w, f, n, NoFitM, hb[1], {})}

\* The scan goes on to the next flavor (shouldTryNextFlavor).
\* @code: pkg/scheduler/flavorassigner.shouldTryNextFlavor
TryNext(a, c) ==
    \/ a.mode <= NoCandM
    \/ a.mode \in PreemptModes /\ Setup.whenCanPreempt[c] = "TryNextFlavor"
    \/ a.borrow > 0 /\ Setup.whenCanBorrow[c] = "TryNextFlavor"

\* a is better than b (isPreferred, the default preference
\* BorrowingOverPreemption).
\* @code: pkg/scheduler/flavorassigner.isPreferred
IsPreferred(a, b) ==
    IF a.mode = NoFitM THEN FALSE
    ELSE IF b.mode = NoFitM THEN TRUE
    ELSE IF (a.mode = NoCandM) # (b.mode = NoCandM) THEN a.mode # NoCandM
    ELSE IF a.mode # b.mode THEN a.mode > b.mode
    ELSE a.borrow < b.borrow

\* The assignment without a flavor (worstGranularMode).
NoAsg(w, n) == Asg(w, NoFlavor, n, NoFitM, 1000, {})

\* The scan of the flavors fl (a sequence) from the position i, with the
\* best assignment so far (findFlavorForPodSets, updateBestAssignment).
RECURSIVE ScanFrom(_, _, _, _, _, _)
ScanFrom(sn, w, n, fl, i, best) ==
    IF i > Len(fl) THEN {best}
    ELSE UNION {IF ~TryNext(a, QueueOf(w)) THEN {a}
                ELSE ScanFrom(sn, w, n, fl, i + 1,
                              IF IsPreferred(a, best) THEN a ELSE best)
                : a \in FlavorResults(sn, w, fl[i], n)}

\* The plan can admit w now or after the preemptions (Plan.CanFit).
\* @code: pkg/scheduler/assignment.Plan.CanFit
CanFit(a) == a.mode = FitM \/ (a.mode \in PreemptModes /\ a.targets # {})

\* The smallest count that the reducer tries for w: the minCount.
ReduceFloor(w) == MinCountOf(w)

\* Go sort.Search(n, f) on the plans pf[0..n-1]: the smallest index i with
\* CanFit(pf[i]), or n.
RECURSIVE Search(_, _, _)
Search(pf, lo, hi) ==
    IF lo >= hi THEN lo
    ELSE LET h == (lo + hi) \div 2
         IN  IF ~CanFit(pf[h]) THEN Search(pf, h + 1, hi) ELSE Search(pf, lo, h)

\* The possible plans for w with the flavors fl: the full count, or with
\* partial admission the largest count that the binary search finds
\* (computeAssignmentPlan, PodSetReducer.Reduce). With one PodSet,
\* giveBack changes nothing.
\* @code: pkg/scheduler.Scheduler.computeAssignmentPlan
\* @code: pkg/scheduler/flavorassigner.PodSetReducer.Reduce
Plans(sn, w, fl) ==
    LET delta  == CountOf(w) - ReduceFloor(w)
        PS(i)  == ScanFrom(sn, w, CountOf(w) - i, fl, 1, NoAsg(w, CountOf(w) - i))
    IN  UNION {IF CanFit(p0) \/ delta = 0 THEN {p0}
               ELSE {LET idx == Search(pf, 0, delta + 1)
                     IN  IF idx > delta THEN p0 ELSE pf[idx]
                     : pf \in {g \in [0..delta -> UNION {PS(i) : i \in 0..delta}] :
                                  g[0] = p0 /\ \A i \in 1..delta : g[i] \in PS(i)}}
               : p0 \in PS(0)}

\* The flavors of a scan that skips the flavors in S.
ScanOrder(S) == SelectSeq(Setup.flavors, LAMBDA f : f \notin S)

\* The flavors that a scan can skip (model limit 4).
SkipSets ==
    IF Setup.scanState THEN {S \in SUBSET Flavors : S # Flavors} ELSE {{}}

\* The possible nominations of w at the start of a cycle.
\* @code: pkg/scheduler.Scheduler.nominateWorkload
\* @code: pkg/scheduler.Scheduler.getAssignments
Nominations(w) == UNION {Plans(Snap0, w, ScanOrder(S)) : S \in SkipSets}

-----------------------------------------------------------------------------
(* The scheduling cycle (Scheduler.schedule)                               *)

\* w waits in its queue: no reservation, no cache entry, not finished.
Queued(w) == ~reserved[w] /\ ~finished[w] /\ ~InCache(w)

\* The possible sets of heads (model limit 3).
HeadSets ==
    {H \in SUBSET {w \in W : Queued(w)} :
        /\ H # {}
        /\ \A c \in CQs : Cardinality({w \in H : QueueOf(w) = c}) <= 1}

\* The possible sets of entries: one nomination for each head.
RECURSIVE EntrySets(_)
EntrySets(H) ==
    IF H = {} THEN {{}}
    ELSE LET w == CHOOSE x \in H : TRUE
         IN  UNION {{E \cup {e} : E \in EntrySets(H \ {w})} : e \in Nominations(w)}

\* The entry a comes before the entry b (compareEntries, without second
\* passes and without the gate PrioritizePreemptorWorkloads, Alpha, off).
\* A tie keeps any order (model limit 3).
\* @code: pkg/scheduler.compareEntries
Before(a, b) ==
    \/ a.borrow < b.borrow
    \/ a.borrow = b.borrow /\ Prio(a.w) > Prio(b.w)

\* The orders of the entries E that the classical iterator can give.
Orders(E) ==
    {s \in [1..Cardinality(E) -> E] :
        /\ \A e \in E : \E i \in DOMAIN s : s[i] = e
        /\ \A i, j \in DOMAIN s : i < j => ~Before(s[j], s[i])}

\* The state of a cycle: the cache usage at the start (base), the usage
\* booked in the snapshot, the Workloads that earlier entries preempt
\* (preemptedWorkloads), and the entries that the scheduler assumes.
Acc0 == [base      |-> CacheUsage,
         booked    |-> [c \in CQs |-> [f \in Flavors |-> 0]],
         preempted |-> {},
         admit     |-> {}]

\* The snapshot with the booked usage.
SnapOf(acc) ==
    [u    |-> [c \in CQs |-> [f \in Flavors |-> acc.base[c][f] + acc.booked[c][f]]],
     gone |-> {}]

\* The cycle books q Pods for the entry e (bookUsage, AddUsage).
\* @code: pkg/scheduler.bookUsage
Book(acc, e, q) ==
    [acc EXCEPT !.booked[QueueOf(e.w)][e.f] = @ + q]

\* The Workloads that the fit check of the entry e removes from the
\* snapshot (simulatePreemptions): the targets of the earlier entries and
\* of e, also for an entry in the mode Fit. This is the code behavior of
\* the open finding S1 (see the header).
\* @code: pkg/scheduler.simulatePreemptions
FitsRemoves(acc, e) == acc.preempted \cup e.targets

\* The entry e fits in the snapshot of the cycle (checkFits,
\* ClusterQueueSnapshot.Fits).
\* @code: pkg/scheduler.fits
\* @code: pkg/cache/scheduler.ClusterQueueSnapshot.Fits
FitsNow(acc, e) ==
    e.n <= Available(SimRemove(SnapOf(acc), FitsRemoves(acc, e)).u, QueueOf(e.w), e.f)

\* The quota that an entry in the mode Preempt without targets reserves in
\* the snapshot (quotaResourcesToReserve).
\* @code: pkg/scheduler.quotaResourcesToReserve
ToReserve(acc, e) ==
    LET c   == QueueOf(e.w)
        use == SnapOf(acc).u[c][e.f]
        nom == Setup.nominal[c][e.f]
        bl  == BorrowingLimitOf(c, e.f)
    IN  IF e.borrow > 0
        THEN IF HasLimit(bl) THEN Max(0, Min(e.n, nom + LimitOf(bl) - use)) ELSE e.n
        ELSE Max(0, Min(e.n, nom - use))

\* An entry in the mode Preempt has no targets (blockPreempt). The cycle
\* reserves capacity unless the ClusterQueue can always reclaim
\* (reserveCapacityForUnreclaimablePreempt, CanAlwaysReclaim).
\* @code: pkg/scheduler.Scheduler.reserveCapacityForUnreclaimablePreempt
Unreclaimable(acc, e) ==
    IF Setup.reclaim[QueueOf(e.w)] = "Any" THEN acc ELSE Book(acc, e, ToReserve(acc, e))

\* The processing of the assignment a after the checks of the mode
\* NoFit and of the overlap. deferred: the recompute turned a Fit into a
\* DeferredFit.
AfterAssignment(acc, a, deferred) ==
    IF a.mode = NoFitM THEN acc
    ELSE IF a.mode = NoCandM THEN Unreclaimable(acc, a)
    ELSE IF deferred THEN Book(acc, a, a.n)
    ELSE IF a.targets \cap acc.preempted # {} \/ ~FitsNow(acc, a) THEN acc
    ELSE LET a1 == [Book(acc, a, a.n) EXCEPT !.preempted = @ \cup a.targets]
         IN  IF a.mode = FitM THEN [a1 EXCEPT !.admit = @ \cup {a}] ELSE a1

\* The targets of e overlap with the targets of an earlier entry. The
\* scheduler computes the assignment again without the earlier targets,
\* with the flavor of the nomination only (gate
\* RecomputeAssignmentUponPreemptionTargetsOverlap, Beta, on). A Fit
\* becomes a DeferredFit.
\* @code: pkg/scheduler.Scheduler.updateAssignmentIfNeeded
Recompute(acc, e) ==
    {AfterAssignment(acc, a, a.mode = FitM) :
        a \in Plans(SimRemove(SnapOf(acc), acc.preempted), e.w, <<e.f>>)}

\* The possible results of the processing of the entry e.
\* @code: pkg/scheduler.Scheduler.processEntry
\* @code: pkg/scheduler.skipOverlappingOrNoLongerFits
Process(acc, e) ==
    IF e.mode \in PreemptModes /\ e.targets \cap acc.preempted # {}
    THEN Recompute(acc, e)
    ELSE {AfterAssignment(acc, e, FALSE)}

\* The processing of the entries s from the position i.
RECURSIVE ProcessFrom(_, _, _)
ProcessFrom(s, i, acc) ==
    IF i > Len(s) THEN {acc}
    ELSE UNION {ProcessFrom(s, i + 1, a) : a \in Process(acc, s[i])}

\* The entry of w in the set A of admitted entries.
EntryOf(A, w) == CHOOSE e \in A : e.w = w

\* One scheduling cycle. The scheduler assumes the admitted entries in the
\* cache (assumeWorkload). The cycle writes nothing to the API server: the
\* admission patch is the step Patch. An entry that is not admitted goes
\* back to its queue.
\* @code: pkg/scheduler.Scheduler.schedule
\* @code: pkg/scheduler.Scheduler.nominate
\* @code: pkg/scheduler.Scheduler.assumeWorkload
\* @code: pkg/scheduler.makeClassicalIterator
Cycle ==
    \E H \in HeadSets :
    \E E \in EntrySets(H) :
    \E s \in Orders({e \in E : e.mode # NoFitM}) :
    \E acc \in ProcessFrom(s, 1, Acc0) :
        LET A   == acc.admit
            new == {e.w : e \in A}
        IN  /\ A # {}
            /\ grant'  = [w \in W |-> IF w \in new THEN EntryOf(A, w).n ELSE grant[w]]
            /\ flavor' = [w \in W |-> IF w \in new THEN EntryOf(A, w).f ELSE flavor[w]]
            /\ UNCHANGED <<wlVars, jobVars>>

\* The admission patch of an assumed Workload commits: QuotaReserved,
\* Admitted (no AdmissionChecks) and status.admission with the count and
\* the flavor of the cache entry. It clears Evicted.
\* @code: pkg/scheduler.Scheduler.admit
\* @code: pkg/scheduler.Scheduler.patchWorkloadAdmission
Patch(w) ==
    /\ InCache(w) /\ ~reserved[w] /\ ~finished[w]
    /\ reserved'  = [reserved  EXCEPT ![w] = TRUE]
    /\ admission' = [admission EXCEPT ![w] = grant[w]]
    /\ evicted'   = [evicted   EXCEPT ![w] = FALSE]
    /\ UNCHANGED <<finished, jobVars, schedVars>>

-----------------------------------------------------------------------------
(* The contract                                                            *)

\* The contract with the facts of this spec. The contract has one
\* ClusterQueue and one flavor, so its quota is TotalQuota. Admitted is
\* the same fact as QuotaReserved without AdmissionChecks. A Workload is
\* always active, created and not deleted.
Contract == INSTANCE Lifecycle WITH
    Workloads        <- W,
    Quota            <- TotalQuota,
    AdmissionChecks  <- FALSE,
    WorkloadDeletion <- FALSE,
    ElasticSlices    <- <<>>,
    count            <- [w \in W |-> CountOf(w)],
    active           <- [w \in W |-> TRUE],
    admitted         <- reserved,
    deleting         <- [w \in W |-> FALSE],
    created          <- [w \in W |-> TRUE],
    replFor          <- [w \in W |-> "none"],
    checks           <- [w \in W |-> [c \in {} |-> "Pending"]]

ContractSpec == Contract!RefinementSpec

-----------------------------------------------------------------------------
(* The other components. Each step reuses the contract step and keeps the  *)
(* cache, except the steps that free the quota.                            *)

\* A component evicts a Workload with a reservation: a preemption, or
\* another reason (model limit 2).
\* @env: model: the evictors are in the Preemption and Controllers specs
\*       (Preemptor.IssuePreemptions, workload.Evict).
Evict(w) ==
    /\ Setup.evictions
    /\ Contract!Evict(w)
    /\ UNCHANGED schedVars

\* The job reconciler starts the Job, with spec.parallelism set to the
\* admitted count.
\* @code: pkg/controller/jobframework.JobReconciler.startJob
\* @code: pkg/controller/jobs/job.Job.RunWithPodSetsInfo
StartJob(w) ==
    /\ Contract!StartJob(w)
    /\ UNCHANGED schedVars

\* The job reconciler stops the Job of an evicted Workload, and restores
\* spec.parallelism.
\* @code: pkg/controller/jobframework.JobReconciler.stopJob
\* @code: pkg/controller/jobs/job.Job.RestorePodSetsInfo
StopJob(w) ==
    /\ Contract!StopJob(w)
    /\ UNCHANGED schedVars

\* The job reconciler releases the quota of an evicted Workload after its
\* Job stops. The event handler removes the cache entry.
\* @code: pkg/controller/jobframework.JobReconciler.reconcileEvicted
\* @code: pkg/cache/scheduler.Cache.DeleteWorkload
ReleaseAfterEviction(w) ==
    /\ Contract!ReleaseAfterEviction(w)
    /\ grant'  = [grant  EXCEPT ![w] = 0]
    /\ flavor' = [flavor EXCEPT ![w] = NoFlavor]

\* The job reconciler sets Finished for a done Job. The cache drops the
\* finished Workload.
\* @code: pkg/controller/jobframework.JobReconciler.ReconcileGenericJob
\* @code: pkg/workload.Finish
MarkFinished(w) ==
    /\ Contract!MarkFinished(w)
    /\ grant'  = [grant  EXCEPT ![w] = 0]
    /\ flavor' = [flavor EXCEPT ![w] = NoFlavor]

\* @env: kubernetes: the Job controller creates a Pod, up to
\*       spec.parallelism (Controller.manageJob).
PodStart(j) ==
    /\ Contract!PodStart(j)
    /\ UNCHANGED schedVars

\* @env: kubernetes: the Job controller deletes a Pod of a suspended Job.
PodStop(j) ==
    /\ Contract!PodStop(j)
    /\ UNCHANGED schedVars

\* @env: kubernetes: the Pods of the Job complete, and the Job gets a
\*       terminal condition.
JobComplete(j) ==
    /\ Contract!JobComplete(j)
    /\ UNCHANGED schedVars

-----------------------------------------------------------------------------
(* Specification                                                           *)

Init ==
    /\ reserved    = [w \in W |-> FALSE]
    /\ admission   = [w \in W |-> 0]
    /\ evicted     = [w \in W |-> FALSE]
    /\ finished    = [w \in W |-> FALSE]
    /\ suspended   = [w \in W |-> TRUE]
    /\ jobDone     = [w \in W |-> FALSE]
    /\ parallelism = [w \in W |-> CountOf(w)]
    /\ running     = [w \in W |-> 0]
    /\ grant       = [w \in W |-> 0]
    /\ flavor      = [w \in W |-> NoFlavor]

\* All Workloads are finished: the expected terminal state.
Done == \A w \in W : finished[w]

\* @env: model: the run ends; TLC needs a step that stutters.
Terminate == Done /\ UNCHANGED vars

\* The steps of the Workload w and of its Job, without the cycle.
WorkloadStep(w) ==
    \/ Patch(w) \/ StartJob(w) \/ PodStart(w) \/ JobComplete(w) \/ MarkFinished(w)
    \/ Evict(w) \/ StopJob(w) \/ PodStop(w) \/ ReleaseAfterEviction(w)

Next ==
    \/ Cycle
    \/ \E w \in W : WorkloadStep(w)
    \/ Terminate

Spec == Init /\ [][Next]_vars

\* Without evictions (Setup.evictions = FALSE), the components keep
\* working. The cycle needs only weak fairness: a Workload that fits stays
\* able to fit until a cycle admits it or another one.
FairSpec ==
    /\ Spec
    /\ WF_vars(Cycle)
    /\ \A w \in W : WF_vars(WorkloadStep(w))

-----------------------------------------------------------------------------
(* Invariants                                                              *)

TypeOK ==
    /\ reserved    \in [W -> BOOLEAN]
    /\ admission   \in [W -> 0..MaxCount]
    /\ evicted     \in [W -> BOOLEAN]
    /\ finished    \in [W -> BOOLEAN]
    /\ suspended   \in [W -> BOOLEAN]
    /\ jobDone     \in [W -> BOOLEAN]
    /\ parallelism \in [W -> 1..MaxCount]
    /\ running     \in [W -> 0..MaxCount]
    /\ grant       \in [W -> 0..MaxCount]
    /\ flavor      \in [W -> Flavors \cup {NoFlavor}]

\* No tree uses more than its quota: the usage of a root node for a
\* flavor is at most its subtree quota. For a ClusterQueue without a
\* Cohort: its usage is at most its nominal quota.
\* Origin: upstream intent (the quota of a Cohort is the sum of what its
\* members lend; Available is never above the free quota).
CohortQuotaSafety ==
    \A n \in Nodes, f \in Flavors :
        Parent(n) = NoParent => NodeUsage(CacheUsage, n, f) <= SQ[n][f]

\* A node never uses more than its subtree quota plus its borrowingLimit.
\* Origin: upstream intent (the API of borrowingLimit: "the max amount of
\* quota for the [flavor, resource] combination that this ClusterQueue is
\* allowed to borrow from the unused quota of other ClusterQueues").
BorrowingLimitSafety ==
    \A n \in Nodes, f \in Flavors :
        Parent(n) # NoParent /\ HasLimit(Setup.borrowingLimit[n][f]) =>
            NodeUsage(CacheUsage, n, f) <= SQ[n][f] + LimitOf(Setup.borrowingLimit[n][f])

\* The other ClusterQueues of a tree never use the quota that a
\* ClusterQueue does not lend (nominal - lendingLimit). This form does not
\* use the tree formulas.
\* Origin: upstream intent (the API of lendingLimit: "the max amount of
\* unused quota for the [flavor, resource] combination that this
\* ClusterQueue can lend to other ClusterQueues in the same Cohort").
\* The quota that the ClusterQueue c does not lend for f, read from the
\* setup: nominal - lendingLimit, or 0 without a lendingLimit.
Kept(c, f) ==
    IF HasLimit(Setup.lendingLimit[c][f])
    THEN Max(0, Setup.nominal[c][f] - LimitOf(Setup.lendingLimit[c][f]))
    ELSE 0

LendingLimitSafety ==
    \A c \in CQs, f \in Flavors :
        SumOver([d \in (TreeOf(c) \cap CQs) \ {c} |-> CacheUsage[d][f]],
                (TreeOf(c) \cap CQs) \ {c})
            <= TreeNominal(c, f) - Kept(c, f)

\* A cache entry has a flavor and a count between minCount and count.
\* Origin: upstream intent (KEP-420, partial admission: "the number of
\* pods ... between minCount and count").
GrantWithinBounds ==
    \A w \in W :
        /\ InCache(w) <=> flavor[w] # NoFlavor
        /\ InCache(w) => grant[w] \in MinCountOf(w)..CountOf(w)

\* The cache charges each Workload with a reservation that is not finished,
\* with the admitted count. The usage of the API server is at most the
\* usage of the cache.
\* Origin: observed behavior (the event handler adds the reserved Workload
\* to the cache; Controllers checks the same rule with the informer lag).
CacheCoversReservations ==
    \A w \in W :
        /\ reserved[w] /\ ~finished[w] => grant[w] = admission[w]
        /\ finished[w] => ~InCache(w)

\* The lemmas of IndInv after TypeOK and the contract.
IndLemmas ==
    /\ GrantWithinBounds
    /\ CacheCoversReservations

\* The inductive invariant.
IndBody ==
    /\ Contract!IndBody
    /\ IndLemmas
    /\ CohortQuotaSafety
    /\ BorrowingLimitSafety
    /\ LendingLimitSafety

IndInv == TypeOK /\ IndBody

-----------------------------------------------------------------------------
(* The contract properties, for the .cfg files                             *)

ContractQuotaSafety            == Contract!QuotaSafety
ContractCapacitySafety         == Contract!CapacitySafety
ContractRunOnlyWithinAdmission == Contract!RunOnlyWithinAdmission
ContractRunOnlyWhenAdmitted    == Contract!RunOnlyWhenAdmitted
ContractConditionsConsistent   == Contract!ConditionsConsistent
ContractFinishedIsTerminal     == Contract!FinishedIsTerminal
ContractUnchargeOnlyWhenDrained == Contract!UnchargeOnlyWhenDrained
ContractProgress               == Contract!Progress

=============================================================================
