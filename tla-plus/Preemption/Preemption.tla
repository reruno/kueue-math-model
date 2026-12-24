------------------------------ MODULE Preemption ------------------------------
(***************************************************************************)
(* Preemption: level 3 of the model.                                       *)
(*                                                                         *)
(* How the Kueue scheduler selects and evicts preemption targets, and how  *)
(* the evictions complete:                                                 *)
(*   - The scheduling cycle: the queue manager gives one head for each     *)
(*     ClusterQueue (StartCycle). The scheduler processes the heads in the *)
(*     entry order (compareEntries). An entry that fits gets a reservation *)
(*     (ReserveEntry). An entry that does not fit searches preemption      *)
(*     targets (Targets) and issues them (PreemptEntry), waits for the     *)
(*     preemptions of an earlier entry (DeferEntry), or goes back to the   *)
(*     queue (RequeueEntry).                                               *)
(*   - The target search of the classical algorithm: the candidates in the *)
(*     ClusterQueue of the preemptor (withinClusterQueue) and in the other *)
(*     ClusterQueues of the Cohort that borrow (reclaimWithinCohort,       *)
(*     borrowWithinCohort), the six segments of the candidate order, the   *)
(*     attempts with and without borrowing, the walk with the validity     *)
(*     check, and the fill-back.                                           *)
(*   - The eviction write of each target (IssueEviction), and the          *)
(*     preemptor that stays at the head of its ClusterQueue (sticky).      *)
(*   - The job reconciler stops the Job of a target and releases its quota *)
(*     (the steps of the contract). Then the preemptor can fit.            *)
(*                                                                         *)
(* Level of detail: the scheduler decision. Each step sees the current     *)
(* state, as in Lifecycle. The informer copy, the cache, the async         *)
(* admission patch and the expectations store of the preemptor are in      *)
(* Controllers. The findings of Controllers about an eviction from an      *)
(* older copy (5, 10, 12, 13, 14) stay there: here the eviction write sees *)
(* the current Workload, and it writes nothing if the target is finished   *)
(* (SkipEviction).                                                         *)
(*                                                                         *)
(* This spec refines Lifecycle (ContractSpec). The quota of the contract   *)
(* is the sum of the nominal quotas of the ClusterQueues: they form one    *)
(* Cohort, and no ClusterQueue has a borrowing limit or a lending limit,   *)
(* so the Cohort can lend all unused quota.                                *)
(*                                                                         *)
(* Abstraction:                                                            *)
(*   - One ResourceFlavor and one resource. One Pod uses one unit. Each    *)
(*     Workload has one PodSet and its own batch/v1 Job. The Scheduler     *)
(*     spec models the flavor assignment and the Cohort quota in depth;    *)
(*     this spec keeps its own small quota operators (SimTotal,            *)
(*     SimCQUsage, QuotaFits).                                             *)
(*   - The model has no reservation time and no UID. TLC checks every      *)
(*     order of the candidates with the same segment and priority, and     *)
(*     every order of the entries with the same key (Orders,               *)
(*     EntryOrders).                                                       *)
(*   - The queue order timestamp is the creation time (Rank). The model    *)
(*     has no eviction by a PodsReady timeout or an AdmissionCheck, which  *)
(*     can change it.                                                      *)
(*   - The head of a ClusterQueue is its sticky preemptor if it is         *)
(*     pending, else any pending Workload of the ClusterQueue. This covers *)
(*     the inadmissible list of BestEffortFIFO, which skips a Workload     *)
(*     until a requeue trigger. A cycle can also leave out a ClusterQueue  *)
(*     (HeadSets). All Workloads exist in Init, so this also covers a      *)
(*     Workload that a user creates later.                                 *)
(*                                                                         *)
(* Open findings. The code differs from the contract in the case below.    *)
(* The code behavior is a named operator, and the correct configurations   *)
(* override it. A finding configuration keeps the code behavior and must   *)
(* fail. The report is a draft in findings/.                               *)
(*   S1. ReserveFits: an entry in the mode Fit fits in the snapshot        *)
(*       without the targets of the earlier entries of the cycle, but the  *)
(*       targets still hold their quota. The entry takes the quota that    *)
(*       a target frees beyond the need of its preemptor, and the charged  *)
(*       quota of the Cohort exceeds the nominal quota until the target    *)
(*       releases it. It breaks the contract QuotaSafety. Override:        *)
(*       ReserveFitsWithTargets. Configuration:                            *)
(*       finding-fit-uses-preempted-quota. It is the same code behavior    *)
(*       as finding S1 of Scheduler, so it has the same name; here the     *)
(*       preemptor reclaims quota in the Cohort.                           *)
(*                                                                         *)
(* Model limits (each one removes behaviors; 4 also adds some):            *)
(*   1. One Cohort with one level, no borrowing limit, no lending limit,   *)
(*      no Fair Sharing, no Admission Fair Sharing, no configurable        *)
(*      preemption (ConfigurablePreemptions, Alpha, off), no TAS, no       *)
(*      PrioritizePreemptorWorkloads (Alpha, off).                         *)
(*   2. The evictions come only from preemption. No deactivation, no       *)
(*      deletion, no stop of a queue, no failed start of a Job.            *)
(*   3. The key "borrows" of the entry order (compareEntries) is exact for *)
(*      an entry that fits. For an entry that needs preemption, Kueue uses *)
(*      the borrowing after the preemptions of the oracle; the model takes *)
(*      both values (EntryOrders).                                         *)
(*   4. The nomination and the processing of an entry see the current      *)
(*      state, plus the usage that the earlier entries of the cycle        *)
(*      booked. Kueue uses one snapshot for the cycle, so it sees a        *)
(*      release during the cycle only in the next cycle.                   *)
(*   5. No second pass, no preemption gate. (The refill pass needs Fair    *)
(*      Sharing.)                                                          *)
(*   6. No partial preemption (PartialPreemption, Alpha, off): the         *)
(*      contract has no step that shrinks an admission (docs/              *)
(*      preemption.md).                                                    *)
(*                                                                         *)
(* Kueue ref: kubernetes-sigs/kueue                                        *)
(*   e79c27d20973ccf21853e6f220e5789a8e42dab4 (main, 2026-12-23).          *)
(* Feature gates: the defaults of that ref. ClassicalPreemptionCandidate-  *)
(* OrderCache (Beta, on): the candidate order of the cache iterator.       *)
(* PrioritySortingWithinCohort (Beta, on): the priority in the entry       *)
(* order. RecomputeAssignmentUponPreemptionTargetsOverlap (Beta, on): the  *)
(* recompute of an entry whose targets overlap (PreemptEntry, DeferEntry). *)
(* Wiki (background; the code is the truth):                               *)
(*   https://github.com/reruno/kueue-llm-wiki/blob/main/wiki/preemption.md *)
(*                                                                         *)
(* Comments: "Origin:" as in Lifecycle. The fields @code, @env, @writes    *)
(* and @not-modeled link this spec to the Kueue code (docs/annotations.md).*)
(***************************************************************************)
\* The Kueue code below writes a fact of this spec, and the spec has no
\* step for it on purpose.
\* @not-modeled: pkg/controller/core.WorkloadReconciler.reconcileInactive:
\*       the evictions of this spec come only from preemption (model
\*       limit 2). Controllers models the deactivation.
\* @not-modeled: pkg/controller/core.WorkloadReconciler.reconcileQuotaReserved:
\*       no eviction by a PodsReady timeout or by an AdmissionCheck (model
\*       limit 2).
\* @not-modeled: pkg/scheduler.Scheduler.issueMigration: no Concurrent
\*       Admission.
\* @not-modeled: pkg/scheduler/preemption/config: no configurable
\*       preemption (model limit 1).
\* @not-modeled: pkg/scheduler/preemption/fairsharing: no Fair Sharing
\*       (model limit 1).
\* @not-modeled: pkg/scheduler/preemption.Preemptor.partiallyPreempt: no
\*       partial preemption (model limit 6).
\* @not-modeled: pkg/controller/elasticjobs.elasticJobUngater.releaseReclaimedQuota:
\*       no partial preemption (model limit 6).

EXTENDS Naturals, FiniteSets, Sequences, KueueUtils

CONSTANTS
    Workloads,        \* The Workloads. Each one belongs to its own Job.
    CQs,              \* The ClusterQueues. If there are two or more, they
                      \* form one Cohort.
    CQOf(_),          \* CQOf(w): the ClusterQueue of w (through its
                      \* LocalQueue).
    Nominal(_),       \* Nominal(c): the nominal quota of the ClusterQueue c,
                      \* in Pods.
    Prio(_),          \* Prio(w): the effective priority of w (the model
                      \* uses only priorities in Nat).
    Rank(_),          \* Rank(w): the queue order timestamp of w (the
                      \* creation time). A lower rank is older.
    MaxCount,         \* The largest Pod count of one Workload.
    AdmissionChecks,  \* TRUE if the ClusterQueues have AdmissionChecks.
    WithinCQPolicy,   \* spec.preemption.withinClusterQueue of all
                      \* ClusterQueues: "Never", "LowerPriority" or
                      \* "LowerOrNewerEqualPriority".
    ReclaimPolicy,    \* spec.preemption.reclaimWithinCohort: "Never",
                      \* "LowerPriority" or "Any".
    BorrowPolicy,     \* spec.preemption.borrowWithinCohort.policy: "Never"
                      \* or "LowerPriority".
    BorrowMaxPriority \* borrowWithinCohort.maxPriorityThreshold. A value
                      \* at or above the largest priority has the effect of
                      \* no threshold.

ASSUME
    /\ Workloads # {} /\ CQs # {}
    /\ \A w \in Workloads : CQOf(w) \in CQs /\ Prio(w) \in Nat /\ Rank(w) \in Nat
    /\ \A v, w \in Workloads : v # w => Rank(v) # Rank(w)
    /\ \A c \in CQs : Nominal(c) \in Nat
    /\ MaxCount \in Nat \ {0}
    /\ AdmissionChecks \in BOOLEAN
    /\ WithinCQPolicy \in {"Never", "LowerPriority", "LowerOrNewerEqualPriority"}
    /\ ReclaimPolicy \in {"Never", "LowerPriority", "Any"}
    /\ BorrowPolicy \in {"Never", "LowerPriority"}
    /\ BorrowMaxPriority \in Nat

\* The value of issuer and of sticky[c] when they name no Workload.
None == "none"

\* The nominal quota of the Cohort: the quota of the contract.
TotalNominal == SumOver([c \in CQs |-> Nominal(c)], CQs)

ASSUME MaxCount <= TotalNominal

VARIABLES
    \* The Workload object.
    \* @writes: api kueue.x-k8s.io/Workload
    count,      \* count[w]: spec.podSets[0].count.
    reserved,   \* reserved[w]: QuotaReserved=True.
    admission,  \* admission[w]: the Pod count in status.admission; 0 if unset.
    admitted,   \* admitted[w]: Admitted=True.
    evicted,    \* evicted[w]: Evicted=True.
    finished,   \* finished[w]: Finished=True.
    \* The Job object.
    \* @writes: api batch/Job
    suspended,  \* suspended[w]: the Job of w is stopped (Job.IsSuspended).
    jobDone,    \* jobDone[w]: the Job of w has a terminal condition.
    \* The Pods.
    \* @writes: api core/Pod
    running,    \* running[w]: the active Pods of the Job of w.
    \* The scheduling cycle (the local variables of Scheduler.schedule).
    \* @writes: none: the scheduler keeps the entries of the cycle, the
    \*       snapshot usage that the entries booked, and the targets of the
    \*       entries (preemptedWorkloads) in local variables.
    cycle,      \* cycle: the entries of the cycle that the scheduler did not
                \* process yet, in the entry order. <<>>: no cycle runs.
    booked,     \* booked: the entries of this cycle that booked their usage
                \* in the snapshot without a reservation: a preemptor, or
                \* an entry that waits for the preemptions of an earlier
                \* entry (bookUsage).
    cyclePreempted, \* cyclePreempted: the targets of the entries of this
                \* cycle (preemptedWorkloads).
    \* The call of IssuePreemptions for the current entry.
    \* @writes: none: the parallel eviction writes of
    \*       Preemptor.IssuePreemptions.
    issuing,    \* issuing: the targets whose eviction write is not done yet.
    issuer,     \* issuer: the preemptor of the writes in issuing; None if
                \* issuing is empty.
    \* The preemptor of each ClusterQueue in the queue manager.
    \* @writes: call pkg/cache/queue.preemptorWorkload.set
    \* @writes: call pkg/cache/queue.preemptorWorkload.clear
    sticky      \* sticky[c]: the Workload that the queue keeps at the head of
                \* the BestEffortFIFO ClusterQueue c after it issued
                \* preemptions (preemptorWorkload); None if there is none.

wlVars    == <<count, reserved, admission, admitted, evicted, finished>>
jobVars   == <<suspended, jobDone, running>>
cycleVars == <<cycle, booked, cyclePreempted>>
schedVars == <<cycleVars, issuing, issuer, sticky>>
vars      == <<wlVars, jobVars, schedVars>>

\* The contract. The quota of the contract is the nominal quota of the
\* Cohort. The facts that this spec does not change have their initial
\* value: all Workloads are active and exist, no Workload is deleted, and
\* no Job is elastic. Without partial admission, spec.parallelism of each
\* Job is the count of its Workload.
Contract == INSTANCE Lifecycle WITH
    Quota            <- TotalNominal,
    WorkloadDeletion <- FALSE,
    ElasticSlices    <- <<>>,
    active           <- [x \in Workloads |-> TRUE],
    deleting         <- [x \in Workloads |-> FALSE],
    created          <- [x \in Workloads |-> TRUE],
    replFor          <- [x \in Workloads |-> "none"],
    parallelism      <- count

-----------------------------------------------------------------------------
(* Derived facts                                                           *)

\* The facts of the contract, with the same meaning here.
Charged(w) == Contract!Charged(w)
Pending(w) == Contract!Pending(w)

\* The quota that each Workload uses in the scheduler cache: its admission
\* while it has a reservation and is not finished (an evicted Workload
\* keeps it until the release).
ChargeFn == [w \in Workloads |-> Contract!Charge(w)]

\* The range of a sequence.
Range(s) == {s[i] : i \in DOMAIN s}

\* The sequences that list each element of the finite set S once.
Perms(S) ==
    LET n == Cardinality(S)
    IN  {s \in [1..n -> S] : \A i, k \in 1..n : i # k => s[i] # s[k]}

\* There is a Cohort: the ClusterQueues have a parent (HasParent).
HasParent == Cardinality(CQs) > 1

-----------------------------------------------------------------------------
(* The snapshot of the scheduler                                           *)

\* The usage of the ClusterQueue c in the snapshot without the Workloads of
\* R (the candidates that the search removed), plus the usage that the
\* entries of this cycle booked.
\* @code: pkg/cache/scheduler.Snapshot.RemoveWorkload
\* @code: pkg/cache/scheduler.Snapshot.AddUsage
SimCQUsage(c, R) ==
    SumOver(ChargeFn, {v \in Workloads \ R : CQOf(v) = c})
    + SumOver(count, {v \in booked : CQOf(v) = c})

\* The usage of the Cohort in the same snapshot.
SimTotal(R) == SumOver(ChargeFn, Workloads \ R) + SumOver(count, booked)

\* The ClusterQueue c uses more than its nominal quota in the snapshot
\* without R (it is not IsWithinNominalInResources).
\* @code: pkg/cache/scheduler.IsWithinNominalInResources
BorrowingCQ(c, R) == SimCQUsage(c, R) > Nominal(c)

\* The preemptor p fits in the snapshot without R. The Cohort has the
\* available quota (ClusterQueueSnapshot.Available: without limits, the
\* nominal quota of the Cohort minus its usage). If the attempt does not
\* allow borrowing (b = FALSE), p must also fit in the nominal quota of
\* its ClusterQueue (BorrowingWith).
\* @code: pkg/scheduler/preemption.workloadQuotaFits
QuotaFits(p, R, b) ==
    LET c == CQOf(p) IN
    /\ count[p] <= TotalNominal - SimTotal(R)
    /\ b \/ SimCQUsage(c, R) + count[p] <= Nominal(c)

-----------------------------------------------------------------------------
(* The target search of the classical algorithm                            *)
(* (Preemptor.getTargets with classicalPreemptionStrategy). R0 is the set  *)
(* of Workloads that the snapshot does not have: {} in the first search,   *)
(* and the targets of the earlier entries of the cycle in the recompute of *)
(* an overlap (simulateOtherPreemptions).                                  *)

\* The candidate t passes the preemption policy pol for the preemptor p.
\* @code: pkg/scheduler/preemption/policy.SatisfiesPreemptionPolicy
SatisfiesPolicy(p, t, pol) ==
    CASE pol = "LowerPriority"             -> Prio(t) < Prio(p)
      [] pol = "LowerOrNewerEqualPriority" ->
             \/ Prio(t) < Prio(p)
             \/ Prio(t) = Prio(p) /\ Rank(p) < Rank(t)
      [] pol = "Any"                       -> TRUE
      [] OTHER                             -> FALSE

\* The preemptor p has a hierarchical advantage: it fits in the nominal
\* quota of its ClusterQueue (QuantitiesFitInQuota of the ClusterQueue).
\* With one level of Cohort, only the ClusterQueue counts.
\* @code: pkg/cache/scheduler.QuantitiesFitInQuota
Advantage(p, R0) == SimCQUsage(CQOf(p), R0) + count[p] <= Nominal(CQOf(p))

\* The candidate priority is not below the threshold of borrowWithinCohort.
\* @code: pkg/scheduler/preemption/classical.isAboveBorrowingThreshold
AboveBorrowingThreshold(t, p) ==
    Prio(t) >= Prio(p) \/ Prio(t) > BorrowMaxPriority

\* The variant of the candidate t for the preemptor p: "WithinCQ",
\* "Hierarchy", "ReclaimWithoutBorrowing", "ReclaimWhileBorrowing" or
\* "Never". A Workload of another ClusterQueue is a candidate only if its
\* ClusterQueue borrows (collectCandidatesForHierarchicalReclaim).
\* @code: pkg/scheduler/preemption/classical.classifyPreemptionVariant
\* @code: pkg/scheduler/preemption/classical.collectHierarchicalReclaimCQs
\* @code: pkg/scheduler/preemption/classical.collectSameQueueCQ
Variant(p, t, R0) ==
    IF CQOf(t) = CQOf(p) THEN
        IF WithinCQPolicy # "Never" /\ SatisfiesPolicy(p, t, WithinCQPolicy)
        THEN "WithinCQ" ELSE "Never"
    ELSE IF ~HasParent \/ ReclaimPolicy = "Never" \/ ~BorrowingCQ(CQOf(t), R0)
              \/ ~SatisfiesPolicy(p, t, ReclaimPolicy) THEN "Never"
    ELSE IF Advantage(p, R0) THEN "Hierarchy"
    ELSE IF BorrowPolicy = "Never" \/ AboveBorrowingThreshold(t, p)
    THEN "ReclaimWithoutBorrowing"
    ELSE "ReclaimWhileBorrowing"

\* The candidates of p: the Workloads with a reservation in the snapshot
\* (also the evicted ones that keep their quota) whose variant is not
\* "Never".
Candidates(p, R0) ==
    {t \in Workloads \ R0 : Charged(t) /\ t # p /\ Variant(p, t, R0) # "Never"}

\* The sort key of a candidate: the segment (evicted first; then the
\* hierarchy, the priority and the same-queue candidates), then the lower
\* priority first.
\* @code: pkg/scheduler/preemption/classical.newCacheCandidateIterator
\* @code: pkg/scheduler/preemption/policy.CandidatesOrdering
SortKey(p, t, R0) ==
    LET v == Variant(p, t, R0)
        g == IF v = "Hierarchy" THEN 1 ELSE IF v = "WithinCQ" THEN 3 ELSE 2
    IN  <<IF evicted[t] THEN g ELSE g + 3, Prio(t)>>

KeyLeq(a, b) == a[1] < b[1] \/ (a[1] = b[1] /\ a[2] <= b[2])

\* The orders in which the iterator can give the candidates of p. The model
\* has no reservation time and no UID, so TLC checks every order of the
\* candidates with the same key.
Orders(p, R0) ==
    LET C == Candidates(p, R0) IN
    {s \in Perms(C) :
        \A i \in 1..(Len(s) - 1) : KeyLeq(SortKey(p, s[i], R0), SortKey(p, s[i + 1], R0))}

\* The attempts of the strategy: allowBorrowing TRUE, FALSE, or both in an
\* order.
\* @code: pkg/scheduler/preemption.classicalPreemptionStrategy
\* @code: pkg/scheduler/preemption.queueUnderNominalInResourcesNeedingPreemption
Attempts(p, R0) ==
    LET C       == Candidates(p, R0)
        noOther == \A t \in C : CQOf(t) = CQOf(p)
        noHier  == \A t \in C : Variant(p, t, R0) # "Hierarchy"
    IN  IF noOther THEN <<TRUE>>
        ELSE IF /\ BorrowPolicy = "Never" /\ noHier
                /\ SimCQUsage(CQOf(p), R0) < Nominal(CQOf(p))
             THEN <<FALSE, TRUE>>
             ELSE <<TRUE, FALSE>>

\* The iterator gives the candidate t in the attempt b, after it removed
\* the candidates in R: a candidate of the same ClusterQueue always; a
\* candidate of another ClusterQueue only while that ClusterQueue borrows,
\* and a ReclaimWithoutBorrowing candidate only if the attempt does not
\* allow borrowing.
\* @code: pkg/scheduler/preemption/classical.cacheCandidateIterator.advanceToEligible
\* @code: pkg/scheduler/preemption/classical.isAnyNodeBelowAncestorWithinNominal
Valid(p, t, b, R0, R) ==
    \/ CQOf(t) = CQOf(p)
    \/ /\ ~(b /\ Variant(p, t, R0) = "ReclaimWithoutBorrowing")
       /\ BorrowingCQ(CQOf(t), R)

RECURSIVE FillBackFrom(_, _, _, _, _, _)
\* The fill-back: from the second-to-last target down to the first, put a
\* target back if p still fits without its eviction. S is the target set
\* so far.
\* @code: pkg/scheduler/preemption.fillBackWorkloads
FillBackFrom(p, b, R0, tg, k, S) ==
    IF k < 1 THEN S
    ELSE IF QuotaFits(p, R0 \cup (S \ {tg[k]}), b)
         THEN FillBackFrom(p, b, R0, tg, k - 1, S \ {tg[k]})
         ELSE FillBackFrom(p, b, R0, tg, k - 1, S)

RECURSIVE WalkFrom(_, _, _, _, _, _)
\* The walk of one attempt: take the valid candidates of the order s from
\* position i, until p fits. tg: the candidates taken so far. The result
\* is the target set after the fill-back, or {} if p never fits.
\* @code: pkg/scheduler/preemption.PreemptionStrategy.searchTargets
WalkFrom(p, s, b, R0, i, tg) ==
    IF i > Len(s) THEN {}
    ELSE IF ~Valid(p, s[i], b, R0, R0 \cup Range(tg))
         THEN WalkFrom(p, s, b, R0, i + 1, tg)
         ELSE LET tg2 == Append(tg, s[i]) IN
              IF QuotaFits(p, R0 \cup Range(tg2), b)
              THEN FillBackFrom(p, b, R0, tg2, Len(tg2) - 1, Range(tg2))
              ELSE WalkFrom(p, s, b, R0, i + 1, tg2)

RECURSIVE SearchFrom(_, _, _, _, _)
\* The first attempt that finds targets wins.
\* @code: pkg/scheduler/preemption.Preemptor.getTargets
SearchFrom(p, s, R0, bs, i) ==
    IF i > Len(bs) THEN {}
    ELSE LET T == WalkFrom(p, s, bs[i], R0, 1, <<>>)
         IN  IF T # {} THEN T ELSE SearchFrom(p, s, R0, bs, i + 1)

\* The targets of p for the candidate order s; {} if there are none.
Targets(p, s, R0) == SearchFrom(p, s, R0, Attempts(p, R0), 1)

-----------------------------------------------------------------------------
(* The scheduling cycle                                                    *)

\* The pending Workloads of the ClusterQueue c.
PendingIn(c) == {w \in Workloads : CQOf(w) = c /\ Pending(w)}

\* The Workloads that the queue manager can give as the head of c: its
\* sticky preemptor if it is pending, else any pending Workload (the
\* inadmissible list of BestEffortFIFO skips a Workload until a requeue
\* trigger, see the abstraction in the header).
\* @code: pkg/cache/queue.Manager.Heads
\* @code: pkg/cache/queue.preemptorWorkload.stickyMatches
HeadsOf(c) ==
    IF sticky[c] # None /\ Pending(sticky[c]) THEN {sticky[c]} ELSE PendingIn(c)

\* The sets of heads of one cycle: at most one head of each ClusterQueue
\* with a pending Workload. A ClusterQueue can give no head: its pending
\* Workloads wait in the inadmissible list or in the backoff, or the
\* Workload object does not exist yet (all Workloads exist in Init, so
\* this covers a Workload that a user creates later). A ClusterQueue with
\* a pending preemptor always gives it: the scheduler requeued it at once
\* (RequeueReasonPendingPreemption is immediate), and the heap puts it
\* first.
HeadSets ==
    LET Cs == {c \in CQs : HeadsOf(c) # {}}
        Ss == {c \in CQs : sticky[c] # None /\ Pending(sticky[c])}
    IN  {Range(f) : f \in UNION {{g \in [D -> Workloads] : \A c \in D : g[c] \in HeadsOf(c)} :
                                  D \in {X \in SUBSET Cs : Ss \subseteq X}}}

\* The nominations of the head p at the start of the cycle (the assignment
\* of the flavor assigner, and the targets of the preemptor). An entry is
\* a record: the Workload w, fit (the mode Fit), and the targets. An entry
\* that does not fit and has no targets has the mode NoFit, or the mode
\* Preempt without candidates. Nothing is booked at the start of a cycle.
\* @code: pkg/scheduler.Scheduler.nominateWorkload
\* @code: pkg/scheduler/flavorassigner.FlavorAssigner.fitsResourceQuota
Nominations(p) ==
    IF QuotaFits(p, {}, TRUE)
    THEN {[w |-> p, fit |-> TRUE, targets |-> {}]}
    ELSE {[w |-> p, fit |-> FALSE, targets |-> T] :
              T \in {Targets(p, s, {}) : s \in Orders(p, {})}}

\* The entry key "borrows" of the entry e (compareEntries, step 2). For an
\* entry that fits, the assignment borrows if w does not fit in the
\* nominal quota of its ClusterQueue. For an entry that needs preemption,
\* Kueue uses the borrowing after the preemptions; the model takes both
\* values (model limit 3).
\* @code: pkg/scheduler/flavorassigner.Assignment.Borrows
BorrowKeys(e) ==
    IF e.fit
    THEN {SimCQUsage(CQOf(e.w), {}) + count[e.w] > Nominal(CQOf(e.w))}
    ELSE BOOLEAN

\* The entry a comes before or with the entry b: no borrowing first, then
\* the higher priority, then the older queue order timestamp.
\* @code: pkg/scheduler.compareEntries
EntryLeq(a, b, bk) ==
    \/ ~bk[a] /\ bk[b]
    \/ bk[a] = bk[b] /\ Prio(a.w) > Prio(b.w)
    \/ bk[a] = bk[b] /\ Prio(a.w) = Prio(b.w) /\ Rank(a.w) <= Rank(b.w)

\* The orders of the set E of entries of one cycle.
EntryOrders(E) ==
    {s \in Perms(E) :
        \E bk \in [E -> BOOLEAN] :
            /\ \A e \in E : bk[e] \in BorrowKeys(e)
            /\ \A i \in 1..(Len(s) - 1) : EntryLeq(s[i], s[i + 1], bk)}

\* The sets of entries for the heads H: one nomination for each head.
EntrySets(H) ==
    {Range(f) : f \in {g \in [H -> UNION {Nominations(p) : p \in H}] :
                           \A p \in H : g[p] \in Nominations(p)}}

\* The scheduler starts a cycle: it takes the heads, nominates them, and
\* orders the entries. The last cycle and its preemption writes are done.
\* @code: pkg/scheduler.Scheduler.schedule
\* @code: pkg/scheduler.Scheduler.nominate
\* @code: pkg/scheduler.makeClassicalIterator
StartCycle ==
    /\ cycle = <<>> /\ issuing = {}
    /\ \E H \in HeadSets \ {{}} :
           \E E \in EntrySets(H) : \E s \in EntryOrders(E) : cycle' = s
    /\ UNCHANGED <<wlVars, jobVars, booked, cyclePreempted, issuing, issuer, sticky>>

\* The end of the entry: the next entry, and the bookkeeping of the cycle.
\* B and P are the booked entries and the targets after this entry.
AdvanceCycle(B, P) ==
    /\ cycle' = Tail(cycle)
    /\ booked' = IF Tail(cycle) = <<>> THEN {} ELSE B
    /\ cyclePreempted' = IF Tail(cycle) = <<>> THEN {} ELSE P

\* The queue forgets p as the preemptor of its ClusterQueue.
ClearSticky(p) ==
    IF sticky[CQOf(p)] = p THEN [sticky EXCEPT ![CQOf(p)] = None] ELSE sticky

\* The scheduler can process the next entry: the preemption writes of the
\* last entry are done.
EntryReady == cycle # <<>> /\ issuing = {}

\* The targets of the entry e overlap the targets of an earlier entry of
\* the cycle (preemptedWorkloads.HasAny).
Overlaps(e) == e.targets \cap cyclePreempted # {}

\* The usage of the entry e fits in the snapshot without the targets of
\* the cycle and its own targets (checkFits).
\* @code: pkg/scheduler.fits
EntryFits(e, T) == QuotaFits(e.w, cyclePreempted \cup T, TRUE)

\* The targets of the recompute after an overlap: the search in the
\* snapshot without the targets of the cycle (simulateOtherPreemptions).
\* @code: pkg/scheduler.simulateOtherPreemptions
RecomputedTargets(p) == {Targets(p, s, cyclePreempted) : s \in Orders(p, cyclePreempted)}

\* The check of the scheduler before it reserves quota for an entry in the
\* mode Fit: the entry fits in the snapshot without the targets of the
\* earlier entries of the cycle (checkFits removes preemptedWorkloads for
\* every mode). These targets still hold their quota until the job
\* reconciler releases it, and the preemptors booked only what they need.
\* So an entry that fits can take the rest of the quota of a target, and
\* the quota of the Cohort is overcommitted while the target stops. This
\* is open finding S1 (the same as S1 of Scheduler). The correct
\* configurations override it (MCPreemption: ReserveFitsWithTargets).
\* @code: pkg/scheduler.entry.checkFits
\* @code: pkg/scheduler.simulatePreemptions
ReserveFits(e) == EntryFits(e, {})

\* The entry fits. The scheduler reserves quota for it: one status patch
\* with QuotaReserved and the admission, and Admitted without
\* AdmissionChecks. The check of the scheduler is ReserveFits, not the
\* contract check Fits, so that a difference shows as a violation of
\* ContractQuotaSafety. The Workload leaves the queue, and the queue
\* forgets it as the preemptor (ClusterQueue.delete). In Kueue, the event
\* handler does this after the reservation; the model merges it into this
\* step, because the queue gives no head before it.
\* @code: pkg/scheduler.Scheduler.admit
\* @code: pkg/scheduler.Scheduler.assumeWorkload
\* @code: pkg/cache/queue.ClusterQueue.delete
ReserveEntry ==
    LET e == Head(cycle) IN
    /\ EntryReady
    /\ e.fit /\ ReserveFits(e)
    /\ Contract!SetReservation(e.w, count[e.w])
    /\ UNCHANGED <<count, finished, jobVars>>
    /\ AdvanceCycle(booked, cyclePreempted)
    /\ sticky' = ClearSticky(e.w)
    /\ UNCHANGED <<issuing, issuer>>

\* The preemptor issues its targets T: the targets of the nomination, or
\* of the recompute after an overlap. It books its usage, and the queue
\* keeps it at the head of its ClusterQueue
\* (RequeueReasonPendingPreemption). IssuePreemptions writes nothing for a
\* target that is already evicted.
\* @code: pkg/scheduler.Scheduler.processEntry
\* @code: pkg/scheduler.Scheduler.issuePreemptions
\* @code: pkg/scheduler.bookUsage
\* @code: pkg/cache/queue.ClusterQueue.requeueIfNotPresent
IssueTargets(p, T) ==
    /\ issuing' = {t \in T : ~evicted[t]}
    /\ issuer' = IF issuing' = {} THEN None ELSE p
    /\ AdvanceCycle(booked \cup {p}, cyclePreempted \cup T)
    /\ sticky' = [sticky EXCEPT ![CQOf(p)] = p]
    /\ UNCHANGED <<wlVars, jobVars>>

PreemptEntry ==
    LET e == Head(cycle) IN
    /\ EntryReady
    /\ ~e.fit /\ e.targets # {}
    /\ IF ~Overlaps(e)
       THEN EntryFits(e, e.targets) /\ IssueTargets(e.w, e.targets)
       ELSE /\ ~EntryFits(e, {})
            /\ \E T \in RecomputedTargets(e.w) : T # {} /\ IssueTargets(e.w, T)

\* The targets of the entry overlap, and the entry fits after the
\* preemptions of the earlier entries (DeferredFit). It books its usage
\* and waits (RequeueReasonPendingPreemption).
\* @code: pkg/scheduler.Scheduler.updateAssignmentIfNeeded
\* @code: pkg/scheduler.deferUntilPreemptionsComplete
\* @code: pkg/cache/queue.ClusterQueue.requeueIfNotPresent
DeferEntry ==
    LET e == Head(cycle) IN
    /\ EntryReady
    /\ Overlaps(e) /\ EntryFits(e, {})
    /\ AdvanceCycle(booked \cup {e.w}, cyclePreempted)
    /\ sticky' = [sticky EXCEPT ![CQOf(e.w)] = e.w]
    /\ UNCHANGED <<wlVars, jobVars, issuing, issuer>>

\* The entry goes back to the queue with a reason other than
\* PendingPreemption, so the queue does not keep it as the preemptor:
\*   - NoFit, or Preempt without candidates (blockPreempt);
\*   - the recompute after an overlap finds no targets;
\*   - the entry no longer fits after the earlier entries of the cycle
\*     booked their usage (skipOverlappingOrNoLongerFits).
\* @code: pkg/scheduler.Scheduler.blockPreempt
\* @code: pkg/scheduler.skipOverlappingOrNoLongerFits
\* @code: pkg/scheduler.Scheduler.requeueAndUpdate
\* @code: pkg/cache/queue.ClusterQueue.requeueIfNotPresent
RequeueEntry ==
    LET e == Head(cycle) IN
    /\ EntryReady
    /\ \/ e.fit /\ ~ReserveFits(e)
       \/ ~e.fit /\ e.targets = {}
       \/ ~e.fit /\ e.targets # {} /\ ~Overlaps(e) /\ ~EntryFits(e, e.targets)
       \/ Overlaps(e) /\ ~EntryFits(e, {}) /\ {} \in RecomputedTargets(e.w)
    /\ AdvanceCycle(booked, cyclePreempted)
    /\ sticky' = ClearSticky(e.w)
    /\ UNCHANGED <<wlVars, jobVars, issuing, issuer>>

\* The preemptor evicts the target t: Evicted=True with the reason
\* Preempted. The quota stays reserved until the job reconciler releases
\* it. Each target is its own write (the writes run in parallel).
\* @code: pkg/scheduler/preemption.Preemptor.IssuePreemptions
\* @code: pkg/workload.Evict
IssueEviction(t) ==
    /\ t \in issuing
    /\ Contract!Evict(t)
    /\ issuing' = issuing \ {t}
    /\ issuer' = IF issuing' = {} THEN None ELSE issuer
    /\ UNCHANGED <<cycleVars, sticky, jobVars>>

\* The target t finished before its eviction write, because its Job
\* completed. This spec keeps the contract here: the write does not change
\* a finished Workload. In Kueue, the write from the older copy of the
\* cache applies (open finding 12 of Controllers, PreemptApplies); this
\* spec does not repeat it.
\* @code: pkg/scheduler/preemption.Preemptor.IssuePreemptions
SkipEviction(t) ==
    /\ t \in issuing /\ finished[t]
    /\ issuing' = issuing \ {t}
    /\ issuer' = IF issuing' = {} THEN None ELSE issuer
    /\ UNCHANGED <<wlVars, jobVars, cycleVars, sticky>>

-----------------------------------------------------------------------------
(* The job reconciler, the Workload reconciler and the Job controller: the *)
(* steps of the contract.                                                  *)

\* @code: pkg/controller/core.WorkloadReconciler.syncAdmittedCondition
AdmitAfterChecks(w) == Contract!AdmitAfterChecks(w) /\ UNCHANGED schedVars

\* @code: pkg/controller/jobframework.JobReconciler.reconcileSuspendedJob
\* @code: pkg/controller/jobframework.JobReconciler.startJob
StartJob(w) == Contract!StartJob(w) /\ UNCHANGED schedVars

\* The job reconciler stops the Job of an evicted Workload.
\* @code: pkg/controller/jobframework.JobReconciler.reconcileEvicted
\* @code: pkg/controller/jobframework.JobReconciler.stopJob
\* @code: pkg/controller/jobs/job.Job.Stop
StopJob(w) == Contract!StopJob(w) /\ UNCHANGED schedVars

\* The job reconciler releases the quota of an evicted Workload after its
\* Job stopped. The Workload goes back to the queue.
\* @code: pkg/controller/jobframework.JobReconciler.reconcileEvicted
\* @code: pkg/workload.ReleaseQuotaAfterEviction
ReleaseAfterEviction(w) == Contract!ReleaseAfterEviction(w) /\ UNCHANGED schedVars

\* @code: pkg/controller/jobframework.JobReconciler.reconcileFinishedJob
\* @code: pkg/workload.Finish
MarkFinished(w) == Contract!MarkFinished(w) /\ UNCHANGED schedVars

\* @env: kubernetes: the Job controller creates a Pod, and the Pod runs.
PodStart(w) == Contract!PodStart(w) /\ UNCHANGED schedVars

\* @env: kubernetes: the Job controller deletes a Pod of a suspended Job.
PodStop(w) == Contract!PodStop(w) /\ UNCHANGED schedVars

\* @env: kubernetes: the Pods complete, and the Job gets a terminal
\*       condition.
JobComplete(w) == Contract!JobComplete(w) /\ UNCHANGED schedVars

-----------------------------------------------------------------------------
(* Specification                                                           *)

Init ==
    /\ count     \in [Workloads -> 1..MaxCount]
    /\ reserved  = [w \in Workloads |-> FALSE]
    /\ admission = [w \in Workloads |-> 0]
    /\ admitted  = [w \in Workloads |-> FALSE]
    /\ evicted   = [w \in Workloads |-> FALSE]
    /\ finished  = [w \in Workloads |-> FALSE]
    /\ suspended = [w \in Workloads |-> TRUE]
    /\ jobDone   = [w \in Workloads |-> FALSE]
    /\ running   = [w \in Workloads |-> 0]
    /\ cycle = <<>> /\ booked = {} /\ cyclePreempted = {}
    /\ issuing = {} /\ issuer = None
    /\ sticky = [c \in CQs |-> None]

\* All Workloads are finished.
Done == \A w \in Workloads : finished[w]

\* @env: model: all Workloads are finished, and TLC needs a step that
\*       stutters.
Terminate == Done /\ UNCHANGED vars

\* The steps of the scheduler.
SchedulerStep ==
    \/ StartCycle \/ ReserveEntry \/ PreemptEntry \/ DeferEntry \/ RequeueEntry
    \/ \E t \in Workloads : IssueEviction(t) \/ SkipEviction(t)

\* The steps of the reconcilers and of the Job controller for w.
JobStep(w) ==
    \/ AdmitAfterChecks(w) \/ StartJob(w) \/ StopJob(w) \/ ReleaseAfterEviction(w)
    \/ MarkFinished(w) \/ PodStart(w) \/ PodStop(w) \/ JobComplete(w)

Next ==
    \/ SchedulerStep
    \/ \E w \in Workloads : JobStep(w)
    \/ Terminate

Spec == Init /\ [][Next]_vars

-----------------------------------------------------------------------------
(* Invariants                                                              *)

\* The entries of a cycle: a Workload, the mode Fit, and the targets.
Entries == [w : Workloads, fit : BOOLEAN, targets : SUBSET Workloads]

\* The sequences of entries with at most one entry of each ClusterQueue:
\* the possible values of cycle.
CycleSeqs ==
    UNION {{s \in [1..n -> Entries] :
               \A i, k \in 1..n : i # k => CQOf(s[i].w) # CQOf(s[k].w)} :
           n \in 0..Cardinality(CQs)}

TypeOK ==
    /\ count     \in [Workloads -> 1..MaxCount]
    /\ reserved  \in [Workloads -> BOOLEAN]
    /\ admission \in [Workloads -> 0..MaxCount]
    /\ admitted  \in [Workloads -> BOOLEAN]
    /\ evicted   \in [Workloads -> BOOLEAN]
    /\ finished  \in [Workloads -> BOOLEAN]
    /\ suspended \in [Workloads -> BOOLEAN]
    /\ jobDone   \in [Workloads -> BOOLEAN]
    /\ running   \in [Workloads -> 0..MaxCount]
    /\ cycle \in CycleSeqs
    /\ booked \subseteq Workloads /\ cyclePreempted \subseteq Workloads
    /\ issuing \subseteq Workloads /\ issuer \in Workloads \cup {None}
    /\ sticky \in [CQs -> Workloads \cup {None}]

\* The preemptor evicts a Workload only if the preemption policy of its
\* ClusterQueue allows it: a Workload of the same ClusterQueue under
\* withinClusterQueue, a Workload of another ClusterQueue under
\* reclaimWithinCohort. This restates the API documentation of the
\* policies, independent of SatisfiesPolicy.
\* Origin: upstream intent (the API documentation of
\* ClusterQueuePreemption: "LowerPriority: if the pending Workload fits
\* within the nominal quota of its ClusterQueue, only preempt Workloads in
\* the cohort that have lower priority than the pending Workload").
PolicyAllows(p, t) ==
    LET pol == IF CQOf(t) = CQOf(p) THEN WithinCQPolicy ELSE ReclaimPolicy
    IN  \/ pol = "Any"
        \/ pol = "LowerPriority" /\ Prio(t) < Prio(p)
        \/ pol = "LowerOrNewerEqualPriority" /\
               (Prio(t) < Prio(p) \/ (Prio(t) = Prio(p) /\ Rank(p) < Rank(t)))

PreemptsPerPolicy ==
    [][\A t \in Workloads :
          ~evicted[t] /\ evicted'[t] => issuer # None /\ PolicyAllows(issuer, t)]_vars

\* The lemmas of the scheduler. Each one is true in every reachable state.

\* The entries of a cycle are pending. A target of an entry keeps its
\* reservation until its eviction: the scheduler nominated it with a
\* charge, and only a preemption evicts. The entries that booked usage are
\* pending; outside a cycle, nothing is booked.
BookedLemma ==
    /\ \A i \in DOMAIN cycle :
           /\ Pending(cycle[i].w)
           /\ cycle[i].w \notin cycle[i].targets
           /\ cycle[i].fit => cycle[i].targets = {}
           /\ \A t \in cycle[i].targets : reserved[t] \/ evicted[t]
    /\ \A w \in booked : Pending(w)
    /\ cycle = <<>> => booked = {} /\ cyclePreempted = {}

\* An entry that booked its usage is not an entry any more, and an entry is
\* not a target: the scheduler nominated the targets with a charge, and
\* the entries are pending. Without it,
\* the scheduler can reserve quota for a booked entry, which is then not
\* pending (MCPreemption.broken-inductive-lemma.cfg).
CycleLemma ==
    \A i \in DOMAIN cycle :
        /\ cycle[i].w \notin booked \cup cyclePreempted
        /\ \A k \in DOMAIN cycle : cycle[k].w \notin cycle[i].targets

\* The writes of IssuePreemptions belong to a pending preemptor, and each
\* target still has its reservation: it is not evicted yet, or it is
\* finished (SkipEviction). The other targets of the cycle are evicted or
\* finished.
IssuingLemma ==
    /\ (issuing = {}) <=> (issuer = None)
    /\ issuer # None => Pending(issuer) /\ issuer \notin issuing
    /\ \A t \in issuing : reserved[t] /\ (~evicted[t] \/ finished[t])
    /\ \A t \in cyclePreempted \ issuing : evicted[t] \/ finished[t]

\* The sticky preemptor of a ClusterQueue is a Workload of that
\* ClusterQueue.
StickyLemma == \A c \in CQs : sticky[c] # None => CQOf(sticky[c]) = c

SchedulerLemma == BookedLemma /\ CycleLemma /\ IssuingLemma /\ StickyLemma

\* The contract invariants, under their own names.
ContractQuotaSafety            == Contract!QuotaSafety
ContractCapacitySafety         == Contract!CapacitySafety
ContractRunOnlyWithinAdmission == Contract!RunOnlyWithinAdmission
ContractRunOnlyWhenAdmitted    == Contract!RunOnlyWhenAdmitted
ContractConditionsConsistent   == Contract!ConditionsConsistent

\* An inductive invariant: TypeOK, the lemmas of the contract (IndBody of
\* Lifecycle) and the lemmas of the scheduler.
\* MCPreemption.inductive.cfg checks it.
IndInv == TypeOK /\ Contract!IndBody /\ SchedulerLemma

-----------------------------------------------------------------------------
(* Refinement of the contract and the properties of steps                  *)

\* Every behavior of this spec is a behavior of Lifecycle.
\* Origin: the three-level plan (docs/roadmap.md).
ContractSpec == Contract!RefinementSpec

ContractFinishedIsTerminal      == Contract!FinishedIsTerminal
ContractUnchargeOnlyWhenDrained == Contract!UnchargeOnlyWhenDrained

-----------------------------------------------------------------------------
(* Temporal properties                                                     *)

\* No preemption loop: a run has a finite number of evictions. The Workloads
\* and their priorities are fixed, and only a preemption evicts, so an
\* endless run of evictions is a loop of preemptions. The property needs no
\* fairness: a run that stops makes no more evictions.
\* Origin: upstream intent (issue #2821, an endless preemption loop with
\* borrowWithinCohort; the workspace rule that a new eviction trigger
\* cannot loop).
PreemptionsStop ==
    <>[][\A t \in Workloads : evicted'[t] => evicted[t]]_vars

\* The fairness of the steps that complete an eviction: the job reconciler
\* stops the Job and releases the quota, the Job controller deletes the
\* Pods, and the scheduler sends its eviction writes.
EvictionFairness(w) ==
    /\ WF_vars(StopJob(w))
    /\ WF_vars(PodStop(w))
    /\ WF_vars(ReleaseAfterEviction(w))
    /\ WF_vars(MarkFinished(w))
    /\ WF_vars(IssueEviction(w) \/ SkipEviction(w))

\* Under the fairness of the cleanup steps, an evicted Workload eventually
\* frees its quota, also when the scheduler preempts it.
\* Origin: upstream intent (reconcileEvicted).
ContractEvictionCompletesIfFair ==
    \A w \in Workloads : EvictionFairness(w) => Contract!EvictionCompletesFor(w)

=============================================================================
