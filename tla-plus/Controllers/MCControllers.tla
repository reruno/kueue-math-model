---------------------------- MODULE MCControllers ----------------------------
(***************************************************************************)
(* Model checking for Controllers. This module holds only what TLC needs.  *)
(*                                                                         *)
(* - Contract overrides: they turn off an open finding, so that a correct  *)
(*   configuration checks all other orders of events. Each one models what *)
(*   the contract expects, not what the code does. Each one changes only   *)
(*   the case of its finding.                                              *)
(* - Broken variants, witnesses and IndInit: as in MCLifecycle.            *)
(* - Finding configurations (MCControllers.finding-<name>.cfg) keep the    *)
(*   code behavior of one open finding, and turn all other findings off.   *)
(*   TLC must find a violation. When Kueue fixes the finding, the          *)
(*   configuration passes, and make fails. Then update the spec and remove *)
(*   the override.                                                         *)
(* - Each broken, witness and finding configuration starts with a line     *)
(*   "\* expect: <Property>": the property that must fail.                 *)
(***************************************************************************)
EXTENDS Controllers, TLC

-----------------------------------------------------------------------------
(* Bounds *)

\* One Pod slot on the only Ready hostname.
SingleTASSlot == 1

\* No elastic Job. A .cfg file has no tuples, so the configurations set the
\* constant ElasticSlices with an override: ElasticSlices <- NoElasticSlices.
NoElasticSlices == <<>>

\* The split of a long configuration by the start counts (README.md, "The
\* time of a CI job"). Without an elastic Job, Init chooses count
\* (Lifecycle!InitCounts), and no step changes it: count is in the
\* UNCHANGED part of each step. So the reachable states of two different
\* count vectors are disjoint (count is a part of the state). InitTwos(k)
\* is Init with exactly k Workloads of count 2. With MaxCount = 2, each
\* count is 1 or 2, so the parts InitTwos(0) to InitTwos(n), with n the
\* number of Workloads, check together exactly the states of Init. Each
\* set of start states is closed under the permutations of the Workloads,
\* so SYMMETRY Symmetry stays sound in each part. The configurations
\* MCControllers.three-deactivation-<counts>.cfg use InitTwos0, InitTwos2
\* and InitTwos3.
InitTwos(k) == Init /\ Cardinality({w \in Workloads : count[w] = 2}) = k
InitTwos0 == InitTwos(0)
InitTwos2 == InitTwos(2)
InitTwos3 == InitTwos(3)

\* One two-Pod Job frees quota for the one-Pod Job. This check covers
\* normal queue and cache events with no eviction, patch error, or
\* external queue retry.
ReclaimProgressSpec == InitTwos(1) /\ [][ProgressNext]_vars

\* The bounds on the deactivation by the user (spec.active). The user can
\* set spec.active to false or true at any time (Deactivate, Reactivate),
\* and these steps make most of the states: with 3 Workloads at quota 2
\* and the counts 1, 1 and 2, TLC found 21,349 states without them and
\* more than 3.2 million with them (docs/check-performance.md, step 11).
\* So the configurations with 3 Workloads, and the configurations of
\* ElasticJob with two Scale steps, split the features in pairs: the
\* larger bounds without the deactivation, the smaller bounds with it.
\* Both are state constraints: TLC does not explore a state that breaks
\* them. Both are closed under the permutations of the Workloads.
\* AllActive: the user does not deactivate a Workload.
AllActive == \A w \in Workloads : active[w]
\* AtMostOneInactive: the user deactivates at most one Workload at a time.
\* The configurations with two Workloads have no such bound.
AtMostOneInactive == Cardinality({w \in Workloads : ~active[w]}) <= 1

-----------------------------------------------------------------------------
(* Contract overrides *)

\* Open finding 1 off: the cache keeps an inactive Workload with a
\* reservation until the job reconciler releases its quota. This differs
\* from DropFromCache only for a reserved, inactive, not finished Workload.
DropFromCacheKeepReserved(w) ==
    LET n == Delivered(w) IN n.finished \/ (~n.active /\ ~n.reserved)

\* Open finding 6 off: the cache keeps the assumed entry of a pending
\* Workload that becomes inactive, until the patch result. This differs
\* from DropFromCache only for a pending, inactive Workload with an
\* assumed entry.
DropFromCacheKeepAssumed(w) ==
    LET n == Delivered(w) IN
    n.finished \/ (~n.active /\ (n.reserved \/ cache[w] # "assumed"))

\* Open finding 6 off, second part: the cache keeps the assumed entry until
\* the patch result, so the scheduler must move the inadmissible Workloads
\* back to the heap when a failed patch removes the entry. Else they wait
\* for good while the quota is free (InadmissibleRetried). Each
\* configuration that uses DropFromCacheKeepAssumed or
\* DropFromCacheKeepBoth also uses this override.
RequeueOnPatchFailAlways(w) == TRUE

\* Open findings 1 and 6 off. The correct configurations use it.
DropFromCacheKeepBoth(w) ==
    DropFromCacheKeepReserved(w) /\ DropFromCacheKeepAssumed(w)

\* Open finding 2 off: an SSA of the scheduler from its copy fails with a
\* conflict if the Workload became inactive.
PatchAppliesIfActive(w) == active[w]

\* Open finding 9 off: the cache accepts an assumed Workload only into an
\* active ClusterQueue.
CQAcceptsAssumeIfActive == cqMem = "active"

\* Open finding 10 off: the eviction of the preemptor keeps the
\* DeactivationTarget of the API server (for example, a strict apply that
\* fails with a conflict and retries from the new object).
PreemptKeepsDT(w) == dt[w]

\* Open finding 11 off: the job reconciler reads the current Workload.
JobReadsCurrent(w) == Obj(w)

\* Open finding 12 off: the eviction of the preemptor does not apply to a
\* finished Workload (for example, a strict apply that fails with a
\* conflict, and a retry that reads the finished Workload).
PreemptAppliesIfNotFinished(w) == ~finished[w]

\* Open finding 13 off: the eviction of the preemptor keeps the Admitted
\* condition of the API server.
PreemptKeepsAdmitted(w) == admitted[w]

\* Open finding 14 off: the eviction of the preemptor from a synced cache
\* entry does not apply to a Workload without a reservation (for example,
\* a strict apply that fails with a conflict, and a retry that reads the
\* released Workload). The eviction of an assumed entry is finding 5
\* (EvictInFlight).
PreemptAppliesIfReserved(w) == reserved[w] \/ cache[w] = "assumed"

\* Open finding 15 off: the status write of a Workload that the scheduler
\* did not nominate keeps the check states of the API server (for
\* example, a strict apply that fails with a conflict and retries from
\* the new object).
NoFitKeepsChecks(w) == checks[w]

\* Open finding 16 off: the admission patch writes the check states of the
\* API server, and Admitted only if they are all Ready.
PatchKeepsChecks(w, pc) == checks[w]

\* Open finding 17 off: the event handler moves an inadmissible Workload
\* back to the heap when its copy loses the last Retry or Rejected check.
InadmissibleLeavesOnCheckReset(w, n) ==
    ~(CopyChecksFailed(w) /\ ~\E c \in Checks : n.checks[c] \in {"Retry", "Rejected"})

\* Open finding 18 off: the status write of a Workload that the scheduler
\* did not nominate keeps the DeactivationTarget of the API server.
NoFitKeepsDT(w) == dt[w]

\* Open finding E7 of ElasticJob off: the Workload reconciler removes the
\* reservation of a slot for a stopped queue only if the other slots still
\* cover the Job (Lifecycle!CanUnreserve). For a Workload that is not a
\* slot, it changes nothing.
UnreserveIfCovered(w) == Contract!CanUnreserve(w)

\* Open finding 19 off: the queue manager finds the ClusterQueue of a
\* Workload of a stopped LocalQueue (for example, from the admission or
\* from the assigned queue key without the map of LocalQueues), and moves
\* the inadmissible Workloads back to the heap.
RequeueFindsCQAlways(w) == TRUE

\* Open finding 20 off: a new leader takes the lease only with an informer
\* that delivered all writes (as a cold start does: Restart(TRUE)).
TakeoverLagsNever == FALSE

\* Open finding 21 off: the admission patches in flight commit before the
\* restart, or fail.
OrphanPatchesStayNever == FALSE

\* One restart of the Kueue manager in a run (MaxRestarts <- OneRestart).
OneRestart == 1

\* requeuingStrategy.backoffLimitCount = 1 (BackoffLimit <- OneBackoff):
\* the first PodsReady timeout evicts and requeues the Workload, the
\* second one deactivates it.
OneBackoff == 1

\* Two LocalQueues of the one ClusterQueue (LocalQueues <- TwoLocalQueues,
\* LQOf <- LQOfTwo). One Workload uses lq1, and the other Workloads use
\* lq2. The configurations with two LocalQueues have no symmetry of the
\* Workloads.
TwoLocalQueues == {"lq1", "lq2"}

\* Only lq1 changes its stop policy. The two-LocalQueue scenario
\* keeps the queue of the waiting Workload open.
StopOneLocalQueue == \E p \in StopPolicies : SetLQStop("lq1", p)

\* Only the ClusterQueue changes its stop policy.
StopOnlyClusterQueue == \E p \in StopPolicies : SetCQStop(p)
HoldStopPolicies == {"None", "Hold"}
LQOfTwo(w) == IF w = CHOOSE x \in Workloads : TRUE THEN "lq1" ELSE "lq2"

\* The reclaim configurations replace Lifecycle!ReclaimablePods with this
\* (ReclaimablePods <- [Lifecycle] ReclaimablePodsOn): Pods of a Job
\* succeed one by one, and the job reconciler writes the reclaimable count.
ReclaimablePodsOn == TRUE

\* The names of the AdmissionChecks whose states the configurations with
\* tracked check states use (CheckNames <- [Lifecycle] OneCheck).
OneCheck  == {"ac1"}
TwoChecks == {"ac1", "ac2"}

-----------------------------------------------------------------------------
(* Broken variants *)

\* The Workload reconciler sets Admitted also when a check is not Ready.
\* MCControllers.broken-admit-checks-not-ready.cfg:
\* ContractAdmittedOnlyWhenChecksReady must fail.
AdmitChecksNotReady(w) == TRUE

\* The eviction of the preemptor keeps the check states.
\* MCControllers.broken-preempt-keeps-checks.cfg:
\* ContractEvictionResetsChecks must fail.
PreemptKeepsChecks(w) == checks[w]

\* The Workload reconciler always sees a DeactivationTarget, so it never
\* acts on a Retry or a Rejected check.
\* MCControllers.broken-retry-never-evicts.cfg:
\* ContractRetryEvictsIfFair must fail.
\* MCControllers.broken-reject-never-targets.cfg:
\* ContractRejectedDeactivatesIfFair must fail.
NoTargetNever(w) == FALSE

\* The Workload reconciler does not evict for HoldAndDrain.
\* MCControllers.broken-drain-never.cfg: DrainEvictsIfFair must fail.
DrainNever(w) == FALSE

\* The Workload reconciler does not remove the reservation for a stopped
\* queue.
\* MCControllers.broken-stop-never-releases.cfg: StopReleasesIfFair must
\* fail.
QueueBlocksNever(w) == FALSE

\* The queue manager does not add the Workloads of the LocalQueue again
\* when its stop policy changes to None.
\* MCControllers.broken-resume-adds-none.cfg: QueueHoldsAdmissible must
\* fail.
ResumeAddsNone(v) == queue[v]

\* The restart does not add the Workloads with a reservation to the new
\* cache.
\* MCControllers.broken-restart-drops-cache.cfg: CacheMatchesAPI must fail.
RestartCacheNone(c) == "none"

\* The restart does not add the admissible Workloads to the new queue.
\* MCControllers.broken-restart-drops-queue.cfg: QueueHoldsAdmissible must
\* fail.
RestartQueueNone(w, c) == "none"

\* The queue ignores the backoff: it moves a Workload back to the heap
\* before its backoff ends.
\* MCControllers.broken-backoff-ignored.cfg: BackoffBlocksReservation
\* must fail.
ParkedNever(c) == FALSE

\* The Workload reconciler never sets Requeued=True after the restart of
\* the LocalQueue: a Workload that HoldAndDrain of its LocalQueue evicted
\* waits in the inadmissible list for good.
\* MCControllers.broken-requeue-never.cfg:
\* InadmissibleRetriedIfSchedulerFair must fail.
LQRestartedNever(w) == FALSE

\* The Workload reconciler never ends a backoff.
\* MCControllers.broken-backoff-never-ends.cfg: BackoffEndsIfFair must
\* fail.
BackoffActsNever(w) == FALSE

\* The Workload reconciler never deactivates for the requeue limit: each
\* PodsReady timeout evicts and requeues the Workload.
\* MCControllers.broken-no-backoff-limit.cfg: RequeueCountBounded must
\* fail.
AtBackoffLimitNever(w) == FALSE

\* The scheduler skips the quota check.
\* MCControllers.broken-snapshot-quota.cfg: SnapshotQuotaSafety must fail.
FitsSnapshotIgnoreQuota(w) == TRUE

\* The event handler removes an evicted Workload from the cache at once
\* (the behavior before issue #510 was resolved).
\* MCControllers.broken-cache-drops-evicted.cfg: CacheCoversReservations
\* must fail.
DropFromCacheIfEvicted(w) == finished[w] \/ evicted[w]

\* The job reconciler releases the quota when the Job is suspended, before
\* the Pods stop.
\* MCControllers.broken-release-before-drain.cfg: ContractSpec must fail.
\* This shows that the refinement check is not vacuous.
JobInactiveWhenSuspended(w) == suspended[w]

\* The job reconciler never sees the Job as stopped, so it never releases
\* the quota of an evicted Workload.
\* MCControllers.broken-release-never.cfg:
\* ContractEvictionCompletesIfFair must fail. This shows that the check
\* with ReleaseFairness is not vacuous.
JobInactiveNever(w) == FALSE

\* The event handler keeps the cache entry when the Workload goes back to
\* pending, so the entry leaks.
\* MCControllers.broken-cache-leak.cfg: CacheReleasesQuota must fail.
CacheOnPendingKeeps(w) == cache[w]

\* The scheduler does not requeue a Workload after a failed patch.
\* MCControllers.broken-queue-loses-workload.cfg: QueueHoldsAdmissible
\* must fail.
RequeueAfterFailLoses(w) == "none"

\* The Workload reconciler admits a Workload after its checks, also when
\* the Workload is inactive.
\* MCControllers.broken-admit-inactive.cfg: ContractInactiveNeverAdmitted
\* must fail.
AdmitsOnlyActiveEvenIfInactive(w) == TRUE

\* The ClusterQueue reconciler removes the finalizer of a deleted
\* ClusterQueue also when the cache has Workloads of the ClusterQueue.
\* MCControllers.broken-cq-finalizer.cfg: NoReservationInDeletedCQ must
\* fail.
CQFinalizerFreeAlways == TRUE

\* No variant for RequeueOnPatchFail: the code operator is the broken
\* variant. MCControllers.broken-patch-fail-no-requeue.cfg uses
\* DropFromCacheKeepBoth without RequeueOnPatchFailAlways:
\* InadmissibleRetriedIfSchedulerFair must fail.

\* No event moves the inadmissible Workloads back to the heap.
\* MCControllers.broken-no-requeue-trigger.cfg: ContractProgress must
\* fail. This shows that Progress depends on the requeue triggers.
RequeuesInadmissibleNever(w) == FALSE

\* IndInv without CacheLemma ("the copy has a reservation => the cache
\* charges w"). It is true in every reachable state, but it is not
\* inductive: from a state where the cache does not charge a reserved
\* Workload, the scheduler admits another one.
\* MCControllers.broken-inductive-lemma.cfg: the inductive check must fail.
NoCacheLemma(r) == TRUE

\* IndInv without the lemma "suspended /\ running > 0 => evicted". It is
\* true in every reachable state, but it is not inductive: FailToStart can
\* finish a Workload whose suspended Job still has running Pods.
\* MCControllers.broken-inductive-stopping-lemma.cfg: the inductive check
\* must fail.
NoStoppingLemma(r) == TRUE

\* IndInv without BackoffLemma. From a state where a Workload in its
\* backoff has an admission patch in flight, the patch reserves quota.
\* MCControllers.broken-inductive-backoff-lemma.cfg: the inductive check
\* must fail.
NoBackoffLemma(r) == TRUE

\* IndInv without ReclaimLemma. From a state where the reclaimable count is
\* above the succeeded Pods, the Job starts more Pods than admitted.
\* MCControllers.broken-inductive-reclaim-lemma.cfg: the inductive check
\* must fail.
NoReclaimLemma(r) == TRUE

\* The event handler does not move the inadmissible Workloads back to the
\* heap when the reclaimable count of an admitted Workload changes.
\* MCControllers.broken-reclaim-no-requeue.cfg:
\* InadmissibleRetriedIfSchedulerFair must fail.
ReclaimRequeuesNever(w, n) == FALSE

-----------------------------------------------------------------------------
(* Witnesses: each invariant is FALSE in a scenario that must be reachable *)

\* The cache still charges a Workload whose reservation is gone, because
\* the event handler did not run yet. A finished Workload does not count,
\* so that the trace shows a release (ReleaseAfterEviction) and then the
\* "back to pending" branch of the event handler.
NoStaleCacheEntry ==
    ~\E w \in Workloads :
        cache[w] # "none" /\ ~reserved[w] /\ ~finished[w] /\ ~inflight[w]

\* A comparison snapshot that removes finished Workloads before the
\* event handler sees them. It keeps entries that the scheduler assumed.
UsageWithoutFinishedCopies ==
    SumOver(CacheCharge,
            {v \in Workloads : ~(cache[v] = "synced" /\ stale[v] /\ finished[v])})

\* Broken: the scheduler uses the API state to drop a stale charge.
FitsQuotaWithoutFinishedCopies(w) ==
    UsageWithoutFinishedCopies - ReplacedCredit(w) + seen[w].count <= Quota

\* Origin: observed behavior (schedule takes the cache snapshot after
\* it pops the queue heads). Witness a rejection in that cycle, after
\* the API write finished another Workload and before its event.
NoRejectionOnStaleQuota ==
    [][~(\E w \in Workloads :
             FitsQuotaWithoutFinishedCopies(w) /\ RejectNoFit(w))]_vars

\* Origin: observed behavior (the TAS snapshot includes cached
\* reservations). Quota fits before and after the event. Only the TAS
\* placement fails before the event.
NoRejectionOnStaleTopology ==
    [][~(\E w \in Workloads :
             QuotaFitsSnapshot(w) /\
             UsageWithoutFinishedCopies + seen[w].count <= TASNodeCapacity /\
             RejectNoFit(w))]_vars

\* A Workload becomes inactive while its admission patch is in flight.
NoDeactivationDuringPatch ==
    ~\E w \in Workloads : inflight[w] /\ ~active[w]

\* A Workload that did not fit waits in the inadmissible list.
NoInadmissibleWait == ~\E w \in Workloads : queue[w] = "inadm"

\* The bulk move of a NoFit (SchedulingEquivalenceHashing) moves another
\* Workload with the same hash from the heap to the inadmissible list,
\* while its admission patch is in flight (the queue holds it again after
\* a deactivation and a reactivation).
NoBulkMoveDuringPatch == ~\E w \in Workloads : queue[w] = "inadm" /\ inflight[w]

\* The informer delivers an older object of a Workload (hist), not the
\* current object: the event handler handles a write that a later write
\* already replaced. It is an action property, because the state after
\* the step does not show which object the informer delivered.
NoEventFromHistory ==
    [][\A w \in Workloads : seen'[w] = seen[w] \/ seen'[w] = Obj(w)']_vars

\* A user changes the ClusterQueue, the ResourceFlavor, a Namespace or a
\* LimitRange, and the queue moves a Workload from the inadmissible list
\* back to the heap (RetryInadmissible). It is an action property, because
\* other steps reach the same state.
NoRetryOfInadmissible ==
    [][RetryInadmissible => \A w \in Workloads : queue[w] # "inadm"]_vars

\* All Workloads finish.
NotAllFinished == ~Done

\* The manager restarts while a Workload has a reservation. It is an
\* action property, because the state after the step does not show the
\* reservation before the step.
NoRestartWithReservation ==
    [][restarts' = restarts \/ ~\E w \in Workloads : Charged(w)]_vars

\* The manager restarts while an admission patch is in flight.
NoRestartDuringPatch ==
    [][restarts' = restarts \/ ~\E w \in Workloads : inflight[w]]_vars

\* A Workload waits for Requeued=True (the end of its backoff, or the
\* Requeued=True after another eviction) in the inadmissible list, while
\* the quota is free for it.
NoBackoffWait ==
    ~\E w \in Workloads : queue[w] = "inadm" /\ Parked(seen[w]) /\ FitsSnapshot(w)

\* The Workload reconciler sets Requeued=True after the restart of the
\* queue of a Workload without a reservation, which HoldAndDrain evicted.
\* It is an action property, because the release for a stopped queue
\* (UnreserveOnQueueStop) and the eviction of the preemptor reach the
\* same state.
NoRequeueAfterQueueRestart ==
    [][\A w \in Workloads :
          ~(bo[w] \in {"lq", "cq"} /\ bo'[w] = "none" /\ ~reserved[w] /\ ~reserved'[w])]_vars

\* A Workload gets a reservation again after its backoff.
NoReadmissionAfterBackoff ==
    ~\E w \in Workloads : reserved[w] /\ ~evicted[w] /\ rqCount[w] > 0

\* The second PodsReady timeout of a Workload (at backoffLimitCount)
\* sets DeactivationTarget.
NoDeactivationAtLimit ==
    ~\E w \in Workloads : dt[w] /\ rqCount[w] = BackoffLimit /\ BackoffLimit > 0

\* A deleted Workload still has a reservation while the Pods of its
\* suspended Job stop. With StopWaitsForPods, the quota stays charged
\* until the Pods are gone.
NoDrainAfterDeletion ==
    ~\E w \in Workloads :
        deleting[w] /\ Charged(w) /\ suspended[w] /\ running[w] > 0

\* A ClusterQueue is terminating while a Workload still has a reservation
\* in it, so the finalizer stays.
NoTerminatingCQWithReservation ==
    ~(cqMem = "terminating" /\ \E w \in Workloads : Charged(w))

\* DeactivationTarget makes the Workload reconciler deactivate a Workload.
NoDeactivationByTarget == ~\E w \in Workloads : dt[w] /\ ~active[w]

\* With StopWaitsForPods, the API server rejects write 3 of Job.Stop, and
\* the Pods of the Job stop while the Job keeps the stopping annotation.
NoPodsStopBeforeRestore == ~\E w \in Workloads : stopping[w] /\ running[w] = 0

\* The admission patch sets Admitted together with the reservation,
\* because all checks of the copy of the scheduler are Ready (a check
\* controller set Ready during an eviction, and the release kept the check
\* states). It is an action property, because the state after the step
\* does not show which step set Admitted.
NoAdmitAtReservation ==
    [][\A w \in Workloads : ~(~reserved[w] /\ reserved'[w] /\ admitted'[w])]_vars

\* The scheduler reserves quota that a Pod of a running Job gave back: the
\* sum of the admitted counts of the charged Workloads is above the quota.
NoAdmitOnReclaimedQuota ==
    SumOver([w \in Workloads |-> IF Charged(w) THEN admission[w] ELSE 0], Workloads) <= Quota

\* The Workload reconciler evicts a Workload for a Retry check.
NoEvictionOnRetry ==
    [][\A w \in Workloads : ~(~evicted[w] /\ evicted'[w] /\ Contract!HasRetry(w))]_vars

\* The Workload reconciler evicts an admitted Workload for HoldAndDrain.
NoDrainEviction == [][\A w \in Workloads : ~DrainOnQueueStop(w)]_vars

\* The stop policy of the LocalQueue changes to None, and the queue
\* manager pushes a Workload to the heap again.
NoResumeRequeue ==
    [][\A w \in Workloads :
          ~(LQStopped(w) /\ ~LQStopped(w)' /\ queue[w] = "none" /\ queue'[w] = "heap")]_vars

\* A Workload of one LocalQueue waits in the inadmissible list while the
\* other LocalQueue is stopped (the start of open finding 19).
NoInadmissibleWhileOtherLQStopped ==
    ~\E w, v \in Workloads : queue[w] = "inadm" /\ LQOf(v) # LQOf(w) /\ LQStopped(v)

-----------------------------------------------------------------------------
(* Liveness checks with less fairness                                      *)

\* TLC checks a liveness property P of FairSpec through the negation
\* CleanupFairness /\ ~P, in disjunctive normal form. Each SF_ condition is
\* a disjunction (<>[]~ENABLED A \/ []<>A), so n SF_ conditions give 2^n
\* cases. TLC checks each case on each strongly connected component of
\* the behavior graph. With 2 Workloads, CleanupFairness has 8 to 10 SF_
\* conditions, and the liveness check of one configuration took 4 to 27
\* minutes (docs/check-performance.md).
\*
\* The correct configurations check each property P(w) of one Workload
\* under Spec, with only the fairness F(w) that it needs:
\* \A w \in Workloads : F(w) => P(w). CleanupFairness implies each F(w)
\* (see each one below), so a pass also shows FairSpec => P. The negation
\* has the SF_ conditions of one Workload only. If a check fails, the
\* cause can be too little fairness: that is not a finding. Add the
\* missing condition to F(w), and run the check again.

\* The strict writes that free the quota of w: the Workload reconciler
\* evicts the inactive w, and the job reconciler releases the quota
\* (evicted), finishes w (the Job is done), or removes the finalizer
\* (deleted). The steps of the extensions that are off are never enabled.
FreeQuotaWrite(w) ==
    \/ EvictInactive(w) \/ ReleaseAfterEviction(w) \/ MarkFinished(w)
    \/ ReleaseDeleted(w)

\* The fairness that the release of the quota of w needs:
\* - WF_ HandleEvent(w): a strict write needs the current copy of w
\*   (StrictWrite), and only the event handler makes it current.
\* - WF_ StopJob(w) and WF_ PodStop(w): ReleaseAfterEviction and, with
\*   StopWaitsForPods, ReleaseDeleted wait until the Job is suspended and
\*   its Pods stopped. With StopWaitsForPods, StopJob(w) runs again after
\*   the Pods stop (write 3). A user write to the Workload does not
\*   disable these steps of the Job (they are not strict writes), so weak
\*   fairness is enough.
\* - WF_ SyncJobStatus(w), only with JobStatusLag: JobInactive reads
\*   status.active.
\* - SF_ FreeQuotaWrite(w): a user can change spec.active of w again and
\*   again. Each change makes the copy stale, so a strict write is enabled
\*   only from time to time. One SF_ of the disjunction gives 2 cases in
\*   the negation, not 2^4. CleanupFairness implies it, because
\*   SF_v(A) /\ SF_v(B) => SF_v(A \/ B), and ReleaseDeleted is never
\*   enabled without WorkloadDeletion.
\* - SF_ ReleaseAfterEviction(w) and SF_ MarkFinished(w), only with the
\*   tracked check states: a check controller can set Rejected again and
\*   again, so the Workload reconciler sets DeactivationTarget again and
\*   again. With a user who deactivates and reactivates w each time,
\*   EvictInactive of the evicted w is the step of FreeQuotaWrite in each
\*   round, and the release never happens
\*   (MCControllers.check-states-two.cfg).
ReleaseFairness(w) ==
    /\ WF_vars(HandleEvent(w))
    /\ WF_vars(StopJob(w))
    /\ WF_vars(PodStop(w))
    /\ JobStatusLag => WF_vars(SyncJobStatus(w))
    /\ SF_vars(FreeQuotaWrite(w))
    /\ TracksChecks => SF_vars(ReleaseAfterEviction(w)) /\ SF_vars(MarkFinished(w))

ContractEvictionCompletesIfFair ==
    \A w \in Workloads :
        ReleaseFairness(w) => Contract!EvictionCompletesFor(w)

ContractJobCompletionFreesQuotaIfFair ==
    \A j \in Jobs :
        (\A w \in SlicesOf(j) : ReleaseFairness(w))
            => Contract!JobCompletionFreesQuotaFor(j)

ContractDeactivationFreesQuotaIfFair ==
    \A w \in Workloads :
        ReleaseFairness(w) => Contract!DeactivationFreesQuotaFor(w)

\* The job reconciler writes the reclaimable count (SF_: other writes make
\* the copy stale), and the release of an evicted Workload completes
\* (ReleaseFairness): the job reconciler skips an evicted Workload with a
\* reservation.
ContractReclaimCompletesIfFair ==
    \A w \in Contract!NonSlices :
        ReleaseFairness(w) /\ SF_vars(UpdateReclaimable(w))
            => Contract!ReclaimCompletesFor(w)

ContractDeletionFreesQuotaIfFair ==
    \A w \in Workloads :
        ReleaseFairness(w) => Contract!DeletionFreesQuotaFor(w)

\* The Workload reconciler evicts w for a Retry check. It needs the event
\* handler (the eviction is a strict write) and SF_ EvictOnRetry(w): a
\* user or a check controller can make the copy stale again and again.
\* After a Rejected check, the Workload reconciler deactivates w with
\* DeactivationTarget first (SF_ DeactivateByTarget). ExtensionFairness
\* implies these conditions.
ContractRetryEvictsIfFair ==
    \A w \in Workloads :
        /\ WF_vars(HandleEvent(w))
        /\ SF_vars(EvictOnRetry(w))
        /\ SF_vars(DeactivateByTarget(w))
        => Contract!RetryEvictsFor(w)

\* The Workload reconciler deactivates w for a Rejected check: it sets
\* DeactivationTarget (TargetOnReject), then spec.active=false
\* (DeactivateByTarget). Both are strict writes.
ContractRejectedDeactivatesIfFair ==
    \A w \in Workloads :
        /\ WF_vars(HandleEvent(w))
        /\ SF_vars(TargetOnReject(w))
        /\ SF_vars(DeactivateByTarget(w))
        => Contract!RejectedDeactivatesFor(w)

\* CacheReleasesQuota needs only the event handler: it removes the cache
\* entry of w when it handles the write that removed the reservation.
CacheReleasesQuotaIfFair ==
    \A w \in Workloads : WF_vars(HandleEvent(w)) => CacheReleasesQuotaFor(w)

\* The backoff of w ends after the Workload reconciler clears requeueAt
\* and sets Requeued=True. Both are strict writes, so the event handler
\* must deliver the earlier writes. A user can make the copy stale again
\* and again, so the writes need SF_ (RequeueStep).
BackoffEndsIfFair ==
    \A w \in Workloads :
        /\ WF_vars(HandleEvent(w))
        /\ SF_vars(RequeueStep(w))
        => BackoffEndsFor(w)

\* DrainEvicts needs the eviction for HoldAndDrain. It is a strict write,
\* so the event handler must deliver the earlier writes, and the
\* admission patch must complete.
DrainEvictsIfFair ==
    \A w \in Workloads :
        /\ WF_vars(HandleEvent(w))
        /\ SF_vars(PatchDone(w))
        /\ SF_vars(DrainOnQueueStop(w))
        => DrainEvictsFor(w)

\* StopReleases needs the release for a stopped queue. A Workload with
\* DeactivationTarget gets the release only after the deactivation
\* (DeactivateByTarget) and the eviction (EvictInactive).
StopReleasesIfFair ==
    \A w \in Workloads :
        /\ WF_vars(HandleEvent(w))
        /\ SF_vars(PatchDone(w))
        /\ SF_vars(UnreserveOnQueueStop(w))
        /\ SF_vars(DeactivateByTarget(w))
        /\ SF_vars(EvictInactive(w))
        => StopReleasesFor(w)

-----------------------------------------------------------------------------
(* State constraints *)

\* The terminating Pods of a Job are at most MaxCount. Without a bound, a
\* Job can run and stop again and again while old Pods terminate, and the
\* state space has no end. MCControllers.terminating.cfg uses it.
TerminatingBound == \A w \in Workloads : terminating[w] <= MaxCount


-----------------------------------------------------------------------------
(* Inductive check *)

\* A filter on the start states. The correct inductive check uses all
\* states that satisfy IndInv.
StartFilter(r) == TRUE

\* Split the mixed-count start states by the activity of the Workload
\* with count 1. Both parts check all next steps.
StartCountOneActive(r) == r.count # 1 \/ r.active
StartCountOneInactive(r) == r.count # 1 \/ ~r.active

\* The broken inductive check starts only from states that are not stale.
\* Without this limit, TLC must build a very large set of start states.
\* The limit does not weaken the result: one start state that satisfies
\* the invariant and breaks it in one step is enough.
StartNotStale(r) == ~r.stale

\* All records of the object, the Job and the scheduler of one Workload,
\* without the informer copy. terminating is 0 when TerminatingPods is
\* FALSE (a lemma of LocalLemmas), so the type uses only 0 then. In the
\* same way, the variables of an extension that is off are only FALSE.
ObjType(counts, reservations) ==
    [count: counts, created: {TRUE}, active: BOOLEAN, reserved: reservations,
     admission: 0..MaxCount, admitted: BOOLEAN, evicted: BOOLEAN,
     finished: BOOLEAN,
     deleting: IF WorkloadDeletion THEN BOOLEAN ELSE {FALSE},
     gone: IF WorkloadDeletion THEN BOOLEAN ELSE {FALSE},
     dt: IF DTPossible THEN BOOLEAN ELSE {FALSE},
     suspended: BOOLEAN,
     stopping: IF StopWaitsForPods THEN BOOLEAN ELSE {FALSE},
     running: 0..MaxCount,
     jobDone: BOOLEAN, statusActive: 0..MaxCount,
     terminating: IF TerminatingPods THEN 0..MaxCount ELSE {0},
     queue: QueueStates,
     cache: CacheStates, inflight: BOOLEAN,
     copyDT: IF DTPossible THEN BOOLEAN ELSE {FALSE},
     preemptExpected: BOOLEAN,
     bo: BoStates,
     rqCount: IF TracksBackoff THEN 0..BackoffLimit ELSE {0},
     reclaimable: IF Reclaims THEN 0..MaxCount ELSE {0},
     succeeded: IF Reclaims THEN 0..MaxCount ELSE {0},
     copyCount: IF Reclaims THEN 1..MaxCount ELSE {0}]

\* The fields of a copy without count, admission and created. Without an
\* elastic Job, these three have one value for each record (CopyLemmas),
\* so TLC does not enumerate them. With ReclaimablePods, the admission of
\* the copy can be below the count (CopyLemmas), so the type has it.
CopyStatusType ==
    [active: BOOLEAN, reserved: BOOLEAN, admitted: BOOLEAN, evicted: BOOLEAN,
     finished: BOOLEAN,
     deleting: IF WorkloadDeletion THEN BOOLEAN ELSE {FALSE},
     gone: IF WorkloadDeletion THEN BOOLEAN ELSE {FALSE},
     dt: IF DTPossible THEN BOOLEAN ELSE {FALSE},
     checks: [Checks -> CheckStates],
     bo: BoStates,
     reclaimable: IF Reclaims THEN 0..MaxCount ELSE {0},
     admission: IF Reclaims THEN 0..MaxCount ELSE {0}]

\* The copy c with the count, the admission and created of the record o.
WithObjFields(c, o) ==
    [active |-> c.active, reserved |-> c.reserved, admitted |-> c.admitted,
     evicted |-> c.evicted, finished |-> c.finished, deleting |-> c.deleting,
     gone |-> c.gone, dt |-> c.dt, count |-> o.count,
     admission |-> IF Reclaims THEN c.admission
                   ELSE IF c.reserved THEN o.count ELSE 0,
     created |-> TRUE,
     checks |-> c.checks, bo |-> c.bo, reclaimable |-> c.reclaimable]

\* The records of one Workload that satisfy the lemmas. TLC filters the
\* records without the check states and the informer copy first
\* (ObjInv), then adds the check states (ChecksLemma). For a copy that
\* is current, CopyLemmas allows only the current object. Enumerate
\* other copies only for stale records, then filter the records again. The steps keep each set below the limit of TLC
\* (1,000,000 elements): with the tracked check states, the set of all
\* typed records is larger. A copy that is not stale is the object (a lemma of
\* CopyLemmas). This is much smaller than all typed states of all
\* Workloads.
\* Limit the object records to the counts and reservations of this part
\* before generating their copies. If the scheduler has no copy of a
\* Workload, ChecksLemma only allows PendingChecks in copyChecks.
LocalStates(counts, reservations) ==
    LET CheckFns == [Checks -> CheckStates]
        CopyCheckFns(o) == IF o.inflight \/ o.queue = "nom" THEN CheckFns ELSE {PendingChecks}
        objs == UNION {{o @@ [checks |-> ck, copyChecks |-> cc] :
                            ck \in CheckFns, cc \in CopyCheckFns(o)} :
                        o \in {r \in ObjType(counts, reservations) : ObjInv(r)}}
    IN  UNION {{r \in
                    ({o @@ [seen |-> RecObj(o), stale |-> FALSE]}
                     \cup {o @@ [seen |-> WithObjFields(c, o), stale |-> TRUE] :
                               c \in CopyStatusType}) :
                   CopyLemmas(r) /\ CacheLemma(r) /\ BackoffCopyLemma(r) /\ StartFilter(r)} :
               o \in objs}

\* Sets the variables from f, a function from Workloads to records.
AssignLocal(f) ==
    /\ count        = [w \in Workloads |-> f[w].count]
    /\ active       = [w \in Workloads |-> f[w].active]
    /\ reserved     = [w \in Workloads |-> f[w].reserved]
    /\ admission    = [w \in Workloads |-> f[w].admission]
    /\ admitted     = [w \in Workloads |-> f[w].admitted]
    /\ evicted      = [w \in Workloads |-> f[w].evicted]
    /\ finished     = [w \in Workloads |-> f[w].finished]
    /\ deleting     = [w \in Workloads |-> f[w].deleting]
    /\ gone         = [w \in Workloads |-> f[w].gone]
    /\ dt           = [w \in Workloads |-> f[w].dt]
    /\ checks       = [w \in Workloads |-> f[w].checks]
    /\ created      = [w \in Workloads |-> TRUE]
    /\ replFor      = [w \in Workloads |-> NoSlice]
    /\ parallelism  = [w \in Workloads |-> f[w].count]
    /\ suspended    = [w \in Workloads |-> f[w].suspended]
    /\ stopping     = [w \in Workloads |-> f[w].stopping]
    /\ running      = [w \in Workloads |-> f[w].running]
    /\ jobDone      = [w \in Workloads |-> f[w].jobDone]
    /\ statusActive = [w \in Workloads |-> f[w].statusActive]
    /\ terminating  = [w \in Workloads |-> f[w].terminating]
    /\ queue        = [w \in Workloads |-> f[w].queue]
    /\ cache        = [w \in Workloads |-> f[w].cache]
    /\ inflight     = [w \in Workloads |-> f[w].inflight]
    /\ older        = [w \in Workloads |-> {}]
    /\ copyDT       = [w \in Workloads |-> f[w].copyDT]
    /\ copyCount    = [w \in Workloads |->
                         IF Reclaims THEN f[w].copyCount ELSE f[w].count]
    /\ copyChecks   = [w \in Workloads |-> f[w].copyChecks]
    /\ preemptExpected = [w \in Workloads |-> f[w].preemptExpected]
    /\ seen         = [w \in Workloads |-> f[w].seen]
    /\ stale        = [w \in Workloads |-> f[w].stale]
    /\ hist         = [w \in Workloads |-> <<>>]
    \* Every set that satisfies BulkLemma. With the stop policies, every
    \* set of hashes (see BulkLemma).
    /\ bulkMoved    \in IF TracksStop THEN SUBSET Hashes
                       ELSE SUBSET ({Hash(f[v].seen, v) :
                                       v \in {x \in Workloads :
                                                (f[x].queue = "inadm" \/ f[x].deleting)
                                                /\ f[x].cache = "none"
                                                /\ ~Parked(f[x].seen)}}
                                    \cup StaleHashes)
    \* Without CQDeletion, only one value is possible (IndInvGlobal). The
    \* sets are small, so that TLC does not test the other values.
    /\ cqObj        \in IF CQDeletion THEN CQObjStates ELSE {"live"}
    /\ cqMem        \in IF CQDeletion THEN CQMemStates ELSE {"active"}
    /\ lqStop       \in [LocalQueues -> IF TracksStop THEN StopPolicies ELSE {"None"}]
    /\ cqStop       \in IF TracksStop THEN StopPolicies ELSE {"None"}
    \* The steps after a restart are the steps of a start state with
    \* restarts = 0, so one value is enough.
    /\ restarts     = 0
    /\ orphan       = [w \in Workloads |-> {}]
    /\ bo           = [w \in Workloads |-> f[w].bo]
    /\ rqCount      = [w \in Workloads |-> f[w].rqCount]
    /\ reclaimable  = [w \in Workloads |-> f[w].reclaimable]
    /\ succeeded    = [w \in Workloads |-> f[w].succeeded]
    \* TypeOK and the local lemmas hold by the construction of f.
    /\ IndInvGlobal

\* Picks a record of states (LocalStates) for each Workload in S, one at a
\* time. This is the same as \E f \in [Workloads -> states], but TLC does
\* not build the set of all functions, which has more than 1,000,000
\* elements (the limit of TLC).
RECURSIVE PickLocal(_, _, _)
PickLocal(S, f, states) ==
    IF S = {} THEN AssignLocal(f)
    ELSE LET w == CHOOSE x \in S : TRUE
         IN  \E r \in states : PickLocal(S \ {w}, f @@ (w :> r), states)

\* All states that satisfy IndInv. With NoCacheLemma as CacheLemma (or
\* NoStoppingLemma as StoppingLemma), also the states that break only that
\* lemma.
IndInit == PickLocal(Workloads, [x \in {} |-> 0], LocalStates(1..MaxCount, BOOLEAN))

\* Split the initial states of the one-Workload check by reservation.
\* Each part checks all next steps, including steps that change it.
IndInitReservation(res) ==
    PickLocal(Workloads, [x \in {} |-> 0],
              LocalStates(1..MaxCount, {res}))

IndInitNoReservation == IndInitReservation(FALSE)
IndInitCheckReserved == IndInitReservation(TRUE)

\* Split the two-Workload start states by their counts. In the mixed
\* case, the two names are interchangeable by Symmetry.
IndInitCounts(a, b) ==
    LET first == CHOOSE w \in Workloads : TRUE
        second == CHOOSE w \in Workloads \ {first} : TRUE
        firstStates == LocalStates({a}, BOOLEAN)
        secondStates == IF a = b THEN firstStates ELSE LocalStates({b}, BOOLEAN)
    IN  \E x \in firstStates, y \in secondStates :
            AssignLocal((first :> x) @@ (second :> y))

IndInitCounts11 == IndInitCounts(1, 1)
IndInitCounts12 == IndInitCounts(1, 2)
IndInitCounts22 == IndInitCounts(2, 2)

\* The Workloads are symmetric: each one has its own Job, and no step
\* depends on the name of a Workload. Only the configurations that check
\* no liveness property use this symmetry: the inductive checks and the
\* safety configurations.
Symmetry == Permutations(Workloads)

=============================================================================
