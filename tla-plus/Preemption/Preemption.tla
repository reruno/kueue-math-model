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
(*   - Partial preemption (gate PartialPreemption, Alpha, off): the plan   *)
(*     of the search (partialPlan) shrinks an opted-in elastic Workload to *)
(*     its floor before it evicts a Workload. The shrink pass, the         *)
(*     eviction pass and the fill-back of the plan (PlanTargets).          *)
(*   - The eviction write of each target (IssueEviction), the write of the *)
(*     retained count of a partial target (IssuePartial), and the          *)
(*     preemptor that stays at the head of its ClusterQueue (sticky).      *)
(*   - The job reconciler stops the Job of a target and releases its quota *)
(*     (the steps of the contract). For a partial target, the job          *)
(*     reconciler evicts the Pods above the retained count (ReclaimPod),   *)
(*     and the elastic ungater lowers the admitted count when the Pods are *)
(*     gone (ReleaseReclaimedQuota). Then the preemptor can fit.           *)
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
(* so the Cohort can lend all unused quota. The elastic Workload (Elastic) *)
(* is the one slot of the elastic Job of the contract (ElasticSlices).     *)
(*                                                                         *)
(* Abstraction:                                                            *)
(*   - One ResourceFlavor and one resource. One Pod uses one unit. Each    *)
(*     Workload has one PodSet and its own batch/v1 Job. The Scheduler     *)
(*     spec models the flavor assignment and the Cohort quota in depth;    *)
(*     this spec keeps its own small quota operators (SimTotal,            *)
(*     SimCQUsage, QuotaFits).                                             *)
(*   - The snapshot of the search is a function: the usage of each         *)
(*     Workload in it. A removed Workload has the usage 0, and a partial   *)
(*     target has its retained count (SimulateWorkloadRemoval with a       *)
(*     Reduced copy).                                                      *)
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
(*   - The condition PartiallyPreempted is not a variable: it is True      *)
(*     while a retained count is pending (see retained).                   *)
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
(* Model limits (each one removes behaviors; 3 and 6 also add some):       *)
(*   1. One Cohort with one level, no borrowing limit, no lending limit,   *)
(*      no Fair Sharing, no Admission Fair Sharing, no configurable        *)
(*      preemption (ConfigurablePreemptions, Alpha, off), no TAS, no       *)
(*      PrioritizePreemptorWorkloads (Alpha, off).                         *)
(*   2. The evictions come only from preemption. No deactivation, no       *)
(*      deletion, no stop of a queue, no failed start of a Job.            *)
(*   3. The nomination and the processing of an entry see the current      *)
(*      state, plus the usage that the earlier entries of the cycle        *)
(*      booked. Kueue uses one snapshot for the cycle, so it sees a        *)
(*      release during the cycle only in the next cycle.                   *)
(*   4. No second pass, no preemption gate. (The refill pass needs Fair    *)
(*      Sharing.)                                                          *)
(*   5. Partial preemption: at most one Workload opts in (Elastic), as the *)
(*      contract has one elastic Job. Its Job has one slot and does not    *)
(*      scale, so a shrunk Workload does not grow back (no scale-up        *)
(*      slice). The floor (MinRetained) is at least 1: a floor of 0 needs  *)
(*      a second PodSet. No WaitForPodsReady (each Workload counts as      *)
(*      ready, hasReachedPodsReady), no MultiKueue, no                     *)
(*      PodDisruptionBudget (each Pod eviction succeeds).                  *)
(*   6. A Pod that Kueue evicts leaves running at once, as in the          *)
(*      contract (terminating Pods are out of its scope). The ungater      *)
(*      counts a terminating Pod until it is terminated, so the model can  *)
(*      release the quota of a partial target earlier than Kueue.         *)
(*                                                                         *)
(* Kueue ref: kubernetes-sigs/kueue                                        *)
(*   e79c27d20973ccf21853e6f220e5789a8e42dab4 (main, 2026-12-23).          *)
(* Feature gates: the defaults of that ref. ClassicalPreemptionCandidate-  *)
(* OrderCache (Beta, on): the candidate order of the cache iterator.       *)
(* PrioritySortingWithinCohort (Beta, on): the priority in the entry       *)
(* order. RecomputeAssignmentUponPreemptionTargetsOverlap (Beta, on): the  *)
(* recompute of an entry whose targets overlap (PreemptEntry, DeferEntry). *)
(* ElasticJobsViaWorkloadSlices (Beta, on): the elastic Workload.          *)
(* PartialPreemption (Alpha, off): the constant PartialPreemption; the     *)
(* configurations check both values.                                       *)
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
\* @not-modeled: pkg/controller/core.WorkloadReconciler.reconcileScaleDown:
\*       it writes only the condition PartiallyPreempted, which the model
\*       derives (see the abstraction in the header).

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
    BorrowMaxPriority,\* borrowWithinCohort.maxPriorityThreshold. A value
                      \* at or above the largest priority has the effect of
                      \* no threshold.
    PartialPreemption,\* The feature gate PartialPreemption (Alpha, off).
    Elastic,          \* The Workload of the one elastic Job (the
                      \* annotation kueue.x-k8s.io/elastic-job), or "none".
                      \* It opts in to partial preemption (the annotation
                      \* kueue.x-k8s.io/partial-preemption, copied to the
                      \* Workload). Its Job has one WorkloadSlice.
    MinRetained       \* spec.podSets[0].partialPreemption.minRetainedCount
                      \* of Elastic: the floor of a partial preemption.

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
    /\ PartialPreemption \in BOOLEAN
    /\ MinRetained \in 1..MaxCount

\* The value of issuer, of sticky[c] and of Elastic when they name no
\* Workload.
None == "none"

ASSUME Elastic \in Workloads \cup {None}

\* The nominal quota of the Cohort: the quota of the contract.
TotalNominal == SumOver([c \in CQs |-> Nominal(c)], CQs)

ASSUME MaxCount <= TotalNominal

\* What a partial plan leaves to a victim (keep): 0 evicts the victim
\* (keepNone), a count from MinRetained shrinks it, and KeepAll leaves it
\* as it was when the search started (keepAll). A lower value takes more.
KeepAll == MaxCount + 1

VARIABLES
    \* The Workload object.
    \* @writes: api kueue.x-k8s.io/Workload
    count,      \* count[w]: spec.podSets[0].count.
    reserved,   \* reserved[w]: QuotaReserved=True.
    admission,  \* admission[w]: the Pod count in status.admission; 0 if unset.
    admitted,   \* admitted[w]: Admitted=True.
    evicted,    \* evicted[w]: Evicted=True.
    finished,   \* finished[w]: Finished=True.
    retained,   \* retained[w]: status.admission.podSetAssignments[0].
                \* partialPreemption.retainedCount: the count that a
                \* partial preemption asked w to shrink to; 0 if unset.
                \* Kueue only lowers it, and it goes with the admission.
    \* The Job object.
    \* @writes: api batch/Job
    suspended,  \* suspended[w]: the Job of w is stopped (Job.IsSuspended).
    jobDone,    \* jobDone[w]: the Job of w has a terminal condition.
    \* The Pods.
    \* @writes: api core/Pod
    running,    \* running[w]: the active Pods of the Job of w. For the Job
                \* of Elastic, only the Pods without the scheduling gate.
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
                \* cycle (preemptedWorkloads), a target map (see
                \* IsTargetMap).
    \* The call of IssuePreemptions for the current entry.
    \* @writes: none: the parallel writes of Preemptor.IssuePreemptions.
    issuing,    \* issuing: the targets whose write is not done yet, a
                \* target map (see IsTargetMap).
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
vars      == <<wlVars, retained, jobVars, schedVars>>

\* The contract. The quota of the contract is the nominal quota of the
\* Cohort. The facts that this spec does not change have their initial
\* value: all Workloads are active and exist, and no Workload is deleted.
\* Elastic is the one slot of the elastic Job: no Job scales, so
\* spec.parallelism of each Job is the count of its Workload.
Contract == INSTANCE Lifecycle WITH
    Quota            <- TotalNominal,
    WorkloadDeletion <- FALSE,
    ElasticSlices    <- IF Elastic = None THEN <<>> ELSE <<Elastic>>,
    active           <- [x \in Workloads |-> TRUE],
    deleting         <- [x \in Workloads |-> FALSE],
    created          <- [x \in Workloads |-> TRUE],
    replFor          <- [x \in Workloads |-> "none"],
    parallelism      <- count,
    \* The spec does not track the AdmissionCheck states (the default
    \* CheckNames = {} of Lifecycle): the checks are abstract.
    checks           <- [x \in Workloads |-> [c \in {} |-> "Pending"]]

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

\* w has a partial preemption request that is not done: the admitted count
\* is above the retained count (HasPendingPreemptionRetainedCount). The
\* condition PartiallyPreempted is True in this state. Only Elastic opts
\* in (IsPartialPreemptionJob).
\* @code: pkg/workload.HasPendingPreemptionRetainedCount
\* @code: pkg/workload.IsPartialPreemptionJob
PendingShrink(w) ==
    /\ PartialPreemption /\ w = Elastic
    /\ reserved[w] /\ retained[w] # 0
    /\ Min(count[w], admission[w]) > retained[w]

-----------------------------------------------------------------------------
(* Target maps                                                             *)
(* A target map T gives each target t (DOMAIN T) what it keeps after the   *)
(* preemption: 0 for an eviction, or the retained count of a partial       *)
(* target (preemptedWorkloads, Target.PartialPreemption).                  *)

\* The empty target map: no targets.
NoTargets == [x \in {} |-> 0]

\* The target map that evicts the Workloads of the set R.
Evictions(R) == [t \in R |-> 0]

\* The targets of M and N; a target of N replaces the same target of M
\* (PreemptedWorkloads.Insert, MergeWithTargets).
\* @code: pkg/scheduler/preemption.PreemptedWorkloads.MergeWithTargets
Merge(M, N) ==
    [v \in DOMAIN M \cup DOMAIN N |-> IF v \in DOMAIN N THEN N[v] ELSE M[v]]

\* The values that a target map can give the target t.
KeepValues(t) ==
    IF PartialPreemption /\ t = Elastic THEN {0} \cup (MinRetained..(MaxCount - 1))
    ELSE {0}

\* T is a target map: a function from Workloads to their values.
IsTargetMap(T) ==
    /\ DOMAIN T \subseteq Workloads
    /\ \A t \in DOMAIN T : T[t] \in KeepValues(t)

-----------------------------------------------------------------------------
(* The snapshot of the scheduler                                           *)
(* A snapshot S is a function: S[v] is the usage of v in the snapshot.     *)

\* The snapshot with the targets of M: an evicted target is not in it, and
\* a partial target uses its retained count (the Reduced copy of
\* SimulateWorkloadRemoval).
\* @code: pkg/cache/scheduler.Snapshot.SimulateWorkloadRemoval
SnapOf(M) ==
    [v \in Workloads |-> IF v \in DOMAIN M THEN Min(M[v], ChargeFn[v]) ELSE ChargeFn[v]]

\* The snapshot S without the Workloads of R.
\* @code: pkg/cache/scheduler.Snapshot.RemoveWorkload
Without(S, R) == [v \in Workloads |-> IF v \in R THEN 0 ELSE S[v]]

\* The usage of the ClusterQueue c in the snapshot S, plus the usage that
\* the entries of this cycle booked.
\* @code: pkg/cache/scheduler.Snapshot.AddUsage
SimCQUsage(c, S) ==
    SumOver(S, {v \in Workloads : CQOf(v) = c})
    + SumOver(count, {v \in booked : CQOf(v) = c})

\* The usage of the Cohort in the same snapshot.
SimTotal(S) == SumOver(S, Workloads) + SumOver(count, booked)

\* The ClusterQueue c uses more than its nominal quota in the snapshot S
\* (it is not IsWithinNominalInResources).
\* @code: pkg/cache/scheduler.IsWithinNominalInResources
BorrowingCQ(c, S) == SimCQUsage(c, S) > Nominal(c)

\* The preemptor p fits in the snapshot S. The Cohort has the available
\* quota (ClusterQueueSnapshot.Available: without limits, the nominal
\* quota of the Cohort minus its usage). If the attempt does not allow
\* borrowing (b = FALSE), p must also fit in the nominal quota of its
\* ClusterQueue (BorrowingWith).
\* @code: pkg/scheduler/preemption.workloadQuotaFits
QuotaFits(p, S, b) ==
    LET c == CQOf(p) IN
    /\ count[p] <= TotalNominal - SimTotal(S)
    /\ b \/ SimCQUsage(c, S) + count[p] <= Nominal(c)

-----------------------------------------------------------------------------
(* The target search of the classical algorithm                            *)
(* (Preemptor.getTargets with classicalPreemptionStrategy). S0 is the      *)
(* snapshot of the search: the current usage in the first search           *)
(* (ChargeFn), and the snapshot without the targets of the earlier entries *)
(* of the cycle in the recompute of an overlap (simulateOtherPreemptions). *)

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
Advantage(p, S0) == SimCQUsage(CQOf(p), S0) + count[p] <= Nominal(CQOf(p))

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
Variant(p, t, S0) ==
    IF CQOf(t) = CQOf(p) THEN
        IF WithinCQPolicy # "Never" /\ SatisfiesPolicy(p, t, WithinCQPolicy)
        THEN "WithinCQ" ELSE "Never"
    ELSE IF ~HasParent \/ ReclaimPolicy = "Never" \/ ~BorrowingCQ(CQOf(t), S0)
              \/ ~SatisfiesPolicy(p, t, ReclaimPolicy) THEN "Never"
    ELSE IF Advantage(p, S0) THEN "Hierarchy"
    ELSE IF BorrowPolicy = "Never" \/ AboveBorrowingThreshold(t, p)
    THEN "ReclaimWithoutBorrowing"
    ELSE "ReclaimWhileBorrowing"

\* The candidates of p: the Workloads with a usage in the snapshot (also
\* the evicted ones that keep their quota) whose variant is not "Never".
Candidates(p, S0) ==
    {t \in Workloads : S0[t] > 0 /\ t # p /\ Variant(p, t, S0) # "Never"}

\* The sort key of a candidate: the segment (evicted first; then the
\* hierarchy, the priority and the same-queue candidates), then the lower
\* priority first.
\* @code: pkg/scheduler/preemption/classical.newCacheCandidateIterator
\* @code: pkg/scheduler/preemption/policy.CandidatesOrdering
SortKey(p, t, S0) ==
    LET v == Variant(p, t, S0)
        g == IF v = "Hierarchy" THEN 1 ELSE IF v = "WithinCQ" THEN 3 ELSE 2
    IN  <<IF evicted[t] THEN g ELSE g + 3, Prio(t)>>

KeyLeq(a, b) == a[1] < b[1] \/ (a[1] = b[1] /\ a[2] <= b[2])

\* The orders in which the iterator can give the candidates of p. The model
\* has no reservation time and no UID, so TLC checks every order of the
\* candidates with the same key.
Orders(p, S0) ==
    LET C == Candidates(p, S0) IN
    {s \in Perms(C) :
        \A i \in 1..(Len(s) - 1) : KeyLeq(SortKey(p, s[i], S0), SortKey(p, s[i + 1], S0))}

\* The attempts of the strategy: allowBorrowing TRUE, FALSE, or both in an
\* order.
\* @code: pkg/scheduler/preemption.classicalPreemptionStrategy
\* @code: pkg/scheduler/preemption.queueUnderNominalInResourcesNeedingPreemption
Attempts(p, S0) ==
    LET C       == Candidates(p, S0)
        noOther == \A t \in C : CQOf(t) = CQOf(p)
        noHier  == \A t \in C : Variant(p, t, S0) # "Hierarchy"
    IN  IF noOther THEN <<TRUE>>
        ELSE IF /\ BorrowPolicy = "Never" /\ noHier
                /\ SimCQUsage(CQOf(p), S0) < Nominal(CQOf(p))
             THEN <<FALSE, TRUE>>
             ELSE <<TRUE, FALSE>>

\* The iterator gives the candidate t in the attempt b, in the current
\* snapshot S: a candidate of the same ClusterQueue always; a candidate of
\* another ClusterQueue only while that ClusterQueue borrows, and a
\* ReclaimWithoutBorrowing candidate only if the attempt does not allow
\* borrowing.
\* @code: pkg/scheduler/preemption/classical.cacheCandidateIterator.advanceToEligible
\* @code: pkg/scheduler/preemption/classical.isAnyNodeBelowAncestorWithinNominal
Valid(p, t, b, S0, S) ==
    \/ CQOf(t) = CQOf(p)
    \/ /\ ~(b /\ Variant(p, t, S0) = "ReclaimWithoutBorrowing")
       /\ BorrowingCQ(CQOf(t), S)

RECURSIVE FillBackFrom(_, _, _, _, _, _)
\* The fill-back: from the second-to-last target down to the first, put a
\* target back if p still fits without its eviction. R is the target set
\* so far.
\* @code: pkg/scheduler/preemption.fillBackWorkloads
FillBackFrom(p, b, S0, tg, k, R) ==
    IF k < 1 THEN R
    ELSE IF QuotaFits(p, Without(S0, R \ {tg[k]}), b)
         THEN FillBackFrom(p, b, S0, tg, k - 1, R \ {tg[k]})
         ELSE FillBackFrom(p, b, S0, tg, k - 1, R)

RECURSIVE EvictionWalk(_, _, _, _, _, _)
\* The walk of the search without partial preemption: take the valid
\* candidates of the order s from position i, until p fits. tg: the
\* candidates taken so far. The result is the walked candidates when p
\* fits, or <<>> if p never fits. p does not fit in S0, so a walk that
\* fits takes at least one candidate.
\* @code: pkg/scheduler/preemption.PreemptionStrategy.searchTargets
EvictionWalk(p, s, b, S0, i, tg) ==
    IF i > Len(s) THEN <<>>
    ELSE IF ~Valid(p, s[i], b, S0, Without(S0, Range(tg)))
         THEN EvictionWalk(p, s, b, S0, i + 1, tg)
         ELSE LET tg2 == Append(tg, s[i]) IN
              IF QuotaFits(p, Without(S0, Range(tg2)), b) THEN tg2
              ELSE EvictionWalk(p, s, b, S0, i + 1, tg2)

\* The targets of the walk after the fill-back; {} if p never fits.
EvictionTargets(p, b, S0, walked) ==
    IF walked = <<>> THEN {}
    ELSE FillBackFrom(p, b, S0, walked, Len(walked) - 1, Range(walked))

-----------------------------------------------------------------------------
(* The partial plan (partialPlan). K is a keep function: K[v] is what the  *)
(* plan leaves to v (0, a count, or KeepAll). The snapshot of the plan is  *)
(* PlanSnap(S0, K). vs: the victims, in the order of the first offer.     *)

\* The snapshot with what the plan leaves to each Workload (setKeep).
\* @code: pkg/scheduler/preemption.partialPlan.setKeep
\* @code: pkg/scheduler/preemption.reducedInfoForPartialPreemption
PlanSnap(S0, K) == [v \in Workloads |-> Min(K[v], S0[v])]

\* The plan leaves all Workloads as they are.
KeepAllFn == [v \in Workloads |-> KeepAll]

\* Partial preemption may shrink the victim v: the gate is on, v opts in,
\* is not evicted, and uses more than its floor in the snapshot of the
\* search (PartialPreemptionPodSet).
\* @code: pkg/scheduler/preemption.shrinkablePodSet
\* @code: pkg/workload.PartialPreemptionPodSet
CanShrink(v, S0) ==
    PartialPreemption /\ v = Elastic /\ ~evicted[v] /\ S0[v] > MinRetained

\* The lowest count that the plan may shrink v to (victim.floor).
\* @code: pkg/workload.PreemptionMinRetainedCount
PlanFloor(v) == MinRetained

\* What v keeps when the preemptions in progress are done: nothing if it is
\* evicted, the retained count of an earlier partial preemption if v has
\* not shrunk to it yet, else KeepAll. A victim that cannot shrink has no
\* PodSet for the plan, so its retained count does not count here.
\* @code: pkg/scheduler/preemption.victim.inProgress
\* @code: pkg/workload.PreemptionRetainedCount
InProgress(v, S0) ==
    IF evicted[v] THEN 0
    ELSE IF CanShrink(v, S0) /\ retained[v] # 0 /\ retained[v] < S0[v] THEN retained[v]
    ELSE KeepAll

\* The least that v keeps without a new eviction (victim.shrunk).
Shrunk(v, S0) == IF CanShrink(v, S0) THEN PlanFloor(v) ELSE InProgress(v, S0)

RECURSIVE ShrinkWalk(_, _, _, _, _, _, _)
\* The walk of the shrink pass: each valid candidate of the order s is
\* offered, and the plan puts it back with Shrunk (observe, setKeep). The
\* walk goes over all candidates. The result is <<K, vs>>.
\* @code: pkg/scheduler/preemption.partialPlan.shrinkPass
\* @code: pkg/scheduler/preemption.partialPlan.observe
ShrinkWalk(p, s, b, S0, i, K, vs) ==
    IF i > Len(s) THEN <<K, vs>>
    ELSE IF ~Valid(p, s[i], b, S0, PlanSnap(S0, K))
         THEN ShrinkWalk(p, s, b, S0, i + 1, K, vs)
         ELSE ShrinkWalk(p, s, b, S0, i + 1,
                         [K EXCEPT ![s[i]] = Shrunk(s[i], S0)], Append(vs, s[i]))

\* The plan leaves k to v if p still fits then (tryKeep).
TryKeep(p, b, S0, v, k, K) ==
    IF k <= K[v] THEN K
    ELSE LET K2 == [K EXCEPT ![v] = k]
         IN  IF QuotaFits(p, PlanSnap(S0, K2), b) THEN K2 ELSE K

RECURSIVE FillA(_, _, _, _, _, _)
\* A. A victim that the plan evicted and that can shrink keeps its floor.
FillA(p, b, S0, vs, k, K) ==
    IF k < 1 THEN K
    ELSE LET v == vs[k] IN
         FillA(p, b, S0, vs, k - 1,
               IF K[v] = 0 /\ CanShrink(v, S0) THEN TryKeep(p, b, S0, v, PlanFloor(v), K) ELSE K)

RECURSIVE FillB(_, _, _, _, _, _)
\* B. A victim that the plan evicted is not evicted.
FillB(p, b, S0, vs, k, K) ==
    IF k < 1 THEN K
    ELSE LET v == vs[k] IN
         FillB(p, b, S0, vs, k - 1,
               IF K[v] = 0 THEN TryKeep(p, b, S0, v, InProgress(v, S0), K) ELSE K)

RECURSIVE Bisect(_, _, _, _, _, _)
\* The largest count below tooMany that v keeps while p still fits.
Bisect(p, b, S0, v, K, tooMany) ==
    IF K[v] + 1 >= tooMany THEN K
    ELSE LET c  == K[v] + (tooMany - K[v]) \div 2
             K2 == TryKeep(p, b, S0, v, c, K)
         IN  IF K2[v] = c THEN Bisect(p, b, S0, v, K2, tooMany)
             ELSE Bisect(p, b, S0, v, K, c)

RECURSIVE FillC(_, _, _, _, _, _)
\* C. A victim that the plan shrank does not shrink, or else shrinks to the
\* largest count that still fits.
FillC(p, b, S0, vs, k, K) ==
    IF k < 1 THEN K
    ELSE LET v  == vs[k]
             ip == InProgress(v, S0)
             K2 == TryKeep(p, b, S0, v, ip, K)
         IN  FillC(p, b, S0, vs, k - 1,
                   IF K[v] = 0 \/ K[v] >= ip THEN K
                   ELSE IF K2[v] = ip THEN K2
                   ELSE Bisect(p, b, S0, v, K, Min(S0[v], ip)))

RECURSIVE FillD(_, _, _, _, _, _)
\* D. A victim whose eviction or shrink was already in progress is left
\* out.
FillD(p, b, S0, vs, k, K) ==
    IF k < 1 THEN K
    ELSE LET v == vs[k] IN
         FillD(p, b, S0, vs, k - 1,
               IF K[v] = InProgress(v, S0) THEN TryKeep(p, b, S0, v, KeepAll, K) ELSE K)

\* The fill-back of the plan: the passes A, B, C and D over the victims,
\* each one in the reverse order.
\* @code: pkg/scheduler/preemption.partialPlan.fillBack
PlanFillBack(p, b, S0, vs, K) ==
    LET n == Len(vs) IN
    FillD(p, b, S0, vs, n, FillC(p, b, S0, vs, n, FillB(p, b, S0, vs, n,
          FillA(p, b, S0, vs, n, K))))

\* The fill-back, then a target for each victim that does not keep all:
\* an eviction (0) or a partial target (the count). NoTargets if there are
\* none. The classical strategy has no verify function.
\* @code: pkg/scheduler/preemption.partialPlan.buildTargets
BuildTargets(p, b, S0, vs, K) ==
    LET K2 == PlanFillBack(p, b, S0, vs, K)
    IN  [v \in {x \in Range(vs) : K2[x] # KeepAll} |-> K2[v]]

RECURSIVE EvictUntilFits(_, _, _, _, _, _)
\* The eviction pass evicts the targets of the search without partial
\* preemption, in the order of the walk, until p fits.
EvictUntilFits(p, b, S0, ev, i, K) ==
    IF i > Len(ev) \/ QuotaFits(p, PlanSnap(S0, K), b) THEN K
    ELSE EvictUntilFits(p, b, S0, ev, i + 1, [K EXCEPT ![ev[i]] = 0])

\* The eviction pass: the walked candidates of the search without partial
\* preemption become victims too. Each victim keeps Shrunk, and the
\* targets R of that search are evicted on top, until p fits.
\* @code: pkg/scheduler/preemption.partialPlan.evictionPass
EvictionPassTargets(p, b, S0, vs1, walked, R) ==
    LET vs == vs1 \o SelectSeq(walked, LAMBDA c : c \notin Range(vs1))
        ev == SelectSeq(walked, LAMBDA c : c \in R)
        K0 == [v \in Workloads |-> IF v \in Range(vs) THEN Shrunk(v, S0) ELSE KeepAll]
        K1 == EvictUntilFits(p, b, S0, ev, 1, K0)
    IN  IF QuotaFits(p, PlanSnap(S0, K1), b) THEN BuildTargets(p, b, S0, vs, K1)
        ELSE NoTargets

\* The targets of one attempt with the partial plan (searchTargets with a
\* plan). First the shrink pass: if a victim can shrink and p fits after
\* the shrinks, its targets win. Else the walk without partial preemption
\* and its fill-back, then the eviction pass if a victim could shrink.
\* Else the targets of the walk.
\* @code: pkg/scheduler/preemption.PreemptionStrategy.searchTargets
\* @code: pkg/scheduler/preemption.partialPlan.walkOrder
PlanTargets(p, s, b, S0) ==
    LET sh     == ShrinkWalk(p, s, b, S0, 1, KeepAllFn, <<>>)
        done   == \A i \in DOMAIN sh[2] : ~CanShrink(sh[2][i], S0)
        shrink == IF done \/ ~QuotaFits(p, PlanSnap(S0, sh[1]), b) THEN NoTargets
                  ELSE BuildTargets(p, b, S0, sh[2], sh[1])
        walked == EvictionWalk(p, s, b, S0, 1, <<>>)
        R      == EvictionTargets(p, b, S0, walked)
        ep     == EvictionPassTargets(p, b, S0, sh[2], walked, R)
    IN  IF shrink # NoTargets THEN shrink
        ELSE IF walked = <<>> THEN NoTargets
        ELSE IF ~done /\ ep # NoTargets THEN ep
        ELSE Evictions(R)

\* The targets of one attempt. Without the gate, newPartialPlan gives no
\* plan, and the search evicts the targets of the walk.
\* @code: pkg/scheduler/preemption.newPartialPlan
AttemptTargets(p, s, b, S0) ==
    IF PartialPreemption THEN PlanTargets(p, s, b, S0)
    ELSE Evictions(EvictionTargets(p, b, S0, EvictionWalk(p, s, b, S0, 1, <<>>)))

RECURSIVE SearchFrom(_, _, _, _, _)
\* The first attempt that finds targets wins.
\* @code: pkg/scheduler/preemption.Preemptor.getTargets
SearchFrom(p, s, S0, bs, i) ==
    IF i > Len(bs) THEN NoTargets
    ELSE LET T == AttemptTargets(p, s, bs[i], S0)
         IN  IF T # NoTargets THEN T ELSE SearchFrom(p, s, S0, bs, i + 1)

\* The target map of p for the candidate order s; NoTargets if there are
\* none.
Targets(p, s, S0) == SearchFrom(p, s, S0, Attempts(p, S0), 1)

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
\* a record: the Workload w, fit (the mode Fit), and the target map. An
\* entry that does not fit and has no targets has the mode NoFit, or the
\* mode Preempt without candidates. Nothing is booked at the start of a
\* cycle.
\* @code: pkg/scheduler.Scheduler.nominateWorkload
\* @code: pkg/scheduler/flavorassigner.FlavorAssigner.fitsResourceQuota
Nominations(p) ==
    IF QuotaFits(p, ChargeFn, TRUE)
    THEN {[w |-> p, fit |-> TRUE, targets |-> NoTargets]}
    ELSE {[w |-> p, fit |-> FALSE, targets |-> T] :
              T \in {Targets(p, s, ChargeFn) : s \in Orders(p, ChargeFn)}}

\* The entry key "borrows" of the entry e (compareEntries, step 2): w does
\* not fit in the nominal quota of its ClusterQueue after the targets of
\* the entry. For an entry that fits, the entry has no targets. For an
\* entry that needs preemption, the oracle of the flavor assigner runs the
\* same target search in the same snapshot, and takes the borrowing after
\* those targets (a partial target keeps its retained count).
\* @code: pkg/scheduler/flavorassigner.Assignment.Borrows
\* @code: pkg/scheduler/preemption.PreemptionOracle.SimulatePreemption
\* @code: pkg/scheduler/preemption/classical.FindHeightOfLowestSubtreeThatFits
BorrowKeys(e) ==
    {SimCQUsage(CQOf(e.w), SnapOf(e.targets)) + count[e.w] > Nominal(CQOf(e.w))}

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
    /\ cycle = <<>> /\ issuing = NoTargets
    /\ \E H \in HeadSets \ {{}} :
           \E E \in EntrySets(H) : \E s \in EntryOrders(E) : cycle' = s
    /\ UNCHANGED <<wlVars, retained, jobVars, booked, cyclePreempted, issuing,
                   issuer, sticky>>

\* The end of the entry: the next entry, and the bookkeeping of the cycle.
\* B and P are the booked entries and the target map after this entry.
AdvanceCycle(B, P) ==
    /\ cycle' = Tail(cycle)
    /\ booked' = IF Tail(cycle) = <<>> THEN {} ELSE B
    /\ cyclePreempted' = IF Tail(cycle) = <<>> THEN NoTargets ELSE P

\* The queue forgets p as the preemptor of its ClusterQueue.
ClearSticky(p) ==
    IF sticky[CQOf(p)] = p THEN [sticky EXCEPT ![CQOf(p)] = None] ELSE sticky

\* The scheduler can process the next entry: the preemption writes of the
\* last entry are done.
EntryReady == cycle # <<>> /\ issuing = NoTargets

\* The targets of the entry e overlap the targets of an earlier entry of
\* the cycle (preemptedWorkloads.HasAny).
\* @code: pkg/scheduler/preemption.PreemptedWorkloads.HasAny
Overlaps(e) == DOMAIN e.targets \cap DOMAIN cyclePreempted # {}

\* The usage of the entry e fits in the snapshot with the targets of the
\* cycle and the target map T: an evicted target is not in it, and a
\* partial target keeps its retained count (checkFits).
\* @code: pkg/scheduler.fits
\* @code: pkg/scheduler.simulatePreemptions
EntryFits(e, T) == QuotaFits(e.w, SnapOf(Merge(cyclePreempted, T)), TRUE)

\* The snapshot of the recompute after an overlap: without all targets of
\* the cycle. simulateOtherPreemptions removes each target whole, also a
\* partial target (SimulateRemovals has no Reduced copy).
\* @code: pkg/scheduler.simulateOtherPreemptions
\* @code: pkg/cache/scheduler.Snapshot.SimulateRemovals
RecomputeSnap == Without(ChargeFn, DOMAIN cyclePreempted)

\* The recompute gives the mode Fit: the entry fits in that snapshot.
\* Then the scheduler changes the mode to DeferredFit.
\* @code: pkg/scheduler.Scheduler.updateAssignmentIfNeeded
RecomputeFits(e) == QuotaFits(e.w, RecomputeSnap, TRUE)

\* The target maps of the recompute after an overlap: the search in the
\* snapshot of the recompute.
RecomputedTargets(p) == {Targets(p, s, RecomputeSnap) : s \in Orders(p, RecomputeSnap)}

\* The check of the scheduler before it reserves quota for an entry in the
\* mode Fit: the entry fits in the snapshot with the targets of the
\* earlier entries of the cycle (checkFits uses preemptedWorkloads for
\* every mode). These targets still hold their quota until the job
\* reconciler releases it, and the preemptors booked only what they need.
\* So an entry that fits can take the rest of the quota of a target, and
\* the quota of the Cohort is overcommitted while the target stops. This
\* is open finding S1 (the same as S1 of Scheduler). The correct
\* configurations override it (MCPreemption: ReserveFitsWithTargets).
\* @code: pkg/scheduler.entry.checkFits
ReserveFits(e) == EntryFits(e, NoTargets)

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
    /\ UNCHANGED <<count, finished, retained, jobVars>>
    /\ AdvanceCycle(booked, cyclePreempted)
    /\ sticky' = ClearSticky(e.w)
    /\ UNCHANGED <<issuing, issuer>>

\* The target t with the keep k needs a write: an eviction target that is
\* not evicted, or a partial target whose retained count is not set yet or
\* is above k ("Partial preemption ongoing" otherwise).
\* @code: pkg/scheduler/preemption.Preemptor.IssuePreemptions
NeedsWrite(t, k) ==
    IF k = 0 THEN ~evicted[t]
    ELSE retained[t] = 0 \/ retained[t] > k

\* The preemptor issues its target map T: the targets of the nomination,
\* or of the recompute after an overlap. It books its usage, and the queue
\* keeps it at the head of its ClusterQueue
\* (RequeueReasonPendingPreemption). IssuePreemptions writes nothing for a
\* target that needs no write (NeedsWrite).
\* @code: pkg/scheduler.Scheduler.processEntry
\* @code: pkg/scheduler.Scheduler.issuePreemptions
\* @code: pkg/scheduler.bookUsage
\* @code: pkg/cache/queue.ClusterQueue.requeueIfNotPresent
IssueTargets(p, T) ==
    LET W == {t \in DOMAIN T : NeedsWrite(t, T[t])} IN
    /\ issuing' = [t \in W |-> T[t]]
    /\ issuer' = IF W = {} THEN None ELSE p
    /\ AdvanceCycle(booked \cup {p}, Merge(cyclePreempted, T))
    /\ sticky' = [sticky EXCEPT ![CQOf(p)] = p]
    /\ UNCHANGED <<wlVars, retained, jobVars>>

\* The entry has targets. Without an overlap, it issues them if it fits
\* with them. With an overlap, the scheduler searches again in the
\* snapshot of the recompute; the entry issues the new targets if it fits
\* with them (skipOverlappingOrNoLongerFits).
PreemptEntry ==
    LET e == Head(cycle) IN
    /\ EntryReady
    /\ ~e.fit /\ e.targets # NoTargets
    /\ IF ~Overlaps(e)
       THEN EntryFits(e, e.targets) /\ IssueTargets(e.w, e.targets)
       ELSE /\ ~RecomputeFits(e)
            /\ \E T \in RecomputedTargets(e.w) :
                   T # NoTargets /\ EntryFits(e, T) /\ IssueTargets(e.w, T)

\* The targets of the entry overlap, and the entry fits after the
\* preemptions of the earlier entries (DeferredFit). It books its usage
\* and waits (RequeueReasonPendingPreemption).
\* @code: pkg/scheduler.Scheduler.updateAssignmentIfNeeded
\* @code: pkg/scheduler.deferUntilPreemptionsComplete
\* @code: pkg/cache/queue.ClusterQueue.requeueIfNotPresent
DeferEntry ==
    LET e == Head(cycle) IN
    /\ EntryReady
    /\ Overlaps(e) /\ RecomputeFits(e)
    /\ AdvanceCycle(booked \cup {e.w}, cyclePreempted)
    /\ sticky' = [sticky EXCEPT ![CQOf(e.w)] = e.w]
    /\ UNCHANGED <<wlVars, retained, jobVars, issuing, issuer>>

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
       \/ ~e.fit /\ e.targets = NoTargets
       \/ ~e.fit /\ e.targets # NoTargets /\ ~Overlaps(e) /\ ~EntryFits(e, e.targets)
       \/ /\ Overlaps(e) /\ ~RecomputeFits(e)
          /\ \E T \in RecomputedTargets(e.w) : T = NoTargets \/ ~EntryFits(e, T)
    /\ AdvanceCycle(booked, cyclePreempted)
    /\ sticky' = ClearSticky(e.w)
    /\ UNCHANGED <<wlVars, retained, jobVars, issuing, issuer>>

\* The rest of the writes after the write of the target t.
IssuingWithout(t) == [x \in DOMAIN issuing \ {t} |-> issuing[x]]

\* The preemptor evicts the target t: Evicted=True with the reason
\* Preempted. The quota stays reserved until the job reconciler releases
\* it. Each target is its own write (the writes run in parallel).
\* @code: pkg/scheduler/preemption.Preemptor.IssuePreemptions
\* @code: pkg/workload.Evict
IssueEviction(t) ==
    /\ t \in DOMAIN issuing /\ issuing[t] = 0
    /\ Contract!Evict(t)
    /\ issuing' = IssuingWithout(t)
    /\ issuer' = IF issuing' = NoTargets THEN None ELSE issuer
    /\ UNCHANGED <<retained, cycleVars, sticky, jobVars>>

\* The eviction target t finished before its eviction write, because its
\* Job completed. This spec keeps the contract here: the write does not
\* change a finished Workload. In Kueue, the write from the older copy of
\* the cache applies (open finding 12 of Controllers, PreemptApplies);
\* this spec does not repeat it.
\* @code: pkg/scheduler/preemption.Preemptor.IssuePreemptions
SkipEviction(t) ==
    /\ t \in DOMAIN issuing /\ issuing[t] = 0 /\ finished[t]
    /\ issuing' = IssuingWithout(t)
    /\ issuer' = IF issuing' = NoTargets THEN None ELSE issuer
    /\ UNCHANGED <<wlVars, retained, jobVars, cycleVars, sticky>>

\* The preemptor asks the partial target t to shrink: one status patch
\* with the retained count and PartiallyPreempted=True. The count only
\* goes down (setRetainedCount). The quota stays charged until the Pods
\* above the count are gone (ReleaseReclaimedQuota). The patch has no
\* check of Finished, so it also writes a finished Workload; nothing reads
\* it there.
\* @code: pkg/scheduler/preemption.Preemptor.partiallyPreempt
\* @code: pkg/scheduler/preemption.setRetainedCount
\* @code: pkg/workload.SetPartiallyPreemptedCondition
IssuePartial(t) ==
    /\ t \in DOMAIN issuing /\ issuing[t] # 0
    /\ retained' = [retained EXCEPT ![t] =
                       IF reserved[t] /\ (@ = 0 \/ @ > issuing[t]) THEN issuing[t] ELSE @]
    /\ issuing' = IssuingWithout(t)
    /\ issuer' = IF issuing' = NoTargets THEN None ELSE issuer
    /\ UNCHANGED <<wlVars, jobVars, cycleVars, sticky>>

-----------------------------------------------------------------------------
(* The job reconciler, the Workload reconciler and the Job controller: the *)
(* steps of the contract.                                                  *)

\* @code: pkg/controller/core.WorkloadReconciler.syncAdmittedCondition
AdmitAfterChecks(w) == Contract!AdmitAfterChecks(w) /\ UNCHANGED <<retained, schedVars>>

\* @code: pkg/controller/jobframework.JobReconciler.reconcileSuspendedJob
\* @code: pkg/controller/jobframework.JobReconciler.startJob
StartJob(w) == Contract!StartJob(w) /\ UNCHANGED <<retained, schedVars>>

\* The job reconciler stops the Job of an evicted Workload.
\* @code: pkg/controller/jobframework.JobReconciler.reconcileEvicted
\* @code: pkg/controller/jobframework.JobReconciler.stopJob
\* @code: pkg/controller/jobs/job.Job.Stop
StopJob(w) == Contract!StopJob(w) /\ UNCHANGED <<retained, schedVars>>

\* The job reconciler releases the quota of an evicted Workload after its
\* Job stopped. The Workload goes back to the queue. The retained count
\* goes with status.admission.
\* @code: pkg/controller/jobframework.JobReconciler.reconcileEvicted
\* @code: pkg/workload.ReleaseQuotaAfterEviction
ReleaseAfterEviction(w) ==
    /\ Contract!ReleaseAfterEviction(w)
    /\ retained' = [retained EXCEPT ![w] = 0]
    /\ UNCHANGED schedVars

\* @code: pkg/controller/jobframework.JobReconciler.reconcileFinishedJob
\* @code: pkg/workload.Finish
MarkFinished(w) == Contract!MarkFinished(w) /\ UNCHANGED <<retained, schedVars>>

\* The ungater removes the scheduling gate of a Pod of the elastic Job only
\* below the retained count, while a retained count is set: a Pod that the
\* Job controller creates again above it stays gated.
\* @code: pkg/controller/elasticjobs.elasticJobUngater.podsToUngate
UngateWithinRetained(w) == retained[w] = 0 \/ running[w] < retained[w]

\* @env: kubernetes: the Job controller creates a Pod, and the Pod runs.
\*       For the elastic Job, the Pod runs after the ungater removes its
\*       scheduling gate (UngateWithinRetained).
PodStart(w) ==
    /\ Contract!PodStart(w)
    /\ UngateWithinRetained(w)
    /\ UNCHANGED <<retained, schedVars>>

\* @env: kubernetes: the Job controller deletes a Pod of a suspended Job.
PodStop(w) == Contract!PodStop(w) /\ UNCHANGED <<retained, schedVars>>

\* @env: kubernetes: the Pods complete, and the Job gets a terminal
\*       condition.
JobComplete(w) == Contract!JobComplete(w) /\ UNCHANGED <<retained, schedVars>>

-----------------------------------------------------------------------------
(* The steps of a partial preemption after the request                     *)

\* The job reconciler evicts one Pod above the retained count of the
\* running Job of an admitted Workload with a pending request. The Pod
\* goes through the Eviction API: it starts to terminate and leaves
\* status.active. Each Pod is its own call (parallelize.Until). In the
\* contract, this is a Pod that an actor deletes (PodFail).
\* @code: pkg/controller/jobframework.JobReconciler.reconcilePartialPreemption
\* @code: pkg/controller/jobframework.PodsAboveTargets
\* @code: pkg/controller/jobframework.evictPodForReclaim
ReclaimPod(w) ==
    /\ PendingShrink(w)
    /\ admitted[w] /\ ~evicted[w] /\ ~finished[w]
    /\ ~suspended[w] /\ ~jobDone[w]
    /\ running[w] > retained[w]
    /\ Contract!PodFail(w)
    /\ UNCHANGED <<retained, schedVars>>

\* The admitted count after the release: the Pods that still run, but not
\* above the admitted count and not below the retained count.
\* @code: pkg/controller/elasticjobs.elasticJobUngater.releaseReclaimedQuota
ReleasedCount(w) == Max(Min(admission[w], running[w]), retained[w])

\* The elastic ungater lowers the admitted count of an admitted Workload
\* with a pending request to ReleasedCount, in one status patch. The quota
\* above it is free at once. The ungater skips a finished or evicted
\* Workload (shouldUngate, IsEvicted). In the contract, this is
\* ShrinkAdmission. The step writes the admission itself, so that a broken
\* ReleasedCount shows as a violation of the contract.
\* @code: pkg/controller/elasticjobs.elasticJobUngater.Reconcile
\* @code: pkg/controller/elasticjobs.elasticJobUngater.releaseReclaimedQuota
ReleaseReclaimedQuota(w) ==
    /\ PendingShrink(w)
    /\ admitted[w] /\ ~evicted[w] /\ ~finished[w]
    /\ ReleasedCount(w) < admission[w]
    /\ admission' = [admission EXCEPT ![w] = ReleasedCount(w)]
    /\ UNCHANGED <<count, reserved, admitted, evicted, finished, retained,
                   jobVars, schedVars>>

-----------------------------------------------------------------------------
(* Specification                                                           *)

Init ==
    /\ count     \in [Workloads -> 1..MaxCount]
    /\ reserved  = [w \in Workloads |-> FALSE]
    /\ admission = [w \in Workloads |-> 0]
    /\ admitted  = [w \in Workloads |-> FALSE]
    /\ evicted   = [w \in Workloads |-> FALSE]
    /\ finished  = [w \in Workloads |-> FALSE]
    /\ retained  = [w \in Workloads |-> 0]
    /\ suspended = [w \in Workloads |-> TRUE]
    /\ jobDone   = [w \in Workloads |-> FALSE]
    /\ running   = [w \in Workloads |-> 0]
    /\ cycle = <<>> /\ booked = {} /\ cyclePreempted = NoTargets
    /\ issuing = NoTargets /\ issuer = None
    /\ sticky = [c \in CQs |-> None]

\* All Workloads are finished.
Done == \A w \in Workloads : finished[w]

\* @env: model: all Workloads are finished, and TLC needs a step that
\*       stutters.
Terminate == Done /\ UNCHANGED vars

\* The steps of the scheduler.
SchedulerStep ==
    \/ StartCycle \/ ReserveEntry \/ PreemptEntry \/ DeferEntry \/ RequeueEntry
    \/ \E t \in Workloads : IssueEviction(t) \/ SkipEviction(t) \/ IssuePartial(t)

\* The steps of the reconcilers and of the Job controller for w.
JobStep(w) ==
    \/ AdmitAfterChecks(w) \/ StartJob(w) \/ StopJob(w) \/ ReleaseAfterEviction(w)
    \/ MarkFinished(w) \/ PodStart(w) \/ PodStop(w) \/ JobComplete(w)
    \/ ReclaimPod(w) \/ ReleaseReclaimedQuota(w)

Next ==
    \/ SchedulerStep
    \/ \E w \in Workloads : JobStep(w)
    \/ Terminate

Spec == Init /\ [][Next]_vars

-----------------------------------------------------------------------------
(* Invariants                                                              *)

\* e is an entry of a cycle: a Workload, the mode Fit, and a target map.
IsEntry(e) ==
    /\ DOMAIN e = {"w", "fit", "targets"}
    /\ e.w \in Workloads /\ e.fit \in BOOLEAN /\ IsTargetMap(e.targets)

\* The cycle is a sequence of entries, at most one of each ClusterQueue.
CycleOK ==
    /\ \E n \in 0..Cardinality(CQs) : DOMAIN cycle = 1..n
    /\ \A i \in DOMAIN cycle : IsEntry(cycle[i])
    /\ \A i, k \in DOMAIN cycle : i # k => CQOf(cycle[i].w) # CQOf(cycle[k].w)

\* The values of retained[w].
RetainedValues(w) == IF PartialPreemption /\ w = Elastic THEN 0..MaxCount ELSE {0}

TypeOK ==
    /\ count     \in [Workloads -> 1..MaxCount]
    /\ reserved  \in [Workloads -> BOOLEAN]
    /\ admission \in [Workloads -> 0..MaxCount]
    /\ admitted  \in [Workloads -> BOOLEAN]
    /\ evicted   \in [Workloads -> BOOLEAN]
    /\ finished  \in [Workloads -> BOOLEAN]
    /\ \A w \in Workloads : retained[w] \in RetainedValues(w)
    /\ suspended \in [Workloads -> BOOLEAN]
    /\ jobDone   \in [Workloads -> BOOLEAN]
    /\ running   \in [Workloads -> 0..MaxCount]
    /\ CycleOK
    /\ booked \subseteq Workloads
    /\ IsTargetMap(cyclePreempted) /\ IsTargetMap(issuing)
    /\ issuer \in Workloads \cup {None}
    /\ sticky \in [CQs -> Workloads \cup {None}]

\* The preemptor evicts or shrinks a Workload only if the preemption policy
\* of its ClusterQueue allows it: a Workload of the same ClusterQueue under
\* withinClusterQueue, a Workload of another ClusterQueue under
\* reclaimWithinCohort. This restates the API documentation of the
\* policies, independent of SatisfiesPolicy.
\* Origin: upstream intent (the API documentation of
\* ClusterQueuePreemption: "LowerPriority: if the pending Workload fits
\* within the nominal quota of its ClusterQueue, only preempt Workloads in
\* the cohort that have lower priority than the pending Workload"). For a
\* shrink: KEP-975 (keps/975-partial-preemption) and PR #14590
\* (https://github.com/kubernetes-sigs/kueue/pull/14590): the plan
\* shrinks only the candidates of the strategy.
PolicyAllows(p, t) ==
    LET pol == IF CQOf(t) = CQOf(p) THEN WithinCQPolicy ELSE ReclaimPolicy
    IN  \/ pol = "Any"
        \/ pol = "LowerPriority" /\ Prio(t) < Prio(p)
        \/ pol = "LowerOrNewerEqualPriority" /\
               (Prio(t) < Prio(p) \/ (Prio(t) = Prio(p) /\ Rank(p) < Rank(t)))

\* A step asks t to shrink: a new retained count.
NewShrink(t) == retained'[t] # 0 /\ retained'[t] # retained[t]

PreemptsPerPolicy ==
    [][\A t \in Workloads :
          (~evicted[t] /\ evicted'[t]) \/ NewShrink(t) =>
              issuer # None /\ PolicyAllows(issuer, t)]_vars

\* A partial preemption never asks a Workload to shrink below its floor.
\* Origin: upstream intent: the Workload webhook rejects a retainedCount
\* below minRetainedCount ("The target may not shrink the PodSet below
\* its configured floor", ValidateWorkloadUpdate), and KEP-975 defines
\* minRetainedCount as the smallest size of the PodSet after a partial
\* preemption.
RetainedWithinFloor ==
    \A w \in Workloads : retained[w] # 0 => retained[w] >= MinRetained

\* The lemmas of the scheduler. Each one is true in every reachable state.

\* The entries of a cycle are pending. A target of an entry keeps its
\* reservation until its eviction: the scheduler nominated it with a
\* charge, and only a preemption evicts. A partial target was not evicted
\* at the nomination (CanShrink), so it is still not evicted, or an
\* earlier entry of the cycle has it as a target. Without the last
\* conjunct, an entry issues a partial target that is evicted and has no
\* reservation. The entries that booked usage are pending; outside a
\* cycle, nothing is booked.
BookedLemma ==
    /\ \A i \in DOMAIN cycle :
           /\ Pending(cycle[i].w)
           /\ cycle[i].w \notin DOMAIN cycle[i].targets
           /\ cycle[i].fit => cycle[i].targets = NoTargets
           /\ \A t \in DOMAIN cycle[i].targets : reserved[t] \/ evicted[t]
           /\ \A t \in DOMAIN cycle[i].targets :
                  cycle[i].targets[t] # 0 =>
                      (reserved[t] /\ ~evicted[t]) \/ t \in DOMAIN cyclePreempted
    /\ \A w \in booked : Pending(w)
    /\ cycle = <<>> => booked = {} /\ cyclePreempted = NoTargets

\* An entry that booked its usage is not an entry any more, and an entry is
\* not a target: the scheduler nominated the targets with a charge, and
\* the entries are pending. Without it,
\* the scheduler can reserve quota for a booked entry, which is then not
\* pending (MCPreemption.broken-inductive-lemma.cfg).
CycleLemma ==
    \A i \in DOMAIN cycle :
        /\ cycle[i].w \notin booked \cup DOMAIN cyclePreempted
        /\ \A k \in DOMAIN cycle : cycle[k].w \notin DOMAIN cycle[i].targets

\* The writes of IssuePreemptions belong to a pending preemptor, and each
\* target still has its reservation: it is not evicted yet, or it is
\* finished (SkipEviction). The other eviction targets of the cycle are
\* evicted or finished; a partial target needs no such fact. While the
\* cycle runs, each write is for a target of the cycle with the same value
\* (IssueTargets writes both). BookedLemma needs it after an eviction.
IssuingLemma ==
    /\ (issuing = NoTargets) <=> (issuer = None)
    /\ cycle # <<>> =>
           \A t \in DOMAIN issuing :
               t \in DOMAIN cyclePreempted /\ cyclePreempted[t] = issuing[t]
    /\ issuer # None => Pending(issuer) /\ issuer \notin DOMAIN issuing
    /\ \A t \in DOMAIN issuing : reserved[t] /\ (~evicted[t] \/ finished[t])
    /\ \A t \in DOMAIN cyclePreempted \ DOMAIN issuing :
           cyclePreempted[t] = 0 => evicted[t] \/ finished[t]

\* The sticky preemptor of a ClusterQueue is a Workload of that
\* ClusterQueue.
StickyLemma == \A c \in CQs : sticky[c] # None => CQOf(sticky[c]) = c

SchedulerLemma == BookedLemma /\ CycleLemma /\ IssuingLemma /\ StickyLemma

\* The Job of a pending elastic Workload is not done. IndBody of Lifecycle
\* has this fact only for a Workload that is not a slot: a slot of a
\* larger elastic Job can be pending while the Job runs. Here the Job has
\* one slot, and the slot releases its quota only while the Job is not
\* done (ReleaseAfterEviction). Without it, MarkFinished can finish an
\* entry of the cycle, which is then not pending
\* (MCPreemption.broken-inductive-elastic-lemma.cfg).
ElasticLemma == Elastic # None /\ Pending(Elastic) => ~jobDone[Elastic]

\* The contract invariants, under their own names.
ContractQuotaSafety            == Contract!QuotaSafety
ContractCapacitySafety         == Contract!CapacitySafety
ContractRunOnlyWithinAdmission == Contract!RunOnlyWithinAdmission
ContractRunOnlyWhenAdmitted    == Contract!RunOnlyWhenAdmitted
ContractConditionsConsistent   == Contract!ConditionsConsistent

\* An inductive invariant: TypeOK, the lemmas of the contract (IndBody of
\* Lifecycle), the lemmas of the scheduler, the lemma of the elastic
\* Workload, and the floor of a partial preemption.
\* MCPreemption.inductive.cfg and MCPreemption.inductive-partial.cfg check
\* it.
IndInv ==
    TypeOK /\ Contract!IndBody /\ SchedulerLemma /\ ElasticLemma /\ RetainedWithinFloor

-----------------------------------------------------------------------------
(* Refinement of the contract and the properties of steps                  *)

\* Every behavior of this spec is a behavior of Lifecycle.
\* Origin: the three-level plan (docs/roadmap.md).
ContractSpec == Contract!RefinementSpec

ContractFinishedIsTerminal      == Contract!FinishedIsTerminal
ContractUnchargeOnlyWhenDrained == Contract!UnchargeOnlyWhenDrained

-----------------------------------------------------------------------------
(* Temporal properties                                                     *)

\* No preemption loop: a run has a finite number of evictions and of
\* shrink requests. The Workloads and their priorities are fixed, and only
\* a preemption evicts or shrinks, so an endless run of them is a loop of
\* preemptions. The property needs no fairness: a run that stops makes no
\* more evictions.
\* Origin: upstream intent (issue #2821, an endless preemption loop with
\* borrowWithinCohort; the workspace rule that a new eviction trigger
\* cannot loop).
PreemptionsStop ==
    <>[][\A t \in Workloads : (evicted'[t] => evicted[t]) /\ ~NewShrink(t)]_vars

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

\* The fairness of the steps that complete a partial preemption: the job
\* reconciler evicts the Pods above the retained count, and the ungater
\* releases the quota. An eviction of the Workload also ends the request.
ShrinkFairness(w) ==
    /\ EvictionFairness(w)
    /\ WF_vars(ReclaimPod(w))
    /\ WF_vars(ReleaseReclaimedQuota(w))

\* Under that fairness, a pending partial preemption eventually frees the
\* quota above the retained count, or the Workload is evicted and frees
\* all of it, or it finishes.
\* Origin: upstream intent: partiallyPreempt ("quota remains charged
\* until the excess Pods terminate"), and the integration test "shrinks
\* the victim to admit a preemptor, then re-grows it once the preemptor
\* leaves" of PR #14590 (test/integration/singlecluster/controller/jobs/
\* job/job_controller_partial_preemption_test.go: "draining the victim's
\* excess Pods down to the target", "releasing the quota by lowering the
\* admitted count once drained", "keeping the re-created Pods gated").
PartialPreemptionCompletesIfFair ==
    \A w \in Workloads :
        ShrinkFairness(w) => ((PendingShrink(w) /\ ~finished[w]) ~> ~PendingShrink(w) \/ finished[w])

=============================================================================
