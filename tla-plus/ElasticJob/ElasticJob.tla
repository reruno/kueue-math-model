------------------------------ MODULE ElasticJob ------------------------------
(***************************************************************************)
(* Elastic jobs (WorkloadSlices): level 3 of the model.                    *)
(*                                                                         *)
(* One or more batch/v1 Jobs have the annotation                           *)
(* kueue.x-k8s.io/elastic-job (ElasticJobs). The Workloads of the elastic  *)
(* Job k are the slots of ElasticSlices[k] (see Lifecycle). A user changes *)
(* spec.parallelism of an elastic Job (Scale):                             *)
(*   - A scale-down, or a change of a slot without a reservation: the job  *)
(*     reconciler changes the count of the slot in place (ResizeSlice).    *)
(*   - A scale-up of a slot with a reservation: the job reconciler creates *)
(*     a new slot with the annotation replacement-for (CreateSlice). The   *)
(*     scheduler admits it with the charge of the old slot as a credit.    *)
(*     After the admission patch, the scheduler finishes the old slot      *)
(*     (FinishReplaced). The job reconciler finishes the other extra       *)
(*     slots (NormalizeFinish).                                            *)
(*   - The Job controller creates each new Pod with the scheduling gate    *)
(*     kueue.x-k8s.io/elastic-job (PodCreate). The ungater removes the     *)
(*     gate up to the admitted count of the active slot (Ungate).          *)
(*                                                                         *)
(* Partial scale-up (PartialScaleUp, KEP-12100): with the gate             *)
(* ElasticJobsViaWorkloadSlicesWithPartialReplicaScaleUp and the Job       *)
(* annotation elastic-job-scale-up-strategy: partial, each slot has a      *)
(* minCount (minCount). The first slot has minCount = count, so its first  *)
(* admission is all or nothing. A new slot copies the minCount of the      *)
(* latest active slot (CreateSlice). If the full count of a slot does not  *)
(* fit, the scheduler admits the largest count down to its minCount        *)
(* (PartialFits). While the replaced slot is admitted, the floor is the    *)
(* granted count of that slot, and the new slot must grow above it. A      *)
(* slot that is admitted with fewer Pods than its count gets a new slot    *)
(* for the full count (the scale-up probe, Kind = "create"). The probe has *)
(* its own name (probeLvl).                                                *)
(*                                                                         *)
(* This module extends Controllers. The steps of the scheduler, the cache, *)
(* the queue, the event handler and the Workload reconciler apply to all   *)
(* Workloads, also to the slots. The steps of the job reconciler apply to  *)
(* a slot only if the job reconciler selects it (Sel). The job reconciler  *)
(* and the ungater handle one elastic Job at a time: their steps and       *)
(* selections take the Job j as a parameter. The Pod steps of Controllers  *)
(* apply only to the other Workloads. The spec must refine                 *)
(* Lifecycle (ContractSpec), as Controllers does.                          *)
(*                                                                         *)
(* The informer lag applies to the slots as to every Workload: the job     *)
(* reconciler reads JobCopy and the ungater reads UngaterCopy (both the    *)
(* informer copy seen in the code).                                        *)
(*                                                                         *)
(* Open findings: as in Controllers, plus the findings below. The correct  *)
(* configurations turn each one off with an override from                  *)
(* MCElasticJob.tla. The reports are drafts in findings/.                  *)
(*   E1. UngateAllowed: the ungater removes the gate of a Pod also when    *)
(*       the Job is suspended. Override: UngateWhenJobRuns.                *)
(*       Configuration: finding-ungate-suspended.                          *)
(*   E2. A loose write from an older copy removes Finished from a slot     *)
(*       that the job reconciler finished (normalizeActiveSlices): the     *)
(*       admission patch (PatchApplies) and the NoFit write                *)
(*       (NoFitWriteApplies, see Controllers). Overrides:                  *)
(*       PatchAppliesIfActiveNotFinished, NoFitWriteAppliesIfNotFinished.  *)
(*       Configuration: finding-finished-slot-revived.                     *)
(*   E3. FinishReplacedAllowed: the goroutine of the admission finishes    *)
(*       the replaced slot also when the new slot lost its reservation     *)
(*       after the patch. The Job can run with no admitted slot.           *)
(*       Override: FinishReplacedIfCharged. Configuration:                 *)
(*       finding-late-finish-replaced.                                     *)
(*   E4. UngaterCopy: the ungater reads informer copies that are older     *)
(*       than an eviction, and removes the gate of a Pod (as finding 11 of *)
(*       Controllers for the job reconciler). An informer copy that is     *)
(*       older than the admission of a newer slot also lets the ungater    *)
(*       select the older slot, with a larger count after a scale-down.    *)
(*       Override: UngaterReadsCurrent (the selection and the counts).     *)
(*       Configuration: finding-ungate-stale-copy.                         *)
(*   E6. DoneFinishSlots: for a done Job, the job reconciler finishes only *)
(*       the slot that EnsureWorkloadSlices returns                        *)
(*       (reconcileFinishedJob). If a scale-up of a slot with a            *)
(*       reservation waits (a pending new slot, or no new slot yet), the   *)
(*       reserved slot is never finished, and it keeps its quota until the *)
(*       Job is deleted. Override: DoneFinishesListed. Configuration:      *)
(*       finding-done-job-keeps-slot (ElasticProgressSpec).                *)
(*   E7. UnreserveAllowed (see Controllers): with AdmissionChecks, the     *)
(*       Workload reconciler removes the reservation of a new slot that is *)
(*       not admitted when its queue stops. The Job still runs the Pods of *)
(*       the older slot, which Kueue finished after the reservation of the *)
(*       new slot. The Job runs with no charged slot. Override:            *)
(*       UnreserveIfCovered. Configuration: finding-unreserve-new-slot.    *)
(*       E7 needs E8: this configuration keeps E8 on.                      *)
(*   E8. FinishOnReservation: Kueue finishes the replaced slot after the   *)
(*       quota reservation of the new slot, also before its                *)
(*       AdmissionChecks are Ready (FinishReplaced, NormalizeFinish). With *)
(*       AdmissionChecks, the Job runs with no admitted slot               *)
(*       (Lifecycle!RunOnlyWhenAdmitted). Override: FinishWhenAdmitted.    *)
(*       Configuration: finding-finish-before-checks.                      *)
(*   E9. ReducerFloor (PartialScaleUp): the floor of the partial scale-up  *)
(*       is the granted count of the replaced slot, capped at its count.   *)
(*       After a scale-down in place and a scale-up before the Job         *)
(*       controller deletes the extra Pods, the new slot gets a count      *)
(*       below the running Pods, and Kueue finishes the replaced slot.     *)
(*       Override: ReducerFloorAdmitted. Configuration:                    *)
(*       finding-partial-floor-capped.                                     *)
(*                                                                         *)
(* Model limits (each one removes behaviors):                              *)
(*   1. The slots of each elastic Job are finite: when all slots of a Job  *)
(*      exist, the job reconciler creates no new slot for it (the create   *)
(*      step is not enabled). The configurations have one elastic Job,     *)
(*      except two-jobs-* (two elastic Jobs, see MCElasticJob.tla).        *)
(*   2. Out of scope: TAS, the partial admission of a Job with the         *)
(*      annotation job-min-parallelism (PartialAdmission), partial         *)
(*      preemption, MultiKueue, the deletion of a slot, WaitForPodsReady,  *)
(*      the status lag of the Job (JobStatusLag) and terminating Pods.     *)
(*   3. The finish of the replaced slot by the scheduler is a strict write *)
(*      against the copy of the snapshot. The model compares the fields of *)
(*      the copy, not the resourceVersion: a change of the old slot and    *)
(*      back between the pop and the finish counts as no change.           *)
(*   4. The ungater expectations are not modeled: the model has no lag of  *)
(*      the Pod informer, so the ungater always sees its last ungate.      *)
(*   5. The scheduler pops a slot again only after the goroutine of its    *)
(*      last admission finished the replaced slot, and after its last      *)
(*      admission patch ended (ElasticPop). So limit 1 of Controllers      *)
(*      stays for the slots: replTarget and copyCount exist once for each  *)
(*      slot.                                                              *)
(*   6. The user changes spec.parallelism at most ScaleBudget times, over  *)
(*      all elastic Jobs together.                                         *)
(*   7. With PartialScaleUp, the informer has no history                   *)
(*      (WatchHistory = 0), so that seenMin is the minCount of seen.       *)
(*   8. ElasticIndInv is inductive only for the start states with one      *)
(*      elastic Job and one created slot (IndInitOneSlot in                *)
(*      MCElasticJob.tla), without the extensions and with patch errors.   *)
(*      The configurations start1, start2, errors-start1, errors-start2    *)
(*      and two-jobs-* check it as an invariant in all reachable states.   *)
(*      The start states with two created slots or with two elastic Jobs   *)
(*      are not checked inductively.                                       *)
(*   9. The liveness checks with the disruptions (liveness-start1 and      *)
(*      liveness-start2) check the deactivation only with the scale-down   *)
(*      (start count 2). The part of the scale-up has no deactivation      *)
(*      (AllActive).                                                       *)
(*                                                                         *)
(* Deadlock check: in ElasticSpec, every state has a successor, as in      *)
(* Controllers: Deactivate or Reactivate of a created slot is always       *)
(* enabled. So TLC cannot report a stuck state there, for example the      *)
(* state of finding E6. ElasticProgressSpec has no disruption steps. Its   *)
(* configurations check the liveness properties JobCompletionFreesQuota    *)
(* and Progress, and MCElasticJob.progress.cfg also checks for a deadlock. *)
(*                                                                         *)
(* Kueue ref: kubernetes-sigs/kueue                                        *)
(*   e79c27d20973ccf21853e6f220e5789a8e42dab4 (main, 2026-12-23).          *)
(* Feature gates: the defaults of that ref. ElasticJobsViaWorkloadSlices   *)
(* is Beta and on by default. The constant PartialScaleUp sets             *)
(* ElasticJobsViaWorkloadSlicesWithPartialReplicaScaleUp (Alpha, off by    *)
(* default) together with the annotation of the Job.                       *)
(* Wiki (background; the code is the truth):                               *)
(*   https://github.com/reruno/kueue-llm-wiki/blob/main/wiki/              *)
(*   elastic-jobs.md                                                       *)
(***************************************************************************)
\* The Kueue code below writes a fact of this spec, and the spec has no
\* step for it on purpose (see Controllers).
\* @not-modeled: pkg/controller/elasticjobs.elasticPodHandler.queueReconcileForPod:
\*       it marks a Pod as observed in the expectations store of the
\*       ungater, not in the store of the preemptor (preemptExpected). The
\*       drift tool cannot tell the two stores apart. The ungater
\*       expectations are not modeled (model limit 4).

EXTENDS Controllers, Sequences

ASSUME Len(ElasticSlices) > 0

CONSTANTS
    \* The number of Scale steps in a run (model limit 6).
    ScaleBudget,
    \* TRUE: the gate ElasticJobsViaWorkloadSlicesWithPartialReplicaScaleUp
    \* is on, and the elastic Job has the annotation
    \* kueue.x-k8s.io/elastic-job-scale-up-strategy: partial
    \* (ElasticPartialScaleUpEnabled). Then each slot has a minCount. With
    \* the gate on and the annotation atomic (or no annotation), the slots
    \* have no minCount, and Kueue does what it does with the gate off.
    PartialScaleUp

ASSUME ScaleBudget \in Nat
ASSUME PartialScaleUp \in BOOLEAN
ASSUME PartialScaleUp => WatchHistory = 0

VARIABLES
    \* The Pods of the elastic Job.
    \* @writes: api core/Pod
    gated,         \* gated[j]: the Pods of the Job that exist and still have
                   \* the scheduling gate kueue.x-k8s.io/elastic-job. They
                   \* do not run. running[j] counts the other Pods.
    \* The name of a slot has the generation of the Job
    \* (GetWorkloadNameForOwnerWithGVKAndGeneration).
    \* @writes: api batch/Job
    \* @writes: api kueue.x-k8s.io/Workload
    genCurrent,    \* genCurrent[w]: the slot w has the name for the current
                   \* generation of the Job. A create of a slot for this
                   \* generation, with the same probe level (probeLvl),
                   \* gets AlreadyExists. Scale sets all to FALSE.
    probeLvl,      \* probeLvl[w]: the name of the slot w has the suffix
                   \* scale-up-probe-<probeLvl[w]>: the granted count of the
                   \* slot that w replaced when Kueue created it (the
                   \* scale-up probe, NewProbeLvl). 0: no suffix. Always 0
                   \* without PartialScaleUp.
    \* @writes: api kueue.x-k8s.io/Workload
    minCount,      \* minCount[w]: spec.podSets[0].minCount of the slot w. 0:
                   \* not set. Always 0 without PartialScaleUp. With it, a
                   \* created slot always has a minCount from 1 to its count.
    \* @writes: none: the informer of Kueue keeps the copy (see seen in
    \*       Controllers).
    seenMin,       \* seenMin[w]: minCount in seen[w], the copy of the
                   \* informer. The event handler updates it with seen[w]
                   \* (ElasticHandleEvent).
    \* @writes: none: the scheduler keeps the copy of the replaced slot that
    \*       it took from the snapshot (the entry of w, oldWorkloadSlice).
    replTarget,    \* replTarget[w]: {} if the scheduler holds no copy of a
                   \* replaced slot for w. Else a set with one record: the
                   \* slot, its copy in the snapshot, and ok: the copy has
                   \* the resourceVersion of the API server at the pop.
    \* @writes: none: the goroutine of Scheduler.admit.
    finishing,     \* finishing[w]: the admission patch of w succeeded, and
                   \* the goroutine must still finish the slot of
                   \* replTarget[w].
    \* @writes: none: a bound of the model, not a fact of Kueue.
    scales         \* scales: the number of Scale steps so far.

elasticVars == <<gated, genCurrent, probeLvl, minCount, seenMin, replTarget, finishing, scales>>
allVars     == <<vars, elasticVars>>

\* The elastic Jobs (the first slot of each one), and the slots of all
\* elastic Jobs. The steps and the selections below take the elastic Job
\* j as a parameter: the job reconciler and the ungater reconcile one Job
\* at a time, and they list only the slots of that Job (the owner of the
\* Workload). JobSlots[j] gives the slots of the Job j.
ElasticJobs == Contract!ElasticJobs
Slots       == UNION {Range(ElasticSlices[k]) : k \in DOMAIN ElasticSlices}

\* Tables of the elastic Jobs and their slots: the Job of each slot
\* (SlotJob), its position in the creation order (SlotIndex), and the slots
\* of each Job (JobSlots). TLC computes a definition of constants without
\* parameters one time. It evaluates the operators of the instance
\* Contract (JobOf, SliceIndex, SlicesOf) at each use: without these
\* tables, the checks of ElasticJob took about 1.4 times longer in CI. The
\* ASSUME below makes sure that the tables give the values of the
\* contract.
SlotSeq   == [w \in Slots |->
                 ElasticSlices[CHOOSE k \in DOMAIN ElasticSlices :
                                   w \in Range(ElasticSlices[k])]]
SlotJob   == [w \in Slots |-> SlotSeq[w][1]]
SlotIndex == [w \in Slots |-> CHOOSE i \in DOMAIN SlotSeq[w] : SlotSeq[w][i] = w]
JobSlots  == [j \in ElasticJobs |-> {w \in Slots : SlotJob[w] = j}]

ASSUME
    /\ ElasticJobs = Contract!ElasticJobs
    /\ Slots = Contract!Slices
    /\ \A w \in Slots : SlotJob[w] = Contract!JobOf(w)
    /\ \A w \in Slots : SlotIndex[w] = Contract!SliceIndex(w)
    /\ \A j \in ElasticJobs : JobSlots[j] = Contract!SlicesOf(j)

\* The slot of S that Kueue created first or last (S is not empty, and
\* its slots belong to one elastic Job).
First(S) == CHOOSE w \in S : \A v \in S : SlotIndex[w] <= SlotIndex[v]
Last(S)  == CHOOSE w \in S : \A v \in S : SlotIndex[v] <= SlotIndex[w]

-----------------------------------------------------------------------------
(* The selection of the job reconciler. It reads the copies of the slots   *)
(* that the cached client lists (JobCopy, see Controllers).                *)

\* TLC computes a defined operator again at each use, but a LET definition
\* only one time. So each operator below gives a LET name to each value
\* that it uses more than one time. Without the LET names, TLC computed
\* Sel and LatestRes many times for each state, and the state search of
\* MCElasticJob.small.cfg took 1.8 times longer.

\* The slots of the Job j in the list of not finished slices.
\* @code: pkg/workloadslicing.FindNotFinishedWorkloads
Listed(j) == {w \in JobSlots[j] : JobCopy(w).created /\ ~JobCopy(w).finished}

\* The first listed slot that is evicted and has a reservation, and that no
\* admitted, not evicted slot replaces: it can own running Pods. The job
\* reconciler selects it and changes nothing else.
\* @code: pkg/workloadslicing.evictedSliceOwningPods
EvictedOwners(j) ==
    LET li == Listed(j)
        Replaced(w) == \E v \in li :
            /\ replFor[v] = w
            /\ SliceRules!TakesOverPods(JobCopy(v).admitted, JobCopy(v).evicted)
    IN  {w \in li :
             LET c == JobCopy(w)
             IN  SliceRules!EvictedSliceOwnsPods(w, c.evicted, c.reserved, Replaced)}

\* The listed slots that are not evicted.
NotEvicted(j) == {w \in Listed(j) : ~JobCopy(w).evicted}

\* The replacement of the slot r in the map of normalizeActiveSlices: a
\* not evicted slot that names r. With two such slots, the first one with
\* a reservation, else the first one. NoSlice if there is none.
\* @code: pkg/workloadslicing.normalizeActiveSlices
ReplOf(j, r) ==
    LET c   == {v \in NotEvicted(j) : replFor[v] = r}
        res == {v \in c : JobCopy(v).reserved}
    IN  IF c = {} THEN NoSlice
        ELSE IF res # {} THEN First(res) ELSE First(c)

\* The last not evicted slot with a reservation that no slot with a
\* reservation replaces.
LatestRes(j) ==
    LET s == {w \in NotEvicted(j) :
                 JobCopy(w).reserved
                 /\ LET r == ReplOf(j, w) IN ~(r # NoSlice /\ JobCopy(r).reserved)}
    IN  IF s = {} THEN NoSlice ELSE Last(s)

\* The replacement of LatestRes that has no reservation.
PendRepl(j) ==
    LET l == LatestRes(j)
        r == IF l = NoSlice THEN NoSlice ELSE ReplOf(j, l)
    IN  IF r # NoSlice /\ ~JobCopy(r).reserved THEN r ELSE NoSlice

\* The slot that normalizeActiveSlices selects.
NormSel(j) ==
    LET p  == PendRepl(j)
        l  == LatestRes(j)
        ne == NotEvicted(j)
        latest == IF ne = {} THEN NoSlice ELSE Last(ne)
    IN  SliceRules!SelectNormalizedSlice(p, l, latest, NoSlice, FALSE)

\* The slot that the job reconciler selects for the Job j
\* (EnsureWorkloadSlices), or NoSlice.
\* @code: pkg/workloadslicing.Manager.EnsureWorkloadSlices
Sel(j) ==
    LET eo == EvictedOwners(j)
        li == Listed(j)
    IN  IF eo # {} THEN First(eo)
    ELSE IF li = {} THEN NoSlice
    ELSE IF Cardinality(li) = 1 THEN CHOOSE w \in li : TRUE
    ELSE NormSel(j)

\* The slots that normalizeActiveSlices finishes: all listed slots except
\* the selected one and LatestRes.
NormFinish(j) ==
    LET li == Listed(j) IN
    IF EvictedOwners(j) = {} /\ Cardinality(li) > 1
    THEN LET ns == NormSel(j)
             l  == LatestRes(j)
         IN  {w \in li : w # ns /\ w # l}
    ELSE {}

\* What EnsureWorkloadSlices does with the selected slot:
\*   "use": the job reconciler continues with it.
\*   "resize": it changes the count of the slot in place first.
\*   "create": it returns no slot, so the job reconciler creates a new slot
\*   (a scale-up of a slot with a reservation, or the probe for a slot that
\*   is admitted with fewer Pods than its count).
\* @code: pkg/workloadslicing.Manager.resizeExistingSlice
\* @code: pkg/workloadslicing.isPartiallyAdmitted
Kind(j) ==
    LET s == Sel(j) IN
    IF EvictedOwners(j) # {} THEN "use"
    ELSE IF s = NoSlice THEN "create"
    ELSE LET c == JobCopy(s)
             n == parallelism[j]
         IN  IF c.count # n
             THEN IF ~c.reserved \/ n < c.count THEN "resize" ELSE "create"
             ELSE IF Cardinality(Listed(j)) = 1 /\ c.admitted /\ c.admission < c.count
             THEN "create"
             ELSE "use"

\* The job reconciler finished the slots of NormFinish, and the resize of
\* the selected slot is done. Then it continues in the same reconcile.
Proceeds(j) ==
    /\ \A w \in NormFinish(j) : finished[w]
    /\ LET k == Kind(j) IN k = "use" \/ (k = "resize" /\ count[Sel(j)] = parallelism[j])

\* The latest listed slot with a reservation that is not evicted, or
\* NoSlice.
\* @code: pkg/workloadslicing.FindLatestActiveWorkload
LatestActive(j) ==
    LET s == {w \in Listed(j) : JobCopy(w).reserved /\ ~JobCopy(w).evicted}
    IN  IF s = {} THEN NoSlice ELSE Last(s)

\* The slot that the job reconciler starts the suspended Job for. For a
\* pending probe, it is the admitted slot that the probe replaces, if that
\* slot is the latest active one.
\* @code: pkg/controller/jobframework.JobReconciler.admittedSliceReplacedByProbe
StartTarget(j) ==
    LET s == Sel(j)
        r == replFor[s]
    IN  IF r # NoSlice /\ ~JobCopy(s).reserved
           /\ LatestActive(j) = r /\ JobCopy(r).admitted /\ ~JobCopy(r).deleting
        THEN r ELSE s

\* The copy of a slot that the ungater reads: the informer copy (the cached
\* client). Open finding E4: the copy can be older than an eviction, or
\* older than the admission of a newer slot. Override: UngaterReadsCurrent.
UngaterCopy(w) == seen[w]

\* The active slot of the ungater for the Job j: the latest admitted slot
\* of j that is not finished and not evicted, in the copies that the
\* ungater reads. NoSlice if there is none. The ungater lists the slots one time: it selects the
\* slot and reads its counts from the same copy (UngaterGrant).
\* @code: pkg/workloadslicing.FindActiveWorkload
\* @code: pkg/workloadslicing.FindLatestAdmittedWorkloadForSlice
UngaterActive(j) ==
    LET s == {w \in JobSlots[j] :
                 LET c == UngaterCopy(w)
                 IN  /\ c.created /\ ~c.finished
                     /\ SliceRules!TakesOverPods(c.admitted, c.evicted)}
    IN  IF s = {} THEN NoSlice ELSE Last(s)

\* The Pod count that the ungater allows: the admitted count of the active
\* slot, capped at its count.
\* @code: pkg/workload.ExtractGrantedPodSetCounts
UngaterGrant(j) ==
    LET a == UngaterActive(j) IN
    IF a = NoSlice THEN 0
    ELSE LET c == UngaterCopy(a) IN Min(c.admission, c.count)

\* The ungater removes the gate also when the Job is suspended: it
\* examines only the active slot. Open finding: a Pod of a suspended Job
\* can start. Override: UngateWhenJobRuns.
UngateAllowed(j) == TRUE

\* The goroutine finishes the replaced slot also when the new slot w lost
\* its reservation after the patch: it does not examine w again. Open
\* finding: the Job can run with no admitted slot. Override:
\* FinishReplacedIfCharged.
FinishReplacedAllowed(w) == TRUE

\* Kueue finishes the replaced slot r when the new slot of r has a quota
\* reservation, also before the AdmissionChecks of the new slot are Ready:
\* the goroutine of the admission (FinishReplaced) and the job reconciler
\* (normalizeActiveSlices, NormalizeFinish) do not examine Admitted. Open
\* finding E8: with AdmissionChecks, the Job runs with no admitted slot.
\* Override: FinishWhenAdmitted.
FinishOnReservation(r) == TRUE

\* The slots that the job reconciler finishes for a done Job: only the
\* slot that EnsureWorkloadSlices returns, after the finish of the slots
\* of NormFinish and the resize. Open finding E6: if EnsureWorkloadSlices
\* returns no slot (Kind = "create"), the job reconciler finishes no slot,
\* and a listed slot keeps its quota. Override: DoneFinishesListed.
\* @code: pkg/controller/jobframework.JobReconciler.reconcileFinishedJob
DoneFinishSlots(j) == LET s == Sel(j) IN IF s # NoSlice /\ Proceeds(j) THEN {s} ELSE {}

-----------------------------------------------------------------------------
(* The minCount of the slots and the name of the scale-up probe            *)
(* (PartialScaleUp)                                                        *)

\* minCount in JobCopy(w), the copy of the job reconciler. A configuration
\* that replaces JobCopy also replaces this operator (JobReadsCurrentMin in
\* MCElasticJob.tla).
JobCopyMin(w) == seenMin[w]

\* The minCount of a new slot of the Job j for the count n. The Job
\* integration sets minCount to the count. If a latest active slot
\* exists, the new slot copies its minCount, capped at n.
\* @code: pkg/controller/jobs/job.Job.podSetMinCount
\* @code: pkg/controller/jobframework.ElasticPartialScaleUpEnabled
\* @code: pkg/controller/jobframework.prepareWorkloadSliceForScaleUp
NewMinCount(j, n) ==
    IF ~PartialScaleUp THEN 0
    ELSE LET p == LatestActive(j) IN
         IF p = NoSlice \/ JobCopyMin(p) = 0 THEN n ELSE Min(JobCopyMin(p), n)

\* The probe level in the name of a new slot of the Job j for the count
\* n: the granted count of the latest active slot, if that slot has the
\* count n (a probe after a partial admission). Else 0: the name has no
\* probe suffix.
\* @code: pkg/controller/jobframework.prepareWorkloadSliceForScaleUp
\* @code: pkg/controller/jobframework.newWorkloadName
\* @code: pkg/workload.ExtractGrantedPodSetCounts
NewProbeLvl(j, n) ==
    IF ~PartialScaleUp THEN 0
    ELSE LET p == LatestActive(j) IN
         IF p = NoSlice \/ JobCopy(p).count # n THEN 0
         ELSE Min(JobCopy(p).admission, JobCopy(p).count)

\* The minCount of the slot w after the job reconciler changes its count
\* to n. A scale-down below minCount also lowers minCount, but only for an
\* admitted slot or a slot that replaces another one. Else minCount stays.
\* @code: pkg/workload.ApplyPodSetCounts
\* @code: pkg/workload.CanReduceMinCountOnScaleDown
ResizedMin(w, n) ==
    IF /\ PartialScaleUp /\ (admitted[w] \/ replFor[w] # NoSlice)
       /\ n < count[w] /\ minCount[w] > n
    THEN n ELSE minCount[w]

\* The API server accepts the new count n of w only with minCount <= n
\* (the validation rule of the PodSet). Else the update fails, and the job
\* reconciler tries again in each reconcile (issue #19351 for a slot that
\* is not admitted, issue #20372 for a slot that is evicted or waits for
\* its AdmissionChecks).
ResizeAccepted(w, n) == ResizedMin(w, n) <= n

-----------------------------------------------------------------------------
(* The partial admission of a slot (PartialScaleUp)                        *)

\* The slot that w replaces is in the snapshot: the cache charges it
\* (cq.Workloads has no covered slot).
\* @code: pkg/workloadslicing.ReplacedWorkloadSlice
ReplacedInSnapshot(w) ==
    LET r == replFor[w] IN r # NoSlice /\ InChargedSnapshot(r)

\* The slot that w replaces is admitted in the snapshot. Then the Pods of
\* that slot can run, and the new slot must grow (mustGrow).
\* @code: pkg/scheduler.Scheduler.computeAssignmentPlan
MustGrow(w) == ReplacedInSnapshot(w) /\ CacheCopy(replFor[w]).admitted

\* The smallest count of the reducer: with MustGrow, the granted count of
\* the replaced slot (its admission, capped at its count), capped at the
\* count of w. Else the minCount of the copy of w. Open finding E9: after
\* a scale-down in place, the count of the replaced slot is below its
\* admission, and the Pods above the count still run until the Job
\* controller deletes them. If the user scales up before that, the new
\* slot can get a count below these running Pods. Override:
\* ReducerFloorAdmitted.
\* @code: pkg/scheduler.effectiveReducerPodSets
\* @code: pkg/workload.ExtractGrantedPodSetCounts
ReducerFloor(w) ==
    IF MustGrow(w)
    THEN LET c == CacheCopy(replFor[w]) IN Min(Min(c.admission, c.count), seen[w].count)
    ELSE seenMin[w]

\* The largest count of w that fits in the snapshot: the free quota plus
\* the charge of the slot that w replaces (FitsSnapshot).
PartialCount(w) == Quota - CacheUsage + ReplacedCredit(w)

\* The full count of the slot w does not fit, and a smaller count fits:
\* the reducer finds the largest count from ReducerFloor(w) up. With
\* MustGrow, the count must be above the floor: the give-back pass rejects
\* a result at the floor. With one PodSet, the give-back pass changes
\* nothing else. With the floor of ReducerFloorAdmitted, a slot at the
\* floor covers the running Pods, so the rule that it grows keeps no
\* safety rule. It hides finding E9 when the counts are at most 2.
\* @code: pkg/scheduler.Scheduler.computeAssignmentPlan
\* @code: pkg/workload.MinCountsUsable
\* @code: pkg/scheduler/flavorassigner.PodSetReducer.Reduce
\* @code: pkg/scheduler/flavorassigner.PodSetReducer.giveBack
\* @code: pkg/scheduler/flavorassigner.PodSetReducer.aboveBaseline
PartialFits(w) ==
    /\ PartialScaleUp /\ IsSlice(w) /\ seenMin[w] # 0
    /\ ~FitsSnapshot(w)
    /\ LET n == PartialCount(w)
           f == ReducerFloor(w)
       IN  n >= f /\ (MustGrow(w) => n > f)

-----------------------------------------------------------------------------
(* Initial state                                                           *)

ElasticInit ==
    /\ Init
    /\ gated      = [j \in Jobs |-> 0]
    /\ genCurrent = [w \in Workloads |-> IsSlice(w) /\ created[w]]
    /\ probeLvl   = [w \in Workloads |-> 0]
    /\ minCount   = [w \in Workloads |->
                        IF PartialScaleUp /\ IsSlice(w) /\ created[w] THEN count[w] ELSE 0]
    /\ seenMin    = minCount
    /\ replTarget = [w \in Workloads |-> {}]
    /\ finishing  = [w \in Workloads |-> FALSE]
    /\ scales     = 0

-----------------------------------------------------------------------------
(* The scheduler with the replaced slot                                    *)

\* The scheduler pops w (Pop) and keeps the copy of the slot that w
\* replaces, if the snapshot charges it. If the full count of the slot w
\* does not fit, the scheduler pops it with the largest count that fits
\* (PartialFits, the partial scale-up).
\* @code: pkg/workloadslicing.FindReplacedSliceTarget
ElasticPop(w) ==
    LET r == replFor[w] IN
    /\ ~finishing[w] /\ ~inflight[w]
    /\ \/ Pop(w)
       \/ NominationHead(w) /\ PartialFits(w) /\ PopAs(w, PartialCount(w))
    /\ replTarget' = [replTarget EXCEPT ![w] =
                        IF ReplacedInSnapshot(w)
                        THEN {[slot |-> r, obj |-> CacheCopy(r),
                               ok |-> cache[r] = "synced" /\ Synced(r)]}
                        ELSE {}]
    /\ UNCHANGED <<gated, genCurrent, probeLvl, minCount, seenMin, scales, finishing>>

\* The scheduler pops w, and no count of w fits (RejectNoFit). With
\* PartialScaleUp, a smaller count of a slot can fit (PartialFits).
\* RejectNoFit of Controllers has the @code fields.
\* @code: pkg/scheduler.Scheduler.computeAssignmentPlan
ElasticRejectNoFit(w) ==
    /\ NominationHead(w) /\ ~PartialFits(w)
    /\ RejectNoFit(w)
    /\ UNCHANGED elasticVars

\* The event handler gets the update of w (HandleEvent), and the informer
\* copy gets the minCount of the object (model limit 7: the informer
\* delivers the current object).
\* @env: model: HandleEvent of Controllers, which has the fields, and the
\*       minCount of the copy.
ElasticHandleEvent(w) ==
    /\ HandleEvent(w)
    /\ seenMin' = [seenMin EXCEPT ![w] = minCount[w]]
    /\ UNCHANGED <<gated, genCurrent, probeLvl, minCount, replTarget, finishing, scales>>

\* The admission patch succeeds. If the scheduler holds a copy of a
\* replaced slot, the goroutine finishes it next (FinishReplaced).
\* @code: pkg/scheduler.Scheduler.admit
ElasticPatchSucceeds(w) ==
    /\ PatchSucceeds(w)
    /\ finishing' = [finishing EXCEPT ![w] = replTarget[w] # {}]
    /\ UNCHANGED <<gated, genCurrent, probeLvl, minCount, seenMin, scales, replTarget>>

\* The cycle or the patch ends without a finish of the replaced slot.
\* @code: pkg/scheduler.Scheduler.admit
EndWithoutFinish(w) ==
    /\ AssumeFails(w) \/ PatchFails(w) \/ PatchCommitsWithError(w)
    /\ replTarget' = [replTarget EXCEPT ![w] = {}]
    /\ UNCHANGED <<gated, genCurrent, probeLvl, minCount, seenMin, scales, finishing>>

\* The strict finish of the replaced slot r applies: the copy has the
\* resourceVersion of the API server, and r did not change after the copy.
FinishApplies(t) ==
    /\ t.ok /\ Synced(t.slot) /\ seen[t.slot] = t.obj /\ ~gone[t.slot]

\* The goroutine writes the finish: the copy of the replaced slot is not
\* finished, and FinishReplacedAllowed(w).
FinishWrites(w, t) == ~t.obj.finished /\ FinishReplacedAllowed(w)

\* The goroutine finishes the replaced slot r with a strict write against
\* the copy of the snapshot (workload.Finish). If the copy is finished,
\* the goroutine does not write.
\* @code: pkg/scheduler.Scheduler.replaceWorkloadSlice
\* @code: pkg/workload.Finish
FinishReplaced(w) ==
    \E t \in replTarget[w] :
    LET r == t.slot IN
    /\ finishing[w]
    /\ FinishOnReservation(r)
    /\ ~FinishWrites(w, t) \/ FinishApplies(t)
    /\ IF ~FinishWrites(w, t)
       THEN UNCHANGED <<wlVars, stale, hist>>
       ELSE /\ Contract!SetFinished(r, finished)
            /\ UNCHANGED <<count, active, reserved, admission, admitted, evicted,
                           deleting, gone, dt, checks, created, replFor, boVars, reclaimable>>
            /\ MarkWrite(r)
    /\ finishing'  = [finishing  EXCEPT ![w] = FALSE]
    /\ replTarget' = [replTarget EXCEPT ![w] = {}]
    /\ UNCHANGED <<jobVars, schedVars, seen, cqVars, gated,
                   genCurrent, probeLvl, minCount, seenMin, scales>>

\* The finish of the replaced slot fails with a conflict: the slot changed
\* after the copy. The scheduler only logs the error ("job reconciler will
\* handle recovery").
\* @code: pkg/scheduler.Scheduler.admit
FinishReplacedFails(w) ==
    \E t \in replTarget[w] :
    /\ finishing[w]
    /\ FinishOnReservation(t.slot)
    /\ FinishWrites(w, t) /\ ~FinishApplies(t)
    /\ finishing'  = [finishing  EXCEPT ![w] = FALSE]
    /\ replTarget' = [replTarget EXCEPT ![w] = {}]
    /\ UNCHANGED <<vars, gated, genCurrent, probeLvl, minCount, seenMin, scales>>

-----------------------------------------------------------------------------
(* The job reconciler for the elastic Jobs                                 *)

\* The job reconciler finishes one slot that normalizeActiveSlices does not
\* keep (a strict write).
\* @code: pkg/workloadslicing.normalizeActiveSlices
\* @code: pkg/workload.Finish
NormalizeFinish(w) ==
    /\ w \in NormFinish(SlotJob[w])
    /\ ~finished[w]
    /\ FinishOnReservation(w)
    /\ StrictWrite(w)
    /\ Contract!SetFinished(w, finished)
    /\ UNCHANGED <<count, active, reserved, admission, admitted, evicted,
                   deleting, gone, dt, checks, created, replFor, reclaimable>>
    /\ UNCHANGED <<jobVars, schedVars, seen, cqVars, elasticVars>>
    /\ MarkWrite(w)

\* The job reconciler changes the count of the selected slot of the Job j
\* in place to spec.parallelism (a strict update). For a scale-down of a
\* slot with a reservation, the charge drops at once, before the Job
\* controller deletes the extra Pods (PodStopE). This is the intent of
\* KEP-77, Story 1 (see Lifecycle!CanResize). The selected slot can be a
\* pending replacement (NormSel): a scale-down then makes it smaller than
\* the slot that it replaces. The scheduler admits it and finishes the
\* larger slot while the extra Pods still run (Lifecycle!KeptAdmission).
\* @code: pkg/workloadslicing.Manager.resizeExistingSlice
\* @code: pkg/workload.ApplyPodSetCounts
ResizeSlice(j) ==
    \E w \in {Sel(j)} :
    /\ Kind(j) = "resize"
    /\ \A v \in NormFinish(j) : finished[v]
    /\ count[w] # parallelism[j]
    /\ StrictWrite(w)
    /\ ResizeAccepted(w, parallelism[j])
    /\ count'    = [count    EXCEPT ![w] = parallelism[j]]
    /\ minCount' = [minCount EXCEPT ![w] = ResizedMin(w, parallelism[j])]
    /\ UNCHANGED <<active, reserved, admission, admitted, evicted, finished,
                   deleting, gone, dt, checks, created, replFor, reclaimable>>
    /\ UNCHANGED <<jobVars, schedVars, seen, cqVars, gated, genCurrent, probeLvl, seenMin,
                   replTarget, finishing, scales>>
    /\ MarkWrite(w)

\* The job reconciler creates the next free slot of the Job j for
\* spec.parallelism. prepareWorkloadSlice lists the slots of j again: with
\* no listed slot, the new slot replaces none; with one, it replaces that
\* slot; with more, the create fails. A create for the current generation
\* and the same probe level (NewProbeLvl) gets AlreadyExists, and Kueue
\* ignores it: the name of a slot has the name of its Job, so only a slot
\* of j can have the same name. With PartialScaleUp, the new slot gets its
\* minCount (NewMinCount). For a done Job, reconcileFinishedJob returns
\* first (it has no slot to finish).
\* @code: pkg/controller/jobframework.JobReconciler.handleJobWithNoWorkload
\* @code: pkg/controller/jobframework.prepareWorkloadSlice
\* @code: pkg/workload.Create
CreateSlice(j) ==
    LET free == {v \in JobSlots[j] : ~created[v]}
        li   == Listed(j)
    IN
    /\ free # {}
    /\ \E w \in {First(free)} :
        /\ Kind(j) = "create" /\ ~jobDone[j]
        /\ \A v \in NormFinish(j) : finished[v]
        /\ Cardinality(li) <= 1
        /\ LET n == parallelism[j]
               l == NewProbeLvl(j, n)
           IN  /\ ~\E v \in JobSlots[j] : genCurrent[v] /\ probeLvl[v] = l
               /\ created'    = [created    EXCEPT ![w] = TRUE]
               /\ count'      = [count      EXCEPT ![w] = n]
               /\ replFor'    = [replFor    EXCEPT ![w] =
                                   IF li = {} THEN NoSlice ELSE CHOOSE v \in li : TRUE]
               /\ genCurrent' = [genCurrent EXCEPT ![w] = TRUE]
               /\ probeLvl'   = [probeLvl   EXCEPT ![w] = l]
               /\ minCount'   = [minCount   EXCEPT ![w] = NewMinCount(j, n)]
        /\ UNCHANGED <<active, reserved, admission, admitted, evicted, finished,
                       deleting, gone, dt, checks, reclaimable>>
        /\ UNCHANGED <<jobVars, schedVars, seen, cqVars, gated, seenMin, replTarget, finishing,
                       scales>>
        /\ MarkWrite(w)

\* The job reconciler finishes a slot of the done Job j
\* (DoneFinishSlots). MarkFinished of Controllers has the @code fields.
\* @code: pkg/controller/jobframework.JobReconciler.reconcileFinishedJob
FinishDoneJob(j) ==
    /\ \E w \in DoneFinishSlots(j) : MarkFinished(w)
    /\ UNCHANGED elasticVars

\* The job reconciler continues with the selected slot of the Job j that
\* is not done.
Selects(j) == ~jobDone[j] /\ Sel(j) # NoSlice /\ Proceeds(j)

\* The steps of Controllers for the selected slot of the Job j: stop the
\* Job and release the quota after an eviction, or start the Job (for
\* StartTarget). The steps of Controllers have the @code fields.
\* @code: pkg/controller/jobframework.JobReconciler.ReconcileGenericJob
SelectedStep(j) ==
    /\ Selects(j)
    /\ \E w \in {Sel(j)}, t \in {StartTarget(j)} :
       \/ StopJob(w) \/ ReleaseAfterEviction(w)
       \/ ~JobCopy(w).evicted /\ (StartJob(t) \/ FailToStart(t))
    /\ UNCHANGED elasticVars

\* The start of the Job j in SelectedStep, for ElasticProgressSpec.
\* @code: pkg/controller/jobframework.JobReconciler.ReconcileGenericJob
SelectedStart(j) ==
    /\ Selects(j)
    /\ \E w \in {Sel(j)}, t \in {StartTarget(j)} : ~JobCopy(w).evicted /\ StartJob(t)
    /\ UNCHANGED elasticVars

-----------------------------------------------------------------------------
(* The user, the Job controller and the ungater                            *)

\* The user changes spec.parallelism of the elastic Job j. The Job gets a
\* new generation, so no slot of j has the name of the current generation.
\* @env: user: the user changes spec.parallelism of an elastic Job.
Scale(j) ==
    /\ scales < ScaleBudget
    /\ Contract!Scale(j)
    /\ genCurrent' = [w \in Workloads |-> genCurrent[w] /\ w \notin JobSlots[j]]
    /\ scales'     = scales + 1
    /\ UNCHANGED <<count, active, reserved, admission, admitted, evicted,
                   finished, deleting, gone, dt, checks, created, replFor, reclaimable>>
    /\ UNCHANGED <<stopping, statusActive, terminating, schedVars, seen, stale, hist, cqVars,
                   gated, probeLvl, minCount, seenMin, replTarget, finishing, succeeded>>

\* The Job controller creates a Pod of the Job j with the scheduling gate,
\* up to spec.parallelism. Kueue adds the gate (the Pod webhook).
\* @env: kubernetes: the Job controller creates a Pod
\*       (Controller.manageJob, CreatePodsWithGenerateName).
PodCreate(j) ==
    /\ ~suspended[j] /\ ~jobDone[j]
    /\ running[j] + gated[j] < parallelism[j]
    /\ gated'        = [gated        EXCEPT ![j] = @ + 1]
    /\ statusActive' = [statusActive EXCEPT ![j] = @ + 1]
    /\ UNCHANGED <<wlVars, suspended, stopping, running, jobDone, parallelism, terminating,
                   schedVars, seen, stale, hist, cqVars,
                   genCurrent, probeLvl, minCount, seenMin, scales, replTarget, finishing, succeeded>>

\* The ungater removes the gate of one Pod of the Job j, if the active
\* slot of j allows one more running Pod. It does not examine the Job.
\* @code: pkg/controller/elasticjobs.elasticJobUngater.Reconcile
\* @code: pkg/controller/elasticjobs.elasticJobUngater.podsToUngate
Ungate(j) ==
    /\ gated[j] > 0
    /\ running[j] < UngaterGrant(j)
    /\ UngateAllowed(j)
    /\ gated'   = [gated   EXCEPT ![j] = @ - 1]
    /\ running' = [running EXCEPT ![j] = @ + 1]
    /\ UNCHANGED <<wlVars, suspended, stopping, jobDone, parallelism, statusActive,
                   terminating, schedVars, seen, stale, hist, cqVars,
                   genCurrent, probeLvl, minCount, seenMin, scales,
                   replTarget, finishing, succeeded>>

\* The Job controller deletes one Pod of the suspended Job j, or one Pod
\* above spec.parallelism. It deletes a gated Pod first: a gated Pod is
\* not scheduled.
\* @env: kubernetes: the Job controller deletes Pods (Controller.manageJob,
\*       the order of controller.ActivePods).
PodStopE(j) ==
    /\ running[j] + gated[j] > 0
    /\ suspended[j] \/ running[j] + gated[j] > parallelism[j]
    /\ IF gated[j] > 0
       THEN /\ gated'   = [gated EXCEPT ![j] = @ - 1]
            /\ UNCHANGED running
       ELSE /\ running' = [running EXCEPT ![j] = @ - 1]
            /\ UNCHANGED gated
    /\ statusActive' = [statusActive EXCEPT ![j] = @ - 1]
    /\ UNCHANGED <<wlVars, suspended, stopping, jobDone, parallelism, terminating,
                   schedVars, seen, stale, hist, cqVars,
                   genCurrent, probeLvl, minCount, seenMin, scales, replTarget,
                   finishing, succeeded>>

\* The Pods of the elastic Job j complete, and the Job gets a terminal
\* condition. The Job controller deletes the gated Pods.
\* @env: kubernetes: the Job controller writes the terminal condition
\*       (Controller.syncJob).
JobCompleteE(j) ==
    /\ ~jobDone[j] /\ running[j] > 0
    /\ jobDone'      = [jobDone      EXCEPT ![j] = TRUE]
    /\ running'      = [running      EXCEPT ![j] = 0]
    /\ gated'        = [gated        EXCEPT ![j] = 0]
    /\ statusActive' = [statusActive EXCEPT ![j] = 0]
    /\ UNCHANGED <<wlVars, suspended, stopping, parallelism, terminating, schedVars, seen,
                   stale, hist, cqVars,
                   genCurrent, probeLvl, minCount, seenMin, scales, replTarget, finishing, succeeded>>

-----------------------------------------------------------------------------
(* Specification                                                           *)

\* The steps of the scheduler, the cache, the event handler and the
\* Workload reconciler, for every Workload.
\* @env: model: the steps of Controllers, with the variables of this spec
\*       unchanged (the steps have their own fields).
WorkloadStep(w) ==
    \/ ElasticPop(w) \/ ElasticPatchSucceeds(w) \/ EndWithoutFinish(w)
    \/ FinishReplaced(w) \/ FinishReplacedFails(w)
    \/ ElasticRejectNoFit(w) \/ ElasticHandleEvent(w)
    \/ /\ \/ Assume(w) \/ DropAccounted(w)
          \/ AdmitAfterChecks(w) \/ Preempt(w) \/ ObservePreemption(w)
          \/ Evict(w) \/ EvictInactive(w) \/ UnreserveOnQueueStop(w)
          \/ Deactivate(w) \/ Reactivate(w) \/ TriggerDeactivation(w)
          \/ DeactivateByTarget(w) \/ DeleteWorkload(w) \/ SetRequeuedActive(w)
       /\ UNCHANGED elasticVars

\* The steps of the job reconciler and of the Pods of a Job that is not
\* elastic.
\* @env: model: the steps of Controllers, with the variables of this spec
\*       unchanged (the steps have their own fields).
OtherJobStep(w) ==
    /\ ~IsSlice(w)
    /\ \/ StartJob(w) \/ FailToStart(w) \/ StopJob(w) \/ ReleaseAfterEviction(w)
       \/ ReleaseDeleted(w) \/ MarkFinished(w)
       \/ PodStart(w) \/ PodStop(w) \/ PodGone(w) \/ SyncJobStatus(w) \/ JobComplete(w)
    /\ UNCHANGED elasticVars

\* The steps of the elastic Job j.
ElasticJobStep(j) ==
    \/ \E w \in JobSlots[j] : NormalizeFinish(w)
    \/ ResizeSlice(j) \/ CreateSlice(j) \/ SelectedStep(j) \/ FinishDoneJob(j)
    \/ Scale(j) \/ PodCreate(j) \/ Ungate(j) \/ PodStopE(j) \/ JobCompleteE(j)

\* @env: model: all Workloads are finished, gone or not created (see
\*       Controllers!Terminate).
ElasticTerminate == Done /\ UNCHANGED allVars

ElasticNext ==
    \/ \E w \in Workloads : WorkloadStep(w) \/ OtherJobStep(w)
    \/ \E j \in ElasticJobs : ElasticJobStep(j)
    \/ CQStep /\ UNCHANGED elasticVars
    \/ QueueStep /\ UNCHANGED elasticVars
    \/ ElasticTerminate

ElasticSpec == ElasticInit /\ [][ElasticNext]_allVars

\* The runs without disruptions, as Controllers!ProgressSpec: no eviction,
\* no deactivation, no patch failure and no failure to start. The user
\* can still scale a Job (Scale has no fairness). Every state that is
\* not Done has a step of a component, so a deadlock is a stuck state.
\* The steps of the scheduler, the cache and the event handler, and the
\* progress steps of a Job that is not elastic. The job reconciler can
\* finish a slot while its admission patch is in flight. Then the patch
\* fails with a conflict (EndWithoutFinish). This is not a disruption.
\* @env: model: the steps of Controllers and of this spec (the steps have
\*       their own fields).
ElasticProgressWorkloadStep(w) ==
    \/ ElasticPop(w) \/ ElasticPatchSucceeds(w) \/ EndWithoutFinish(w)
    \/ FinishReplaced(w) \/ FinishReplacedFails(w)
    \/ ElasticRejectNoFit(w) \/ ElasticHandleEvent(w)
    \/ /\ \/ Assume(w) \/ DropAccounted(w)
          \/ AdmitAfterChecks(w)
          \/ ~IsSlice(w) /\ (StartJob(w) \/ PodStart(w) \/ SyncJobStatus(w)
                            \/ JobComplete(w) \/ MarkFinished(w))
       /\ UNCHANGED elasticVars

\* The steps of the job reconciler, the Job controller and the ungater for
\* the elastic Job j. Each Job gets its own fairness: the steps of one
\* Job do not starve the steps of another Job.
ElasticProgressJobStep(j) ==
    \/ \E w \in JobSlots[j] : NormalizeFinish(w)
    \/ ResizeSlice(j) \/ CreateSlice(j) \/ SelectedStart(j) \/ FinishDoneJob(j)
    \/ PodCreate(j) \/ Ungate(j) \/ PodStopE(j) \/ JobCompleteE(j)

ElasticProgressNext ==
    \/ \E w \in Workloads : ElasticProgressWorkloadStep(w)
    \/ \E j \in ElasticJobs : ElasticProgressJobStep(j) \/ Scale(j)
    \/ ElasticTerminate

\* The event handler has its own fairness, as in Controllers!FairSpec: the
\* informer delivers each update. Else the steps of the scheduler for w
\* can satisfy the fairness of w for good. Example: the job reconciler
\* finishes the new slot s2 before the event handler gets the update. The
\* scheduler pops the finished s2 again and again, the patch fails each
\* time (EndWithoutFinish), and the Workload of the other Job never gets
\* a turn.
ElasticEventFairness ==
    \A w \in Workloads : WF_allVars(ElasticHandleEvent(w))

ElasticProgressSpec ==
    /\ ElasticInit /\ [][ElasticProgressNext]_allVars
    /\ \A w \in Workloads : WF_allVars(ElasticProgressWorkloadStep(w))
    /\ \A j \in ElasticJobs : WF_allVars(ElasticProgressJobStep(j))
    /\ ElasticEventFairness

\* The runs without disruptions in which the Job does not have to
\* complete: ElasticProgressSpec without the fairness of JobCompleteE. A Job
\* can run for a long time, and its slots must still converge without the
\* completion of the Job (SlicesConverge, ReplacementResolves). In
\* ElasticProgressSpec, the completion of the Job finishes all slots, so
\* these properties hold there also when the scale-up waits for good.
ElasticRunJobStep(j) ==
    \/ \E w \in JobSlots[j] : NormalizeFinish(w)
    \/ ResizeSlice(j) \/ CreateSlice(j) \/ SelectedStart(j) \/ FinishDoneJob(j)
    \/ PodCreate(j) \/ Ungate(j) \/ PodStopE(j)

ElasticRunSpec ==
    /\ ElasticInit /\ [][ElasticProgressNext]_allVars
    /\ \A w \in Workloads : WF_allVars(ElasticProgressWorkloadStep(w))
    /\ \A j \in ElasticJobs : WF_allVars(ElasticRunJobStep(j))
    /\ ElasticEventFairness

-----------------------------------------------------------------------------
(* Invariants                                                              *)

\* For each elastic Job, the scheduler cache charges at least the charge
\* of the Job in the API server (Lifecycle!JobCharge). The cache charges
\* one slot of each Job, the one that covers the other slots of the same
\* Job. With SnapshotQuotaSafety and CacheCoversReservations, this gives
\* the contract QuotaSafety.
\* Origin: upstream intent (PR #18397, which fixes issue #18396: the
\* cache charges an elastic Job once while a slice is replaced, and it
\* charges the larger of the two slices; the slice tracker keys a chain by
\* the owner of the slices, sliceChainKey).
CacheCoversJobs ==
    \A j \in ElasticJobs : Contract!JobCharge(j) <= SumOver(CacheCharge, JobSlots[j])

ElasticTypeOK ==
    /\ TypeOK
    /\ gated      \in [Jobs -> 0..MaxCount]
    /\ genCurrent \in [Workloads -> BOOLEAN]
    /\ probeLvl   \in [Workloads -> 0..MaxCount]
    /\ minCount   \in [Workloads -> 0..MaxCount]
    /\ seenMin    \in [Workloads -> 0..MaxCount]
    /\ \A w \in Workloads : minCount[w] <= count[w]
    /\ finishing  \in [Workloads -> BOOLEAN]
    /\ scales     \in 0..ScaleBudget
    /\ \A w \in Workloads :
           /\ replTarget[w] \subseteq [slot: Workloads, obj: CopyType, ok: BOOLEAN]
           /\ Cardinality(replTarget[w]) <= 1
           /\ finishing[w] => replTarget[w] # {}


-----------------------------------------------------------------------------
(* Properties of the slots                                                 *)

\* The slot w heads its chain: it has a quota reservation, it is not
\* evicted, and no slot with a quota reservation replaces it. The running
\* Pods of the Job belong to it.
HeadsChain(w) ==
    /\ Charged(w) /\ ~evicted[w]
    /\ ~\E v \in Slots : replFor[v] = w /\ Charged(v)

\* While the Job runs, Kueue never finishes the slot that heads the chain:
\* it finishes only a slot that a slot with a quota reservation replaces, or
\* an evicted slot. A finish for a permanent start error (FailToStart) needs
\* a suspended Job, and the finish of the slots of a done Job needs a done
\* Job.
\* Origin: upstream intent. normalizeActiveSlices keeps "the admitted
\* workload at the head of the replacement chain"
\* (latestWithQuotaReservation) and finishes the other slices, and
\* Scheduler.admit finishes the old slice "only after the replacement
\* admission succeeds" (replaceWorkloadSlice, PR #11195 for issue #9015).
\* PR #11198 (issue #11166) fixed a sort that made EnsureWorkloadSlices
\* finish the wrong slice.
FinishTargetsReplaced ==
    [][\A w \in Slots :
          LET j == SlotJob[w] IN
          HeadsChain(w) /\ ~suspended[j] /\ ~jobDone[j] => ~finished'[w]]_allVars

\* A Pod that the ungater ungates runs within the granted count of the
\* active slot of its Job (Lifecycle!Granted): the admitted count, capped at the
\* count, of the latest slot that is admitted, not finished and not
\* evicted. The ungater counts the Pods that run, so the running Pods stay
\* within the grant after the step.
\* Origin: upstream intent. podsToUngate counts the ungated Pods
\* ("Already-ungated pods consume quota too") and ungates up to the
\* granted count of the active slice (ExtractGrantedPodSetCounts, PR
\* #14835: the ungater "never ungates more Pods than the admission
\* actually granted").
UngateWithinGrant ==
    [][\A j \in ElasticJobs :
          running'[j] > running[j] => running'[j] <= Contract!Granted(j)']_allVars

\* The created slots of the Job j that are not finished.
OpenSlots(j) == {w \in JobSlots[j] : created[w] /\ ~finished[w]}

\* Under ElasticRunSpec: an elastic Job does not keep two open slots for
\* good.
\* The scheduler admits the new slot and finishes the old one, or the job
\* reconciler finishes the extra slots.
\* Origin: upstream intent. normalizeActiveSlices keeps at most one slice
\* with a quota reservation and at most one pending replacement of it, and
\* Scheduler.admit finishes the old slice after the admission of the new
\* one ("The job reconciler handles recovery if finishing the old slice
\* fails").
SlicesConvergeFor(j) == (Cardinality(OpenSlots(j)) > 1) ~> (Cardinality(OpenSlots(j)) <= 1)
SlicesConverge == \A j \in ElasticJobs : SlicesConvergeFor(j)

\* Under ElasticRunSpec: a new slot that replaces another slot does not stay
\* pending for good: the scheduler reserves quota for it, or Kueue finishes
\* it. The snapshot gives the charge of the replaced slot to the new slot
\* as a credit, so the new slot needs only the difference.
\* Origin: upstream intent (ReplacedWorkloadSlice, the credit of the
\* replaced slice in the flavor assigner, KEP-77).
ReplacementResolvesFor(w) ==
    (created[w] /\ replFor[w] # NoSlice /\ Pending(w)) ~> (reserved[w] \/ finished[w])
ReplacementResolves == \A w \in Slots : ReplacementResolvesFor(w)

-----------------------------------------------------------------------------
(* Inductive invariant                                                     *)
(*                                                                         *)
(* ElasticIndInv holds in every reachable state of the configurations that *)
(* list it (MCElasticJob.start1.cfg, start2.cfg, errors-start1.cfg and     *)
(* errors-start2.cfg). MCElasticJob.inductive.cfg and                      *)
(* inductive-reserved.cfg check that it is inductive for the start states  *)
(* with one created slot: TLC starts from each such state that satisfies   *)
(* it, and checks that each step keeps it (model limit 8). The lemmas      *)
(* below describe one slot as a record (SlotRec), so that MCElasticJob.tla *)
(* can build the start states from the records of one slot.                *)
(* Origin: model assumption (the proof method of rule 13 in AGENTS.md).    *)

\* The scope of ElasticIndInv: the constants of the configurations that
\* check it. The overrides of the correct configurations turn the open
\* findings off (JobCopy, UngaterCopy, PatchApplies and the others); the
\* lemmas need them, but a constant cannot name an override.
IndScope ==
    /\ Contract!NonSlices = {}
    /\ ~AdmissionChecks /\ ~AmbiguousErrors /\ ~JobStatusLag /\ ~EvictInFlight
    /\ ~TerminatingPods /\ StopWaitsForPods /\ ~WorkloadDeletion /\ ~CQDeletion
    /\ ~WaitForPodsReady /\ WatchHistory = 0 /\ ~PartialScaleUp

\* The variables that have one value in the scope.
IndFixed ==
    /\ \A w \in Workloads :
           /\ ~deleting[w] /\ ~gone[w] /\ ~dt[w] /\ ~copyDT[w] /\ older[w] = {}
           /\ hist[w] = <<>> /\ probeLvl[w] = 0 /\ minCount[w] = 0 /\ seenMin[w] = 0
    /\ \A j \in ElasticJobs : terminating[j] = 0
    /\ cqObj = "live" /\ cqMem = "active"

\* The facts about one slot, as a record.
SlotRec(w) ==
    [count |-> count[w], created |-> created[w], active |-> active[w],
     reserved |-> reserved[w], admission |-> admission[w], admitted |-> admitted[w],
     evicted |-> evicted[w], finished |-> finished[w], deleting |-> deleting[w],
     gone |-> gone[w], dt |-> dt[w], replFor |-> replFor[w],
     queue |-> queue[w], cache |-> cache[w], inflight |-> inflight[w],
     copyCount |-> copyCount[w], preemptExpected |-> preemptExpected[w],
     checks |-> checks[w], copyChecks |-> copyChecks[w], bo |-> bo[w],
     seen |-> seen[w], stale |-> stale[w], genCurrent |-> genCurrent[w],
     replTarget |-> replTarget[w], finishing |-> finishing[w],
     reclaimable |-> reclaimable[w]]

\* The object of a slot that Kueue did not create yet (see Init).
NewObj ==
    [active |-> TRUE, reserved |-> FALSE, admitted |-> FALSE, evicted |-> FALSE,
     finished |-> FALSE, deleting |-> FALSE, gone |-> FALSE, dt |-> FALSE,
     count |-> 0, admission |-> 0, created |-> FALSE, checks |-> PendingChecks,
     bo |-> "none", reclaimable |-> 0]

\* The lemmas of one Workload object o (the object in the API server, or
\* an older object in the informer copy), with AdmissionChecks off: the
\* conditions of Lifecycle!ConditionsConsistent.
ObjLemma(o) ==
    /\ o.admitted <=> o.reserved
    /\ o.reserved <=> o.admission # 0
    /\ o.created <=> o.count # 0
    /\ ~o.created => o = NewObj
    \* Only a strict eviction sets bo (Controllers!BackoffLemma).
    /\ o.bo # "none" => o.evicted

\* The lemmas about the object, the scheduler and the queue of one slot. r
\* is a record like SlotRec(w). It does not read seen, stale and the
\* variables of the replaced slot, so that MCElasticJob.tla can filter the
\* records before it adds them.
SlotObjLemmas(r) ==
    LET o == RecObj(r) IN
    /\ ObjLemma(o)
    /\ ~r.created =>
           /\ r.replFor = NoSlice /\ r.queue = "none" /\ r.cache = "none"
           /\ ~r.inflight /\ r.copyCount = 0 /\ ~r.preemptExpected
    \* The scheduler. A patch in flight comes from a pop of a pending copy.
    \* The event of a finished slot removes the assumed entry while the
    \* patch is in flight.
    /\ r.inflight =>
           /\ ~r.reserved /\ r.queue # "nom" /\ r.copyCount # 0
           /\ r.cache = "assumed" \/ (r.cache = "none" /\ r.finished)
    /\ r.cache = "assumed" => r.inflight \/ (r.reserved /\ ~r.finished)
    /\ r.queue = "nom" => ~r.inflight /\ r.cache = "none" /\ ~r.reserved /\ r.copyCount # 0
    /\ r.queue = "out" => r.inflight \/ r.reserved
    \* The preemptor.
    /\ r.preemptExpected => r.evicted
    \* The requeue (Controllers!BackoffLemma).
    /\ r.queue \in {"heap", "nom", "out"} \/ r.cache = "assumed" \/ r.inflight => r.bo = "none"
    \* CacheCoversReservations for one slot.
    /\ r.reserved /\ ~r.finished => r.cache # "none"

\* The lemmas about the informer copy seen of one slot. r is a record like
\* SlotRec(w). After seen come at most one strict write (it needs
\* ~stale), then any number of loose writes and user writes. The strict
\* writes to a slot are Evict, EvictInactive, ResizeSlice,
\* ReleaseAfterEviction and the finish (NormalizeFinish, FinishReplaced,
\* FailToStart, MarkFinished). The loose writes are the admission patch,
\* the NoFit write and the eviction of the preemptor. The user writes
\* change only spec.active.
SlotCopyLemmas(r) ==
    LET o == RecObj(r)
        c == r.seen
    IN
    /\ ObjLemma(c)
    /\ ~r.stale => c = o
    /\ c.created => r.created
    \* The create event is not handled yet: only the user wrote after the
    \* create.
    /\ r.created /\ ~c.created =>
           /\ r.stale /\ ~r.reserved /\ ~r.evicted /\ ~r.finished
           /\ r.queue = "none" /\ r.cache = "none" /\ ~r.inflight /\ r.copyCount = 0
           /\ ~r.preemptExpected
    \* A finished copy: only the user writes after the finish.
    /\ c.finished =>
           /\ r.finished /\ r.reserved = c.reserved /\ r.admission = c.admission
           /\ r.evicted = c.evicted /\ r.count = c.count
    \* The event handler adds a slot to the cache only from a copy with a
    \* reservation, and removes it at the event of a copy without one.
    /\ r.cache = "synced" <=> CopyCharged(c)
    \* A copy with a reservation. Only a strict write changes the count
    \* (a scale-down), finishes the slot, or removes the reservation (after
    \* an eviction). The preemptor writes the admission of the copy.
    /\ CopyCharged(c) =>
           /\ ~r.inflight
           /\ c.evicted => r.evicted
           /\ r.reserved => r.admission = c.admission /\ r.count <= c.count
           /\ r.count # c.count => r.reserved /\ ~r.finished
           /\ ~r.reserved => ~r.finished /\ c.evicted /\ r.count = c.count
           /\ r.finished => r.reserved /\ r.evicted = c.evicted
    \* A copy without a reservation. Only the admission patch reserves
    \* quota, from the copy of the last pop (copyCount).
    /\ CopyPending(c) /\ c.created =>
           /\ r.reserved =>
                  /\ ~r.finished /\ r.cache = "assumed" /\ ~r.inflight /\ ~r.evicted
                  /\ r.stale /\ r.admission = r.copyCount
           /\ r.finished => ~r.reserved /\ r.evicted = c.evicted /\ r.count = c.count
           /\ ~r.reserved /\ r.evicted # c.evicted =>
                  r.evicted /\ ~c.active /\ r.count = c.count /\ ~r.finished
    \* The scheduler pops only a pending copy, and no patch reserves quota
    \* before the patch of the pop.
    /\ r.queue = "nom" \/ r.inflight => ~c.reserved
    \* Only the event of the finished slot removes the assumed entry while
    \* the patch is in flight. The event also removes the slot from the
    \* queue.
    /\ r.inflight /\ r.cache = "none" => c.finished /\ r.queue = "none"
    /\ r.queue = "out" /\ ~r.inflight => CopyPending(c)
    /\ r.queue \in {"heap", "inadm"} => CopyAdmissible(c)
    \* QueueHoldsAdmissible for one slot.
    /\ CopyAdmissible(o) /\ o.created /\ ~r.stale /\ ~r.inflight =>
           r.queue \in {"heap", "inadm", "nom"}
    \* The requeue in the copy (Controllers!BackoffCopyLemma).
    /\ BackoffStep(c.bo, r.bo)
    /\ r.queue = "inadm" /\ r.bo # "none" => Parked(c)

\* The lemmas about the copy of the replaced slot that the scheduler keeps
\* (replTarget) and the finish of the goroutine (finishing). r is a record
\* like SlotRec(w).
SlotReplLemmas(r) ==
    /\ r.finishing => r.replTarget # {} /\ ~r.inflight /\ r.queue # "nom"
    /\ r.replTarget # {} =>
           /\ r.queue = "nom" \/ r.inflight \/ r.finishing
           /\ r.replFor # NoSlice
           /\ \A t \in r.replTarget : t.slot = r.replFor
    /\ ~r.created => ~r.genCurrent /\ r.replTarget = {} /\ ~r.finishing

\* All lemmas about one slot.
SlotLemmas(r) == SlotObjLemmas(r) /\ SlotCopyLemmas(r) /\ SlotReplLemmas(r)

\* The lemma "status.active of each elastic Job counts the running Pods
\* and the gated Pods". The Job controller writes status.active with each Pod
\* change (JobStatusLag is off). It is a separate operator, so that
\* MCElasticJob.broken-inductive-status-lemma.cfg can remove it
\* (StatusLemmaOf). The inductive start states use StatusLemmaOf for the
\* records of the Job.
StatusLemmaOf(sa, r, g) == sa = r + g
ElasticStatusLemma ==
    \A j \in ElasticJobs : StatusLemmaOf(statusActive[j], running[j], gated[j])

\* The other lemmas about each elastic Job and its Pods. A done Job has no
\* Pods. Write 3 of Job.Stop succeeds only when status.active is 0, and no
\* Pod starts after it.
ElasticJobLemmas ==
    \A j \in ElasticJobs :
        /\ jobDone[j] => gated[j] = 0
        /\ stopping[j] => suspended[j]
        /\ suspended[j] /\ ~stopping[j] => statusActive[j] = 0
        /\ running[j] + gated[j] <= MaxCount

\* The lemmas about all slots.
SlotsLemmas ==
    \* Only one slot of a Job can have the name of the current generation:
    \* the job reconciler creates a slot only if no slot of the Job has the
    \* name, and Scale changes the generation of the Job.
    /\ \A v, u \in Slots :
           genCurrent[v] /\ genCurrent[u] /\ SlotJob[v] = SlotJob[u] => v = u
    /\ \A v \in Slots : genCurrent[v] => count[v] = parallelism[SlotJob[v]]
    \* The scheduler processes one head at a time.
    /\ \A v, u \in Slots : queue[v] = "nom" /\ queue[u] = "nom" => v = u
    \* The bulk-move map holds the hashes of the slots of BulkHolders (see
    \* Controllers): the inadmissible slots without a cache entry. A slot
    \* with a cache entry that goes to the list leaves it at the event of
    \* its reservation, without a move. As BulkLemma of Controllers, but
    \* with any count: a resize changes the count of a pending slot in the
    \* list, and its old hash stays in the map.
    /\ bulkMoved \subseteq {<<n, replFor[v]>> : v \in BulkHolders, n \in 1..MaxCount}

\* The lemmas that relate the slots, the Job and the quota: the lemmas
\* about all slots, the contract lemmas (Lifecycle!IndInv) and the
\* invariants of the controllers. The inductive start states build the
\* other lemmas into the records, and filter only with these lemmas.
ElasticCrossLemmas ==
    /\ SlotsLemmas
    /\ Contract!IndInv
    /\ Contract!CapacitySafety
    /\ SnapshotQuotaSafety
    /\ CacheCoversReservations
    /\ CacheCoversJobs
    /\ QueueHoldsAdmissible

\* An inductive invariant for the scope IndScope, with the open findings
\* turned off. It implies the invariants of MCElasticJob.start2.cfg.
ElasticIndInv ==
    /\ IndScope
    /\ ElasticTypeOK
    /\ IndFixed
    /\ \A w \in Slots : SlotLemmas(SlotRec(w))
    /\ ElasticStatusLemma
    /\ ElasticJobLemmas
    /\ ElasticCrossLemmas

=============================================================================
