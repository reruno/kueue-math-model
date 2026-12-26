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
(*   - The informer holds one copy of each Workload (seen). Every          *)
(*     controller reads this copy. The informer delivers the writes later  *)
(*     (HandleEvent), and the Workload event handler then updates the      *)
(*     scheduler cache and the queue. Writes can stack before the informer *)
(*     delivers them. See docs/informer-copy.md.                           *)
(*   - The scheduler pops a Workload from the queue and checks the quota   *)
(*     in its snapshot of the cache (Pop). It assumes the Workload in the  *)
(*     cache (Assume). A goroutine then sends the admission patch. The     *)
(*     patch can fail.                                                     *)
(*   - A Workload that does not fit goes to the inadmissible list of the   *)
(*     ClusterQueue. Some events of other Workloads move it back.          *)
(*   - The preemptor evicts a Workload from its cache copy. It does not    *)
(*     evict the same Workload again until it observes the eviction        *)
(*     (preemptionExpectations).                                           *)
(*   - The job reconciler releases the quota when status.active of the     *)
(*     Job is 0. The Job controller writes status.active after the Pods    *)
(*     change.                                                             *)
(*                                                                         *)
(* The spec must refine Lifecycle: every step is a step of Lifecycle, or   *)
(* changes no variable of Lifecycle. TLC checks this as the property       *)
(* ContractSpec.                                                           *)
(*                                                                         *)
(* With the default gates (WorkloadRequestUseMergePatch is off), every     *)
(* status write of Kueue to a Workload is a Server-Side Apply (SSA) with   *)
(* the field manager kueue-admission and ForceOwnership. Each write has    *)
(* one of two kinds:                                                       *)
(*   - Strict: the write has the resourceVersion of the copy. The API      *)
(*     server rejects it if the Workload changed after the copy. The       *)
(*     Workload reconciler, the job reconciler and the strict evictions    *)
(*     write this way (StrictWrite).                                       *)
(*   - Loose: the write has no resourceVersion. It applies also when the   *)
(*     Workload changed after the copy, and it sets all admission          *)
(*     conditions to the values of the copy. The admission patch, the      *)
(*     NoFit write and the eviction of the preemptor write this way.       *)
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
(*   2. PatchApplies: the admission patch from the copy of the scheduler   *)
(*      also applies to a Workload that became inactive after the pop. It  *)
(*      reserves quota for an inactive Workload. Override:                 *)
(*      PatchAppliesIfActive. Configuration:                               *)
(*      finding-patch-reserves-inactive.                                   *)
(*   3. AmbiguousErrors: after a patch error, the scheduler removes the    *)
(*      assumed Workload from the cache, also when the API server          *)
(*      committed the patch. Then the scheduler can overcommit, and a      *)
(*      later NoFit write (RejectNoFit) removes the committed              *)
(*      reservation. Constant. Configurations:                             *)
(*      finding-ambiguous-patch-error, finding-ambiguous-patch-nofit.      *)
(*   4. JobStatusLag: the job reconciler reads status.active, which the    *)
(*      Job controller updates later than the Pods. Constant.              *)
(*      Configuration: finding-job-status-lag.                             *)
(*   5. EvictInFlight: the preemptor evicts an assumed Workload from its   *)
(*      cache copy, and the late admission patch reserves the quota again  *)
(*      without a quota check. Constant. Configuration:                    *)
(*      finding-evict-in-flight.                                           *)
(*   6. DropFromCache, for a pending Workload: the event handler removes   *)
(*      the assumed entry of a Workload that becomes inactive while its    *)
(*      patch is in flight. After a reactivation, the patch commits a      *)
(*      reservation that the cache does not charge. Override:              *)
(*      DropFromCacheKeepAssumed, together with RequeueOnPatchFailAlways   *)
(*      (see RequeueOnPatchFail). Configuration:                           *)
(*      finding-reactivation-during-patch.                                 *)
(*   7. TerminatingPods: status.active does not count terminating Pods,    *)
(*      so Kueue releases the quota while Pods terminate. It breaks the    *)
(*      model requirement PodCapacitySafety, not a contract rule.          *)
(*      Constant. Configuration: finding-terminating-pods.                 *)
(*      MCControllers.terminating*.cfg check the other properties with     *)
(*      TerminatingPods = TRUE.                                            *)
(*   8. FinalizerRemovable: the job reconciler removes the finalizer of a  *)
(*      deleted Workload right after it suspends the Job, and the delete   *)
(*      event frees the quota in the cache while the Pods run. Only before *)
(*      Kubernetes 1.36 (or with the gate of StopWaitsForPods off):        *)
(*      constant StopWaitsForPods = TRUE turns it off. Configuration:      *)
(*      finding-workload-deletion (StopWaitsForPods = FALSE).              *)
(*   9. CQAcceptsAssume: the ClusterQueue reconciler saw an empty cache    *)
(*      and removed the finalizer, and then the scheduler assumes a        *)
(*      Workload that it popped before. The reservation commits into a     *)
(*      deleted ClusterQueue. It breaks the model rule                     *)
(*      NoReservationInDeletedCQ. Override: CQAcceptsAssumeIfActive (with  *)
(*      CQDeletion). Configuration: finding-cq-deletion.                   *)
(*  10. PreemptDT: the eviction from an older cache copy removes           *)
(*      DeactivationTarget, so the Workload is not deactivated. It breaks  *)
(*      the model rule DeactivationTargetKept. Override: PreemptKeepsDT    *)
(*      (with WaitForPodsReady). Configuration: finding-stale-preemption.  *)
(*  11. JobCopy: the job reconciler reads an informer copy that is older   *)
(*      than an eviction, and starts the Job of an evicted Workload.       *)
(*      Override: JobReadsCurrent. Configuration:                          *)
(*      finding-job-reads-stale-copy.                                      *)
(*  12. PreemptApplies: the eviction from an older cache copy removes      *)
(*      Finished from a finished Workload. Override:                       *)
(*      PreemptAppliesIfNotFinished. Configuration:                        *)
(*      finding-preempt-finished.                                          *)
(*  13. PreemptAdmitted: the eviction from an older cache copy removes     *)
(*      Admitted, which the Workload reconciler wrote after the copy.      *)
(*      Override: PreemptKeepsAdmitted. Configuration:                     *)
(*      finding-preempt-drops-admitted.                                    *)
(*  14. PreemptAppliesToReleased: the eviction from an older cache copy    *)
(*      writes the reservation again, after the Workload reconciler        *)
(*      removed it because the queue stopped (UnreserveOnQueueStop).       *)
(*      Override: PreemptAppliesIfReserved. Configuration:                 *)
(*      finding-preempt-after-queue-stop.                                  *)
(*  15. NoFitChecks: with the tracked check states, the status write of a  *)
(*      Workload that the scheduler did not nominate writes the check      *)
(*      states of its stale copy. The Workload reconciler set a Retry      *)
(*      check to Pending after the copy; the write sets it to Retry again. *)
(*      It breaks ContractSpec (only a check controller sets a state other *)
(*      than Pending). Override: NoFitKeepsChecks. Configuration:          *)
(*      finding-nofit-restores-retry.                                      *)
(*  16. PatchChecks: with the tracked check states, the admission patch    *)
(*      writes the check states of the copy that the scheduler popped.     *)
(*      After a deactivation and a reactivation set the checks to Pending, *)
(*      a late patch writes a Ready check of the copy again. It breaks     *)
(*      ContractSpec (the reservation write keeps the current checks). If  *)
(*      all checks of the copy are Ready, the patch also sets Admitted.    *)
(*      Override: PatchKeepsChecks. Configuration:                         *)
(*      finding-patch-restores-ready.                                      *)
(*  17. InadmissibleStays: with the tracked check states, the reset of a   *)
(*      Retry check does not move the Workload out of the inadmissible     *)
(*      list, where the scheduler put it because of the Retry check. It    *)
(*      breaks InadmissibleRetried. Override:                              *)
(*      InadmissibleLeavesOnCheckReset. Configuration:                     *)
(*      finding-retry-stays-inadmissible.                                  *)
(*  18. NoFitDT: with the tracked check states, the status write of a     *)
(*      Workload that the scheduler did not nominate removes the           *)
(*      DeactivationTarget that the Workload reconciler set after the copy *)
(*      for a Rejected check. It breaks the model rule                     *)
(*      DeactivationTargetKept. Override: NoFitKeepsDT. Configuration:     *)
(*      finding-nofit-removes-target.                                      *)
(*  19. RequeueFindsCQ: with two LocalQueues and the stop policies, a      *)
(*      Workload of a stopped LocalQueue frees quota, and the queue        *)
(*      manager does not move the inadmissible Workloads of the other      *)
(*      LocalQueue back to the heap: it finds no LocalQueue of the         *)
(*      Workload. It breaks InadmissibleRetried. Override:                 *)
(*      RequeueFindsCQAlways. Configuration:                               *)
(*      finding-requeue-after-lq-stop.                                     *)
(*  20. TakeoverLags: a warm follower takes the lease before its informer  *)
(*      delivers a reservation that the old leader committed. Its          *)
(*      scheduler does not wait for a sync, and admits another Workload    *)
(*      into the same quota. It breaks QuotaSafety. Override:              *)
(*      TakeoverLagsNever. Configuration: finding-takeover-lag.            *)
(*  21. OrphanPatchesStay: an admission patch that the manager sent before *)
(*      its restart commits after the new manager admitted another         *)
(*      Workload. It breaks QuotaSafety. Override: OrphanPatchesStayNever. *)
(*      Configuration: finding-late-patch-after-restart.                   *)
(*                                                                         *)
(* Model limits (each one removes behaviors, so TLC can miss an issue):    *)
(*   1. Admission patches: more than one patch of a Workload can be in     *)
(*      flight (older). Older patches with the same copy are one element,  *)
(*      so at most three patches are in flight (two without                *)
(*      WaitForPodsReady). The older patches have no fairness, and they do *)
(*      not end while the scheduler holds the Workload in a cycle.         *)
(*      ElasticJob keeps one patch for each slot (ElasticPop). The         *)
(*      goroutine of a patch writes and handles the response in one step.  *)
(*   2. The liveness properties use two Workloads, and smaller bounds with *)
(*      an extension (WorkloadDeletion, CQDeletion, WaitForPodsReady,      *)
(*      TerminatingPods). The safety properties also use three Workloads   *)
(*      (MCControllers.three-active.cfg and three-deactivation-<counts>),  *)
(*      with the symmetry of the Workloads. MCControllers.three.cfg        *)
(*      combines them, and only the deep mode runs it.                     *)
(*   3. The queue: BestEffortFIFO only. Two kinds of events move the       *)
(*      inadmissible Workloads back: the Workload event handler (finished, *)
(*      inactive, back to pending, a scale-down in place of an elastic     *)
(*      slot) and RetryInadmissible (a user changes the ClusterQueue, the  *)
(*      ResourceFlavor, a Namespace or a LimitRange). In Kueue, a worker   *)
(*      moves them some time after the request; the model moves them at    *)
(*      once, and the pop cycle of a NoFit is one step (RejectNoFit). The  *)
(*      triggers that need state that the model does not have are out of   *)
(*      scope (see RetryInadmissible). A Workload with Requeued=False      *)
(*      stays in the inadmissible list until Requeued=True (Parked, bo).   *)
(*      No periodic timer moves them back (see RequeueOnPatchFail).        *)
(*      SchedulingEquivalenceHashing (Beta, on by default): the scheduling *)
(*      hash of a Workload is its count and its annotation replacement-for *)
(*      (Hash). The other fields of the hash are the same for all          *)
(*      Workloads in this scope.                                           *)
(*   4. The AdmissionCheck states: by default (CheckNames = {} in          *)
(*      Lifecycle), the model does not track them, and the reservation     *)
(*      write never sets Admitted (see WriteReservation). The              *)
(*      configurations check-states-* track one or two checks (CheckNames  *)
(*      <- [Lifecycle] OneCheck). A generic check controller sets any      *)
(*      state of a reserved Workload (SetCheckState). Still limits: the    *)
(*      requeue backoff of a Retry check (requeueAfterSeconds, RequeueAt)  *)
(*      is not modeled: after the release, the Workload reconciler sets    *)
(*      Requeued=True as soon as the checks are reset (SetRequeuedActive). *)
(*      The checks of a ClusterQueue do not change                         *)
(*      (reconcileSyncAdmissionChecks), and the onFlavors filter is not    *)
(*      modeled. The built-in check controllers (ProvisioningRequest,      *)
(*      MultiKueue) are not modeled. The admission gate annotation         *)
(*      (AdmissionGatedBy) is not modeled. ElasticJob, TAS, Preemption,    *)
(*      Scheduler and ConcurrentAdmission use the abstract check states.   *)
(*      The inductive check with the tracked states uses one Workload.     *)
(*   5. With TerminatingPods, the Pods that a suspended Job deletes in the *)
(*      step JobComplete do not terminate first (as in Lifecycle, the step *)
(*      deletes them and completes the Job).                               *)
(*   6. Workload deletion: the job reconciler does not create a new        *)
(*      Workload for a Job without a Workload (handleJobWithNoWorkload).   *)
(*      The Job.Stop of a batch/v1 Job only: with StopWaitsForPods, the    *)
(*      restore write fails while status.active > 0, so the finalizer      *)
(*      stays until status.active = 0, and finding 8 needs                 *)
(*      StopWaitsForPods = FALSE. The model has no other integration       *)
(*      (JobSet, Pod groups), where the API server rule does not apply.    *)
(*   7. Queues: one ClusterQueue, and one LocalQueue by default (the       *)
(*      configurations queue-stop-two-lq* have two). The ClusterQueue is   *)
(*      not created again after its deletion. By default, the stop policy  *)
(*      is not a variable: a stop can happen at any time                   *)
(*      (UnreserveOnQueueStop, and Evict for HoldAndDrain, with            *)
(*      Requeued=False that the Workload reconciler clears for an active   *)
(*      Workload). The configurations queue-stop* track the stop policies  *)
(*      of both queues (StopPolicies): the queue manager, the scheduler    *)
(*      and the Workload reconciler act on them, and a Workload that       *)
(*      HoldAndDrain evicted waits for Requeued=True after the restart of  *)
(*      its queue (SetRequeuedLQ, SetRequeuedCQ). Limits there: the        *)
(*      deletion of the LocalQueue, and a stop of a deleted ClusterQueue.  *)
(*      These configurations do not track the check states.                *)
(*   8. WaitForPodsReady: by default, backoffLimitCount = 0, so a          *)
(*      PodsReady timeout sets DeactivationTarget and never evicts. The    *)
(*      configurations backoff* set backoffLimitCount = 1 (BackoffLimit):  *)
(*      a timeout evicts and requeues the Workload with a backoff          *)
(*      (TimeoutEvict, ClearRequeueAt, SetRequeuedActive), and the next    *)
(*      one deactivates it. The model does not track PodsReady (a timeout  *)
(*      can happen at any time for an admitted Workload), the time (the    *)
(*      end of a backoff is a step), the backoff duration, the timestamp   *)
(*      mode Creation, a null backoffLimitCount (no limit),                *)
(*      recoveryTimeout, or maximumExecutionTimeSeconds. The loose writes  *)
(*      (the admission patch, the NoFit write and the eviction of the      *)
(*      preemptor) do not write status.requeueState of their copy: the     *)
(*      model keeps requeueAt and the count as they are. The backoff       *)
(*      configurations have no AdmissionChecks, stop policies or restart.  *)
(*   9. The informer: with WatchHistory > 0, it delivers each write as its *)
(*      own update (hist, HandleEvent), as a watch without errors does. It *)
(*      keeps at most WatchHistory older objects of each Workload. If a    *)
(*      write finds hist full, the informer delivers the writes before and *)
(*      after it as one update, as after a relist. WatchRelist drops all   *)
(*      older objects: the next update goes from seen to the current       *)
(*      object. It does not keep the objects that the DeltaFIFO already    *)
(*      holds. Only MCControllers.watch.cfg, watch-checks.cfg and          *)
(*      witness-event-from-history.cfg use WatchHistory = 1; the other     *)
(*      configurations use 0, and the inductive check covers only 0. The   *)
(*      informer store and the handler change in one step: no controller   *)
(*      reads a store that is newer than the last handled event.           *)
(*  10. Restart of the manager (MaxRestarts, the restart configurations):  *)
(*      most one restart. Only the admission patches outlive the old       *)
(*      manager (orphan); the other writes of the old manager are done     *)
(*      before it stops. The new leader of a change of the leader gets the *)
(*      copies of the old leader, as one possible lag (two informers are   *)
(*      not separate). The restart configurations have no stop policies,   *)
(*      deletion, WaitForPodsReady or tracked check states. ElasticJob has *)
(*      no restart.                                                        *)
(*  11. ReclaimablePods: only the reclaim configurations turn the gate on  *)
(*      (ReclaimablePods <- [Lifecycle] ReclaimablePodsOn). A Pod of a     *)
(*      running Job succeeds (PodSucceeds), and the job reconciler writes  *)
(*      status.reclaimablePods (UpdateReclaimable). The scheduler and the  *)
(*      cache use the count without the reclaimable Pods (ReqCount,        *)
(*      EntryCharge). The model has no partial admission with reclaim, so  *)
(*      the Job runs at most count - succeeded Pods. The reclaim           *)
(*      configurations have no AdmissionChecks, stop policies, deletion,   *)
(*      WaitForPodsReady or restart. The inductive check with reclaim uses *)
(*      one Workload. ElasticJob has no reclaim.                           *)
(*                                                                         *)
(* Deadlock check: in Spec and FairSpec, every state has a successor. For  *)
(* each w that is not gone, HandleEvent(w) is enabled if stale[w], and     *)
(* Deactivate(w) or Reactivate(w) is enabled.                              *)
(* Done includes the gone Workloads. So TLC never reports a deadlock       *)
(* there, also when a Workload waits for good. Only the progress           *)
(* configuration gets a useful deadlock check. InadmissibleRetried and the *)
(* other liveness properties check the waits.                              *)
(*                                                                         *)
(* Scope: the same as Lifecycle (one ClusterQueue, one resource, one       *)
(* PodSet, batch/v1 Jobs).                                                 *)
(*                                                                         *)
(* Kueue ref: kubernetes-sigs/kueue                                        *)
(*   e79c27d20973ccf21853e6f220e5789a8e42dab4 (main, 2026-12-23).          *)
(* Kubernetes: k8s.io/kubernetes v1.37.4 (the version in go.mod).          *)
(* Feature gates: the defaults of that ref.                                *)
(* Wiki (background; the code is the truth):                               *)
(*   https://github.com/reruno/kueue-llm-wiki/blob/main/wiki/              *)
(*   scheduler-internals.md and workload-lifecycle.md                      *)
(*                                                                         *)
(* Comments: "Origin:" as in Lifecycle. The fields @code, @env, @writes    *)
(* and @not-modeled in the line comments link this spec to the Kueue code  *)
(* (see docs/annotations.md). Lifecycle is the contract and has no links.  *)
(***************************************************************************)

\* The Kueue code below writes a fact of this spec, and the spec has no
\* step for it on purpose. The drift tool does not report these writers.
\* This spec has no priorities. The step UpdatePriority of the Preemption
\* spec covers the writer of spec.priority
\* (WorkloadPriorityClassReconciler.Reconcile), so it needs no field here.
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
\* @not-modeled: pkg/controller/elasticjobs.elasticJobUngater.releaseReclaimedQuota:
\*       the model has no partial preemption.
\* @not-modeled: pkg/workloadslicing.FinishReplacedWorkloadSlices: the model
\*       has no MultiKueue (it finishes the slots of a prebuilt Workload).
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
\* @not-modeled: pkg/controller/core/dqo: the model has no Dynamic Quota
\*       Orchestration.
\* @not-modeled: pkg/util/dqo: the model has no Dynamic Quota Orchestration.
\* @not-modeled: pkg/dra: the model has no DRA.
\* @not-modeled: pkg/util/dra: the model has no DRA.
\* @not-modeled: pkg/cache/scheduler/dra: the model has no DRA.
\* @not-modeled: pkg/debugger: debug code, not a controller.
\* @not-modeled: pkg/util/testing: test helpers.
\* @not-modeled: pkg/util/testingjobs: test helpers.

EXTENDS Naturals, FiniteSets, Sequences, KueueUtils

SliceRules == INSTANCE WorkloadSliceRules

CONSTANTS
    Workloads,        \* The Workloads. Each one belongs to its own Job.
    Quota,            \* The nominal quota of the ClusterQueue, in Pods.
    MaxCount,         \* The largest Pod count of one Workload.
    AdmissionChecks,  \* TRUE if the ClusterQueue has AdmissionChecks. A
                      \* configuration that tracks their states replaces
                      \* CheckNames of Lifecycle (see Checks).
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
    StopWaitsForPods, \* TRUE if the API server rejects write 3 of Job.Stop
                      \* (the restore of the Pod template) while
                      \* status.active > 0: Kubernetes 1.36 and later, with
                      \* the gate MutableSchedulingDirectivesForSuspendedJobs
                      \* (Beta, on by default). The model pins Kubernetes
                      \* 1.37, so the correct configurations set TRUE.
    WorkloadDeletion, \* TRUE if a user can delete a Workload object while
                      \* its Job stays (see Lifecycle).
    CQDeletion,       \* TRUE if a user can delete the ClusterQueue.
    WaitForPodsReady, \* TRUE if WaitForPodsReady is on. A PodsReady
                      \* timeout evicts the Workload and requeues it with a
                      \* backoff, or sets DeactivationTarget after
                      \* BackoffLimit requeues (by default 0: at once).
    WatchHistory,     \* The largest number of older objects of one Workload
                      \* that the informer keeps to deliver one by one
                      \* (hist). 0: the informer delivers all stacked writes
                      \* as one update, as after a relist.
    ElasticSlices     \* The Workload slots of each elastic Job, in
                      \* creation order: one sequence for each elastic Job
                      \* (see Lifecycle). <<>>: no elastic Job.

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
    /\ StopWaitsForPods \in BOOLEAN
    /\ WorkloadDeletion \in BOOLEAN
    /\ CQDeletion \in BOOLEAN
    /\ WaitForPodsReady \in BOOLEAN
    /\ WatchHistory \in Nat
    /\ \A k \in DOMAIN ElasticSlices :
           \A i \in DOMAIN ElasticSlices[k] : ElasticSlices[k][i] \in Workloads

QueueStates == {"none", "heap", "inadm", "nom", "out"}
CacheStates == {"none", "assumed", "synced"}
CQObjStates == {"live", "deleting", "gone"}

\* The stop policies (spec.stopPolicy) of a LocalQueue or a ClusterQueue.
AllStopPolicies == {"None", "Hold", "HoldAndDrain"}

\* The stop policies that a user can set on the LocalQueue and on the
\* ClusterQueue. By default ({}), the model does not track the stop
\* policies: the Workload reconciler can remove the reservation of a
\* Workload that is not admitted at any time (UnreserveOnQueueStop), as
\* for a queue that a user can stop at any time, and only the generic
\* Evict drains a queue. The configurations queue-stop* track them
\* (StopPolicies <- AllStopPolicies).
StopPolicies == {}

\* The model tracks the stop policies.
TracksStop == StopPolicies # {}

\* The LocalQueues. Each one points to the one ClusterQueue. By default,
\* the model has one LocalQueue. The configurations queue-stop-two-lq*
\* and finding-requeue-after-lq-stop have two
\* (LocalQueues <- TwoLocalQueues, LQOf <- LQOfTwo in MCControllers.tla).
LocalQueues == {"lq1"}

\* The LocalQueue of w (spec.queueName). It never changes in the model.
LQOf(w) == "lq1"

\* The largest number of restarts of the Kueue manager in a run (Restart).
\* By default (0), the manager does not restart. The configurations
\* restart* allow one restart (MaxRestarts <- OneRestart).
MaxRestarts == 0

\* requeuingStrategy.backoffLimitCount of WaitForPodsReady: Kueue evicts
\* and requeues a Workload after a PodsReady timeout at most this many
\* times, then it deactivates the Workload. By default (0), the first
\* timeout sets DeactivationTarget (TriggerDeactivation). The
\* configurations backoff* set 1 (BackoffLimit <- OneBackoff). It has an
\* effect only with WaitForPodsReady.
BackoffLimit == 0

\* The model tracks the requeue backoff of WaitForPodsReady.
TracksBackoff == WaitForPodsReady /\ BackoffLimit > 0

\* The states of the requeue condition of a Workload (bo).
BackoffStates == {"none", "wait", "off", "lq", "cq"}

\* The states of bo that the configuration can reach. A generic eviction
\* (Evict) and the eviction of an inactive Workload (EvictInactive) can
\* happen in every configuration, so "off" is always possible. "wait"
\* needs the backoff of WaitForPodsReady, and "lq" and "cq" need the stop
\* policies.
BoStates ==
    {"none", "off"} \cup (IF TracksBackoff THEN {"wait"} ELSE {})
                    \cup (IF TracksStop THEN {"lq", "cq"} ELSE {})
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
    created,       \* created[w]: the Workload object exists (see Lifecycle).
    replFor,       \* replFor[w]: the annotation
                   \* kueue.x-k8s.io/workload-slice-replacement-for (see
                   \* Lifecycle).
    checks,        \* checks[w][c]: the state of the AdmissionCheck c in
                   \* status.admissionChecks (see Lifecycle). The function
                   \* is empty if the model does not track the states.
    reclaimable,   \* reclaimable[w]: status.reclaimablePods (see
                   \* Lifecycle). Always 0 without ReclaimablePods.
    \* The Job object j (see Lifecycle!Jobs).
    \* @writes: api batch/Job
    suspended,     \* suspended[j]: spec.suspend of the Job.
    stopping,      \* stopping[j]: the Job has the annotation
                   \* kueue.x-k8s.io/stopping: write 1 of Job.Stop is done,
                   \* and write 3 is not (see StopJob). Kueue does not see
                   \* the Job as suspended then (IsSuspended). Always FALSE
                   \* if StopWaitsForPods is FALSE.
    jobDone,       \* jobDone[j]: the Job has a terminal condition.
    statusActive,  \* statusActive[j]: status.active of the Job, as the Job
                   \* controller last wrote it.
    parallelism,   \* parallelism[j]: spec.parallelism of the Job (see
                   \* Lifecycle).
    succeeded,     \* succeeded[j]: status.succeeded of the Job (see
                   \* Lifecycle). Always 0 without ReclaimablePods.
    \* The Pods of the Job.
    \* @writes: api core/Pod
    running,       \* running[j]: the active Pods: created and not
                   \* terminating. For the elastic Job, only the Pods
                   \* without the scheduling gate.
    terminating,   \* terminating[j]: the deleted Pods of the Job that are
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
    \* @writes: call pkg/cache/queue.Manager.UpdateClusterQueue
    \* @writes: call pkg/cache/queue.workqueueRequeuer.reconcile
    queue,         \* queue[w]: "heap": the scheduler can pop w.
                   \*   "nom": the scheduler popped w in this cycle and
                   \*   did not assume it yet.
                   \*   "inadm": w is in the inadmissible list. The
                   \*   scheduler does not pop it until an event moves it
                   \*   back to the heap.
                   \*   "out": the scheduler popped w, and the queue keeps
                   \*   the checkout until the patch result or the event.
                   \*   "none": w is not in the queue.
    \* The bulk-move map of the ClusterQueue in the queue manager
    \* (hashToBulkMoveReason, SchedulingEquivalenceHashing):
    \* @writes: call pkg/cache/queue.ClusterQueue.handleInadmissibleHash
    \* @writes: call pkg/cache/queue.workqueueRequeuer.reconcile
    bulkMoved,     \* bulkMoved: the scheduling hashes (Hash) of the NoFit
                   \* Workloads since the inadmissible Workloads last moved
                   \* back to the heap. The queue puts a Workload with such
                   \* a hash in the inadmissible list, not in the heap.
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
    inflight,      \* inflight[w]: the last admission patch of w is in
                   \* flight. Its copy is copyDT[w], copyCount[w] and
                   \* copyChecks[w].
    older,         \* older[w]: the copies (PatchCopyType: DeactivationTarget
                   \* and the check states) of the older
                   \* admission patches of w that are still in flight. A
                   \* patch becomes older when the scheduler pops w again
                   \* while it is in flight (Pop): then the cache has no
                   \* entry of w (only with the code behavior of finding 1
                   \* or 6). Two older patches with the same copy are one
                   \* element (see "Model limits", 1). Always {} in the
                   \* correct configurations (AtMostOnePatchInFlight).
    \* @writes: none: the scheduler keeps the copy that it popped in its
    \*       entry, in the assumed cache entry and in the admission patch.
    copyDT,        \* copyDT[w]: DeactivationTarget in the copy of w that the
                   \* scheduler popped (Pop). FALSE if the scheduler holds
                   \* no copy of w (queue[w] # "nom" and ~inflight[w]).
    copyCount,     \* copyCount[w]: the count in the copy of w that the
                   \* scheduler popped last (Pop). The admission patch and
                   \* the assumed cache entry use it. It stays after the
                   \* patch, because the assumed entry stays until the
                   \* event handler replaces it.
    copyChecks,    \* copyChecks[w]: the check states in the copy of w that
                   \* the scheduler popped (Pop). The admission patch writes
                   \* them. PendingChecks if the scheduler holds no copy of
                   \* w, as for copyDT.
    \* The store preemptionExpectations of the preemptor:
    \* @writes: call pkg/util/expectations.Store.ExpectUIDs
    \* @writes: call pkg/util/expectations.Store.ObservedUID
    preemptExpected, \* preemptExpected[w]: the preemptor issued the eviction
                   \* of w and did not observe it yet: the store has the UID
                   \* of w. The preemptor does not evict w again until then.
                   \* The elastic ungater has its own store of the same type
                   \* (see the @not-modeled field of ElasticJob).
    \* @writes: none: the informer of Kueue keeps the copy, and the event
    \*       handler gives it to the cache and the queue (HandleEvent).
    seen,          \* seen[w]: the Workload w as the informer of Kueue last
                   \* delivered it to the event handler: a record like
                   \* Obj(w). The queue, the cache and the reconcilers read
                   \* this copy (see docs/informer-copy.md).
    \* @writes: none: the model tracks the writes that the event handler
    \*       did not handle yet.
    stale,         \* stale[w]: the API server has a write to w that the
                   \* informer did not deliver yet: the resourceVersion of
                   \* seen[w] is old. seen[w] can still have the same
                   \* fields as Obj(w), for example after a deactivation
                   \* and a reactivation.
    \* @writes: none: the watch of the informer keeps the objects that it
    \*       did not deliver yet.
    hist,          \* hist[w]: the older objects of w that the informer did
                   \* not deliver yet, oldest first: the objects between
                   \* seen[w] and Obj(w). The informer delivers them one by
                   \* one before Obj(w) (HandleEvent). It keeps at most
                   \* WatchHistory of them: a write that finds hist[w] full
                   \* does not keep the object before it (see MarkWrite).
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
    cqMem,         \* cqMem: the ClusterQueue in the scheduler cache and in
                   \*   the queue manager. "active", "terminating"
                   \*   (TerminateClusterQueue), "none" (the delete event
                   \*   removed it).
    \* The stop policies of the queues (see StopPolicies). All LocalQueues
    \* point to the one ClusterQueue.
    \* @writes: api kueue.x-k8s.io/LocalQueue
    lqStop,        \* lqStop[q]: spec.stopPolicy of the LocalQueue q: "None",
                   \*   "Hold" or "HoldAndDrain".
    cqStop,        \* cqStop: spec.stopPolicy of the ClusterQueue.
    \* The restarts of the Kueue manager (Restart).
    \* @writes: none: the model counts the restarts to bound them.
    restarts,      \* restarts: the number of restarts of the manager, or of
                   \*   the changes of the leader, in this run.
    \* @writes: none: the API server still processes the admission patches
    \*       that the manager sent before its restart.
    orphan,        \* orphan[w]: the copies (PatchCopyType) of the admission
                   \*   patches of w that the manager sent before a restart,
                   \*   and that the API server did not process yet. The new
                   \*   manager does not know them (see OrphanPatchCommits).
    \* The requeue of a Workload after an eviction, in the Workload object
    \* (the condition Requeued and status.requeueState). The release after
    \* an eviction sets Requeued=False, except for the reason Preempted
    \* (IsRequeuedOnEviction). The queue keeps a Workload with
    \* Requeued=False in the inadmissible list (Parked) until a second
    \* write sets Requeued=True. The reason of Requeued=False tells which
    \* component writes Requeued=True.
    \* @writes: api kueue.x-k8s.io/Workload
    bo,            \* bo[w]: for a Workload without a reservation, the
                   \*   condition Requeued and requeueAt:
                   \*   "none": Requeued is True or not set, and requeueAt
                   \*   is not set.
                   \*   "wait": status.requeueState.requeueAt is set, and
                   \*   Requeued=False (reason PodsReadyTimeout).
                   \*   "off": requeueAt is not set, and Requeued=False with
                   \*   a reason that the Workload reconciler clears for an
                   \*   active Workload (Deactivated, PodsReadyTimeout or
                   \*   AdmissionCheck, SetRequeuedActive).
                   \*   "lq": Requeued=False with the reason
                   \*   LocalQueueStopped (SetRequeuedLQ).
                   \*   "cq": Requeued=False with the reason
                   \*   ClusterQueueStopped (SetRequeuedCQ).
                   \*   For a Workload with a reservation, the value that
                   \*   the release writes, from the reason of the
                   \*   Evicted condition ("none" if not evicted or
                   \*   preempted). Before the release, the condition
                   \*   Requeued of such a Workload is never False, and no
                   \*   step reads it. So one variable holds both facts.
                   \*   "wait" also means that requeueAt is set.
    rqCount        \* rqCount[w]: status.requeueState.count, 0 if
                   \*   requeueState is not set.

wlVars    == <<count, active, reserved, admission, admitted, evicted, finished,
              deleting, gone, dt, created, replFor, checks, reclaimable>>
jobVars   == <<suspended, stopping, running, jobDone, statusActive, terminating,
              parallelism, succeeded>>
schedVars == <<queue, bulkMoved, cache, inflight, older, copyDT, copyCount, copyChecks,
              preemptExpected>>
mgrVars   == <<restarts, orphan>>
boVars    == <<bo, rqCount>>
\* cqVars also holds the variables of the restart and of the backoff: few
\* steps change them, and all other steps keep cqVars.
cqVars    == <<cqObj, cqMem, lqStop, cqStop, mgrVars, boVars>>
vars      == <<wlVars, jobVars, schedVars, seen, stale, hist, cqVars>>

\* The variables that Lifecycle does not have, except stale and hist. A
\* step that reuses a step of Lifecycle keeps them unchanged, and
\* MarkWrite changes stale and hist.
codeVars  == <<gone, dt, stopping, statusActive, terminating, schedVars, seen, cqVars>>

\* The contract. All its constants and variables have the same names here,
\* so the refinement mapping is the identity on them.
Contract == INSTANCE Lifecycle WITH nominalQuota <- Quota

\* The AdmissionChecks whose states the model tracks (see Lifecycle!CheckNames).
\* {} if the configuration uses the abstract check states of the
\* contract (the default).
Checks        == Contract!Checks
CheckStates   == Contract!CheckStates
TracksChecks  == Contract!TracksChecks

\* The gate ReclaimablePods is in the model (see Lifecycle!ReclaimablePods).
\* A configuration replaces the operator of Lifecycle:
\* ReclaimablePods <- [Lifecycle] ReclaimablePodsOn.
Reclaims == Contract!ReclaimablePods
PendingChecks == Contract!PendingChecks

\* DeactivationTarget can be set: by a PodsReady timeout
\* (WaitForPodsReady), or for a Rejected check (TracksChecks).
DTPossible == WaitForPodsReady \/ TracksChecks

\* The fields of one Workload object that a copy holds (see Obj).
CopyType ==
    [active: BOOLEAN, reserved: BOOLEAN, admitted: BOOLEAN, evicted: BOOLEAN,
     finished: BOOLEAN,
     deleting: IF WorkloadDeletion THEN BOOLEAN ELSE {FALSE},
     gone: IF WorkloadDeletion THEN BOOLEAN ELSE {FALSE},
     dt: IF DTPossible THEN BOOLEAN ELSE {FALSE},
     count: 0..MaxCount, admission: 0..MaxCount, created: BOOLEAN,
     checks: [Checks -> CheckStates],
     bo: BoStates,
     reclaimable: IF Reclaims THEN 0..MaxCount ELSE {0}]

\* The copy of the scheduler for one admission patch: DeactivationTarget
\* and the check states of the copy that the scheduler popped.
PatchCopyType ==
    [dt: IF DTPossible THEN BOOLEAN ELSE {FALSE}, checks: [Checks -> CheckStates]]

-----------------------------------------------------------------------------
(* Derived facts                                                           *)

\* The facts of the contract, with the same meaning here: the quota of w
\* counts in the API server, the Pods that run over all Jobs, and w waits
\* for a reservation.
Charged(w)  == Contract!Charged(w)
RunningPods == Contract!RunningPods
Pending(w)  == Contract!Pending(w)

\* The elastic Job and its slots, as in the contract.
IsSlice(w)    == Contract!IsSlice(w)
SliceIndex(w) == Contract!SliceIndex(w)
JobOf(w)      == Contract!JobOf(w)
Jobs          == Contract!Jobs
SlicesOf(j)   == Contract!SlicesOf(j)
NoSlice       == Contract!NoSlice

\* The Pods that terminate, over all Jobs.
TerminatingPodsTotal == SumOver(terminating, Jobs)

\* w can be in the queue.
\* @code: pkg/workload.IsAdmissible
\* Note: IsAdmissible examines DeletionTimestamp.IsZero() (PR #21023).
Admissible(w) == active[w] /\ created[w] /\ Pending(w) /\ ~deleting[w]

\* The LocalQueue of w has a stop policy other than None. Then the queue
\* manager has no LocalQueue of w: the LocalQueue controller removed it
\* (Manager.DeleteLocalQueue, see SetLQStop).
LQStopped(w) == lqStop[LQOf(w)] # "None"

-----------------------------------------------------------------------------
(* The informer copy (see docs/informer-copy.md)                           *)

\* The Workload object of w in the API server, as a record of the fields
\* that a copy holds. For a Workload that is not a slot, count and created
\* never change, and the admission is the count if reserved, else 0 (a
\* lemma of IndInv).
Obj(w) ==
    [active |-> active[w], reserved |-> reserved[w], admitted |-> admitted[w],
     evicted |-> evicted[w], finished |-> finished[w],
     deleting |-> deleting[w], gone |-> gone[w], dt |-> dt[w],
     count |-> count[w], admission |-> admission[w], created |-> created[w],
     checks |-> checks[w], bo |-> bo[w], reclaimable |-> reclaimable[w]]

\* The informer delivered the current object of w to the event handler.
\* Else a write to w is not handled yet: the event handler gets the update
\* event from seen[w] to Obj(w) in HandleEvent. The model needs the flag
\* stale, and not only seen[w] # Obj(w): two writes can give back the old
\* fields (spec.active false, then true), and the informer still delivers
\* their events.
Synced(w) == ~stale[w]

\* A write to the Workload object gets a new resourceVersion, so the
\* informer delivers an event later (HandleEvent). A write that changes no
\* field of the model is the same as no write: the API server stores no
\* new object if the write changes nothing, and else the event changes
\* nothing in the cache or the queue. Put MarkWrite after the writes of
\* the step. Writes can stack before the informer delivers them. If the
\* informer did not deliver the object before the write, it keeps that
\* object in hist[w], if hist[w] is not full. Else the informer delivers
\* the writes before and after it as one update, as after a relist.
MarkWrite(w) ==
    /\ stale' = [stale EXCEPT ![w] = @ \/ Obj(w)' # Obj(w)]
    /\ hist'  = [hist  EXCEPT ![w] =
                     IF stale[w] /\ Obj(w)' # Obj(w) /\ Len(@) < WatchHistory
                     THEN Append(@, Obj(w)) ELSE @]

\* The object of w that the informer delivers next: the oldest object of
\* hist[w], or the current object. With WatchHistory = 0, it is always
\* the current object.
Delivered(w) == IF hist[w] = <<>> THEN Obj(w) ELSE Head(hist[w])

\* The status of w in a copy c, as workload.Status computes it. The lemmas
\* also use CopyPending and CopyCharged on a record like Local(w).
CopyPending(c)    == ~c.reserved /\ ~c.finished
CopyCharged(c)    == c.reserved /\ ~c.finished
CopyAdmissible(c) == c.active /\ CopyPending(c) /\ ~c.deleting /\ ~c.gone

\* The queue keeps the copy c of a Workload in the inadmissible list, and
\* no move takes it back to the heap: c has Requeued=False (see bo). The
\* queue reads it only for a copy without a reservation. For such a copy,
\* "wait" means Requeued=False too (the release sets it), so the time
\* does not matter. It is a separate operator, so that
\* MCControllers.broken-backoff-ignored.cfg can replace it.
\* @code: pkg/cache/queue.ClusterQueue.backoffWaitingTimeExpired
\* Note: backoffWaitingTimeExpired returns false if Requeued=False, or if
\*       requeueAt is in the future.
Parked(c) == c.bo # "none"

\* A strict write: the writer reads seen[w] and sends its resourceVersion
\* (an update, a Server-Side Apply with a resourceVersion, or a merge
\* patch with a resourceVersion). The API server rejects the write with a
\* conflict if the Workload changed after seen[w]. The model has only the
\* writes that succeed: seen[w] is the current object, so the guards of
\* these steps read the current fields. A write that fails changes nothing,
\* and the controller tries again in a later reconcile.
\* @code: pkg/workload/patching.baseSSAWorkload
\* @code: pkg/util/client.executePatch
\* Note: baseSSAWorkload sets the resourceVersion if strict is true (the
\*       default of PatchAdmissionStatus and PatchStatus). Patch and
\*       PatchStatus of pkg/util/client are strict by default.
StrictWrite(w) == Synced(w) /\ ~gone[w]

\* A write of a user. It applies to the current object.
UserWrite(w) == created[w] /\ ~gone[w]


-----------------------------------------------------------------------------
(* The scheduler cache and the queue                                       *)

\* The Pod count that the scheduler requests for the copy c: the count
\* without the reclaimable Pods (totalRequestsFromPodSets).
\* @code: pkg/workload.PodSetsCountsAfterReclaim
ReqCount(c) == c.count - Min(c.reclaimable, c.count)

\* The usage of the cache entry of w (workload.Info.ResourceUsage). The
\* assumed entry has the count of the popped copy. An entry of the event
\* handler has the admission of seen, capped at its count: for a slot,
\* the count of the slot; for another Workload, the count without the
\* reclaimable Pods (totalRequestsFromAdmission). For a Workload that is
\* not a slot, the admission is never below that count: the scheduler
\* reserved the requested count of an older copy, and the reclaimable
\* count only grows here (Controllers has no partial admission). So the
\* charge is that count. Without ReclaimablePods, the count of the copy
\* of such a Workload is its count, so both entries charge the count.
\* @code: pkg/workload.totalRequestsFromAdmission
EntryCharge(w) ==
    IF ~IsSlice(w)
    THEN IF Reclaims /\ cache[w] = "assumed" THEN copyCount[w]
         ELSE count[w] - Min(seen[w].reclaimable, count[w])
    ELSE IF cache[w] = "assumed" THEN copyCount[w]
    ELSE Min(seen[w].admission, seen[w].count)

\* Another cache entry of the same elastic Job covers the entry of the
\* slot w: it has a larger usage, or the same usage and a later creation.
\* The cache leaves a covered slot out of cq.Workloads and does not charge
\* it. When the covering entry goes, the cache charges the slot again.
\* Model limit: two slots never have the same creation time (in Kueue,
\* two slots with the same usage, created in the same second, both stay
\* charged).
\* @code: pkg/cache/scheduler.covers
\* @code: pkg/cache/scheduler.clusterQueue.coveredByChargedSlice
\* @code: pkg/cache/scheduler.clusterQueue.unchargeSlicesCoveredBy
\* @code: pkg/cache/scheduler.clusterQueue.untrackChargedSlice
Covered(w) ==
    /\ IsSlice(w)
    /\ \E v \in SlicesOf(JobOf(w)) \ {w} :
           /\ cache[v] # "none"
           /\ SliceRules!CoversSlice(EntryCharge(v), EntryCharge(w),
                                     SliceIndex(v) > SliceIndex(w))

\* The snapshot contains the cache entries that the ClusterQueue charges.
InChargedSnapshot(w) == cache[w] # "none" /\ ~Covered(w)

\* The quota that the scheduler cache charges for each Workload.
CacheChargeAt(w) == IF InChargedSnapshot(w) THEN EntryCharge(w) ELSE 0
CacheCharge == [w \in Workloads |-> CacheChargeAt(w)]

\* The quota that the scheduler sees as used.
CacheUsage == SumOver(CacheCharge, Workloads)

\* The charge of the slot that w replaces, if the snapshot charges it.
\* The flavor assigner then needs only the difference.
\* @code: pkg/workloadslicing.ReplacedWorkloadSlice
\* @code: pkg/scheduler/flavorassigner.Assignment.append
ReplacedCredit(w) == SliceRules!ReplacementCredit(replFor[w], NoSlice, CacheChargeAt)

\* The free quota in the cache covers the requested count of the copy of
\* w, less the charge of the slot that w replaces.
\* @code: pkg/scheduler/flavorassigner.FlavorAssigner.AssignFlavors
QuotaFitsSnapshot(w) == CacheUsage - ReplacedCredit(w) + ReqCount(seen[w]) <= Quota

\* The capacity of the only Ready hostname in the TAS copy check.
\* Zero keeps TAS outside the scope of the other configurations.
TASNodeCapacity == 0

\* Each TAS assignment uses this hostname. Its occupancy is the cache
\* charge, including an assumed Workload whose patch has yet to commit.
\* @code: pkg/cache/scheduler.TASFlavorCache.updateUsage
\* @code: pkg/cache/scheduler.Cache.snapshotTopologyDomainUsages
TASSnapshotUsage == CacheUsage

\* The first TAS pass uses the Pod count of the queue copy and the
\* capacity of the snapshot. This case has no residual or non-TAS Pods,
\* so the charge covers all occupied slots.
\* @code: pkg/cache/scheduler.TASFlavorSnapshot.findTopologyAssignment
\* @code: pkg/cache/scheduler.TASFlavorSnapshot.Fits
TASFitsSnapshot(w) ==
    TASNodeCapacity = 0 \/ TASSnapshotUsage + seen[w].count <= TASNodeCapacity

FitsSnapshot(w) == QuotaFitsSnapshot(w) /\ TASFitsSnapshot(w)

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
DropFromCache(w) == Delivered(w).finished \/ ~Delivered(w).active

\* What the event handler does with the cache entry when w goes back to
\* pending: it deletes the entry.
\* @code: pkg/controller/core.WorkloadReconciler.handleBackToPendingWorkload
\* Note: handleBackToPendingWorkload calls cache.DeleteWorkload.
CacheOnPending(w) == "none"

\* The cache entry of w after the event handler handles the update from
\* seen[w] to Obj(w). The delete event of w removes every entry, also an
\* assumed one. The cache adds no Workload to a ClusterQueue that it
\* removed. For an update from pending to pending, the handler does not
\* change the cache, so the assumed entry of the scheduler stays.
\* @code: pkg/controller/core.WorkloadReconciler.handleDelete
\* @code: pkg/controller/core.WorkloadReconciler.handlePendingWorkload
\* @code: pkg/cache/scheduler.Cache.addOrUpdateWorkloadWithoutLock
\* Note: handleDelete calls cache.ForgetWorkload ("Delete from cache
\*       unconditionally"). handlePendingWorkload updates only the queue.
\*       addOrUpdateWorkloadWithoutLock returns ErrCqNotFound for a
\*       ClusterQueue that the cache removed.
CacheAfterEvent(w) ==
    IF Delivered(w).gone \/ cqMem = "none" \/ DropFromCache(w) THEN "none"
    ELSE IF Delivered(w).reserved THEN "synced"
    ELSE IF CopyCharged(seen[w]) THEN CacheOnPending(w)
    ELSE cache[w]

\* The queue manager finds the ClusterQueue of w when the event of w asks
\* it to move the inadmissible Workloads back to the heap. It looks up the
\* LocalQueue of w in its own map, and returns early if the map has no
\* LocalQueue: the LocalQueue controller removed it for a stop policy
\* other than None (DeleteLocalQueue). The requeue worker then does not
\* run, and the bulk-move map is not cleared. The cache update in the
\* action of the call still happens.
\* Open finding 19: with two LocalQueues, a Workload of a stopped
\* LocalQueue frees quota (it finishes, becomes inactive, goes back to
\* pending, or is deleted), and a Workload of the other LocalQueue waits in
\* the inadmissible list while the quota is free. It breaks
\* InadmissibleRetried. The same root cause as the open upstream issue
\* https://github.com/kubernetes-sigs/kueue/issues/16526 (there, for a
\* deleted LocalQueue). Override: RequeueFindsCQAlways.
\* @code: pkg/cache/queue.Manager.QueueAssociatedInadmissibleWorkloadsAfter
\* @code: pkg/cache/queue.Manager.DeleteLocalQueue
\* Note: QueueAssociatedInadmissibleWorkloadsAfter calls action, then
\*       returns if m.localQueues[qKey] is nil, before
\*       notifyRetryInadmissibleWithoutLock.
RequeueFindsCQ(w) == ~LQStopped(w)

\* An update from a copy with a reservation to a Workload with a
\* reservation and a lower count. The earlier cases of handleUpdate take
\* the finished, inactive and back-to-pending updates. The other trigger
\* of shouldRequeueInadmissibleWorkloads, a change of reclaimablePods, is
\* ReclaimRequeues.
\* @code: pkg/controller/core.shouldRequeueInadmissibleWorkloads
\* @code: pkg/workloadslicing.ScaledDown
ScaledDownWhileReserved(w) ==
    CopyCharged(seen[w]) /\ Delivered(w).reserved /\ Delivered(w).count < seen[w].count

\* The update of an admitted Workload changes the reclaimable count, so the
\* quota of the Pods that succeeded is free: the event handler moves the
\* inadmissible Workloads back to the heap. n is the new copy.
\* @code: pkg/controller/core.shouldRequeueInadmissibleWorkloads
ReclaimRequeues(w, n) ==
    seen[w].admitted /\ n.admitted /\ seen[w].reclaimable # n.reclaimable

\* The event of w makes the queue move the inadmissible Workloads back to
\* the heap: w is deleted, finished or inactive, w goes back to pending,
\* or a slot of the elastic Job with a reservation gets a lower count (a
\* scale-down in place, PR #6395).
\* @code: pkg/controller/core.WorkloadReconciler.handleFinishedOrInactiveWorkload
\* @code: pkg/controller/core.WorkloadReconciler.handleBackToPendingWorkload
\* @code: pkg/controller/core.WorkloadReconciler.handleDelete
\* @code: pkg/cache/queue.Manager.QueueAssociatedInadmissibleWorkloadsAfter
\* @code: pkg/cache/queue.queueInadmissibleWorkloads
\* Note: handleFinishedOrInactiveWorkload and handleBackToPendingWorkload
\*       both call QueueAssociatedInadmissibleWorkloadsAfter.
\* An update from pending to pending or to reserved does not move them.
\* The create event (seen[w] is not created) does not move them. The
\* queue manager finds the ClusterQueue through the LocalQueue of w
\* (RequeueFindsCQ).
\* @code: pkg/controller/core.WorkloadReconciler.handleCreate
RequeuesInadmissible(w) ==
    LET n == Delivered(w) IN
    /\ seen[w].created
    /\ RequeueFindsCQ(w)
    /\ \/ n.gone \/ n.finished \/ ~n.active
       \/ CopyCharged(seen[w]) /\ CopyPending(n)
       \/ ScaledDownWhileReserved(w)
       \/ ReclaimRequeues(w, n)

\* The scheduling hash of w in the copy c (SchedulingEquivalenceHashing,
\* Beta, on by default). The hash has the priority, the Pod template, the
\* count and the requests of the PodSet, and the annotation
\* replacement-for of a slot. Model assumption: all Workloads have the
\* same priority and the same Pod template, and one Pod uses one unit of
\* the one resource. So two Workloads with the same count have the same
\* hash, except a slot with replacement-for. With different counts, the
\* hashes differ: the configurations with counts 1..2 check both cases.
\* The count is the count without the reclaimable Pods (effectiveCount).
\* @code: pkg/workload.computeSchedulingHash
Hash(c, w) == <<ReqCount(c), replFor[w]>>

\* All hashes.
Hashes == (0..MaxCount) \X (Workloads \cup {NoSlice})

\* A change of the check states does not move an inadmissible Workload
\* back to the heap: admissibilityStatusChanged does not examine
\* status.admissionChecks.
\* Open finding 17: the scheduler does not nominate the copy of an
\* evicted Workload with a Retry check, and puts the Workload in the
\* inadmissible list (RejectFailedChecks). The Workload reconciler sets
\* the check to Pending (ResetRetryChecks). Without a requeue backoff
\* (requeueAfterSeconds), no other status field changes, so the Workload
\* stays in the inadmissible list until an event of another Workload or
\* of the ClusterQueue moves it back. It breaks InadmissibleRetried.
\* Override: InadmissibleLeavesOnCheckReset.
\* @code: pkg/cache/queue.admissibilityStatusChanged
InadmissibleStays(w, n) == TRUE

\* The queue entry of w after the event handler handles the update from
\* seen[w] to Obj(w). The queue does not push a Workload that the
\* scheduler checked out. An inadmissible Workload stays inadmissible if
\* its spec and its Evicted condition did not change. A Workload that the
\* scheduler popped in this cycle ("nom") stays with the scheduler. The
\* queue manager adds no Workload to a ClusterQueue that it removed. An
\* update from a finished copy takes the default branch of handleUpdate,
\* which does not change the queue. A Workload that is not in the heap,
\* and whose hash a NoFit moved to the inadmissible list (bulkMoved), goes
\* to the inadmissible list (BestEffortFIFO). A Workload whose backoff
\* did not end (Parked) goes to the inadmissible list, if it is not in
\* the heap. A change of the backoff (requeueState, Requeued) or of the
\* reclaimable count takes a Workload out of the inadmissible list
\* (admissibilityStatusChanged).
\* @code: pkg/controller/core.WorkloadReconciler.handleUpdate
\* @code: pkg/cache/queue.ClusterQueue.PushOrUpdate
\* Note: PushOrUpdate examines HasInflight, admissibilityStatusChanged,
\*       UpdateInadmissible and hashToBulkMoveReason.
QueueAfterEvent(w) ==
    LET n == Delivered(w) IN
    IF queue[w] = "nom" THEN "nom"
    ELSE IF n.gone \/ n.finished \/ ~n.active \/ cqMem = "none" \/ LQStopped(w) THEN "none"
    ELSE IF seen[w].finished THEN queue[w]
    ELSE IF ~(CopyAdmissible(n) /\ n.created) THEN "none"
    ELSE IF queue[w] = "out" THEN "out"
    ELSE IF queue[w] = "inadm" /\ CopyPending(seen[w])
            /\ seen[w].evicted = n.evicted /\ seen[w].bo = n.bo
            /\ seen[w].reclaimable = n.reclaimable
            /\ InadmissibleStays(w, n) THEN "inadm"
    ELSE IF queue[w] # "heap" /\ Parked(n) THEN "inadm"
    ELSE IF queue[w] # "heap" /\ Hash(n, w) \in bulkMoved THEN "inadm"
    ELSE "heap"

\* An SSA of the scheduler from its copy of w applies to the current
\* Workload in the API server. With the default gates, the write is a
\* Server-Side Apply without a resourceVersion, and WithRetryOnConflict has
\* no effect on it. metadata.generation in the apply is not a
\* precondition. So a change of spec.active after the pop does not stop
\* the write. (With WorkloadRequestUseMergePatch on, the merge patch
\* retries on conflict and applies the update to the new object, with the
\* same result.) The admission patch and the eviction of an assumed
\* Workload (Preempt) use it.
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

\* Kueue sees the Job j as suspended: spec.suspend is set, and the Job
\* has no stopping annotation (write 3 of Job.Stop is done).
\* @code: pkg/controller/jobs/job.Job.IsSuspended
IsSuspended(j) == suspended[j] /\ ~stopping[j]

\* The API server rejects write 3 of Job.Stop for the Job j: the write
\* changes the Pod template (it removes the annotation and the label that
\* Kueue added at the start), and the gate
\* MutableSchedulingDirectivesForSuspendedJobs (Beta, on by default from
\* Kubernetes 1.36) allows a change of the template of a suspended Job only
\* with status.active = 0 (shouldAllowMutablePodTemplate in
\* pkg/registry/batch/job/strategy.go of k8s.io/kubernetes v1.37.4).
\* Upstream: https://github.com/kubernetes-sigs/kueue/issues/18004; the
\* open PR https://github.com/kubernetes-sigs/kueue/pull/18005 defers
\* write 3 until the Job has no active Pods.
RestoreFails(j) == StopWaitsForPods /\ statusActive[j] > 0

\* The job reconciler sees the Job as stopped.
\* @code: pkg/controller/jobframework.JobReconciler.reconcileEvicted
\* @code: pkg/controller/jobs/job.Job.IsActive
\* Note: reconcileEvicted waits for !job.IsActive(). IsActive is
\*       status.active != 0. status.active does not count terminating
\*       Pods (Kubernetes Job controller, Controller.syncJob:
\*       job.Status.Active = active, from FilterActivePods). stopJob
\*       returns the error of write 3 before this check (IsSuspended).
JobInactive(w) == IsSuspended(JobOf(w)) /\ statusActive[JobOf(w)] = 0

\* The Workload reconciler sets Admitted only for an active Workload. Do
\* not use the name CanAdmit: it is an operator of Lifecycle.
\* @code: pkg/controller/core.WorkloadReconciler.Reconcile
\* Note: Reconcile calls reconcileInactive before syncAdmittedCondition.
AdmitsOnlyActive(w) == active[w]

\* The status.active value after a Pod change.
StatusAfter(w, n) == IF JobStatusLag THEN statusActive[w] ELSE n

\* The queue entry of w after a failed admission patch. The queue manager
\* reads the Workload from the informer (seen[w]), and the queue keeps that
\* copy. It does not requeue a Workload that is gone, or a Workload of a
\* ClusterQueue that it removed.
\* @code: pkg/cache/queue.Manager.requeueWorkloadLocked
\* @code: pkg/cache/queue.ClusterQueue.RequeueIfNotPresent
\* Note: requeueWorkloadLocked reads the cached client ("The client is
\*       cached") and requeues only if workload.IsAdmissible.
\*       FailedAfterNomination is an immediate requeue
\*       (RequeueIfNotPresent).
RequeueAfterFail(w) ==
    IF CopyAdmissible(seen[w]) /\ cqMem # "none" /\ ~LQStopped(w)
    THEN IF Parked(seen[w]) THEN "inadm" ELSE "heap"
    ELSE "none"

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
\* w goes back to the heap, and the scheduler uses the free quota again. A
\* fix of finding 6 that keeps the assumed entry must also requeue them
\* here. Else a Workload can wait in the inadmissible list for good while
\* the quota is free (MCControllers.broken-patch-fail-no-requeue.cfg).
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

\* The queue entry of v after a move of the inadmissible Workloads back to
\* the heap: the move skips a Workload whose backoff did not end.
\* @code: pkg/cache/queue.queueInadmissibleWorkloadsWithRetry
\* Note: queueInadmissibleWorkloadsWithRetry skips a Workload if
\*       !backoffWaitingTimeExpired.
MoveBack(c, x) == IF x = "inadm" /\ ~Parked(c) THEN "heap" ELSE x

\* The queue after a step of w: q for w. If move, the queue moves the
\* inadmissible Workloads back to the heap, also w if q is "inadm" (the
\* worker runs after the step of w). The queue holds the copy c of w
\* after the step (the copy of the event in HandleEvent).
QueueMove(w, c, q, move) ==
    [v \in Workloads |->
        LET x == IF v = w THEN q ELSE queue[v]
        IN  IF move THEN MoveBack(IF v = w THEN c ELSE seen[v], x) ELSE x]

\* The bulk-move map after a step: a move back to the heap clears it.
\* @code: pkg/cache/queue.queueInadmissibleWorkloadsWithRetry
\* Note: queueInadmissibleWorkloadsWithRetry clears hashToBulkMoveReason
\*       before it moves the Workloads.
BulkAfter(move) == IF move THEN {} ELSE bulkMoved

\* The queue after a failed patch of w: q for w, and the inadmissible
\* Workloads move back if RequeueOnPatchFail(w) and the scheduler removes
\* the assumed entry of w.
QueueAfterFail(w, q) ==
    QueueMove(w, seen[w], q, RequeueOnPatchFail(w) /\ cache[w] = "assumed")

\* The bulk-move map after a failed patch of w (see QueueAfterFail).
BulkAfterFail(w) == BulkAfter(RequeueOnPatchFail(w) /\ cache[w] = "assumed")

\* The queue entry of w after a pop that does not fit. NoFit is not an
\* immediate requeue for BestEffortFIFO, so w goes to the inadmissible
\* list. The informer read is as in RequeueAfterFail.
\* @code: pkg/scheduler.Scheduler.requeueAndUpdate
\* @code: pkg/cache/queue.ClusterQueue.requeueIfNotPresent
\* Note: requeueAndUpdate calls RequeueWorkload.
RequeueAfterNoFit(w) == IF CopyAdmissible(seen[w]) /\ ~LQStopped(w) THEN "inadm" ELSE "none"

\* The queue after a pop of w that does not fit. If w goes to the
\* inadmissible list, the queue also moves the Workloads in the heap with
\* the same hash there (SchedulingEquivalenceHashing, BestEffortFIFO). The
\* heap holds the copy of the last event (seen).
\* @code: pkg/cache/queue.ClusterQueue.requeueIfNotPresent
\* @code: pkg/cache/queue.ClusterQueue.handleInadmissibleHash
\* Note: requeueIfNotPresent calls handleInadmissibleHash for the reason
\*       NoFit, after InsertInadmissible.
QueueAfterNoFit(w) ==
    LET q == RequeueAfterNoFit(w)
        h == Hash(seen[w], w)
    IN  [v \in Workloads |->
            IF v = w THEN q
            ELSE IF q = "inadm" /\ queue[v] = "heap" /\ Hash(seen[v], v) = h
            THEN "inadm"
            ELSE queue[v]]

\* The bulk-move map after a pop of w that does not fit.
BulkAfterNoFit(w) ==
    IF RequeueAfterNoFit(w) = "inadm" THEN bulkMoved \cup {Hash(seen[w], w)}
    ELSE bulkMoved

\* The job reconciler removes the finalizer of a deleted Workload when the
\* Job is suspended (or done). It does not examine status.active:
\* reconcileDeletedWorkload removes the finalizer in the same reconcile,
\* right after stopJob returns without an error. reconcileEvicted waits
\* for !job.IsActive(); this branch does not. With StopWaitsForPods, stopJob
\* returns the error of write 3 while status.active > 0, so the finalizer
\* stays until then (IsSuspended), and the finding needs
\* StopWaitsForPods = FALSE (Kubernetes before 1.36). The same shape: for a running
\* Job that stops to match its Workload, ensureMatchingWorkload stops the
\* Job (stopJobWithoutMatchingWorkload), then deletes the Workload and
\* removes the finalizer (deleteNotMatchingWorkloads, workload.Delete).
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
\* drained (Lifecycle!CanRemove). Turned off by StopWaitsForPods = TRUE.
FinalizerRemovable(w) == IsSuspended(JobOf(w)) \/ jobDone[JobOf(w)]

\* The scheduler processes at most one head of the ClusterQueue in a cycle.
\* While a popped Workload waits for Assume, the scheduler pops no other
\* Workload.
\* @code: pkg/cache/queue.Manager.heads
\* Note: heads does one Pop for each ClusterQueue.
NoCycleInProgress == \A v \in Workloads : queue[v] # "nom"

\* The scheduler pops w from the heap of an active ClusterQueue in a new
\* cycle. The queue manager pops only from an active ClusterQueue, and the
\* snapshot skips an inactive one. Pop, RejectNoFit and DropAccounted are
\* the results of the pop.
\* @code: pkg/scheduler.Scheduler.schedule
\* @code: pkg/cache/queue.Manager.heads
\* @code: pkg/cache/scheduler.skipInactiveCQReason
\* Note: schedule calls Heads, then Snapshot. heads examines
\*       ClusterQueueActive.
HeadOfActiveCQ(w) ==
    queue[w] = "heap" /\ cqMem = "active" /\ cqStop = "None" /\ NoCycleInProgress

\* The popped w is a new head: the cache does not charge w. Then Pop (w
\* fits in the snapshot) or RejectNoFit (w does not fit) follows. A patch
\* of w can be in flight: the scheduler examines only the cache
\* (dropIfAlreadyAccounted).
NewHead(w) == HeadOfActiveCQ(w) /\ cache[w] = "none"

\* The copy of w has a Retry or a Rejected check. The scheduler does not
\* nominate such a Workload (RejectFailedChecks).
\* @code: pkg/scheduler.Scheduler.nominateWorkload
CopyChecksFailed(w) == \E c \in Checks : seen[w].checks[c] \in {"Retry", "Rejected"}

\* The new head w can get a flavor assignment: Pop or RejectNoFit follows.
NominationHead(w) == NewHead(w) /\ ~CopyChecksFailed(w)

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

\* The copy of w in the cache, which the preemptor evicts. For an entry of
\* the event handler, it is seen[w]. For an assumed entry, it is the copy
\* that the scheduler popped, with the reservation of prepareWorkload.
\* @code: pkg/scheduler.Scheduler.assumeWorkload
\* @code: pkg/scheduler.Scheduler.prepareWorkload
\* Note: assumeWorkload adds cacheWl, a copy of e.Obj after prepareWorkload.
CacheCopy(w) ==
    IF cache[w] = "assumed"
    THEN [seen[w] EXCEPT !.reserved = TRUE,
                         !.admitted = Contract!ReserveAdmitsWith(copyChecks[w]),
                         !.evicted = FALSE, !.finished = FALSE,
                         !.dt = copyDT[w], !.count = copyCount[w],
                         !.admission = copyCount[w], !.created = TRUE,
                         !.checks = copyChecks[w]]
    ELSE seen[w]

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
PreemptDT(w) == CacheCopy(w).dt

\* The check states that the eviction of the preemptor writes. Evict
\* calls prepareForEviction, which sets all checks of the copy to Pending
\* (ResetChecksOnEviction), and the apply writes the check states of the
\* copy. It is a separate operator, so that
\* MCControllers.broken-preempt-keeps-checks.cfg can replace it.
PreemptChecks(w) == PendingChecks

\* The eviction write of the preemptor applies to the current Workload,
\* also when the Workload finished after the copy. The apply has the
\* conditions of the copy, and the copy is not finished (the preemptor
\* selects only Workloads of the cache). The field manager kueue-admission
\* owns Finished (workload.Finish wrote it with the same manager), so the
\* apply removes Finished and sets Evicted.
\* @code: pkg/scheduler/preemption.Preemptor.IssuePreemptions
\* @code: pkg/workload.Finish
\* @code: pkg/workload/patching.admissionStatusPatch
\* Note: Finish calls PatchAdmissionStatus, which uses the field manager
\*       constants.AdmissionName, as Evict does. admissionManagedConditions
\*       has WorkloadFinished. IssuePreemptions uses WithEvictLooseOnApply.
\* Open finding 12: Finished is final in the contract, and the quota of a
\* finished Workload is free. Override: PreemptAppliesIfNotFinished.
PreemptApplies(w) == TRUE

\* The eviction write of the preemptor applies to the current Workload,
\* also when the Workload reconciler removed its reservation after the
\* copy, because its queue stopped (UnreserveOnQueueStop). The apply has
\* status.admission and QuotaReserved=True of the copy. The field manager
\* kueue-admission owns them (markUnadmitted wrote them with the same
\* manager), so the apply writes the reservation again, with Evicted.
\* @code: pkg/scheduler/preemption.Preemptor.IssuePreemptions
\* @code: pkg/controller/core.WorkloadReconciler.markUnadmitted
\* @code: pkg/workload/patching.admissionStatusPatch
\* Note: markUnadmitted calls PatchAdmissionStatus, which uses the field
\*       manager constants.AdmissionName, as Evict does.
\*       admissionStatusPatch copies status.admission and the
\*       admissionManagedConditions of the copy.
\* Open finding 14: in the contract, only the scheduler reserves quota.
\* Override: PreemptAppliesIfReserved.
PreemptAppliesToReleased(w) == TRUE

\* The Admitted value that the eviction write of the preemptor gives w:
\* the value of its cache copy. The field manager kueue-admission owns
\* Admitted (syncAdmittedCondition wrote it with the same manager), so the
\* apply removes Admitted=True if the Workload reconciler admitted w after
\* the copy (the AdmissionChecks became Ready).
\* @code: pkg/scheduler/preemption.Preemptor.IssuePreemptions
\* @code: pkg/controller/core.WorkloadReconciler.syncAdmittedCondition
\* @code: pkg/workload/patching.admissionStatusPatch
\* Note: syncAdmittedCondition calls PatchAdmissionStatus, which uses the
\*       field manager constants.AdmissionName, as Evict does.
\*       admissionManagedConditions has WorkloadAdmitted.
\* Open finding 13: the contract keeps Admitted in an eviction
\* (Lifecycle!Evict). Override: PreemptKeepsAdmitted.
PreemptAdmitted(w) == CacheCopy(w).admitted

\* The value of bo after the eviction of the preemptor. The eviction sets
\* the reason Preempted, so the release sets Requeued=True. The apply
\* writes the condition Requeued of the copy, which has a reservation, so
\* Requeued is not False. Model limit: the apply also writes
\* status.requeueState of the copy, and the model keeps requeueState
\* ("wait" and rqCount) as it is (see "Model limits", 8).
\* @code: pkg/workload.IsRequeuedOnEviction
PreemptBo(w) == IF bo[w] = "wait" THEN "wait" ELSE "none"

\* The preemptor issues the eviction of w only if the store
\* preemptionExpectations has no UID of w: the preemptor observed its last
\* eviction of w. Else it skips w and counts it as preempted.
\* @code: pkg/scheduler/preemption.Preemptor.IssuePreemptions
\* @code: pkg/util/expectations.Store.Satisfied
\* Note: IssuePreemptions logs "Preemption already issued, waiting for
\*       observation" if !Satisfied.
PreemptionObserved(w) == ~preemptExpected[w]

\* The event handler marks the eviction of w by the preemptor as observed
\* when it handles the event from seen[w] to Obj(w): for a delete event,
\* and when it adds w to the queue. It adds w to the queue for an update
\* from pending or from reserved to an admissible Workload. The queue
\* manager marks the expectation only after it pushes w, so not for a
\* ClusterQueue that it removed. An update from a finished copy takes the
\* default branch of handleUpdate, which does not change the queue.
\* @code: pkg/controller/core.WorkloadReconciler.handleDelete
\* @code: pkg/controller/core.WorkloadReconciler.handlePendingWorkload
\* @code: pkg/controller/core.WorkloadReconciler.handleBackToPendingWorkload
\* @code: pkg/cache/queue.Manager.AddOrUpdateWorkloadWithoutLock
\* Note: handleDelete calls ObservedUID first. AddOrUpdateWorkloadWithoutLock
\*       returns early for a Workload that is not admissible, a stopped
\*       LocalQueue or a ClusterQueue that does not exist, else it calls
\*       ObservedUID after PushOrUpdate.
EventObservesPreemption(w) ==
    LET n == Delivered(w) IN
    n.gone \/ (~seen[w].finished /\ CopyAdmissible(n) /\ n.created /\ cqMem # "none" /\ ~LQStopped(w))

\* The copy of w that the job reconciler reads: the informer cache. Its
\* reads go through the cached client, and it acts on them when it writes
\* the Job (the Job write has the resourceVersion of the Job, not of the
\* Workload).
\* @code: pkg/controller/jobframework.JobReconciler.ensureOneWorkload
\* @code: pkg/controller/jobframework.JobReconciler.getLatestNotFinishedWorkloadForObject
\* Open finding 11: the copy can be older than an eviction, so the job
\* reconciler starts the Job of an evicted Workload. The contract starts
\* a Job only for an admitted Workload that is not evicted
\* (Lifecycle!CanStart). Override: JobReadsCurrent.
JobCopy(w) == seen[w]

-----------------------------------------------------------------------------
(* Initial state: as in Lifecycle. The event handler handled the create    *)
(* events, so every created Workload is in the queue.                      *)

Init ==
    /\ count        \in Contract!InitCounts
    /\ active       = [w \in Workloads |-> TRUE]
    /\ reserved     = [w \in Workloads |-> FALSE]
    /\ admission    = [w \in Workloads |-> 0]
    /\ admitted     = [w \in Workloads |-> FALSE]
    /\ evicted      = [w \in Workloads |-> FALSE]
    /\ finished     = [w \in Workloads |-> FALSE]
    /\ deleting     = [w \in Workloads |-> FALSE]
    /\ gone         = [w \in Workloads |-> FALSE]
    /\ dt           = [w \in Workloads |-> FALSE]
    /\ created      = [w \in Workloads |-> Contract!CreatedAtStart(w)]
    /\ replFor      = [w \in Workloads |-> NoSlice]
    /\ checks       = [w \in Workloads |-> PendingChecks]
    /\ reclaimable  = [w \in Workloads |-> 0]
    /\ succeeded    = [j \in Jobs |-> 0]
    \* Before seen: Obj(w) reads bo and reclaimable.
    /\ bo           = [w \in Workloads |-> "none"]
    /\ rqCount      = [w \in Workloads |-> 0]
    /\ suspended    = [j \in Jobs |-> TRUE]
    /\ stopping     = [j \in Jobs |-> FALSE]
    /\ running      = [j \in Jobs |-> 0]
    /\ jobDone      = [j \in Jobs |-> FALSE]
    /\ statusActive = [j \in Jobs |-> 0]
    /\ terminating  = [j \in Jobs |-> 0]
    /\ parallelism  = [j \in Jobs |-> count[j]]
    /\ queue        = [w \in Workloads |-> IF created[w] THEN "heap" ELSE "none"]
    /\ bulkMoved    = {}
    /\ cache        = [w \in Workloads |-> "none"]
    /\ inflight     = [w \in Workloads |-> FALSE]
    /\ older        = [w \in Workloads |-> {}]
    /\ copyDT       = [w \in Workloads |-> FALSE]
    /\ copyCount    = count
    /\ copyChecks   = [w \in Workloads |-> PendingChecks]
    /\ preemptExpected = [w \in Workloads |-> FALSE]
    /\ seen         = [w \in Workloads |-> Obj(w)]
    /\ stale        = [w \in Workloads |-> FALSE]
    /\ hist         = [w \in Workloads |-> <<>>]
    /\ cqObj        = "live"
    /\ cqMem        = "active"
    /\ lqStop       = [q \in LocalQueues |-> "None"]
    /\ cqStop       = "None"
    /\ restarts     = 0
    /\ orphan       = [w \in Workloads |-> {}]

-----------------------------------------------------------------------------
(* Actions of the Kueue scheduler                                          *)

\* The copy of the last admission patch of w (PatchCopyType).
PatchCopy(w) == [dt |-> copyDT[w], checks |-> copyChecks[w]]

\* The writes of Pop (below), with the Pod count n in the assignment of w.
\* Pop uses the count of the copy. ElasticJob also pops a slot with a
\* smaller count (the partial scale-up).
\* @code: pkg/scheduler.Scheduler.schedule
\* @code: pkg/cache/queue.Manager.heads
PopAs(w, n) ==
    /\ queue'     = [queue     EXCEPT ![w] = "nom"]
    /\ older'     = [older     EXCEPT ![w] = IF inflight[w] THEN @ \cup {PatchCopy(w)} ELSE @]
    /\ inflight'  = [inflight  EXCEPT ![w] = FALSE]
    /\ copyDT'    = [copyDT    EXCEPT ![w] = seen[w].dt]
    /\ copyCount' = [copyCount EXCEPT ![w] = n]
    /\ copyChecks' = [copyChecks EXCEPT ![w] = seen[w].checks]
    /\ UNCHANGED <<wlVars, jobVars, bulkMoved, cache, preemptExpected, seen, stale, hist, cqVars>>

\* The scheduler pops w, takes the snapshot, and w fits in the snapshot of
\* an active ClusterQueue. The scheduler keeps the queue copy of w (seen,
\* see QueueAfterEvent). Assume comes in a later step of the same cycle.
\* Events of other Workloads can come between the two steps, so the
\* snapshot can be older than the cache at Assume. If a patch of w is in
\* flight, it becomes an older patch (older).
\* @code: pkg/scheduler.Scheduler.schedule
\* @code: pkg/cache/queue.Manager.heads
\* Note: the guard HeadOfActiveCQ has the other functions.
Pop(w) == NominationHead(w) /\ FitsSnapshot(w) /\ PopAs(w, ReqCount(seen[w]))

\* The scheduler assumes the popped w in the cache, if the cache accepts it
\* (CQAcceptsAssume). It starts the admission patch in a goroutine. The
\* scheduler does not check the quota again: it uses the snapshot of Pop.
\* @code: pkg/scheduler.Scheduler.admit
\* @code: pkg/scheduler.Scheduler.assumeWorkload
\* Note: assumeWorkload calls cache.AddOrUpdateWorkload, then
\*       e.markAssumed. admit starts the patch in
\*       admissionRoutineWrapper.Run.
Assume(w) ==
    /\ queue[w] = "nom" /\ CQAcceptsAssume
    /\ queue'    = [queue    EXCEPT ![w] = "out"]
    /\ cache'    = [cache    EXCEPT ![w] = "assumed"]
    /\ inflight' = [inflight EXCEPT ![w] = TRUE]
    /\ UNCHANGED <<wlVars, jobVars, bulkMoved, older, copyDT, copyCount, copyChecks, preemptExpected, seen,
                   stale, hist, cqVars>>

\* The cache does not accept the popped w, because the ClusterQueue is
\* gone from the cache (or, with the override, terminating). The admission
\* fails, and the scheduler requeues w (an immediate requeue,
\* FailedAfterNomination). The model does not write the status of the
\* pending w here: the write changes no modeled fact.
\* @code: pkg/scheduler.Scheduler.processEntry
\* @code: pkg/scheduler.Scheduler.finishEntry
\* @code: pkg/scheduler.Scheduler.requeueAndUpdate
\* Note: processEntry handles the error of admit ("Failed to admit
\*       workload").
AssumeFails(w) ==
    /\ queue[w] = "nom" /\ ~CQAcceptsAssume
    /\ queue' = [queue EXCEPT ![w] = RequeueAfterFail(w)]
    /\ copyDT' = [copyDT EXCEPT ![w] = FALSE]
    /\ copyChecks' = [copyChecks EXCEPT ![w] = PendingChecks]
    /\ UNCHANGED <<wlVars, jobVars, bulkMoved, cache, inflight, older, copyCount, preemptExpected,
                   seen, stale, hist, cqVars>>

\* The scheduler pops w, but the cache already charges w. The scheduler
\* ends the checkout and does not requeue w.
\* @code: pkg/scheduler.Scheduler.dropIfAlreadyAccounted
DropAccounted(w) ==
    /\ HeadOfActiveCQ(w) /\ cache[w] # "none"
    /\ queue' = [queue EXCEPT ![w] = "none"]
    /\ UNCHANGED <<wlVars, jobVars, bulkMoved, cache, inflight, older, copyDT, copyCount, copyChecks,
                   preemptExpected, seen, stale, hist, cqVars>>

\* The NoFit write applies if the Workload exists. It has no
\* resourceVersion, so it also applies to a Workload that changed after
\* the copy (see RejectNoFit). Open finding E2 of ElasticJob: it removes
\* Finished from a slot that the job reconciler finished after the copy.
\* Override: NoFitWriteAppliesIfNotFinished.
NoFitWriteApplies(w) == ~gone[w]

\* The check states that the status write of a Workload that the
\* scheduler did not nominate writes: the states of the copy of the
\* scheduler (prepareWorkloadPatch adds admissionChecksStatusPatch to each
\* apply of the field manager kueue-admission, with ForceOwnership).
\* Open finding 15: after the immediate requeue of a released Workload
\* with a Retry check, the scheduler pops the copy with Retry and does not
\* nominate it (RejectFailedChecks). Before the write, the Workload
\* reconciler sets the check to Pending (ResetRetryChecks). The write
\* sets it to Retry again, so the Workload reconciler resets it again and
\* counts one more retry (RetryCount). Override: NoFitKeepsChecks.
\* @code: pkg/workload/patching.prepareWorkloadPatch
\* @code: pkg/workload/patching.admissionChecksStatusPatch
NoFitChecks(w) == seen[w].checks

\* DeactivationTarget in the status write of a Workload that the
\* scheduler did not nominate: the condition of the copy. The field
\* manager kueue-admission owns the condition (SetDeactivationTarget is
\* also its write), so an apply without it removes it.
\* Open finding 18: the Workload reconciler sets DeactivationTarget on an
\* evicted Workload without a reservation for a Rejected check
\* (TargetOnReject). Before the informer delivers the write, the
\* scheduler pops the older copy (RejectFailedChecks). Its write removes
\* DeactivationTarget, and the Workload stays active. It breaks the model
\* rule DeactivationTargetKept. Override: NoFitKeepsDT.
\* @code: pkg/workload/patching.admissionStatusPatch
NoFitDT(w) == seen[w].dt

\* The status write of a Workload that the scheduler did not nominate
\* (see RejectNoFit).
WriteNotNominated(w) ==
    /\ IF ~NoFitWriteApplies(w)
       THEN UNCHANGED wlVars
       ELSE /\ Contract!ClearReservation(w)
            /\ evicted'   = [evicted   EXCEPT ![w] = seen[w].evicted]
            /\ finished'  = [finished  EXCEPT ![w] = seen[w].finished]
            /\ dt'        = [dt        EXCEPT ![w] = NoFitDT(w)]
            /\ checks'    = [checks    EXCEPT ![w] = NoFitChecks(w)]
            /\ UNCHANGED <<count, active, created, replFor, deleting, gone, reclaimable>>
    /\ UNCHANGED <<jobVars, cache, inflight, older, copyDT, copyCount, copyChecks, preemptExpected, seen, cqVars>>
    /\ MarkWrite(w)

\* The scheduler pops w, and w does not fit in the snapshot (NoFit). The
\* scheduler requeues w to the inadmissible list, then writes the status
\* from its queue copy (seen): QuotaReserved=False, no status.admission,
\* Admitted=False, the other admission conditions of the copy (Evicted,
\* Finished, DeactivationTarget), and the check states of the copy. The
\* write is an SSA without a resourceVersion, so it applies also when the
\* copy is stale:
\*   - In the correct configurations, a Workload in the heap without a
\*     cache entry is pending, and its copy has the same conditions, so
\*     the write changes no fact.
\*   - After PatchCommitsWithError (open finding 3), the copy is the old
\*     pending Workload. The write removes the committed reservation
\*     without an eviction (the field manager owns status.admission and
\*     the conditions), also while the Job runs.
\* Kueue sends the write only if the update changes the copy, and not if
\* skipStatusUpdate is set. The model always writes: a write that changes
\* no modeled fact is the same as no write. A write to a Workload that is
\* gone fails (NotFound). In Kueue, the requeue (RequeueWorkload) and the
\* write are two steps of the scheduler. The model merges them into one
\* step.
\* @code: pkg/scheduler.Scheduler.processEntry
\* @code: pkg/scheduler.Scheduler.requeueAndUpdate
\* @code: pkg/workload/patching.patchStatus
\* @code: pkg/workload.UnsetQuotaReservationWithCondition
\* @code: pkg/workload/patching.admissionStatusPatch
\* @code: pkg/workload/patching.admissionChecksStatusPatch
\* Note: processEntry takes this branch for mode == NoFit.
\*       requeueAndUpdate examines skipStatusUpdate, then calls
\*       PatchAdmissionStatus with WithLooseOnApply. patchStatus does not
\*       write if !updated.
\* Evidence: local test, not upstream: TestModelFindingAmbiguousPatchThenNoFit
\*       (pkg/scheduler/model_findings_test.go): on a real kube-apiserver
\*       (envtest), the write removes the committed status.admission.
RejectNoFit(w) ==
    /\ NominationHead(w)
    /\ ~FitsSnapshot(w)
    /\ queue' = QueueAfterNoFit(w)
    /\ bulkMoved' = BulkAfterNoFit(w)
    /\ WriteNotNominated(w)

\* The scheduler pops w, and the copy of w has a Retry or a Rejected check
\* (CopyChecksFailed). The scheduler does not nominate w ("The workload
\* has failed admission checks"). It requeues w with the reason Generic:
\* w goes to the inadmissible list, without a bulk move of the Workloads
\* with the same hash. Then it writes the status from its copy, as for
\* RejectNoFit: the write also writes the check states of the copy.
\* @code: pkg/scheduler.Scheduler.nominateWorkload
\* @code: pkg/workload.HasRetryChecks
\* @code: pkg/workload.HasRejectedChecks
\* @code: pkg/scheduler.Scheduler.requeueAndUpdate
\* @code: pkg/cache/queue.ClusterQueue.requeueIfNotPresent
\* Note: requeueIfNotPresent bulk-moves only for RequeueReasonNoFit and
\*       RequeueReasonPreemptionNoCandidates.
RejectFailedChecks(w) ==
    /\ NewHead(w) /\ CopyChecksFailed(w)
    /\ queue' = [queue EXCEPT ![w] = RequeueAfterNoFit(w)]
    /\ UNCHANGED bulkMoved
    /\ WriteNotNominated(w)

\* The check states that the admission patch writes: the states of the
\* copy that the scheduler popped (admissionChecksStatusPatch, with
\* ForceOwnership). The scheduler sets Admitted from the same states.
\* Open finding 16: a Workload with one Ready check and one Pending check
\* loses its reservation for a stopped queue (the checks stay). The
\* scheduler pops the copy with the Ready check. The user deactivates the
\* Workload, and the Workload reconciler evicts it and sets the checks to
\* Pending. The user reactivates it. The admission patch then writes the
\* Ready check again, although no check controller approved it after the
\* reset. When the other check becomes Ready, the Workload is admitted.
\* Override: PatchKeepsChecks.
\* @code: pkg/workload/patching.prepareWorkloadPatch
\* @code: pkg/workload/patching.admissionChecksStatusPatch
PatchChecks(w, pc) == pc.checks

\* The status write of a quota reservation, from the copy that the
\* scheduler popped: QuotaReserved, the admission, and Admitted if all
\* AdmissionChecks of the copy are Ready. It clears Evicted
\* (SetQuotaReservation sets Evicted=False if it was True). The SSA writes
\* all admission conditions and the check states of the copy:
\* DeactivationTarget of the copy, no Finished (the copy is pending), and
\* the check states of the copy (admissionChecksStatusPatch). The field
\* manager kueue-admission applies with ForceOwnership, so the apply also
\* replaces a state that a check controller wrote after the copy. Kueue
\* sets Admitted=True in the copy only if all checks of the copy are Ready
\* (prepareWorkload calls HasAllRequiredChecks, then
\* SyncAdmittedCondition). With the abstract check states (CheckNames =
\* {}), the checks of a pending copy are not all Ready, so the write sets
\* Admitted to False or removes the condition. The copy has the count n
\* and the patch copy pc (PatchCopyType).
\* @code: pkg/scheduler.Scheduler.prepareWorkload
\* @code: pkg/workload.SetQuotaReservation
\* @code: pkg/workload.HasAllRequiredChecks
\* @code: pkg/workload.SyncAdmittedCondition
\* @code: pkg/workload/patching.admissionStatusPatch
\* @code: pkg/workload/patching.admissionChecksStatusPatch
WriteReservationOf(w, n, pc) ==
    LET ck == PatchChecks(w, pc) IN
    /\ Contract!SetReservationAs(w, n, Contract!ReserveAdmitsWith(ck))
    /\ finished'  = [finished  EXCEPT ![w] = FALSE]
    /\ dt'        = [dt        EXCEPT ![w] = pc.dt]
    /\ checks'    = [checks    EXCEPT ![w] = ck]
    /\ UNCHANGED <<count, active, created, replFor, deleting, gone, reclaimable>>

\* The reservation write from the copy of the last pop (copyCount,
\* copyDT, copyChecks).
WriteReservation(w) == WriteReservationOf(w, copyCount[w], PatchCopy(w))

\* The parts of the three outcomes of an admission patch (PatchSucceeds,
\* PatchFails, PatchCommitsWithError).

\* The API server commits the admission patch of w: the Workload exists,
\* the patch applies, and it writes the reservation from the copy of the
\* scheduler.
PatchCommits(w) ==
    /\ inflight[w] /\ ~gone[w]
    /\ PatchApplies(w)
    /\ WriteReservation(w)

\* The goroutine of the patch ends. The scheduler holds no copy of w.
EndPatch(w) ==
    /\ inflight' = [inflight EXCEPT ![w] = FALSE]
    /\ copyDT'   = [copyDT   EXCEPT ![w] = FALSE]
    /\ copyChecks' = [copyChecks EXCEPT ![w] = PendingChecks]
    /\ UNCHANGED <<copyCount, older>>

\* The scheduler gets an error from the patch. It removes the assumed
\* entry, if no event replaced it, and gives w back to the queue
\* (RequeueAfterFail).
AfterPatchError(w) ==
    /\ cache' = [cache EXCEPT ![w] = IF @ = "assumed" THEN "none" ELSE @]
    /\ queue' = QueueAfterFail(w, RequeueAfterFail(w))
    /\ bulkMoved' = BulkAfterFail(w)

\* The admission patch succeeds. The assumed entry stays in the cache until
\* the event handler replaces it. The goroutine marks an eviction of w by
\* the preemptor as observed (the fix of
\* https://github.com/kubernetes-sigs/kueue/issues/11480, scenario 1).
\* With the code behavior of finding 2, the patch also applies to an
\* inactive Workload. If the Workload reconciler already evicted it
\* (EvictInactive), the patch also clears Evicted: the same field manager
\* writes the condition from the copy, so the job reconciler can start the
\* Job of an inactive Workload until the next EvictInactive.
\* @code: pkg/scheduler.Scheduler.admit
\* @code: pkg/scheduler/preemption.Preemptor.SatisfyPreemptionExpectation
\* Note: patchWorkloadAdmission returns nil. Then admit calls
\*       SatisfyPreemptionExpectation, which calls ObservedUID.
PatchSucceeds(w) ==
    /\ PatchCommits(w)
    /\ EndPatch(w)
    /\ preemptExpected' = [preemptExpected EXCEPT ![w] = FALSE]
    /\ UNCHANGED <<jobVars, queue, bulkMoved, cache, seen, cqVars>>
    /\ MarkWrite(w)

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
    /\ EndPatch(w)
    /\ AfterPatchError(w)
    /\ UNCHANGED <<wlVars, jobVars, preemptExpected, seen, stale, hist, cqVars>>

\* The API server commits the admission patch, but the scheduler gets an
\* error (for example, a timeout). The scheduler handles it as a failure:
\* it removes the assumed entry, because the event did not replace it yet.
\* The queue reads the informer: the old, pending object seen[w], so w
\* goes back to the heap if it is admissible.
\* @code: pkg/scheduler.Scheduler.admit
\* @code: pkg/cache/queue.Manager.requeueWorkloadLocked
\* Note: admit has the comment "The write may have been committed even
\*       though the client observed an error".
\* Open finding 3: the cache does not charge w until the event handler
\* runs. The correct configurations set AmbiguousErrors = FALSE.
PatchCommitsWithError(w) ==
    /\ AmbiguousErrors
    /\ PatchCommits(w)
    /\ EndPatch(w)
    /\ AfterPatchError(w)
    /\ UNCHANGED <<jobVars, preemptExpected, seen, cqVars>>
    /\ MarkWrite(w)

\* The three outcomes of an older admission patch of w with the copy d
\* (older, a PatchCopyType record). The goroutine of each patch runs on its own. The cache entry
\* of an older patch is gone (NewHead), so the cache does not change:
\* DeleteWorkloadIfUnchanged compares the resourceVersion, and does not
\* remove the entry of a newer Assume. After an error, the scheduler gives
\* w back to the queue (RequeueAfterFail): requeueWorkloadLocked ends the
\* checkout of w (forgetInflight), also the checkout of a newer pop. The
\* model does not end an older patch while the scheduler holds w in a
\* cycle (queue[w] = "nom"). Without an elastic Job, the count of the copy
\* is count[w].
OlderPatchCommits(w, d) ==
    /\ d \in older[w] /\ ~gone[w]
    /\ PatchApplies(w)
    /\ WriteReservationOf(w, count[w], d)

EndOlderPatch(w, d) == older' = [older EXCEPT ![w] = @ \ {d}]

OlderAfterError(w) ==
    /\ queue[w] # "nom"
    /\ queue' = [queue EXCEPT ![w] = RequeueAfterFail(w)]

\* An older patch of w commits, and the goroutine ends.
\* @code: pkg/scheduler.Scheduler.admit
\* @code: pkg/scheduler/preemption.Preemptor.SatisfyPreemptionExpectation
OlderPatchSucceeds(w, d) ==
    /\ OlderPatchCommits(w, d)
    /\ EndOlderPatch(w, d)
    /\ preemptExpected' = [preemptExpected EXCEPT ![w] = FALSE]
    /\ UNCHANGED <<jobVars, queue, bulkMoved, cache, inflight, copyDT, copyCount, copyChecks, seen, cqVars>>
    /\ MarkWrite(w)

\* An older patch of w fails. The scheduler gives w back to the queue.
\* @code: pkg/scheduler.Scheduler.admit
\* @code: pkg/cache/scheduler.Cache.DeleteWorkloadIfUnchanged
\* @code: pkg/cache/queue.Manager.requeueWorkloadLocked
\* Note: requeueWorkloadLocked calls forgetInflight before it reads the
\*       Workload ("End its checkout first, unconditionally").
OlderPatchFails(w, d) ==
    /\ d \in older[w]
    /\ PatchErrors \/ ~PatchApplies(w) \/ gone[w]
    /\ EndOlderPatch(w, d)
    /\ OlderAfterError(w)
    /\ UNCHANGED <<wlVars, jobVars, bulkMoved, cache, inflight, copyDT, copyCount, copyChecks,
                   preemptExpected, seen, stale, hist, cqVars>>

\* An older patch of w commits, but the scheduler gets an error (open
\* finding 3). The scheduler gives w back to the queue.
\* @code: pkg/scheduler.Scheduler.admit
\* @code: pkg/cache/scheduler.Cache.DeleteWorkloadIfUnchanged
\* @code: pkg/cache/queue.Manager.requeueWorkloadLocked
OlderPatchCommitsWithError(w, d) ==
    /\ AmbiguousErrors
    /\ OlderPatchCommits(w, d)
    /\ EndOlderPatch(w, d)
    /\ OlderAfterError(w)
    /\ UNCHANGED <<jobVars, bulkMoved, cache, inflight, copyDT, copyCount, copyChecks, preemptExpected,
                   seen, cqVars>>
    /\ MarkWrite(w)

\* The steps of the older patches of w.
OlderPatchStep(w) ==
    \E d \in older[w] :
        OlderPatchSucceeds(w, d) \/ OlderPatchFails(w, d) \/ OlderPatchCommitsWithError(w, d)

\* The preemptor evicts w from its cache copy (CacheCopy). It selects w
\* from the snapshot, which clones the cache, and it skips a copy that is
\* already evicted. The eviction is an SSA of the copy without a
\* resourceVersion and with ForceOwnership: it writes Evicted=True and
\* all other admission conditions of the copy (QuotaReserved, Admitted,
\* Finished, DeactivationTarget) and the admission. It sets all checks to
\* Pending (prepareForEviction), so the check states of the copy do not
\* matter. So it applies also when the copy is older than the API server:
\*   - The copy of an assumed entry has a reservation that the API server
\*     does not have yet. The patch of w stays in flight, and it later
\*     writes the reservation again and clears Evicted (open finding 5,
\*     upstream https://github.com/kubernetes-sigs/kueue/issues/11480,
\*     "Scenario 2 - Quota Oversubscription"; the fix, PR #11502, covers
\*     only scenario 1).
\*   - A copy without the last write of DeactivationTarget removes it
\*     (open finding 10, PreemptDT).
\* Before the write, the preemptor records the expectation (ExpectUIDs).
\* It does not evict w again until it observes the eviction
\* (PreemptionObserved). The model has only the writes that succeed: if
\* the write fails, IssuePreemptions removes the expectation at once.
\* @code: pkg/scheduler/preemption.Preemptor.IssuePreemptions
\* @code: pkg/scheduler/preemption.Preemptor.findCandidates
\* @code: pkg/workload.Evict
\* @code: pkg/workload/patching.admissionStatusPatch
\* Note: IssuePreemptions examines IsEvicted of the copy and Satisfied,
\*       calls ExpectUIDs, then evicts wlCopy with WithEvictLooseOnApply.
\*       findCandidates uses cq.Workloads of the snapshot, which has no
\*       covered slot (Covered).
\* Open finding 5: the late admission patch reserves the quota without a
\* quota check. The correct configurations set EvictInFlight = FALSE.
Preempt(w) ==
    LET c == CacheCopy(w) IN
    /\ cache[w] # "none" /\ ~Covered(w) /\ ~gone[w]
    /\ cache[w] = "assumed" => EvictInFlight
    /\ PreemptionObserved(w)
    /\ PreemptApplies(w) /\ PreemptAppliesToReleased(w)
    /\ c.reserved /\ ~c.evicted /\ ~c.finished
    /\ reserved'  = [reserved  EXCEPT ![w] = TRUE]
    /\ admission' = [admission EXCEPT ![w] = c.admission]
    /\ admitted'  = [admitted  EXCEPT ![w] = PreemptAdmitted(w)]
    /\ evicted'   = [evicted   EXCEPT ![w] = TRUE]
    /\ finished'  = [finished  EXCEPT ![w] = c.finished]
    /\ dt'        = [dt        EXCEPT ![w] = PreemptDT(w)]
    /\ checks'    = [checks    EXCEPT ![w] = PreemptChecks(w)]
    /\ preemptExpected' = [preemptExpected EXCEPT ![w] = TRUE]
    /\ bo'        = [bo        EXCEPT ![w] = PreemptBo(w)]
    /\ UNCHANGED <<count, active, created, replFor, deleting, gone, jobVars, queue,
                   bulkMoved, cache, inflight, older, copyDT, copyCount, copyChecks, seen,
                   cqObj, cqMem, lqStop, cqStop, mgrVars, rqCount, reclaimable>>
    /\ MarkWrite(w)

\* The preemptor selects w as a target again, and the cache copy of w is
\* evicted. The preemptor does not write w ("Preemption ongoing"). It
\* marks its earlier eviction of w as observed. The model has no
\* preemptor Workload, so this can happen at any time.
\* @code: pkg/scheduler/preemption.Preemptor.IssuePreemptions
\* Note: IssuePreemptions calls ObservedUID if IsEvicted of the copy.
ObservePreemption(w) ==
    /\ preemptExpected[w]
    /\ cache[w] # "none" /\ ~Covered(w) /\ CacheCopy(w).evicted
    /\ preemptExpected' = [preemptExpected EXCEPT ![w] = FALSE]
    /\ UNCHANGED <<wlVars, jobVars, queue, bulkMoved, cache, inflight, older, copyDT, copyCount, copyChecks,
                   seen, stale, hist, cqVars>>

-----------------------------------------------------------------------------
(* The Workload event handler                                              *)

\* The informer delivers the next object of w (Delivered: the oldest
\* object of hist[w], else the current object), and the event handler
\* handles the update event from seen[w] (the old object) to it (the new
\* object). It updates the cache and the queue. If w is deleted,
\* finished, inactive, or back to pending, the queue also moves the
\* inadmissible Workloads back to the heap. If several writes to w come
\* before this step and hist[w] is full, the handler gets one event for
\* the writes that the informer did not keep (see docs/informer-copy.md). The handler can also mark an eviction of w by
\* the preemptor as observed (EventObservesPreemption).
\* @code: pkg/controller/core.WorkloadReconciler.handleUpdate
\* @code: pkg/controller/core.WorkloadReconciler.handleFinishedOrInactiveWorkload
\* @code: pkg/controller/core.WorkloadReconciler.handleBackToPendingWorkload
\* @code: pkg/controller/core.WorkloadReconciler.handlePendingWorkload
\* @code: pkg/controller/core.WorkloadReconciler.handleCreate
\* Note: the branches of handleUpdate:
\*   - finished or inactive: queues.DeleteWorkload, cache.DeleteWorkload,
\*     requeue of the inadmissible Workloads
\*     (handleFinishedOrInactiveWorkload);
\*   - pending to reserved: queues.DeleteWorkload, cache.AddOrUpdateWorkload;
\*   - reserved to pending: cache.DeleteWorkload, the queue adds w if it is
\*     admissible, requeue of the inadmissible Workloads
\*     (handleBackToPendingWorkload);
\*   - pending to pending: the queue adds w if it is admissible
\*     (handlePendingWorkload);
\*   - other: cache.AddOrUpdateWorkload.
\* For a new slot (seen[w] is not created), the event is the create event:
\* handleCreate adds an admissible Workload to the queue.
HandleEvent(w) ==
    /\ ~Synced(w)
    /\ seen'  = [seen  EXCEPT ![w] = Delivered(w)]
    /\ hist'  = [hist  EXCEPT ![w] = IF @ = <<>> THEN @ ELSE Tail(@)]
    /\ stale' = [stale EXCEPT ![w] = hist[w] # <<>>]
    /\ cache' = [cache EXCEPT ![w] = CacheAfterEvent(w)]
    /\ queue' = QueueMove(w, Delivered(w), QueueAfterEvent(w), RequeuesInadmissible(w))
    /\ bulkMoved' = BulkAfter(RequeuesInadmissible(w))
    /\ preemptExpected' = [preemptExpected EXCEPT ![w] =
                              @ /\ ~EventObservesPreemption(w)]
    /\ UNCHANGED <<wlVars, jobVars, inflight, older, copyDT, copyCount, copyChecks, cqVars>>

\* The watch of the informer fails, and the informer lists the Workloads
\* again. It delivers only the current object of w: the older objects
\* are lost. The next HandleEvent delivers the update from seen[w] to
\* Obj(w).
\* @env: kubernetes: the watch of the Workloads ends with an error (for
\*       example, the resourceVersion is too old), and the reflector of
\*       client-go lists the Workloads again.
WatchRelist(w) ==
    /\ hist[w] # <<>>
    /\ hist' = [hist EXCEPT ![w] = <<>>]
    /\ UNCHANGED <<wlVars, jobVars, schedVars, seen, stale, cqVars>>

-----------------------------------------------------------------------------
(* The requeue triggers outside the Workloads                              *)

\* A user changes an object other than a Workload, and Kueue moves the
\* inadmissible Workloads of the ClusterQueue back to the heap. The
\* change does not change a fact of the model:
\*   - the spec of the ClusterQueue, with the same nominal quota (for
\*     example its preemption policy);
\*   - the nodeLabels, nodeTaints or tolerations of the ResourceFlavor;
\*   - the labels of a namespace that starts to match the
\*     namespaceSelector of the ClusterQueue;
\*   - a LimitRange in a namespace with pending Workloads.
\* The worker of the requeue moves all inadmissible Workloads and clears
\* the bulk-move map. The model moves them at once (see "Model limits" in
\* the header). The update event of a deleted ClusterQueue does not
\* requeue, but the other triggers can come while the ClusterQueue is
\* terminating. The queue manager has no ClusterQueue after its delete
\* event, so then nothing moves.
\* Not in scope (the triggers need state that the model does not have): a
\* ClusterQueue that becomes active (a ResourceFlavor, an AdmissionCheck
\* or a Topology that a user creates or deletes), a Cohort, a
\* PreemptionConfig and the retry time of the configurable preemption
\* (ConfigurablePreemptions, Alpha, off by default), DRA and TAS.
\* @env: user: the user changes the ClusterQueue, the ResourceFlavor, a
\*       Namespace or a LimitRange.
\* @code: pkg/controller/core.ClusterQueueReconciler.Update
\* @code: pkg/cache/queue.Manager.UpdateClusterQueue
\* @code: pkg/controller/core.ResourceFlavorReconciler.Update
\* @code: pkg/controller/core.cqNamespaceHandler.Update
\* @code: pkg/controller/core.resourceUpdatesHandler.retryInadmissibleForNamespace
\* @code: pkg/cache/queue.NotifyRetryInadmissible
\* @code: pkg/cache/queue.workqueueRequeuer.reconcile
\* @code: pkg/cache/queue.requeueWorkloadsCQWithRetry
\* @code: pkg/cache/queue.queueInadmissibleWorkloadsWithRetry
\* Note: ClusterQueueReconciler.Update requeues if
\*       clusterQueueSpecOrQuotaUpdated. ResourceFlavorReconciler.Update
\*       requeues if flavorSchedulingFieldsChanged.
RetryInadmissible ==
    /\ cqMem # "none"
    /\ (\E v \in Workloads : queue[v] = "inadm") \/ bulkMoved # {}
    /\ queue' = [v \in Workloads |-> MoveBack(seen[v], queue[v])]
    /\ bulkMoved' = {}
    /\ UNCHANGED <<wlVars, jobVars, cache, inflight, older, copyDT, copyCount, copyChecks, preemptExpected,
                   seen, stale, hist, cqVars>>

\* The LocalQueue controller adds the LocalQueue of v to the queue manager
\* again after its stop policy changes to None. The queue manager lists
\* the Workloads of the LocalQueue from the informer cache (seen), and
\* pushes each admissible one to the heap, or to the inadmissible list if
\* its backoff did not end. It does not push a Workload that the
\* scheduler checked out ("nom", "out"). It does not move the
\* inadmissible Workloads of the other LocalQueues. It is a separate
\* operator, so that MCControllers.broken-resume-adds-none.cfg can
\* replace it.
ResumeQueue(v) ==
    IF queue[v] = "none" /\ CopyAdmissible(seen[v]) /\ seen[v].created /\ cqMem # "none"
    THEN IF Parked(seen[v]) THEN "inadm" ELSE "heap"
    ELSE queue[v]

\* A user changes spec.stopPolicy of the LocalQueue q, and the LocalQueue
\* controller handles the update event. The Workload reconciler and the
\* queue manager read the LocalQueue from the same informer, so the model
\* has one step for the write and the event. If the new policy is not
\* None, the queue manager removes the LocalQueue and its queued
\* Workloads. Its requeues and its event handler then find no LocalQueue
\* for these Workloads (see QueueAfterEvent, RequeueAfterFail,
\* RequeueAfterNoFit and RequeueFindsCQ). If the new policy is None, the
\* queue manager adds the LocalQueue again (ResumeQueue). The change of
\* the policy does not move the inadmissible Workloads of the other
\* LocalQueues.
\* @env: user: a user changes spec.stopPolicy of the LocalQueue.
\* @code: pkg/controller/core.LocalQueueReconciler.Update
\* @code: pkg/cache/queue.Manager.DeleteLocalQueue
\* @code: pkg/cache/queue.Manager.AddLocalQueue
\* @code: pkg/cache/queue.ClusterQueue.DeleteFromLocalQueue
\* @code: pkg/cache/queue.ClusterQueue.AddFromLocalQueue
\* Note: DeleteFromLocalQueue removes the Workloads from the
\*       ClusterQueue, but it does not remove their hashes from
\*       hashToBulkMoveReason (bulkMoved). PushActiveIfNotPresent skips a
\*       Workload that the scheduler checked out.
SetLQStop(q, p) ==
    /\ TracksStop
    /\ p \in StopPolicies /\ p # lqStop[q]
    /\ lqStop' = [lqStop EXCEPT ![q] = p]
    /\ queue' = [v \in Workloads |->
                   IF LQOf(v) # q THEN queue[v]
                   ELSE IF p # "None"
                   THEN IF queue[v] \in {"heap", "inadm"} THEN "none" ELSE queue[v]
                   ELSE ResumeQueue(v)]
    /\ UNCHANGED <<wlVars, jobVars, bulkMoved, cache, inflight, older, copyDT, copyCount, copyChecks,
                   preemptExpected, seen, stale, hist, cqObj, cqMem, cqStop, mgrVars, boVars>>

\* A user changes spec.stopPolicy of the ClusterQueue, and the
\* ClusterQueue controller handles the update event. The cache marks a
\* ClusterQueue with a policy other than None as stopped, so that it is
\* not active, and the scheduler takes no head from it (HeadOfActiveCQ).
\* The queue keeps its Workloads. The change of the spec moves the
\* inadmissible Workloads back to the heap, as RetryInadmissible does.
\* The model does not change the stop policy of a ClusterQueue that is
\* deleted: the controller then does not update the cache and the queue
\* manager.
\* @env: user: a user changes spec.stopPolicy of the ClusterQueue.
\* @code: pkg/controller/core.ClusterQueueReconciler.Update
\* @code: pkg/cache/scheduler.Cache.UpdateClusterQueue
\* @code: pkg/cache/queue.Manager.UpdateClusterQueue
\* Note: clusterQueueSpecOrQuotaUpdated is true for a change of the spec.
\*       clusterQueue.updateClusterQueue sets isStopped.
SetCQStop(p) ==
    /\ TracksStop
    /\ cqObj = "live"
    /\ p \in StopPolicies /\ p # cqStop
    /\ cqStop' = p
    /\ queue' = [v \in Workloads |-> MoveBack(seen[v], queue[v])]
    /\ bulkMoved' = {}
    /\ UNCHANGED <<wlVars, jobVars, cache, inflight, older, copyDT, copyCount, copyChecks, preemptExpected,
                   seen, stale, hist, cqObj, cqMem, lqStop, mgrVars, boVars>>

-----------------------------------------------------------------------------
(* Actions of the Workload reconciler and of the evictors. They are the    *)
(* actions of Lifecycle. The Workload reconciler reads seen[w] and writes  *)
(* with a resourceVersion (StrictWrite).                                   *)

\* The Workload reconciler sets Admitted only if all checks of w are
\* Ready (HasAllChecksReady). It is a separate operator, so that
\* MCControllers.broken-admit-checks-not-ready.cfg can replace it.
AdmitChecksReady(w) == Contract!AllChecksReady(w)

CanAdmitAfterChecks(w) ==
    /\ AdmissionChecks
    /\ AdmitsOnlyActive(w)
    /\ AdmitChecksReady(w)
    /\ Contract!CanSetAdmitted(reserved[w], admitted[w], evicted[w], finished[w])

\* The Workload reconciler sets Admitted when all checks of w are Ready.
\* @code: pkg/controller/core.WorkloadReconciler.syncAdmittedCondition
\* @code: pkg/workload.SyncAdmittedCondition
\* @code: pkg/workload.HasAllChecksReady
\* Note: the guard AdmitsOnlyActive is in WorkloadReconciler.Reconcile.
\*       syncAdmittedCondition calls PatchAdmissionStatus (strict).
AdmitAfterChecks(w) ==
    /\ CanAdmitAfterChecks(w)
    /\ StrictWrite(w)
    /\ Contract!SetAdmitted(w, admitted)
    /\ UNCHANGED <<count, active, created, replFor, reserved, admission, evicted, finished,
                   deleting, gone, dt, checks, jobVars, schedVars, seen, cqVars, reclaimable>>
    /\ MarkWrite(w)

\* The strict eviction of w (Lifecycle!Evict). The release after it writes
\* Requeued from the reason of the eviction: r is the value of bo for it.
\* @code: pkg/workload.Evict
\* @code: pkg/workload.ReleaseQuotaAfterEviction
\* Note: ReleaseQuotaAfterEviction sets Requeued from IsRequeuedOnEviction
\*       of the reason of the Evicted condition.
EvictFor(w, r) ==
    /\ Contract!Evict(w)
    /\ StrictWrite(w)
    /\ bo' = [bo EXCEPT ![w] = r]
    /\ UNCHANGED <<gone, dt, stopping, statusActive, terminating, schedVars, seen, cqObj, cqMem,
                   lqStop, cqStop, mgrVars, rqCount, succeeded>>
    /\ MarkWrite(w)

\* A component evicts w with a strict write, for any reason of
\* reconcileQuotaReserved: a Retry check, a stopped queue with
\* HoldAndDrain, or a PodsReady timeout. The release after each of these
\* reasons sets Requeued=False ("off"). The preemptor evicts with a loose
\* write (Preempt), and only its reason requeues at once. Model
\* assumption: without the stop policies, a stopped queue starts again at
\* any time, so the model gives the reason of a stopped queue the value
\* "off" too: the Workload reconciler then sets Requeued=True when the
\* Workload is active.
\* @code: pkg/controller/core.WorkloadReconciler.reconcileQuotaReserved
\* @code: pkg/workload.Evict
\* @code: pkg/workload.IsRequeuedOnEviction
\* Note: Evict calls prepareForEviction. The evictions of
\*       reconcileQuotaReserved use the default options of Evict (strict).
\*       IsRequeuedOnEviction is true only for Preempted and NodeFailures.
Evict(w) == EvictFor(w, "off")

\* reconcileQuotaReserved calls reconcileCheckBasedEviction first. It
\* returns before the queue checks if it sets DeactivationTarget for a
\* Rejected check of an active w, or if it evicts w for a Retry check.
\* @code: pkg/controller/core.WorkloadReconciler.reconcileQuotaReserved
\* @code: pkg/controller/core.WorkloadReconciler.reconcileCheckBasedEviction
NoCheckEviction(w) ==
    /\ ~(Contract!HasRejected(w) /\ active[w])
    /\ ~(Contract!HasRetry(w) /\ ~Contract!HasRejected(w) /\ ~evicted[w])

\* The LocalQueue of w or the ClusterQueue has the stop policy
\* HoldAndDrain.
DrainPolicySet(w) == "HoldAndDrain" \in {lqStop[LQOf(w)], cqStop}

\* The LocalQueue of w or the ClusterQueue has a stop policy other than
\* None.
QueueStopped(w) == LQStopped(w) \/ cqStop # "None"

\* The LocalQueue or the ClusterQueue of w has the stop policy
\* HoldAndDrain. It is a separate operator, so that
\* MCControllers.broken-drain-never.cfg can replace it.
DrainsOnStop(w) == DrainPolicySet(w)

\* The Workload reconciler evicts an admitted Workload, because its
\* LocalQueue or its ClusterQueue has the stop policy HoldAndDrain. Only
\* the configurations with the stop policies (TracksStop) have this step;
\* the others have the generic Evict for it. The reconciler gets to the
\* queue checks only for an active Workload without DeactivationTarget
\* (an inactive Workload that is not evicted goes to reconcileInactive),
\* and only after the checks of reconcileCheckBasedEviction.
\* @code: pkg/controller/core.WorkloadReconciler.reconcileOnLocalQueueActiveState
\* @code: pkg/controller/core.WorkloadReconciler.reconcileOnClusterQueueActiveState
\* @code: pkg/workload.Evict
\* Note: Evict uses the default options (strict). The reason is
\*       LocalQueueStopped if the LocalQueue has HoldAndDrain
\*       (reconcileOnLocalQueueActiveState runs first), else
\*       ClusterQueueStopped.
DrainOnQueueStop(w) ==
    /\ TracksStop
    /\ DrainsOnStop(w)
    /\ active[w] /\ ~dt[w] /\ admitted[w]
    /\ NoCheckEviction(w)
    /\ EvictFor(w, IF lqStop[LQOf(w)] = "HoldAndDrain" THEN "lq" ELSE "cq")

\* The LocalQueue or the ClusterQueue of w blocks its reservation: its stop
\* policy is not None, or the ClusterQueue is deleted. Without the stop
\* policies (~TracksStop), a user can stop a queue at any time. The
\* reconciler gets to the queue checks only for an active Workload
\* without DeactivationTarget, or for an evicted one: for an active
\* Workload with DeactivationTarget, reconcileActive sets
\* spec.active=false and returns; for an inactive Workload that is not
\* evicted, reconcileInactive evicts it first and sets its checks to
\* Pending. It is a separate operator, so that
\* MCControllers.broken-stop-never-releases.cfg can replace it.
\* @code: pkg/controller/core.WorkloadReconciler.Reconcile
\* @code: pkg/controller/core.WorkloadReconciler.reconcileActive
\* @code: pkg/controller/core.WorkloadReconciler.reconcileInactive
\* Note: Reconcile calls reconcileActive or reconcileInactive before
\*       reconcileQuotaReserved.
QueueBlocks(w) ==
    /\ ~TracksStop \/ QueueStopped(w) \/ cqObj # "live"
    /\ ~dt[w] /\ (active[w] \/ evicted[w])

\* The Workload reconciler examines only w when it removes the reservation
\* of w for a stopped queue. It does not examine the other slots of an
\* elastic Job. Open finding E7 of ElasticJob: the Job of a new slot that
\* is not admitted still runs the Pods of the older slot, which Kueue
\* finished after the reservation of the new slot. The release frees the
\* quota of the running Pods. Override: UnreserveIfCovered.
UnreserveAllowed(w) == TRUE

\* The guard of AdmitAfterChecks holds for w: the Workload reconciler
\* sets Admitted before the queue checks. Reconcile calls
\* syncAdmittedCondition before reconcileQuotaReserved, with the same
\* copy. Then markUnadmitted does not run, because the Workload is
\* admitted. So a queue stop does not remove the reservation of a Workload
\* with all checks Ready. Without the tracked check states
\* (~TracksChecks), the checks are abstract, and the queue stop can come
\* first.
\* @code: pkg/controller/core.WorkloadReconciler.Reconcile
\* @code: pkg/controller/core.WorkloadReconciler.syncAdmittedCondition
SyncAdmits(w) == TracksChecks /\ CanAdmitAfterChecks(w)

\* The Workload reconciler removes the reservation of a Workload that is
\* not admitted, because its LocalQueue or ClusterQueue is stopped,
\* terminating or missing. It reads seen[w] and writes with a strict
\* patch. Without the stop policies (~TracksStop), the step can happen at
\* any time: a user can stop or delete a queue at any time. With them,
\* the step needs a stopped queue or a deleted ClusterQueue (QueueBlocks).
\* It is the step Lifecycle!UnreserveOnQueueStop, without the guard
\* CanUnreserve (UnreserveAllowed). It does not write Requeued, so an
\* evicted Workload keeps the condition Requeued of before the eviction:
\* bo becomes "none" (the Workload has no reservation now, see bo).
\* @code: pkg/controller/core.WorkloadReconciler.reconcileOnLocalQueueActiveState
\* @code: pkg/controller/core.WorkloadReconciler.reconcileOnClusterQueueActiveState
\* @code: pkg/controller/core.WorkloadReconciler.markUnadmitted
\* @code: pkg/workload.UnsetQuotaReservationWithCondition
\* Note: reconcileQuotaReserved calls the two queue checks.
\*       markUnadmitted calls PatchAdmissionStatus with the default
\*       options (strict).
UnreserveOnQueueStop(w) ==
    /\ Contract!HasUnadmittedReservation(reserved[w], admitted[w], finished[w])
    /\ QueueBlocks(w)
    /\ NoCheckEviction(w)
    /\ ~SyncAdmits(w)
    /\ UnreserveAllowed(w)
    /\ StrictWrite(w)
    /\ Contract!ClearReservation(w)
    /\ bo' = [bo EXCEPT ![w] = IF @ = "wait" THEN @ ELSE "none"]
    /\ UNCHANGED <<count, active, created, replFor, evicted, finished, deleting, gone, dt,
                   checks, jobVars, schedVars, seen, cqObj, cqMem, lqStop, cqStop, mgrVars,
                   rqCount, reclaimable>>
    /\ MarkWrite(w)

\* status.requeueState of w is set. After the backoff, requeueAt is not
\* set, but the count stays.
RequeueStateSet(w) == rqCount[w] > 0 \/ bo[w] = "wait"

\* The Workload reconciler evicts an inactive Workload. In the same write,
\* it removes DeactivationTarget and sets the checks to Pending. If the
\* Workload is already evicted, it removes DeactivationTarget, and it sets
\* the checks to Pending (Lifecycle!ResetChecksOfInactive), so that a
\* Rejected check does not deactivate the Workload again after a
\* reactivation.
\* @code: pkg/controller/core.WorkloadReconciler.reconcileInactive
\* @code: pkg/workload.Evict
\* @code: pkg/workload.ResetChecksOnEviction
\* Note: reconcileInactive removes DeactivationTarget with
\*       RemoveStatusCondition. It calls Evict with the default options
\*       (strict), or clientutil.PatchStatus (strict). Evict calls
\*       prepareForEviction, which calls ResetChecksOnEviction; the other
\*       branch calls ResetChecksOnEviction in prepare.
\* In the same write, it removes status.requeueState (count and
\* requeueAt). An evicted Workload without DeactivationTarget, but with
\* requeueState, gets only this change. Then a Workload that waited for
\* its requeueAt waits for Requeued=True ("off"): the release after its
\* eviction sets Requeued=False, and only reconcileActive sets it to True.
\* The eviction sets the reason Deactivated, also for an evicted Workload
\* with DeactivationTarget. So for a Workload with a reservation, the
\* release then sets Requeued=False ("off"). For a Workload without a
\* reservation, no release follows, and Requeued does not change.
\* Note: reconcileInactive also writes if wl.Status.RequeueState != nil,
\*       and clears it in prepare ("Clear RequeueState using Merge Patch
\*       instead of SSA").
EvictInactive(w) ==
    /\ ~active[w] /\ ~finished[w]
    /\ ~evicted[w] \/ dt[w] \/ RequeueStateSet(w)
    /\ StrictWrite(w)
    /\ evicted' = [evicted EXCEPT ![w] = TRUE]
    /\ dt'      = [dt      EXCEPT ![w] = FALSE]
    /\ checks'  = [checks  EXCEPT ![w] = IF ~evicted[w] \/ dt[w] THEN PendingChecks ELSE @]
    /\ rqCount' = [rqCount EXCEPT ![w] = 0]
    /\ bo'      = [bo      EXCEPT ![w] =
                     IF (reserved[w] /\ (~evicted[w] \/ dt[w])) \/ @ = "wait" THEN "off" ELSE @]
    /\ UNCHANGED <<count, active, created, replFor, reserved, admission, admitted, finished,
                   deleting, gone, jobVars, schedVars, seen, cqObj, cqMem, lqStop, cqStop,
                   mgrVars, reclaimable>>
    /\ MarkWrite(w)

\* The controller of the AdmissionCheck c sets the state s of c in the
\* status of w, with a strict write of its own field manager. It acts
\* only on a copy with a reservation that is not finished (see
\* Lifecycle!SetCheckState).
\* @env: model: the generic controller of an AdmissionCheck writes the
\*       state of its check in status.admissionChecks. It can be an
\*       external controller or a built-in one (for example
\*       ProvisioningRequest). The model does not decide when a check
\*       becomes Ready, Retry or Rejected.
\* @code: pkg/workload/patching.SetAdmissionCheckState
SetCheckState(w, c, s) ==
    /\ Contract!SetCheckState(w, c, s)
    /\ StrictWrite(w)
    /\ UNCHANGED codeVars
    /\ MarkWrite(w)

\* The job reconciler writes the reclaimable count of the Job in the
\* status of the Workload (Lifecycle!UpdateReclaimable). It is a strict
\* write of its own field manager. It comes after the checks of a finished
\* Workload, a deleted Workload and a done Job, and before the other steps
\* of the job reconciler, which run in the next reconcile.
\* @code: pkg/controller/jobframework.JobReconciler.reconcileReclaimablePods
\* @code: pkg/controller/jobs/job.Job.ReclaimablePods
\* @code: pkg/workload.LimitReclaimablePodsToPodSetSizes
\* @code: pkg/workload.UpdateReclaimablePods
\* Note: UpdateReclaimablePods calls PatchStatus with the default options
\*       (strict). The Workload webhook (validateReclaimablePodsUpdate)
\*       rejects a lower count while the Workload has a reservation.
UpdateReclaimable(w) ==
    /\ Contract!UpdateReclaimable(w)
    /\ StrictWrite(w)
    /\ UNCHANGED codeVars
    /\ MarkWrite(w)

\* The Workload reconciler examines DeactivationTarget first: with it,
\* reconcileActive deactivates w and returns, before the check steps
\* below. The check steps also skip w after a write that the informer did
\* not deliver (StrictWrite).
NoTarget(w) == ~dt[w]

\* The Workload reconciler evicts w (reason AdmissionCheck), because a
\* check of w is Retry and no check is Rejected. The eviction is strict,
\* and it sets all checks to Pending (Lifecycle!EvictOnRetry). The release
\* after it sets Requeued=False ("off").
\* @code: pkg/controller/core.WorkloadReconciler.reconcileQuotaReserved
\* @code: pkg/controller/core.WorkloadReconciler.reconcileCheckBasedEviction
\* @code: pkg/workload.Evict
\* @code: pkg/workload.ResetChecksOnEviction
\* Note: reconcileCheckBasedEviction skips an evicted Workload for Retry
\*       ("Retry evicts, so skip it while an eviction is already in
\*       flight"). Evict uses the default options (strict).
EvictOnRetry(w) ==
    /\ NoTarget(w)
    /\ Contract!RetryEvicts(w)
    /\ EvictFor(w, "off")

\* The Workload reconciler sets the checks of an evicted w without a
\* reservation to Pending, because a check controller set Retry after the
\* eviction. In the same reconcile, it then sets Requeued=True
\* (SetRequeuedActive), if Requeued is False. The requeue backoff of a
\* check (requeueAfterSeconds) is not modeled (see "Model limits", 4).
\* @code: pkg/controller/core.WorkloadReconciler.reconcileBackoff
\* @code: pkg/workload.ResetChecksOnEviction
\* Note: reconcileBackoff: "A check can request Retry after eviction has
\*       already reset the checks". It calls PatchAdmissionStatus
\*       (strict).
ResetRetryChecks(w) ==
    /\ NoTarget(w)
    /\ Contract!ResetRetryChecks(w)
    /\ StrictWrite(w)
    /\ UNCHANGED codeVars
    /\ MarkWrite(w)

\* The Workload reconciler sets DeactivationTarget (reason
\* AdmissionCheck) on an active w with a Rejected check: in
\* reconcileQuotaReserved for a w with a reservation, or in
\* reconcileBackoff for an evicted w without a reservation. Then
\* DeactivateByTarget sets spec.active=false. The write is a strict
\* Server-Side Apply of the field manager kueue-admission. It changes no
\* fact of the contract.
\* @code: pkg/controller/core.WorkloadReconciler.reconcileCheckBasedEviction
\* @code: pkg/controller/core.WorkloadReconciler.reconcileBackoff
\* @code: pkg/workload.SetDeactivationTarget
\* Note: reconcileCheckBasedEviction: "Rejected is terminal, so it applies
\*       even mid-eviction". It skips an inactive Workload.
TargetOnReject(w) ==
    /\ NoTarget(w) /\ active[w]
    /\ Contract!RejectDeactivates(w)
    /\ StrictWrite(w)
    /\ dt' = [dt EXCEPT ![w] = TRUE]
    /\ UNCHANGED <<count, active, created, replFor, reserved, admission, admitted, evicted,
                   finished, deleting, gone, checks, jobVars, schedVars, seen, cqVars, reclaimable>>
    /\ MarkWrite(w)

\* @env: user: the user sets spec.active=false. Kueue sets it only for a
\*       DeactivationTarget (DeactivateByTarget).
Deactivate(w) ==
    /\ Contract!Deactivate(w)
    /\ UserWrite(w)
    /\ UNCHANGED codeVars
    /\ MarkWrite(w)

\* @env: user: the user sets spec.active=true.
Reactivate(w) ==
    /\ Contract!Reactivate(w)
    /\ UserWrite(w)
    /\ UNCHANGED codeVars
    /\ MarkWrite(w)

\* The next PodsReady timeout of w goes over backoffLimitCount
\* (BackoffLimit): requeueState.count + 1 > backoffLimitCount. Then
\* the Workload reconciler deactivates w, else it evicts and requeues w.
\* It is a separate operator, so that
\* MCControllers.broken-no-backoff-limit.cfg can replace it.
\* @code: pkg/controller/core.WorkloadReconciler.triggerDeactivation
AtBackoffLimit(w) == rqCount[w] + 1 > BackoffLimit

\* With WaitForPodsReady: the Pods of the admitted Workload are not ready
\* in time, and the requeue count is at backoffLimitCount
\* (AtBackoffLimit; with the default BackoffLimit 0, always). The
\* Workload reconciler sets DeactivationTarget (reason
\* RequeuingLimitExceeded). The write is a strict Server-Side Apply (with
\* a resourceVersion) of the field manager kueue-admission.
\* @code: pkg/controller/core.WorkloadReconciler.reconcileNotReadyTimeout
\* @code: pkg/controller/core.WorkloadReconciler.triggerDeactivation
\* Note: triggerDeactivation calls PatchAdmissionStatus with
\*       SetDeactivationTarget.
TriggerDeactivation(w) ==
    /\ WaitForPodsReady
    /\ AtBackoffLimit(w)
    /\ admitted[w] /\ active[w] /\ ~evicted[w] /\ ~finished[w] /\ ~dt[w]
    /\ StrictWrite(w)
    /\ dt' = [dt EXCEPT ![w] = TRUE]
    /\ UNCHANGED <<count, active, created, replFor, reserved, admission, admitted, evicted,
                   finished, deleting, gone, checks, jobVars, schedVars, seen, cqVars, reclaimable>>
    /\ MarkWrite(w)

\* With WaitForPodsReady and a requeue count under backoffLimitCount: the
\* Pods of the admitted Workload are not ready in time. The Workload
\* reconciler evicts w (reason PodsReadyTimeout), and in the same write
\* it adds 1 to requeueState.count and sets requeueState.requeueAt
\* (Lifecycle!Evict). The model has no time: a timeout can happen at any
\* time for an admitted Workload.
\* @code: pkg/controller/core.WorkloadReconciler.reconcileNotReadyTimeout
\* @code: pkg/workload.Evict
\* @code: pkg/workload.UpdateRequeueState
\* Note: reconcileNotReadyTimeout skips an inactive or evicted Workload.
\*       It calls Evict with WithEvictCustomPrepare(UpdateRequeueState),
\*       with the default options (strict).
TimeoutEvict(w) ==
    /\ TracksBackoff
    /\ ~AtBackoffLimit(w)
    /\ admitted[w] /\ active[w] /\ ~dt[w]
    /\ Contract!Evict(w)
    /\ StrictWrite(w)
    /\ rqCount' = [rqCount EXCEPT ![w] = @ + 1]
    /\ bo'      = [bo      EXCEPT ![w] = "wait"]
    /\ UNCHANGED <<gone, dt, stopping, statusActive, terminating, schedVars, seen, cqObj, cqMem,
                   lqStop, cqStop, mgrVars, succeeded>>
    /\ MarkWrite(w)

\* The Workload reconciler acts on the backoff and on Requeued=False of an
\* active w only after the release of the quota, and after it acts on
\* DeactivationTarget and on the checks: an evicted w with a Rejected
\* check gets DeactivationTarget (TargetOnReject), and an evicted w with a
\* Retry check gets its checks reset first (ResetRetryChecks). It is a
\* separate operator, so that MCControllers.broken-backoff-never-ends.cfg
\* can replace it.
\* @code: pkg/controller/core.WorkloadReconciler.reconcileActive
\* @code: pkg/controller/core.WorkloadReconciler.reconcileBackoff
\* Note: reconcileActive handles DeactivationTarget first.
\*       reconcileBackoff returns if HasQuotaReservation, returns for an
\*       evicted Workload with a Rejected check, and resets a Retry check
\*       of an evicted Workload before the rest.
BackoffActs(w) ==
    /\ active[w] /\ ~reserved[w] /\ ~finished[w] /\ ~dt[w] /\ ~gone[w]
    /\ ~Contract!HasRejected(w) /\ ~Contract!HasRetry(w)

\* The time passes requeueAt of w. The Workload reconciler clears
\* requeueAt. Requeued stays False (the release set it), so the queue
\* keeps w in the inadmissible list. The time has no other effect in the
\* model, so the model has one step for it and the write.
\* @env: kubernetes: the clock passes status.requeueState.requeueAt.
\* @code: pkg/controller/core.WorkloadReconciler.reconcileBackoff
\* Note: reconcileBackoff calls PatchAdmissionStatus (strict), then
\*       queues.AddOrUpdateWorkload with the new object. The new object
\*       has Requeued=False, so PushOrUpdate keeps w in the inadmissible
\*       list. The model leaves this to the event handler: the strict
\*       write needs the current copy, and then the queue already keeps w
\*       there (QueueAfterEvent).
ClearRequeueAt(w) ==
    /\ bo[w] = "wait" /\ BackoffActs(w)
    /\ StrictWrite(w)
    /\ bo' = [bo EXCEPT ![w] = "off"]
    /\ UNCHANGED <<wlVars, jobVars, schedVars, seen, cqObj, cqMem, lqStop, cqStop, mgrVars,
                   rqCount>>
    /\ MarkWrite(w)

\* The Workload reconciler sets Requeued=True on an active w: reason
\* BackoffFinished after the eviction for a PodsReady timeout (after its
\* backoff) or for a Retry check, or reason Reactivated after a
\* deactivation. The update event takes w out of the inadmissible list
\* to the heap (QueueAfterEvent).
\* @code: pkg/controller/core.WorkloadReconciler.reconcileActive
\* @code: pkg/workload.SetRequeuedCondition
\* Note: reconcileActive acts on Requeued=False with a reason that starts
\*       with Deactivated, or with PodsReadyTimeout or AdmissionCheck and
\*       no requeueAt in the future. It calls PatchAdmissionStatus
\*       (strict).
SetRequeuedActive(w) ==
    /\ bo[w] = "off" /\ BackoffActs(w)
    /\ StrictWrite(w)
    /\ bo' = [bo EXCEPT ![w] = "none"]
    /\ UNCHANGED <<wlVars, jobVars, schedVars, seen, cqObj, cqMem, lqStop, cqStop, mgrVars,
                   rqCount>>
    /\ MarkWrite(w)

\* The Workload reconciler gets to the checks of the restarted queues
\* for w without a reservation: w is not finished, has no
\* DeactivationTarget, and the earlier parts of the reconcile return
\* nothing. For an active w, reconcileBackoff resets a Retry check first,
\* and returns for a Rejected check. For an inactive w, reconcileInactive
\* returns if it removes status.requeueState.
\* @code: pkg/controller/core.WorkloadReconciler.Reconcile
\* @code: pkg/controller/core.WorkloadReconciler.reconcileInactive
\* Note: Reconcile calls reconcileFinished, then reconcileActive or
\*       reconcileInactive, before setRequeuedConditionForLocalQueue.
RestartChecksReached(w) ==
    /\ ~reserved[w] /\ ~finished[w] /\ ~dt[w] /\ ~gone[w]
    /\ active[w] => ~Contract!HasRejected(w) /\ ~Contract!HasRetry(w)
    /\ ~active[w] => ~RequeueStateSet(w)

\* The LocalQueue of w exists and has the stop policy None. It is a
\* separate operator, so that MCControllers.broken-requeue-never.cfg can
\* replace it.
\* @code: pkg/controller/core.WorkloadReconciler.getLocalQueue
LQRestarted(w) == ~LQStopped(w)

\* The Workload reconciler sets Requeued=True (reason LocalQueueRestarted)
\* on w with Requeued=False and the reason LocalQueueStopped, because the
\* LocalQueue of w has the stop policy None again. The update event takes
\* w out of the inadmissible list to the heap.
\* @code: pkg/controller/core.WorkloadReconciler.setRequeuedConditionForLocalQueue
\* @code: pkg/workload.SetRequeuedCondition
\* Note: setRequeuedConditionForLocalQueue calls PatchAdmissionStatus
\*       (strict).
SetRequeuedLQ(w) ==
    /\ bo[w] = "lq" /\ RestartChecksReached(w) /\ LQRestarted(w)
    /\ StrictWrite(w)
    /\ bo' = [bo EXCEPT ![w] = "none"]
    /\ UNCHANGED <<wlVars, jobVars, schedVars, seen, cqObj, cqMem, lqStop, cqStop, mgrVars,
                   rqCount>>
    /\ MarkWrite(w)

\* The Workload reconciler sets Requeued=True (reason
\* ClusterQueueRestarted) on w with Requeued=False and the reason
\* ClusterQueueStopped, because the ClusterQueue has the stop policy None
\* again. The queue manager must find the ClusterQueue of w: for w without
\* a reservation, through the LocalQueue of w in its map (a stopped
\* LocalQueue is not there), and the ClusterQueue must exist.
\* @code: pkg/controller/core.WorkloadReconciler.getClusterQueue
\* @code: pkg/controller/core.WorkloadReconciler.setRequeuedConditionForClusterQueue
\* @code: pkg/cache/queue.Manager.ClusterQueueNameForWorkloadWithoutLock
\* @code: pkg/workload.SetRequeuedCondition
\* Note: getClusterQueue returns NotFound for a ClusterQueue that the API
\*       server removed, and Reconcile then returns.
SetRequeuedCQ(w) ==
    /\ bo[w] = "cq" /\ RestartChecksReached(w)
    /\ LQRestarted(w) /\ cqMem # "none" /\ cqObj # "gone" /\ cqStop = "None"
    /\ StrictWrite(w)
    /\ bo' = [bo EXCEPT ![w] = "none"]
    /\ UNCHANGED <<wlVars, jobVars, schedVars, seen, cqObj, cqMem, lqStop, cqStop, mgrVars,
                   rqCount>>
    /\ MarkWrite(w)

\* The steps that end the wait of w in the inadmissible list after an
\* eviction: the clear of requeueAt and the writes of Requeued=True.
RequeueStep(w) ==
    ClearRequeueAt(w) \/ SetRequeuedActive(w) \/ SetRequeuedLQ(w) \/ SetRequeuedCQ(w)

\* The Workload reconciler sees DeactivationTarget (of a PodsReady timeout
\* or of a Rejected check) and sets spec.active=false:
\* Lifecycle!Deactivate. The write is a strict merge patch.
\* @code: pkg/controller/core.WorkloadReconciler.reconcileActive
\* Note: reconcileActive examines IsStatusConditionTrue of
\*       DeactivationTarget, then calls clientutil.Patch (strict).
DeactivateByTarget(w) ==
    /\ dt[w] /\ ~finished[w]
    /\ Contract!Deactivate(w)
    /\ StrictWrite(w)
    /\ UNCHANGED codeVars
    /\ MarkWrite(w)

\* A user deletes the Workload. The finalizer keeps the object, so the API
\* server only sets deletionTimestamp. The Job stays.
\* @env: user: the user (or the garbage collector) deletes the Workload.
DeleteWorkload(w) ==
    /\ Contract!DeleteWorkload(w)
    /\ UserWrite(w)
    /\ UNCHANGED codeVars
    /\ MarkWrite(w)

-----------------------------------------------------------------------------
(* Actions of the job reconciler. It reads the Workload from the informer  *)
(* (JobCopy). Its writes to the Workload are strict (StrictWrite).          *)

\* The job reconciler starts the Job of an admitted copy. A Job whose start
\* failed with a permanent error (FailToStart) does not start later: the
\* start fails again with the same error.
\* @code: pkg/controller/jobframework.JobReconciler.reconcileSuspendedJob
\* @code: pkg/controller/jobframework.JobReconciler.startJob
\* Note: JobReconciler.ReconcileGenericJob runs reconcileFinishedWorkload,
\*       reconcileDeletedWorkload, reconcileFinishedJob and
\*       reconcileEvicted first.
StartJob(w) ==
    LET c == JobCopy(w) IN
    /\ IsSuspended(JobOf(w)) /\ ~jobDone[JobOf(w)] /\ ~finished[w]
    /\ c.admitted /\ ~c.evicted /\ ~c.deleting /\ ~c.finished
    /\ suspended' = [suspended EXCEPT ![JobOf(w)] = FALSE]
    /\ UNCHANGED <<wlVars, running, jobDone, parallelism, codeVars, stale, hist, succeeded>>

\* The Job cannot start because of a permanent error. The job reconciler
\* sets Finished. The event handler then removes w from the cache and
\* from the queue (DropFromCache: finished).
\* @code: pkg/controller/jobframework.JobReconciler.reconcileSuspendedJob
\* @code: pkg/controller/jobs/job.Job.RunWithPodSetsInfo
\* @code: pkg/workload.Finish
\* Note: reconcileSuspendedJob calls workload.Finish when the start
\*       fails. Finish calls PatchAdmissionStatus (strict).
FailToStart(w) ==
    /\ Contract!FailToStart(w)
    /\ IsSuspended(JobOf(w))
    /\ StrictWrite(w)
    /\ UNCHANGED codeVars
    /\ MarkWrite(w)

\* The job reconciler stops the Job of a copy that is evicted, not
\* admitted, or deleted. It does not stop the elastic Job for a slot that
\* is not admitted: the scheduling gate holds the new Pods.
\* Job.Stop does three API writes: (1) spec.suspend=true and the stopping
\* annotation, (2) status.startTime=nil, (3) restore the Pod template and
\* remove the annotation. Write 2 changes no fact of the model, so the
\* step merges it with write 1. Write 3 is part of the step if it
\* succeeds. With StopWaitsForPods, the API server rejects write 3 while
\* status.active > 0 (RestoreFails): the Job keeps the annotation
\* (stopping), and Kueue does not see it as suspended. The job reconciler
\* calls Job.Stop again in each reconcile: writes 1 and 2 change nothing
\* then, and write 3 succeeds after status.active is 0. A retry that
\* fails again changes nothing, so the model has no step for it.
\* @code: pkg/controller/jobframework.JobReconciler.reconcileEvicted
\* @code: pkg/controller/jobframework.JobReconciler.reconcileNotAdmittedJob
\* @code: pkg/controller/jobframework.JobReconciler.reconcileDeletedWorkload
\* @code: pkg/controller/jobframework.JobReconciler.stopJob
\* @code: pkg/controller/jobs/job.Job.Stop
\* Note: Job.Stop does write 1 only if !IsSuspended, and returns the error
\*       of write 3 ("restore info").
StopJob(w) ==
    LET c == JobCopy(w)
        j == JobOf(w)
    IN
    /\ ~IsSuspended(j) /\ ~jobDone[j]
    /\ ~c.finished
    /\ c.evicted \/ (~IsSlice(w) /\ ~c.admitted) \/ c.deleting
    /\ ~(stopping[j] /\ RestoreFails(j))
    /\ suspended' = [suspended EXCEPT ![j] = TRUE]
    /\ stopping'  = [stopping  EXCEPT ![j] = RestoreFails(j)]
    /\ UNCHANGED <<wlVars, running, jobDone, parallelism, statusActive, terminating,
                   gone, dt, schedVars, seen, cqVars, stale, hist, succeeded>>

\* The job reconciler releases the quota of an evicted Workload when it
\* sees the Job as stopped. For a deleted Workload, the job reconciler
\* takes the branch of ReleaseDeleted first (ReconcileGenericJob calls
\* reconcileDeletedWorkload before reconcileEvicted).
\* @code: pkg/controller/jobframework.JobReconciler.reconcileEvicted
\* @code: pkg/controller/jobframework.JobReconciler.clearAdmissionAfterEviction
\* @code: pkg/workload.ReleaseQuotaAfterEviction
\* Note: the guard is JobInactive. clearAdmissionAfterEviction calls
\*       PatchAdmissionStatus (strict).
ReleaseAfterEviction(w) ==
    /\ evicted[w] /\ reserved[w] /\ ~finished[w] /\ ~jobDone[JobOf(w)]
    /\ ~deleting[w]
    /\ JobInactive(w)
    /\ StrictWrite(w)
    /\ Contract!ClearReservation(w)
    /\ UNCHANGED <<count, active, created, replFor, evicted, finished, deleting, gone, dt,
                   checks, jobVars, schedVars, seen, cqVars, reclaimable>>
    /\ MarkWrite(w)

\* The job reconciler removes the finalizer of a deleted Workload. The API
\* server then removes the object. If the Workload has a reservation, this
\* is Lifecycle!ReleaseDeleted; else it changes no fact of the contract.
\* Evicted does not change: the object is gone.
\* @code: pkg/controller/jobframework.JobReconciler.reconcileDeletedWorkload
\* @code: pkg/workload.RemoveFinalizer
\* Note: reconcileDeletedWorkload calls stopJob, then
\*       workload.RemoveFinalizer, which calls client.Update (strict).
ReleaseDeleted(w) ==
    /\ deleting[w] /\ ~finished[w]
    /\ FinalizerRemovable(w)
    /\ StrictWrite(w)
    /\ Contract!ClearReservation(w)
    /\ gone' = [gone EXCEPT ![w] = TRUE]
    /\ UNCHANGED <<count, active, created, replFor, evicted, finished, deleting, dt, checks,
                   jobVars, schedVars, seen, cqVars, reclaimable>>
    /\ MarkWrite(w)

\* For a deleted Workload, the job reconciler takes the branch of
\* ReleaseDeleted first (ReconcileGenericJob calls reconcileDeletedWorkload
\* before reconcileFinishedJob).
\* @code: pkg/controller/jobframework.JobReconciler.reconcileFinishedJob
\* @code: pkg/workload.Finish
\* @code: pkg/controller/jobframework.JobReconciler.ReconcileGenericJob
\* Note: ReconcileGenericJob examines a done Job first, before the other
\*       steps of the job reconciler. Finish calls PatchAdmissionStatus
\*       (strict).
MarkFinished(w) ==
    /\ Contract!MarkFinished(w)
    /\ ~deleting[w]
    /\ StrictWrite(w)
    /\ UNCHANGED codeVars
    /\ MarkWrite(w)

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
    /\ UNCHANGED <<wlVars, jobVars, schedVars, seen, stale, hist, cqMem, lqStop, cqStop, mgrVars, boVars>>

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
    /\ UNCHANGED <<wlVars, jobVars, schedVars, seen, stale, hist, lqStop, cqStop, mgrVars, boVars>>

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
    /\ bulkMoved' = {}
    /\ UNCHANGED <<wlVars, jobVars, inflight, older, copyDT, copyCount, copyChecks, preemptExpected, seen, stale, hist,
                   cqObj, lqStop, cqStop, mgrVars, boVars>>

-----------------------------------------------------------------------------
(* Actions of the Kubernetes Job controller and the kubelet                *)

\* The Job controller creates a Pod, and the Pod runs. Terminating Pods of
\* an earlier run do not stop it (the default podReplacementPolicy). It
\* runs at most the completions (the count) less the succeeded Pods.
\* @env: kubernetes: the Job controller creates a Pod
\*       (Controller.manageJob, CreatePodsWithGenerateName).
PodStart(w) ==
    /\ ~suspended[w] /\ ~jobDone[w]
    /\ running[w] < count[w] - succeeded[w]
    /\ running'      = [running      EXCEPT ![w] = @ + 1]
    /\ statusActive' = [statusActive EXCEPT ![w] = StatusAfter(w, running[w] + 1)]
    /\ UNCHANGED <<wlVars, suspended, stopping, parallelism, jobDone, terminating, schedVars, seen, stale,
                   hist, cqVars, succeeded>>

\* The Job controller deletes a Pod of a suspended Job. It reads
\* spec.suspend, so it also deletes the Pods of a Job with the stopping
\* annotation. The Pod is not active when its deletion starts. With
\* TerminatingPods, the Pod terminates until PodGone.
\* @env: kubernetes: the Job controller deletes the Pods of a suspended
\*       Job (Controller.manageJob, deleteJobPods).
PodStop(w) ==
    /\ suspended[w] /\ running[w] > 0
    /\ running'      = [running      EXCEPT ![w] = @ - 1]
    /\ terminating'  = [terminating  EXCEPT ![w] =
                          IF TerminatingPods THEN @ + 1 ELSE @]
    /\ statusActive' = [statusActive EXCEPT ![w] = StatusAfter(w, running[w] - 1)]
    /\ UNCHANGED <<wlVars, suspended, stopping, parallelism, jobDone, schedVars, seen, stale, hist,
                   cqVars, succeeded>>

\* A Pod of the Job succeeds, and more completions are left
\* (Lifecycle!PodSucceeds). The Pod is not active, and it does not
\* terminate: it is done.
\* @env: kubernetes: a Pod of the Job succeeds, and the Job controller
\*       counts it in status.succeeded (Controller.syncJob,
\*       trackJobStatusAndRemoveFinalizers).
PodSucceeds(w) ==
    /\ Contract!PodSucceeds(w)
    /\ statusActive' = [statusActive EXCEPT ![w] = StatusAfter(w, running[w] - 1)]
    /\ UNCHANGED <<gone, dt, stopping, terminating, schedVars, seen, stale, hist, cqVars>>

\* A terminating Pod is gone. In TLC runs with TerminatingPods, the count
\* has no upper bound: a Job can run and stop again while old Pods
\* terminate. The finding configuration stops at its first violation.
\* @env: kubernetes: the kubelet ends the Pod.
PodGone(w) ==
    /\ terminating[w] > 0
    /\ terminating' = [terminating EXCEPT ![w] = @ - 1]
    /\ UNCHANGED <<wlVars, suspended, stopping, parallelism, running, jobDone, statusActive,
                   schedVars, seen, stale, hist, cqVars, succeeded>>

\* The Job controller writes status.active from the Pods.
\* @env: kubernetes: the Job controller writes status.active
\*       (Controller.syncJob, trackJobStatusAndRemoveFinalizers).
SyncJobStatus(w) ==
    /\ JobStatusLag
    /\ statusActive[w] # running[w]
    /\ statusActive' = [statusActive EXCEPT ![w] = running[w]]
    /\ UNCHANGED <<wlVars, suspended, stopping, parallelism, running, jobDone, terminating,
                   schedVars, seen, stale, hist, cqVars, succeeded>>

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
    /\ UNCHANGED <<wlVars, suspended, stopping, parallelism, terminating, schedVars, seen, stale, hist,
                   cqVars, succeeded>>

-----------------------------------------------------------------------------
(* The restart of the Kueue manager, and the change of the leader          *)

\* The cache entry of w after the restart, from the copy c of the initial
\* list: the event handler of the create event (handleCreate) adds a
\* Workload with a reservation that is not finished to the cache. The
\* cache adds no Workload to a ClusterQueue that it does not have. It is a
\* separate operator, so that MCControllers.broken-restart-drops-cache.cfg
\* can replace it.
\* @code: pkg/controller/core.WorkloadReconciler.handleCreate
\* @code: pkg/cache/scheduler.Cache.addOrUpdateWorkloadWithoutLock
\* @code: pkg/cache/scheduler.Cache.AddClusterQueue
\* Note: handleCreate calls cache.AddOrUpdateWorkload for a Workload that
\*       is not admissible. AddClusterQueue also adds the Workloads of the
\*       ClusterQueue from the informer store.
RestartCacheEntry(c) ==
    IF CopyCharged(c) /\ c.created /\ ~c.gone /\ cqObj # "gone" THEN "synced" ELSE "none"

\* The queue entry of w after the restart, from the copy c of the initial
\* list: the event handler of the create event adds an admissible
\* Workload to the queue, if the queue manager has its LocalQueue (a
\* LocalQueue with a stop policy is not added, LocalQueueReconciler.Create)
\* and its ClusterQueue. The new queue has no inadmissible list and no
\* bulk-move map, so the Workload goes to the heap. It is a separate
\* operator, so that MCControllers.broken-restart-drops-queue.cfg can
\* replace it.
\* @code: pkg/controller/core.WorkloadReconciler.handleCreate
\* @code: pkg/controller/core.LocalQueueReconciler.Create
\* @code: pkg/controller/core.ClusterQueueReconciler.Create
\* @code: pkg/cache/queue.Manager.AddOrUpdateWorkload
RestartQueueEntry(w, c) ==
    IF CopyAdmissible(c) /\ c.created /\ cqObj # "gone" /\ ~LQStopped(w)
    THEN IF Parked(c) THEN "inadm" ELSE "heap"
    ELSE "none"

\* The new leader can take the lease while its informer did not deliver
\* all writes yet. A follower runs the event handlers all the time, so
\* the scheduler does not wait for a sync when the follower takes the
\* lease (Scheduler.Start: "On a replica that was already running as a
\* follower those handlers synced long before it took the lease, so there
\* is no wait"). The model gives the new leader the copies of the old
\* leader (seen, stale, hist), as one possible lag.
\* Open finding 20: the old leader committed the reservation of w, and the
\* informer of the new leader did not deliver it yet. The cache of the new
\* leader does not charge w, and the scheduler admits another Workload
\* into the quota of w. It breaks QuotaSafety. Override: TakeoverLagsNever.
\* @code: pkg/scheduler.Scheduler.Start
\* @code: pkg/cache/scheduler.Cache.WaitForInitialSync
TakeoverLags == TRUE

\* The admission patches that the manager sent before the restart can stay
\* pending (orphan) only after an environment fault. A normal stop cancels
\* the context of the scheduling cycle, and the API server aborts the
\* request before the lease moves. A kill closes the connection. The patch
\* commits after the restart if the old leader paused after Assume and
\* sends the patch when it continues (client-go leader election does not
\* fence writes), or if the API server holds the request (a slow webhook,
\* a priority-and-fairness queue) during a network partition that is
\* longer than the lease duration.
\* Open finding 21: after the restart, the new scheduler admits another
\* Workload into the free quota, and then a patch of the old manager
\* commits a reservation without a quota check. It breaks QuotaSafety.
\* Override: OrphanPatchesStayNever (the patches in flight commit before
\* the restart, or fail).
\* @code: pkg/scheduler.Scheduler.admit
OrphanPatchesStay == TRUE

\* The admission patches of w in flight at the restart: the last one and
\* the older ones.
PatchesInFlight(w) == older[w] \cup (IF inflight[w] THEN {PatchCopy(w)} ELSE {})

\* The Kueue manager restarts, or another replica takes the lease of the
\* leader election. The new leader has none of the memory of the old one:
\* its own informer copies, a new scheduler cache and a new queue (no
\* assumed entries, no inadmissible list, no bulk-move map), no scheduling
\* cycle, no goroutine of an admission patch, and an empty store of the
\* preemption expectations. The API server keeps the Workloads, the Jobs,
\* the Pods and the queues.
\* The event handlers of the controllers fill the cache and the queue
\* manager from the initial list of the informer (the create events). The
\* scheduler waits for them before its first cycle (WaitForInitialSync on
\* the sources of TrackInitialSync), so the model rebuilds the cache and
\* the queue in the step (RestartCacheEntry, RestartQueueEntry). The
\* reconcilers also start only after their sources synced. The cache adds
\* the ClusterQueue if it exists (a deleted ClusterQueue that keeps its
\* finalizer is active again until ReconcileDeletedCQ marks it
\* terminating).
\*   - fresh: a cold start. The informer lists the current objects.
\*   - ~fresh: a warm follower takes the lease (TakeoverLags). Its
\*     informer has the copies of the old leader.
\* The admission patches in flight stay in flight (orphan) if
\* OrphanPatchesStay. Else they end: each one committed before the step,
\* or failed. The other writes of the old manager are strict or
\* loose writes that the model makes in one step, so they committed
\* before the restart, or failed.
\* @env: kubernetes: the Pod of the Kueue manager restarts, or the leader
\*       election gives the lease to another replica.
\* @code: pkg/scheduler.Scheduler.Start
\* @code: pkg/cache/scheduler.Cache.WaitForInitialSync
\* @code: pkg/cache/scheduler.Cache.TrackInitialSync
\* @code: pkg/scheduler.Scheduler.NeedLeaderElection
\* Note: Start calls WaitForInitialSync, then starts the loop of schedule.
Restart(fresh) ==
    LET c == IF fresh THEN [w \in Workloads |-> Obj(w)] ELSE seen IN
    /\ restarts < MaxRestarts
    /\ fresh \/ TakeoverLags
    /\ restarts' = restarts + 1
    /\ seen'     = c
    /\ stale'    = IF fresh THEN [w \in Workloads |-> FALSE] ELSE stale
    /\ hist'     = IF fresh THEN [w \in Workloads |-> <<>>] ELSE hist
    /\ cache'    = [w \in Workloads |-> RestartCacheEntry(c[w])]
    /\ queue'    = [w \in Workloads |-> RestartQueueEntry(w, c[w])]
    /\ bulkMoved' = {}
    /\ orphan'   = [w \in Workloads |->
                      IF OrphanPatchesStay THEN orphan[w] \cup PatchesInFlight(w) ELSE {}]
    /\ inflight' = [w \in Workloads |-> FALSE]
    /\ older'    = [w \in Workloads |-> {}]
    /\ copyDT'   = [w \in Workloads |-> FALSE]
    /\ copyChecks' = [w \in Workloads |-> PendingChecks]
    /\ preemptExpected' = [w \in Workloads |-> FALSE]
    /\ cqMem'    = IF cqObj = "gone" THEN "none" ELSE "active"
    /\ UNCHANGED <<wlVars, jobVars, copyCount, cqObj, lqStop, cqStop, boVars>>

\* An admission patch d of w that the manager sent before the restart
\* commits at the API server, as an older patch does (OlderPatchCommits).
\* The new manager did not send it, so its cache and its queue do not
\* change: the event handler handles the write later.
\* @env: kubernetes: the API server processes an admission patch that the
\*       manager sent before its restart.
\* Note: the patch is the loose Server-Side Apply of
\*       Scheduler.patchWorkloadAdmission.
OrphanPatchCommits(w, d) ==
    /\ d \in orphan[w] /\ ~gone[w]
    /\ PatchApplies(w)
    /\ WriteReservationOf(w, count[w], d)
    /\ orphan' = [orphan EXCEPT ![w] = @ \ {d}]
    /\ UNCHANGED <<jobVars, schedVars, seen, cqObj, cqMem, lqStop, cqStop, restarts, boVars>>
    /\ MarkWrite(w)

\* An admission patch d of w that the manager sent before the restart
\* does not commit: the API server rejects it, or the request ends.
\* @env: kubernetes: the API server rejects an admission patch that the
\*       manager sent before its restart, or the request ends.
OrphanPatchEnds(w, d) ==
    /\ d \in orphan[w]
    /\ orphan' = [orphan EXCEPT ![w] = @ \ {d}]
    /\ UNCHANGED <<wlVars, jobVars, schedVars, seen, stale, hist, cqObj, cqMem, lqStop, cqStop,
                   restarts, boVars>>

\* The steps of the restart.
RestartStep ==
    \/ \E fresh \in BOOLEAN : Restart(fresh)
    \/ \E w \in Workloads : \E d \in orphan[w] : OrphanPatchCommits(w, d) \/ OrphanPatchEnds(w, d)

-----------------------------------------------------------------------------
(* Specification                                                           *)

\* All Workloads are finished or gone. See Lifecycle!Terminate.
Done == \A w \in Workloads : finished[w] \/ gone[w] \/ ~created[w]

\* @env: model: all Workloads are finished or gone, and TLC needs a step
\*       that stutters (see Lifecycle!Terminate).
Terminate == Done /\ UNCHANGED vars

\* The steps that complete an admission patch.
PatchDone(w) == PatchSucceeds(w) \/ PatchFails(w) \/ PatchCommitsWithError(w)

\* A check of w becomes Ready (a progress step of the check controller).
CheckReady(w) == \E c \in Checks : SetCheckState(w, c, "Ready")

\* The events that do not disrupt a Workload.
ProgressStep(w) ==
    \/ Pop(w) \/ Assume(w) \/ DropAccounted(w) \/ RejectNoFit(w) \/ RejectFailedChecks(w)
    \/ PatchSucceeds(w) \/ HandleEvent(w) \/ CheckReady(w) \/ AdmitAfterChecks(w) \/ StartJob(w) \/ PodStart(w)
    \/ SyncJobStatus(w) \/ JobComplete(w) \/ MarkFinished(w)
    \/ PodSucceeds(w) \/ UpdateReclaimable(w)

\* The events that disrupt a Workload, and their cleanup steps.
DisruptionStep(w) ==
    \/ PatchFails(w) \/ PatchCommitsWithError(w) \/ OlderPatchStep(w)
    \/ Preempt(w) \/ ObservePreemption(w)
    \/ Evict(w) \/ EvictInactive(w) \/ UnreserveOnQueueStop(w)
    \/ Deactivate(w) \/ Reactivate(w) \/ FailToStart(w)
    \/ StopJob(w) \/ PodStop(w) \/ PodGone(w) \/ ReleaseAfterEviction(w)
    \/ AssumeFails(w) \/ DeleteWorkload(w) \/ ReleaseDeleted(w)
    \/ TriggerDeactivation(w) \/ DeactivateByTarget(w) \/ WatchRelist(w)
    \/ TimeoutEvict(w) \/ RequeueStep(w)
    \/ \E c \in Checks, st \in CheckStates : SetCheckState(w, c, st)
    \/ EvictOnRetry(w) \/ ResetRetryChecks(w) \/ TargetOnReject(w)
    \/ DrainOnQueueStop(w)

\* The deletion of the ClusterQueue and its cleanup steps.
CQStep == DeleteCQ \/ ReconcileDeletedCQ \/ HandleCQDelete

\* The requeue triggers outside the Workloads. ProgressSpec does not have
\* them, so MCControllers.broken-no-requeue-trigger.cfg still shows that
\* Progress depends on the triggers of the Workload event handler.
QueueStep == RetryInadmissible

\* A user changes the stop policy of a LocalQueue or of the
\* ClusterQueue.
StopStep ==
    \E p \in StopPolicies : SetCQStop(p) \/ \E q \in LocalQueues : SetLQStop(q, p)

Next ==
    \/ \E w \in Workloads : ProgressStep(w) \/ DisruptionStep(w)
    \/ CQStep
    \/ QueueStep
    \/ StopStep
    \/ RestartStep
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
    /\ DTPossible => \A w \in Workloads : SF_vars(DeactivateByTarget(w))
    /\ TracksChecks =>
           \A w \in Workloads :
               /\ SF_vars(EvictOnRetry(w))
               /\ SF_vars(TargetOnReject(w))
    /\ TracksStop =>
           \A w \in Workloads :
               /\ SF_vars(DrainOnQueueStop(w))
               /\ SF_vars(UnreserveOnQueueStop(w))
    /\ CQDeletion =>
           /\ WF_vars(ReconcileDeletedCQ)
           /\ WF_vars(HandleCQDelete)
    /\ \A w \in Workloads : SF_vars(RequeueStep(w))
    /\ Reclaims => \A w \in Workloads : SF_vars(UpdateReclaimable(w))

\* Fairness: the controllers keep working, as in Lifecycle!CleanupFairness.
\* The steps that write the Workload get strong fairness: other writes to
\* the same Workload (for example, a user who changes spec.active again and
\* again) can disable them for a short time, and the controller retries.
\* The correct configurations do not check the liveness properties under
\* FairSpec: they give each property only the part of this fairness that
\* it needs, so that the liveness check is fast (see "Liveness checks with
\* less fairness" in MCControllers.tla).

CleanupFairness ==
    /\ \A w \in Workloads :
        /\ WF_vars(StopJob(w))
        /\ WF_vars(PodStop(w))
        /\ WF_vars(PodGone(w))
        /\ WF_vars(SyncJobStatus(w))
        /\ WF_vars(HandleEvent(w))
        /\ WF_vars(DropAccounted(w))
        /\ WF_vars(FinishCycle(w))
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
ContractEvictionCompletes       == Contract!EvictionCompletes
ContractJobCompletionFreesQuota == Contract!JobCompletionFreesQuota
ContractDeactivationFreesQuota  == Contract!DeactivationFreesQuota
ContractDeletionFreesQuota      == Contract!DeletionFreesQuota
ContractProgress                == Contract!Progress
ContractSliceChainSound         == Contract!SliceChainSound
ContractSafeRetirement          == Contract!SafeRetirement
ContractAdmittedOnlyWhenChecksReady == Contract!AdmittedOnlyWhenChecksReady
ContractEvictionResetsChecks    == Contract!EvictionResetsChecks
ContractRunOnlyWithinCharge     == Contract!RunOnlyWithinCharge

-----------------------------------------------------------------------------
(* Invariants of the controllers                                           *)

TypeOK ==
    /\ Contract!SlotVarsTypeOK
    /\ active       \in [Workloads -> BOOLEAN]
    /\ reserved     \in [Workloads -> BOOLEAN]
    /\ admission    \in [Workloads -> 0..MaxCount]
    /\ admitted     \in [Workloads -> BOOLEAN]
    /\ evicted      \in [Workloads -> BOOLEAN]
    /\ finished     \in [Workloads -> BOOLEAN]
    /\ deleting     \in [Workloads -> IF WorkloadDeletion THEN BOOLEAN ELSE {FALSE}]
    /\ gone         \in [Workloads -> IF WorkloadDeletion THEN BOOLEAN ELSE {FALSE}]
    /\ dt           \in [Workloads -> IF DTPossible THEN BOOLEAN ELSE {FALSE}]
    /\ checks       \in [Workloads -> [Checks -> CheckStates]]
    /\ reclaimable  \in [Workloads -> IF Reclaims THEN 0..MaxCount ELSE {0}]
    /\ succeeded    \in [Jobs -> IF Reclaims THEN 0..MaxCount ELSE {0}]
    /\ suspended    \in [Jobs -> BOOLEAN]
    /\ stopping     \in [Jobs -> IF StopWaitsForPods THEN BOOLEAN ELSE {FALSE}]
    /\ running      \in [Jobs -> 0..MaxCount]
    /\ jobDone      \in [Jobs -> BOOLEAN]
    /\ statusActive \in [Jobs -> 0..MaxCount]
    /\ terminating  \in [Jobs -> Nat]
    /\ queue        \in [Workloads -> QueueStates]
    /\ bulkMoved    \subseteq Hashes
    /\ cache        \in [Workloads -> CacheStates]
    /\ inflight     \in [Workloads -> BOOLEAN]
    /\ older        \in [Workloads -> SUBSET PatchCopyType]
    /\ copyDT       \in [Workloads -> IF DTPossible THEN BOOLEAN ELSE {FALSE}]
    /\ copyChecks   \in [Workloads -> [Checks -> CheckStates]]
    /\ copyCount    \in [Workloads -> 0..MaxCount]
    /\ preemptExpected \in [Workloads -> BOOLEAN]
    /\ seen         \in [Workloads -> CopyType]
    /\ stale        \in [Workloads -> BOOLEAN]
    /\ hist         \in [Workloads -> Seq(CopyType)]
    /\ \A w \in Workloads : Len(hist[w]) <= WatchHistory
    /\ cqObj        \in CQObjStates
    /\ cqMem        \in CQMemStates
    /\ lqStop       \in [LocalQueues -> IF TracksStop THEN StopPolicies ELSE {"None"}]
    /\ cqStop       \in IF TracksStop THEN StopPolicies ELSE {"None"}
    /\ restarts     \in 0..MaxRestarts
    /\ orphan       \in [Workloads -> SUBSET PatchCopyType]
    /\ bo           \in [Workloads -> BoStates]
    /\ rqCount      \in [Workloads -> Nat]

\* The scheduler never sees more used quota than the nominal quota.
\* Origin: upstream intent (the scheduler assumes a Workload only if it
\* fits).
SnapshotQuotaSafety == CacheUsage <= Quota

\* A first-pass TAS decision never charges more than the slots on the
\* hostname, including both synced and assumed entries.
\* Origin: upstream intent (a TAS placement fits the node's free capacity).
SnapshotTopologySafety == TASNodeCapacity = 0 \/ CacheUsage <= TASNodeCapacity

\* The cache charges every Workload that has a reservation in the API
\* server. With SnapshotQuotaSafety, this gives the contract QuotaSafety:
\* the scheduler cannot overcommit, although it does not read the API
\* server.
\* Origin: upstream intent (Scheduler.admit assumes the Workload in the
\* cache before it sends the patch).
CacheCoversReservations ==
    \A w \in Workloads : Charged(w) => cache[w] # "none"

\* The cache charges exactly the Workloads that have a reservation in the
\* API server, once the informer delivered all writes of a Workload and
\* no admission patch of it is in flight. Also right after a restart: the
\* scheduler starts only after the event handlers handled the initial
\* list (Restart).
\* Origin: upstream intent (PR #16630, "the first cycle sees every
\* ClusterQueue, Cohort, ResourceFlavor, Topology, and admitted Workload
\* that existed at startup", the comment of Scheduler.Start;
\* https://github.com/kubernetes-sigs/kueue/pull/16630 for
\* https://github.com/kubernetes-sigs/kueue/issues/16624).
CacheMatchesAPI ==
    \A w \in Workloads :
        Synced(w) /\ ~inflight[w] /\ older[w] = {} /\ orphan[w] = {} /\ cqMem # "none"
            => (cache[w] # "none" <=> Charged(w))

\* An admissible Workload that no write and no patch waits for is in the
\* queue: in the heap, in the inadmissible list, or popped in this cycle.
\* If the queue loses it, it never gets a reservation again. This does not
\* apply after the queue manager removed the ClusterQueue, or while the
\* LocalQueue is stopped (the queue manager removed the LocalQueue).
\* Origin: upstream intent (an admissible Workload stays in the queue,
\* workload.IsAdmissible and Manager.requeueWorkloadLocked).
QueueHoldsAdmissible ==
    \A w \in Workloads :
        Admissible(w) /\ Synced(w) /\ ~inflight[w] /\ cqMem # "none" /\ ~LQStopped(w)
            => queue[w] \in {"heap", "inadm", "nom"}

\* With the requeue backoff of WaitForPodsReady: Kueue does not reserve
\* quota for a Workload again before its backoff ends. While bo[w] is not
\* "none", w can only keep the reservation of the eviction that started
\* the backoff.
\* Origin: upstream intent (the API comment of backoffLimitCount in
\* apis/config/v1beta2/configuration_types.go: "During this time, the
\* workload is taken as an inadmissible and other workloads will have a
\* chance to be admitted").
BackoffBlocksReservation ==
    \A w \in Workloads : bo[w] # "none" => ~reserved[w] \/ evicted[w]

\* Kueue requeues a Workload after a PodsReady timeout at most
\* backoffLimitCount times. Then it deactivates the Workload, so the loop
\* of evictions and requeues ends. Only the deactivation (reconcileInactive)
\* sets the count to 0 again.
\* Origin: upstream intent (the API comment of backoffLimitCount: "Once
\* the number is reached, the workload is deactivated").
RequeueCountBounded == \A w \in Workloads : rqCount[w] <= BackoffLimit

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
\* https://github.com/kubernetes-sigs/kueue/tree/e79c27d20973ccf21853e6f220e5789a8e42dab4/keps/10076-quota-release-strategy
PodCapacitySafety == RunningPods + TerminatingPodsTotal <= Quota

-----------------------------------------------------------------------------
(* Inductive invariant                                                     *)

\* The facts about one Workload, as a record.
Local(w) ==
    [count |-> count[w], created |-> created[w], active |-> active[w],
     reserved |-> reserved[w],
     admission |-> admission[w], admitted |-> admitted[w],
     evicted |-> evicted[w], finished |-> finished[w],
     deleting |-> deleting[w], gone |-> gone[w], dt |-> dt[w],
     suspended |-> suspended[w], stopping |-> stopping[w], running |-> running[w],
     jobDone |-> jobDone[w], statusActive |-> statusActive[w],
     terminating |-> terminating[w],
     queue |-> queue[w], cache |-> cache[w], inflight |-> inflight[w],
     copyDT |-> copyDT[w], preemptExpected |-> preemptExpected[w],
     checks |-> checks[w], copyChecks |-> copyChecks[w],
     bo |-> bo[w], rqCount |-> rqCount[w],
     reclaimable |-> reclaimable[w], succeeded |-> succeeded[w],
     copyCount |-> copyCount[w],
     seen |-> seen[w], stale |-> stale[w]]

\* The object of a record r like Local(w), as Obj(w).
RecObj(r) ==
    [active |-> r.active, reserved |-> r.reserved, admitted |-> r.admitted,
     evicted |-> r.evicted, finished |-> r.finished, deleting |-> r.deleting,
     gone |-> r.gone, dt |-> r.dt, count |-> r.count,
     admission |-> r.admission, created |-> r.created, checks |-> r.checks,
     bo |-> r.bo, reclaimable |-> r.reclaimable]

\* The lemma "the cache charges every Workload whose informer copy has a
\* reservation" for one Workload. r is a record like Local(w). With the
\* other lemmas about seen, it gives "the cache charges every reserved
\* Workload" (CacheCoversReservations). It is a separate operator, so that
\* MCControllers.broken-inductive-lemma.cfg can remove it.
CacheLemma(r) ==
    CopyCharged(r.seen) => r.cache = "synced" \/ (CQDeletion /\ r.cache = "none")

\* The lemma "a suspended Job with running Pods belongs to an evicted or
\* deleted Workload" for one Workload (Lifecycle!DrainLemma). It is a
\* separate operator, so that
\* MCControllers.broken-inductive-stopping-lemma.cfg can remove it.
StoppingLemma(r) == r.suspended /\ r.running > 0 => r.evicted \/ r.deleting

\* The lemmas about the succeeded Pods of one Workload (Lifecycle!
\* ReclaimLemma), and about the count of the copy of the scheduler: it is
\* the requested count of an older copy, and the reclaimable count only
\* grows. An assumed Workload with a reservation has the count of the
\* copy (the patch committed). r is a record like Local(w). It is a
\* separate operator, so that MCControllers.broken-inductive-reclaim-lemma.cfg
\* can remove it.
ReclaimLemma(r) ==
    Reclaims =>
        /\ r.reclaimable <= r.succeeded
        /\ r.running + r.succeeded <= r.count
        /\ r.succeeded < r.count
        /\ r.copyCount \in ReqCount(r)..r.count
        /\ r.cache = "assumed" /\ r.reserved => r.admission = r.copyCount

\* The other lemmas about one Workload. r is a record like Local(w).
LocalLemmas(r) ==
    LET charged == CopyCharged(r)
        pending == CopyPending(r)
    IN
    \* The contract lemmas (Lifecycle!IndInv, for one Workload). The lemma
    \* "jobDone => running = 0" of Lifecycle follows from the two lemmas
    \* about status.active below, because the inductive configurations set
    \* JobStatusLag to FALSE. StoppingLemma is a separate operator.
    /\ r.admitted => r.reserved
    /\ r.reserved <=> r.admission # 0
    /\ r.reserved => r.admission \in ReqCount(r)..r.count
    /\ ~r.admitted /\ ~r.finished =>
           /\ r.running = 0
           /\ r.suspended \/ r.jobDone
           /\ r.jobDone => r.deleting
    /\ r.running > 0 => charged /\ r.running <= r.admission
    /\ ~r.suspended /\ ~r.jobDone => charged /\ (r.admitted \/ r.evicted)
    \* status.active and the terminating Pods.
    /\ JobStatusLag \/ r.statusActive = r.running
    /\ r.jobDone => r.statusActive = 0
    /\ TerminatingPods \/ r.terminating = 0
    \* The stop of the Job (StopJob). Without the status lag, write 3
    \* succeeds only with no running Pods, and no Pod starts after it. Only
    \* the stop of an admitted Workload with running Pods leaves the
    \* annotation, after an eviction or a deletion. Kueue releases the
    \* quota only after write 3.
    /\ StopWaitsForPods \/ ~r.stopping
    /\ r.stopping => r.suspended
    /\ r.stopping /\ ~r.jobDone => r.admitted /\ (r.evicted \/ r.deleting)
    /\ StopWaitsForPods /\ ~JobStatusLag /\ r.suspended /\ ~r.stopping => r.running = 0
    \* The deletion and DeactivationTarget.
    /\ WorkloadDeletion \/ (~r.deleting /\ ~r.gone)
    /\ r.gone => r.deleting /\ pending
    /\ DTPossible \/ (~r.dt /\ ~r.copyDT)
    \* The scheduler, the cache and the queue.
    /\ r.inflight => (r.cache = "assumed" \/ r.gone) /\ pending
    /\ ~r.inflight /\ r.queue # "nom" => ~r.copyDT
    /\ r.queue = "nom" => pending /\ r.cache = "none" /\ ~r.inflight
    /\ r.cache = "assumed" => r.inflight \/ r.reserved
    /\ r.queue = "out" => r.inflight \/ r.reserved
    \* The bulk move of a NoFit (QueueAfterNoFit) also moves a Workload of
    \* the heap with a patch in flight to the inadmissible list.
    /\ r.queue \in {"heap", "inadm"} => pending \/ (charged /\ r.cache # "none")
    \* The preemptor.
    /\ r.preemptExpected => r.evicted
    /\ ReclaimLemma(r)

\* The lemmas about the requeue of one Workload (bo). r is a record like
\* Local(w). Only a strict eviction sets bo to a value other than "none"
\* (Evict, EvictOnRetry, DrainOnQueueStop, TimeoutEvict, EvictInactive).
\* The event handler handled the copy before the write, so the Workload
\* is not in the queue and has no patch in flight. The queue then keeps
\* the Workload in the inadmissible list until Requeued=True: no move
\* takes a copy with Requeued=False back to the heap (Parked). Only the
\* admission patch sets Evicted=False. It is a separate operator, so that
\* MCControllers.broken-inductive-backoff-lemma.cfg can remove it. It does
\* not read seen, so ObjInv has it.
BackoffLemma(r) ==
    /\ TracksBackoff \/ r.rqCount = 0
    /\ r.rqCount <= BackoffLimit
    /\ r.bo = "wait" => r.rqCount > 0
    /\ r.bo # "none" => r.evicted
    /\ r.queue \in {"heap", "nom", "out"} \/ r.cache = "assumed" \/ r.inflight => r.bo = "none"

\* One strict write of bo, or no write: the eviction ("none" to "wait",
\* "off", "lq" or "cq"), the clear of requeueAt or the eviction of an
\* inactive Workload (to "off"), and the writes of Requeued=True or the
\* release for a stopped queue (to "none").
BackoffStep(a, b) ==
    \/ a = b
    \/ a = "none" /\ b \in {"wait", "off", "lq", "cq"}
    \/ a \in {"wait", "lq", "cq"} /\ b = "off"
    \/ a \in {"off", "lq", "cq"} /\ b = "none"

\* The lemmas about bo in the informer copy. Only strict writes and the
\* eviction of the preemptor change bo. The preemptor evicts only a copy
\* that is not evicted, so a copy with bo "none", and it sets "none" or
\* keeps "wait". So the copy is at most one strict write behind the
\* object. The queue holds the copy, so a Workload with Requeued=False in
\* the inadmissible list has a copy with Requeued=False. An eviction
\* that sets Requeued=False starts from a reserved copy. The queue moves
\* a parked copy to the heap only after it observes Requeued=True.
BackoffCopyLemma(r) ==
    /\ BackoffStep(r.seen.bo, r.bo)
    /\ r.seen.bo = "none" /\ r.bo # "none" => r.seen.reserved
    /\ r.seen.bo # "none" => r.seen.evicted
    /\ r.queue = "inadm" /\ r.bo # "none" => Parked(r.seen)
    /\ r.queue = "heap" => ~Parked(r.seen)

\* The lemmas about the informer copy seen of one Workload. r is a record
\* like Local(w). seen is the object that the event handler last handled.
\* After it come at most one strict write (it needs ~stale) and any number
\* of user writes and loose writes.
CopyLemmas(r) ==
    LET admissible == r.active /\ CopyPending(r) /\ ~r.deleting
    IN
    /\ ~r.stale => r.seen = RecObj(r)
    \* Without an elastic Job, count and created never change.
    /\ r.seen.count = r.count /\ r.seen.created
    /\ r.seen.reserved => r.seen.admission \in ReqCount(r.seen)..r.count
    /\ ~r.seen.reserved => r.seen.admission = 0
    /\ r.seen.reclaimable <= r.reclaimable
    /\ Reclaims => r.copyCount \in ReqCount(r.seen)..r.count
    /\ r.seen.gone => r.gone
    /\ r.seen.deleting => r.deleting
    /\ r.seen.finished => /\ r.finished /\ r.cache = "none" /\ ~r.inflight
                          /\ r.reserved = r.seen.reserved
                          /\ r.admitted = r.seen.admitted
                          /\ r.evicted = r.seen.evicted
    \* A pending copy: only the admission patch reserves quota, and only
    \* the strict eviction of an inactive Workload sets Evicted.
    /\ CopyPending(r.seen) =>
           /\ ~r.finished
           /\ r.reserved <=> r.cache = "assumed" /\ ~r.inflight
           /\ r.reserved => ~r.evicted /\ (r.admitted <=> Contract!ReserveAdmitsWith(r.checks))
           /\ ~r.reserved /\ r.evicted # r.seen.evicted =>
                  r.evicted /\ ~r.seen.active
    \* A copy with a reservation: the cache charges it. Only a strict write
    \* (the release after an eviction, or the release of a Workload that is
    \* not admitted when its queue stops) or the removal of the finalizer
    \* removes the reservation.
    /\ CopyCharged(r.seen) =>
           /\ ~r.inflight
           /\ r.seen.evicted => r.evicted
           /\ r.reserved => (r.seen.admitted => r.admitted)
           /\ ~r.reserved =>
                  (~r.finished /\ (r.seen.evicted \/ ~r.seen.admitted)) \/ r.gone
           /\ r.finished => /\ r.reserved /\ r.evicted = r.seen.evicted
                            /\ r.admitted = r.seen.admitted
    \* The scheduler and the queue read seen.
    /\ r.cache = "assumed" => CopyPending(r.seen)
    /\ r.cache = "synced" => CopyCharged(r.seen)
    /\ r.queue = "out" /\ ~r.inflight => CopyPending(r.seen)
    /\ r.queue \in {"heap", "inadm"} => CopyAdmissible(r.seen)
    \* With CQDeletion or the stop policies, QueueHoldsAdmissible in IndInv
    \* takes this place.
    /\ admissible /\ ~r.stale /\ ~r.inflight =>
           CQDeletion \/ TracksStop \/ r.queue \in {"heap", "inadm", "nom"}

\* The lemma about the check states in the copy of the scheduler: only a
\* popped Workload or a patch in flight has a copy. It is a separate
\* operator, so that MCControllers.tla can add the check states to the
\* records after it filters them with ObjInv.
ChecksLemma(r) == ~r.inflight /\ r.queue # "nom" => r.copyChecks = PendingChecks

\* All lemmas about one Workload.
\* ObjInv(r) does not read seen, stale and the check states, so that MCControllers.tla can
\* filter the records before it adds the copy.
ObjInv(r)   == LocalLemmas(r) /\ StoppingLemma(r) /\ BackoffLemma(r)
LocalInv(r) == ObjInv(r) /\ ChecksLemma(r) /\ CopyLemmas(r) /\ CacheLemma(r) /\ BackoffCopyLemma(r)

\* The Workloads that keep a hash in the bulk-move map: a Workload with no
\* cache entry that is in the inadmissible list or deleted. A NoFit adds
\* the hash of such a Workload: the scheduler did not assume it. Such a
\* Workload leaves the list only with a move back to the heap, which
\* clears the map, or with the event of its deletion (then it is deleted,
\* and its removal moves the list back). It gets no cache entry, because
\* the scheduler pops only from the heap. Without an elastic Job, the
\* count of a copy never changes, so its hash stays. A Workload with a
\* patch in flight can also go to the list (the bulk move of a NoFit),
\* but the event of its reservation takes it out of the list without a
\* move, so it does not keep the hash. Before 2026-12-24, the lemma also
\* accepted the hash of any Workload with a cache entry: the inductive
\* start states were 1.8 times more (docs/check-performance.md, step 8).
\* A holder has a copy with Requeued not False: the scheduler popped it
\* from the heap, so it had Requeued not False (BackoffLemma), and only
\* the eviction of a reserved Workload sets Requeued=False. A Workload with
\* Requeued=False leaves the list without a move, when Requeued becomes
\* True (QueueAfterEvent), so it must not keep a hash.
BulkHolders ==
    {v \in Workloads : (queue[v] = "inadm" \/ deleting[v]) /\ cache[v] = "none"
                       /\ ~Parked(seen[v])}

\* Each hash in the bulk-move map is the hash of a Workload of
\* BulkHolders: every other step that takes the last such Workload out of
\* this set also moves the inadmissible Workloads back to the heap, which
\* clears the map.
\* With the stop policies, the stop of the LocalQueue removes its
\* Workloads from the ClusterQueue, but keeps their hashes in the map
\* (DeleteFromLocalQueue), so the lemma does not apply.
\* With ReclaimablePods, the hash of a Workload changes when the
\* reclaimable count grows. The event handler then moves the Workload
\* from the inadmissible list to the heap (admissibilityStatusChanged),
\* and the map keeps its old hash: only the bulk move clears the map
\* (queueInadmissibleWorkloads). So the map can also hold any hash of a
\* Workload that is not a slot (StaleHashes).
StaleHashes == IF Reclaims THEN {<<n, NoSlice>> : n \in 1..MaxCount} ELSE {}

BulkLemma ==
    TracksStop \/ bulkMoved \subseteq {Hash(seen[v], v) : v \in BulkHolders} \cup StaleHashes

\* At most one admission patch of each Workload is in flight: the
\* scheduler pops w again only after the event or the patch result
\* removed the assumed entry. MCControllers.broken-two-patches.cfg keeps
\* the code behavior of finding 6 (the deactivation removes the assumed
\* entry), and this rule must fail.
\* Origin: observed behavior (dropIfAlreadyAccounted is the only guard of
\* the pop, and the cache keeps the assumed entry until the patch result
\* in the correct configurations).
AtMostOnePatchInFlight == \A w \in Workloads : older[w] = {}

\* The lemmas about all Workloads and about the ClusterQueue.
IndInvGlobal ==
    \* The inductive check of this spec has no elastic Job (ElasticJob has
    \* its own). Then the new variables of the slots have one value.
    /\ \A w \in Workloads :
           /\ created[w] /\ replFor[w] = NoSlice /\ parallelism[w] = count[w]
           /\ ~Reclaims => copyCount[w] = count[w]
    /\ AtMostOnePatchInFlight
    /\ SnapshotQuotaSafety
    /\ SnapshotTopologySafety
    /\ Contract!QuotaSafety
    /\ QueueHoldsAdmissible
    /\ CQDeletion \/ (cqObj = "live" /\ cqMem = "active")
    /\ cqMem = "none" => cqObj = "gone" /\ \A w \in Workloads : cache[w] = "none"
    /\ cqMem = "terminating" => cqObj # "live"
    /\ cqObj = "gone" => cqMem # "active"
    \* The queue manager has no Workload of a stopped LocalQueue.
    /\ \A v \in Workloads : LQStopped(v) => queue[v] \notin {"heap", "inadm"}
    /\ NoReservationInDeletedCQ
    /\ \A v, u \in Workloads : queue[v] = "nom" /\ queue[u] = "nom" => v = u
    \* Pop checks the quota in the snapshot. Until Assume, no step adds
    \* usage to the cache. Assume adds the count of the copy.
    /\ \A v \in Workloads :
           queue[v] = "nom" => CacheUsage - ReplacedCredit(v) + copyCount[v] <= Quota
    /\ BulkLemma
    \* The informer keeps older objects only while the copy is stale.
    /\ \A v \in Workloads : hist[v] # <<>> => stale[v]
    \* No admission patch of a manager before a restart is in flight: the
    \* correct configurations end them at the restart (OrphanPatchesStay,
    \* open finding 21).
    /\ \A v \in Workloads : orphan[v] = {}
    /\ BackoffBlocksReservation
    /\ RequeueCountBounded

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
CacheReleasesQuotaFor(w) ==
    (cache[w] # "none" /\ ~Charged(w) /\ ~inflight[w])
        ~> (cache[w] = "none" \/ Charged(w))
CacheReleasesQuota == \A w \in Workloads : CacheReleasesQuotaFor(w)

\* The scheduler keeps popping the heap: a Workload in the heap does not
\* wait there for good. FairSpec does not have this, because the other
\* liveness properties do not need it.
\* @code: pkg/scheduler.Scheduler.Start
\* Note: Start runs Scheduler.schedule again and again
\*       (wait.UntilWithBackoff).
SchedulerFairness ==
    \A w \in Workloads :
        WF_vars(Pop(w) \/ Assume(w) \/ AssumeFails(w) \/ RejectNoFit(w) \/ RejectFailedChecks(w))

\* A Workload in the inadmissible list does not wait there for good while
\* the free quota in the cache covers it: an event moves it back to the
\* heap, or the quota becomes used again. A ClusterQueue that is not
\* active or that is stopped pops no Workload, so this does not apply
\* then. A Workload with DeactivationTarget waits for deactivation.
\* The deadlock check does not see
\* such a wait (see the header), and QueueHoldsAdmissible accepts the
\* inadmissible list as a place in the queue.
\* Origin: upstream intent (BestEffortFIFO retries an inadmissible Workload
\* when the quota that blocked it becomes free:
\* QueueAssociatedInadmissibleWorkloadsAfter, pkg/cache/queue/manager.go).
InadmissibleRetried ==
    \A w \in Workloads :
        (queue[w] = "inadm" /\ FitsSnapshot(w) /\ ~dt[w])
            ~> (queue[w] # "inadm" \/ ~FitsSnapshot(w) \/ dt[w]
                \/ cqMem # "active" \/ cqStop # "None")

\* A Workload waits in the inadmissible list after the release of an
\* eviction that is not a preemption, until Requeued=True (Parked). It
\* leaves the list after the Workload reconciler clears requeueAt and
\* sets Requeued=True (RequeueStep, strict writes), and the event handler
\* handles the write. A user can make the copy stale again and again, so
\* the writes need SF_. One SF_ of the disjunction is enough: each step of
\* it moves bo of w closer to "none".
RequeueFairness ==
    \A w \in Workloads :
        /\ WF_vars(HandleEvent(w))
        /\ SF_vars(RequeueStep(w))

\* With the tracked check states, a Workload can wait in the inadmissible
\* list because of a Retry or a Rejected check (RejectFailedChecks). It
\* leaves the list only after the Workload reconciler resets the Retry
\* check (ResetRetryChecks), or deactivates the Workload for a Rejected
\* check (TargetOnReject, DeactivateByTarget), and the event handler
\* handles the write.
ChecksRequeueFairness ==
    /\ RequeueFairness
    /\ \A w \in Workloads :
           /\ SF_vars(ResetRetryChecks(w))
           /\ SF_vars(TargetOnReject(w))
           /\ SF_vars(DeactivateByTarget(w))

\* An assumption about the user: spec.active of each Workload eventually
\* stays the same. The user step Deactivate is the same transition as
\* DeactivateByTarget. Without this assumption, a user who reactivates a
\* Workload with DeactivationTarget again and again, before the informer
\* delivers the inactive object, keeps it in the inadmissible list, and
\* the fairness of DeactivateByTarget holds
\* (MCControllers.check-states-two.cfg).
ActiveSettles == \A w \in Workloads : <>[]active[w] \/ <>[]~active[w]

\* InadmissibleRetried under SchedulerFairness and ChecksRequeueFairness,
\* for a user who eventually stops changing spec.active (ActiveSettles).
\* The configurations with the tracked check states check it.
InadmissibleRetriedIfChecksFair ==
    SchedulerFairness /\ ChecksRequeueFairness /\ ActiveSettles => InadmissibleRetried

\* With the stop policies: the Workload reconciler evicts an admitted
\* Workload while its LocalQueue or its ClusterQueue has the stop policy
\* HoldAndDrain, unless the Workload finishes, is deactivated, or the
\* policy changes first.
\* Origin: upstream intent (KEP-1283 "Kueue stop policy": HoldAndDrain
\* evicts the admitted Workloads; the API comment of StopPolicy in
\* apis/kueue/v1beta2/clusterqueue_types.go).
DrainEvictsFor(w) ==
    (admitted[w] /\ ~evicted[w] /\ ~finished[w] /\ DrainPolicySet(w))
        ~> (evicted[w] \/ ~admitted[w] \/ finished[w] \/ ~active[w] \/ dt[w] \/ ~DrainPolicySet(w))

\* With the stop policies: the Workload reconciler removes the reservation
\* of a Workload that is not admitted while its LocalQueue or its
\* ClusterQueue is stopped, unless the Workload gets admitted or
\* finishes, or the queue starts again first.
\* Origin: upstream intent (KEP-1283 "Kueue stop policy": a stopped queue
\* releases the quota of the Workloads that are not admitted;
\* WorkloadReconciler.reconcileOnLocalQueueActiveState and
\* reconcileOnClusterQueueActiveState).
StopReleasesFor(w) ==
    (reserved[w] /\ ~admitted[w] /\ ~finished[w] /\ QueueStopped(w))
        ~> (~reserved[w] \/ admitted[w] \/ finished[w] \/ ~QueueStopped(w))

\* With the requeue backoff: the backoff of an active Workload without a
\* reservation ends, unless the Workload is deactivated, finishes or is
\* deleted first. Else the Workload waits in the inadmissible list for
\* good.
\* Origin: upstream intent (the API comment of backoffLimitCount: the
\* backoff duration is about "b*2^(n-1)+Rand"; after it, Kueue requeues
\* the Workload).
BackoffEndsFor(w) ==
    (bo[w] # "none" /\ active[w] /\ ~reserved[w])
        ~> (bo[w] = "none" \/ ~active[w] \/ finished[w] \/ deleting[w] \/ dt[w])

\* InadmissibleRetried under SchedulerFairness and RequeueFairness. The
\* correct configurations check it under Spec: it needs no other fairness
\* of CleanupFairness. CleanupFairness implies RequeueFairness, so it also
\* holds under FairSpec /\ SchedulerFairness.
InadmissibleRetriedIfSchedulerFair ==
    SchedulerFairness /\ RequeueFairness => InadmissibleRetried

=============================================================================
