----------------------------- MODULE Controllers -----------------------------
(***************************************************************************)
(* The Kueue controllers: level 2 of the model.                            *)
(*                                                                         *)
(* Lifecycle states the contract. In Lifecycle, every component sees the   *)
(* current state, and the scheduler reserves quota in one step. This spec  *)
(* splits the state into what each component sees and writes:              *)
(*                                                                         *)
(*   - The API server holds the Workload and the Job. The variables with   *)
(*     the same names as in Lifecycle have the same meaning.               *)
(*   - The scheduler cache and the queue are in memory. The Workload event *)
(*     handler updates them after a write to the Workload.                 *)
(*   - The scheduler assumes a Workload in the cache first. A goroutine    *)
(*     then sends the admission patch. The patch can fail.                 *)
(*   - A Workload that does not fit goes to the inadmissible list of the   *)
(*     ClusterQueue. Some events of other Workloads move it back.          *)
(*   - The job reconciler releases the quota when status.active of the Job *)
(*     is 0. The Job controller writes status.active after the Pods change.*)
(*                                                                         *)
(* The spec must refine Lifecycle: every step is a step of Lifecycle, or   *)
(* changes no variable of Lifecycle. TLC checks this as the property       *)
(* ContractSpec.                                                           *)
(*                                                                         *)
(* With the default gates (WorkloadRequestUseMergePatch is off), every     *)
(* status write of Kueue to a Workload is a Server-Side Apply (SSA) with   *)
(* the field manager kueue-admission and ForceOwnership. The scheduler     *)
(* writes without a resourceVersion, from its own copy of the Workload:    *)
(* the write applies also when the Workload changed after the copy, and    *)
(* it sets all admission conditions to the values of the copy.             *)
(*                                                                         *)
(* Open findings. The code differs from the contract in the cases below.   *)
(* The spec models the code. The correct configurations turn each case off *)
(* (with an override from MCControllers.tla, or with a constant set to     *)
(* FALSE). A finding configuration keeps the code behavior of one case and *)
(* must fail. The reports are drafts in findings/.                         *)
(*   1. DropFromCache, for a reserved Workload: the event handler removes  *)
(*      an inactive Workload from the cache before its Job stops.          *)
(*      Override: DropFromCacheKeepReserved. Configuration:                *)
(*      finding-deactivation-frees-cache.                                  *)
(*   2. PatchApplies: an SSA of the scheduler from its copy also applies   *)
(*      to a Workload that became inactive after the scheduler took it     *)
(*      from the queue. The admission patch then reserves quota for an     *)
(*      inactive Workload, and removes its Evicted condition.              *)
(*      Override: PatchAppliesIfActive. Configuration:                     *)
(*      finding-patch-reserves-inactive.                                   *)
(*   3. AmbiguousErrors: the scheduler removes the assumed Workload from   *)
(*      the cache when the patch fails, also when the API server committed *)
(*      the patch. Then the scheduler can overcommit. Later, a pop of the  *)
(*      old pending copy that does not fit (RejectNoFit) removes the       *)
(*      committed reservation without an eviction, also while the Job      *)
(*      runs. Constant. Configurations: finding-ambiguous-patch-error,     *)
(*      finding-ambiguous-patch-nofit.                                     *)
(*   4. JobStatusLag: the job reconciler reads status.active, which the    *)
(*      Job controller updates later than the Pods. Constant.              *)
(*      Configuration: finding-job-status-lag.                             *)
(*   5. EvictInFlight: the preemptor evicts an assumed Workload from its   *)
(*      cache copy. The eviction write also writes the reservation, and    *)
(*      the late admission patch reserves the quota again without a quota  *)
(*      check. Constant. Configuration: finding-evict-in-flight.           *)
(*   6. DropFromCache, for a pending Workload: the event handler removes   *)
(*      the assumed entry of a Workload that becomes inactive while its    *)
(*      admission patch is in flight. If the user reactivates it before    *)
(*      the patch commits, the cache does not charge the reservation.      *)
(*      Override: DropFromCacheKeepAssumed, together with                  *)
(*      RequeueOnPatchFailAlways (a fix that keeps the assumed entry must  *)
(*      also requeue the inadmissible Workloads when the patch fails;      *)
(*      broken-patch-fail-no-requeue shows why). Configuration:            *)
(*      finding-reactivation-during-patch.                                 *)
(*   7. TerminatingPods: status.active does not count terminating Pods,    *)
(*      so Kueue releases the quota while Pods terminate. This breaks no   *)
(*      contract rule (the contract does not count terminating Pods). It   *)
(*      breaks the model requirement PodCapacitySafety. Constant.          *)
(*      Configuration: finding-terminating-pods. The correct configuration *)
(*      MCControllers.terminating.cfg checks all other properties with     *)
(*      TerminatingPods = TRUE.                                            *)
(*   8. FinalizerRemovable: the job reconciler removes the finalizer of a  *)
(*      deleted Workload right after it suspends the Job. It does not wait *)
(*      for the Pods. The delete event frees the quota in the cache while  *)
(*      the Pods run. Override: FinalizerRemovableIfDrained.               *)
(*      Configuration: finding-workload-deletion. Constant:                *)
(*      WorkloadDeletion.                                                  *)
(*   9. CQAcceptsAssume: the scheduler assumes a Workload in a            *)
(*      ClusterQueue that became terminating after the pop. The            *)
(*      ClusterQueue reconciler                                            *)
(*      saw an empty cache and removed the finalizer, so the reservation   *)
(*      commits into a deleted ClusterQueue. Override:                     *)
(*      CQAcceptsAssumeIfActive. Configuration: finding-cq-deletion.       *)
(*      Constant: CQDeletion. It breaks the model rule                     *)
(*      NoReservationInDeletedCQ, not a contract rule.                     *)
(*  10. PreemptDT: the preemptor evicts a Workload from its stale cache    *)
(*      copy. The SSA write removes the DeactivationTarget condition that  *)
(*      the Workload reconciler wrote after the copy, so the Workload is   *)
(*      not deactivated. Override: PreemptKeepsDT. Configuration:          *)
(*      finding-stale-preemption. Constant: WaitForPodsReady. It breaks    *)
(*      the model rule DeactivationTargetKept, not a contract rule.        *)
(*                                                                         *)
(* Model limits (each one removes behaviors, so TLC can miss an issue):    *)
(*   1. The Workload event handler handles each write to a Workload before *)
(*      the next write to the same Workload. In Kueue, the informer can    *)
(*      deliver two updates before the handler runs for the first one.     *)
(*      Exception: RejectNoFit writes from a stale copy, also when an      *)
(*      event is not handled yet. Then the handler handles the composition *)
(*      of the two writes. Only after PatchCommitsWithError (finding 3)    *)
(*      does RejectNoFit remove a committed reservation. Kueue then gets   *)
(*      two events (pending to reserved, reserved to pending): it moves w  *)
(*      to the heap and requeues the inadmissible Workloads. The handler   *)
(*      of the model sees pending to pending: w stays inadmissible, and no *)
(*      requeue happens. No result changes: the correct configurations     *)
(*      set AmbiguousErrors to FALSE and do not reach this state (lemma    *)
(*      'queue = "heap" => pending \/ (charged /\ cache # "none" ...)').    *)
(*      The finding configurations of finding 3 already fail: the steps    *)
(*      that the model misses change only the queue, after the reservation *)
(*      is gone.                                                           *)
(*   2. The job reconciler and the Workload reconciler read the current    *)
(*      state. In Kueue, they read an informer cache, which can be stale.  *)
(*      The queue manager reads the informer when it requeues a Workload:  *)
(*      while an event is not handled, the model allows the result of the  *)
(*      old object and of the new object. It does not keep the old object. *)
(*   3. One admission patch per Workload is in flight at a time. In Kueue, *)
(*      after a deactivation and a reactivation, the queue can give the    *)
(*      Workload to the scheduler again while its first patch is in        *)
(*      flight.                                                            *)
(*   4. The scheduler snapshot is the current cache. Exception: with       *)
(*      CQDeletion, the scheduler pops a Workload (Pop: the heads, the     *)
(*      snapshot and the quota check) and assumes it (Assume) in two       *)
(*      steps. The other steps of the cycle stay one step.                 *)
(*   5. The liveness properties use two Workloads. The safety properties   *)
(*      also use three (MCControllers.three.cfg).                          *)
(*   6. The queue: BestEffortFIFO only. Only the Workload event handler    *)
(*      moves inadmissible Workloads back (finished, inactive, back to     *)
(*      pending). In Kueue, a worker moves them some time after the        *)
(*      request; the model moves them at once. The other triggers          *)
(*      (changes of a ClusterQueue, a ResourceFlavor, an AdmissionCheck,   *)
(*      the retry time of the configurable preemption) and the requeue     *)
(*      backoff are out of scope. No periodic timer moves them back (see   *)
(*      RequeueOnPatchFail). SchedulingEquivalenceHashing                  *)
(*      (Beta, on by default) is out of scope: a NoFit does not move the   *)
(*      Workloads with the same scheduling hash to the inadmissible list.  *)
(*      In this scope, two Workloads with the same count have the same     *)
(*      hash, so the model misses some waits in the inadmissible list.     *)
(*   7. The writes from a stale copy (the admission patch, RejectNoFit,    *)
(*      EvictAssumed) do not change Finished. The SSA also applies the     *)
(*      Finished condition of the copy. If the copy does not have Finished *)
(*      and the Workload in the API server is finished, the write can      *)
(*      remove Finished (medium confidence, not tested). The model does    *)
(*      not reach this state: with model limit 1, the handler handles the  *)
(*      Finished write first, and a patch in flight belongs to a pending   *)
(*      Workload. In the same way, only PreemptStale changes               *)
(*      DeactivationTarget from a copy: the other writes from a copy keep  *)
(*      the value of the API server.                                       *)
(*   8. The model does not track the AdmissionCheck states. See            *)
(*      WriteReservation.                                                  *)
(*   9. With TerminatingPods, the Pods that a suspended Job deletes in the *)
(*      step JobComplete do not terminate first (as in Lifecycle, the step *)
(*      deletes them and completes the Job).                               *)
(*  10. Workload deletion: the job reconciler does not create a new        *)
(*      Workload for a Job without a Workload (handleJobWithNoWorkload).   *)
(*      StopJob succeeds at once. For a batch/v1 Job with the              *)
(*      kube-apiserver gate MutableSchedulingDirectivesForSuspendedJobs on *)
(*      (Beta, on by default from Kubernetes 1.36), the restore write of   *)
(*      Job.Stop fails while status.active > 0, so the finalizer stays     *)
(*      until status.active = 0 (finding 8 then does not occur). The gate  *)
(*      does not help other integrations (JobSet, Pod groups) on any       *)
(*      version.                                                           *)
(*  11. ClusterQueue deletion: one ClusterQueue. It is not created again.  *)
(*      The stop policy (Hold, HoldAndDrain) is out of scope.              *)
(*  12. WaitForPodsReady: backoffLimitCount = 0 only, so a PodsReady       *)
(*      timeout sets DeactivationTarget and never evicts. The model does   *)
(*      not track PodsReady (a timeout can happen at any time for an       *)
(*      admitted Workload), requeueState, the backoff, or Requeued.        *)
(*      PreemptStale covers only a stale copy whose single unhandled write *)
(*      is the DeactivationTarget write.                                   *)
(*                                                                         *)
(* Deadlock check: in Spec and FairSpec, every state has a successor. For  *)
(* each w that is not gone, HandleEvent(w) is enabled if stale[w], and     *)
(* Deactivate(w) or Reactivate(w) is enabled if ~stale[w]. Done includes   *)
(* the gone Workloads. So TLC never reports a deadlock                     *)
(* there, also when a Workload waits for good. Only the progress           *)
(* configuration gets a useful deadlock check. InadmissibleRetried and     *)
(* the other liveness properties check the waits.                          *)
(*                                                                         *)
(* Scope: the same as Lifecycle (one ClusterQueue, one resource, one       *)
(* PodSet, batch/v1 Jobs).                                                 *)
(*                                                                         *)
(* Kueue ref: kubernetes-sigs/kueue                                        *)
(*   228b26ad08dacbf52323bf1e0847acd7a78bf6e7 (main, 2026-12-20).          *)
(* Kubernetes: k8s.io/kubernetes v1.37.4 (the version in go.mod).          *)
(* Feature gates: the defaults of that ref.                                *)
(* Wiki (background; the code is the truth):                               *)
(*   https://github.com/reruno/kueue-llm-wiki/blob/main/wiki/              *)
(*   scheduler-internals.md and workload-lifecycle.md                      *)
(*                                                                         *)
(* Comments: "Origin:" as in Lifecycle. The fields @code, @env, @writes  *)
(* and @not-modeled in the line comments link this spec to the Kueue code *)
(* (see docs/annotations.md). Lifecycle is the contract and has no links.  *)
(***************************************************************************)

\* The Kueue code below writes a fact of this spec, and the spec has no
\* step for it on purpose. The drift tool does not report these writers.
\* @not-modeled: pkg/controller/core.WorkloadPriorityClassReconciler.Reconcile:
\*       the model has no priorities.
\* @not-modeled: pkg/controller/core.WorkloadReconciler.handleCreate: the
\*       model starts with each Workload in the queue (Init). It has no step
\*       for the creation of a Workload.
\* @not-modeled: pkg/controller/core.deviceClassHandler.reconcileWorkloads:
\*       the model has no DRA.
\* @not-modeled: pkg/controller/core.resourceUpdatesHandler.queueReconcileForPending:
\*       the model has no LimitRange and no RuntimeClass.
\* @not-modeled: pkg/controller/failurerecovery.TerminatingPodReconciler.Reconcile:
\*       the model has no step for the failure recovery of terminating Pods.
\* @not-modeled: pkg/controller/jobs/job.multiKueueAdapter.DeleteRemoteObject:
\*       the model has no MultiKueue.
\* @not-modeled: pkg/controller/jobs/job.multiKueueAdapter.SyncJob: the model
\*       has no MultiKueue.
\* @not-modeled: pkg/controller/jobframework.evictPodForReclaim: the model has
\*       no partial preemption.
\* The packages below are out of the scope of the model. The drift tool does
\* not follow calls into them or into their subpackages. A package that a
\* @code field names stays in the scope (pkg/controller/jobs/job).
\* @not-modeled: pkg/controller/jobs: the model has only batch/v1 Jobs.
\* @not-modeled: pkg/controller/admissionchecks: the AdmissionChecks of the
\*       model are abstract.
\* @not-modeled: pkg/controller/tas: the model has no TAS.
\* @not-modeled: pkg/controller/jobframework/tas: the model has no TAS.
\* @not-modeled: pkg/util/tas: the model has no TAS.
\* @not-modeled: pkg/controller/concurrentadmission: the model has no
\*       Concurrent Admission.
\* @not-modeled: pkg/controller/elasticjobs: the model has no elastic jobs.
\* @not-modeled: pkg/workloadslicing: the model has no WorkloadSlices.
\* @not-modeled: pkg/controller/core/dqo: the model has no Dynamic Quota
\*       Orchestration.
\* @not-modeled: pkg/util/dqo: the model has no Dynamic Quota Orchestration.
\* @not-modeled: pkg/dra: the model has no DRA.
\* @not-modeled: pkg/util/dra: the model has no DRA.
\* @not-modeled: pkg/cache/scheduler/dra: the model has no DRA.
\* @not-modeled: pkg/debugger: debug code, not a controller.
\* @not-modeled: pkg/util/testing: test helpers.
\* @not-modeled: pkg/util/testingjobs: test helpers.

EXTENDS Naturals, FiniteSets, KueueUtils

CONSTANTS
    Workloads,        \* The Workloads. Each one belongs to its own Job.
    Quota,            \* The nominal quota of the ClusterQueue, in Pods.
    MaxCount,         \* The largest Pod count of one Workload.
    AdmissionChecks,  \* TRUE if the ClusterQueue has AdmissionChecks.
    PatchErrors,      \* TRUE if the admission patch can fail, and the API
                      \* server did not commit it.
    AmbiguousErrors,  \* TRUE if the admission patch can return an error
                      \* although the API server committed it (a timeout).
    JobStatusLag,     \* TRUE if the Job controller writes status.active in
                      \* a later step than the Pod change.
    EvictInFlight,    \* TRUE if the preemptor can evict a Workload that the
                      \* scheduler assumed, before the admission patch
                      \* commits.
    TerminatingPods,  \* TRUE if a deleted Pod terminates for some time (a
                      \* grace period) before it is gone.
    WorkloadDeletion, \* TRUE if a user can delete a Workload object while
                      \* its Job stays (see Lifecycle).
    CQDeletion,       \* TRUE if a user can delete the ClusterQueue. Then the
                      \* scheduler pops and assumes a Workload in two steps
                      \* (Pop, Assume).
    WaitForPodsReady  \* TRUE if WaitForPodsReady is on with
                      \* requeuingStrategy.backoffLimitCount = 0: a PodsReady
                      \* timeout sets DeactivationTarget.

ASSUME
    /\ Workloads # {}
    /\ Quota \in Nat \ {0}
    /\ MaxCount \in 1..Quota
    /\ AdmissionChecks \in BOOLEAN
    /\ PatchErrors \in BOOLEAN
    /\ AmbiguousErrors \in BOOLEAN
    /\ JobStatusLag \in BOOLEAN
    /\ EvictInFlight \in BOOLEAN
    /\ TerminatingPods \in BOOLEAN
    /\ WorkloadDeletion \in BOOLEAN
    /\ CQDeletion \in BOOLEAN
    /\ WaitForPodsReady \in BOOLEAN

QueueStates == {"none", "heap", "inadm", "nom", "out"}
CacheStates == {"none", "assumed", "synced"}
CQObjStates == {"live", "deleting", "gone"}
CQMemStates == {"active", "terminating", "none"}

VARIABLES
    \* The Workload object in the API server (see Lifecycle).
    \* @writes: api kueue.x-k8s.io/Workload
    count,         \* count[w]: spec.podSets[0].count.
    active,        \* active[w]: spec.active.
    reserved,      \* reserved[w]: QuotaReserved=True.
    admission,     \* admission[w]: the Pod count in status.admission; 0 if unset.
    admitted,      \* admitted[w]: Admitted=True.
    evicted,       \* evicted[w]: Evicted=True.
    finished,      \* finished[w]: Finished=True.
    deleting,      \* deleting[w]: metadata.deletionTimestamp is set (see
                   \* Lifecycle).
    gone,          \* gone[w]: the Workload object does not exist: Kueue
                   \* removed its finalizer. The Job stays.
    dt,            \* dt[w]: DeactivationTarget=True.
    \* The Job object of w.
    \* @writes: api batch/Job
    suspended,     \* suspended[w]: spec.suspend of the Job.
    jobDone,       \* jobDone[w]: the Job has a terminal condition.
    statusActive,  \* statusActive[w]: status.active of the Job, as the Job
                   \* controller last wrote it.
    \* The Pods of the Job.
    \* @writes: api core/Pod
    running,       \* running[w]: the active Pods: created and not terminating.
    terminating,   \* terminating[w]: the deleted Pods of the Job that are
                   \* not gone yet. Always 0 if TerminatingPods is FALSE.
    \* The Kueue scheduler, in memory. The queue manager:
    \* @writes: call pkg/cache/queue.Manager.AddOrUpdateWorkload
    \* @writes: call pkg/cache/queue.Manager.AddOrUpdateWorkloadWithoutLock
    \* @writes: call pkg/cache/queue.Manager.RequeueWorkload
    \* @writes: call pkg/cache/queue.Manager.DeleteWorkload
    \* @writes: call pkg/cache/queue.Manager.DeleteAndForgetWorkload
    \* @writes: call pkg/cache/queue.Manager.UpdateUnadmittedWorkload
    \* @writes: call pkg/cache/queue.Manager.RemoveUnadmittedWorkload
    \* @writes: call pkg/cache/queue.Manager.Heads
    \* @writes: call pkg/cache/queue.Manager.QueueAssociatedInadmissibleWorkloadsAfter
    queue,         \* queue[w]: "heap": the scheduler can pop w.
                   \*   "nom": the scheduler popped w in this cycle and
                   \*   did not assume it yet (only with CQDeletion).
                   \*   "inadm": w is in the inadmissible list. The
                   \*   scheduler does not pop it until an event moves it
                   \*   back to the heap.
                   \*   "out": the scheduler popped w, and the queue keeps
                   \*   the checkout until the patch result or the event.
                   \*   "none": w is not in the queue.
    \* The scheduler cache:
    \* @writes: call pkg/cache/scheduler.Cache.AddOrUpdateWorkload
    \* @writes: call pkg/cache/scheduler.Cache.UpdateWorkloadIfUnchanged
    \* @writes: call pkg/cache/scheduler.Cache.DeleteWorkload
    \* @writes: call pkg/cache/scheduler.Cache.ForgetWorkload
    \* @writes: call pkg/cache/scheduler.Cache.DeleteWorkloadIfUnchanged
    cache,         \* cache[w]: "assumed": the scheduler assumed w.
                   \*   "synced": the event handler added w.
                   \*   "none": the cache does not charge w.
    \* @writes: none: the model tracks the admission patch that the
    \*       goroutine of Scheduler.admit sends.
    inflight,      \* inflight[w]: the admission patch of w is in flight.
    \* @writes: none: the informer of Kueue keeps the copy, and the event
    \*       handler gives it to the cache and the queue (HandleEvent).
    dtCopy,        \* dtCopy[w]: DeactivationTarget in the cache copy of w,
                   \* the object that the event handler last handled.
    \* @writes: none: the model tracks the writes that the event handler
    \*       did not handle yet.
    stale,         \* stale[w]: the API server has a write to w that the
                   \* Workload event handler did not handle yet.
    \* The ClusterQueue.
    \* @writes: api kueue.x-k8s.io/ClusterQueue
    cqObj,         \* cqObj: the ClusterQueue object in the API server.
                   \*   "live", "deleting" (deletionTimestamp is set, the
                   \*   finalizer stays), "gone" (Kueue removed the
                   \*   finalizer).
    \* The ClusterQueue in the memory of Kueue.
    \* @writes: call pkg/cache/scheduler.Cache.TerminateClusterQueue
    \* @writes: call pkg/cache/scheduler.Cache.DeleteClusterQueue
    \* @writes: call pkg/cache/queue.Manager.DeleteClusterQueue
    cqMem          \* cqMem: the ClusterQueue in the scheduler cache and in
                   \*   the queue manager. "active", "terminating"
                   \*   (TerminateClusterQueue), "none" (the delete event
                   \*   removed it).

wlVars    == <<count, active, reserved, admission, admitted, evicted, finished,
              deleting, gone, dt>>
jobVars   == <<suspended, running, jobDone, statusActive, terminating>>
schedVars == <<queue, cache, inflight, dtCopy>>
cqVars    == <<cqObj, cqMem>>
vars      == <<wlVars, jobVars, schedVars, stale, cqVars>>

\* The variables that Lifecycle does not have, except stale. A step that
\* reuses a step of Lifecycle keeps them unchanged, and WriteWorkload
\* changes stale.
codeVars  == <<gone, dt, statusActive, terminating, schedVars, cqVars>>

\* The contract. All its constants and variables have the same names here,
\* so the refinement mapping is the identity on them.
Contract == INSTANCE Lifecycle

-----------------------------------------------------------------------------
(* Derived facts                                                           *)

\* The quota of w counts in the API server: the contract view.
Charged(w) == reserved[w] /\ ~finished[w]

\* The quota that the ClusterQueue uses in the API server.
Usage == SumOver(admission, {w \in Workloads : Charged(w)})

\* The Pods that run, over all Jobs.
RunningPods == SumOver(running, Workloads)

\* The Pods that terminate, over all Jobs.
TerminatingPodsTotal == SumOver(terminating, Workloads)

\* w waits for a reservation.
Pending(w) == ~reserved[w] /\ ~finished[w]

\* w can be in the queue.
\* @code: pkg/workload.IsAdmissible
\* Note: IsAdmissible examines DeletionTimestamp.IsZero() (PR #21023).
Admissible(w) == active[w] /\ Pending(w) /\ ~deleting[w]

\* The quota that the scheduler cache charges for each Workload. The count
\* never changes, so the cache charges the count of w.
CacheCharge == [w \in Workloads |-> IF cache[w] = "none" THEN 0 ELSE count[w]]

\* The quota that the scheduler sees as used.
CacheUsage == SumOver(CacheCharge, Workloads)

\* The free quota in the cache covers the full count of w.
\* @code: pkg/scheduler/flavorassigner.FlavorAssigner.AssignFlavors
FitsSnapshot(w) == CacheUsage + count[w] <= Quota

\* The event handler removes w from the cache.
\* @code: pkg/controller/core.WorkloadReconciler.handleUpdate
\* @code: pkg/controller/core.WorkloadReconciler.handleFinishedOrInactiveWorkload
\* @code: pkg/cache/scheduler.Cache.deleteWorkloadWithoutLock
\* @code: pkg/cache/scheduler.Cache.addOrUpdateWorkloadWithoutLock
\* Note: handleUpdate sends a finished or inactive Workload to
\*       handleFinishedOrInactiveWorkload, which calls cache.DeleteWorkload.
\*       deleteWorkloadWithoutLock removes every entry, also an assumed
\*       one. addOrUpdateWorkloadWithoutLock does not add a Workload
\*       without an active quota reservation (!HasActiveQuotaReservation).
\* Open finding 1 (a reserved Workload): the contract keeps the quota of an
\* inactive Workload charged until its Job stops. Override:
\* DropFromCacheKeepReserved.
\* Open finding 6 (a pending Workload with an assumed entry): the patch
\* can commit after a reactivation, and then the cache does not charge the
\* reservation. Override: DropFromCacheKeepAssumed, with
\* RequeueOnPatchFailAlways.
DropFromCache(w) == finished[w] \/ ~active[w]

\* What the event handler does with the cache entry of a pending Workload.
\* For an update from pending to pending, the handler does not change the
\* cache, so the assumed entry of the scheduler stays. For an update back
\* to pending, the handler deletes the entry.
\* @code: pkg/controller/core.WorkloadReconciler.handlePendingWorkload
\* @code: pkg/controller/core.WorkloadReconciler.handleBackToPendingWorkload
\* Note: handlePendingWorkload updates only the queue, so the assumed entry
\*       stays. handleBackToPendingWorkload calls cache.DeleteWorkload.
CacheOnPending(w) == IF cache[w] = "assumed" THEN "assumed" ELSE "none"

\* The cache entry of w after the event handler handles the last write. The
\* delete event of w removes every entry, also an assumed one. The cache
\* adds no Workload to a ClusterQueue that it removed.
\* @code: pkg/controller/core.WorkloadReconciler.handleDelete
\* @code: pkg/cache/scheduler.Cache.addOrUpdateWorkloadWithoutLock
\* Note: handleDelete calls cache.ForgetWorkload ("Delete from cache
\*       unconditionally"). addOrUpdateWorkloadWithoutLock returns
\*       ErrCqNotFound for a ClusterQueue that the cache removed.
CacheAfterEvent(w) ==
    IF gone[w] \/ cqMem = "none" THEN "none"
    ELSE IF DropFromCache(w) THEN "none"
    ELSE IF reserved[w] THEN "synced"
    ELSE CacheOnPending(w)

\* The event of w makes the queue move the inadmissible Workloads back to
\* the heap: w is deleted, finished or inactive, or w goes back to pending. A cache
\* entry "synced" of a Workload without a reservation shows that the last
\* handled state of w had a reservation.
\* @code: pkg/controller/core.WorkloadReconciler.handleFinishedOrInactiveWorkload
\* @code: pkg/controller/core.WorkloadReconciler.handleBackToPendingWorkload
\* @code: pkg/controller/core.WorkloadReconciler.handleDelete
\* @code: pkg/cache/queue.Manager.QueueAssociatedInadmissibleWorkloadsAfter
\* @code: pkg/cache/queue.queueInadmissibleWorkloads
\* Note: handleFinishedOrInactiveWorkload and handleBackToPendingWorkload
\*       both call QueueAssociatedInadmissibleWorkloadsAfter.
\* An update from pending to pending or to reserved does not move them.
RequeuesInadmissible(w) ==
    gone[w] \/ finished[w] \/ ~active[w] \/ (~reserved[w] /\ cache[w] = "synced")

\* The queue entry of w after the event handler handles the last write.
\* The queue does not push a Workload that the scheduler checked out. An
\* inadmissible Workload stays inadmissible if its spec and its Evicted
\* condition did not change. A Workload that the scheduler popped in this
\* cycle ("nom") stays with the scheduler. The queue manager adds no
\* Workload to a ClusterQueue that it removed.
\* @code: pkg/controller/core.WorkloadReconciler.handleUpdate
\* @code: pkg/cache/queue.ClusterQueue.PushOrUpdate
\* Note: PushOrUpdate examines HasInflight and UpdateInadmissible.
QueueAfterEvent(w) ==
    IF queue[w] = "nom" THEN "nom"
    ELSE IF ~Admissible(w) \/ cqMem = "none" THEN "none"
    ELSE IF queue[w] = "out" THEN "out"
    ELSE IF queue[w] = "inadm" /\ ~RequeuesInadmissible(w) THEN "inadm"
    ELSE "heap"

\* An SSA of the scheduler from its copy of w applies to the current
\* Workload in the API server. With the default gates, the write is a
\* Server-Side Apply without a resourceVersion, and WithRetryOnConflict has
\* no effect on it. metadata.generation in the apply is not a
\* precondition. So a change of spec.active after the pop does not stop
\* the write. (With WorkloadRequestUseMergePatch on, the merge patch
\* retries on conflict and applies the update to the new object, with the
\* same result.) The admission patch and the eviction of an assumed
\* Workload (EvictAssumed) use it.
\* @code: pkg/scheduler.Scheduler.patchWorkloadAdmission
\* @code: pkg/workload/patching.patchStatus
\* @code: pkg/workload/patching.baseSSAWorkload
\* Note: patchWorkloadAdmission uses WithLooseOnApply. baseSSAWorkload
\*       sets no resourceVersion if the write is not strict.
\* Evidence: local test, not upstream: TestModelFindingPatchReservesInactive
\*       (pkg/scheduler/model_findings_test.go, envtest with a real
\*       kube-apiserver).
\* Open finding 2: the contract never reserves quota for an inactive
\* Workload. Override: PatchAppliesIfActive.
PatchApplies(w) == TRUE

\* The job reconciler sees the Job as stopped.
\* @code: pkg/controller/jobframework.JobReconciler.reconcileEvicted
\* @code: pkg/controller/jobs/job.Job.IsActive
\* Note: reconcileEvicted waits for !job.IsActive(). IsActive is
\*       status.active != 0. status.active does not count terminating
\*       Pods (Kubernetes Job controller, Controller.syncJob:
\*       job.Status.Active = active, from FilterActivePods).
JobInactive(w) == suspended[w] /\ statusActive[w] = 0

\* The Workload reconciler sets Admitted only for an active Workload. Do
\* not use the name CanAdmit: it is an operator of Lifecycle.
\* @code: pkg/controller/core.WorkloadReconciler.Reconcile
\* Note: Reconcile calls reconcileInactive before syncAdmittedCondition.
AdmitsOnlyActive(w) == active[w]

\* A write to the Workload object. The event handler must handle the
\* previous write to w first (model limit 1). A Workload that is gone gets
\* no write.
WriteWorkload(w) ==
    /\ ~stale[w] /\ ~gone[w]
    /\ stale' = [stale EXCEPT ![w] = TRUE]

\* The status.active value after a Pod change.
StatusAfter(w, n) == IF JobStatusLag THEN statusActive[w] ELSE n

\* The queue entry of w after a failed admission patch. The queue manager
\* reads the Workload from the informer. While an event of w is not
\* handled, the informer can have the old or the new object. The queue
\* manager does not requeue a Workload that is gone, or a Workload of a
\* ClusterQueue that it removed.
\* @code: pkg/cache/queue.Manager.requeueWorkloadLocked
\* @code: pkg/cache/queue.ClusterQueue.RequeueIfNotPresent
\* Note: requeueWorkloadLocked reads the informer ("The client is
\*       cached") and requeues only if workload.IsAdmissible.
\*       FailedAfterNomination is an immediate requeue
\*       (RequeueIfNotPresent).
RequeueAfterFail(w) ==
    IF gone[w] \/ cqMem = "none" THEN {"none"}
    ELSE IF stale[w] THEN {"heap", "none"}
    ELSE IF Admissible(w) THEN {"heap"} ELSE {"none"}

\* The scheduler moves the inadmissible Workloads back to the heap when it
\* removes the assumed entry of w after a failed patch. Kueue does not do
\* this. NotifyWorkloadUpdateWatchers only starts a status reconcile of
\* the ClusterQueue and of the LocalQueue. requeueAndUpdate requeues only
\* w. No timer moves the inadmissible Workloads back: the gate
\* ConfigurableInadmissibleWorkloadRequeuer (Beta, on) only sets the batch
\* period of the requeue worker, which runs only after a request.
\* With the code behavior of finding 6, Kueue does not need it: the event
\* handler removes the assumed entry of an inactive Workload and requeues
\* the inadmissible Workloads in the same step. After a plain patch error,
\* w goes back to the heap, and the scheduler uses the free quota again. A fix of finding 6 that
\* keeps the assumed entry must also requeue them here. Else a Workload
\* can wait in the inadmissible list for good while the quota is free
\* (MCControllers.broken-patch-fail-no-requeue.cfg).
\* @code: pkg/scheduler.Scheduler.admit
\* @code: pkg/cache/queue.Manager.NotifyWorkloadUpdateWatchers
\* @code: pkg/controller/core.ClusterQueueReconciler.NotifyWorkloadUpdate
\* @code: pkg/controller/core.LocalQueueReconciler.NotifyWorkloadUpdate
\* @code: pkg/scheduler.Scheduler.requeueAndUpdate
\* @code: pkg/cache/queue.WithInadmissibleWorkloadRequeuerConfig
\* Note: admit calls DeleteWorkloadIfUnchanged, then
\*       NotifyWorkloadUpdateWatchers. requeueAndUpdate calls
\*       NotifyRetryInadmissibleAfter only with e.retryAt, which only the
\*       configurable preemption sets.
\* Override for finding 6 off: RequeueOnPatchFailAlways.
RequeueOnPatchFail(w) == FALSE

\* The queue after a failed patch of w: q for w, and the inadmissible
\* Workloads move back if RequeueOnPatchFail(w) and the scheduler removes
\* the assumed entry of w.
QueueAfterFail(w, q) ==
    [v \in Workloads |->
        IF v = w THEN q
        ELSE IF RequeueOnPatchFail(w) /\ cache[w] = "assumed" /\ queue[v] = "inadm"
             THEN "heap"
             ELSE queue[v]]

\* The queue entry of w after a pop that does not fit. NoFit is not an
\* immediate requeue for BestEffortFIFO, so w goes to the inadmissible
\* list. The informer read is as in RequeueAfterFail.
\* @code: pkg/scheduler.Scheduler.requeueAndUpdate
\* @code: pkg/cache/queue.ClusterQueue.requeueIfNotPresent
\* Note: requeueAndUpdate calls RequeueWorkload.
RequeueAfterNoFit(w) ==
    IF stale[w] THEN {"inadm", "none"}
    ELSE IF Admissible(w) THEN {"inadm"} ELSE {"none"}

\* The Evicted condition in the queue copy of w. The copy is pending. If
\* the API server has a reservation, the copy is older than the
\* reservation write, and the model does not keep its Evicted value.
CopyEvicted(w) == IF reserved[w] THEN BOOLEAN ELSE {evicted[w]}

\* The job reconciler removes the finalizer of a deleted Workload when the
\* Job is suspended (or done). It does not examine status.active:
\* reconcileDeletedWorkload removes the finalizer in the same reconcile,
\* right after stopJob returns without an error. reconcileEvicted waits
\* for !job.IsActive(); this branch does not. The same shape: for a running
\* Job that stops to match its Workload, ensureMatchingWorkload stops the
\* Job (reconciler.go:1507), then deletes the Workload and removes the
\* finalizer (deleteNotMatchingWorkloads at :1513, workload.Delete).
\* @code: pkg/controller/jobframework.JobReconciler.reconcileDeletedWorkload
\* @code: pkg/controller/jobframework.JobReconciler.reconcileEvicted
\* Note: reconcileDeletedWorkload calls RemoveFinalizer right after
\*       stopJob. reconcileEvicted waits for !job.IsActive().
\* Evidence: local test, not upstream: "candidate 5a" and "candidate 5c" in
\*       test/integration/singlecluster/controller/jobs/job/
\*       model_findings_test.go (envtest): with the kube-apiserver gate
\*       MutableSchedulingDirectivesForSuspendedJobs off, the second Job
\*       starts while status.active of the first Job is 1.
\* Open finding 8: the contract releases the quota only when the Pods
\* drained (Lifecycle!CanRemove). Override: FinalizerRemovableIfDrained.
FinalizerRemovable(w) == suspended[w] \/ jobDone[w]

\* The scheduler pops w from the heap of an active ClusterQueue, and w fits
\* in the snapshot. The queue manager pops only from an active
\* ClusterQueue, and the snapshot skips an inactive one.
\* @code: pkg/scheduler.Scheduler.schedule
\* @code: pkg/cache/queue.Manager.heads
\* @code: pkg/cache/scheduler.skipInactiveCQReason
\* Note: schedule calls Heads, then Snapshot. heads examines
\*       ClusterQueueActive. The quota check is FitsSnapshot.
CanPop(w) ==
    /\ queue[w] = "heap" /\ cache[w] = "none" /\ ~inflight[w]
    /\ cqMem = "active"
    /\ FitsSnapshot(w)

\* The scheduler processes at most one head of the ClusterQueue in a cycle.
\* While a popped Workload waits for Assume, the scheduler pops no other
\* Workload.
\* @code: pkg/cache/queue.Manager.heads
\* Note: heads does one Pop for each ClusterQueue.
NoCycleInProgress == \A v \in Workloads : queue[v] # "nom"

\* The cache accepts the assumed Workload if it has the ClusterQueue. It
\* does not examine the status of the ClusterQueue, so it also accepts a
\* Workload into a terminating ClusterQueue.
\* @code: pkg/scheduler.Scheduler.assumeWorkload
\* @code: pkg/cache/scheduler.Cache.addOrUpdateWorkloadWithoutLock
\* Note: assumeWorkload calls cache.AddOrUpdateWorkload.
\*       addOrUpdateWorkloadWithoutLock fails only with ErrCqNotFound.
\* Evidence: local test, not upstream: "candidate 6" in
\*       test/integration/singlecluster/controller/jobs/job/
\*       model_findings_test.go (envtest, the scheduler held between the
\*       snapshot and the assume).
\* Open finding 9: NoReservationInDeletedCQ. Override:
\* CQAcceptsAssumeIfActive.
CQAcceptsAssume == cqMem # "none"

\* The ClusterQueue reconciler removes the finalizer of a deleted
\* ClusterQueue only if the cache has no Workload of the ClusterQueue. The
\* cache counts the assumed Workloads.
\* @code: pkg/controller/core.ClusterQueueReconciler.Reconcile
\* @code: pkg/cache/scheduler.Cache.ClusterQueueEmpty
CQFinalizerFree == \A v \in Workloads : cache[v] = "none"

\* The DeactivationTarget value that the eviction write of the preemptor
\* gives w. The preemptor evicts its cache copy of w with a Server-Side
\* Apply without a resourceVersion and with ForceOwnership. The apply has
\* all admission conditions of the copy. The field manager kueue-admission
\* owns DeactivationTarget (triggerDeactivation wrote it with the same
\* manager). So if the copy has no DeactivationTarget, the apply removes it.
\* @code: pkg/scheduler/preemption.Preemptor.IssuePreemptions
\* @code: pkg/workload/patching.admissionStatusPatch
\* @code: pkg/workload/patching.applyWorkloadStatus
\* Note: IssuePreemptions examines IsEvicted of the copy, evicts wlCopy,
\*       and uses WithEvictLooseOnApply. admissionStatusPatch applies
\*       admissionManagedConditions. applyWorkloadStatus uses
\*       ForceOwnership.
\* Evidence: local test, not upstream: "candidate 7 trace B" in
\*       test/integration/singlecluster/controller/jobs/job/
\*       model_findings_test.go (envtest, the eviction apply held).
\* Open finding 10: DeactivationTargetKept. Override: PreemptKeepsDT.
PreemptDT(w) == dtCopy[w]

-----------------------------------------------------------------------------
(* Initial state: as in Lifecycle. The event handler handled the create    *)
(* events, so every Workload is in the queue.                              *)

Init ==
    /\ count        \in [Workloads -> 1..MaxCount]
    /\ active       = [w \in Workloads |-> TRUE]
    /\ reserved     = [w \in Workloads |-> FALSE]
    /\ admission    = [w \in Workloads |-> 0]
    /\ admitted     = [w \in Workloads |-> FALSE]
    /\ evicted      = [w \in Workloads |-> FALSE]
    /\ finished     = [w \in Workloads |-> FALSE]
    /\ deleting     = [w \in Workloads |-> FALSE]
    /\ gone         = [w \in Workloads |-> FALSE]
    /\ dt           = [w \in Workloads |-> FALSE]
    /\ suspended    = [w \in Workloads |-> TRUE]
    /\ running      = [w \in Workloads |-> 0]
    /\ jobDone      = [w \in Workloads |-> FALSE]
    /\ statusActive = [w \in Workloads |-> 0]
    /\ terminating  = [w \in Workloads |-> 0]
    /\ queue        = [w \in Workloads |-> "heap"]
    /\ cache        = [w \in Workloads |-> "none"]
    /\ inflight     = [w \in Workloads |-> FALSE]
    /\ dtCopy       = [w \in Workloads |-> FALSE]
    /\ stale        = [w \in Workloads |-> FALSE]
    /\ cqObj        = "live"
    /\ cqMem        = "active"

-----------------------------------------------------------------------------
(* Actions of the Kueue scheduler                                          *)

\* With CQDeletion: the scheduler pops w, and w fits in the snapshot of an
\* active ClusterQueue. Assume comes in a later step of the same cycle.
\* @code: pkg/scheduler.Scheduler.schedule
\* @code: pkg/cache/queue.Manager.heads
\* Note: the guard CanPop has the other functions.
Pop(w) ==
    /\ CQDeletion
    /\ CanPop(w)
    /\ NoCycleInProgress
    /\ queue' = [queue EXCEPT ![w] = "nom"]
    /\ UNCHANGED <<wlVars, jobVars, cache, inflight, dtCopy, stale, cqVars>>

\* The scheduler assumes w in the cache. It starts the admission patch in a
\* goroutine. Without CQDeletion, this step also pops w (CanPop). With
\* CQDeletion, Pop came first, and the cache must accept w
\* (CQAcceptsAssume).
\* @code: pkg/scheduler.Scheduler.admit
\* @code: pkg/scheduler.Scheduler.assumeWorkload
\* Note: assumeWorkload calls cache.AddOrUpdateWorkload, then
\*       e.markAssumed. admit starts the patch in
\*       admissionRoutineWrapper.Run.
Assume(w) ==
    /\ IF CQDeletion THEN queue[w] = "nom" /\ CQAcceptsAssume
                     ELSE CanPop(w)
    /\ queue'    = [queue    EXCEPT ![w] = "out"]
    /\ cache'    = [cache    EXCEPT ![w] = "assumed"]
    /\ inflight' = [inflight EXCEPT ![w] = TRUE]
    /\ UNCHANGED <<wlVars, jobVars, dtCopy, stale, cqVars>>

\* With CQDeletion: the cache does not accept the popped w, because the
\* ClusterQueue is gone from the cache (or, with the override, terminating).
\* The admission fails, and the scheduler requeues w (an immediate requeue,
\* FailedAfterNomination). The model does not write the status of the
\* pending w here: the write changes no modeled fact.
\* @code: pkg/scheduler.Scheduler.processEntry
\* @code: pkg/scheduler.Scheduler.finishEntry
\* @code: pkg/scheduler.Scheduler.requeueAndUpdate
\* Note: processEntry handles the error of admit ("Failed to admit
\*       workload").
AssumeFails(w) ==
    /\ CQDeletion
    /\ queue[w] = "nom" /\ ~CQAcceptsAssume
    /\ \E q \in RequeueAfterFail(w) : queue' = [queue EXCEPT ![w] = q]
    /\ UNCHANGED <<wlVars, jobVars, cache, inflight, dtCopy, stale, cqVars>>

\* The scheduler pops w, but the cache already charges w. The scheduler
\* ends the checkout and does not requeue w.
\* @code: pkg/scheduler.Scheduler.dropIfAlreadyAccounted
DropAccounted(w) ==
    /\ queue[w] = "heap" /\ cache[w] # "none"
    /\ cqMem = "active" /\ NoCycleInProgress
    /\ queue' = [queue EXCEPT ![w] = "none"]
    /\ UNCHANGED <<wlVars, jobVars, cache, inflight, dtCopy, stale, cqVars>>

\* The scheduler pops w, and w does not fit in the snapshot (NoFit). The
\* scheduler requeues w to the inadmissible list, then writes the status
\* from its queue copy: QuotaReserved=False, no status.admission,
\* Admitted=False. The write is an SSA without a resourceVersion, so it
\* applies also when the copy is stale:
\*   - In the correct configurations, a Workload in the heap without a
\*     cache entry is pending, so the write changes no fact of the
\*     contract.
\*   - After PatchCommitsWithError (open finding 3), the copy is the old
\*     pending Workload. The write removes the committed reservation
\*     without an eviction (the field manager owns status.admission and
\*     the conditions), also while the Job runs. It can also set the
\*     Evicted value of the old copy (CopyEvicted).
\* This write does not need ~stale[w]: the scheduler writes from its copy
\* and does not wait for the event handler (model limit 1 is lifted for
\* this write).
\* Kueue sends the write only if the update changes the copy, and not if
\* skipStatusUpdate is set. The model always writes: an extra write of a
\* pending Workload changes no fact of the contract. Open finding 3 needs
\* a copy that changes, for example the first pop of w (no QuotaReserved
\* condition yet). In Kueue, the requeue (RequeueWorkload) and the write
\* are two steps of the scheduler. The model merges them into one step.
\* @code: pkg/scheduler.Scheduler.processEntry
\* @code: pkg/scheduler.Scheduler.requeueAndUpdate
\* @code: pkg/workload/patching.patchStatus
\* @code: pkg/workload.UnsetQuotaReservationWithCondition
\* @code: pkg/workload/patching.admissionStatusPatch
\* Note: processEntry takes this branch for mode == NoFit.
\*       requeueAndUpdate examines skipStatusUpdate, then calls
\*       PatchAdmissionStatus with WithLooseOnApply. patchStatus does not
\*       write if !updated.
\* Evidence: local test, not upstream: TestModelFindingAmbiguousPatchThenNoFit
\*       (pkg/scheduler/model_findings_test.go): on a real kube-apiserver
\*       (envtest), the write removes the committed status.admission.
RejectNoFit(w) ==
    /\ queue[w] = "heap" /\ cache[w] = "none" /\ ~inflight[w]
    /\ cqMem = "active" /\ NoCycleInProgress
    /\ ~FitsSnapshot(w)
    /\ stale'     = [stale     EXCEPT ![w] = TRUE]
    /\ reserved'  = [reserved  EXCEPT ![w] = FALSE]
    /\ admission' = [admission EXCEPT ![w] = 0]
    /\ admitted'  = [admitted  EXCEPT ![w] = FALSE]
    /\ \E e \in CopyEvicted(w) : evicted' = [evicted EXCEPT ![w] = e]
    /\ \E q \in RequeueAfterNoFit(w) : queue' = [queue EXCEPT ![w] = q]
    /\ UNCHANGED <<count, active, finished, deleting, gone, dt, jobVars, cache,
                   inflight, dtCopy, cqVars>>

\* The status write of a quota reservation: QuotaReserved, the admission,
\* and Admitted if all AdmissionChecks are Ready. It clears Evicted
\* (SetQuotaReservation sets Evicted=False if it was True).
\* The admission patch does not read the API server. It is an SSA of the
\* pending queue copy of the scheduler, and it writes all admission
\* conditions and check states of that copy. Kueue sets Admitted=True in
\* the copy only if all checks of the copy are Ready (HasAllRequiredChecks,
\* scheduler.go:1426). The model does not track the check states (model
\* limit 8): with AdmissionChecks, the checks of a pending copy are not all
\* Ready, so the write sets Admitted to False or removes the condition.
\* This also applies when the Workload in the API server has Admitted=True
\* (only after EvictAssumed). The effect is the same as in
\* Lifecycle!Reserve. DeactivationTarget does not change: a pending
\* Workload has the same value in its copy (see model limit 7).
\* @code: pkg/scheduler.Scheduler.prepareWorkload
\* @code: pkg/workload.SetQuotaReservation
\* @code: pkg/workload/patching.admissionStatusPatch
WriteReservation(w) ==
    /\ reserved'  = [reserved  EXCEPT ![w] = TRUE]
    /\ admission' = [admission EXCEPT ![w] = count[w]]
    /\ admitted'  = [admitted  EXCEPT ![w] = ~AdmissionChecks]
    /\ evicted'   = [evicted   EXCEPT ![w] = FALSE]
    /\ UNCHANGED <<count, active, finished, deleting, gone, dt>>

\* The admission patch succeeds. The assumed entry stays in the cache until
\* the event handler replaces it.
\* With the code behavior of finding 2, the patch also applies to an
\* inactive Workload. If the Workload reconciler already evicted it
\* (EvictInactive), the patch also clears Evicted: the same field manager
\* writes the condition from the copy, so the job reconciler can start the
\* Job of an inactive Workload until the next EvictInactive.
\* @code: pkg/scheduler.Scheduler.admit
\* Note: patchWorkloadAdmission returns nil.
PatchSucceeds(w) ==
    /\ inflight[w]
    /\ PatchApplies(w)
    /\ WriteWorkload(w)
    /\ WriteReservation(w)
    /\ inflight' = [inflight EXCEPT ![w] = FALSE]
    /\ UNCHANGED <<jobVars, queue, cache, dtCopy, cqVars>>

\* The admission patch fails, and the API server did not commit it. The
\* scheduler removes the assumed entry, if no event replaced it, and gives
\* w back to the queue (RequeueAfterFail). This does not move the
\* inadmissible Workloads back to the heap (RequeueOnPatchFail). The patch
\* of a Workload that is gone always fails (NotFound).
\* @code: pkg/scheduler.Scheduler.admit
\* Note: admit calls cache.DeleteWorkloadIfUnchanged, then
\*       requeueAndUpdate.
PatchFails(w) ==
    /\ inflight[w]
    /\ PatchErrors \/ ~PatchApplies(w) \/ gone[w]
    /\ inflight' = [inflight EXCEPT ![w] = FALSE]
    /\ cache'    = [cache    EXCEPT ![w] = IF @ = "assumed" THEN "none" ELSE @]
    /\ \E q \in RequeueAfterFail(w) : queue' = QueueAfterFail(w, q)
    /\ UNCHANGED <<wlVars, jobVars, dtCopy, stale, cqVars>>

\* The API server commits the admission patch, but the scheduler gets an
\* error (for example, a timeout). The scheduler handles it as a failure:
\* it removes the assumed entry, because the event did not replace it yet.
\* The queue reads its informer copy: the old, pending object (w goes back
\* to the heap if it is active) or the new, reserved object (w is not
\* requeued).
\* @code: pkg/scheduler.Scheduler.admit
\* @code: pkg/cache/queue.Manager.requeueWorkloadLocked
\* Note: admit has the comment "The write may have been committed even
\*       though the client observed an error".
\* Open finding 3: the cache does not charge w until the event handler
\* runs. The correct configurations set AmbiguousErrors = FALSE.
PatchCommitsWithError(w) ==
    /\ AmbiguousErrors
    /\ inflight[w]
    /\ PatchApplies(w)
    /\ WriteWorkload(w)
    /\ WriteReservation(w)
    /\ inflight' = [inflight EXCEPT ![w] = FALSE]
    /\ cache'    = [cache    EXCEPT ![w] = IF @ = "assumed" THEN "none" ELSE @]
    /\ \E q \in {IF active[w] THEN "heap" ELSE "none", "none"} :
           queue' = QueueAfterFail(w, q)
    /\ UNCHANGED <<jobVars, dtCopy, cqVars>>

\* The preemptor evicts w while the admission patch of w is in flight. It
\* selects its targets from the snapshot, which clones the cache, so it
\* sees the assumed entry of w. The eviction is an SSA of the cache copy,
\* without a resourceVersion: it writes the admission, QuotaReserved,
\* Admitted (if no checks) and Evicted in one write. The patch of w stays
\* in flight, and it later writes the reservation again and clears
\* Evicted. The write does not read spec.active (PatchApplies).
\* Upstream: https://github.com/kubernetes-sigs/kueue/issues/11480,
\* "Scenario 2 - Quota Oversubscription" (the fix, PR #11502, covers only
\* scenario 1).
\* @code: pkg/scheduler/preemption.Preemptor.IssuePreemptions
\* @code: pkg/scheduler/preemption.Preemptor.findCandidates
\* @code: pkg/workload.Evict
\* @code: pkg/workload/patching.admissionStatusPatch
\* Note: IssuePreemptions evicts wlCopy. findCandidates uses
\*       cq.Workloads of the snapshot.
\* Open finding 5: the late admission patch reserves the quota without a
\* quota check. The correct configurations set EvictInFlight = FALSE.
EvictAssumed(w) ==
    /\ EvictInFlight
    /\ inflight[w] /\ cache[w] = "assumed" /\ ~reserved[w] /\ ~finished[w]
    /\ PatchApplies(w)
    /\ WriteWorkload(w)
    /\ reserved'  = [reserved  EXCEPT ![w] = TRUE]
    /\ admission' = [admission EXCEPT ![w] = count[w]]
    /\ admitted'  = [admitted  EXCEPT ![w] = ~AdmissionChecks]
    /\ evicted'   = [evicted   EXCEPT ![w] = TRUE]
    /\ UNCHANGED <<count, active, finished, deleting, gone, dt, jobVars,
                   schedVars, cqVars>>

-----------------------------------------------------------------------------
(* The Workload event handler                                              *)

\* The event handler handles the last write to w. It updates the cache and
\* the queue from the Workload in the API server. If w is finished,
\* inactive, or back to pending, the queue also moves the inadmissible
\* Workloads back to the heap.
\* @code: pkg/controller/core.WorkloadReconciler.handleUpdate
\* @code: pkg/controller/core.WorkloadReconciler.handleFinishedOrInactiveWorkload
\* @code: pkg/controller/core.WorkloadReconciler.handleBackToPendingWorkload
\* @code: pkg/controller/core.WorkloadReconciler.handlePendingWorkload
\* Note: the branches of handleUpdate:
\*   - finished or inactive: queues.DeleteWorkload, cache.DeleteWorkload,
\*     requeue of the inadmissible Workloads
\*     (handleFinishedOrInactiveWorkload);
\*   - pending to reserved: queues.DeleteWorkload, cache.AddOrUpdateWorkload;
\*   - reserved to pending: cache.DeleteWorkload, the queue adds w if it is
\*     admissible, requeue of the inadmissible Workloads
\*     (handleBackToPendingWorkload);
\*   - pending to pending: the queue adds w if it is admissible
\*     (handlePendingWorkload).
HandleEvent(w) ==
    /\ stale[w]
    /\ stale' = [stale EXCEPT ![w] = FALSE]
    /\ cache' = [cache EXCEPT ![w] = CacheAfterEvent(w)]
    /\ queue' = [v \in Workloads |->
                   IF v = w THEN QueueAfterEvent(w)
                   ELSE IF RequeuesInadmissible(w) /\ queue[v] = "inadm"
                        THEN "heap"
                        ELSE queue[v]]
    /\ dtCopy' = [dtCopy EXCEPT ![w] = dt[w]]
    /\ UNCHANGED <<wlVars, jobVars, inflight, cqVars>>

-----------------------------------------------------------------------------
(* Actions of the Workload reconciler and of the evictors. They are the    *)
(* actions of Lifecycle, and each one is a write to the Workload.          *)

\* @code: pkg/controller/core.WorkloadReconciler.syncAdmittedCondition
\* @code: pkg/workload.SyncAdmittedCondition
\* Note: the guard AdmitsOnlyActive is in WorkloadReconciler.Reconcile.
AdmitAfterChecks(w) ==
    /\ AdmissionChecks
    /\ AdmitsOnlyActive(w)
    /\ reserved[w] /\ ~admitted[w] /\ ~evicted[w] /\ ~finished[w]
    /\ WriteWorkload(w)
    /\ admitted' = [admitted EXCEPT ![w] = TRUE]
    /\ UNCHANGED <<count, active, reserved, admission, evicted, finished,
                   deleting, gone, dt, jobVars, schedVars, cqVars>>

\* @code: pkg/workload.Evict
\* Note: Evict calls prepareForEviction.
DoEvict(w) ==
    /\ Contract!DoEvict(w)
    /\ WriteWorkload(w)
    /\ UNCHANGED codeVars

\* A component evicts w for any reason. The preemptor selects w from the
\* cache snapshot, which has the reservation of w here (the cache charges
\* every reserved Workload). EvictAssumed is the case where the snapshot
\* has a reservation that the API server does not have yet.
\* @code: pkg/scheduler/preemption.Preemptor.IssuePreemptions
\* @code: pkg/controller/core.WorkloadReconciler.reconcileQuotaReserved
Evict(w) == DoEvict(w)

\* The Workload reconciler evicts an inactive Workload. In the same write,
\* it removes DeactivationTarget. If the Workload is already evicted, it
\* only removes DeactivationTarget.
\* @code: pkg/controller/core.WorkloadReconciler.reconcileInactive
\* @code: pkg/workload.Evict
\* Note: reconcileInactive removes DeactivationTarget with
\*       RemoveStatusCondition.
EvictInactive(w) ==
    /\ ~active[w] /\ ~finished[w]
    /\ ~evicted[w] \/ dt[w]
    /\ WriteWorkload(w)
    /\ evicted' = [evicted EXCEPT ![w] = TRUE]
    /\ dt'      = [dt      EXCEPT ![w] = FALSE]
    /\ UNCHANGED <<count, active, reserved, admission, admitted, finished,
                   deleting, gone, jobVars, schedVars, cqVars>>

\* @env: user: the user sets spec.active=false. Kueue sets it only for a
\*       DeactivationTarget (DeactivateByTarget).
Deactivate(w) ==
    /\ Contract!Deactivate(w)
    /\ WriteWorkload(w)
    /\ UNCHANGED codeVars

\* @env: user: the user sets spec.active=true.
Reactivate(w) ==
    /\ Contract!Reactivate(w)
    /\ WriteWorkload(w)
    /\ UNCHANGED codeVars

\* With WaitForPodsReady and backoffLimitCount = 0: the Pods of the
\* admitted Workload are not ready in time, and the Workload reconciler
\* sets DeactivationTarget. The write is a strict Server-Side Apply (with
\* a resourceVersion) of the field manager kueue-admission.
\* @code: pkg/controller/core.WorkloadReconciler.reconcileNotReadyTimeout
\* @code: pkg/controller/core.WorkloadReconciler.triggerDeactivation
\* Note: triggerDeactivation calls PatchAdmissionStatus with
\*       SetDeactivationTarget.
TriggerDeactivation(w) ==
    /\ WaitForPodsReady
    /\ admitted[w] /\ active[w] /\ ~evicted[w] /\ ~finished[w] /\ ~dt[w]
    /\ WriteWorkload(w)
    /\ dt' = [dt EXCEPT ![w] = TRUE]
    /\ UNCHANGED <<count, active, reserved, admission, admitted, evicted,
                   finished, deleting, gone, jobVars, schedVars, cqVars>>

\* The Workload reconciler sees DeactivationTarget and sets
\* spec.active=false. The effect is the same as in Lifecycle!Deactivate.
\* @code: pkg/controller/core.WorkloadReconciler.reconcileActive
\* Note: reconcileActive examines IsStatusConditionTrue of
\*       DeactivationTarget.
DeactivateByTarget(w) ==
    /\ active[w] /\ dt[w] /\ ~finished[w]
    /\ WriteWorkload(w)
    /\ active' = [active EXCEPT ![w] = FALSE]
    /\ UNCHANGED <<count, reserved, admission, admitted, evicted, finished,
                   deleting, gone, dt, jobVars, schedVars, cqVars>>

\* The preemptor evicts w from its cache copy, and the copy is older than
\* the last write to w: the event handler did not handle the write of
\* DeactivationTarget. The eviction is a Server-Side Apply without a
\* resourceVersion, so it applies to the new Workload. It sets Evicted, and
\* it gives DeactivationTarget the value of the copy (PreemptDT). The model
\* takes only this case: the one write that the event handler did not
\* handle changed DeactivationTarget (model limit 12). The effect on the
\* contract is Lifecycle!Evict. This write does not need ~stale[w], as in
\* RejectNoFit.
\* @code: pkg/scheduler/preemption.Preemptor.IssuePreemptions
\* @code: pkg/workload.Evict
\* Note: the guard PreemptDT has the details of the write.
PreemptStale(w) ==
    /\ stale[w] /\ ~gone[w] /\ dtCopy[w] # dt[w]
    /\ reserved[w] /\ ~evicted[w] /\ ~finished[w]
    /\ evicted' = [evicted EXCEPT ![w] = TRUE]
    /\ dt'      = [dt      EXCEPT ![w] = PreemptDT(w)]
    /\ UNCHANGED <<count, active, reserved, admission, admitted, finished,
                   deleting, gone, jobVars, schedVars, stale, cqVars>>

\* A user deletes the Workload. The finalizer keeps the object, so the API
\* server only sets deletionTimestamp. The Job stays.
\* @env: user: the user (or the garbage collector) deletes the Workload.
DeleteWorkload(w) ==
    /\ Contract!DeleteWorkload(w)
    /\ WriteWorkload(w)
    /\ UNCHANGED codeVars

-----------------------------------------------------------------------------
(* Actions of the job reconciler                                           *)

\* @code: pkg/controller/jobframework.JobReconciler.reconcileSuspendedJob
\* @code: pkg/controller/jobframework.JobReconciler.startJob
\* Note: JobReconciler.ReconcileGenericJob runs reconcileDeletedWorkload
\*       and reconcileFinishedJob first.
StartJob(w) ==
    /\ Contract!StartJob(w)
    /\ UNCHANGED <<codeVars, stale>>

\* The Job cannot start because of a permanent error. The job reconciler
\* sets Finished. The event handler then removes w from the cache and
\* from the queue (DropFromCache: finished).
\* @code: pkg/controller/jobframework.JobReconciler.reconcileSuspendedJob
\* @code: pkg/controller/jobs/job.Job.RunWithPodSetsInfo
\* Note: reconcileSuspendedJob calls workload.Finish when the start
\*       fails.
FailToStart(w) ==
    /\ Contract!FailToStart(w)
    /\ WriteWorkload(w)
    /\ UNCHANGED codeVars

\* @code: pkg/controller/jobframework.JobReconciler.reconcileEvicted
\* @code: pkg/controller/jobframework.JobReconciler.reconcileNotAdmittedJob
\* @code: pkg/controller/jobframework.JobReconciler.reconcileDeletedWorkload
\* @code: pkg/controller/jobframework.JobReconciler.stopJob
\* @code: pkg/controller/jobs/job.Job.Stop
StopJob(w) ==
    /\ Contract!StopJob(w)
    /\ UNCHANGED <<codeVars, stale>>

\* The job reconciler releases the quota of an evicted Workload when it
\* sees the Job as stopped. For a deleted Workload, the job reconciler
\* takes the branch of ReleaseDeleted first (reconcileDeletedWorkload at
\* reconciler.go:480).
\* @code: pkg/controller/jobframework.JobReconciler.reconcileEvicted
\* @code: pkg/controller/jobframework.JobReconciler.clearAdmissionAfterEviction
\* @code: pkg/workload.ReleaseQuotaAfterEviction
\* Note: the guard is JobInactive.
ReleaseAfterEviction(w) ==
    /\ evicted[w] /\ reserved[w] /\ ~finished[w] /\ ~jobDone[w]
    /\ ~deleting[w]
    /\ JobInactive(w)
    /\ WriteWorkload(w)
    /\ reserved'  = [reserved  EXCEPT ![w] = FALSE]
    /\ admission' = [admission EXCEPT ![w] = 0]
    /\ admitted'  = [admitted  EXCEPT ![w] = FALSE]
    /\ UNCHANGED <<count, active, evicted, finished, deleting, gone, dt,
                   jobVars, schedVars, cqVars>>

\* The job reconciler removes the finalizer of a deleted Workload. The API
\* server then removes the object. If the Workload has a reservation, this
\* is Lifecycle!ReleaseDeleted; else it changes no fact of the contract.
\* Evicted does not change: the object is gone.
\* @code: pkg/controller/jobframework.JobReconciler.reconcileDeletedWorkload
\* @code: pkg/workload.RemoveFinalizer
\* Note: reconcileDeletedWorkload calls stopJob, then
\*       workload.RemoveFinalizer.
ReleaseDeleted(w) ==
    /\ deleting[w] /\ ~finished[w]
    /\ FinalizerRemovable(w)
    /\ WriteWorkload(w)
    /\ gone'      = [gone      EXCEPT ![w] = TRUE]
    /\ reserved'  = [reserved  EXCEPT ![w] = FALSE]
    /\ admission' = [admission EXCEPT ![w] = 0]
    /\ admitted'  = [admitted  EXCEPT ![w] = FALSE]
    /\ UNCHANGED <<count, active, evicted, finished, deleting, dt, jobVars,
                   schedVars, cqVars>>

\* For a deleted Workload, the job reconciler takes the branch of
\* ReleaseDeleted first (reconcileDeletedWorkload at reconciler.go:480).
\* @code: pkg/controller/jobframework.JobReconciler.reconcileFinishedJob
\* @code: pkg/workload.Finish
\* @code: pkg/controller/jobframework.JobReconciler.ReconcileGenericJob
\* Note: ReconcileGenericJob examines a done Job first, before the other
\*       steps of the job reconciler.
MarkFinished(w) ==
    /\ Contract!MarkFinished(w)
    /\ ~deleting[w]
    /\ WriteWorkload(w)
    /\ UNCHANGED codeVars

-----------------------------------------------------------------------------
(* Actions of the ClusterQueue reconciler (CQDeletion)                     *)

\* A user deletes the ClusterQueue. The finalizer keeps the object, so the
\* API server only sets deletionTimestamp. The update event does not
\* change the cache.
\* @env: user: the user deletes the ClusterQueue.
\* @code: pkg/controller/core.ClusterQueueReconciler.Update
\* Note: Update returns before the cache update.
DeleteCQ ==
    /\ CQDeletion
    /\ cqObj = "live"
    /\ cqObj' = "deleting"
    /\ UNCHANGED <<wlVars, jobVars, schedVars, stale, cqMem>>

\* The ClusterQueue reconciler marks the deleted ClusterQueue as
\* terminating in the cache. In the same reconcile, it removes the
\* finalizer if the cache has no Workload of the ClusterQueue
\* (CQFinalizerFree). The API server then removes the object.
\* @code: pkg/controller/core.ClusterQueueReconciler.Reconcile
\* Note: Reconcile calls TerminateClusterQueue, then ClusterQueueEmpty,
\*       then RemoveFinalizer and Update.
ReconcileDeletedCQ ==
    /\ cqObj = "deleting"
    /\ cqMem = "active" \/ CQFinalizerFree
    /\ cqMem' = "terminating"
    /\ cqObj' = IF CQFinalizerFree THEN "gone" ELSE "deleting"
    /\ UNCHANGED <<wlVars, jobVars, schedVars, stale>>

\* The delete event of the ClusterQueue. The cache and the queue manager
\* remove the ClusterQueue and its Workloads.
\* @code: pkg/controller/core.ClusterQueueReconciler.Delete
\* @code: pkg/cache/scheduler.Cache.DeleteClusterQueue
\* @code: pkg/cache/queue.Manager.DeleteClusterQueue
HandleCQDelete ==
    /\ cqObj = "gone" /\ cqMem # "none"
    /\ cqMem' = "none"
    /\ cache' = [w \in Workloads |-> "none"]
    /\ queue' = [w \in Workloads |->
                   IF queue[w] \in {"heap", "inadm"} THEN "none" ELSE queue[w]]
    /\ UNCHANGED <<wlVars, jobVars, inflight, dtCopy, stale, cqObj>>

-----------------------------------------------------------------------------
(* Actions of the Kubernetes Job controller and the kubelet                *)

\* The Job controller creates a Pod, and the Pod runs. Terminating Pods of
\* an earlier run do not stop it (the default podReplacementPolicy).
\* @env: kubernetes: the Job controller creates a Pod
\*       (Controller.manageJob, CreatePodsWithGenerateName).
PodStart(w) ==
    /\ ~suspended[w] /\ ~jobDone[w]
    /\ running[w] < count[w]
    /\ running'      = [running      EXCEPT ![w] = @ + 1]
    /\ statusActive' = [statusActive EXCEPT ![w] = StatusAfter(w, running[w] + 1)]
    /\ UNCHANGED <<wlVars, suspended, jobDone, terminating, schedVars, stale, cqVars>>

\* The Job controller deletes a Pod of a suspended Job. The Pod is not
\* active when its deletion starts. With TerminatingPods, the Pod
\* terminates until PodGone.
\* @env: kubernetes: the Job controller deletes the Pods of a suspended
\*       Job (Controller.manageJob, deleteJobPods).
PodStop(w) ==
    /\ suspended[w] /\ running[w] > 0
    /\ running'      = [running      EXCEPT ![w] = @ - 1]
    /\ terminating'  = [terminating  EXCEPT ![w] =
                          IF TerminatingPods THEN @ + 1 ELSE @]
    /\ statusActive' = [statusActive EXCEPT ![w] = StatusAfter(w, running[w] - 1)]
    /\ UNCHANGED <<wlVars, suspended, jobDone, schedVars, stale, cqVars>>

\* A terminating Pod is gone. In TLC runs with TerminatingPods, the count
\* has no upper bound: a Job can run and stop again while old Pods
\* terminate. The finding configuration stops at its first violation.
\* @env: kubernetes: the kubelet ends the Pod.
PodGone(w) ==
    /\ terminating[w] > 0
    /\ terminating' = [terminating EXCEPT ![w] = @ - 1]
    /\ UNCHANGED <<wlVars, suspended, running, jobDone, statusActive,
                   schedVars, stale, cqVars>>

\* The Job controller writes status.active from the Pods.
\* @env: kubernetes: the Job controller writes status.active
\*       (Controller.syncJob, trackJobStatusAndRemoveFinalizers).
SyncJobStatus(w) ==
    /\ JobStatusLag
    /\ statusActive[w] # running[w]
    /\ statusActive' = [statusActive EXCEPT ![w] = running[w]]
    /\ UNCHANGED <<wlVars, suspended, running, jobDone, terminating,
                   schedVars, stale, cqVars>>

\* The Pods of the Job complete. The Job controller writes the terminal
\* condition and status.active = 0 in one status write. It adds the
\* terminal condition only when no Pod of the Job terminates. See
\* Lifecycle!JobComplete for a suspended Job.
\* @env: kubernetes: the Job controller writes the terminal condition
\*       (Controller.syncJob; Controller.enactJobFinished: "Delaying
\*       marking the Job as finished, because there are still terminating
\*       pod(s)").
JobComplete(w) ==
    /\ ~jobDone[w] /\ running[w] > 0 /\ terminating[w] = 0
    /\ jobDone'      = [jobDone      EXCEPT ![w] = TRUE]
    /\ running'      = [running      EXCEPT ![w] = 0]
    /\ statusActive' = [statusActive EXCEPT ![w] = 0]
    /\ UNCHANGED <<wlVars, suspended, terminating, schedVars, stale, cqVars>>

-----------------------------------------------------------------------------
(* Specification                                                           *)

\* All Workloads are finished or gone. See Lifecycle!Terminate.
Done == \A w \in Workloads : finished[w] \/ gone[w]

\* @env: model: all Workloads are finished or gone, and TLC needs a step
\*       that stutters (see Lifecycle!Terminate).
Terminate == Done /\ UNCHANGED vars

\* The steps that complete an admission patch.
PatchDone(w) == PatchSucceeds(w) \/ PatchFails(w) \/ PatchCommitsWithError(w)

\* The events that do not disrupt a Workload.
ProgressStep(w) ==
    \/ Pop(w) \/ Assume(w) \/ DropAccounted(w) \/ RejectNoFit(w) \/ PatchSucceeds(w)
    \/ HandleEvent(w) \/ AdmitAfterChecks(w) \/ StartJob(w) \/ PodStart(w)
    \/ SyncJobStatus(w) \/ JobComplete(w) \/ MarkFinished(w)

\* The events that disrupt a Workload, and their cleanup steps.
DisruptionStep(w) ==
    \/ PatchFails(w) \/ PatchCommitsWithError(w) \/ EvictAssumed(w)
    \/ Evict(w) \/ EvictInactive(w)
    \/ Deactivate(w) \/ Reactivate(w) \/ FailToStart(w)
    \/ StopJob(w) \/ PodStop(w) \/ PodGone(w) \/ ReleaseAfterEviction(w)
    \/ AssumeFails(w) \/ DeleteWorkload(w) \/ ReleaseDeleted(w)
    \/ TriggerDeactivation(w) \/ DeactivateByTarget(w) \/ PreemptStale(w)

\* The deletion of the ClusterQueue and its cleanup steps.
CQStep == DeleteCQ \/ ReconcileDeletedCQ \/ HandleCQDelete

Next ==
    \/ \E w \in Workloads : ProgressStep(w) \/ DisruptionStep(w)
    \/ CQStep
    \/ Terminate

Spec == Init /\ [][Next]_vars

\* The scheduler ends each cycle that it starts (FinishCycle): else a
\* popped Workload blocks the ClusterQueue for good.
FinishCycle(w) == queue[w] = "nom" /\ (Assume(w) \/ AssumeFails(w))

\* The fairness of the steps of the extensions. Each part applies only if
\* its constant is TRUE. TLC evaluates the constant first, so the parts of
\* an extension that is off do not make the liveness check slower.
ExtensionFairness ==
    /\ WorkloadDeletion => \A w \in Workloads : SF_vars(ReleaseDeleted(w))
    /\ WaitForPodsReady => \A w \in Workloads : SF_vars(DeactivateByTarget(w))
    /\ CQDeletion =>
           /\ WF_vars(ReconcileDeletedCQ)
           /\ WF_vars(HandleCQDelete)
           /\ \A w \in Workloads : WF_vars(FinishCycle(w))

\* Fairness: the controllers keep working, as in Lifecycle!CleanupFairness.
\* The steps that write the Workload get strong fairness: other writes to
\* the same Workload (for example, a user who changes spec.active again and
\* again) can disable them for a short time, and the controller retries.

CleanupFairness ==
    /\ \A w \in Workloads :
        /\ WF_vars(StopJob(w))
        /\ WF_vars(PodStop(w))
        /\ WF_vars(PodGone(w))
        /\ WF_vars(SyncJobStatus(w))
        /\ WF_vars(HandleEvent(w))
        /\ WF_vars(DropAccounted(w))
        /\ SF_vars(PatchDone(w))
        /\ SF_vars(ReleaseAfterEviction(w))
        /\ SF_vars(MarkFinished(w))
        /\ SF_vars(EvictInactive(w))
    /\ ExtensionFairness

FairSpec == Spec /\ CleanupFairness

\* The runs without disruptions. See Lifecycle!ProgressSpec.
ProgressNext ==
    \/ \E w \in Workloads : ProgressStep(w)
    \/ Terminate

ProgressSpec ==
    /\ Init /\ [][ProgressNext]_vars
    /\ \A w \in Workloads : WF_vars(ProgressStep(w))

-----------------------------------------------------------------------------
(* Refinement of the contract                                              *)

\* Every behavior of this spec is a behavior of Lifecycle.
\* Origin: the three-level plan (docs/roadmap.md).
ContractSpec == Contract!Spec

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
ContractEvictionCompletes       == Contract!EvictionCompletes
ContractJobCompletionFreesQuota == Contract!JobCompletionFreesQuota
ContractDeactivationFreesQuota  == Contract!DeactivationFreesQuota
ContractDeletionFreesQuota      == Contract!DeletionFreesQuota
ContractProgress                == Contract!Progress

-----------------------------------------------------------------------------
(* Invariants of the controllers                                           *)

TypeOK ==
    /\ count        \in [Workloads -> 1..MaxCount]
    /\ active       \in [Workloads -> BOOLEAN]
    /\ reserved     \in [Workloads -> BOOLEAN]
    /\ admission    \in [Workloads -> 0..MaxCount]
    /\ admitted     \in [Workloads -> BOOLEAN]
    /\ evicted      \in [Workloads -> BOOLEAN]
    /\ finished     \in [Workloads -> BOOLEAN]
    /\ deleting     \in [Workloads -> IF WorkloadDeletion THEN BOOLEAN ELSE {FALSE}]
    /\ gone         \in [Workloads -> IF WorkloadDeletion THEN BOOLEAN ELSE {FALSE}]
    /\ dt           \in [Workloads -> IF WaitForPodsReady THEN BOOLEAN ELSE {FALSE}]
    /\ suspended    \in [Workloads -> BOOLEAN]
    /\ running      \in [Workloads -> 0..MaxCount]
    /\ jobDone      \in [Workloads -> BOOLEAN]
    /\ statusActive \in [Workloads -> 0..MaxCount]
    /\ terminating  \in [Workloads -> Nat]
    /\ queue        \in [Workloads -> IF CQDeletion THEN QueueStates
                                        ELSE QueueStates \ {"nom"}]
    /\ cache        \in [Workloads -> CacheStates]
    /\ inflight     \in [Workloads -> BOOLEAN]
    /\ dtCopy       \in [Workloads -> IF WaitForPodsReady THEN BOOLEAN ELSE {FALSE}]
    /\ stale        \in [Workloads -> BOOLEAN]
    /\ cqObj        \in CQObjStates
    /\ cqMem        \in CQMemStates

\* The scheduler never sees more used quota than the nominal quota.
\* Origin: upstream intent (the scheduler assumes a Workload only if it
\* fits).
SnapshotQuotaSafety == CacheUsage <= Quota

\* The cache charges every Workload that has a reservation in the API
\* server. With SnapshotQuotaSafety, this gives the contract QuotaSafety:
\* the scheduler cannot overcommit, although it does not read the API
\* server.
\* Origin: upstream intent (the scheduler assumes the Workload in the cache
\* before it sends the patch, scheduler.go:1300).
CacheCoversReservations ==
    \A w \in Workloads : Charged(w) => cache[w] # "none"

\* An admissible Workload that no write and no patch waits for is in the
\* queue: in the heap, in the inadmissible list, or popped in this cycle.
\* If the queue loses it, it never gets a reservation again. This does not
\* apply after the queue manager removed the ClusterQueue.
\* Origin: upstream intent (an admissible Workload stays in the queue,
\* workload.IsAdmissible and Manager.requeueWorkloadLocked).
QueueHoldsAdmissible ==
    \A w \in Workloads :
        Admissible(w) /\ ~stale[w] /\ ~inflight[w] /\ cqMem # "none"
            => queue[w] \in {"heap", "inadm", "nom"}

\* No Workload has a reservation in a ClusterQueue that the API server
\* removed. The finalizer of the ClusterQueue exists for this rule.
\* Origin: upstream intent: the finalizer keeps a ClusterQueue while it
\* has Workloads with a reservation (PR "Manage clusterQueue in
\* creating/deleting with finalizer",
\* https://github.com/kubernetes-sigs/kueue/pull/284, for
\* https://github.com/kubernetes-sigs/kueue/issues/103).
NoReservationInDeletedCQ == \A w \in Workloads : Charged(w) => cqObj # "gone"

\* Only the Workload reconciler removes DeactivationTarget, and only from
\* an inactive Workload (reconcileInactive). Else the Workload stays
\* active, and Kueue admits it again.
\* Origin: upstream intent (WaitForPodsReady with backoffLimitCount
\* deactivates the Workload: triggerDeactivation sets DeactivationTarget,
\* and reconcileActive sets spec.active=false).
DeactivationTargetKept ==
    [][\A w \in Workloads : dt[w] /\ ~dt'[w] => ~active[w]]_vars

\* The running Pods and the terminating Pods never exceed the nominal
\* quota. The contract (CapacitySafety) does not count terminating Pods.
\* Origin: model requirement. Kueue releases the quota when status.active
\* is 0, and status.active does not count terminating Pods. KEP-10076
\* (Quota Release Strategy) proposes to make this configurable. At the ref,
\* it is provisional and not implemented:
\* https://github.com/kubernetes-sigs/kueue/tree/228b26ad08dacbf52323bf1e0847acd7a78bf6e7/keps/10076-quota-release-strategy
PodCapacitySafety == RunningPods + TerminatingPodsTotal <= Quota

-----------------------------------------------------------------------------
(* Inductive invariant                                                     *)

\* The facts about one Workload, as a record.
Local(w) ==
    [count |-> count[w], active |-> active[w], reserved |-> reserved[w],
     admission |-> admission[w], admitted |-> admitted[w],
     evicted |-> evicted[w], finished |-> finished[w],
     deleting |-> deleting[w], gone |-> gone[w], dt |-> dt[w],
     suspended |-> suspended[w], running |-> running[w],
     jobDone |-> jobDone[w], statusActive |-> statusActive[w],
     terminating |-> terminating[w],
     queue |-> queue[w], cache |-> cache[w], inflight |-> inflight[w],
     dtCopy |-> dtCopy[w], stale |-> stale[w]]

\* The lemma "the cache charges every reserved Workload" for one Workload.
\* r is a record like Local(w). It is a separate operator, so that
\* MCControllers.broken-inductive-lemma.cfg can remove it.
CacheLemma(r) == r.reserved /\ ~r.finished => r.cache # "none"

\* The lemma "a suspended Job with running Pods belongs to an evicted or
\* deleted Workload" for one Workload (as in Lifecycle!IndInv). It is a
\* separate operator, so that
\* MCControllers.broken-inductive-stopping-lemma.cfg can remove it.
StoppingLemma(r) == r.suspended /\ r.running > 0 => r.evicted \/ r.deleting

\* The other lemmas about one Workload. r is a record like Local(w).
LocalLemmas(r) ==
    LET charged    == r.reserved /\ ~r.finished
        pending    == ~r.reserved /\ ~r.finished
        admissible == r.active /\ pending /\ ~r.deleting
    IN
    \* The contract lemmas (Lifecycle!IndInv, for one Workload). The lemma
    \* "jobDone => running = 0" of Lifecycle follows from the two lemmas
    \* about status.active below, because the inductive configurations set
    \* JobStatusLag to FALSE. StoppingLemma is a separate operator.
    /\ r.admitted => r.reserved
    /\ r.reserved <=> r.admission # 0
    /\ r.reserved => r.admission = r.count
    /\ pending => /\ r.running = 0
                  /\ r.suspended \/ r.jobDone
                  /\ r.jobDone => r.deleting
    /\ r.running > 0 => charged /\ r.running <= r.admission
    /\ ~r.suspended /\ ~r.jobDone => charged /\ (r.admitted \/ r.evicted)
    \* status.active and the terminating Pods.
    /\ JobStatusLag \/ r.statusActive = r.running
    /\ r.jobDone => r.statusActive = 0
    /\ TerminatingPods \/ r.terminating = 0
    \* The deletion and DeactivationTarget.
    /\ WorkloadDeletion \/ (~r.deleting /\ ~r.gone)
    /\ r.gone => r.deleting /\ pending
    /\ WaitForPodsReady \/ (~r.dt /\ ~r.dtCopy)
    \* The scheduler, the cache and the queue.
    /\ r.inflight => (r.cache = "assumed" \/ r.gone) /\ pending
    /\ r.queue = "nom" => CQDeletion /\ pending /\ r.cache = "none" /\ ~r.inflight
    /\ r.cache = "assumed" => r.inflight \/ (r.reserved /\ r.stale)
    /\ r.cache = "synced" => charged \/ r.stale
    /\ r.queue = "out" => r.inflight \/ (r.reserved /\ r.stale)
    /\ r.queue = "heap" => pending \/ (charged /\ r.cache # "none" /\ r.stale)
    /\ r.queue = "inadm" => pending /\ ~r.inflight
    \* With CQDeletion, QueueHoldsAdmissible in IndInv takes this place.
    /\ admissible /\ ~r.stale /\ ~r.inflight =>
           CQDeletion \/ r.queue \in {"heap", "inadm"}

\* All lemmas about one Workload.
LocalInv(r) == LocalLemmas(r) /\ CacheLemma(r) /\ StoppingLemma(r)

\* The lemmas about all Workloads and about the ClusterQueue.
IndInvGlobal ==
    /\ SnapshotQuotaSafety
    /\ Contract!QuotaSafety
    /\ QueueHoldsAdmissible
    /\ CQDeletion \/ (cqObj = "live" /\ cqMem = "active")
    /\ cqMem = "none" => cqObj = "gone" /\ \A w \in Workloads : cache[w] = "none"
    /\ cqMem = "terminating" => cqObj # "live"
    /\ cqObj = "gone" => cqMem # "active"
    /\ NoReservationInDeletedCQ
    /\ \A v, u \in Workloads : queue[v] = "nom" /\ queue[u] = "nom" => v = u

\* An inductive invariant: it holds in Init, and every step from a state
\* that satisfies it reaches a state that satisfies it. It holds for the
\* correct configurations (the open findings turned off).
\* MCControllers.inductive.cfg and MCControllers.inductive-nochecks.cfg
\* check this.
IndInv ==
    /\ TypeOK
    /\ \A w \in Workloads : LocalInv(Local(w))
    /\ IndInvGlobal

-----------------------------------------------------------------------------
(* Temporal properties of the controllers                                  *)

\* Under FairSpec: the cache eventually stops charging a Workload that has
\* no reservation, so the quota is free for the scheduler.
\* Origin: upstream intent (a leaked cache entry blocks quota for good).
CacheReleasesQuota ==
    \A w \in Workloads :
        (cache[w] # "none" /\ ~Charged(w) /\ ~inflight[w])
            ~> (cache[w] = "none" \/ Charged(w))

\* The scheduler keeps popping the heap: a Workload in the heap does not
\* wait there for good. FairSpec does not have this, because the other
\* liveness properties do not need it.
\* @code: pkg/scheduler.Scheduler.Start
\* Note: Start runs Scheduler.schedule again and again
\*       (wait.UntilWithBackoff).
SchedulerFairness ==
    \A w \in Workloads :
        WF_vars(Pop(w) \/ Assume(w) \/ AssumeFails(w) \/ RejectNoFit(w))

\* A Workload in the inadmissible list does not wait there for good while
\* the free quota in the cache covers it: an event moves it back to the
\* heap, or the quota becomes used again. A ClusterQueue that is not
\* active pops no Workload, so this does not apply then. The deadlock check does not see
\* such a wait (see the header), and QueueHoldsAdmissible accepts the
\* inadmissible list as a place in the queue.
\* Origin: upstream intent (BestEffortFIFO retries an inadmissible Workload
\* when the quota that blocked it becomes free:
\* QueueAssociatedInadmissibleWorkloadsAfter, pkg/cache/queue/manager.go).
InadmissibleRetried ==
    \A w \in Workloads :
        (queue[w] = "inadm" /\ FitsSnapshot(w))
            ~> (queue[w] # "inadm" \/ ~FitsSnapshot(w) \/ cqMem # "active")

\* InadmissibleRetried under FairSpec /\ SchedulerFairness. The
\* configurations check it under FairSpec, so that the other liveness
\* properties keep their weaker fairness.
InadmissibleRetriedIfSchedulerFair == SchedulerFairness => InadmissibleRetried

=============================================================================
