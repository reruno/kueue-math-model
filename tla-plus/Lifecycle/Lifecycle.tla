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
(* own Job (a batch/v1 Job). Out of scope: Job deletion, Pod failures,     *)
(* preemption policy (an eviction can happen at any time),                 *)
(* requeue backoff (a delay, so the interleavings cover it), terminating   *)
(* Pods (Kueue releases the quota when status.active is 0, and the Job     *)
(* controller does not count terminating Pods in status.active:            *)
(* Job.IsActive. KEP-10076, provisional at the ref, proposes to make this  *)
(* configurable).                                                          *)
(*                                                                         *)
(* Model limits (each one removes behaviors):                              *)
(*   - All Pods of a Job complete in one step (JobComplete). So the        *)
(*     ReclaimablePods gate (Beta, on by default) never applies: the quota *)
(*     stays charged at the full count until Finished. To model it, the    *)
(*     spec needs a count of succeeded Pods and a reclaimable count in     *)
(*     Usage, with a separate Workload write                               *)
(*     (JobReconciler.reconcileReclaimablePods).                           *)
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
(*   1c6106b674cd90b44b79c2f9f45ea7ffcb5de5fe (main, 2026-12-21).          *)
(* Feature gates: the defaults of that ref. ReclaimablePods is on, but the *)
(* model never reaches it (see the model limits).                          *)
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
EXTENDS Naturals, FiniteSets, KueueUtils

CONSTANTS
    Workloads,       \* The Workloads. Each one belongs to its own Job.
    Quota,           \* The nominal quota of the ClusterQueue, in Pods.
    MaxCount,        \* The largest Pod count of one Workload.
    AdmissionChecks, \* TRUE if the ClusterQueue has AdmissionChecks.
    WorkloadDeletion \* TRUE if a user can delete a Workload object while
                     \* its Job stays.

ASSUME
    /\ Workloads # {}
    /\ Quota \in Nat \ {0}
    /\ MaxCount \in 1..Quota
    /\ AdmissionChecks \in BOOLEAN
    /\ WorkloadDeletion \in BOOLEAN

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
    \* The Job object of w and its Pods.
    suspended,  \* suspended[w]: the Job is stopped, as Kueue sees it
                \* (Job.IsSuspended: spec.suspend and no stopping
                \* annotation). See StopJob.
    running,    \* running[w]: the active Pods of the Job: created and not
                \* terminating. Here status.active is always equal to it.
    jobDone     \* jobDone[w]: the Job has a terminal condition.

wlVars  == <<count, active, reserved, admission, admitted, evicted, finished,
            deleting>>
jobVars == <<suspended, running, jobDone>>
vars    == <<wlVars, jobVars>>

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

\* The quota that the ClusterQueue uses, derived from the reservations.
Usage == SumOver(admission, {w \in Workloads : Charged(w)})

\* The Pods that run, over all Jobs.
RunningPods == SumOver(running, Workloads)

\* w waits in the queue for a reservation.
Pending(w) == ~reserved[w] /\ ~finished[w]

\* The free quota covers the full count of w.
Fits(w) == Usage + count[w] <= Quota

\* The scheduler considers only active Workloads.
\* The queue manager holds only active Workloads.
\* Regression: issue #6711, inactive Workloads were admitted.
\* A deleted Workload is not in the queue (workload.IsAdmissible), but an
\* admission patch in flight can still reserve quota for it. The contract
\* allows this: the job reconciler then removes the finalizer, and the
\* quota is free (ReleaseDeleted).
Schedulable(w) == active[w]

\* The job reconciler unsuspends the Job only for an admitted Workload that
\* is not evicted and not deleted.
CanStart(w) == admitted[w] /\ ~evicted[w] /\ ~deleting[w]

\* The job reconciler releases the quota of an evicted Workload only after
\* the Job is stopped and has no active Pods.
CanRelease(w) == suspended[w] /\ running[w] = 0

\* The job reconciler removes the finalizer of a deleted Workload only after
\* the Job is stopped (or done) and has no active Pods. Then the object is
\* gone, and its quota is free.
\* Known difference: Kueue does not wait for the Pods. It removes the
\* finalizer right after stopJob (JobReconciler.reconcileDeletedWorkload).
\* The Controllers spec models it: open finding workload-deletion.
CanRemove(w) == (suspended[w] \/ jobDone[w]) /\ running[w] = 0

\* The Workload reconciler sets Admitted only for an active Workload.
\* Reconcile sends an inactive Workload to reconcileInactive first. That
\* step evicts the Workload, and syncAdmittedCondition skips an evicted
\* Workload.
CanAdmit(w) == active[w]

\* The job reconciler examines a done Job first, and only finishes its
\* Workload (MarkFinished). It does no other step for a done Job.
JobNotDone(w) == ~jobDone[w]

-----------------------------------------------------------------------------
(* Initial state: the job reconciler created a Workload for each suspended *)
(* Job. The webhook creates the Job suspended.                             *)

Init ==
    /\ count     \in [Workloads -> 1..MaxCount]
    /\ active    = [w \in Workloads |-> TRUE]
    /\ reserved  = [w \in Workloads |-> FALSE]
    /\ admission = [w \in Workloads |-> 0]
    /\ admitted  = [w \in Workloads |-> FALSE]
    /\ evicted   = [w \in Workloads |-> FALSE]
    /\ finished  = [w \in Workloads |-> FALSE]
    /\ deleting  = [w \in Workloads |-> FALSE]
    /\ suspended = [w \in Workloads |-> TRUE]
    /\ running   = [w \in Workloads |-> 0]
    /\ jobDone   = [w \in Workloads |-> FALSE]

-----------------------------------------------------------------------------
(* The status writes of a reservation and of a release. They are parts of  *)
(* actions: they write some fields, and the action keeps the others.       *)

\* The status write of a quota reservation: QuotaReserved, the admission
\* and, if the ClusterQueue has no AdmissionChecks, Admitted. It clears
\* Evicted.
SetReservation(w) ==
    /\ reserved'  = [reserved  EXCEPT ![w] = TRUE]
    /\ admission' = [admission EXCEPT ![w] = count[w]]
    /\ admitted'  = [admitted  EXCEPT ![w] = ~AdmissionChecks]
    /\ evicted'   = [evicted   EXCEPT ![w] = FALSE]

\* The status write of a release: no reservation, no admission, and not
\* Admitted.
ClearReservation(w) ==
    /\ reserved'  = [reserved  EXCEPT ![w] = FALSE]
    /\ admission' = [admission EXCEPT ![w] = 0]
    /\ admitted'  = [admitted  EXCEPT ![w] = FALSE]

-----------------------------------------------------------------------------
(* Actions of the Kueue scheduler                                          *)

\* The scheduler reserves quota for w. It writes the reservation in one
\* status patch (SetReservation).
Reserve(w) ==
    /\ Pending(w)
    /\ Schedulable(w)
    /\ Fits(w)
    /\ SetReservation(w)
    /\ UNCHANGED <<count, active, finished, deleting, jobVars>>

-----------------------------------------------------------------------------
(* Actions of the Workload reconciler and of the evictors                  *)

\* All AdmissionChecks of w are Ready. The Workload reconciler sets
\* Admitted. The check controllers are not modeled: a check can become
\* Ready, or cause an eviction (Retry) or a deactivation (Rejected).
AdmitAfterChecks(w) ==
    /\ AdmissionChecks
    /\ CanAdmit(w)
    /\ reserved[w] /\ ~admitted[w] /\ ~evicted[w] /\ ~finished[w]
    /\ admitted' = [admitted EXCEPT ![w] = TRUE]
    /\ UNCHANGED <<count, active, reserved, admission, evicted, finished,
                   deleting, jobVars>>

\* A component evicts a reserved w for any reason: preemption, PodsReady
\* timeout, a Retry check, or a stopped queue. Evicted=True, the checks go
\* back to Pending, the quota stays reserved. Admitted does not change: it
\* becomes False only in the release write (ReleaseAfterEviction). The
\* preemption policy is not modeled, so an eviction can happen at any time.
\* Here the evictor sees the current reservation. In Kueue, the preemptor
\* selects its targets from the scheduler cache snapshot, not from the API
\* server, and it evicts the cache copy. The Controllers spec models the
\* difference (Preempt).
Evict(w) ==
    /\ reserved[w] /\ ~evicted[w] /\ ~finished[w]
    /\ evicted' = [evicted EXCEPT ![w] = TRUE]
    /\ UNCHANGED <<count, active, reserved, admission, admitted, finished,
                   deleting, jobVars>>

\* The Workload reconciler evicts an inactive Workload that is not
\* evicted. It does not examine the reservation: it also sets Evicted on
\* an inactive Workload without a reservation (workload.Evict writes the
\* condition also without status.admission).
EvictInactive(w) ==
    /\ ~active[w] /\ ~evicted[w] /\ ~finished[w]
    /\ evicted' = [evicted EXCEPT ![w] = TRUE]
    /\ UNCHANGED <<count, active, reserved, admission, admitted, finished,
                   deleting, jobVars>>

\* A user, or Kueue for a DeactivationTarget, sets spec.active=false. A
\* user can also do it for a finished Workload. Then Kueue does nothing,
\* because reconcileFinished returns first.
Deactivate(w) ==
    /\ active[w]
    /\ active' = [active EXCEPT ![w] = FALSE]
    /\ UNCHANGED <<count, reserved, admission, admitted, evicted, finished,
                   deleting, jobVars>>

\* A user sets spec.active=true again, also for a finished Workload.
Reactivate(w) ==
    /\ ~active[w]
    /\ active' = [active EXCEPT ![w] = TRUE]
    /\ UNCHANGED <<count, reserved, admission, admitted, evicted, finished,
                   deleting, jobVars>>

-----------------------------------------------------------------------------
(* Actions of the job reconciler                                           *)

\* The job reconciler tries to start the suspended Job of an admitted
\* Workload. The start succeeds (StartJob) or fails for good
\* (FailToStart).
TriesToStart(w) ==
    /\ suspended[w] /\ ~finished[w] /\ JobNotDone(w)
    /\ CanStart(w)

\* The job reconciler unsuspends the Job of an admitted Workload.
StartJob(w) ==
    /\ TriesToStart(w)
    /\ suspended' = [suspended EXCEPT ![w] = FALSE]
    /\ UNCHANGED <<wlVars, running, jobDone>>

\* The Job cannot start because of a permanent error: a conflict in
\* podset.Merge, or the API server rejects the Job as Invalid. The job
\* reconciler sets Finished (reason FailedToStart) on the admitted
\* Workload. The Job stays suspended and gets no terminal condition. The
\* cache drops the finished Workload, so its quota is free.
FailToStart(w) ==
    /\ TriesToStart(w)
    /\ finished' = [finished EXCEPT ![w] = TRUE]
    /\ UNCHANGED <<count, active, reserved, admission, admitted, evicted,
                   deleting, jobVars>>

\* The job reconciler stops the Job of an evicted, not admitted, or deleted
\* Workload.
\* For batch/v1, Job.Stop does three API writes: (1) spec.suspend=true
\* and the stopping annotation, (2) status.startTime=nil, (3) restore the
\* PodSet info and remove the annotation. The model merges them into one
\* step, because no modeled fact changes between them:
\*   - Kueue sees the Job as suspended (Job.IsSuspended) only after write
\*     3, and reconcileEvicted releases the quota only after stopJob
\*     returns without an error. So `suspended` changes at write 3.
\*   - After write 1, the Job controller creates no Pod and can delete
\*     Pods. Fewer running Pods do not enable a Kueue step: the release
\*     still waits for write 3.
\*   - Writes 2 and 3 change only fields that the model does not track.
StopJob(w) ==
    /\ ~suspended[w] /\ JobNotDone(w) /\ ~finished[w]
    /\ evicted[w] \/ ~admitted[w] \/ deleting[w]
    /\ suspended' = [suspended EXCEPT ![w] = TRUE]
    /\ UNCHANGED <<wlVars, running, jobDone>>

\* The job reconciler releases the quota of an evicted Workload after the
\* Job stops. The Workload goes back to the queue. Evicted stays True until
\* the next reservation. The Requeued condition is not modeled: it only
\* delays the next reservation.
ReleaseAfterEviction(w) ==
    /\ evicted[w] /\ reserved[w] /\ ~finished[w] /\ JobNotDone(w)
    /\ CanRelease(w)
    /\ ClearReservation(w)
    /\ UNCHANGED <<count, active, evicted, finished, deleting, jobVars>>

\* The job reconciler sets Finished on the Workload of a done Job. The
\* conditions QuotaReserved and Admitted stay. The cache drops the
\* Workload, so its quota is free. FailToStart is the other path to
\* Finished.
MarkFinished(w) ==
    /\ jobDone[w] /\ ~finished[w]
    /\ finished' = [finished EXCEPT ![w] = TRUE]
    /\ UNCHANGED <<count, active, reserved, admission, admitted, evicted,
                   deleting, jobVars>>

\* A user deletes the Workload. The finalizer keeps the object, so the API
\* server only sets deletionTimestamp. The Job stays.
DeleteWorkload(w) ==
    /\ WorkloadDeletion
    /\ ~deleting[w] /\ ~finished[w]
    /\ deleting' = [deleting EXCEPT ![w] = TRUE]
    /\ UNCHANGED <<count, active, reserved, admission, admitted, evicted,
                   finished, jobVars>>

\* The job reconciler removes the finalizer of a deleted Workload with a
\* reservation, and the API server removes the object. The quota is free.
\* Here the object stays without a reservation. The Controllers spec also
\* marks it as gone.
ReleaseDeleted(w) ==
    /\ deleting[w] /\ reserved[w] /\ ~finished[w]
    /\ CanRemove(w)
    /\ ClearReservation(w)
    /\ UNCHANGED <<count, active, evicted, finished, deleting, jobVars>>

-----------------------------------------------------------------------------
(* Actions of the Kubernetes Job controller and the kubelet                *)

\* The Job controller creates a Pod, and the Pod runs. It creates Pods up
\* to the PodSet count (spec.parallelism of the Job).
PodStart(w) ==
    /\ ~suspended[w] /\ ~jobDone[w]
    /\ running[w] < count[w]
    /\ running' = [running EXCEPT ![w] = @ + 1]
    /\ UNCHANGED <<wlVars, suspended, jobDone>>

\* The Job controller deletes a Pod of a suspended Job. The Pod leaves
\* status.active when its deletion starts.
PodStop(w) ==
    /\ suspended[w] /\ running[w] > 0
    /\ running' = [running EXCEPT ![w] = @ - 1]
    /\ UNCHANGED <<wlVars, suspended, jobDone>>

\* The Pods of the Job complete, and the Job gets a terminal condition.
\* The Job controller can also complete a suspended Job: it deletes the
\* active Pods, and then examines the completion with active == 0. If
\* enough Pods succeeded before, the Job gets Complete. The guard
\* running[w] > 0 is an approximation of "Pods ran": the model does not
\* count succeeded Pods (see the model limits in the header).
JobComplete(w) ==
    /\ ~jobDone[w] /\ running[w] > 0
    /\ jobDone' = [jobDone EXCEPT ![w] = TRUE]
    /\ running' = [running EXCEPT ![w] = 0]
    /\ UNCHANGED <<wlVars, suspended>>

-----------------------------------------------------------------------------
(* Specification                                                           *)

\* All Workloads are finished. This is the expected terminal state. The
\* model allows it to stutter, so that TLC reports a deadlock only for a
\* state that is stuck before this point.
Done == \A w \in Workloads : finished[w]
Terminate == Done /\ UNCHANGED vars

\* The events that do not disrupt a Workload.
ProgressStep(w) ==
    \/ Reserve(w) \/ AdmitAfterChecks(w)
    \/ StartJob(w) \/ PodStart(w) \/ JobComplete(w) \/ MarkFinished(w)

\* The events that disrupt a Workload, and their cleanup steps.
DisruptionStep(w) ==
    \/ Evict(w) \/ EvictInactive(w)
    \/ Deactivate(w) \/ Reactivate(w) \/ FailToStart(w)
    \/ StopJob(w) \/ PodStop(w) \/ ReleaseAfterEviction(w)
    \/ DeleteWorkload(w) \/ ReleaseDeleted(w)

Next ==
    \/ \E w \in Workloads : ProgressStep(w) \/ DisruptionStep(w)
    \/ Terminate

Spec == Init /\ [][Next]_vars

\* Fairness for the cleanup steps: the job reconciler, the Workload
\* reconciler and the Job controller keep working. Evictions, reservations
\* and user actions get no fairness.
CleanupFairness ==
    \A w \in Workloads :
        /\ WF_vars(StopJob(w))
        /\ WF_vars(PodStop(w))
        /\ WF_vars(ReleaseAfterEviction(w))
        /\ WF_vars(MarkFinished(w))
        /\ WF_vars(EvictInactive(w))
        /\ WF_vars(ReleaseDeleted(w))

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

TypeOK ==
    /\ count     \in [Workloads -> 1..MaxCount]
    /\ active    \in [Workloads -> BOOLEAN]
    /\ reserved  \in [Workloads -> BOOLEAN]
    /\ admission \in [Workloads -> 0..MaxCount]
    /\ admitted  \in [Workloads -> BOOLEAN]
    /\ evicted   \in [Workloads -> BOOLEAN]
    /\ finished  \in [Workloads -> BOOLEAN]
    /\ deleting  \in [Workloads -> IF WorkloadDeletion THEN BOOLEAN ELSE {FALSE}]
    /\ suspended \in [Workloads -> BOOLEAN]
    /\ running   \in [Workloads -> 0..MaxCount]
    /\ jobDone   \in [Workloads -> BOOLEAN]

\* The charged quota never exceeds the nominal quota.
\* Origin: upstream intent for the charge at reservation: there is no
\* Cohort, so there is no borrowing. Here Charged keeps the quota of an
\* inactive Workload until the release after its eviction. For
\* deactivation, that is a model requirement, not a confirmed upstream
\* intent: the scheduler cache drops an inactive Workload at once, on
\* purpose (Cache.addOrUpdateWorkloadWithoutLock: "Finished or deactivated
\* workloads should not keep ClusterQueues in-use"), and issue #7480 calls deactivation a
\* quota release. See the Controllers finding deactivation-frees-cache.
QuotaSafety == Usage <= Quota

\* The running Pods never exceed the nominal quota. This is stronger than
\* QuotaSafety: it needs the release to wait until the Job has no active
\* Pods. Terminating Pods do not count (see the scope above).
\* Origin: upstream intent for eviction and preemption: reconcileEvicted
\* keeps the quota until the Job stops, and PR #15661 fixed a violation
\* for elastic jobs. For deactivation: a model requirement, for the same
\* reason as QuotaSafety (addOrUpdateWorkloadWithoutLock, issue #7480). For deletion: a
\* model requirement by analogy with eviction. No upstream text says that a
\* deleted Workload keeps its quota until the Job stops.
CapacitySafety == RunningPods <= Quota

\* Pods run only while the quota of their Workload is charged, and only up
\* to the admitted count.
\* Origin: upstream intent.
RunOnlyWithinAdmission ==
    \A w \in Workloads :
        running[w] > 0 => Charged(w) /\ running[w] <= admission[w]

\* A Job runs only for an admitted Workload, or while Kueue stops it after
\* an eviction.
\* Origin: upstream intent.
RunOnlyWhenAdmitted ==
    \A w \in Workloads :
        ~suspended[w] /\ ~jobDone[w] => Charged(w) /\ (admitted[w] \/ evicted[w])

\* The conditions of a Workload agree with each other. Finished does not
\* need a done Job: FailToStart sets Finished for a Job that never ran.
\* Origin: upstream intent (QuotaReserved and status.admission are written
\* together; Admitted needs QuotaReserved).
ConditionsConsistent ==
    \A w \in Workloads :
        /\ admitted[w] => reserved[w]
        /\ reserved[w] <=> admission[w] # 0

\* The lemmas of IndInv that a broken inductive configuration removes
\* (MCLifecycle: NoLemma). Each one is true in every reachable state, and
\* IndInv is not inductive without it.

\* Without it, a reserved Workload with an admission below its count can
\* start more Pods than admitted
\* (MCLifecycle.broken-inductive-lemma.cfg).
AdmissionLemma(w) == reserved[w] => admission[w] = count[w]

\* Without it, MarkFinished can finish a Workload whose done Job still has
\* running Pods (MCLifecycle.broken-inductive-jobdone-lemma.cfg).
JobDoneLemma(w) == jobDone[w] => running[w] = 0

\* A suspended Job with running Pods belongs to an evicted or deleted
\* Workload. Without it, FailToStart can finish a Workload whose suspended
\* Job still has running Pods
\* (MCLifecycle.broken-inductive-stopping-lemma.cfg).
DrainLemma(w) == suspended[w] /\ running[w] > 0 => evicted[w] \/ deleting[w]

\* An inductive invariant: it holds in Init, and every step from a state
\* that satisfies it reaches a state that satisfies it.
\* MCLifecycle.inductive.cfg checks this. The extra conjuncts are lemmas
\* that the proof needs. A deleted Workload without a reservation can have
\* a done Job: Kueue removes the finalizer before it examines the Job
\* (reconcileDeletedWorkload comes before reconcileFinishedJob).
IndInv ==
    /\ TypeOK
    /\ QuotaSafety
    /\ RunOnlyWithinAdmission
    /\ RunOnlyWhenAdmitted
    /\ ConditionsConsistent
    /\ \A w \in Workloads :
        /\ AdmissionLemma(w)
        /\ Pending(w) => /\ running[w] = 0
                         /\ suspended[w] \/ jobDone[w]
                         /\ jobDone[w] => deleting[w]
        /\ JobDoneLemma(w)
        /\ DrainLemma(w)

-----------------------------------------------------------------------------
(* Properties of steps                                                     *)

\* A finished Workload stays finished and never gets a new reservation.
\* Origin: upstream intent (Finished is never cleared).
FinishedIsTerminal ==
    [][\A w \in Workloads :
          finished[w] => finished'[w] /\ (reserved'[w] => reserved[w])]_vars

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

\* The quota of w is uncharged only when its Job has no running Pods.
\* Origin: upstream intent (reconcileEvicted).
UnchargeOnlyWhenDrained ==
    [][\A w \in Workloads : Charged(w) /\ ~Charged(w)' => running[w] = 0]_vars

-----------------------------------------------------------------------------
(* Temporal properties                                                     *)

\* Under FairSpec: an evicted Workload eventually frees its quota.
\* Origin: upstream intent.
EvictionCompletes ==
    \A w \in Workloads : (Charged(w) /\ evicted[w]) ~> ~Charged(w)

\* Under FairSpec: the quota of a done Job is eventually free.
\* Origin: upstream intent.
JobCompletionFreesQuota ==
    \A w \in Workloads : jobDone[w] ~> ~Charged(w)

\* Under FairSpec: if a Workload stays inactive, its quota is eventually
\* free for good.
\* Origin: upstream intent.
DeactivationFreesQuota ==
    \A w \in Workloads : <>[]~active[w] => <>[]~Charged(w)

\* Under FairSpec: a deleted Workload eventually frees its quota.
\* Origin: upstream intent (the job reconciler removes the finalizer of a
\* deleted Workload, reconcileDeletedWorkload).
DeletionFreesQuota ==
    \A w \in Workloads : deleting[w] ~> ~Charged(w)

\* Under ProgressSpec: without disruptions, every Workload finishes, also
\* when the Workloads compete for quota.
\* Origin: model assumption (each Job completes once it runs).
Progress == <>Done

=============================================================================
