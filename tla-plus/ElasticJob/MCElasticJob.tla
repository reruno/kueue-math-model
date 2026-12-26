---------------------------- MODULE MCElasticJob ----------------------------
(***************************************************************************)
(* Model checking for ElasticJob. This module holds only what TLC needs,   *)
(* as MCControllers. It extends MCControllers, so the configurations can   *)
(* use the contract overrides of Controllers.                              *)
(***************************************************************************)
EXTENDS ElasticJob, MCControllers, TLC

-----------------------------------------------------------------------------
(* Bounds *)

\* Two slots of the elastic Job. The configurations name the Workloads with
\* strings, because a .cfg file has no tuples. ElasticSlices has one
\* sequence for each elastic Job.
TwoSlots == <<<<"s1", "s2">>>>

\* The configurations two-jobs-*: two elastic Jobs that compete for the
\* quota. The Job s has two slots, so that it can scale up (a new slot).
\* The Job t has one slot: it can scale down in place, but it cannot scale
\* up (model limit 1 of ElasticJob). With two slots for t, the state
\* space has too many states for a CI job.
TwoJobs == <<<<"s1", "s2">>, <<"t1">>>>

\* The first elastic Job. The configurations with one elastic Job, and the
\* operators below that are about one Job, use it.
EJ == ElasticSlices[1][1]

\* State constraint of MCElasticJob.small.cfg and MCElasticJob.checks.cfg:
\* only the runs of at most ShortRunDepth states (TLCGet("level"); an
\* initial state has level 1). TLC checks each of these runs, but no
\* longer run. MCElasticJob.start1.cfg and MCElasticJob.start2.cfg check
\* all runs with the same bounds (start1 with AtMostOneInactive). The
\* traces of the finding and witness configurations of ElasticJob have at
\* most 20 states.
\* The level of a state is the length of the run in which TLC found it
\* first. With more than one TLC worker, a worker can find a state first
\* in a longer run, so the count of states changed between runs. With one
\* worker, TLC searches level by level, and the level is the length of the
\* shortest run: the result is the same each time. So the configurations
\* that use ShortRun have the line "\* workers: 1" (hack/tlc.sh).
\* A variable that counts the steps also gives the same result each time,
\* but each state then has one copy for each length of a run to it, and
\* each configuration of ElasticJob must give the variable a value.
ShortRunDepth == 20
ShortRun == TLCGet("level") <= ShortRunDepth

\* The split of a long configuration by the start count of the elastic Job
\* (README.md, "The time of a CI job"). ElasticStart(n) is ElasticInit
\* with spec.parallelism = n at the start. Each behavior starts in one of
\* these sets, so the parts ElasticStart(1) to ElasticStart(MaxCount)
\* together check exactly the behaviors of ElasticInit.
\* With MaxCount = 2, Scale has only one target (the other count), so the
\* start count fixes the plan of the user: the counts alternate, and only
\* the time of each Scale step is free. spec.parallelism is then a
\* function of the start count and of scales, so the reachable states of
\* the parts are also disjoint: the parts check no state twice.
ElasticStart(n) == ElasticInit /\ parallelism[EJ] = n
ElasticStart1 == ElasticStart(1)
ElasticStart2 == ElasticStart(2)

\* The split of the configurations two-jobs-* by the start counts of the
\* two elastic Jobs: spec.parallelism = a for the Job s, and b for the Job
\* t. As for ElasticStart, the parts together check exactly the behaviors
\* of ElasticInit. Scale changes the count of one Job, so a part can reach
\* the states of another part only with other start counts: with
\* MaxCount = 2 and ScaleBudget = 1, the start counts and scales give the
\* counts of both Jobs, so the parts check no state twice.
TwoJobsStart(a, b) ==
    /\ ElasticInit
    /\ parallelism[ElasticSlices[1][1]] = a
    /\ parallelism[ElasticSlices[2][1]] = b
TwoJobsStart11 == TwoJobsStart(1, 1)
TwoJobsStart12 == TwoJobsStart(1, 2)
TwoJobsStart21 == TwoJobsStart(2, 1)
TwoJobsStart22 == TwoJobsStart(2, 2)

\* State constraint of the parts two-jobs-11-one-evicted and
\* two-jobs-12-one-evicted: at most one Workload is evicted at a time.
AtMostOneEvicted == Cardinality({w \in Workloads : evicted[w]}) <= 1

\* The start of the configurations of the partial scale-up: ElasticStart(n),
\* and each Workload that is not a slot has the count 1. The partial
\* scale-up needs such a Workload: with only the slots, the full count of
\* a slot always fits (MaxCount <= Quota, and the new slot gets the charge
\* of the slot that it replaces as a credit). With the count 1, the other
\* Workload leaves room for a smaller count of a slot.
PartialStart(n) == ElasticStart(n) /\ \A w \in Contract!NonSlices : count[w] = 1
PartialStart1 == PartialStart(1)
PartialStart2 == PartialStart(2)
PartialStart3 == PartialStart(3)

\* No Workload is evicted or inactive. A state constraint of the broken and
\* finding configurations of the partial scale-up: their scenarios need
\* no eviction and no deactivation.
Undisrupted == \A w \in Workloads : ~evicted[w] /\ active[w]

\* State constraint of MCElasticJob.witness-scale-down-replacement.cfg: the
\* runs of ShortRun without an eviction and without a deactivation. The
\* scenario of the witness needs neither. With three Pods, the search to
\* its depth (20 states) took more than 30 minutes without the constraint.
UndisruptedShortRun == ShortRun /\ Undisrupted

\* Action constraint of MCElasticJob.two-jobs-progress.cfg: the user scales
\* a Job up only while the Job has a slot that Kueue did not create yet.
\* The slots of a Job are finite (model limit 1 of ElasticJob). After a
\* scale-up of a Job with a reservation and without a free slot, the job
\* reconciler can create no new slot, and the Job never starts: a deadlock
\* of the model, not of Kueue (Kueue creates a new slot). With ScaleBudget
\* = 1, this removes only the scale-up of the Job t of TwoJobs.
ScaleUpWithFreeSlot ==
    \A j \in ElasticJobs :
        parallelism'[j] > parallelism[j] => \E w \in JobSlots[j] : ~created[w]

-----------------------------------------------------------------------------
(* Contract overrides *)

\* The ungater reads the current Workloads: it selects the active slot and
\* reads its counts from the current objects (open finding E4 off).
UngaterReadsCurrent(w) == Obj(w)

\* The admission patch applies only to an active slot that is not
\* finished.
PatchAppliesIfActiveNotFinished(w) == active[w] /\ ~finished[w]

\* The NoFit write applies only to a Workload that is not finished.
NoFitWriteAppliesIfNotFinished(w) == ~gone[w] /\ ~finished[w]

\* The goroutine finishes the replaced slot only while the new slot has its
\* reservation and is not evicted.
FinishReplacedIfCharged(w) == reserved[w] /\ ~evicted[w] /\ ~finished[w]

\* Kueue finishes the replaced slot r only when no new slot of r has a
\* quota reservation without the admission (open finding E8 off). The
\* finish waits until the new slot is admitted or loses its reservation:
\* Kueue does not drop it, else r keeps its charge after the scale-up.
FinishWhenAdmitted(r) ==
    ~\E v \in Slots :
        /\ replFor[v] = r
        /\ reserved[v] /\ ~admitted[v] /\ ~evicted[v] /\ ~finished[v]

\* The job reconciler reads minCount from the current Workload, as
\* JobReadsCurrent (finding 11 of Controllers off).
JobReadsCurrentMin(w) == minCount[w]

\* The floor of the partial scale-up is the admitted count of the
\* replaced slot, not capped at its count: the Pods above the count can
\* still run (open finding E9 off).
ReducerFloorAdmitted(w) ==
    IF MustGrow(w)
    THEN Min(CacheCopy(replFor[w]).admission, seen[w].count)
    ELSE seenMin[w]

\* The ungater removes the gate only while the Job j runs.
UngateWhenJobRuns(j) == ~suspended[j]

\* For a done Job, the job reconciler also finishes the listed slots when
\* EnsureWorkloadSlices returns no slot (open finding E6 off). This
\* differs from DoneFinishSlots only for Kind = "create".
DoneFinishesListed(j) ==
    IF Kind(j) = "create" THEN Listed(j)
    ELSE LET s == Sel(j) IN IF s # NoSlice /\ Proceeds(j) THEN {s} ELSE {}

-----------------------------------------------------------------------------
(* Broken variants *)

\* The slice tracker of the cache charges the smaller slot of the Job, not
\* the larger one. MCElasticJob.broken-covers-smaller.cfg: CacheCoversJobs
\* must fail.
CoveredBySmaller(w) ==
    /\ IsSlice(w)
    /\ \E v \in SlicesOf(JobOf(w)) \ {w} :
           /\ cache[v] # "none"
           /\ \/ EntryCharge(v) < EntryCharge(w)
              \/ EntryCharge(v) = EntryCharge(w) /\ SliceIndex(v) > SliceIndex(w)

\* The slice tracker of the cache keys the chains by the namespace only,
\* not by the owner Job: a slot of one elastic Job covers a smaller slot
\* of another elastic Job. MCElasticJob.broken-cover-other-job.cfg:
\* CacheCoversJobs must fail. A tie of two slots of two Jobs with the same
\* creation order leaves both charged.
CoveredAcrossJobs(w) ==
    /\ IsSlice(w)
    /\ \E v \in Slots \ {w} :
           /\ cache[v] # "none"
           /\ \/ EntryCharge(v) > EntryCharge(w)
              \/ EntryCharge(v) = EntryCharge(w) /\ SliceIndex(v) > SliceIndex(w)

\* normalizeActiveSlices keeps only the selected slot: it finishes the
\* latest slot with a reservation (latestWithQuotaReservation) while a
\* pending replacement waits. MCElasticJob.broken-normalize-finishes-head.cfg:
\* FinishTargetsReplaced must fail.
NormFinishKeepsSelectedOnly(j) ==
    LET li == Listed(j) IN
    IF EvictedOwners(j) = {} /\ Cardinality(li) > 1
    THEN LET ns == NormSel(j) IN {w \in li : w # ns}
    ELSE {}

\* The ungater ignores the admission: it ungates up to MaxCount Pods.
\* MCElasticJob.broken-ungate-above-grant.cfg: UngateWithinGrant must fail.
UngaterGrantIgnoresAdmission(j) == IF UngaterActive(j) = NoSlice THEN 0 ELSE MaxCount

\* Kueue never finishes a replaced slot: neither the goroutine of the
\* admission nor normalizeActiveSlices.
\* MCElasticJob.broken-no-finish-replaced.cfg: SlicesConverge must fail.
NeverFinishReplaced(r) == FALSE

\* The snapshot gives no credit for the replaced slot. Then a scale-up
\* does not fit while the old slot keeps its charge.
\* MCElasticJob.broken-no-replaced-credit.cfg: ReplacementResolves must
\* fail.
NoReplacedCredit(w) == 0

-----------------------------------------------------------------------------
(* Witnesses: each invariant is FALSE in a scenario that must be reachable *)

\* A new slot is admitted, and the scheduler or the job reconciler finished
\* the slot with a reservation that it replaces: a scale-up.
NoReplacementAdmitted ==
    ~\E w \in Slots :
        /\ replFor[w] # NoSlice /\ admitted[w] /\ ~finished[w]
        /\ reserved[replFor[w]] /\ finished[replFor[w]]

\* A scale-down changed the count of a slot with a reservation in place:
\* the count is lower than the admission, and the extra Pods still run
\* above the charge of the Job (the order of KEP-77, Story 1).
NoScaleDownInPlace ==
    ~\E w \in Slots :
        /\ reserved[w] /\ ~finished[w] /\ count[w] < admission[w]
        /\ running[JobOf(w)] > Contract!JobCharge(JobOf(w))

\* A scale-down changed the count of a pending replacement, and Kueue
\* finished the larger slot that it replaces: the extra Pods still run
\* above the admitted count of the new slot (the order of the tests of
\* PR #16771).
NoScaleDownByReplacement ==
    ~\E w \in Slots :
        LET r == replFor[w] IN
        /\ r # NoSlice /\ reserved[w] /\ ~finished[w] /\ finished[r]
        /\ count[w] < admission[r]
        /\ running[JobOf(w)] > admission[w]

\* As NoScaleDownByReplacement, but a preemption evicted the larger slot
\* before the new slot was admitted. The admitted new slot takes over the
\* Pods of the evicted slot, and the job reconciler finishes the evicted
\* slot without a stop of the Job (evictedSliceOwningPods skips it,
\* normalizeActiveSlices finishes it, PR #15661).
NoTakeOverOfEvicted ==
    ~\E w \in Slots :
        LET r == replFor[w] IN
        /\ r # NoSlice /\ reserved[w] /\ ~finished[w] /\ finished[r] /\ evicted[r]
        /\ count[w] < admission[r]
        /\ running[JobOf(w)] > admission[w]

\* A new slot is admitted with fewer Pods than its count: a partial
\* scale-up.
NoPartialScaleUp ==
    ~\E w \in Slots :
        replFor[w] # NoSlice /\ admitted[w] /\ ~finished[w] /\ admission[w] < count[w]

\* A scale-up probe is admitted: Kueue created a new slot for the full
\* count of a slot that was admitted with fewer Pods (probeLvl).
NoProbeAdmitted == ~\E w \in Slots : probeLvl[w] # 0 /\ admitted[w]

\* The Pods of the Job run up to the grant of a new slot, above the
\* admission of the slot that it replaced: the ungater uses the grant of
\* the new slot after a scale-up (UngateWithinGrant).
NoRunAboveReplaced ==
    ~\E w \in Slots :
        LET r == replFor[w] IN
        /\ r # NoSlice /\ admitted[w] /\ ~finished[w] /\ finished[r]
        /\ running[JobOf(w)] > admission[r]

\* Two elastic Jobs compete for the quota: a new slot of one Job is
\* admitted, its replaced slot is finished, and a slot of the other Job
\* had a reservation and is finished (the scale-up waited for the quota of
\* the other Job, or came after it).
NoScaleUpBesideOtherJob ==
    ~\E w, v \in Slots :
        /\ JobOf(v) # JobOf(w)
        /\ replFor[w] # NoSlice /\ admitted[w] /\ ~finished[w] /\ finished[replFor[w]]
        /\ reserved[v] /\ finished[v]

\* A scale-down in place of one elastic Job frees quota, the other elastic
\* Job uses it, and the running Pods exceed the quota while the extra Pods
\* of the first Job still run (Lifecycle!CapacitySafety adds the freed quota
\* of each Job).
NoOvercommitAcrossJobs == RunningPods <= Quota

\* The job reconciler must change the count of the selected slot, and the
\* API server rejects the update: the new count is below the minCount
\* (issue #19351).
NoRejectedResize ==
    ~\E j \in ElasticJobs : Kind(j) = "resize" /\ ~ResizeAccepted(Sel(j), parallelism[j])


-----------------------------------------------------------------------------
(* Liveness checks with disruptions                                        *)

\* As "Liveness checks with less fairness" in MCControllers.tla: each
\* property P(w) of a slot w is checked under ElasticSpec, with only the
\* fairness that it needs: ElasticReleaseFairness(w) => P(w). The
\* disruptions (preemption, eviction, deactivation, patch errors) stay
\* steps of the spec and get no fairness. The steps of the scheduler get
\* no fairness: the release of the quota does not need them.

\* The start of the liveness configurations (ElasticStart, one part for
\* each start count).
ElasticStart1Spec == ElasticStart1 /\ [][ElasticNext]_allVars
ElasticStart2Spec == ElasticStart2 /\ [][ElasticNext]_allVars

\* The job reconciler stops the Job j for the selected slot (SelectedStep
\* without the release and the start). As in SelectedStep,
\* \E w \in {Sel(j)} binds the slot of the current state: in a primed
\* expression of the step, Sel(j) would be the slot of the next state.
\* @env: model: StopJob of Controllers for the selected slot (StopJob has
\*       the @code fields).
ElasticStopStep(j) ==
    /\ Selects(j)
    /\ \E w \in {Sel(j)} : StopJob(w)
    /\ UNCHANGED elasticVars

\* The strict writes that free the quota of the slot w: the Workload
\* reconciler evicts the inactive w (EvictInactive), the job reconciler
\* releases the quota of the evicted w (ReleaseAfterEviction for the
\* selected slot), or a controller finishes w: normalizeActiveSlices
\* (NormalizeFinish), the done Job (FinishDoneJob), or the goroutine of
\* the admission of the new slot (FinishReplaced).
\* @env: model: the steps of Controllers and of ElasticJob (the steps have
\*       their own fields).
ElasticFreeQuotaWrite(w) ==
    LET j == JobOf(w) IN
    \/ EvictInactive(w) /\ UNCHANGED elasticVars
    \/ Selects(j) /\ Sel(j) = w /\ ReleaseAfterEviction(w) /\ UNCHANGED elasticVars
    \/ NormalizeFinish(w)
    \/ FinishDoneJob(j) /\ finished'[w]
    \/ \E v \in SlicesOf(j) : FinishReplaced(v) /\ finished'[w]

\* The steps of the job reconciler for the selected slot of the Job j or
\* for the slots that it finishes: it finishes the slots of NormFinish, changes the count
\* of the selected slot (also for a done Job), creates a new slot, releases
\* the quota of the selected evicted slot, or finishes the selected slot of
\* a done Job. The release and the finish of a slot w can wait for these
\* steps on other slots: the job reconciler handles one evicted slot at a
\* time (Sel is the first of EvictedOwners), and the finish of a done Job
\* waits for Proceeds.
\* @env: model: the steps of Controllers and of ElasticJob (the steps have
\*       their own fields).
ElasticReconcileStep(j) ==
    \/ \E v \in SlicesOf(j) : NormalizeFinish(v)
    \/ ResizeSlice(j)
    \/ CreateSlice(j)
    \/ Selects(j) /\ \E v \in {Sel(j)} : ReleaseAfterEviction(v) /\ UNCHANGED elasticVars
    \/ FinishDoneJob(j)

\* The fairness that the release of the quota of the slot w of the Job j
\* needs:
\* - WF_ ElasticHandleEvent(v) for each slot v: the job reconciler selects
\*   the slot from the copies of all slots of j (Sel), and a strict write
\*   needs the current copy (StrictWrite).
\* - WF_ ElasticStopStep(j) and WF_ PodStopE(j): ReleaseAfterEviction
\*   waits until the Job is suspended and its Pods stopped.
\* - SF_ ElasticReconcileStep(j): the release and the finish of w can wait
\*   for these steps on other slots of j. They are strict writes too.
\* - SF_ ElasticFreeQuotaWrite(w): a user can change spec.active of w
\*   again and again, and each change makes the copy stale. One SF_ of the
\*   disjunction gives 2 cases in the negation (see MCControllers.tla).
\*   ElasticReconcileStep alone is not enough: its steps on another slot
\*   can come again and again (the scheduler admits that slot again, and
\*   a preemption evicts it), while the step of w waits.
ElasticReleaseFairness(w) ==
    LET j == JobOf(w) IN
    /\ \A v \in SlicesOf(j) : WF_allVars(ElasticHandleEvent(v))
    /\ WF_allVars(ElasticStopStep(j))
    /\ WF_allVars(PodStopE(j))
    /\ SF_allVars(ElasticReconcileStep(j))
    /\ SF_allVars(ElasticFreeQuotaWrite(w))

ElasticEvictionCompletesIfFair ==
    \A w \in Slots :
        ElasticReleaseFairness(w) => Contract!EvictionCompletesFor(w)

ElasticJobCompletionFreesQuotaIfFair ==
    \A j \in ElasticJobs :
        (\A w \in SlicesOf(j) : ElasticReleaseFairness(w))
            => Contract!JobCompletionFreesQuotaFor(j)

ElasticDeactivationFreesQuotaIfFair ==
    \A w \in Slots :
        ElasticReleaseFairness(w) => Contract!DeactivationFreesQuotaFor(w)

-----------------------------------------------------------------------------
(* Inductive check *)

\* A lemma of ElasticIndInv that a broken inductive configuration removes
\* (StatusLemmaOf <- NoStatusLemma, so ElasticStatusLemma is TRUE). TLC
\* must find a violation of ElasticIndInv: the lemma is necessary.
NoStatusLemma(sa, r, g) == TRUE

\* The objects of one slot that satisfy ObjLemma: the candidates for the
\* object and for its informer copy.
IndObjs == {o \in CopyType : ObjLemma(o)}

\* The records of the slot w that satisfy SlotLemmas, without a copy of a
\* replaced slot (replTarget = {}, finishing = FALSE). TLC filters the
\* records without the informer copy first (SlotObjLemmas), then adds each
\* copy and filters again. The first slot always exists.
\* The dummy argument stops TLC from computing the set at the start of each
\* run (see LocalStates in MCControllers.tla).
IndSlotStates(w, unused) ==
    LET objs  == {o \in IndObjs : SliceIndex(w) = 1 => o.created}
        part  == {o @@
                  [replFor |-> rf, queue |-> q, cache |-> k, inflight |-> f,
                   copyCount |-> n, preemptExpected |-> pe,
                   copyChecks |-> PendingChecks] :
                      o \in objs, rf \in IF SliceIndex(w) = 1 THEN {NoSlice}
                                         ELSE {NoSlice} \cup {v \in SlicesOf(JobOf(w)) :
                                                                  SliceIndex(v) < SliceIndex(w)},
                      q \in QueueStates, k \in CacheStates, f \in BOOLEAN,
                      n \in 0..MaxCount, pe \in BOOLEAN}
        good  == {x \in part : SlotObjLemmas(x)}
    IN  {r \in {x @@ [seen |-> c, stale |-> st, genCurrent |-> g,
                      replTarget |-> {}, finishing |-> FALSE] :
                    x \in good, c \in IndObjs, st \in BOOLEAN, g \in BOOLEAN} :
            SlotLemmas(r)}

\* The record of the slot w before its creation (as in ElasticInit).
IndNewSlot(w) ==
    NewObj @@ [replFor |-> NoSlice, queue |-> "none", cache |-> "none",
               inflight |-> FALSE, copyCount |-> 0, preemptExpected |-> FALSE,
               copyChecks |-> PendingChecks, seen |-> NewObj, stale |-> FALSE, genCurrent |-> FALSE,
               replTarget |-> {}, finishing |-> FALSE]

\* The records of the elastic Job that satisfy ElasticJobLemmas and
\* ElasticStatusLemma (StatusLemmaOf).
IndJobStates ==
    {j \in [suspended: BOOLEAN, stopping: BOOLEAN, running: 0..MaxCount,
            gated: 0..MaxCount, jobDone: BOOLEAN, parallelism: 1..MaxCount,
            statusActive: 0..MaxCount] :
        /\ StatusLemmaOf(j.statusActive, j.running, j.gated)
        /\ j.jobDone => j.gated = 0 /\ j.running = 0
        /\ j.stopping => j.suspended
        /\ j.suspended /\ ~j.stopping => j.statusActive = 0
        /\ j.running + j.gated <= MaxCount}

\* Sets the variables from the records: f maps each slot to its record, j
\* is the record of the elastic Job.
IndAssign(f, j, sc, bm) ==
    /\ count        = [w \in Workloads |-> f[w].count]
    /\ active       = [w \in Workloads |-> f[w].active]
    /\ reserved     = [w \in Workloads |-> f[w].reserved]
    /\ admission    = [w \in Workloads |-> f[w].admission]
    /\ admitted     = [w \in Workloads |-> f[w].admitted]
    /\ evicted      = [w \in Workloads |-> f[w].evicted]
    /\ finished     = [w \in Workloads |-> f[w].finished]
    /\ deleting     = [w \in Workloads |-> FALSE]
    /\ gone         = [w \in Workloads |-> FALSE]
    /\ dt           = [w \in Workloads |-> FALSE]
    /\ created      = [w \in Workloads |-> f[w].created]
    /\ replFor      = [w \in Workloads |-> f[w].replFor]
    /\ suspended    = [x \in Jobs |-> j.suspended]
    /\ stopping     = [x \in Jobs |-> j.stopping]
    /\ running      = [x \in Jobs |-> j.running]
    /\ jobDone      = [x \in Jobs |-> j.jobDone]
    /\ statusActive = [x \in Jobs |-> j.statusActive]
    /\ terminating  = [x \in Jobs |-> 0]
    /\ parallelism  = [x \in Jobs |-> j.parallelism]
    /\ queue        = [w \in Workloads |-> f[w].queue]
    /\ bulkMoved    = bm
    /\ cache        = [w \in Workloads |-> f[w].cache]
    /\ inflight     = [w \in Workloads |-> f[w].inflight]
    /\ older        = [w \in Workloads |-> {}]
    /\ copyDT       = [w \in Workloads |-> FALSE]
    /\ copyCount    = [w \in Workloads |-> f[w].copyCount]
    /\ preemptExpected = [w \in Workloads |-> f[w].preemptExpected]
    /\ checks       = [w \in Workloads |-> f[w].checks]
    /\ copyChecks   = [w \in Workloads |-> f[w].copyChecks]
    /\ seen         = [w \in Workloads |-> f[w].seen]
    /\ stale        = [w \in Workloads |-> f[w].stale]
    /\ hist         = [w \in Workloads |-> <<>>]
    /\ cqObj        = "live"
    /\ cqMem        = "active"
    /\ lqStop       = [q \in LocalQueues |-> "None"]
    /\ cqStop       = "None"
    /\ bo           = [w \in Workloads |-> f[w].bo]
    /\ rqCount      = [w \in Workloads |-> 0]
    \* No succeeded Pods: the elastic configurations keep the default
    \* ReclaimablePods = FALSE of Lifecycle.
    /\ reclaimable  = [w \in Workloads |-> 0]
    /\ succeeded    = [x \in Jobs |-> 0]
    /\ restarts     = 0
    /\ orphan       = [w \in Workloads |-> {}]
    /\ gated        = [x \in Jobs |-> j.gated]
    /\ genCurrent   = [w \in Workloads |-> f[w].genCurrent]
    /\ probeLvl     = [w \in Workloads |-> 0]
    /\ minCount     = [w \in Workloads |-> 0]
    /\ seenMin      = [w \in Workloads |-> 0]
    /\ replTarget   = [w \in Workloads |-> f[w].replTarget]
    /\ finishing    = [w \in Workloads |-> f[w].finishing]
    /\ scales       = sc

\* The slots after the first one.
LaterSlots == {w \in Slots : SliceIndex(w) > 1}

\* The start states with one created slot: all states that satisfy
\* ElasticIndInv in which only the first slot exists (model limit 8 of
\* ElasticJob), split by the reservation of the first slot (res), so that
\* each part takes less than 15 minutes in CI. The records satisfy the
\* lemmas of one slot and of the Job, so TLC filters only with the lemmas
\* that relate them (the count of the current generation, the bulk-move
\* map and ElasticCrossLemmas). TLC also checks ElasticIndInv in each
\* start state (an invariant of the configuration).
IndInitOneSlot(res) ==
    LET s1 == {r \in IndSlotStates(EJ, 0) : r.reserved = res} IN
    \E r \in s1, j \in IndJobStates :
        /\ r.genCurrent => r.count = j.parallelism
        /\ \E sc \in 0..ScaleBudget,
              bm \in IF r.queue = "inadm" /\ r.cache = "none" /\ ~Parked(r.seen)
                     THEN SUBSET {<<n, NoSlice>> : n \in 1..MaxCount}
                     ELSE {{}} :
               /\ IndAssign([w \in Workloads |-> IF w = EJ THEN r ELSE IndNewSlot(w)],
                            j, sc, bm)
               /\ ElasticCrossLemmas

IndInitPending  == IndInitOneSlot(FALSE)
IndInitReserved == IndInitOneSlot(TRUE)

\* One step from each start state of IndInitOneSlot. A state in which a
\* later slot exists only stutters: TLC checks ElasticIndInv in it (an
\* invariant of the configuration), but does not take a step from it.
\* The other states are start states, which TLC already checked. So TLC
\* checks exactly one step from each start state.
IndNextOneSlot ==
    \/ /\ ~\E w \in LaterSlots : created[w]
       /\ ElasticNext
    \/ /\ \E w \in LaterSlots : created[w]
       /\ UNCHANGED allVars

=============================================================================
