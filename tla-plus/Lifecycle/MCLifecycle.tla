----------------------------- MODULE MCLifecycle -----------------------------
(***************************************************************************)
(* Model checking for Lifecycle. This module holds only what TLC needs.    *)
(*                                                                         *)
(* - Broken variants: a MCLifecycle.broken-<name>.cfg replaces one         *)
(*   operator of Lifecycle with a variant (Op <- BrokenOp). TLC must find  *)
(*   a violation. This shows that the property can fail.                   *)
(* - Witnesses: a MCLifecycle.witness-<name>.cfg checks an invariant that  *)
(*   says "this scenario never happens". TLC must find a violation. The    *)
(*   trace shows that the model reaches the scenario.                      *)
(* - IndInit: the start states of the inductive check.                     *)
(***************************************************************************)
EXTENDS Lifecycle

-----------------------------------------------------------------------------
(* Bounds *)

\* No elastic Job. A .cfg file has no tuples, so the configurations set the
\* constant ElasticSlices with an override: ElasticSlices <- NoElasticSlices.
NoElasticSlices == <<>>

\* The elastic configurations: two slots of one elastic Job. The
\* configurations name the Workloads with strings, so that this module
\* needs no new constant. ElasticSlices has one sequence for each elastic
\* Job.
TwoSlots == <<<<"s1", "s2">>>>

\* The configurations with two elastic Jobs. TwoJobs: the Job s has two
\* slots (it can scale up), and the Job t has one slot (it can scale down
\* in place). TwoOneSlotJobs: each Job has one slot, so that the
\* inductive check and the liveness check stay small.
TwoJobs        == <<<<"s1", "s2">>, <<"t1">>>>
TwoOneSlotJobs == <<<<"s1">>, <<"t1">>>>

\* State constraint of MCLifecycle.elastic-two-jobs.cfg: no user
\* deactivates a Workload. With the deactivation, the configuration took
\* more than 15 minutes in CI. MCLifecycle.elastic-two-jobs-liveness.cfg
\* checks the deactivation with two Jobs of one slot each.
AllActive == \A w \in Workloads : active[w]

\* Partial admission: each Workload has minCount 1, so the scheduler can
\* admit any count from 1 to the count of the Workload.
\* MCLifecycle.partial.cfg and MCLifecycle.inductive-partial.cfg replace
\* MinCount with it.
PartialMinCount(w) == 1

\* The configurations that track the AdmissionCheck states replace
\* CheckNames with one of these: one check, or two checks, so that one
\* check can be Ready while the other is Retry or Rejected.
OneCheck  == {"ac1"}
TwoChecks == {"ac1", "ac2"}

\* The configurations with a Job with an external controller replace
\* ExternalJobs with this: the Job of the Workload "w1" has
\* spec.managedBy kueue.x-k8s.io/multikueue, and the other Jobs do not.
\* These configurations name the Workloads with strings.
OneExternal == {"w1"}

\* The single Job in the terminal event configurations.
OneJob == {"w1"}

\* The reclaim configurations replace ReclaimablePods with this: Pods of a
\* Job succeed one by one, and the job reconciler writes the reclaimable
\* count (the gate ReclaimablePods, on by default in Kueue).
ReclaimablePodsOn == TRUE

\* The configurations with quota changes replace QuotaValues with one of
\* these: a user or a DynamicQuotaOrchestrator can set each value at any
\* time (ChangeQuota).
QuotaOneToTwo   == {1, 2}
QuotaOneToThree == {1, 2, 3}

-----------------------------------------------------------------------------
(* Broken variants *)

\* The scheduler skips the quota check.
\* MCLifecycle.broken-quota.cfg: QuotaSafety must fail.
FitsIgnoreQuota(w, n) == TRUE

\* The job reconciler releases the quota while Pods still run.
\* MCLifecycle.broken-release-before-drain.cfg: CapacitySafety must fail,
\* although QuotaSafety holds.
CanReleaseWithoutDrain(w) == TRUE

\* The job reconciler starts the Job when the quota is reserved, before the
\* AdmissionChecks are Ready.
\* MCLifecycle.broken-start-before-checks.cfg: RunOnlyWhenAdmitted must fail.
CanStartWhenReserved(w) == reserved[w] /\ ~evicted[w]

\* The scheduler also considers inactive Workloads (issue #6711).
\* MCLifecycle.broken-reserve-inactive.cfg: InactiveNeverReserved must fail.
SchedulableEvenIfInactive(w) == TRUE

\* A Job can end or disappear while it still has active Pods.
BrokenJobEndsDrained(j) ==
    /\ j \in Jobs /\ ~jobDone[j]
    /\ jobDone' = [jobDone EXCEPT ![j] = TRUE]
    /\ UNCHANGED <<wlVars, suspended, running, succeeded, parallelism, nominalQuota>>

\* The job reconciler also counts the running Pods as reclaimable.
\* MCLifecycle.broken-reclaim-too-many.cfg: RunOnlyWithinCharge must fail.
ReclaimTargetCountsRunning(w) == Min(succeeded[w] + running[w], count[w] - 1)

\* The job reconciler never records the Pods that succeeded.
ReclaimWriteNever(w, r) == FALSE

\* A lemma of IndInv that a broken inductive configuration removes:
\* AdmissionLemma, JobDoneLemma, DrainLemma or ReclaimLemma <- NoLemma.
\* TLC must find a violation of IndInv. This shows that the inductive
\* check is not vacuous and that the lemma matters.
NoLemma(w) == TRUE

\* ElasticJobLemma without the order of the slots: a later slot can exist
\* before an earlier one. MCLifecycle.broken-inductive-elastic-lemma.cfg:
\* IndInv must fail (a new slot replaces a later slot).
ElasticJobLemmaNoOrder(j) ==
    (\A w \in SlicesOf(j) : ~Charged(w)) =>
        running[j] = 0 /\ (suspended[j] \/ jobDone[j])

\* The cache keeps a finished Workload, so its quota is never free.
\* MCLifecycle.broken-finished-keeps-quota.cfg: JobCompletionFreesQuota
\* must fail.
ChargedEvenIfFinished(w) == reserved[w]

\* The job reconciler never removes the finalizer of a deleted Workload with
\* a reservation, so the deletion never completes.
\* MCLifecycle.broken-deletion-keeps-quota.cfg: DeletionFreesQuota must
\* fail.
CanRemoveNever(w) == FALSE

\* The Workload reconciler admits a Workload after its checks, also when
\* the Workload is inactive.
\* MCLifecycle.broken-admit-inactive.cfg: InactiveNeverAdmitted must fail.
CanAdmitEvenIfInactive(w) == TRUE

\* The job reconciler does not examine a done Job first. It releases the
\* quota of an evicted Workload whose suspended Job is done, so the
\* Workload goes back to the queue with a done Job.
\* MCLifecycle.broken-job-done-ignored.cfg: IndInv must fail (the lemma
\* "Pending => ~jobDone"). This shows that the lemma needs JobNotDone.
JobNotDoneIgnored(w) == TRUE

\* Kueue finishes a slot of the elastic Job also when the other slots do
\* not cover the running Pods.
\* MCLifecycle.broken-retire-uncovered.cfg: SafeRetirement must fail.
CanRetireUncovered(w) == TRUE

\* The scheduler subtracts the charge of the elastic Job twice when it
\* checks the quota for a slot.
\* MCLifecycle.broken-credit-twice.cfg: QuotaSafety must fail.
FitsCreditTwice(w, n) ==
    LET jc == JobCharge(JobOf(w))
    IN  Usage - 2 * jc + Max(jc, Min(n, count[w])) <= Quota

\* A new slot can name any Workload in the annotation replacement-for,
\* also itself or a slot that does not exist.
\* MCLifecycle.broken-chain-any.cfg: SliceChainSound must fail.
ReplacementTargetsAny(w) == {NoSlice} \cup Workloads

\* Kueue removes the scheduling gate of the Pods of the elastic Job up to
\* spec.parallelism, not up to the granted count.
\* MCLifecycle.broken-pods-above-grant.cfg: RunOnlyWithinAdmission must
\* fail.
PodLimitParallelism(j) == parallelism[j]

\* The Workload reconciler and the reservation write set Admitted also when
\* a check is not Ready.
\* MCLifecycle.broken-admit-before-ready.cfg: AdmittedOnlyWhenChecksReady
\* must fail.
ChecksAllowAdmitAlways(w) == TRUE

\* An eviction keeps the check states.
\* MCLifecycle.broken-eviction-keeps-checks.cfg: EvictionResetsChecks must
\* fail.
ChecksKeptOnEviction(w) == checks[w]

\* The Workload reconciler never evicts for a Retry check.
\* MCLifecycle.broken-retry-never-evicts.cfg: RetryEvictsWorkload must
\* fail.
RetryEvictsNever(w) == FALSE

\* The Workload reconciler never deactivates for a Rejected check.
\* MCLifecycle.broken-reject-never-deactivates.cfg: RejectedDeactivates
\* must fail.
RejectDeactivatesNever(w) == FALSE

\* FailToStart and UnreserveOnQueueStop end the charge of a Workload with
\* an external controller also while its copy of status.active is above 0.
\* MCLifecycle.broken-external-drained.cfg: RunOnlyWithinAdmission must
\* fail.
ExternalDrainedAlways(w) == TRUE

\* The copy of status.active of a suspended Job with an external
\* controller rises also without a charged quota.
\* MCLifecycle.broken-external-rise.cfg: RunOnlyWithinAdmission must fail.
PodMayStartUnbounded(j) == ~suspended[j] \/ j \in ExternalJobs

\* The quota of the ClusterQueue counts only the largest charge of all
\* slots, as if all elastic Jobs were one Job (the usage before the
\* contract had two elastic Jobs). MCLifecycle.broken-one-charge.cfg:
\* CapacitySafety must fail: a scale-up of one Job fits beside the other
\* Job, and the two Jobs run more Pods than the quota.
UsageOneCharge ==
    SumOver(admission, {w \in NonSlices : Charged(w)})
    + MaxOf({Charge(w) : w \in Slices})

\* A new slot can replace a slot of another elastic Job.
\* MCLifecycle.broken-chain-other-job.cfg: SliceChainSound must fail (its
\* conjunct "the same Job").
ReplacementTargetsOtherJob(w) == {NoSlice} \cup {v \in Slices : created[v]}

\* The scheduler checks the fit against the quota at the start, not
\* against the current quota.
\* MCLifecycle.broken-reserve-above-quota.cfg: ReserveWithinQuota must
\* fail.
FitsInitialQuota(w, n) ==
    LET jc == JobCharge(JobOf(w))
    IN  Usage - jc + Max(jc, Min(n, count[w])) <= Quota

-----------------------------------------------------------------------------
(* Witnesses: each invariant is FALSE in a scenario that must be reachable *)

\* A Workload waits because the free quota is too small.
NoWorkloadWaitsForQuota ==
    ~\E w \in Workloads : Pending(w) /\ Schedulable(w) /\ ~Fits(w, count[w])

\* An evicted Workload keeps its quota while its Pods still run.
NoDrainAfterEviction ==
    ~\E w \in Workloads : evicted[w] /\ Charged(w) /\ running[w] > 0

\* A Workload has a reservation and waits for its AdmissionChecks.
NoWaitForChecks ==
    ~\E w \in Workloads : reserved[w] /\ ~admitted[w] /\ ~evicted[w] /\ ~finished[w]

\* An evicted Workload released its quota and is back in the queue, so the
\* scheduler can reserve quota for it again.
NoRequeueAfterEviction ==
    ~\E w \in Workloads : evicted[w] /\ Pending(w) /\ Schedulable(w)

\* All Workloads finish.
NotAllFinished == ~Done

\* The Job controller completes a Job that Kueue suspended.
NoSuspendedJobCompletes == ~\E w \in Workloads : suspended[w] /\ jobDone[w]

\* A Job ends before the scheduler reserves quota for its Workload.
NoJobEndsBeforeReservation ==
    ~\E j \in Jobs : jobDone[j] /\ ~reserved[j] /\ ~evicted[j] /\ ~finished[j]

\* The Job of an admitted Workload cannot start, and the job reconciler
\* sets Finished without a done Job.
NoFinishedWithoutJobDone == ~\E w \in Workloads : finished[w] /\ ~jobDone[w]

\* A deleted Workload keeps its quota while the Pods of its stopped Job
\* still run.
NoDrainAfterDeletion ==
    ~\E w \in Workloads : deleting[w] /\ Charged(w) /\ suspended[w] /\ running[w] > 0

\* A new slot of the elastic Job got a reservation, and Kueue finished the
\* slot with a reservation that it replaces: a scale-up.
NoScaleUp ==
    ~\E w \in Workloads :
        /\ IsSlice(w) /\ replFor[w] # NoSlice /\ reserved[w] /\ ~finished[w]
        /\ reserved[replFor[w]] /\ finished[replFor[w]]

\* A scale-down of the elastic Job freed quota, and the running Pods of all
\* Jobs exceed the nominal quota while the extra Pods still run (KEP-77,
\* Story 1; see Lifecycle!CapacitySafety).
NoScaleDownOvercommit == RunningPods <= Quota

\* The Job of a Workload with a partial admission runs: its admitted count
\* is below its count.
NoPartialRun ==
    ~\E w \in NonSlices :
        ~suspended[w] /\ running[w] > 0 /\ admission[w] < count[w]

\* A Pod of a running Job succeeded, and the quota of the Workload is below
\* its admitted count: Kueue gave back the quota of the Pod (the gate
\* ReclaimablePods).
NoQuotaGivenBack ==
    ~\E w \in NonSlices :
        ~suspended[w] /\ running[w] > 0 /\ Charge(w) < admission[w]

\* Kueue lowers the admitted count of a slot of the elastic Job while the
\* slot keeps its reservation (ShrinkAdmission, after a partial
\* preemption). An action property: a reservation sets the admitted count
\* from 0, and a release sets it to 0.
NoShrinkAdmission ==
    [][\A w \in Workloads :
          admission[w] # 0 /\ admission'[w] # 0 => admission'[w] >= admission[w]]_vars

\* Kueue finished a slot of the elastic Job while the Job runs Pods.
NoRetireWhileRunning ==
    ~\E w \in Workloads :
        IsSlice(w) /\ finished[w] /\ ~jobDone[JobOf(w)] /\ running[JobOf(w)] > 0

\* The Workload reconciler removes a reservation without an eviction and
\* without a deletion (UnreserveOnQueueStop). It is an action property:
\* the state after the step is also reachable by other steps.
NoReleaseWithoutEviction ==
    [][\A w \in Workloads :
          reserved[w] /\ ~reserved'[w] /\ ~finished'[w] =>
              evicted[w] \/ deleting[w]]_vars

\* The Workload reconciler evicts a Workload for a Retry check. An action
\* property: the step from a state with a Retry check to an evicted
\* Workload.
NoEvictionOnRetry ==
    [][\A w \in Workloads : ~(~evicted[w] /\ evicted'[w] /\ HasRetry(w))]_vars

\* The Workload reconciler deactivates a Workload for a Rejected check.
NoDeactivationOnReject ==
    [][\A w \in Workloads : ~(active[w] /\ ~active'[w] /\ HasRejected(w))]_vars

\* The reservation write sets Admitted, because the checks of the Workload
\* are still Ready from an earlier reservation (the release of
\* UnreserveOnQueueStop does not set the checks to Pending).
NoAdmitAtReservation ==
    [][\A w \in Workloads : ~(~reserved[w] /\ reserved'[w] /\ admitted'[w])]_vars

\* A check controller set Retry after the eviction set the checks to
\* Pending, and the job reconciler released the quota: the Workload
\* reconciler must set the checks to Pending again (ResetRetryChecks).
NoRetryAfterRelease ==
    ~\E w \in Workloads : evicted[w] /\ ~reserved[w] /\ HasRetry(w)

\* A Job gets a terminal condition while its status.active is 0: the copy
\* of the end of a remote Job (ExternalJobs, CanComplete). An action
\* property: a Job with running Pods gets the same state after JobComplete.
NoCompleteWithoutRunning ==
    [][\A j \in Jobs : ~(~jobDone[j] /\ jobDone'[j] /\ running[j] = 0)]_vars

\* The status.active of a suspended Job rises: the copy of a remote Job that
\* runs before the admission, or that keeps its Pods after a stop
\* (ExternalJobs, PodMayStart).
\* The running Pods exceed the current nominal quota: Kueue does not evict
\* the admitted Workloads after a decrease of the quota (ChangeQuota).
NoPodsAboveQuota == RunningPods <= nominalQuota

NoRiseWhileSuspended ==
    [][\A j \in Jobs : ~(suspended[j] /\ suspended'[j] /\ running'[j] > running[j])]_vars

-----------------------------------------------------------------------------
(* Inductive check *)

\* All states that satisfy IndInv. TLC enumerates TypeOK first. IndBody
\* leaves out the second check of TypeOK for each state, which makes the
\* inductive check faster.
IndInit == TypeOK /\ IndBody

\* The start states of MCLifecycle.inductive-two-jobs.cfg (TwoOneSlotJobs):
\* the states of IndInit in which each slot exists and replaces no slot.
\* Each slot of TwoOneSlotJobs is the first slot of its Job: it exists at
\* the start (CreatedAtStart), and no step removes it or changes replFor
\* (only CreateSlice writes replFor, for a slot that does not exist). So
\* no reachable state is left out, and each step keeps the restriction.
\* The two equalities come first, so that TLC does not enumerate the
\* other values of created and replFor (TypeOK then only tests them).
IndInitCreated ==
    /\ created = [w \in Workloads |-> TRUE]
    /\ replFor = [w \in Workloads |-> NoSlice]
    /\ IndInit

=============================================================================
