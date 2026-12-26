------------------------------ MODULE Lifecycle ------------------------------
(***************************************************************************)
(* The Workload lifecycle: the base contract of Kueue.                     *)
(*                                                                         *)
(* This spec states what Kueue must guarantee for every feature: quota     *)
(* reservation, admission, AdmissionChecks, eviction, deactivation, job    *)
(* start and stop, and completion. Feature specs (elastic jobs, partial    *)
(* admission, partial preemption, Concurrent Admission, TAS) must keep the *)
(* properties of this spec.                                                *)
(*                                                                         *)
(* Level of detail: each action is one atomic step of one Kueue component  *)
(* or of the Kubernetes Job controller. Each component sees the current    *)
(* state. Stale caches and late events are out of scope here. The          *)
(* Controllers spec (next level) adds them and must refine this spec.      *)
(*                                                                         *)
(* Scope: one ClusterQueue, one ResourceFlavor, one resource, no Cohort.   *)
(* One Pod uses one unit of quota. Each Workload has one PodSet and its    *)
(* own Job (a batch/v1 Job), except the Workload slots of an elastic Job   *)
(* (ElasticSlices): the slots of one elastic Job share that Job. With      *)
(* partial admission (MinCount), a reservation can have an admission from  *)
(* MinCount to the count, and the Job runs with parallelism set to the     *)
(* admission. A Pod can fail at any time (PodFail), and the Job controller *)
(* creates a new Pod. The Job does not count the failures (no              *)
(* backoffLimit). A user or                                                *)
(* a DynamicQuotaOrchestrator can change the nominal quota (QuotaValues,   *)
(* ChangeQuota); Kueue does not evict when the quota goes below the usage. *)
(* Out of scope: Job deletion,                                             *)
(* preemption policy (an eviction can happen at any time),                 *)
(* requeue backoff (a delay, so the interleavings cover it), terminating   *)
(* Pods (Kueue releases the quota when status.active is 0, and the Job     *)
(* controller does not count terminating Pods in status.active:            *)
(* Job.IsActive. KEP-10076, provisional at the ref, proposes to make this  *)
(* configurable).                                                          *)
(*                                                                         *)
(* Model limits (each one removes behaviors):                              *)
(*   - Succeeded Pods and the ReclaimablePods gate (Beta, on by default)   *)
(*     are in the model only with ReclaimablePods <- ReclaimablePodsOn     *)
(*     (the reclaim configurations). In the other configurations, all Pods *)
(*     of a Job complete in one step (JobComplete), and the quota stays    *)
(*     charged at the full count until Finished. The model has no failed   *)
(*     Pods that count, no Indexed Jobs, and no completions other than the *)
(*     count. The elastic Job and a Job with an external controller do not *)
(*     reclaim Pods.                                                       *)
(*   - After a Workload deletion, the Job keeps no Workload. In Kueue, the *)
(*     job reconciler creates a new Workload for the Job after its Pods    *)
(*     stop (JobReconciler.handleJobWithNoWorkload). The model does not.   *)
(*     A user cannot delete a finished Workload: its quota is free.        *)
(*   - The Job gets Complete in the step in which its last active Pod      *)
(*     ends. In Kubernetes, a suspended Job gets SuccessCriteriaMet first, *)
(*     and Complete only after its terminating Pods are gone. Then Kueue   *)
(*     can release the quota before the Job is Complete. This is part of   *)
(*     the terminating Pods scope above.                                   *)
(*                                                                         *)
(* Deadlock check: in Spec and FairSpec, every state has a successor:      *)
(* Deactivate(w) is enabled if active[w], else Reactivate(w). So TLC never *)
(* reports a deadlock for MCLifecycle.cfg and MCLifecycle.checks.cfg. Only *)
(* MCLifecycle.progress.cfg (ProgressSpec has no user actions) gets a      *)
(* useful deadlock check. The liveness properties check the waits.         *)
(*                                                                         *)
(* Kueue ref: kubernetes-sigs/kueue                                        *)
(*   e79c27d20973ccf21853e6f220e5789a8e42dab4 (main, 2026-12-23).          *)
(* Feature gates: the defaults of that ref. ReclaimablePods is on, but     *)
(* only the reclaim configurations reach it (see the model limits).        *)
(* Wiki (background; the code is the truth):                               *)
(*   https://github.com/reruno/kueue-llm-wiki/blob/main/wiki/              *)
(*   workload-lifecycle.md                                                 *)
(*                                                                         *)
(* Comments:                                                               *)
(*   - This spec is the contract, so it has no links to the code. The      *)
(*     Controllers spec has them (see docs/annotations.md).                *)
(*   - "Origin:" tells where a property comes from: upstream intent,       *)
(*     observed behavior, or a model assumption.                           *)
(*                                                                         *)
(* How to read this module:                                                *)
(*   - A VARIABLE is a fact that Kueue or Kubernetes tracks.               *)
(*   - An action is a possible next event.                                 *)
(*   - An invariant is a rule that must hold in every reachable state.     *)
(*   - A counterexample is a sequence of events that breaks a rule.        *)
(***************************************************************************)
EXTENDS Naturals, FiniteSets, Sequences, KueueUtils

CONSTANTS
    Workloads,       \* The Workloads. Each one belongs to its own Job, except
                     \* the slots of an elastic Job (ElasticSlices).
    Quota,           \* The nominal quota of the ClusterQueue at the start,
                     \* in Pods. The quota can change later (QuotaValues,
                     \* nominalQuota).
    MaxCount,        \* The largest Pod count of one Workload.
    AdmissionChecks, \* TRUE if the ClusterQueue has AdmissionChecks. Their
                     \* names are CheckNames. With CheckNames = {}, the
                     \* states of the checks are abstract (see CheckNames).
    WorkloadDeletion,\* TRUE if a user can delete a Workload object while
                     \* its Job stays.
    ElasticSlices    \* The elastic Jobs (the annotation
                     \* kueue.x-k8s.io/elastic-job) and their Workload slots
                     \* (WorkloadSlices): ElasticSlices[k] is the sequence of
                     \* the slots of the elastic Job k, in creation order.
                     \* The first slot of each Job exists at the start; Kueue
                     \* creates the other slots later (CreateSlice). <<>>: no
                     \* elastic Job. A .cfg file sets it with an override
                     \* (ElasticSlices <- NoElasticSlices), because a .cfg
                     \* file has no tuples.

ASSUME
    /\ Workloads # {}
    /\ Quota \in Nat \ {0}
    /\ MaxCount \in 1..Quota
    /\ AdmissionChecks \in BOOLEAN
    /\ WorkloadDeletion \in BOOLEAN
    /\ \A k \in DOMAIN ElasticSlices :
           /\ Len(ElasticSlices[k]) > 0
           /\ \A i \in DOMAIN ElasticSlices[k] : ElasticSlices[k][i] \in Workloads
    \* Each Workload is at most one slot of at most one elastic Job.
    /\ \A k, l \in DOMAIN ElasticSlices :
           \A i \in DOMAIN ElasticSlices[k], m \in DOMAIN ElasticSlices[l] :
               <<k, i>> # <<l, m>> => ElasticSlices[k][i] # ElasticSlices[l][m]

-----------------------------------------------------------------------------
(* The elastic Jobs and their slots                                        *)

\* The slots of all elastic Jobs.
Slices == UNION {Range(ElasticSlices[k]) : k \in DOMAIN ElasticSlices}

\* w is a slot of the elastic Job ElasticSlices[k].
SlotOf(w, k) == \E i \in DOMAIN ElasticSlices[k] : ElasticSlices[k][i] = w

\* w is a slot of an elastic Job.
IsSlice(w) == \E k \in DOMAIN ElasticSlices : SlotOf(w, k)

\* The Workloads that are not slots.
NonSlices == Workloads \ Slices

\* The sequence of the slots of the elastic Job of the slot w, and the
\* position of w in it: the creation order. These operators build no set
\* and no function: TLC evaluates them at each use in a spec that
\* instantiates the contract (Contract), and the elastic checks took about
\* 1.5 times longer with a function over all slots.
ChainOf(w) == ElasticSlices[CHOOSE k \in DOMAIN ElasticSlices : SlotOf(w, k)]
SliceIndex(w) == LET c == ChainOf(w) IN CHOOSE i \in DOMAIN c : c[i] = w

\* The Job of w. The first slot names the elastic Job.
JobOf(w) == IF IsSlice(w) THEN ChainOf(w)[1] ELSE w

\* The Jobs. Without an elastic Job, Jobs = Workloads.
Jobs == {JobOf(w) : w \in Workloads}

\* The elastic Jobs: the first slot of each one.
ElasticJobs == {ElasticSlices[k][1] : k \in DOMAIN ElasticSlices}

\* The Workloads of the Job j. j is a Job.
SlicesOf(j) == IF IsSlice(j) THEN Range(ChainOf(j)) ELSE {j}

\* The value of replFor for a Workload that replaces no slice.
NoSlice == "none"

\* The largest number in the finite set S of numbers; 0 if S is empty.
MaxOf(S) == IF S = {} THEN 0 ELSE CHOOSE m \in S : \A k \in S : k <= m

\* The states of an AdmissionCheck in the status of a Workload.
CheckStates == {"Pending", "Ready", "Retry", "Rejected"}

\* The names of the AdmissionChecks of the ClusterQueue whose states the
\* model tracks. By default, {}: the states are abstract, as before the
\* check states were in the contract. Then the Workload reconciler can
\* admit a reserved Workload at any time (the checks became Ready), an
\* eviction at any time stands for a Retry check, and a deactivation at
\* any time stands for a Rejected check. The feature specs that do not
\* track the states use this default. A configuration that tracks them
\* replaces this operator (CheckNames <- OneCheck, or
\* CheckNames <- [Lifecycle] OneCheck in a lower-level spec).
CheckNames == {}

\* The AdmissionChecks of the ClusterQueue whose states the model tracks.
Checks == IF AdmissionChecks THEN CheckNames ELSE {}

\* The model tracks the states of the AdmissionChecks.
TracksChecks == Checks # {}

\* The check states of a Workload after an eviction: every check is
\* Pending. For CheckNames = {}, the empty function.
PendingChecks == [c \in Checks |-> "Pending"]

\* The Jobs with an external controller: spec.managedBy of the Job is
\* kueue.x-k8s.io/multikueue (the Job webhook sets it when the
\* ClusterQueue has a MultiKueue AdmissionCheck). Kueue manages the
\* Workload of such a Job as for any Job, but no Pod of the Job runs in
\* this cluster. The Pods run in a worker cluster, and the MultiKueue
\* controller copies status.active and the terminal condition of the
\* remote Job to this Job (SyncJob). So running[j] is a late copy: it can
\* rise while the Job is suspended (PodMayStart), and the Job can
\* complete while running[j] is 0 (CanComplete). Each such Job is not a
\* slot of an elastic Job.
\* By default, {}: no Job has an external controller. The MultiKueue spec
\* replaces this operator for its manager Jobs
\* (ExternalJobs <- [Lifecycle] ManagerJobs).
ExternalJobs == {}

\* Jobs that can get a terminal condition with zero active Pods. For
\* example, Pod.Finished can report failure for an unretriable group
\* whose Pods failed before they ran. PodGroup enables this event.
JobsThatCanEndWithoutRunning == {}

\* Jobs whose owner object can disappear. PodGroup enables this event
\* for single Pods. It models the disappearance separately from the
\* Workload finish (OwnerNotFound).
DeletableJobs == {}

\* The gate ReclaimablePods (Beta, on by default): the job reconciler writes
\* the Pods of a running Job that succeeded and are not needed again
\* (status.reclaimablePods), and Kueue charges the quota without them. With
\* FALSE (the default here), all Pods of a Job complete in one step
\* (JobComplete), and the model has no succeeded Pods. A configuration
\* that checks the gate replaces this operator
\* (ReclaimablePods <- ReclaimablePodsOn, or
\* ReclaimablePods <- [Lifecycle] ReclaimablePodsOn in a lower-level spec).
ReclaimablePods == FALSE

\* The values of the nominal quota that a user or a DynamicQuotaOrchestrator
\* can set (ChangeQuota). By default, {Quota}: the quota does not change.
\* A configuration with quota changes replaces this operator
\* (QuotaValues <- QuotaOneToThree). The lower-level and feature specs
\* keep the quota constant (nominalQuota <- Quota).
QuotaValues == {Quota}

\* The nominal quota can change.
QuotaChanges == QuotaValues # {Quota}

VARIABLES
    \* The Workload object.
    count,      \* count[w]: spec.podSets[0].count.
    active,     \* active[w]: spec.active.
    reserved,   \* reserved[w]: QuotaReserved=True.
    admission,  \* admission[w]: the Pod count in status.admission; 0 if unset.
    admitted,   \* admitted[w]: Admitted=True.
    evicted,    \* evicted[w]: Evicted=True.
    finished,   \* finished[w]: Finished=True.
    deleting,   \* deleting[w]: metadata.deletionTimestamp is set. The
                \* finalizer kueue.x-k8s.io/resource-in-use keeps the
                \* object until the job reconciler removes it
                \* (ReleaseDeleted). Always FALSE if WorkloadDeletion is
                \* FALSE.
    created,    \* created[w]: the Workload object exists. Always TRUE for
                \* a Workload that is not a slot of an elastic Job. A
                \* slot that is not created has count 0 and the default
                \* values of the other fields.
    replFor,    \* replFor[w]: the annotation
                \* kueue.x-k8s.io/workload-slice-replacement-for: the slot
                \* that w replaces, or NoSlice.
    checks,     \* checks[w][c]: the state of the AdmissionCheck c in
                \* status.admissionChecks of w: "Pending", "Ready",
                \* "Retry" or "Rejected" (see Checks). "Pending" also
                \* stands for an entry that the Workload reconciler did
                \* not add yet: Kueue treats both as not Ready.
    reclaimable,\* reclaimable[w]: the count of the PodSet in
                \* status.reclaimablePods; 0 if the list is empty. Kueue
                \* does not charge the quota of these Pods.
    \* The Job object j (see Jobs) and its Pods.
    suspended,  \* suspended[j]: spec.suspend of the Job: the Job
                \* controller stops its Pods. See StopJob.
    running,    \* running[j]: the active Pods of the Job: created and not
                \* terminating. Here status.active is always equal to it.
                \* For an elastic Job, only the Pods without the
                \* scheduling gate count: a gated Pod does not run. For a
                \* Job with an external controller (ExternalJobs), it is
                \* status.active, the copy of the remote Job.
    jobDone,    \* jobDone[j]: the Job has a terminal condition.
    parallelism,\* parallelism[j]: spec.parallelism of the Job. For a Job
                \* that is not elastic, it is always the count of its
                \* Workload.
    succeeded,  \* succeeded[j]: status.succeeded of the Job: its Pods that
                \* succeeded. The Job controller does not run them again.
                \* Always 0 without ReclaimablePods.
    \* The ClusterQueue.
    nominalQuota \* The nominal quota of the ClusterQueue now, in Pods:
                 \* spec.resourceGroups, or status.effectiveQuotas when a
                 \* DynamicQuotaOrchestrator writes it (gate
                 \* DynamicQuotaOrchestration). Always Quota without quota
                 \* changes (QuotaValues).

wlVars  == <<count, active, reserved, admission, admitted, evicted, finished,
            deleting, created, replFor, checks, reclaimable>>
jobVars == <<suspended, running, jobDone, parallelism, succeeded>>
vars    == <<wlVars, jobVars, nominalQuota>>

-----------------------------------------------------------------------------
(* Derived facts                                                           *)

\* The quota of w counts in the ClusterQueue. This is the contract: the
\* quota stays charged from the reservation until the release after an
\* eviction, or until Finished.
\* The scheduler cache holds the Workloads with a reservation and drops a
\* finished Workload.
\* Known difference: the event handler (WorkloadReconciler.handleUpdate)
\* also drops an inactive Workload at once, before its Job stops. The
\* Controllers spec models it: open finding deactivation-frees-cache.
Charged(w) == reserved[w] /\ ~finished[w]

\* The count of w without its reclaimable Pods
\* (workload.PodSetsCountsAfterReclaim). The scheduler requests quota for
\* this count.
CountAfterReclaim(w) == count[w] - Min(reclaimable[w], count[w])

\* The quota that w uses. For a slot of an elastic Job, it is the
\* admitted count, capped at the current count: a scale-down in place
\* lowers the charge at once (workload.totalRequestsFromAdmission). For
\* another Workload, it is the admission, capped at the count without the
\* reclaimable Pods: a Pod that succeeded gives back its quota while the
\* Job runs (ReclaimablePods).
Charge(w) ==
    IF ~Charged(w) THEN 0
    ELSE IF IsSlice(w) THEN Min(admission[w], count[w])
    ELSE Min(admission[w], CountAfterReclaim(w))

\* The quota that the Job j uses. The scheduler cache charges only the
\* covering slot of an elastic Job, not the sum: the Pods belong to the
\* Job, and the covering slot counts them all. The cache tracks the slots
\* by the chain of their Job (the owner UID and the slice name), so it
\* adds the charge of each elastic Job.
JobCharge(j) ==
    IF IsSlice(j) THEN MaxOf({Charge(w) : w \in SlicesOf(j)}) ELSE Charge(j)

\* The charge of the Job of w without w: after w is finished.
JobChargeWithout(w) ==
    MaxOf({Charge(v) : v \in SlicesOf(JobOf(w)) \ {w}})

\* The admitted Pod count that the slot v keeps from the slot r that it
\* replaces, after a scale-down of v while v waited for its reservation:
\* r is finished (or in the set X of slots to count as finished), r was
\* admitted, and the count of v is below the admission of r. Kueue
\* finishes r after the reservation of v, and the extra Pods of the Job
\* run until the Job controller deletes them, as after a scale-down in
\* place. Else 0.
\* r can be evicted: an admitted replacement takes over the Pods of an
\* evicted slot, and Kueue finishes that slot without a stop of the Job
\* (PR #15661).
KeptAdmission(v, X) ==
    LET r == replFor[v] IN
    IF /\ r # NoSlice /\ (finished[r] \/ r \in X)
       /\ admitted[r] /\ count[v] < admission[r]
    THEN admission[r] ELSE 0

\* The admitted Pod count of w while its quota is charged, with the slots
\* of X counted as finished: the count in status.admission, or the count
\* that w keeps from the slot that it replaces (KeptAdmission). For a slot
\* of an elastic Job, it can be above the charge after a scale-down. For
\* another Workload, it can be above the charge after Pods succeed.
AdmittedCountWithFinished(w, X) ==
    IF Charged(w) THEN Max(admission[w], KeptAdmission(w, X)) ELSE 0

\* The admitted Pod count of w while its quota is charged.
AdmittedCount(w) == AdmittedCountWithFinished(w, {})

\* The admitted Pod count of the Job j: the largest one of its Workloads.
\* It bounds the running Pods of the Job (RunOnlyWithinAdmission).
JobAdmittedCount(j) ==
    IF IsSlice(j) THEN MaxOf({AdmittedCount(w) : w \in SlicesOf(j)}) ELSE AdmittedCount(j)

\* The admitted Pod count of the Job of w without w: after w is finished.
JobAdmittedCountWithout(w) ==
    MaxOf({AdmittedCountWithFinished(v, {w}) : v \in SlicesOf(JobOf(w)) \ {w}})

\* The quota of the Job j that a scale-down freed while its Pods can
\* still run: the admitted count above the charge. It is 0 for a Job
\* that is not elastic: the reclaimable Pods of such a Job do not run.
ScaleDownFreed(j) == IF IsSlice(j) THEN JobAdmittedCount(j) - JobCharge(j) ELSE 0

\* The quota that the ClusterQueue uses, derived from the reservations:
\* the Workloads that are not slots, plus the charge of each elastic Job.
Usage == SumOver([w \in Workloads |-> Charge(w)], NonSlices)
         + SumOver([j \in ElasticJobs |-> JobCharge(j)], ElasticJobs)

\* The Pods that run, over all Jobs.
RunningPods == SumOver(running, Jobs)

\* w waits in the queue for a reservation.
Pending(w) == ~reserved[w] /\ ~finished[w]

\* The free quota covers a reservation of n Pods for w: the usage after the
\* reservation is at most the current nominal quota. For a slot of an
\* elastic Job, the reservation replaces the charge of its Job only if it
\* is larger.
Fits(w, n) ==
    LET jc == JobCharge(JobOf(w))
    IN  Usage - jc + Max(jc, Min(n, count[w])) <= nominalQuota

\* The smallest Pod count that the scheduler can admit for w, a Workload
\* that is not a slot: spec.podSets[0].minCount with the gate
\* PartialAdmission (Beta, on by default). Without a minCount, it is the
\* count, and the scheduler admits only the full count. A configuration
\* with partial admission replaces this operator: MCLifecycle.partial.cfg,
\* and the configurations of the Scheduler spec
\* (MinCount <- [Lifecycle] ...).
MinCount(w) == count[w]

\* The Pod counts that the scheduler can reserve for w. For a slot of the
\* elastic Job, any count: the scheduler reserves the count of its copy,
\* and the job reconciler can change the count after the copy. For another
\* Workload, the count without the reclaimable Pods or, with partial
\* admission, a smaller count down to MinCount(w). A larger count, up to
\* the count, is also possible: the scheduler requests the count of its
\* copy, and the job reconciler can write more reclaimable Pods after the
\* copy. The charge is then the count without the reclaimable Pods
\* (Charge).
ReserveCounts(w) ==
    IF IsSlice(w) THEN 1..MaxCount
    ELSE Min(MinCount(w), CountAfterReclaim(w))..count[w]

\* The granted Pod count of the elastic Job j: the admitted count, capped
\* at the current count, of the latest slot that is Admitted, not
\* finished and not evicted; 0 if there is none. Kueue removes the gate
\* of a Pod only up to this count.
GrantedSlices(j) == {w \in SlicesOf(j) : admitted[w] /\ ~finished[w] /\ ~evicted[w]}
Granted(j) ==
    IF GrantedSlices(j) = {} THEN 0
    ELSE LET a == CHOOSE w \in GrantedSlices(j) :
                      \A v \in GrantedSlices(j) : SliceIndex(v) <= SliceIndex(w)
         IN  Min(admission[a], count[a])

\* The Job controller and Kueue run Pods of the Job j up to this count.
\* The Job controller does not run a Pod again after it succeeded: it runs
\* at most the completions (the count) less the succeeded Pods.
PodLimit(j) ==
    IF IsSlice(j) THEN Granted(j) ELSE Min(parallelism[j], count[j] - succeeded[j])

\* The Job j can get one more active Pod: the Job is not suspended. For a
\* Job with an external controller, running[j] is the copy of
\* status.active of the remote Job, so it can also rise while the Job is
\* suspended, up to the admitted count. The worker can start the remote
\* Job of a reservation that is not admitted yet, and a stopped remote Job
\* keeps its Pods until they stop. The copy needs a charged quota
\* (the admitted count is 0 without a charge).
\* Origin: upstream intent: determineStatusUpdate copies the status when
\* the manager Job and the remote Job are both suspended ("This is needed
\* to await for updating the status.active field when the remote Job is
\* evicted", PR #8151), and the MultiKueue controller calls SyncJob only
\* for a manager Workload with a quota reservation (reconcileGroup, branch
\* 2 deletes the remote objects of a Workload without one).
PodMayStart(j) ==
    \/ ~suspended[j]
    \/ j \in ExternalJobs /\ running[j] < JobAdmittedCount(j)

\* The Job j can get a terminal condition: Pods ran. The model does not
\* count the succeeded Pods, so running[j] > 0 stands for "Pods ran" (see
\* the model limits in the header). For a Job with an external controller,
\* the Pods ran in another cluster, and the copy of the terminal condition
\* can come before any copy of a running Pod, while the quota is charged.
\* Origin: upstream intent: determineStatusUpdate copies the status of a
\* finished remote Job also to a suspended manager Job ("Without this, the
\* local Job could get stuck in the suspended state"). The MultiKueue
\* controller calls SyncJob only for a manager Workload with a quota
\* reservation (see PodMayStart).
CanComplete(j) ==
    \/ running[j] > 0
    \/ j \in ExternalJobs /\ Charged(j)

\* A step that ends the charge of the Workload w without a release after
\* an eviction (FailToStart, UnreserveOnQueueStop) needs a Job without
\* active Pods. For a Workload that is not a slot and is not admitted,
\* this is always true, except for a Job with an external controller:
\* its copy of status.active can be above 0 before the admission
\* (PodMayStart). Then the step waits until the copy is 0, as the release
\* does (CanRelease).
\* Origin: model requirement, so that RunOnlyWithinAdmission holds for a
\* Job with an external controller. MultiKueue does not model the queue
\* stop and FailToStart (MultiKueue model limit 5), so its refinement does
\* not check this rule against the code yet.
ExternalDrained(w) == w \in ExternalJobs => running[w] = 0

\* The scheduler considers only active Workloads.
\* The queue manager holds only active Workloads.
\* Regression: issue #6711, inactive Workloads were admitted.
\* A deleted Workload is not in the queue (workload.IsAdmissible), but an
\* admission patch in flight can still reserve quota for it. The contract
\* allows this: the job reconciler then removes the finalizer, and the
\* quota is free (ReleaseDeleted).
Schedulable(w) == active[w] /\ created[w]

\* The job reconciler unsuspends the Job only for an admitted Workload that
\* is not evicted and not deleted.
CanStart(w) == admitted[w] /\ ~evicted[w] /\ ~deleting[w]

\* The job reconciler releases the quota of an evicted Workload only after
\* the Job is stopped and has no active Pods.
CanRelease(w) == suspended[JobOf(w)] /\ running[JobOf(w)] = 0

\* The job reconciler removes the finalizer of a deleted Workload only after
\* the Job is stopped (or done) and has no active Pods. Then the object is
\* gone, and its quota is free.
\* Known difference: Kueue does not wait for the Pods. It removes the
\* finalizer right after stopJob (JobReconciler.reconcileDeletedWorkload).
\* The Controllers spec models it: open finding workload-deletion.
CanRemove(w) ==
    LET j == JobOf(w) IN (suspended[j] \/ jobDone[j]) /\ running[j] = 0

\* The Workload reconciler sets Admitted only for an active Workload.
\* Reconcile sends an inactive Workload to reconcileInactive first. That
\* step evicts the Workload, and syncAdmittedCondition skips an evicted
\* Workload.
CanAdmit(w) == active[w]

\* All checks in the check states ck are Ready.
ChecksReadyIn(ck) == \A c \in Checks : ck[c] = "Ready"

\* All AdmissionChecks of w are Ready. With CheckNames = {}, this is TRUE:
\* the abstract checks can become Ready at any time.
AllChecksReady(w) == ChecksReadyIn(checks[w])

\* w has a check in the state Retry, or in the state Rejected.
HasRetry(w)    == \E c \in Checks : checks[w][c] = "Retry"
HasRejected(w) == \E c \in Checks : checks[w][c] = "Rejected"

\* The Workload reconciler sets Admitted only if all checks of w are
\* Ready (SyncAdmittedCondition).
ChecksAllowAdmit(w) == AllChecksReady(w)

\* The reservation write sets Admitted only if the ClusterQueue has no
\* AdmissionChecks, or if the model tracks the check states and all
\* checks of w are Ready (the scheduler calls HasAllRequiredChecks, then
\* SyncAdmittedCondition). With the abstract checks, the checks of a
\* pending Workload are not all Ready.
ReserveAdmitsWhen(ready) == IF ~AdmissionChecks THEN TRUE ELSE TracksChecks /\ ready

ReserveAdmits(w) == ReserveAdmitsWhen(ChecksAllowAdmit(w))

\* ReserveAdmits for a write from a copy with the check states ck. The
\* Controllers spec uses it: the scheduler writes the reservation from the
\* copy that it popped.
ReserveAdmitsWith(ck) == ReserveAdmitsWhen(ChecksReadyIn(ck))

\* The check states of w after an eviction: the eviction write sets all
\* checks to Pending (ResetChecksOnEviction). So a new eviction for a
\* Retry check needs a new write of the check controller.
ChecksAfterEviction(w) == PendingChecks

\* The Workload reconciler evicts w for a Retry check only if w is active
\* and has no Rejected check: Rejected wins, and an inactive Workload
\* gets EvictInactive first.
RetryEvicts(w) == active[w] /\ HasRetry(w) /\ ~HasRejected(w)

\* The Workload reconciler deactivates w for a Rejected check only if w
\* has a reservation or is evicted, and is not finished.
RejectDeactivates(w) == HasRejected(w) /\ (reserved[w] \/ evicted[w]) /\ ~finished[w]

\* No other slot of an elastic Job is evicted and keeps its reservation,
\* except the slot that w replaces.
SliceMayStart(w) ==
    \A v \in SlicesOf(JobOf(w)) \ {w} :
        evicted[v] /\ reserved[v] /\ ~finished[v] => replFor[w] = v

\* The job reconciler examines a done Job first, and only finishes its
\* Workload (MarkFinished). It does no other step for a done Job.
JobNotDone(w) == ~jobDone[JobOf(w)]

\* Kueue changes the count of the slot w in place only if w has no
\* reservation, or for a scale-down. A scale-down lowers the charge at
\* once, before the Job controller deletes the extra Pods (KEP-77, Story
\* 1). For a scale-up of a slot with a reservation, Kueue creates a new
\* slot (CreateSlice).
CanResize(w) == ~reserved[w] \/ parallelism[JobOf(w)] < count[w]

\* Kueue finishes the slot w, because another slot took over, only if the
\* running Pods of the Job stay within the admitted count of the other
\* slots (with KeptAdmission after a scale-down of a pending replacement
\* of w), and a running Job keeps a slot with a charge that is admitted
\* or evicted.
CanRetire(w) ==
    LET j == JobOf(w)
    IN  /\ running[j] <= JobAdmittedCountWithout(w)
        /\ ~suspended[j] /\ ~jobDone[j] =>
               \E v \in SlicesOf(j) \ {w} : Charged(v) /\ (admitted[v] \/ evicted[v])

\* Kueue removes the reservation of the slot w that is not admitted
\* (UnreserveOnQueueStop) only if the other slots still cover the Job, as
\* for a finish (CanRetire): the Job of a slot that is not admitted can
\* run with the Pods of an older slot that Kueue finished after the
\* reservation of w. A Workload that is not a slot and is not admitted has
\* no running Job, but the Job of an external controller can have a copy
\* of status.active above 0 (ExternalDrained).
CanUnreserve(w) == (IsSlice(w) => CanRetire(w)) /\ ExternalDrained(w)

-----------------------------------------------------------------------------
(* Initial state: the job reconciler created a Workload for each suspended *)
(* Job. The webhook creates the Job suspended.                             *)

\* The Workloads that exist at the start: all except the later slots of
\* each elastic Job.
CreatedAtStart(w) == ~IsSlice(w) \/ SliceIndex(w) = 1

\* The counts at the start: 0 for a slot that does not exist yet.
InitCounts ==
    {f \in [Workloads -> 0..MaxCount] : \A w \in Workloads : f[w] = 0 <=> ~CreatedAtStart(w)}

Init ==
    /\ count     \in InitCounts
    /\ active    = [w \in Workloads |-> TRUE]
    /\ reserved  = [w \in Workloads |-> FALSE]
    /\ admission = [w \in Workloads |-> 0]
    /\ admitted  = [w \in Workloads |-> FALSE]
    /\ evicted   = [w \in Workloads |-> FALSE]
    /\ finished  = [w \in Workloads |-> FALSE]
    /\ deleting  = [w \in Workloads |-> FALSE]
    /\ created   = [w \in Workloads |-> CreatedAtStart(w)]
    /\ replFor   = [w \in Workloads |-> NoSlice]
    /\ checks    = [w \in Workloads |-> PendingChecks]
    /\ suspended = [j \in Jobs |-> TRUE]
    /\ running   = [j \in Jobs |-> 0]
    /\ jobDone   = [j \in Jobs |-> FALSE]
    /\ parallelism = [j \in Jobs |-> count[j]]
    /\ reclaimable = [w \in Workloads |-> 0]
    /\ succeeded = [j \in Jobs |-> 0]
    /\ nominalQuota = Quota

-----------------------------------------------------------------------------
(* The status writes of a reservation and of a release. They are parts of  *)
(* actions: they write some fields, and the action keeps the others.       *)

\* The status write of a quota reservation of n Pods: QuotaReserved, the
\* admission and Admitted if ReserveAdmits(w): the ClusterQueue has no
\* AdmissionChecks, or all tracked checks of w are Ready. It clears
\* Evicted. The check states do not change. SetReservationAs is the same
\* write with the Admitted value a.
SetReservationFlags(w, value, reservations, admissions, evictions) ==
    /\ reservations' = [reservations EXCEPT ![w] = TRUE]
    /\ admissions'   = [admissions   EXCEPT ![w] = value]
    /\ evictions'    = [evictions    EXCEPT ![w] = FALSE]

SetReservationAs(w, n, a) ==
    /\ SetReservationFlags(w, a, reserved, admitted, evicted)
    /\ admission' = [admission EXCEPT ![w] = n]

SetReservation(w, n) == SetReservationAs(w, n, ReserveAdmits(w))

\* The status write of a release: no reservation, no admission, and not
\* Admitted.
ClearReservationFlags(w, reservations, admissions) ==
    /\ reservations' = [reservations EXCEPT ![w] = FALSE]
    /\ admissions'   = [admissions   EXCEPT ![w] = FALSE]

ClearReservation(w) ==
    /\ ClearReservationFlags(w, reserved, admitted)
    /\ admission' = [admission EXCEPT ![w] = 0]

HasUnadmittedReservation(r, a, f) == r /\ ~a /\ ~f

CanSetAdmitted(r, a, e, f) == HasUnadmittedReservation(r, a, f) /\ ~e

SetAdmitted(w, condition) == condition' = [condition EXCEPT ![w] = TRUE]

SetFinished(w, condition) == condition' = [condition EXCEPT ![w] = TRUE]

-----------------------------------------------------------------------------
(* Actions of the Kueue scheduler                                          *)

\* The scheduler reserves quota for w. It writes the reservation in one
\* status patch (SetReservation).
Reserve(w) ==
    /\ Pending(w)
    /\ Schedulable(w)
    /\ \E n \in ReserveCounts(w) :
           /\ Fits(w, n)
           /\ SetReservation(w, n)
    /\ UNCHANGED <<count, active, finished, deleting, created, replFor, reclaimable,
                   checks, jobVars, nominalQuota>>

-----------------------------------------------------------------------------
(* Actions of the Workload reconciler and of the evictors                  *)

\* All AdmissionChecks of w are Ready. The Workload reconciler sets
\* Admitted. With CheckNames = {}, the states are abstract: a check can
\* become Ready at any time, an eviction at any time stands for Retry, and
\* a deactivation at any time stands for Rejected.
AdmitAfterChecks(w) ==
    /\ AdmissionChecks
    /\ CanAdmit(w)
    /\ ChecksAllowAdmit(w)
    /\ CanSetAdmitted(reserved[w], admitted[w], evicted[w], finished[w])
    /\ SetAdmitted(w, admitted)
    /\ UNCHANGED <<count, active, reserved, admission, evicted, finished,
                   deleting, created, replFor, reclaimable, checks, jobVars, nominalQuota>>

EvictionStatus(w) ==
    /\ evicted' = [evicted EXCEPT ![w] = TRUE]
    /\ checks'  = [checks  EXCEPT ![w] = ChecksAfterEviction(w)]

\* A component evicts a reserved w for any reason: preemption, PodsReady
\* timeout, a Retry check, or a stopped queue with HoldAndDrain (only for
\* an admitted w; UnreserveOnQueueStop is the step for a w that is not
\* admitted). Evicted=True, the checks go
\* back to Pending (ChecksAfterEviction), the quota stays reserved.
\* Admitted does not change: it becomes False only in the release write
\* (ReleaseAfterEviction). The preemption policy is not modeled, so an
\* eviction can happen at any time.
\* Here the evictor sees the current reservation. In Kueue, the preemptor
\* selects its targets from the scheduler cache snapshot, not from the API
\* server, and it evicts the cache copy. The Controllers spec models the
\* difference (Preempt).
Evict(w) ==
    /\ reserved[w] /\ ~evicted[w] /\ ~finished[w]
    /\ EvictionStatus(w)
    /\ UNCHANGED <<count, active, reserved, admission, admitted, finished,
                   deleting, created, replFor, reclaimable, jobVars, nominalQuota>>

\* The Workload reconciler evicts an inactive Workload that is not
\* evicted. It does not examine the reservation: it also sets Evicted on
\* an inactive Workload without a reservation (workload.Evict writes the
\* condition also without status.admission). The eviction sets the
\* checks to Pending, as Evict does.
EvictInactive(w) ==
    /\ ~active[w] /\ ~evicted[w] /\ ~finished[w]
    /\ EvictionStatus(w)
    /\ UNCHANGED <<count, active, reserved, admission, admitted, finished,
                   deleting, created, replFor, reclaimable, jobVars, nominalQuota>>

\* The Workload reconciler sets the checks of an inactive Workload that is
\* already evicted to Pending. It does this when it removes
\* DeactivationTarget (the contract does not track it), so that a
\* Rejected check does not deactivate the Workload again after a
\* reactivation. The contract allows it at any time for such a Workload.
ResetChecksOfInactive(w) ==
    /\ ~active[w] /\ evicted[w] /\ ~finished[w]
    /\ checks[w] # PendingChecks
    /\ checks' = [checks EXCEPT ![w] = PendingChecks]
    /\ UNCHANGED <<count, active, reserved, admission, admitted, evicted,
                   finished, deleting, created, replFor, reclaimable, jobVars,
                   nominalQuota>>


\* The Workload reconciler removes the reservation of a w that is not
\* admitted, because its LocalQueue or ClusterQueue is stopped,
\* terminating or missing. It does not set Evicted, and it does not wait
\* for the Job to stop: the Job of a w that is not admitted does not run.
\* Kueue does not examine Evicted here, so an evicted w gets the same
\* step, and Evicted stays True until the next reservation. The queue
\* state is not modeled, so the step can happen at any time, as Evict
\* can. For a slot of an elastic Job, see CanUnreserve.
UnreserveOnQueueStop(w) ==
    /\ HasUnadmittedReservation(reserved[w], admitted[w], finished[w])
    /\ CanUnreserve(w)
    /\ ClearReservation(w)
    /\ UNCHANGED <<count, active, evicted, finished, deleting, created,
                   replFor, reclaimable, checks, jobVars, nominalQuota>>

\* A user, or Kueue for a DeactivationTarget, sets spec.active=false. A
\* user can also do it for a finished Workload. Then Kueue does nothing,
\* because reconcileFinished returns first.
Deactivate(w) ==
    /\ active[w] /\ created[w]
    /\ active' = [active EXCEPT ![w] = FALSE]
    /\ UNCHANGED <<count, reserved, admission, admitted, evicted, finished,
                   deleting, created, replFor, reclaimable, checks, jobVars, nominalQuota>>

\* A user sets spec.active=true again, also for a finished Workload.
Reactivate(w) ==
    /\ ~active[w] /\ created[w]
    /\ active' = [active EXCEPT ![w] = TRUE]
    /\ UNCHANGED <<count, reserved, admission, admitted, evicted, finished,
                   deleting, created, replFor, reclaimable, checks, jobVars, nominalQuota>>

-----------------------------------------------------------------------------
(* The AdmissionCheck states                                               *)

\* The controller of the AdmissionCheck c sets the state s of c in the
\* status of w. A check controller acts only on a Workload with a quota
\* reservation that is not finished (the ProvisioningRequest controller
\* also skips an evicted Workload; a generic controller can still write
\* while the eviction is in progress). Its write is strict: it applies to
\* the current object.
SetCheckState(w, c, s) ==
    /\ c \in Checks /\ s \in CheckStates \ {checks[w][c]}
    /\ reserved[w] /\ ~finished[w]
    /\ checks' = [checks EXCEPT ![w][c] = s]
    /\ UNCHANGED <<count, active, reserved, admission, admitted, evicted,
                   finished, deleting, created, replFor, reclaimable, jobVars,
                   nominalQuota>>

\* A check of w becomes Ready: the step of SetCheckState without a
\* disruption.
CheckReady(w) == \E c \in Checks : SetCheckState(w, c, "Ready")

\* The Workload reconciler evicts w with the reason AdmissionCheck,
\* because a check of w is in the state Retry (RetryEvicts). The eviction
\* sets the checks to Pending (Evict).
EvictOnRetry(w) == RetryEvicts(w) /\ Evict(w)

\* A check controller set Retry after the eviction of w already set the
\* checks to Pending, and the job reconciler released the quota. The
\* Workload reconciler sets the checks to Pending again, before it
\* requeues w. The requeue backoff is not modeled, so the step can happen
\* at any time.
ResetRetryChecks(w) ==
    /\ RetryEvicts(w)
    /\ ~reserved[w] /\ evicted[w] /\ ~finished[w]
    /\ checks' = [checks EXCEPT ![w] = PendingChecks]
    /\ UNCHANGED <<count, active, reserved, admission, admitted, evicted,
                   finished, deleting, created, replFor, reclaimable, jobVars,
                   nominalQuota>>

\* The Workload reconciler deactivates w, because a check of w is in the
\* state Rejected (RejectDeactivates). In Kueue, it first sets
\* DeactivationTarget (reason AdmissionCheck), and then spec.active=false
\* in a second write. The contract does not track DeactivationTarget, so
\* this is one step. Then EvictInactive evicts w.
DeactivateOnReject(w) == RejectDeactivates(w) /\ Deactivate(w)

-----------------------------------------------------------------------------
(* Actions of the job reconciler                                           *)

\* The job reconciler tries to start the suspended Job of an admitted
\* Workload. The start succeeds (StartJob) or fails for good
\* (FailToStart). For an elastic Job, it first finishes the eviction of
\* each other slot that is evicted and has a reservation, except the slot
\* that w replaces (SliceMayStart).
TriesToStart(w) ==
    /\ suspended[JobOf(w)] /\ ~finished[w] /\ JobNotDone(w)
    /\ CanStart(w)
    /\ IsSlice(w) => SliceMayStart(w)

\* spec.parallelism of the Job of w, a Workload that is not a slot, after
\* the start: the admitted count if the Job requests partial admission
\* (a minCount below the count), else the count. The admitted count is
\* below the count also without partial admission, when Pods succeeded
\* before the reservation (ReclaimablePods): then the Job controller runs
\* only the Pods that did not succeed.
StartParallelism(w) == IF MinCount(w) < count[w] THEN admission[w] ELSE count[w]

\* The job reconciler unsuspends the Job of an admitted Workload. For a
\* Job that is not elastic, it also sets spec.parallelism
\* (StartParallelism, Job.RunWithPodSetsInfo).
StartJob(w) ==
    /\ TriesToStart(w)
    /\ suspended' = [suspended EXCEPT ![JobOf(w)] = FALSE]
    /\ parallelism' = [parallelism EXCEPT ![JobOf(w)] =
                          IF IsSlice(w) THEN @ ELSE StartParallelism(w)]
    /\ UNCHANGED <<wlVars, running, jobDone, succeeded, nominalQuota>>

\* The Job cannot start because of a permanent error: a conflict in
\* podset.Merge, or the API server rejects the Job as Invalid. The job
\* reconciler sets Finished (reason FailedToStart) on the admitted
\* Workload. The Job stays suspended and gets no terminal condition. The
\* cache drops the finished Workload, so its quota is free. For a slot of
\* an elastic Job, the running Pods of the Job stay within the admitted
\* count of its other slots. For a Job with an external controller, see
\* ExternalDrained.
FailToStart(w) ==
    /\ TriesToStart(w)
    /\ IsSlice(w) => running[JobOf(w)] <= JobAdmittedCountWithout(w)
    /\ ExternalDrained(w)
    /\ SetFinished(w, finished)
    /\ UNCHANGED <<count, active, reserved, admission, admitted, evicted,
                   deleting, created, replFor, reclaimable, checks, jobVars, nominalQuota>>

\* The job reconciler stops the Job of an evicted, not admitted, or deleted
\* Workload. It does not stop an elastic Job for a slot that is not
\* admitted: the scheduling gate holds the new Pods
\* (reconcileNotAdmittedJob).
\* For batch/v1, Job.Stop does three API writes: (1) spec.suspend=true
\* and the stopping annotation, (2) status.startTime=nil, (3) restore the
\* PodSet info and remove the annotation. This step is write 1: the Job
\* controller then creates no Pod and deletes the Pods (PodStop). Write 3
\* also restores spec.parallelism of a Job that is not elastic to the
\* count (Job.RestorePodSetsInfo). It differs only after a partial
\* admission, and this step does it too. Write 2 changes only a field that
\* the model does not track. Kueue sees the Job as suspended
\* (Job.IsSuspended) only after write 3, and it starts the Job, releases
\* the quota or removes the finalizer only after that. On Kubernetes 1.36
\* and later, the API server rejects write 3 while status.active > 0, so
\* the Pods stop between write 1 and write 3. The contract does not track
\* write 3: it allows these steps of Kueue already after write 1, which is
\* more than Kueue does. Controllers models write 3 (StopWaitsForPods).
\* Controllers has no partial admission, so there the restore of
\* spec.parallelism changes nothing.
StopJob(w) ==
    /\ ~suspended[JobOf(w)] /\ JobNotDone(w) /\ ~finished[w]
    /\ evicted[w] \/ (~IsSlice(w) /\ ~admitted[w]) \/ deleting[w]
    /\ suspended' = [suspended EXCEPT ![JobOf(w)] = TRUE]
    /\ parallelism' = [parallelism EXCEPT ![JobOf(w)] =
                          IF IsSlice(w) THEN @ ELSE count[w]]
    /\ UNCHANGED <<wlVars, running, jobDone, succeeded, nominalQuota>>

\* The job reconciler releases the quota of an evicted Workload after the
\* Job stops. The Workload goes back to the queue. Evicted stays True until
\* the next reservation. The Requeued condition is not modeled: it only
\* delays the next reservation.
ReleaseAfterEviction(w) ==
    /\ evicted[w] /\ reserved[w] /\ ~finished[w] /\ JobNotDone(w)
    /\ CanRelease(w)
    /\ ClearReservation(w)
    /\ UNCHANGED <<count, active, evicted, finished, deleting, created,
                   replFor, reclaimable, checks,
                   jobVars, nominalQuota>>

\* The job reconciler sets Finished on the Workload of a done Job. The
\* conditions QuotaReserved and Admitted stay. The cache drops the
\* Workload, so its quota is free. FailToStart is the other path to
\* Finished.
MarkFinished(w) ==
    /\ jobDone[JobOf(w)] /\ created[w] /\ ~finished[w]
    /\ SetFinished(w, finished)
    /\ UNCHANGED <<count, active, reserved, admission, admitted, evicted,
                   deleting, created, replFor, reclaimable, checks, jobVars, nominalQuota>>

\* A user deletes the Workload. The finalizer keeps the object, so the API
\* server only sets deletionTimestamp. The Job stays.
DeleteWorkload(w) ==
    /\ WorkloadDeletion
    /\ created[w] /\ ~deleting[w] /\ ~finished[w]
    /\ deleting' = [deleting EXCEPT ![w] = TRUE]
    /\ UNCHANGED <<count, active, reserved, admission, admitted, evicted,
                   finished, created, replFor, reclaimable, checks, jobVars, nominalQuota>>

\* The job reconciler removes the finalizer of a deleted Workload with a
\* reservation, and the API server removes the object. The quota is free.
\* Here the object stays without a reservation. The Controllers spec also
\* marks it as gone.
ReleaseDeleted(w) ==
    /\ deleting[w] /\ reserved[w] /\ ~finished[w]
    /\ CanRemove(w)
    /\ ClearReservation(w)
    /\ UNCHANGED <<count, active, evicted, finished, deleting, created,
                   replFor, reclaimable, checks,
                   jobVars, nominalQuota>>

\* The reclaimable count that the job reconciler computes for the Job of
\* w, a Workload that is not a slot: the Pods that succeeded, beyond the
\* Pods that the remaining completions still need. c is the PodSet count of
\* the Job (min(parallelism, completions)), and the completions are the
\* count. The count limits the result.
ReclaimTarget(w) ==
    LET c   == Min(parallelism[w], count[w])
        s   == succeeded[w]
        rem == Max(count[w] - s, 0)
    IN  IF c > 1 /\ s > 0 /\ rem < c THEN Min(c - rem, count[w]) ELSE 0

\* The Workload webhook allows the new reclaimable count r of w: the count
\* does not go down, except to 0 for a Workload without a reservation.
ReclaimWriteAllowed(w, r) == r >= reclaimable[w] \/ (~reserved[w] /\ r = 0)

\* The job reconciler writes the reclaimable count of the Job in the status
\* of its Workload, in a separate write. It skips a finished or deleted
\* Workload and a done Job (it examines them first), and an evicted
\* Workload with a reservation (the webhook would reject a lower count,
\* and the eviction would not finish).
UpdateReclaimable(w) ==
    /\ ReclaimablePods /\ ~IsSlice(w)
    /\ ~finished[w] /\ ~deleting[w] /\ JobNotDone(w)
    /\ ~(evicted[w] /\ reserved[w])
    /\ ReclaimTarget(w) # reclaimable[w]
    /\ ReclaimWriteAllowed(w, ReclaimTarget(w))
    /\ reclaimable' = [reclaimable EXCEPT ![w] = ReclaimTarget(w)]
    /\ UNCHANGED <<count, active, reserved, admission, admitted, evicted, finished,
                   deleting, created, replFor, checks, jobVars, nominalQuota>>

-----------------------------------------------------------------------------
(* Actions of the Kubernetes Job controller and the kubelet                *)

\* The steps of the Job j take a Workload w as the parameter. They are
\* enabled only for a w that names a Job (j \in Jobs).

\* The Job controller creates a Pod, and the Pod runs. It creates Pods up
\* to the PodSet count (spec.parallelism of the Job). For an elastic Job,
\* a new Pod has the scheduling gate, and it runs only after Kueue removes
\* the gate, up to the granted count (PodLimit). For a Job with an
\* external controller, this step is a copy of status.active that rises,
\* also while the Job is suspended (PodMayStart).
PodStart(j) ==
    /\ j \in Jobs
    /\ PodMayStart(j) /\ ~jobDone[j]
    /\ running[j] < PodLimit(j)
    /\ running' = [running EXCEPT ![j] = @ + 1]
    /\ UNCHANGED <<wlVars, suspended, jobDone, parallelism, succeeded, nominalQuota>>

\* The Job controller deletes a Pod of a suspended Job, or a Pod above
\* spec.parallelism after a scale-down. The Pod leaves status.active when
\* its deletion starts.
PodStop(j) ==
    /\ j \in Jobs
    /\ running[j] > 0
    /\ suspended[j] \/ running[j] > parallelism[j]
    /\ running' = [running EXCEPT ![j] = @ - 1]
    /\ UNCHANGED <<wlVars, suspended, jobDone, parallelism, succeeded, nominalQuota>>

\* A Pod of the Job j fails, or an actor deletes it: the kubelet, the
\* taint manager after a node failure, or Kueue, which evicts the Pods
\* above the retained count of a partial preemption. The Pod leaves
\* status.active. The Job controller creates a new Pod later (PodStart).
\* The feature specs that model the nodes (TAS) and partial preemption
\* (Preemption) need this step.
PodFail(j) ==
    /\ j \in Jobs
    /\ running[j] > 0
    /\ running' = [running EXCEPT ![j] = @ - 1]
    /\ UNCHANGED <<wlVars, suspended, jobDone, parallelism, succeeded, nominalQuota>>

\* The Pods of the Job complete, and the Job gets a terminal condition.
\* The Job controller can also complete a suspended Job: it deletes the
\* active Pods, and then examines the completion with active == 0. If
\* enough Pods succeeded before, the Job gets Complete. The guard
\* running[w] > 0 is an approximation of "Pods ran": the model does not
\* count succeeded Pods (see the model limits in the header). For a Job
\* with an external controller, this step is the copy of the terminal
\* condition (CanComplete).
JobComplete(j) ==
    /\ j \in Jobs
    /\ ~jobDone[j] /\ CanComplete(j)
    /\ jobDone' = [jobDone EXCEPT ![j] = TRUE]
    /\ running' = [running EXCEPT ![j] = 0]
    /\ UNCHANGED <<wlVars, suspended, parallelism, succeeded, nominalQuota>>

\* A Pod of the Job j succeeds, and the Job is not complete yet: more
\* completions are left. The Pod leaves status.active, and
\* status.succeeded counts it. JobComplete still models a terminal Job
\* in one step. PodSucceeds applies only to a Job that can reclaim Pods.
PodSucceeds(j) ==
    /\ j \in Jobs /\ ReclaimablePods
    /\ ~IsSlice(j) /\ j \notin ExternalJobs
    /\ ~jobDone[j] /\ running[j] > 0
    /\ succeeded[j] + 1 < count[j]
    /\ running'   = [running   EXCEPT ![j] = @ - 1]
    /\ succeeded' = [succeeded EXCEPT ![j] = @ + 1]
    /\ UNCHANGED <<wlVars, suspended, jobDone, parallelism, nominalQuota>>

\* A terminal Job with no active Pods keeps its Workload until the job
\* reconciler sets Finished or removes a deleted Workload.
JobEndsDrained(j) ==
    /\ j \in Jobs /\ ~jobDone[j] /\ running[j] = 0
    /\ jobDone' = [jobDone EXCEPT ![j] = TRUE]
    /\ UNCHANGED <<wlVars, suspended, running, succeeded, parallelism, nominalQuota>>

\* The Job ends when no Pod runs.
JobEndsWithoutRunning(j) ==
    /\ j \in JobsThatCanEndWithoutRunning
    /\ JobEndsDrained(j)

\* The API server removes the Job. Its Workload can still hold quota.
JobDeleted(j) ==
    /\ j \in DeletableJobs
    /\ JobEndsDrained(j)

-----------------------------------------------------------------------------
(* The steps of the elastic Jobs                                           *)

\* The user changes spec.parallelism of the elastic Job j.
Scale(j) ==
    /\ j \in Jobs /\ IsSlice(j) /\ ~jobDone[j]
    /\ \E n \in (1..MaxCount) \ {parallelism[j]} :
           parallelism' = [parallelism EXCEPT ![j] = n]
    /\ UNCHANGED <<wlVars, suspended, running, jobDone, succeeded, nominalQuota>>

\* The slots that a new slot w can replace: a created slot of the Job, or
\* no slot.
ReplacementTargets(w) == {NoSlice} \cup {v \in SlicesOf(JobOf(w)) : created[v]}

\* Kueue creates the next free slot w of an elastic Job, for the count
\* spec.parallelism. The new Workload replaces a created slot of the Job,
\* or no slot (replFor). Kueue creates a slot only for a Job that is not
\* done.
CreateSlice(w) ==
    LET j == JobOf(w) IN
    /\ IsSlice(w) /\ ~created[w] /\ ~jobDone[j]
    /\ \A i \in 1..(SliceIndex(w) - 1) : created[ChainOf(w)[i]]
    /\ created' = [created EXCEPT ![w] = TRUE]
    /\ count'   = [count   EXCEPT ![w] = parallelism[j]]
    /\ \E r \in ReplacementTargets(w) : replFor' = [replFor EXCEPT ![w] = r]
    /\ UNCHANGED <<active, reserved, admission, admitted, evicted, finished,
                   deleting, reclaimable, checks, jobVars, nominalQuota>>

\* Kueue changes the count of the slot w in place to spec.parallelism of
\* its Job (CanResize).
ResizeSlice(w) ==
    LET j == JobOf(w) IN
    /\ IsSlice(w) /\ created[w] /\ ~finished[w]
    /\ count[w] # parallelism[j]
    /\ CanResize(w)
    /\ count' = [count EXCEPT ![w] = parallelism[j]]
    /\ UNCHANGED <<active, reserved, admission, admitted, evicted, finished,
                   deleting, created, replFor, reclaimable, checks, jobVars, nominalQuota>>

\* After a partial preemption, Kueue lowers the admitted count of the
\* admitted slot w to n, once the running Pods of the Job are within n.
\* The quota above n is free at once. The count of w does not change: the
\* Job keeps its spec.parallelism, and the Pods above n stay gated.
\* Origin: upstream intent: PR #14590
\* (https://github.com/kubernetes-sigs/kueue/pull/14590), KEP-975. The
\* integration test "shrinks the victim to admit a preemptor, then
\* re-grows it once the preemptor leaves" checks "releasing the quota by
\* lowering the admitted count once drained", and the comment of
\* partiallyPreempt says "quota remains charged until the excess Pods
\* terminate". The Workload webhook allows a lower count only for a
\* pending request, and only down to the retained count.
ShrinkAdmission(w, n) ==
    /\ IsSlice(w) /\ admitted[w] /\ ~evicted[w] /\ ~finished[w]
    /\ n \in 1..(admission[w] - 1)
    /\ running[JobOf(w)] <= n
    /\ admission' = [admission EXCEPT ![w] = n]
    /\ UNCHANGED <<count, active, reserved, admitted, evicted, finished,
                   deleting, created, replFor, reclaimable, checks, jobVars, nominalQuota>>

\* Kueue finishes the slot w, because another slot of the Job took over
\* (CanRetire). The cache drops the finished slot.
RetireSlice(w) ==
    /\ IsSlice(w) /\ created[w] /\ ~finished[w]
    /\ CanRetire(w)
    /\ SetFinished(w, finished)
    /\ UNCHANGED <<count, active, reserved, admission, admitted, evicted,
                   deleting, created, replFor, reclaimable, checks, jobVars, nominalQuota>>

-----------------------------------------------------------------------------
(* The quota of the ClusterQueue                                           *)

\* A user changes the nominal quota in spec.resourceGroups, or a
\* DynamicQuotaOrchestrator writes a new status.effectiveQuotas (gate
\* DynamicQuotaOrchestration, Alpha). Kueue uses the new value for the
\* next reservations (the ClusterQueue event handler updates the scheduler
\* cache), and it moves the inadmissible Workloads back to the queue. It
\* does not evict an admitted Workload when the quota goes below the
\* usage: the ClusterQueue stays above its nominal quota until Workloads
\* finish or are evicted for another reason, for example a preemption by
\* a later Workload. The contract has no queue, so the requeue is not a
\* step: Reserve is enabled at once.
ChangeQuota ==
    /\ \E q \in QuotaValues \ {nominalQuota} : nominalQuota' = q
    /\ UNCHANGED <<wlVars, jobVars>>

-----------------------------------------------------------------------------
(* Specification                                                           *)

\* All Workloads are finished. This is the expected terminal state. The
\* model allows it to stutter, so that TLC reports a deadlock only for a
\* state that is stuck before this point.
Done == \A w \in Workloads : finished[w] \/ ~created[w]
Terminate == Done /\ UNCHANGED vars

\* The events that do not disrupt a Workload. A check becomes Ready.
ProgressStep(w) ==
    \/ Reserve(w) \/ CheckReady(w) \/ AdmitAfterChecks(w)
    \/ StartJob(w) \/ PodStart(w) \/ JobComplete(w) \/ MarkFinished(w)
    \/ PodSucceeds(w) \/ UpdateReclaimable(w)

\* The events that disrupt a Workload, and their cleanup steps. A check
\* controller can set any state (Retry, Rejected, and also Pending or
\* Ready again).
DisruptionStep(w) ==
    \/ Evict(w) \/ EvictInactive(w) \/ UnreserveOnQueueStop(w)
    \/ Deactivate(w) \/ Reactivate(w) \/ FailToStart(w)
    \/ StopJob(w) \/ PodStop(w) \/ PodFail(w) \/ ReleaseAfterEviction(w)
    \/ DeleteWorkload(w) \/ ReleaseDeleted(w)
    \/ JobEndsWithoutRunning(w) \/ JobDeleted(w)
    \/ \E c \in Checks, s \in CheckStates : SetCheckState(w, c, s)
    \/ ResetRetryChecks(w) \/ ResetChecksOfInactive(w)

\* The steps of the elastic Jobs.
SliceStep(w) ==
    \/ Scale(w) \/ CreateSlice(w) \/ ResizeSlice(w) \/ RetireSlice(w)
    \/ \E n \in 1..MaxCount : ShrinkAdmission(w, n)

Next ==
    \/ \E w \in Workloads : ProgressStep(w) \/ DisruptionStep(w) \/ SliceStep(w)
    \/ ChangeQuota
    \/ Terminate

Spec == Init /\ [][Next]_vars

\* Spec in the form that a lower-level spec checks as its refinement
\* (ContractSpec). The two formulas are equal: [A]_v is A \/ UNCHANGED v,
\* so [UNCHANGED vars \/ Next]_vars is Next \/ UNCHANGED vars. Only the
\* order differs. TLC evaluates [A]_v from left to right, A first. Most
\* steps of a lower-level spec do not change the facts of the contract
\* (for example, the steps of the cache and of the queue), so TLC then
\* compares the variables and does not evaluate Next. In Controllers,
\* the check of Next on each step was more than half of the work of TLC
\* (docs/check-performance.md, step 10).
RefinementSpec == Init /\ [][UNCHANGED vars \/ Next]_vars

\* The Workload reconciler acts on the check states. The fairness is
\* strong: a check controller and the other steps can change the state
\* again and again. TLC evaluates TracksChecks first, so the fairness
\* costs nothing when the model does not track the states.
CheckFairness ==
    TracksChecks =>
        \A w \in Workloads :
            /\ SF_vars(EvictOnRetry(w))
            /\ SF_vars(DeactivateOnReject(w))

\* Fairness for the cleanup steps: the job reconciler, the Workload
\* reconciler and the Job controller keep working. Evictions, reservations
\* and user actions get no fairness. The job reconciler finishes an
\* evicted slot of an elastic Job that it does not select
\* (normalizeActiveSlices: "Evicted workloads are always finished"). It
\* runs again after each change of the Job, so the fairness is strong:
\* the other slots can start and stop the Job again and again. For the
\* same reason, the Job controller deletes the Pods of an elastic Job
\* above spec.parallelism with strong fairness: the user can change
\* spec.parallelism again and again. UpdateReclaimable is enabled only
\* with ReclaimablePods and for a Workload that is not a slot.
CleanupFairness ==
    /\ \A w \in Workloads :
           /\ WF_vars(StopJob(w))
           /\ WF_vars(PodStop(w))
           /\ WF_vars(ReleaseAfterEviction(w))
           /\ WF_vars(MarkFinished(w))
           /\ WF_vars(EvictInactive(w))
           /\ WF_vars(ReleaseDeleted(w))
           /\ WF_vars(UpdateReclaimable(w))
    /\ \A w \in Slices :
           /\ SF_vars(evicted[w] /\ RetireSlice(w))
           /\ SF_vars(PodStop(w))
    /\ CheckFairness

FairSpec == Spec /\ CleanupFairness

\* The runs without disruptions: no eviction and no deactivation. Every
\* component keeps working. ProgressSpec checks that the base flow cannot
\* get stuck, also when Workloads compete for quota.
ProgressNext ==
    \/ \E w \in Workloads : ProgressStep(w)
    \/ Terminate

ProgressSpec ==
    /\ Init /\ [][ProgressNext]_vars
    /\ \A w \in Workloads : WF_vars(ProgressStep(w))

-----------------------------------------------------------------------------
(* Invariants                                                              *)

\* The types of the variables that differ between a slot and another
\* Workload. Controllers reuses it.
SlotVarsTypeOK ==
    /\ count       \in [Workloads -> 0..MaxCount]
    /\ parallelism \in [Jobs -> 1..MaxCount]
    /\ created     \in [Workloads -> BOOLEAN]
    /\ replFor     \in [Workloads -> Workloads \cup {NoSlice}]
    \* A Workload that is not a slot has one possible value for each of
    \* these. This conjunct comes early, so that the inductive check does not
    \* enumerate the other values.
    /\ \A w \in NonSlices :
           /\ count[w] # 0
           /\ parallelism[w] \in (IF ReclaimablePods THEN 1 ELSE MinCount(w))..count[w]
           /\ created[w]
           /\ replFor[w] = NoSlice

TypeOK ==
    /\ SlotVarsTypeOK
    /\ succeeded \in [Jobs -> IF ReclaimablePods THEN 0..MaxCount ELSE {0}]
    /\ reclaimable \in [Workloads -> IF ReclaimablePods THEN 0..MaxCount ELSE {0}]
    \* Only a Job that is not elastic has succeeded Pods, at least one
    \* completion is left, and the reclaimable count is at most the
    \* succeeded Pods (see ReclaimLemma). This conjunct comes early, so that
    \* the inductive check does not enumerate the other values.
    /\ \A w \in Workloads :
           IF IsSlice(w) THEN reclaimable[w] = 0 /\ succeeded[JobOf(w)] = 0
           ELSE succeeded[w] < count[w] /\ reclaimable[w] <= succeeded[w]
    /\ active    \in [Workloads -> BOOLEAN]
    /\ reserved  \in [Workloads -> BOOLEAN]
    /\ admission \in [Workloads -> 0..MaxCount]
    /\ admitted  \in [Workloads -> BOOLEAN]
    /\ evicted   \in [Workloads -> BOOLEAN]
    /\ finished  \in [Workloads -> BOOLEAN]
    /\ deleting  \in [Workloads -> IF WorkloadDeletion THEN BOOLEAN ELSE {FALSE}]
    /\ checks    \in [Workloads -> [Checks -> CheckStates]]
    /\ suspended \in [Jobs -> BOOLEAN]
    /\ running   \in [Jobs -> 0..MaxCount]
    /\ jobDone   \in [Jobs -> BOOLEAN]
    /\ nominalQuota \in QuotaValues

\* The charged quota never exceeds the nominal quota.
\* Origin: upstream intent for the charge at reservation: there is no
\* Cohort, so there is no borrowing. Here Charged keeps the quota of an
\* inactive Workload until the release after its eviction. For
\* deactivation, that is a model requirement, not a confirmed upstream
\* intent: the scheduler cache drops an inactive Workload at once, on
\* purpose (Cache.addOrUpdateWorkloadWithoutLock: "Finished or deactivated
\* workloads should not keep ClusterQueues in-use"), and issue #7480 calls deactivation a
\* quota release. See the Controllers finding deactivation-frees-cache.
\* With quota changes (QuotaValues), this rule does not hold: Kueue does
\* not evict an admitted Workload when the quota goes below the usage
\* (ChangeQuota). Then ReserveWithinQuota is the rule, and
\* MCLifecycle.witness-over-quota.cfg shows the violation of QuotaSafety.
QuotaSafety == Usage <= nominalQuota

\* The running Pods never exceed the nominal quota, plus the quota that a
\* scale-down of an elastic Job freed while its extra Pods still run
\* (ScaleDownFreed), over all Jobs. This is stronger than QuotaSafety: it needs the release
\* to wait until the Job has no active Pods. Terminating Pods do not count
\* (see the scope above). Without an elastic Job, the rule is "the running
\* Pods never exceed the nominal quota".
\* Origin: upstream intent for eviction and preemption: reconcileEvicted
\* keeps the quota until the Job stops, and PR #15661 fixed a violation
\* for elastic jobs. For deactivation: a model requirement, for the same
\* reason as QuotaSafety (addOrUpdateWorkloadWithoutLock, issue #7480). For deletion: a
\* model requirement by analogy with eviction. No upstream text says that a
\* deleted Workload keeps its quota until the Job stops. For a scale-down:
\* upstream intent, the quota is free before the extra Pods stop (KEP-77,
\* Story 1: "The local queue's capacity is updated accordingly", and then
\* "One running Job pod is terminated"; PR #6395, issue #6384: the
\* inadmissible Workloads move back to the heap at the scale-down, so that
\* they can use the freed quota at once).
\* After a decrease of the quota below the usage, the running Pods can
\* exceed the new quota, but not the charged quota (Usage): the Pods
\* above the quota belong to reservations from before the decrease.
\* Without quota changes, Usage <= nominalQuota (QuotaSafety), so the
\* second disjunct adds nothing. TLC evaluates the first disjunct first,
\* so it computes Usage only when the first one is FALSE.
\* Origin for the decrease: upstream intent: the integration test "Should
\* reclaim quota only through preemption after nominal quota is reduced
\* below usage" (PR #15620) reduces the nominal quota of a ClusterQueue
\* from 4 to 1 CPU with 3 CPU in use, and checks that Kueue evicts no
\* admitted Workload. PR #14598 (issue #13716) adds the same checks for
\* other paths. The ClusterQueue event handler only updates the cache and
\* requeues the inadmissible Workloads (ClusterQueueReconciler.Update).
\* Issue #2678 calls this over-admission after a quota change.
CapacitySafety ==
    LET freed == SumOver([j \in Jobs |-> ScaleDownFreed(j)], Jobs) IN
    \/ RunningPods <= nominalQuota + freed
    \/ RunningPods <= Usage + freed

\* Pods run only while the quota of their Workload is charged, and only up
\* to the admitted count. For a Job that is not elastic, the admitted
\* count is the charge. For an elastic Job, it is the largest admitted
\* count of its charged slots: after a scale-down in place, the charge is
\* lower, and the extra Pods run until the Job controller deletes them.
\* After a scale-down of a pending replacement, the new slot keeps the
\* admitted count of the slot that it replaced (KeptAdmission).
\* Origin: upstream intent. For the scale-down of the elastic Job: KEP-77,
\* Story 1, and PR #6395 (see CapacitySafety). For the scale-down of a
\* pending replacement: the tests of PR #16771
\* (https://github.com/kubernetes-sigs/kueue/pull/16771): "A replacement
\* slice admitted with a count below the previous assignment's size [...]
\* while the Pods above the new count still exist until the Job
\* controller deletes them", and "After a scale-down from 3 to 2, index 2
\* still runs in r2 until it is deleted". For a replaced slot that is
\* evicted: PR #15661
\* (https://github.com/kubernetes-sigs/kueue/pull/15661), unit test
\* "EvictedOriginWithReservedReplacement_ReplacementAdmitted" of
\* EnsureWorkloadSlices: "Once the replacement is admitted, it takes over
\* the origin's Pods, so the origin is finished with a "SliceReplaced"
\* reason and the replacement is selected."
RunOnlyWithinAdmission ==
    \A j \in Jobs :
        running[j] > 0 => running[j] <= JobAdmittedCount(j)

\* The Pods of a Job that is not elastic run only within the charge of its
\* Workload: the admitted count without the reclaimable Pods. A Pod that
\* succeeded gives back its quota, and the Job does not run it again.
\* Without ReclaimablePods, the charge is the admitted count, so this is
\* RunOnlyWithinAdmission for such a Job.
\* Origin: upstream intent: KEP-78 (dynamically reclaiming resources):
\* "the quota of the Pods that are not needed any more is released"; the
\* comment of Job.ReclaimablePods ("one whose remaining work still needs
\* every Pod in the PodSet" has nothing to reclaim), and PR #16111, which
\* fixed a reclaimable count above the remaining work.
RunOnlyWithinCharge ==
    \A j \in Jobs :
        ~IsSlice(j) /\ running[j] > 0 => running[j] <= Charge(j)

\* A Job runs only for an admitted Workload, or while Kueue stops it after
\* an eviction.
\* Origin: upstream intent. For an elastic Job (a slot with a charge that
\* is admitted or evicted): a model requirement. Kueue finishes the old
\* slot after the quota reservation of the new slot, also before its
\* AdmissionChecks are Ready: open finding E8 of ElasticJob. The rule for
\* the elastic Job is open upstream:
\* https://github.com/kubernetes-sigs/kueue/issues/9015
RunOnlyWhenAdmitted ==
    \A j \in Jobs :
        ~suspended[j] /\ ~jobDone[j] =>
            \E w \in SlicesOf(j) : Charged(w) /\ (admitted[w] \/ evicted[w])

\* The conditions of a Workload agree with each other. Finished does not
\* need a done Job: FailToStart sets Finished for a Job that never ran.
\* Origin: upstream intent (QuotaReserved and status.admission are written
\* together; Admitted needs QuotaReserved).
ConditionsConsistent ==
    \A w \in Workloads :
        /\ admitted[w] => reserved[w]
        /\ reserved[w] <=> admission[w] # 0
        /\ created[w] <=> count[w] # 0
        /\ ~created[w] => active[w] /\ ~reserved[w] /\ ~evicted[w] /\ ~finished[w]
                          /\ ~deleting[w] /\ replFor[w] = NoSlice
                          /\ checks[w] = PendingChecks

\* The annotation replacement-for names an older slot of the same Job.
\* Origin: upstream intent (KEP-77, section WorkloadSliceAnnotation: the
\* annotation holds the key of the "old" slice of the Job that the "new"
\* slice replaces).
SliceChainSound ==
    \A w \in Workloads :
        replFor[w] # NoSlice =>
            /\ IsSlice(w) /\ IsSlice(replFor[w])
            /\ JobOf(replFor[w]) = JobOf(w)
            /\ created[replFor[w]]
            /\ SliceIndex(replFor[w]) < SliceIndex(w)

\* The lemmas of IndInv that a broken inductive configuration removes
\* (MCLifecycle: NoLemma). Each one is true in every reachable state, and
\* IndInv is not inductive without it.

\* The admitted count of a Workload that is not a slot is between
\* MinCount and the count, and its running Job has spec.parallelism equal
\* to the admitted count. Without it, a running Job with spec.parallelism
\* above the admitted count can start more Pods than admitted
\* (MCLifecycle.broken-inductive-lemma.cfg).
AdmissionLemma(w) ==
    ~IsSlice(w) =>
        /\ reserved[w] => admission[w] \in Min(MinCount(w), CountAfterReclaim(w))..count[w]
        /\ ~suspended[w] /\ ~jobDone[w] => parallelism[w] = StartParallelism(w)

\* The succeeded Pods of a Job that is not elastic: the running and the
\* succeeded Pods are at most the count. TypeOK has the other facts: at
\* least one completion is left, and the reclaimable count is at most the
\* succeeded Pods. Without the lemma, a Job can run all its Pods after one
\* Pod succeeded, and the reclaimable count of that Pod lowers the charge
\* below the running Pods (MCLifecycle.broken-inductive-reclaim-lemma.cfg,
\* RunOnlyWithinCharge in IndBody). j is a Job.
ReclaimLemma(j) ==
    ReclaimablePods /\ ~IsSlice(j) /\ j \notin ExternalJobs =>
        running[j] + succeeded[j] <= count[j]

\* Without it, MarkFinished can finish a Workload whose done Job still has
\* running Pods (MCLifecycle.broken-inductive-jobdone-lemma.cfg). j is a
\* Job.
JobDoneLemma(j) == jobDone[j] => running[j] = 0

\* A suspended Job with running Pods has an evicted or deleted Workload.
\* Without it, FailToStart can finish a Workload whose suspended Job still
\* has running Pods (MCLifecycle.broken-inductive-stopping-lemma.cfg). j
\* is a Job.
\* For an elastic Job, the lemma does not hold: a new slot of the Job
\* can get a reservation (which clears Evicted) while the Pods of the
\* stopped Job still run. For a Job with an external controller, it does
\* not hold either: the copy of status.active can rise while the Job is
\* suspended (PodMayStart), and ExternalDrained guards FailToStart.
DrainLemma(j) ==
    ~IsSlice(j) /\ j \notin ExternalJobs /\ suspended[j] /\ running[j] > 0 =>
        evicted[j] \/ deleting[j]

\* The lemmas of the elastic Job j (a Job in ElasticJobs). Without a charge, the Job has no
\* running Pods, and it is suspended or done. The slots are created in
\* order.
ElasticJobLemma(j) ==
    /\ (\A w \in SlicesOf(j) : ~Charged(w)) =>
           running[j] = 0 /\ (suspended[j] \/ jobDone[j])
    /\ \A i, k \in DOMAIN ChainOf(j) :
           i < k /\ created[ChainOf(j)[k]] => created[ChainOf(j)[i]]

\* The bound of the usage in IndInv: QuotaSafety, or with quota changes,
\* the largest value of the quota. A reservation fits the current quota
\* (Fits), and no other step raises the usage.
UsageBound ==
    IF QuotaChanges THEN Usage <= MaxOf(QuotaValues) ELSE QuotaSafety

\* The part of IndInv after TypeOK. The extra conjuncts are lemmas that
\* the proof needs. A deleted Workload without a reservation can have a
\* done Job: Kueue removes the finalizer before it examines the Job
\* (reconcileDeletedWorkload comes before reconcileFinishedJob). The lemma
\* about a Workload that is not admitted covers a pending Workload, and a
\* reserved Workload whose Job did not start in this reservation (the
\* release of UnreserveOnQueueStop does not wait for the Job). For a Job
\* with an external controller, the lemma keeps only the stopped Job: the
\* copy of status.active and the terminal condition can come before the
\* admission (PodMayStart, CanComplete), and RunOnlyWithinAdmission bounds
\* the copy. A Job that can end with zero active Pods, or can disappear,
\* can be done without an admitted or deleted Workload.
IndBody ==
    /\ UsageBound
    /\ RunOnlyWithinAdmission
    /\ RunOnlyWithinCharge
    /\ RunOnlyWhenAdmitted
    /\ ConditionsConsistent
    /\ SliceChainSound
    /\ \A w \in Workloads :
        /\ AdmissionLemma(w)
        /\ ~IsSlice(w) /\ ~admitted[w] /\ ~finished[w] =>
               /\ suspended[w] \/ jobDone[w]
               /\ w \notin ExternalJobs =>
                      /\ running[w] = 0
                      /\ jobDone[w] =>
                             deleting[w] \/ w \in JobsThatCanEndWithoutRunning \/ w \in DeletableJobs
    /\ \A j \in Jobs :
        /\ JobDoneLemma(j)
        /\ DrainLemma(j)
        /\ ReclaimLemma(j)
        /\ IsSlice(j) => ElasticJobLemma(j)

\* An inductive invariant: it holds in Init, and every step from a state
\* that satisfies it reaches a state that satisfies it.
\* MCLifecycle.inductive.cfg checks this.
IndInv == TypeOK /\ IndBody

-----------------------------------------------------------------------------
(* Properties of steps                                                     *)

\* A finished Workload stays finished and never gets a new reservation.
\* Origin: upstream intent (Finished is never cleared).
FinishedIsTerminal ==
    [][\A w \in Workloads :
          finished[w] => finished'[w] /\ (reserved'[w] => reserved[w])]_vars

\* The usage rises only to a value within the current nominal quota: a
\* new reservation fits the quota at the time of the reservation. So the
\* usage exceeds the quota only with reservations from before a decrease
\* of the quota. Without quota changes, this follows from QuotaSafety.
\* Origin: upstream intent: the scheduler checks the fit against the
\* quota in its cache snapshot, which the ClusterQueue event handler
\* updates (ClusterQueueReconciler.Update, Cache.UpdateClusterQueue). The
\* integration test "Should not evict admitted workloads after reducing
\* ancestor cohort quota below usage" (PR #14598) checks that a new
\* Workload stays pending while the usage is above the quota.
ReserveWithinQuota ==
    [][Usage' > Usage => Usage' <= nominalQuota']_vars

\* An inactive Workload never gets a new reservation.
\* Origin: upstream intent. Regression: issue #6711.
InactiveNeverReserved ==
    [][\A w \in Workloads : ~active[w] => (reserved'[w] => reserved[w])]_vars

\* An inactive Workload never becomes Admitted.
\* Origin: observed behavior (the order of WorkloadReconciler.Reconcile:
\* reconcileInactive evicts an inactive Workload before
\* syncAdmittedCondition can admit it).
InactiveNeverAdmitted ==
    [][\A w \in Workloads : ~active[w] => (admitted'[w] => admitted[w])]_vars

\* A Workload becomes Admitted only when all its AdmissionChecks are
\* Ready: in the reservation write or in the write of the Workload
\* reconciler. A check can leave Ready after the admission: then Admitted
\* stays, so the rule is about the step, not about the state.
\* Origin: upstream intent (SyncAdmittedCondition: "Admitted" needs
\* HasAllChecksReady; KEP-993, AdmissionChecks).
AdmittedOnlyWhenChecksReady ==
    [][\A w \in Workloads : ~admitted[w] /\ admitted'[w] => AllChecksReady(w)']_vars

\* An eviction sets all checks of the Workload to Pending. So a Workload
\* that a Retry check evicted is evicted again for Retry only after a new
\* write of the check controller: no Retry loop without a state change by
\* the check controller. Only the check controller sets a check to Retry
\* (the contract has no other step that does).
\* Origin: upstream intent (prepareForEviction calls
\* ResetChecksOnEviction; KEP-993: "the Workload is evicted and the
\* AdmissionChecks are reset to Pending").
EvictionResetsChecks ==
    [][\A w \in Workloads : ~evicted[w] /\ evicted'[w] => checks'[w] = PendingChecks]_vars

\* The quota of w is uncharged only when its Job has no running Pods.
\* Origin: upstream intent (reconcileEvicted).
\* For an elastic Job: the admitted count of the Job drops only to a value
\* that still covers its running Pods. A scale-down in place lowers the
\* charge, but not the admitted count (KEP-77, Story 1, see
\* CapacitySafety). After a scale-down of a pending replacement, the
\* finish of the replaced slot does not lower it (KeptAdmission, see
\* RunOnlyWithinAdmission). Without an elastic Job, this is "the quota of w is
\* uncharged only when its Job has no running Pods".
\* The admitted counts depend only on wlVars. So a step that keeps wlVars
\* keeps the property, and UNCHANGED wlVars comes first: TLC evaluates the
\* disjunction from left to right, and does not compute the counts for
\* this step (docs/check-performance.md, step 10).
UnchargeOnlyWhenDrained ==
    [][\/ UNCHANGED wlVars
       \/ \A j \in Jobs :
             JobAdmittedCount(j)' < JobAdmittedCount(j) => running[j] <= JobAdmittedCount(j)']_vars

\* A Workload becomes finished only when its Job is done, or when the
\* admitted count of the other Workloads of its Job still covers the
\* running Pods (for a Workload that is not a slot: the Job has no running
\* Pods).
\* Origin: upstream intent: Kueue finishes the old slice only after the
\* admission patch of the new slice
\* (https://github.com/kubernetes-sigs/kueue/pull/11195), and an evicted
\* slice keeps its quota until its Pods stop
\* (https://github.com/kubernetes-sigs/kueue/pull/15661). After a
\* scale-down of a pending replacement, the new slot keeps the admitted
\* count of the old slot for the extra Pods (KeptAdmission, see
\* RunOnlyWithinAdmission).
SafeRetirement ==
    [][\A w \in Workloads :
          ~finished[w] /\ finished'[w] =>
              jobDone[JobOf(w)] \/ running[JobOf(w)] <= JobAdmittedCount(JobOf(w))']_vars

-----------------------------------------------------------------------------
(* Temporal properties                                                     *)

\* Each property has a form for one Workload or one Job (...For), so that
\* a configuration of a lower level can give it only the fairness that it
\* needs (see MCControllers.tla).

\* Under FairSpec: an evicted Workload eventually frees its quota.
\* Origin: upstream intent.
EvictionCompletesFor(w) == (Charged(w) /\ evicted[w]) ~> ~Charged(w)
EvictionCompletes == \A w \in Workloads : EvictionCompletesFor(w)

\* Under FairSpec: the quota of a done Job is eventually free.
\* Origin: upstream intent.
JobCompletionFreesQuotaFor(j) == jobDone[j] ~> \A w \in SlicesOf(j) : ~Charged(w)
JobCompletionFreesQuota == \A j \in Jobs : JobCompletionFreesQuotaFor(j)

\* Under FairSpec: if a Workload stays inactive, its quota is eventually
\* free for good.
\* Origin: upstream intent.
DeactivationFreesQuotaFor(w) == <>[]~active[w] => <>[]~Charged(w)
DeactivationFreesQuota == \A w \in Workloads : DeactivationFreesQuotaFor(w)

\* Under FairSpec: a deleted Workload eventually frees its quota.
\* Origin: upstream intent (the job reconciler removes the finalizer of a
\* deleted Workload, reconcileDeletedWorkload).
DeletionFreesQuotaFor(w) == deleting[w] ~> ~Charged(w)
DeletionFreesQuota == \A w \in Workloads : DeletionFreesQuotaFor(w)

\* Under FairSpec: when Pods of a running Job succeed, the job reconciler
\* writes the reclaimable count, unless the quota is free first or the Job
\* is done. The count can only go up here: ReclaimTarget grows with the
\* succeeded Pods.
\* Origin: upstream intent: KEP-78; the job reconciler writes the count in
\* each reconcile of the Job (reconcileReclaimablePods).
ReclaimCompletesFor(w) ==
    Charged(w) /\ reclaimable[w] < ReclaimTarget(w)
        ~> reclaimable[w] >= ReclaimTarget(w) \/ ~Charged(w) \/ jobDone[w]
ReclaimCompletes == \A w \in NonSlices : ReclaimCompletesFor(w)

\* Under FairSpec: a Retry check of a reserved, active Workload leads to an
\* eviction, unless the check controller changes the state first or a
\* check is Rejected. With EvictionCompletes, the quota is then free.
\* Origin: upstream intent (reconcileCheckBasedEviction: "Evicted due to
\* AdmissionCheck ... Retry").
\* The property names the facts and not the guard RetryEvicts, so that a
\* broken configuration can replace the guard.
RetryWaits(w) == active[w] /\ HasRetry(w) /\ ~HasRejected(w)
RetryEvictsFor(w) ==
    (reserved[w] /\ ~evicted[w] /\ ~finished[w] /\ RetryWaits(w))
        ~> (evicted[w] \/ ~reserved[w] \/ finished[w] \/ ~RetryWaits(w))
RetryEvictsWorkload == \A w \in Workloads : RetryEvictsFor(w)

\* Under FairSpec: a Rejected check of an active Workload with a
\* reservation, or an evicted one, leads to a deactivation, unless the
\* check controller changes the state first.
\* Origin: upstream intent (reconcileCheckBasedEviction sets
\* DeactivationTarget for a Rejected check, and reconcileActive then sets
\* spec.active=false).
RejectWaits(w) == HasRejected(w) /\ (reserved[w] \/ evicted[w]) /\ ~finished[w]
RejectedDeactivatesFor(w) ==
    (active[w] /\ RejectWaits(w)) ~> (~active[w] \/ ~RejectWaits(w))
RejectedDeactivates == \A w \in Workloads : RejectedDeactivatesFor(w)

\* Under ProgressSpec: without disruptions, every Workload finishes, also
\* when the Workloads compete for quota.
\* Origin: model assumption (each Job completes once it runs).
Progress == <>Done

=============================================================================
