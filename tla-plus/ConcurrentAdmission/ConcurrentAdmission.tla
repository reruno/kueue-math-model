------------------------- MODULE ConcurrentAdmission -------------------------
(***************************************************************************)
(* Concurrent Admission: level 3 of the model.                             *)
(*                                                                         *)
(* A ClusterQueue has a concurrentAdmissionPolicy. Each Workload of the    *)
(* ClusterQueue is a Parent Workload. The variant controller creates one   *)
(* Variant Workload for each ResourceFlavor of the first ResourceGroup     *)
(* (CreateVariant). A Variant can use only its own flavor. The Variants    *)
(* compete for quota in the Kueue scheduler (ReserveVariant). The Parent   *)
(* never goes to the queue, and the scheduler cache never charges it. The  *)
(* variant controller copies the admission of the admitted Variant to the  *)
(* Parent (CopyAdmission), and the job reconciler starts the Job of the    *)
(* Parent. A Variant is not a WorkloadSlice: it has its own flavor, and    *)
(* the Job belongs to the Parent.                                          *)
(*                                                                         *)
(* The migration policy (spec.concurrentAdmissionPolicy.migration.mode):   *)
(*   - TryPreferredFlavors (RetainFirst = FALSE): the variant controller   *)
(*     deactivates the Variants of less preferred flavors than the         *)
(*     admitted Variant. If a Variant of a more preferred flavor fits, the *)
(*     scheduler evicts the admitted Variant (MigrateFrom).                *)
(*   - RetainFirstAdmission (RetainFirst = TRUE): the variant controller   *)
(*     deactivates all other Variants, and the scheduler never migrates.   *)
(*                                                                         *)
(* An eviction of a Variant with a reservation makes the variant           *)
(* controller evict the Parent (EvictParentForVariant). The job reconciler *)
(* stops the Job and releases the Parent (ReleaseAfterEviction). Only then *)
(* the variant controller releases the reservation of the Variant          *)
(* (ClearVariant). So the Variant keeps its quota until the Job stops.     *)
(*                                                                         *)
(* Level of detail: as Lifecycle, each action is one atomic step of one    *)
(* component, and each component sees the current state. Each API write    *)
(* of the variant controller is its own action (rule 8). The Update and    *)
(* the Get of deactivateVariant are two steps (DeactivateVariant and       *)
(* GetAfterDeactivate), because the Get reads the Variant again. The Get   *)
(* runs also for a Variant that is already inactive.                       *)
(*                                                                         *)
(* The contract: the Parents are the Workloads of Lifecycle (one Job for   *)
(* each Parent), and the nominal quota of the contract is the sum of the   *)
(* quotas of all flavors (Contract below). The contract has one flavor, so *)
(* it cannot state the quota of each flavor. This spec states it           *)
(* (FlavorQuotaSafety, FlavorCapacitySafety, RunsOnChargedVariant).        *)
(*                                                                         *)
(* Open findings. The correct configurations turn each one off with an     *)
(* override from MCConcurrentAdmission.tla. The reports are drafts in      *)
(* findings/.                                                              *)
(*   CA1. CopyAllowed: syncAdmissionStatus copies the admission of an      *)
(*        admitted Variant also to an inactive Parent. In the same         *)
(*        reconcile, deactivateVariants deactivated the Variant, but it is *)
(*        still Admitted. The write resets Evicted, so the job reconciler  *)
(*        starts the Job of the inactive Parent. Override:                 *)
(*        CopyIfParentActive. Configuration: finding-copy-to-inactive.     *)
(*   CA2. CacheHolds: the scheduler cache drops a Variant with a           *)
(*        reservation at once when the variant controller deactivates it   *)
(*        (HasActiveQuotaReservation), also when the Job of the Parent     *)
(*        still runs on the admission of that Variant. Another Workload    *)
(*        gets the quota of the flavor. The same root cause as finding 1   *)
(*        of Controllers (deactivation-frees-cache), but here Kueue        *)
(*        deactivates the Variant without a user step. Override:           *)
(*        CacheHoldsInactive. Configuration:                               *)
(*        finding-deactivation-frees-variant.                              *)
(*   CA3. GetClears: after the Update of spec.active, deactivateVariant    *)
(*        reads the Variant again, and if it is evicted with a             *)
(*        reservation, it releases the reservation. It does not examine    *)
(*        the Parent. If the Workload reconciler evicted the Variant       *)
(*        after syncVariantEvictionStatus and before the Get, the          *)
(*        reservation of the Variant that holds the running Job is         *)
(*        released before the Job stops.                                   *)
(*        Override: GetClearsIfParentFree. Configuration:                  *)
(*        finding-get-clears-running.                                      *)
(*   CA4. AdmitVariantAllowed: with AdmissionChecks, two Variants of a     *)
(*        Parent can have a reservation at the same time (the scheduler    *)
(*        examines only the Admitted siblings), and the Workload           *)
(*        reconciler sets Admitted on each one when its checks are Ready.  *)
(*        KEP-8691: "only one Variant per Parent may be admitted".         *)
(*        Override: AdmitIfNoAdmittedSibling. Configuration:               *)
(*        finding-two-admitted.                                            *)
(*   CA5. ParentHolds: syncVariantEvictionStatus evicts the Parent for the *)
(*        eviction of any Variant with a reservation, also of a Variant    *)
(*        that does not hold the admission of the Parent (for example a    *)
(*        Variant with pending AdmissionChecks that deactivateVariants     *)
(*        deactivated). The Job of the Parent stops and starts again.      *)
(*        Override: ParentHoldsOwn. Configuration:                         *)
(*        finding-evict-for-other-variant.                                 *)
(*                                                                         *)
(* Model limits (each one removes behaviors):                              *)
(*   1. One ClusterQueue, one ResourceGroup, one resource, no Cohort. All  *)
(*      flavors have the same nominal quota (QuotaPerFlavor). The flavors  *)
(*      of the ClusterQueue and its policy do not change: no               *)
(*      deleteStaleVariants, no cleanupParentAndVariants, no               *)
(*      lastAcceptableFlavorName.                                          *)
(*   2. A Variant reserves its whole count (no partial admission, no       *)
(*      TAS), and the count of the Parent does not change.                 *)
(*   3. The preemption policy and the preemption gates are not modeled: a  *)
(*      Variant with a reservation can be evicted at any time              *)
(*      (EvictVariant). A Parent is never preempted (the cache never       *)
(*      holds it).                                                         *)
(*   4. The variant controller reads the current state at each write. The  *)
(*      list of Variants that one reconcile reads at its start is not      *)
(*      modeled, except for the Get of deactivateVariant. So CopyAdmission *)
(*      copies only when no Variant of the Parent is evicted with a        *)
(*      reservation: the model leaves out the copy of a Variant that the   *)
(*      reconcile read before its eviction (the next reconcile then evicts *)
(*      the Parent; no rule depends on it).                                *)
(*   5. No Workload deletion, no WaitForPodsReady, no queue stop, no       *)
(*      informer lag (see Controllers for these).                          *)
(*   6. The AdmissionCheck states are not modeled: with AdmissionChecks,   *)
(*      a Variant with a reservation becomes Admitted (AdmitVariant) or    *)
(*      is evicted (EvictVariant: a Retry check). A Rejected check is not  *)
(*      modeled (see the open questions in docs/concurrent-admission.md).  *)
(*   7. No queue order and no requeue backoff: the scheduler can reserve   *)
(*      any Variant that fits. ProgressSpec assumes that the queue does    *)
(*      not starve a Variant (strong fairness of ReserveVariant).          *)
(*                                                                         *)
(* Deadlock check: in Spec, DeactivateParent or ReactivateParent is        *)
(* always enabled, as in Lifecycle. ProgressSpec has no user steps and no  *)
(* disruptions, so MCConcurrentAdmission.progress.cfg checks for a         *)
(* deadlock.                                                               *)
(*                                                                         *)
(* Kueue ref: kubernetes-sigs/kueue                                        *)
(*   e79c27d20973ccf21853e6f220e5789a8e42dab4 (main, 2026-12-23).          *)
(* Feature gates: the defaults of that ref, and ConcurrentAdmission on     *)
(* (Alpha, off by default): the subsystem exists only with the gate.       *)
(* Wiki (background; the code is the truth):                               *)
(*   https://github.com/reruno/kueue-llm-wiki/blob/main/wiki/              *)
(*   concurrent-admission.md                                               *)
(***************************************************************************)
\* The Kueue code below writes a fact of this spec, and the spec has no
\* step for it on purpose.
\* @not-modeled: pkg/controller/concurrentadmission.variantReconciler.deleteStaleVariants:
\*       the flavors of the ClusterQueue and the count of the Parent do not
\*       change in the model (model limits 1 and 2).
\* @not-modeled: pkg/controller/concurrentadmission.variantReconciler.cleanupParentAndVariants:
\*       the ClusterQueue keeps its policy (model limit 1).
\* @not-modeled: pkg/controller/concurrentadmission.variantReconciler.resetParentChecks:
\*       the AdmissionCheck states are not modeled (model limit 6).
\* @not-modeled: pkg/controller/concurrentadmission.variantReconciler.openPreemptionGate:
\*       the preemption gates are not modeled (model limit 3).
\* @not-modeled: pkg/controller/core.WorkloadReconciler.setConcurrentAdmissionParentLabel:
\*       each Workload of the model is a Parent from the start.

EXTENDS Naturals, FiniteSets, Sequences, KueueUtils

CONSTANTS
    Parents,         \* The Parent Workloads. Each one belongs to its own Job.
    FlavorOrder,     \* The flavors of resourceGroups[0] of the ClusterQueue,
                     \* in their order: the first one is the most preferred.
                     \* A .cfg file sets it with an override, because a .cfg
                     \* file has no tuples.
    QuotaPerFlavor,  \* The nominal quota of each flavor, in Pods.
    MaxCount,        \* The largest Pod count of one Parent.
    AdmissionChecks, \* TRUE if the ClusterQueue has AdmissionChecks. The
                     \* Variants run them; the Parent mirrors the checks of
                     \* the admitted Variant.
    RetainFirst      \* TRUE for the migration mode RetainFirstAdmission,
                     \* FALSE for TryPreferredFlavors (the default).

ASSUME
    /\ Parents # {}
    /\ Len(FlavorOrder) > 0
    /\ \A i, k \in DOMAIN FlavorOrder : i # k => FlavorOrder[i] # FlavorOrder[k]
    /\ QuotaPerFlavor \in Nat \ {0}
    /\ MaxCount \in 1..QuotaPerFlavor
    /\ AdmissionChecks \in BOOLEAN
    /\ RetainFirst \in BOOLEAN

-----------------------------------------------------------------------------
(* Flavors and Variants                                                    *)

\* The flavors of the ClusterQueue.
Flavors == {FlavorOrder[i] : i \in DOMAIN FlavorOrder}

\* The position of the flavor f in FlavorOrder: a lower position is more
\* preferred.
Rank(f) == CHOOSE i \in DOMAIN FlavorOrder : FlavorOrder[i] = f

\* The value for "no flavor".
None == "none"

\* The value for "no Variant". TLC compares only values of one kind, so
\* it is a tuple, as a Variant.
NoVariant == <<>>

\* The Variants: one for each Parent and flavor. The variant controller
\* names a Variant after its Parent and its flavor
\* (GetWorkloadNameForVariant), so the pair identifies it.
Variants == Parents \X Flavors

\* The Parent and the flavor of the Variant v (the owner reference and the
\* annotation kueue.x-k8s.io/workload-allowed-resource-flavors).
ParentOf(v) == v[1]
FlavorOf(v) == v[2]

\* The Variants of the Parent p.
VariantsOf(p) == {p} \X Flavors

\* The Variant of S with the most preferred flavor (S is not empty).
FirstOf(S) == CHOOSE v \in S : \A u \in S : Rank(FlavorOf(v)) <= Rank(FlavorOf(u))

\* The total nominal quota: the quota of the contract.
TotalQuota == QuotaPerFlavor * Len(FlavorOrder)

VARIABLES
    \* The Parent Workload. The names are the names of Lifecycle.
    \* @writes: api kueue.x-k8s.io/Workload
    count,      \* count[p]: spec.podSets[0].count. The Variants copy it.
    active,     \* active[p]: spec.active.
    reserved,   \* reserved[p]: QuotaReserved=True. The variant controller
                \* sets it with the admission of a Variant (CopyAdmission).
    admission,  \* admission[p]: the Pod count in status.admission; 0 if
                \* unset.
    admitted,   \* admitted[p]: Admitted=True.
    evicted,    \* evicted[p]: Evicted=True.
    finished,   \* finished[p]: Finished=True.
    pflavor,    \* pflavor[p]: the flavor in status.admission of the Parent,
                \* or None.
    \* The Job of the Parent p.
    \* @writes: api batch/Job
    suspended,  \* suspended[p]: the Job is stopped (Job.IsSuspended).
    jobDone,    \* jobDone[p]: the Job has a terminal condition.
    \* The Pods of the Job.
    \* @writes: api core/Pod
    running,    \* running[p]: the active Pods of the Job. They run on the
                \* nodes of the flavor pflavor[p].
    \* The Variant Workloads.
    \* @writes: api kueue.x-k8s.io/Workload
    vcreated,   \* vcreated[v]: the Variant object exists.
    vactive,    \* vactive[v]: spec.active of the Variant.
    vreserved,  \* vreserved[v]: QuotaReserved=True. The admission has the
                \* flavor of v and the count of its Parent.
    vadmitted,  \* vadmitted[v]: Admitted=True.
    vevicted,   \* vevicted[v]: Evicted=True.
    vfinished,  \* vfinished[v]: Finished=True.
    \* @writes: none: the reconcile of the variant controller between the
    \*       Update and the Get of deactivateVariant.
    getPending  \* getPending[p]: the Variant of p that deactivateVariant
                \* deactivated and must read again, or NoVariant.

parentVars  == <<count, active, reserved, admission, admitted, evicted, finished>>
jobVars     == <<suspended, running, jobDone>>
variantVars == <<vcreated, vactive, vreserved, vadmitted, vevicted, vfinished>>
caVars      == <<pflavor, variantVars, getPending>>
vars        == <<parentVars, jobVars, caVars>>

\* The contract. The Parents are the Workloads of the contract. A Parent
\* gets Admitted with its reservation (the copy of an admitted Variant), so
\* the contract has no AdmissionChecks. The contract has no deletion and
\* no elastic Job.
Contract == INSTANCE Lifecycle WITH
    Workloads        <- Parents,
    Quota            <- TotalQuota,
    nominalQuota     <- TotalQuota,
    AdmissionChecks  <- FALSE,
    WorkloadDeletion <- FALSE,
    ElasticSlices    <- <<>>,
    deleting         <- [p \in Parents |-> FALSE],
    created          <- [p \in Parents |-> TRUE],
    replFor          <- [p \in Parents |-> "none"],
    parallelism      <- count,
    checks           <- [p \in Parents |-> [c \in {} |-> "Pending"]],
    \* The spec has no succeeded Pods (the default ReclaimablePods = FALSE
    \* of Lifecycle).
    reclaimable      <- [p \in Parents |-> 0],
    succeeded        <- [p \in Parents |-> 0]

-----------------------------------------------------------------------------
(* Derived facts                                                           *)

\* The scheduler cache holds the reservation of v: QuotaReserved, not
\* finished, and active. A Workload without an active reservation does not
\* stay in the cache ("Finished or deactivated workloads should not keep
\* ClusterQueues in-use in the cache").
\* Open finding CA2: the cache drops a Variant at once when the variant
\* controller deactivates it. Override: CacheHoldsInactive.
\* @code: pkg/cache/scheduler.Cache.addOrUpdateWorkloadWithoutLock
\* @code: pkg/workload.HasActiveQuotaReservation
CacheHolds(v) == vreserved[v] /\ ~vfinished[v] /\ vactive[v]

\* The quota of the flavor f that the cache charges.
CacheUsage(f) ==
    SumOver([p \in Parents |-> IF CacheHolds(<<p, f>>) THEN count[p] ELSE 0], Parents)

\* The quota of the flavor f that the reservations in the API server
\* charge: QuotaReserved and not finished. The model requirement is that
\* the cache charges it until the release (as Lifecycle!Charged).
ReservedUsage(f) ==
    SumOver([p \in Parents |-> IF vreserved[<<p, f>>] /\ ~vfinished[<<p, f>>]
                               THEN count[p] ELSE 0], Parents)

\* The Variant v fits on its flavor: the free quota in the cache covers the
\* count of its Parent.
\* @code: pkg/scheduler/flavorassigner.FlavorAssigner.AssignFlavors
FlavorFits(v) == CacheUsage(FlavorOf(v)) + count[ParentOf(v)] <= QuotaPerFlavor

\* The Variants of p that are Admitted. The variant controller takes the
\* first one in the flavor order (getAdmittedVariant). An evicted Variant
\* stays Admitted until the release of its reservation.
AdmittedOf(p) == {v \in VariantsOf(p) : vadmitted[v]}

\* The admitted Variant of p for the variant controller, or NoVariant.
\* @code: pkg/controller/concurrentadmission.getAdmittedVariant
AdmittedVariant(p) == LET a == AdmittedOf(p) IN IF a = {} THEN NoVariant ELSE FirstOf(a)

\* The admitted siblings of v that the scheduler sees in its snapshot: the
\* other Variants of the Parent in the cache with Admitted.
\* @code: pkg/scheduler.Scheduler.findAdmittedSiblingMatching
AdmittedSiblings(v) ==
    {u \in VariantsOf(ParentOf(v)) \ {v} : CacheHolds(u) /\ vadmitted[u]}

\* The Variants of p that are evicted and keep a reservation.
EvictedReserved(p) == {v \in VariantsOf(p) : vevicted[v] /\ vreserved[v]}

\* The variant controller treats the eviction of v as the eviction of the
\* admission of the Parent: it evicts the Parent and waits, and releases
\* the reservation of v only after the Parent lost its reservation.
\* Open finding CA5: the code does this for each Variant of the Parent,
\* also for a Variant that does not hold the admission of the Parent.
\* Override: ParentHoldsOwn.
\* @code: pkg/controller/concurrentadmission.variantReconciler.syncVariantEvictionStatus
ParentHolds(v) == reserved[ParentOf(v)]

\* The reconcile of p goes past syncVariantEvictionStatus: no Variant is
\* evicted with a reservation that the Parent holds. Reconcile returns for
\* a finished Parent (syncFinished), and it does one write at a time. The
\* code releases the first evicted Variant in the same reconcile before it
\* goes on (ClearVariant); the model allows the later writes also before
\* the release.
ControllerProceeds(p) ==
    /\ ~finished[p]
    /\ getPending[p] = NoVariant
    /\ ~\E v \in EvictedReserved(p) : ParentHolds(v)

\* The variant controller deactivates v: the Parent is inactive, or
\* another Variant is admitted and v is less preferred (TryPreferredFlavors)
\* or not the admitted one (RetainFirstAdmission).
\* @code: pkg/controller/concurrentadmission.variantReconciler.deactivateVariants
ShouldDeactivate(v) ==
    LET p == ParentOf(v)
        a == AdmittedVariant(p)
    IN  \/ ~active[p]
        \/ /\ a # NoVariant
           /\ IF RetainFirst THEN v # a ELSE Rank(FlavorOf(v)) > Rank(FlavorOf(a))

\* The variant controller activates v: the Parent is active, and no
\* Variant is admitted, or (TryPreferredFlavors) v is more preferred than
\* the admitted Variant.
\* @code: pkg/controller/concurrentadmission.variantReconciler.activateVariants
ShouldActivate(v) ==
    LET p == ParentOf(v)
        a == AdmittedVariant(p)
    IN  /\ active[p]
        /\ IF a = NoVariant THEN TRUE
           ELSE ~RetainFirst /\ Rank(FlavorOf(v)) < Rank(FlavorOf(a))

\* Reconcile runs syncFinished for a finished Parent.
\* @code: pkg/controller/concurrentadmission.variantReconciler.Reconcile
SyncsFinished(p) == finished[p]

\* syncAdmissionStatus copies the admission also to an inactive Parent: it
\* does not examine spec.active of the Parent or of the Variant. Open
\* finding CA1. Override: CopyIfParentActive.
\* @code: pkg/controller/concurrentadmission.variantReconciler.syncAdmissionStatus
CopyAllowed(p) == TRUE

\* The Get after the Update in deactivateVariant releases the reservation
\* of an evicted Variant. It does not examine the Parent. Open finding
\* CA3. Override: GetClearsIfParentFree.
\* @code: pkg/controller/concurrentadmission.variantReconciler.deactivateVariant
GetClears(v) == vevicted[v] /\ vreserved[v]

\* The Workload reconciler sets Admitted on a Variant when its checks are
\* Ready. It does not examine the siblings. Open finding CA4. Override:
\* AdmitIfNoAdmittedSibling.
\* @code: pkg/controller/core.WorkloadReconciler.syncAdmittedCondition
AdmitVariantAllowed(v) == TRUE

-----------------------------------------------------------------------------
(* Initial state: the job reconciler created a Parent for each suspended   *)
(* Job, and the Workload reconciler labeled it as a Parent. No Variant     *)
(* exists yet.                                                             *)

Init ==
    /\ count     \in [Parents -> 1..MaxCount]
    /\ active    = [p \in Parents |-> TRUE]
    /\ reserved  = [p \in Parents |-> FALSE]
    /\ admission = [p \in Parents |-> 0]
    /\ admitted  = [p \in Parents |-> FALSE]
    /\ evicted   = [p \in Parents |-> FALSE]
    /\ finished  = [p \in Parents |-> FALSE]
    /\ pflavor   = [p \in Parents |-> None]
    /\ suspended = [p \in Parents |-> TRUE]
    /\ jobDone   = [p \in Parents |-> FALSE]
    /\ running   = [p \in Parents |-> 0]
    /\ vcreated  = [v \in Variants |-> FALSE]
    /\ vactive   = [v \in Variants |-> TRUE]
    /\ vreserved = [v \in Variants |-> FALSE]
    /\ vadmitted = [v \in Variants |-> FALSE]
    /\ vevicted  = [v \in Variants |-> FALSE]
    /\ vfinished = [v \in Variants |-> FALSE]
    /\ getPending = [p \in Parents |-> NoVariant]

-----------------------------------------------------------------------------
(* The status write that releases the reservation of a Variant. It is a    *)
(* part of an action.                                                      *)

ClearVariantReservation(v) ==
    /\ vreserved' = [vreserved EXCEPT ![v] = FALSE]
    /\ vadmitted' = [vadmitted EXCEPT ![v] = FALSE]

-----------------------------------------------------------------------------
(* Actions of the Kueue scheduler                                          *)

\* The scheduler reserves quota for the Variant v on its flavor. The
\* Variant is in the queue: created, active, without a reservation, not
\* finished. The scheduler skips v if an admitted sibling is in the
\* snapshot: a more preferred one (skipForAdmittedVariant), or a less
\* preferred one (then it migrates, see MigrateFrom, or with
\* RetainFirstAdmission it skips v). The write sets QuotaReserved, the
\* admission, Admitted if the ClusterQueue has no AdmissionChecks, and
\* clears Evicted.
\* @code: pkg/scheduler.Scheduler.processEntry
\* @code: pkg/scheduler.Scheduler.skipForAdmittedVariant
\* @code: pkg/scheduler.Scheduler.admit
\* @code: pkg/workload/concurrentadmission.IsFlavorAllowedForVariant
ReserveVariant(v) ==
    /\ vcreated[v] /\ vactive[v] /\ ~vreserved[v] /\ ~vfinished[v]
    /\ AdmittedSiblings(v) = {}
    /\ FlavorFits(v)
    /\ vreserved' = [vreserved EXCEPT ![v] = TRUE]
    /\ vadmitted' = [vadmitted EXCEPT ![v] = ~AdmissionChecks]
    /\ vevicted'  = [vevicted  EXCEPT ![v] = FALSE]
    /\ UNCHANGED <<parentVars, jobVars, pflavor, vcreated, vactive, vfinished, getPending>>

\* With TryPreferredFlavors, the Variant v fits on its flavor, and a less
\* preferred sibling u is admitted. The scheduler does not admit v. It
\* evicts u (reason FlavorMigration), and v waits for the release of u. If
\* u is already evicted, the scheduler writes nothing.
\* @code: pkg/scheduler.Scheduler.processEntry
\* @code: pkg/scheduler.Scheduler.isMigrationAllowed
\* @code: pkg/scheduler.Scheduler.findAdmittedLessFavorableSibling
\* @code: pkg/scheduler.Scheduler.issueMigration
\* @code: pkg/workload.Evict
MigrateFrom(v) ==
    /\ ~RetainFirst
    /\ vcreated[v] /\ vactive[v] /\ ~vreserved[v] /\ ~vfinished[v]
    /\ FlavorFits(v)
    /\ ~\E u \in AdmittedSiblings(v) : Rank(FlavorOf(u)) < Rank(FlavorOf(v))
    /\ \E u \in AdmittedSiblings(v) :
           /\ ~vevicted[u]
           /\ vevicted' = [vevicted EXCEPT ![u] = TRUE]
    /\ UNCHANGED <<parentVars, jobVars, pflavor, vcreated, vactive, vreserved,
                   vadmitted, vfinished, getPending>>

\* A component evicts the Variant v with a reservation: preemption, or a
\* Retry AdmissionCheck. The preemption policy is not modeled (model limit
\* 3). Admitted does not change. Only the variant controller releases the
\* reservation of a Variant (ClearVariant, GetAfterDeactivate): the
\* Workload reconciler releases only an evicted Workload without an owner
\* (reconcileEvictedWithoutOwner), and the owner of a Variant is its
\* Parent.
\* @code: pkg/scheduler/preemption.Preemptor.IssuePreemptions
\* @code: pkg/controller/core.WorkloadReconciler.reconcileCheckBasedEviction
\* @code: pkg/workload.Evict
EvictVariant(v) ==
    /\ vreserved[v] /\ ~vevicted[v] /\ ~vfinished[v]
    /\ vevicted' = [vevicted EXCEPT ![v] = TRUE]
    /\ UNCHANGED <<parentVars, jobVars, pflavor, vcreated, vactive, vreserved,
                   vadmitted, vfinished, getPending>>

-----------------------------------------------------------------------------
(* Actions of the Workload reconciler on a Variant                         *)

\* All AdmissionChecks of the Variant v are Ready. The Workload reconciler
\* sets Admitted. An inactive Variant goes to reconcileInactive first.
\* @code: pkg/controller/core.WorkloadReconciler.syncAdmittedCondition
\* @code: pkg/workload.SyncAdmittedCondition
AdmitVariant(v) ==
    /\ AdmissionChecks
    /\ vactive[v] /\ vreserved[v] /\ ~vadmitted[v] /\ ~vevicted[v] /\ ~vfinished[v]
    /\ AdmitVariantAllowed(v)
    /\ vadmitted' = [vadmitted EXCEPT ![v] = TRUE]
    /\ UNCHANGED <<parentVars, jobVars, pflavor, vcreated, vactive, vreserved,
                   vevicted, vfinished, getPending>>

\* The Workload reconciler evicts an inactive Variant that is not evicted,
\* with or without a reservation.
\* @code: pkg/controller/core.WorkloadReconciler.reconcileInactive
\* @code: pkg/workload.Evict
EvictInactiveVariant(v) ==
    /\ vcreated[v] /\ ~vactive[v] /\ ~vevicted[v] /\ ~vfinished[v]
    /\ vevicted' = [vevicted EXCEPT ![v] = TRUE]
    /\ UNCHANGED <<parentVars, jobVars, pflavor, vcreated, vactive, vreserved,
                   vadmitted, vfinished, getPending>>

-----------------------------------------------------------------------------
(* Actions of the variant controller (variantReconciler.Reconcile)         *)

\* createVariants creates a missing Variant v for a Parent that is not
\* finished. The Variant copies the spec of the Parent, also spec.active.
\* The API server drops the status of a create.
\* @code: pkg/controller/concurrentadmission.variantReconciler.Reconcile
\* @code: pkg/controller/concurrentadmission.variantReconciler.createVariants
\* @code: pkg/controller/concurrentadmission.generateVariant
CreateVariant(v) ==
    LET p == ParentOf(v) IN
    /\ ~vcreated[v] /\ ~finished[p] /\ getPending[p] = NoVariant
    /\ vcreated' = [vcreated EXCEPT ![v] = TRUE]
    /\ vactive'  = [vactive  EXCEPT ![v] = active[p]]
    /\ UNCHANGED <<parentVars, jobVars, pflavor, vreserved, vadmitted, vevicted,
                   vfinished, getPending>>

\* syncVariantEvictionStatus: a Variant is evicted with a reservation that
\* the Parent holds (ParentHolds). The controller evicts the Parent
\* (reason VariantEvicted) and returns. The job reconciler then stops the
\* Job and releases the Parent.
\* @code: pkg/controller/concurrentadmission.variantReconciler.syncVariantEvictionStatus
\* @code: pkg/workload.SetEvictedCondition
EvictParentForVariant(p) ==
    /\ ~finished[p] /\ getPending[p] = NoVariant
    /\ \E v \in EvictedReserved(p) : ParentHolds(v)
    /\ Contract!Evict(p)
    /\ UNCHANGED caVars

\* syncVariantEvictionStatus: the Variant v is evicted with a reservation,
\* and the Parent does not hold it. The controller releases the reservation
\* of v (clearWorkloadAdmission). Evicted stays True.
\* Note: the code releases the first such Variant in the flavor order, and
\* deactivateVariant releases the others; the model releases them in any
\* order.
\* @code: pkg/controller/concurrentadmission.variantReconciler.syncVariantEvictionStatus
\* @code: pkg/controller/concurrentadmission.variantReconciler.clearWorkloadAdmission
\* @code: pkg/workload.ReleaseQuotaAfterEviction
ClearVariant(v) ==
    LET p == ParentOf(v) IN
    /\ ~finished[p] /\ getPending[p] = NoVariant
    /\ v \in EvictedReserved(p) /\ ~ParentHolds(v)
    /\ ClearVariantReservation(v)
    /\ UNCHANGED <<parentVars, jobVars, pflavor, vcreated, vactive, vevicted,
                   vfinished, getPending>>

\* deactivateVariants: deactivateVariant for the Variant v. If v is active,
\* deactivateWl sets spec.active=false with an Update. If v is already
\* inactive, deactivateWl writes nothing. In both cases, deactivateVariant
\* then reads v again (GetAfterDeactivate). Each reconcile does this for
\* each matching Variant. For an inactive Variant without a reservation,
\* the Get writes nothing, so the model leaves that case out.
\* @code: pkg/controller/concurrentadmission.variantReconciler.deactivateMatchingVariants
\* @code: pkg/controller/concurrentadmission.variantReconciler.deactivateWl
DeactivateVariant(v) ==
    LET p == ParentOf(v) IN
    /\ ControllerProceeds(p)
    /\ vcreated[v] /\ (vactive[v] \/ vreserved[v]) /\ ShouldDeactivate(v)
    /\ vactive'    = [vactive    EXCEPT ![v] = FALSE]
    /\ getPending' = [getPending EXCEPT ![p] = v]
    /\ UNCHANGED <<parentVars, jobVars, pflavor, vcreated, vreserved, vadmitted,
                   vevicted, vfinished>>

\* deactivateVariant reads the Variant v again after the Update. If v is
\* evicted with a reservation (GetClears), it releases the reservation of
\* v. The Workload reconciler can evict v between the Update and the Get.
\* @code: pkg/controller/concurrentadmission.variantReconciler.deactivateVariant
\* @code: pkg/controller/concurrentadmission.variantReconciler.clearWorkloadAdmission
\* @code: pkg/workload.ReleaseQuotaAfterEviction
GetAfterDeactivate(p) ==
    /\ getPending[p] # NoVariant
    /\ LET v == getPending[p] IN
       IF GetClears(v)
       THEN ClearVariantReservation(v)
       ELSE UNCHANGED <<vreserved, vadmitted>>
    /\ getPending' = [getPending EXCEPT ![p] = NoVariant]
    /\ UNCHANGED <<parentVars, jobVars, pflavor, vcreated, vactive, vevicted, vfinished>>

\* activateVariants: the Update that sets spec.active=true on the Variant
\* v (activateWl).
\* @code: pkg/controller/concurrentadmission.variantReconciler.activateVariants
\* @code: pkg/controller/concurrentadmission.variantReconciler.activateWl
ActivateVariant(v) ==
    LET p == ParentOf(v) IN
    /\ ControllerProceeds(p)
    /\ vcreated[v] /\ ~vactive[v] /\ ShouldActivate(v)
    /\ vactive' = [vactive EXCEPT ![v] = TRUE]
    /\ UNCHANGED <<parentVars, jobVars, pflavor, vcreated, vreserved, vadmitted,
                   vevicted, vfinished, getPending>>

\* syncAdmissionStatus: a Variant is admitted, and the Parent is not. The
\* controller writes the admission of the Variant to the Parent:
\* QuotaReserved, status.admission, Admitted, and the checks of the
\* Variant. SetQuotaReservation resets Evicted. The controller copies only
\* when no Variant of the Parent is evicted with a reservation (model
\* limit 4).
\* @code: pkg/controller/concurrentadmission.variantReconciler.syncAdmissionStatus
\* @code: pkg/workload.SetQuotaReservation
\* @code: pkg/workload.SetAdmittedCondition
CopyAdmission(p) ==
    LET a == AdmittedVariant(p) IN
    /\ ControllerProceeds(p)
    /\ EvictedReserved(p) = {}
    /\ a # NoVariant /\ ~admitted[p]
    /\ CopyAllowed(p)
    /\ reserved'  = [reserved  EXCEPT ![p] = TRUE]
    /\ admission' = [admission EXCEPT ![p] = count[p]]
    /\ admitted'  = [admitted  EXCEPT ![p] = TRUE]
    /\ evicted'   = [evicted   EXCEPT ![p] = FALSE]
    /\ pflavor'   = [pflavor   EXCEPT ![p] = FlavorOf(a)]
    /\ UNCHANGED <<count, active, finished, jobVars, variantVars, getPending>>

\* syncAdmissionStatus: no Variant is admitted, and the Parent is
\* admitted. The controller evicts the Parent (reason ConcurrentAdmission,
\* "No variant is running").
\* @code: pkg/controller/concurrentadmission.variantReconciler.syncAdmissionStatus
\* @code: pkg/workload.SetEvictedCondition
EvictParentNoVariant(p) ==
    /\ ControllerProceeds(p)
    /\ AdmittedVariant(p) = NoVariant /\ admitted[p]
    /\ Contract!Evict(p)
    /\ UNCHANGED caVars

\* syncFinished: the Parent is finished. The controller finishes each
\* Variant (workload.Finish), with the reason of the Parent. The cache
\* drops a finished Variant.
\* @code: pkg/controller/concurrentadmission.variantReconciler.syncFinished
\* @code: pkg/workload.Finish
FinishVariant(v) ==
    LET p == ParentOf(v) IN
    /\ SyncsFinished(p) /\ getPending[p] = NoVariant
    /\ vcreated[v] /\ ~vfinished[v]
    /\ vfinished' = [vfinished EXCEPT ![v] = TRUE]
    /\ UNCHANGED <<parentVars, jobVars, pflavor, vcreated, vactive, vreserved,
                   vadmitted, vevicted, getPending>>

-----------------------------------------------------------------------------
(* Steps of the Parent: the Workload reconciler, the job reconciler, the   *)
(* user and the Job controller. They are the contract steps.              *)

\* The Workload reconciler evicts an inactive Parent.
\* @code: pkg/controller/core.WorkloadReconciler.reconcileInactive
\* @code: pkg/workload.Evict
EvictInactiveParent(p) == Contract!EvictInactive(p) /\ UNCHANGED caVars

\* @env: user: the user sets spec.active=false on the Parent.
DeactivateParent(p) == Contract!Deactivate(p) /\ UNCHANGED caVars

\* @env: user: the user sets spec.active=true on the Parent.
ReactivateParent(p) == Contract!Reactivate(p) /\ UNCHANGED caVars

\* The job reconciler unsuspends the Job of an admitted Parent that is not
\* evicted. It does not examine spec.active.
\* @code: pkg/controller/jobframework.JobReconciler.reconcileSuspendedJob
\* @code: pkg/controller/jobframework.JobReconciler.startJob
StartJob(p) == Contract!StartJob(p) /\ UNCHANGED caVars

\* The Job of an admitted Parent cannot start because of a permanent error.
\* The job reconciler finishes the Parent.
\* @code: pkg/controller/jobframework.JobReconciler.reconcileSuspendedJob
\* @code: pkg/workload.Finish
FailToStart(p) == Contract!FailToStart(p) /\ UNCHANGED caVars

\* The job reconciler stops the Job of an evicted or not admitted Parent.
\* @code: pkg/controller/jobframework.JobReconciler.reconcileEvicted
\* @code: pkg/controller/jobframework.JobReconciler.reconcileNotAdmittedJob
\* @code: pkg/controller/jobframework.JobReconciler.stopJob
StopJob(p) == Contract!StopJob(p) /\ UNCHANGED caVars

\* The job reconciler releases the reservation of an evicted Parent after
\* the Job stops. The write also removes status.admission, so the Parent
\* has no flavor.
\* @code: pkg/controller/jobframework.JobReconciler.reconcileEvicted
\* @code: pkg/controller/jobframework.JobReconciler.clearAdmissionAfterEviction
\* @code: pkg/workload.ReleaseQuotaAfterEviction
ReleaseAfterEviction(p) ==
    /\ Contract!ReleaseAfterEviction(p)
    /\ pflavor' = [pflavor EXCEPT ![p] = None]
    /\ UNCHANGED <<variantVars, getPending>>

\* The job reconciler finishes the Parent of a done Job.
\* @code: pkg/controller/jobframework.JobReconciler.reconcileFinishedJob
\* @code: pkg/workload.Finish
MarkFinished(p) == Contract!MarkFinished(p) /\ UNCHANGED caVars

\* @env: kubernetes: the Job controller creates a Pod
\*       (Controller.manageJob), and the Pod runs.
PodStart(p) == Contract!PodStart(p) /\ UNCHANGED caVars

\* @env: kubernetes: the Job controller deletes a Pod of a suspended Job.
PodStop(p) == Contract!PodStop(p) /\ UNCHANGED caVars

\* @env: kubernetes: the Job controller writes the terminal condition
\*       (Controller.syncJob).
JobComplete(p) == Contract!JobComplete(p) /\ UNCHANGED caVars

-----------------------------------------------------------------------------
(* Specification                                                           *)

\* All Parents and all created Variants are finished. This is the expected
\* terminal state.
Done ==
    /\ \A p \in Parents : finished[p]
    /\ \A v \in Variants : vfinished[v] \/ ~vcreated[v]

\* @env: model: all Parents and Variants are finished, and TLC needs a step
\*       that stutters.
Terminate == Done /\ UNCHANGED vars

\* The steps of the components for a Variant, without the disruptions.
VariantProgressStep(v) ==
    \/ ReserveVariant(v) \/ MigrateFrom(v) \/ AdmitVariant(v)
    \/ EvictInactiveVariant(v) \/ CreateVariant(v) \/ ClearVariant(v)
    \/ DeactivateVariant(v) \/ ActivateVariant(v) \/ FinishVariant(v)

\* The steps of the components for a Parent, without the disruptions.
ParentProgressStep(p) ==
    \/ EvictParentForVariant(p) \/ GetAfterDeactivate(p) \/ CopyAdmission(p)
    \/ EvictParentNoVariant(p) \/ EvictInactiveParent(p)
    \/ StartJob(p) \/ StopJob(p) \/ ReleaseAfterEviction(p) \/ MarkFinished(p)
    \/ PodStart(p) \/ PodStop(p) \/ JobComplete(p)

\* The disruptions: an eviction of a Variant, a user step, a failure to
\* start.
DisruptionStep(p) ==
    \/ \E v \in VariantsOf(p) : EvictVariant(v)
    \/ DeactivateParent(p) \/ ReactivateParent(p) \/ FailToStart(p)

Next ==
    \/ \E v \in Variants : VariantProgressStep(v)
    \/ \E p \in Parents : ParentProgressStep(p) \/ DisruptionStep(p)
    \/ Terminate

Spec == Init /\ [][Next]_vars

\* The runs without disruptions. Every component keeps working. The model
\* has no queue order, so the scheduler can reserve the less preferred
\* Variant again after each migration, before the more preferred one, in a
\* loop. In Kueue, the evicted Variant goes back to the queue with the time
\* of its eviction (requeuingStrategy.timestamp: Eviction, the default),
\* behind the more preferred Variant. ProgressSpec assumes that the queue
\* does not starve a Variant: strong fairness of ReserveVariant.
ProgressNext ==
    \/ \E v \in Variants : VariantProgressStep(v)
    \/ \E p \in Parents : ParentProgressStep(p)
    \/ Terminate

\* Each step has its own weak fairness: the no-op Get of an inactive
\* Variant can repeat, and it must not take the place of another step.
ProgressSpec ==
    /\ Init /\ [][ProgressNext]_vars
    /\ \A v \in Variants :
           /\ SF_vars(ReserveVariant(v)) /\ WF_vars(MigrateFrom(v))
           /\ WF_vars(AdmitVariant(v)) /\ WF_vars(EvictInactiveVariant(v))
           /\ WF_vars(CreateVariant(v)) /\ WF_vars(ClearVariant(v))
           /\ WF_vars(DeactivateVariant(v)) /\ WF_vars(ActivateVariant(v))
           /\ WF_vars(FinishVariant(v))
    /\ \A p \in Parents :
           /\ WF_vars(EvictParentForVariant(p)) /\ WF_vars(GetAfterDeactivate(p))
           /\ WF_vars(CopyAdmission(p)) /\ WF_vars(EvictParentNoVariant(p))
           /\ WF_vars(EvictInactiveParent(p)) /\ WF_vars(StartJob(p))
           /\ WF_vars(StopJob(p)) /\ WF_vars(ReleaseAfterEviction(p))
           /\ WF_vars(MarkFinished(p)) /\ WF_vars(PodStart(p))
           /\ WF_vars(PodStop(p)) /\ WF_vars(JobComplete(p))

\* The cleanup steps of the Parent p and its Variants: the job reconciler,
\* the Workload reconciler, the Job controller and the variant controller
\* keep working. Evictions, reservations and user steps get no fairness.
\* An eviction of a Variant disables ClearVariant and DeactivateVariant of
\* the other Variants of the Parent for a time (ControllerProceeds), and
\* evictions can repeat. The variant controller reconciles the Parent after
\* each change of the Parent or of a Variant, so these two steps get strong
\* fairness: a step that is enabled again and again eventually runs.
CleanupFairness(p) ==
    /\ WF_vars(StopJob(p)) /\ WF_vars(PodStop(p))
    /\ WF_vars(ReleaseAfterEviction(p)) /\ WF_vars(MarkFinished(p))
    /\ WF_vars(EvictInactiveParent(p)) /\ WF_vars(EvictParentForVariant(p))
    /\ WF_vars(GetAfterDeactivate(p))
    /\ \A v \in VariantsOf(p) :
           /\ SF_vars(ClearVariant(v)) /\ WF_vars(EvictInactiveVariant(v))
           /\ SF_vars(DeactivateVariant(v)) /\ WF_vars(FinishVariant(v))

FairSpec == Spec /\ \A p \in Parents : CleanupFairness(p)

-----------------------------------------------------------------------------
(* Invariants                                                              *)

TypeOK ==
    /\ count     \in [Parents -> 1..MaxCount]
    /\ active    \in [Parents -> BOOLEAN]
    /\ reserved  \in [Parents -> BOOLEAN]
    /\ admission \in [Parents -> 0..MaxCount]
    /\ admitted  \in [Parents -> BOOLEAN]
    /\ evicted   \in [Parents -> BOOLEAN]
    /\ finished  \in [Parents -> BOOLEAN]
    /\ pflavor   \in [Parents -> Flavors \cup {None}]
    /\ suspended \in [Parents -> BOOLEAN]
    /\ jobDone   \in [Parents -> BOOLEAN]
    /\ running   \in [Parents -> 0..MaxCount]
    /\ vcreated  \in [Variants -> BOOLEAN]
    /\ vactive   \in [Variants -> BOOLEAN]
    /\ vreserved \in [Variants -> BOOLEAN]
    /\ vadmitted \in [Variants -> BOOLEAN]
    /\ vevicted  \in [Variants -> BOOLEAN]
    /\ vfinished \in [Variants -> BOOLEAN]
    /\ getPending \in [Parents -> Variants \cup {NoVariant}]

\* The quota that the reservations of the Variants charge on each flavor
\* never exceeds the nominal quota of the flavor.
\* Origin: upstream intent (the quota of each flavor; a Variant "functions
\* near-identically to a regular Workload regarding quota accounting",
\* KEP-8691). As in Lifecycle!QuotaSafety, the charge lasts until the
\* release of the reservation: a model requirement for a Variant that the
\* variant controller deactivated (open finding CA2).
FlavorQuotaSafety == \A f \in Flavors : ReservedUsage(f) <= QuotaPerFlavor

\* The running Pods on the nodes of each flavor never exceed the nominal
\* quota of the flavor.
\* Origin: upstream intent (eviction keeps the quota until the Job stops,
\* reconcileEvicted), as Lifecycle!CapacitySafety for each flavor.
FlavorCapacitySafety ==
    \A f \in Flavors :
        SumOver([p \in Parents |-> IF pflavor[p] = f THEN running[p] ELSE 0], Parents)
            <= QuotaPerFlavor

\* The Job of a Parent runs only while the Variant of the flavor of the
\* Parent keeps its reservation. This is the rule of Concurrent Admission
\* that gives FlavorCapacitySafety.
\* Origin: model requirement, from the design of the code: the variant
\* controller releases the reservation of an evicted Variant only after the
\* Parent lost its reservation (syncVariantEvictionStatus, "Return to wait
\* for parent to lose quota").
RunsOnChargedVariant ==
    \A p \in Parents :
        running[p] > 0 =>
            /\ pflavor[p] # None
            /\ vreserved[<<p, pflavor[p]>>]
            /\ ~vfinished[<<p, pflavor[p]>>]

\* At most one Variant of a Parent is Admitted.
\* Origin: upstream intent (KEP-8691, "Scheduling & Lifecycle": "At any
\* given point in time, only one Variant per Parent may be admitted by
\* Kueue"). Open finding CA4: with AdmissionChecks, the code admits two.
AtMostOneAdmittedVariant ==
    \A p \in Parents :
        Cardinality({v \in VariantsOf(p) : vadmitted[v] /\ ~vfinished[v]}) <= 1

\* The facts of a Parent and of its Variants agree with each other.
\* Origin: upstream intent (Admitted needs QuotaReserved; the copy writes
\* the admission with its flavor; a Variant finishes only after its
\* Parent, syncFinished).
CAConsistent ==
    /\ \A p \in Parents :
           /\ reserved[p] <=> pflavor[p] # None
           /\ admitted[p] <=> reserved[p]
           /\ getPending[p] # NoVariant =>
                  /\ getPending[p] \in VariantsOf(p)
                  /\ vcreated[getPending[p]] /\ ~vactive[getPending[p]]
    /\ \A v \in Variants :
           /\ vadmitted[v] => vreserved[v]
           /\ vfinished[v] => finished[ParentOf(v)]
           /\ ~vcreated[v] =>
                  vactive[v] /\ ~vreserved[v] /\ ~vevicted[v] /\ ~vfinished[v]

\* The lemmas of IndInv that a broken inductive configuration removes.

\* A Parent with a reservation that is not finished has a Variant on its
\* flavor with a reservation. Without it, CopyAdmission can exceed the
\* quota of the contract (MCConcurrentAdmission.broken-inductive-lemma.cfg).
ParentBackedLemma(p) ==
    reserved[p] /\ ~finished[p] =>
        vreserved[<<p, pflavor[p]>>] /\ ~vfinished[<<p, pflavor[p]>>]

\* The part of IndInv after TypeOK. Contract!IndBody holds the lemmas of
\* the Parent and its Job.
IndBody ==
    /\ Contract!IndBody
    /\ CAConsistent
    /\ FlavorQuotaSafety
    /\ FlavorCapacitySafety
    /\ RunsOnChargedVariant
    /\ AtMostOneAdmittedVariant
    /\ \A p \in Parents : ParentBackedLemma(p)

\* An inductive invariant: MCConcurrentAdmission.inductive.cfg checks it.
IndInv == TypeOK /\ IndBody

-----------------------------------------------------------------------------
(* Properties of steps                                                     *)

\* The variant controller evicts an active Parent only when the Variant of
\* the flavor of the Parent is evicted or lost its admission. It does not
\* stop the running Job for the eviction of another Variant.
\* Origin: upstream intent (the message of the eviction is "Admitted
\* variant was evicted"; KEP-8691, Story 1: the Job moves only for a
\* migration). Open finding CA5.
NoNeedlessParentEviction ==
    [][\A p \in Parents :
          ~evicted[p] /\ evicted'[p] /\ active[p] /\ reserved[p] =>
              LET v == <<p, pflavor[p]>> IN vevicted'[v] \/ ~vadmitted'[v]]_vars

-----------------------------------------------------------------------------
(* Temporal properties. Each one has a form for one Parent or Variant,     *)
(* so that a configuration gives it only the fairness that it needs.       *)

\* An evicted Variant eventually frees its quota.
\* Origin: upstream intent (syncVariantEvictionStatus releases it after
\* the Parent lost its reservation).
VariantEvictionCompletesFor(v) ==
    (vevicted[v] /\ vreserved[v] /\ ~vfinished[v]) ~> (~vreserved[v] \/ vfinished[v])

\* All Variants of a finished Parent eventually finish.
\* Origin: upstream intent (syncFinished; issue #18079).
FinishedParentFinishesVariantsFor(p) ==
    finished[p] ~> \A v \in VariantsOf(p) : vfinished[v] \/ ~vcreated[v]

\* If a Parent stays inactive, its Variants eventually hold no quota for
\* good.
\* Origin: upstream intent (deactivateVariants: "Parent is not active,
\* deactivating all variants").
InactiveParentFreesVariantsFor(p) ==
    <>[]~active[p] => <>[](\A v \in VariantsOf(p) : ~vreserved[v] \/ vfinished[v])

\* Without disruptions, every Parent and every Variant finishes.
\* Origin: model assumption (each Job completes once it runs, and the
\* queue does not starve a Variant, see ProgressSpec).
Progress == <>Done

-----------------------------------------------------------------------------
(* The contract                                                            *)

\* The refinement: each step is a step of Lifecycle for the Parents, or
\* leaves the facts of the Parents unchanged.
ContractSpec == Contract!RefinementSpec

\* The contract invariants and properties, under their own names, so that a
\* .cfg file can list them and TLC names the rule that fails.
ContractQuotaSafety             == Contract!QuotaSafety
ContractCapacitySafety          == Contract!CapacitySafety
ContractRunOnlyWithinAdmission  == Contract!RunOnlyWithinAdmission
ContractRunOnlyWhenAdmitted     == Contract!RunOnlyWhenAdmitted
ContractConditionsConsistent    == Contract!ConditionsConsistent
ContractInactiveNeverReserved   == Contract!InactiveNeverReserved
ContractInactiveNeverAdmitted   == Contract!InactiveNeverAdmitted
ContractUnchargeOnlyWhenDrained == Contract!UnchargeOnlyWhenDrained
ContractFinishedIsTerminal      == Contract!FinishedIsTerminal
ContractEvictionCompletes       == Contract!EvictionCompletes
ContractJobCompletionFreesQuota == Contract!JobCompletionFreesQuota
ContractDeactivationFreesQuota  == Contract!DeactivationFreesQuota

=============================================================================
