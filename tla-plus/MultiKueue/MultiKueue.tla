------------------------------ MODULE MultiKueue ------------------------------
(***************************************************************************)
(* MultiKueue: level 3 of the model.                                       *)
(*                                                                         *)
(* A manager cluster runs Kueue with a MultiKueue AdmissionCheck on its    *)
(* ClusterQueue. The worker clusters run their own Kueue. A user creates a *)
(* Job on the manager. The manager scheduler reserves quota for its        *)
(* Workload (Reserve). The MultiKueue Workload controller (wlReconciler)   *)
(* nominates worker clusters (status.nominatedClusterNames) and creates a  *)
(* copy of the Workload on each nominated worker (MKCreateRemoteWl). The   *)
(* Kueue of each worker admits its copy in its own quota (WorkerReserve).  *)
(* The manager takes the remote Workload with the earliest Admitted        *)
(* condition (bestMatchByCondition), deletes the copies on the other       *)
(* workers, creates the Job on that worker (SyncJob, MKCreateRemoteJob)    *)
(* and sets the check Ready with status.clusterName (MKMarkReady). Then    *)
(* the manager Workload is Admitted, and the job reconciler unsuspends the *)
(* manager Job. No Pod runs on the manager: the manager Job has            *)
(* spec.managedBy kueue.x-k8s.io/multikueue. The Pods run on the worker.   *)
(* SyncJob copies the status of the remote Job to the manager Job          *)
(* (MKCopyStatus). When the remote Workload finishes, the manager Workload *)
(* finishes, and the manager deletes the remote objects.                   *)
(*                                                                         *)
(* Disruptions: an eviction on the manager (any reason) makes the manager  *)
(* set a DeactivationTarget on the remote Workload (MKSetDT); the worker   *)
(* drains the remote Job. An eviction on a worker (preemption there) makes *)
(* the manager set the check to Retry (MKSetRetry), and the manager        *)
(* Workload reconciler evicts the manager Workload (EvictForRetry). A      *)
(* worker can lose its connection (Disconnect): the manager does not read  *)
(* or write it until the connection comes back (Reconnect).                *)
(*                                                                         *)
(* Level of detail: as Lifecycle, each action is one write of one          *)
(* component, and each component reads the current state. The guards of    *)
(* the wlReconciler steps follow the order of reconcileGroup: a step is    *)
(* enabled only when no earlier branch of the reconcile applies (Br2 to    *)
(* NominationPhase below). The Kueue of a worker is abstract: one          *)
(* ClusterQueue without AdmissionChecks, so it sets Admitted with the      *)
(* reservation.                                                            *)
(*                                                                         *)
(* The contract: the manager Workloads are the Workloads of Lifecycle, and *)
(* the manager Jobs are its Jobs. The running Pods of the contract are     *)
(* status.active of the manager Job: the copy of the remote Job. The real  *)
(* Pods on the workers (rpods, orphans) are facts of this spec only. The   *)
(* contract has AdmissionChecks: the MultiKueue check.                     *)
(*                                                                         *)
(* Open findings. The correct configurations turn each one off with an     *)
(* override from MCMultiKueue.tla. The reports are drafts in findings/.    *)
(*   MK1. ManagerJobInactive: the manager job reconciler releases the      *)
(*        quota of an evicted Workload when the manager Job is suspended   *)
(*        and its status.active is 0. It does not know the state of the   *)
(*        remote Job: status.active is a late copy (SyncJob does not copy  *)
(*        it while the manager Job is suspended and the remote Job runs),  *)
(*        and a remote Job that did not start yet can start after the      *)
(*        release. The remote Job runs until the controller deletes the    *)
(*        remote objects (branch 2). No override: a fix needs a design     *)
(*        change, so only the finding configuration checks                *)
(*        RemoteRunsOnlyWhileCharged.                                      *)
(*   MK2. CompleteCopyAllowed (contract gap): the remote Job can complete  *)
(*        before SyncJob copies a running Pod to the manager Job. Then     *)
(*        SyncJob copies the terminal condition while status.active of the *)
(*        manager Job is 0. Lifecycle!JobComplete needs running > 0.       *)
(*        Override: CompleteCopyAfterRun.                                  *)
(*   MK3. SyncedActive (contract gap): while the manager Job and the       *)
(*        remote Job are both suspended, SyncJob copies status.active of   *)
(*        the remote Job. The worker can start the remote Job before the   *)
(*        manager Workload is admitted. If the worker then evicts its      *)
(*        copy, the stopped remote Job still has a running Pod, and the    *)
(*        copy raises status.active of the suspended manager Job.          *)
(*        Lifecycle!PodStart needs a Job that is not suspended. Override:  *)
(*        SyncedActiveNoRise.                                              *)
(*   MK4. RemoteJobGone: the manager deletes the remote Job with           *)
(*        background propagation, and then at once the remote Workload.    *)
(*        The worker frees the quota while the Pods of the deleted Job     *)
(*        still run, and SyncJob can create a new remote Job next to them. *)
(*        Override: RemoteJobGoneAfterPods.                                *)
(*   MK5. RemoteFinishMatches: reconcileRemoteFinished finishes the        *)
(*        manager Workload for any finished remote Workload. After MK1,    *)
(*        the remote Job of an earlier dispatch can run and finish. If     *)
(*        branch 2 deleted the remote Job but not yet the remote Workload  *)
(*        (two API calls), and the manager Workload gets a new             *)
(*        reservation, branch 3 creates a new remote Job (SyncJob) and     *)
(*        finishes the manager Workload, while the manager Job never       *)
(*        completes. Override: RemoteFinishWithDoneJob.                    *)
(*   MK6. RemoteJobCreateForDone: SyncJob creates a remote Job when none   *)
(*        exists, also from a manager Job that is done. After branch 5     *)
(*        deleted the done remote Job (a user deactivates and activates    *)
(*        the manager Workload), branch 6b creates a new remote Job, and   *)
(*        the Job runs again. Override: NoCreateForDoneJob.                *)
(*   MK7. RemoteJobCreateForEvicted: for an evicted manager Workload,      *)
(*        branch 4 calls SyncJob on the evicted remote Workload with the   *)
(*        earliest Evicted condition. SyncJob creates a remote Job there,  *)
(*        also on a worker that the manager never chose. When the workers  *)
(*        admit their copies again, two workers can run the Job. Override: *)
(*        NoCreateForEvicted.                                              *)
(* The finding configurations are listed in hack/check-findings.sh.        *)
(*                                                                         *)
(* Known behavior, not a finding: a lost worker (Disconnect) keeps its     *)
(* Pods running. After workerLostTimeout the manager evicts the Workload   *)
(* (reconcileAdmittingRemoteLost), releases its quota and can dispatch it  *)
(* to another worker. The configurations with Disconnects therefore do not *)
(* check AtMostOneWorkerRuns and DoneJobNotRerun;                          *)
(* MCMultiKueue.witness-lost-worker.cfg shows the scenario.                *)
(*                                                                         *)
(* Model limits (each one removes behaviors):                              *)
(*   1. One manager ClusterQueue, one ResourceFlavor, one resource, no     *)
(*      Cohort. Each worker has one ClusterQueue with WorkerQuota, without *)
(*      AdmissionChecks, and runs only the copies of the manager           *)
(*      Workloads. The MultiKueueConfig and the MultiKueueClusters do not  *)
(*      change: no removeObjectsOnPreviousClusters, no garbage collector   *)
(*      of the remote objects (it deletes them only for a deleted manager  *)
(*      Workload).                                                         *)
(*   2. Count 1 (MaxCount = 1 in the configurations). SyncJob copies       *)
(*      status.active as a number; the contract changes running by one     *)
(*      Pod in each step.                                                  *)
(*   3. No preemption policy on the workers and no preemption gates: a     *)
(*      remote Workload with a reservation can be evicted at any time      *)
(*      (WorkerEvict). MultiKueueOrchestratedPreemption (Beta, on) gates   *)
(*      only the preemption on the workers, so it does not change a        *)
(*      reservation in free quota.                                         *)
(*   4. Of the spec of a Workload, only spec.active changes, so the        *)
(*      out-of-sync check (isRemoteSpecOutOfSync) examines only it. A      *)
(*      remote Workload finishes only after its Job completes, so the sync *)
(*      failure reasons OutOfSync and OwnerNotFound are not modeled.       *)
(*      bestMatchByCondition picks the remote Workload with the earliest   *)
(*      Finished condition; here any finished remote Workload (at most one *)
(*      remote Job runs at a time in the configurations without           *)
(*      Disconnects).                                                      *)
(*   5. No Workload deletion, no FailToStart, no queue stop, no            *)
(*      WaitForPodsReady, no elastic Job, no Job with several Workloads,   *)
(*      no Rejected check. No informer lag on the manager (Controllers     *)
(*      has it).                                                           *)
(*   6. Time is not modeled: workerLostTimeout, the round timeout of the   *)
(*      incremental dispatcher and the requeue delays can end at any time. *)
(*   7. The incremental dispatcher uses stepSize 1 and the order of        *)
(*      WorkerOrder (MultiKueueIncrementalDispatcherRespectConfigOrder,    *)
(*      Beta, on).                                                         *)
(*   8. A remote Job is created suspended: the Kueue Job webhook of the    *)
(*      worker suspends a Job with a queue name (ApplyDefaultForSuspend).  *)
(*      The worker job reconciler adopts the remote Workload in its first  *)
(*      reconcile of the remote Job.                                       *)
(*   9. The Pods of a deleted remote Job (orphans) keep running until the  *)
(*      garbage collector of the worker deletes them (PodGC). Terminating  *)
(*      Pods are not counted, as in Lifecycle.                             *)
(*                                                                         *)
(* Deadlock check: in Spec, Deactivate or Reactivate is always enabled, as *)
(* in Lifecycle. ProgressSpec has no user steps and no disruptions, so     *)
(* MCMultiKueue.progress.cfg checks for a deadlock.                        *)
(*                                                                         *)
(* Kueue ref: kubernetes-sigs/kueue                                        *)
(*   e79c27d20973ccf21853e6f220e5789a8e42dab4 (main, 2026-12-23).          *)
(* Feature gates: the defaults of that ref. MultiKueue is Beta and on.     *)
(* Wiki (background; the code is the truth):                               *)
(*   https://github.com/reruno/kueue-llm-wiki/blob/main/wiki/multikueue.md *)
(***************************************************************************)
\* The Kueue code below writes a fact of this spec, and the spec has no
\* step for it on purpose.
\* @not-modeled: pkg/controller/admissionchecks/multikueue.wlReconciler.removeObjectsOnPreviousClusters:
\*       the MultiKueueConfig does not change (model limit 1).
\* @not-modeled: pkg/controller/admissionchecks/multikueue.remoteClient.runGC:
\*       the manager Workloads are never deleted (model limits 1 and 5).
\* @not-modeled: pkg/controller/admissionchecks/multikueue.wlReconciler.openNextPreemptionGate:
\*       no preemption gates (model limit 3).
\* @not-modeled: pkg/controller/admissionchecks/multikueue.wlReconciler.syncReplacedSliceTerminalStatus:
\*       no elastic Job (model limit 5).
\* @not-modeled: pkg/controller/admissionchecks/multikueue.wlReconciler.syncQuotaReservationFailures:
\*       it writes only the message of the check.

EXTENDS Naturals, FiniteSets, Sequences, KueueUtils

CONSTANTS
    Workloads,   \* The manager Workloads. Each one belongs to its own
                 \* batch/v1 Job.
    WorkerOrder, \* The worker clusters: spec.clusters of the
                 \* MultiKueueConfig, in their order. A .cfg file sets it
                 \* with an override, because a .cfg file has no tuples.
    Quota,       \* The nominal quota of the manager ClusterQueue, in Pods.
    WorkerQuota, \* The nominal quota of the ClusterQueue of each worker.
    MaxCount,    \* The largest Pod count of one Workload.
    Incremental, \* TRUE: multiKueue.dispatcherName is the incremental
                 \* dispatcher. FALSE: the AllAtOnce dispatcher (the
                 \* default).
    Disconnects  \* TRUE if a worker can lose its connection.

ASSUME
    /\ Workloads # {}
    /\ Len(WorkerOrder) > 0
    /\ \A i, k \in DOMAIN WorkerOrder : i # k => WorkerOrder[i] # WorkerOrder[k]
    /\ Quota \in Nat \ {0}
    /\ WorkerQuota \in Nat \ {0}
    /\ MaxCount \in 1..Min(Quota, WorkerQuota)
    /\ Incremental \in BOOLEAN
    /\ Disconnects \in BOOLEAN

-----------------------------------------------------------------------------
(* Workers                                                                 *)

\* The worker clusters.
Workers == {WorkerOrder[i] : i \in DOMAIN WorkerOrder}

\* The value for "no worker" (status.clusterName is nil).
None == "none"

\* The states of the MultiKueue AdmissionCheck of a manager Workload.
CheckStates == {"Pending", "Ready", "Retry"}

\* spec.active and the DeactivationTarget condition of a remote Workload:
\* "Active", "Target" (the manager set the condition, spec.active is still
\* true), "Inactive" (spec.active is false).
ActiveStates == {"Active", "Target", "Inactive"}

\* The states of a remote Job: "None" (no object), "Suspended",
\* "Running" (spec.suspend is false), "Done" (a terminal condition).
JobStates == {"None", "Suspended", "Running", "Done"}

\* x is an element of the sequence s.
InSeq(s, x) == \E i \in DOMAIN s : s[i] = x

\* s without x.
Remove(s, x) == SelectSeq(s, LAMBDA y : y # x)

\* s with x at the end, if x is not in s.
AppendNew(s, x) == IF InSeq(s, x) THEN s ELSE Append(s, x)

VARIABLES
    \* The manager Workload. The names are the names of Lifecycle.
    \* @writes: api kueue.x-k8s.io/Workload
    count,      \* count[w]: spec.podSets[0].count.
    active,     \* active[w]: spec.active.
    reserved,   \* reserved[w]: QuotaReserved=True on the manager.
    admission,  \* admission[w]: the Pod count in status.admission; 0 if
                \* unset.
    admitted,   \* admitted[w]: Admitted=True.
    evicted,    \* evicted[w]: Evicted=True.
    finished,   \* finished[w]: Finished=True.
    check,      \* check[w]: the state of the MultiKueue AdmissionCheck.
    cluster,    \* cluster[w]: status.clusterName, or None.
    nominated,  \* nominated[w]: status.nominatedClusterNames.
    \* The manager Job. It has spec.managedBy kueue.x-k8s.io/multikueue,
    \* so no Job controller runs its Pods: Kueue copies its status.
    \* @writes: api batch/Job
    suspended,  \* suspended[w]: the manager Job is stopped
                \* (Job.IsSuspended).
    running,    \* running[w]: status.active of the manager Job.
    jobDone,    \* jobDone[w]: the manager Job has a terminal condition.
    \* The remote Workload of w on the worker c (the copy), and the
    \* condition order that bestMatchByCondition reads.
    \* @writes: api kueue.x-k8s.io/Workload
    rexists,    \* rexists[w, c]: the remote Workload exists.
    rres,       \* rres[w, c]: QuotaReserved=True and Admitted=True on c.
    rev,        \* rev[w, c]: Evicted=True on c.
    rfin,       \* rfin[w, c]: Finished=True on c.
    ract,       \* ract[w, c]: spec.active and DeactivationTarget (see
                \* ActiveStates).
    admOrder,   \* admOrder[w]: the workers whose remote Workload has
                \* Admitted=True, in the order of lastTransitionTime.
    evOrder,    \* evOrder[w]: the workers whose remote Workload has
                \* Evicted=True, in the order of lastTransitionTime.
    \* The remote Job of w on the worker c.
    \* @writes: api batch/Job
    rjob,       \* rjob[w, c]: the state of the remote Job (JobStates).
    \* The Pods on the workers.
    \* @writes: api core/Pod
    rpods,      \* rpods[w, c]: the running Pods of the remote Job.
    orphans,    \* orphans[w, c]: the running Pods of a deleted remote Job,
                \* until the garbage collector deletes them.
    \* @writes: none: the connection of the manager to a worker; the
    \*       clustersReconciler tracks it in memory (connState).
    conn        \* conn[c]: the manager has a connection to the worker c.

mgrVars    == <<count, active, reserved, admission, admitted, evicted, finished>>
mkVars     == <<check, cluster, nominated>>
jobVars    == <<suspended, running, jobDone>>
remoteVars == <<rexists, rres, rev, rfin, ract, admOrder, evOrder>>
podVars    == <<rjob, rpods, orphans>>
vars       == <<mgrVars, mkVars, jobVars, remoteVars, podVars, conn>>

\* The contract. The manager Workloads and Jobs are the Workloads and Jobs
\* of Lifecycle. running is status.active of the manager Job.
Contract == INSTANCE Lifecycle WITH
    AdmissionChecks  <- TRUE,
    WorkloadDeletion <- FALSE,
    ElasticSlices    <- <<>>,
    deleting         <- [w \in Workloads |-> FALSE],
    created          <- [w \in Workloads |-> TRUE],
    replFor          <- [w \in Workloads |-> "none"],
    parallelism      <- count,
    \* The spec does not track the AdmissionCheck states (the default
    \* CheckNames = {} of Lifecycle): the checks are abstract.
    checks           <- [w \in Workloads |-> [c \in {} |-> "Pending"]]

-----------------------------------------------------------------------------
(* Derived facts                                                           *)

\* The quota of the manager Workload w counts in the manager ClusterQueue.
Charged(w) == Contract!Charged(w)

\* The workers that the manager can read and write now.
Connected == {c \in Workers : conn[c]}

\* The first worker of the sequence s that the manager can read, or None.
\* bestMatchByCondition reads only the remote Workloads of the connected
\* workers.
FirstConnected(s) ==
    LET vis == SelectSeq(s, LAMBDA c : conn[c])
    IN  IF vis = <<>> THEN None ELSE Head(vis)

\* The remote Workload of w on c holds quota on c.
RemoteCharged(w, c) == rexists[w, c] /\ rres[w, c] /\ ~rfin[w, c]

\* The quota that the remote Workloads charge on the worker c.
WorkerUsage(c) ==
    SumOver([w \in Workloads |-> IF RemoteCharged(w, c) THEN count[w] ELSE 0], Workloads)

\* The Pods that run on the worker c, also the Pods of deleted Jobs.
WorkerPods(c) == SumOver([w \in Workloads |-> rpods[w, c] + orphans[w, c]], Workloads)

\* The workers where Pods of w run.
RunningOn(w) == {c \in Workers : rpods[w, c] + orphans[w, c] > 0}

\* The remote Workload of w fits in the free quota of c.
\* @code: pkg/scheduler/flavorassigner.FlavorAssigner.AssignFlavors
WorkerFits(w, c) == WorkerUsage(c) + count[w] <= WorkerQuota

-----------------------------------------------------------------------------
(* The branches of reconcileGroup for the manager Workload w, in order.    *)
(* Each one holds only if no earlier branch applies.                       *)

\* Branch 2: the manager Workload is finished or has no reservation. The
\* reconcile deletes the remote objects (deleteRemoteWorkloads).
Br2(w) == finished[w] \/ ~reserved[w]

\* Branch 2 deletes the remote objects of w.
CleanupWanted(w) == Br2(w)

\* The connected workers with a finished remote Workload.
VisFinished(w) == {c \in Connected : rexists[w, c] /\ rfin[w, c]}

\* Branch 3: a remote Workload is finished (reconcileRemoteFinished).
Br3(w) == ~Br2(w) /\ VisFinished(w) # {}

\* The connected worker with the earliest Evicted condition, or None.
BestEvicted(w) == FirstConnected(evOrder[w])

\* Branch 4 stops the reconcile: a remote Workload is evicted, and the
\* manager Workload is evicted (SyncJob) or the check is Ready (Retry).
\* Else reconcileRemoteEviction returns done=false, and the reconcile goes
\* on.
Br4(w) ==
    /\ ~Br2(w) /\ ~Br3(w)
    /\ BestEvicted(w) # None
    /\ evicted[w] \/ check[w] = "Ready"

\* The reconcile goes past branch 4.
Past4(w) == ~Br2(w) /\ ~Br3(w) /\ ~Br4(w)

\* spec.active of the remote Workload of w on c.
RemoteActive(w, c) == ract[w, c] # "Inactive"

\* Branch 5: the spec of the remote Workload on c differs from the spec of
\* the manager Workload (isRemoteSpecOutOfSync), and the controller cannot
\* update it in place. Of the spec, only spec.active changes (model
\* limit 4).
OutOfSync(w, c) ==
    /\ Past4(w) /\ conn[c] /\ rexists[w, c]
    /\ RemoteActive(w, c) # active[w]

\* The reconcile goes past branch 5.
Past5(w) == Past4(w) /\ \A c \in Workers : ~OutOfSync(w, c)

\* The connected worker with the earliest Admitted condition, or None.
BestAdmitted(w) == FirstConnected(admOrder[w])

\* Branch 6a: no admitted remote Workload, and the check is Ready
\* (reconcileAdmittingRemoteLost).
Br6a(w) == Past5(w) /\ BestAdmitted(w) = None /\ check[w] = "Ready"

\* Branch 6b: an admitted remote Workload (reconcileAdmittingRemote).
Br6b(w) == Past5(w) /\ BestAdmitted(w) # None

\* The reconcile goes past branch 6.
Past6(w) == Past5(w) /\ BestAdmitted(w) = None /\ check[w] # "Ready"

\* In branch 6b, the remote Workloads on the other connected workers are
\* deleted.
OthersGone(w) ==
    \A c \in Connected : c # BestAdmitted(w) => ~rexists[w, c]

\* Branches 8 and 9: the nomination of the workers.
\* @code: pkg/workload.ShouldSkipClusterNomination
NominationPhase(w) ==
    /\ Past6(w)
    /\ check[w] = "Pending" /\ ~evicted[w] /\ cluster[w] = None

\* The AllAtOnce dispatcher nominates the connected workers. The
\* nomination patch comes before the writes to the workers.
NominationDone(w) == Incremental \/ nominated[w] = Connected

\* Branch 6b: the workers on which the controller syncs the Job after it
\* deleted the remote Workloads on the other workers: the admitting
\* worker.
AdmittingTargets(w) == IF OthersGone(w) THEN {BestAdmitted(w)} ELSE {}

\* The workers on which the reconcile calls SyncJob: a finished remote
\* (branch 3), the evicted remote for an evicted manager Workload (branch
\* 4), or the admitting remote (branch 6b, if the manager Workload is not
\* evicted).
SyncTargets(w) ==
    IF Br3(w) THEN VisFinished(w)
    ELSE IF Br4(w) /\ evicted[w] THEN {BestEvicted(w)}
    ELSE IF Br6b(w) /\ ~evicted[w] THEN AdmittingTargets(w)
    ELSE {}

\* The reconcile deletes the remote objects of w on c: in branch 2 (also
\* the remote Job without a remote Workload), in branch 5 for a remote
\* Workload that is out of sync, in branch 6b for a worker that is not the
\* admitting one, and in the nomination for a worker that is not
\* nominated.
DeleteWanted(w, c) ==
    /\ conn[c]
    /\ \/ CleanupWanted(w)
       \/ OutOfSync(w, c)
       \/ rexists[w, c] /\ Br6b(w) /\ c # BestAdmitted(w)
       \/ rexists[w, c] /\ NominationPhase(w) /\ NominationDone(w)
          /\ c \notin nominated[w]

-----------------------------------------------------------------------------
(* Operators of the code that the open findings name                       *)

\* The manager job reconciler releases the quota of an evicted Workload
\* when the manager Job is suspended and not active: status.active, the
\* copy of the remote Job, is 0. Open finding MK1 (no override).
\* @code: pkg/controller/jobs/job.Job.IsSuspended
\* @code: pkg/controller/jobs/job.Job.IsActive
ManagerJobInactive(w) == suspended[w] /\ running[w] = 0

\* SyncJob copies the terminal condition of the remote Job, whatever the
\* value of status.active of the manager Job. Contract gap MK2. Override:
\* CompleteCopyAfterRun.
\* @code: pkg/controller/jobs/job.mergeJobStatus
CompleteCopyAllowed(w) == TRUE

\* The remote Job of w on c is gone, so SyncJob creates a new one, and the
\* controller deletes the remote Workload. The delete with background
\* propagation removes the Job object at once; its Pods run until the
\* garbage collector deletes them. Open finding MK4. Override:
\* RemoteJobGoneAfterPods.
\* @code: pkg/controller/jobs/job.multiKueueAdapter.DeleteRemoteObject
RemoteJobGone(w, c) == rjob[w, c] = "None"

\* The value of status.active that SyncJob copies from the remote Job on
\* c. Contract gap MK3. Override: SyncedActiveNoRise.
\* @code: pkg/controller/jobs/job.mergeJobStatus
SyncedActive(w, c) == rpods[w, c]

\* SyncJob creates the remote Job when none exists. It does not examine the
\* status of the manager Job. Open finding MK6. Override:
\* NoCreateForDoneJob.
\* @code: pkg/controller/jobs/job.multiKueueAdapter.SyncJob
RemoteJobCreateForDone(w) == TRUE

\* reconcileRemoteEviction calls SyncJob for an evicted manager Workload,
\* so SyncJob can create a remote Job on the evicted remote Workload. Open
\* finding MK7. Override: NoCreateForEvicted.
\* @code: pkg/controller/admissionchecks/multikueue.wlReconciler.reconcileRemoteEviction
RemoteJobCreateForEvicted(w) == TRUE

\* reconcileRemoteFinished finishes the manager Workload after SyncJob for
\* the finished remote Workload on c, also when SyncJob created a new
\* remote Job. Open finding MK5. Override: RemoteFinishWithDoneJob.
\* @code: pkg/controller/admissionchecks/multikueue.wlReconciler.reconcileRemoteFinished
RemoteFinishMatches(w, c) == TRUE

\* determineStatusUpdate copies the remote status if the manager Job is not
\* suspended, or the remote Job is suspended or finished. It does not copy
\* it while the manager Job is suspended and the remote Job runs.
\* @code: pkg/controller/jobs/job.determineStatusUpdate
CopyAllowed(w, c) == ~suspended[w] \/ rjob[w, c] \in {"Suspended", "Done"}

\* SyncJob on c would change the status of the manager Job: the copy
\* differs, and the API server accepts it (it rejects a status that
\* removes the terminal condition of a done Job).
CopyNeeded(w, c) ==
    /\ rjob[w, c] # "None" /\ ~jobDone[w]
    /\ CopyAllowed(w, c)
    /\ SyncedActive(w, c) # running[w] \/ rjob[w, c] = "Done"

-----------------------------------------------------------------------------
(* Initial state: the job reconciler created a Workload for each suspended *)
(* manager Job. No remote object exists. All workers are connected.        *)

Init ==
    /\ count     \in [Workloads -> 1..MaxCount]
    /\ active    = [w \in Workloads |-> TRUE]
    /\ reserved  = [w \in Workloads |-> FALSE]
    /\ admission = [w \in Workloads |-> 0]
    /\ admitted  = [w \in Workloads |-> FALSE]
    /\ evicted   = [w \in Workloads |-> FALSE]
    /\ finished  = [w \in Workloads |-> FALSE]
    /\ check     = [w \in Workloads |-> "Pending"]
    /\ cluster   = [w \in Workloads |-> None]
    /\ nominated = [w \in Workloads |-> {}]
    /\ suspended = [w \in Workloads |-> TRUE]
    /\ running   = [w \in Workloads |-> 0]
    /\ jobDone   = [w \in Workloads |-> FALSE]
    /\ rexists   = [p \in Workloads \X Workers |-> FALSE]
    /\ rres      = [p \in Workloads \X Workers |-> FALSE]
    /\ rev       = [p \in Workloads \X Workers |-> FALSE]
    /\ rfin      = [p \in Workloads \X Workers |-> FALSE]
    /\ ract      = [p \in Workloads \X Workers |-> "Active"]
    /\ admOrder  = [w \in Workloads |-> <<>>]
    /\ evOrder   = [w \in Workloads |-> <<>>]
    /\ rjob      = [p \in Workloads \X Workers |-> "None"]
    /\ rpods     = [p \in Workloads \X Workers |-> 0]
    /\ orphans   = [p \in Workloads \X Workers |-> 0]
    /\ conn      = [c \in Workers |-> TRUE]

-----------------------------------------------------------------------------
(* Parts of actions                                                        *)

\* The eviction of the manager Workload also resets the cluster
\* nomination and the checks (prepareForEviction): clusterName and
\* nominatedClusterNames are nil, and the check is Pending.
ResetOnEviction(w) ==
    /\ check'     = [check     EXCEPT ![w] = "Pending"]
    /\ cluster'   = [cluster   EXCEPT ![w] = None]
    /\ nominated' = [nominated EXCEPT ![w] = {}]

\* The remote Workload of w on c is gone.
RemoveRemote(w, c) ==
    /\ rexists'  = [rexists  EXCEPT ![w, c] = FALSE]
    /\ rres'     = [rres     EXCEPT ![w, c] = FALSE]
    /\ rev'      = [rev      EXCEPT ![w, c] = FALSE]
    /\ rfin'     = [rfin     EXCEPT ![w, c] = FALSE]
    /\ ract'     = [ract     EXCEPT ![w, c] = "Active"]
    /\ admOrder' = [admOrder EXCEPT ![w] = Remove(@, c)]
    /\ evOrder'  = [evOrder  EXCEPT ![w] = Remove(@, c)]

-----------------------------------------------------------------------------
(* Steps of the manager Workload: the manager scheduler, the Workload      *)
(* reconciler, the job reconciler and the user. They are contract steps.   *)

\* The manager scheduler reserves quota. The ClusterQueue has the
\* MultiKueue check, so the Workload is not Admitted yet.
\* @code: pkg/scheduler.Scheduler.admit
Reserve(w) ==
    /\ Contract!Reserve(w)
    /\ UNCHANGED <<mkVars, remoteVars, podVars, conn>>

\* The check is Ready. The Workload reconciler sets Admitted.
\* @code: pkg/controller/core.WorkloadReconciler.syncAdmittedCondition
AdmitAfterChecks(w) ==
    /\ check[w] = "Ready"
    /\ Contract!AdmitAfterChecks(w)
    /\ UNCHANGED <<mkVars, remoteVars, podVars, conn>>

\* A component evicts the manager Workload for any reason: preemption on
\* the manager, or a PodsReady timeout. The preemption policy is not
\* modeled.
\* @code: pkg/scheduler/preemption.Preemptor.IssuePreemptions
\* @code: pkg/workload.Evict
Evict(w) ==
    /\ Contract!Evict(w)
    /\ ResetOnEviction(w)
    /\ UNCHANGED <<remoteVars, podVars, conn>>

\* The check is Retry. The Workload reconciler evicts the Workload (reason
\* AdmissionCheck). It skips a Workload that is already evicted.
\* @code: pkg/controller/core.WorkloadReconciler.reconcileCheckBasedEviction
\* @code: pkg/workload.Evict
EvictForRetry(w) ==
    /\ check[w] = "Retry"
    /\ Contract!Evict(w)
    /\ ResetOnEviction(w)
    /\ UNCHANGED <<remoteVars, podVars, conn>>

\* The Workload reconciler evicts an inactive manager Workload.
\* @code: pkg/controller/core.WorkloadReconciler.reconcileInactive
\* @code: pkg/workload.Evict
EvictInactive(w) ==
    /\ Contract!EvictInactive(w)
    /\ ResetOnEviction(w)
    /\ UNCHANGED <<remoteVars, podVars, conn>>

\* @env: user: the user sets spec.active=false on the manager Workload.
Deactivate(w) ==
    /\ Contract!Deactivate(w)
    /\ UNCHANGED <<mkVars, remoteVars, podVars, conn>>

\* @env: user: the user sets spec.active=true on the manager Workload.
Reactivate(w) ==
    /\ Contract!Reactivate(w)
    /\ UNCHANGED <<mkVars, remoteVars, podVars, conn>>

\* The job reconciler unsuspends the manager Job of an admitted Workload.
\* No Pod starts on the manager.
\* @code: pkg/controller/jobframework.JobReconciler.reconcileSuspendedJob
\* @code: pkg/controller/jobframework.JobReconciler.startJob
StartJob(w) ==
    /\ Contract!StartJob(w)
    /\ UNCHANGED <<mkVars, remoteVars, podVars, conn>>

\* The job reconciler stops the manager Job of an evicted or not admitted
\* Workload.
\* @code: pkg/controller/jobframework.JobReconciler.reconcileEvicted
\* @code: pkg/controller/jobframework.JobReconciler.stopJob
\* @code: pkg/controller/jobs/job.Job.Stop
StopJob(w) ==
    /\ Contract!StopJob(w)
    /\ UNCHANGED <<mkVars, remoteVars, podVars, conn>>

\* The job reconciler releases the quota of an evicted manager Workload
\* when the manager Job is not active (ManagerJobInactive, open finding
\* MK1).
\* @code: pkg/controller/jobframework.JobReconciler.reconcileEvicted
\* @code: pkg/controller/jobframework.JobReconciler.clearAdmissionAfterEviction
\* @code: pkg/workload.ReleaseQuotaAfterEviction
ReleaseAfterEviction(w) ==
    /\ evicted[w] /\ reserved[w] /\ ~finished[w] /\ ~jobDone[w]
    /\ ManagerJobInactive(w)
    /\ Contract!ClearReservation(w)
    /\ UNCHANGED <<count, active, evicted, finished, mkVars, jobVars,
                   remoteVars, podVars, conn>>

\* The job reconciler finishes the manager Workload of a done manager Job.
\* MKFinishRemote is the other path to Finished.
\* @code: pkg/controller/jobframework.JobReconciler.reconcileFinishedJob
\* @code: pkg/workload.Finish
MarkFinished(w) ==
    /\ Contract!MarkFinished(w)
    /\ UNCHANGED <<mkVars, remoteVars, podVars, conn>>

-----------------------------------------------------------------------------
(* Steps of the MultiKueue Workload controller (wlReconciler) on the       *)
(* manager. Each one is one write of one reconcile.                        *)

\* RemoveRemoteObjects, part 1: the controller deletes the remote Job with
\* background propagation. Its Pods run until the garbage collector of the
\* worker deletes them (PodGC).
\* @code: pkg/controller/admissionchecks/multikueue.wlReconciler.deleteRemoteWorkloads
\* @code: pkg/controller/admissionchecks/multikueue.wlReconciler.reconcileAdmittingRemote
\* @code: pkg/controller/admissionchecks/multikueue.wlReconciler.nominateAndSynchronizeWorkers
\* @code: pkg/controller/admissionchecks/multikueue.wlGroup.removeRemoteObjects
\* @code: pkg/controller/jobframework.DeleteRemoteObjectIfOwned
\* @code: pkg/controller/jobs/job.multiKueueAdapter.DeleteRemoteObject
MKDeleteRemoteJob(w, c) ==
    /\ DeleteWanted(w, c)
    /\ rjob[w, c] # "None"
    /\ rjob'    = [rjob    EXCEPT ![w, c] = "None"]
    /\ orphans' = [orphans EXCEPT ![w, c] = @ + rpods[w, c]]
    /\ rpods'   = [rpods   EXCEPT ![w, c] = 0]
    /\ UNCHANGED <<mgrVars, mkVars, jobVars, remoteVars, conn>>

\* RemoveRemoteObjects, part 2: after the remote Job, the controller
\* removes the finalizer of the remote Workload and deletes it. The worker
\* cache frees its quota. The first write (the finalizer) changes no fact
\* of the model, so the two writes are one step.
\* @code: pkg/controller/admissionchecks/multikueue.wlGroup.removeRemoteObjects
\* @code: pkg/controller/admissionchecks/multikueue.deleteRemoteWorkload
MKDeleteRemoteWl(w, c) ==
    /\ DeleteWanted(w, c)
    /\ rexists[w, c] /\ RemoteJobGone(w, c)
    /\ RemoveRemote(w, c)
    /\ UNCHANGED <<mgrVars, mkVars, jobVars, rjob, rpods, orphans, conn>>

\* The controller resets the status that it copied to the manager Job:
\* status.active is 0. It does this in branch 2 for a Workload that is not
\* finished, and past branch 6 when it can read all workers.
\* @code: pkg/controller/admissionchecks/multikueue.wlReconciler.resetLocalStatus
\* @code: pkg/controller/jobs/job.multiKueueAdapter.ResetLocalStatus
MKResetLocalStatus(w) ==
    /\ \/ Br2(w) /\ ~finished[w]
       \/ Past6(w) /\ Connected = Workers
    /\ ~jobDone[w] /\ running[w] > 0
    /\ running' = [running EXCEPT ![w] = 0]
    /\ UNCHANGED <<mgrVars, mkVars, suspended, jobDone, remoteVars, podVars, conn>>

\* SyncJob, the create path: no remote Job exists on c. The controller
\* creates it from the manager Job, with the label of the prebuilt
\* Workload and without spec.managedBy. The webhook of the worker
\* suspends it (model limit 8).
\* @code: pkg/controller/admissionchecks/multikueue.wlReconciler.reconcileRemoteEviction
\* @code: pkg/controller/admissionchecks/multikueue.wlReconciler.reconcileAdmittingRemote
\* @code: pkg/controller/jobs/job.multiKueueAdapter.SyncJob
MKCreateRemoteJob(w, c) ==
    /\ c \in SyncTargets(w)
    /\ RemoteJobGone(w, c)
    /\ jobDone[w] => RemoteJobCreateForDone(w)
    /\ Br4(w) => RemoteJobCreateForEvicted(w)
    /\ rjob' = [rjob EXCEPT ![w, c] = "Suspended"]
    /\ UNCHANGED <<mgrVars, mkVars, jobVars, remoteVars, rpods, orphans, conn>>

\* SyncJob, the copy path: the controller copies the status of the remote
\* Job on c to the manager Job (determineStatusUpdate). The API server
\* rejects a status that removes the terminal condition of a done Job.
\* @code: pkg/controller/admissionchecks/multikueue.wlReconciler.reconcileRemoteFinished
\* @code: pkg/controller/admissionchecks/multikueue.wlReconciler.reconcileRemoteEviction
\* @code: pkg/controller/admissionchecks/multikueue.wlReconciler.reconcileAdmittingRemote
\* @code: pkg/controller/jobs/job.multiKueueAdapter.SyncJob
MKCopyStatus(w, c) ==
    /\ c \in SyncTargets(w)
    /\ CopyNeeded(w, c)
    /\ rjob[w, c] = "Done" => CompleteCopyAllowed(w)
    /\ running' = [running EXCEPT ![w] = SyncedActive(w, c)]
    /\ jobDone' = [jobDone EXCEPT ![w] = rjob[w, c] = "Done"]
    /\ UNCHANGED <<mgrVars, mkVars, suspended, remoteVars, podVars, conn>>

\* The controller sets the check to Retry: a remote Workload is evicted
\* while the check is Ready (reconcileRemoteEviction), or the check is
\* Ready and no admitted remote Workload is visible
\* (reconcileAdmittingRemoteLost: at once for a connected worker, after
\* workerLostTimeout for a lost one).
\* @code: pkg/controller/admissionchecks/multikueue.wlReconciler.reconcileRemoteEviction
\* @code: pkg/controller/admissionchecks/multikueue.wlReconciler.reconcileAdmittingRemoteLost
MKSetRetry(w) ==
    /\ \/ Br4(w) /\ ~evicted[w] /\ check[w] = "Ready"
       \/ Br6a(w)
    /\ check' = [check EXCEPT ![w] = "Retry"]
    /\ UNCHANGED <<mgrVars, cluster, nominated, jobVars, remoteVars, podVars, conn>>

\* Branch 6b for an evicted manager Workload with a reservation: the
\* controller sets a DeactivationTarget on the admitting remote Workload.
\* @code: pkg/controller/admissionchecks/multikueue.wlReconciler.reconcileAdmittingRemote
\* @code: pkg/workload.SetDeactivationTarget
MKSetDT(w) ==
    LET c == BestAdmitted(w) IN
    /\ Br6b(w) /\ evicted[w] /\ OthersGone(w)
    /\ ract[w, c] = "Active"
    /\ ract' = [ract EXCEPT ![w, c] = "Target"]
    /\ UNCHANGED <<mgrVars, mkVars, jobVars, rexists, rres, rev, rfin,
                   admOrder, evOrder, podVars, conn>>

\* Branch 6b after SyncJob (it created the remote Job; the copy of its
\* status can come before or after this step, see MKCopyStatus):
\* syncAdmittingRemoteState sets the check Ready,
\* status.clusterName to the admitting worker, and clears the nominated
\* workers. It changes nothing for a check that is Retry. The Workload
\* webhook rejects a new clusterName that was not nominated, and the
\* patch rejects a change of clusterName.
\* @code: pkg/controller/admissionchecks/multikueue.wlReconciler.syncAdmittingRemoteState
\* @code: pkg/webhooks.WorkloadWebhook.ValidateUpdate
MKMarkReady(w) ==
    /\ Br6b(w) /\ ~evicted[w]
    /\ check[w] = "Pending"
    /\ \E c \in AdmittingTargets(w) :
           /\ rjob[w, c] # "None"
           /\ cluster[w] \in {None, c}
           /\ cluster[w] = None => c \in nominated[w]
           /\ cluster' = [cluster EXCEPT ![w] = c]
    /\ check'     = [check     EXCEPT ![w] = "Ready"]
    /\ nominated' = [nominated EXCEPT ![w] = {}]
    /\ UNCHANGED <<mgrVars, jobVars, remoteVars, podVars, conn>>

\* Branch 3 after SyncJob: reconcileRemoteFinished finishes the manager
\* Workload with the reason of the remote Workload. It does not examine
\* the manager Job: SyncJob succeeded, also if it created a new remote Job
\* (MKCreateRemoteJob for a finished remote Workload).
\* @code: pkg/controller/admissionchecks/multikueue.wlReconciler.reconcileRemoteFinished
\* @code: pkg/workload.Finish
MKFinishRemote(w) ==
    /\ Br3(w)
    /\ \E c \in VisFinished(w) :
           /\ rjob[w, c] # "None" /\ ~CopyNeeded(w, c)
           /\ RemoteFinishMatches(w, c)
    /\ finished' = [finished EXCEPT ![w] = TRUE]
    /\ UNCHANGED <<count, active, reserved, admission, admitted, evicted,
                   mkVars, jobVars, remoteVars, podVars, conn>>

\* The AllAtOnce dispatcher nominates all connected workers.
\* @code: pkg/controller/admissionchecks/multikueue.wlReconciler.nominateAndSynchronizeWorkers
MKNominate(w) ==
    /\ ~Incremental
    /\ NominationPhase(w)
    /\ nominated[w] # Connected
    /\ nominated' = [nominated EXCEPT ![w] = Connected]
    /\ UNCHANGED <<mgrVars, check, cluster, jobVars, remoteVars, podVars, conn>>

\* The next worker in WorkerOrder that is not nominated, or None.
NextWorker(w) ==
    LET rest == SelectSeq(WorkerOrder, LAMBDA c : c \notin nominated[w])
    IN  IF rest = <<>> THEN None ELSE Head(rest)

\* The incremental dispatcher adds the next worker to the nominated
\* workers. A round lasts 5 minutes; time is not modeled, so the next
\* round can start at any time (model limit 6).
\* @code: pkg/controller/workloaddispatcher.IncrementalDispatcherReconciler.Reconcile
\* @code: pkg/controller/workloaddispatcher.IncrementalDispatcherReconciler.nominateWorkers
IncNominate(w) ==
    /\ Incremental
    /\ check[w] = "Pending" /\ ~evicted[w] /\ cluster[w] = None
    /\ reserved[w] /\ ~finished[w]
    /\ NextWorker(w) # None
    /\ nominated' = [nominated EXCEPT ![w] = @ \cup {NextWorker(w)}]
    /\ UNCHANGED <<mgrVars, check, cluster, jobVars, remoteVars, podVars, conn>>

\* The controller creates the remote Workload of w on a nominated,
\* connected worker c (cloneForCreate).
\* @code: pkg/controller/admissionchecks/multikueue.wlReconciler.nominateAndSynchronizeWorkers
\* @code: pkg/controller/admissionchecks/multikueue.cloneForCreate
MKCreateRemoteWl(w, c) ==
    /\ NominationPhase(w) /\ NominationDone(w)
    /\ c \in nominated[w] /\ conn[c]
    /\ ~rexists[w, c]
    /\ rexists' = [rexists EXCEPT ![w, c] = TRUE]
    /\ ract'    = [ract    EXCEPT ![w, c] = IF active[w] THEN "Active" ELSE "Inactive"]
    /\ UNCHANGED <<mgrVars, mkVars, jobVars, rres, rev, rfin,
                   admOrder, evOrder, podVars, conn>>

-----------------------------------------------------------------------------
(* Steps of the Kueue of a worker on the remote Workload and the remote    *)
(* Job.                                                                    *)

\* The scheduler of the worker c reserves quota for the remote Workload.
\* The worker ClusterQueue has no AdmissionChecks, so the write also sets
\* Admitted. It clears Evicted.
\* @code: pkg/scheduler.Scheduler.admit
WorkerReserve(w, c) ==
    /\ rexists[w, c] /\ ~rres[w, c] /\ ~rfin[w, c]
    /\ ract[w, c] # "Inactive"
    /\ WorkerFits(w, c)
    /\ rres'     = [rres     EXCEPT ![w, c] = TRUE]
    /\ rev'      = [rev      EXCEPT ![w, c] = FALSE]
    /\ admOrder' = [admOrder EXCEPT ![w] = AppendNew(@, c)]
    /\ evOrder'  = [evOrder  EXCEPT ![w] = Remove(@, c)]
    /\ UNCHANGED <<mgrVars, mkVars, jobVars, rexists, rfin, ract, podVars, conn>>

\* A component of the worker evicts the remote Workload: preemption by a
\* Workload of the worker, or a PodsReady timeout (model limit 3).
\* @code: pkg/scheduler/preemption.Preemptor.IssuePreemptions
\* @code: pkg/workload.Evict
WorkerEvict(w, c) ==
    /\ rexists[w, c] /\ rres[w, c] /\ ~rev[w, c] /\ ~rfin[w, c]
    /\ rev'     = [rev     EXCEPT ![w, c] = TRUE]
    /\ evOrder' = [evOrder EXCEPT ![w] = AppendNew(@, c)]
    /\ UNCHANGED <<mgrVars, mkVars, jobVars, rexists, rres, rfin, ract,
                   admOrder, podVars, conn>>

\* The Workload reconciler of the worker sets spec.active=false for the
\* DeactivationTarget.
\* @code: pkg/controller/core.WorkloadReconciler.reconcileActive
WorkerDeactivate(w, c) ==
    /\ rexists[w, c] /\ ract[w, c] = "Target" /\ ~rfin[w, c]
    /\ ract' = [ract EXCEPT ![w, c] = "Inactive"]
    /\ UNCHANGED <<mgrVars, mkVars, jobVars, rexists, rres, rev, rfin,
                   admOrder, evOrder, podVars, conn>>

\* The Workload reconciler of the worker evicts the inactive remote
\* Workload, with or without a reservation.
\* @code: pkg/controller/core.WorkloadReconciler.reconcileInactive
\* @code: pkg/workload.Evict
WorkerEvictInactive(w, c) ==
    /\ rexists[w, c] /\ ract[w, c] = "Inactive" /\ ~rev[w, c] /\ ~rfin[w, c]
    /\ rev'     = [rev     EXCEPT ![w, c] = TRUE]
    /\ evOrder' = [evOrder EXCEPT ![w] = AppendNew(@, c)]
    /\ UNCHANGED <<mgrVars, mkVars, jobVars, rexists, rres, rfin, ract,
                   admOrder, podVars, conn>>

\* The job reconciler of the worker unsuspends the remote Job of an
\* admitted remote Workload that is not evicted.
\* @code: pkg/controller/jobframework.JobReconciler.reconcileSuspendedJob
\* @code: pkg/controller/jobframework.JobReconciler.startJob
WorkerStartJob(w, c) ==
    /\ rjob[w, c] = "Suspended"
    /\ rexists[w, c] /\ rres[w, c] /\ ~rev[w, c] /\ ~rfin[w, c]
    /\ rjob' = [rjob EXCEPT ![w, c] = "Running"]
    /\ UNCHANGED <<mgrVars, mkVars, jobVars, remoteVars, rpods, orphans, conn>>

\* The job reconciler of the worker stops the remote Job of an evicted
\* remote Workload.
\* @code: pkg/controller/jobframework.JobReconciler.reconcileEvicted
\* @code: pkg/controller/jobframework.JobReconciler.stopJob
WorkerStopJob(w, c) ==
    /\ rjob[w, c] = "Running"
    /\ rexists[w, c] /\ rev[w, c] /\ ~rfin[w, c]
    /\ rjob' = [rjob EXCEPT ![w, c] = "Suspended"]
    /\ UNCHANGED <<mgrVars, mkVars, jobVars, remoteVars, rpods, orphans, conn>>

\* The job reconciler of the worker releases the quota of the evicted
\* remote Workload after the remote Job stops. Evicted stays True. Without
\* a remote Job, the remote Workload has no owner, and
\* reconcileEvictedWithoutOwner skips an Admitted Workload: nothing
\* releases it.
\* @code: pkg/controller/jobframework.JobReconciler.reconcileEvicted
\* @code: pkg/controller/jobframework.JobReconciler.clearAdmissionAfterEviction
\* @code: pkg/workload.ReleaseQuotaAfterEviction
WorkerRelease(w, c) ==
    /\ rexists[w, c] /\ rres[w, c] /\ rev[w, c] /\ ~rfin[w, c]
    /\ rjob[w, c] = "Suspended" /\ rpods[w, c] = 0
    /\ rres'     = [rres     EXCEPT ![w, c] = FALSE]
    /\ admOrder' = [admOrder EXCEPT ![w] = Remove(@, c)]
    /\ UNCHANGED <<mgrVars, mkVars, jobVars, rexists, rev, rfin, ract,
                   evOrder, podVars, conn>>

\* The job reconciler of the worker finishes the remote Workload of a done
\* remote Job. The worker cache frees its quota.
\* @code: pkg/controller/jobframework.JobReconciler.reconcileFinishedJob
\* @code: pkg/workload.Finish
WorkerMarkFinished(w, c) ==
    /\ rjob[w, c] = "Done" /\ rexists[w, c] /\ ~rfin[w, c]
    /\ rfin' = [rfin EXCEPT ![w, c] = TRUE]
    /\ UNCHANGED <<mgrVars, mkVars, jobVars, rexists, rres, rev, ract,
                   admOrder, evOrder, podVars, conn>>

\* @env: kubernetes: the Job controller of the worker creates a Pod of the
\*       remote Job, and the Pod runs.
WorkerPodStart(w, c) ==
    /\ rjob[w, c] = "Running" /\ rpods[w, c] < count[w]
    /\ rpods' = [rpods EXCEPT ![w, c] = @ + 1]
    /\ UNCHANGED <<mgrVars, mkVars, jobVars, remoteVars, rjob, orphans, conn>>

\* @env: kubernetes: the Job controller of the worker deletes a Pod of the
\*       suspended remote Job.
WorkerPodStop(w, c) ==
    /\ rjob[w, c] = "Suspended" /\ rpods[w, c] > 0
    /\ rpods' = [rpods EXCEPT ![w, c] = @ - 1]
    /\ UNCHANGED <<mgrVars, mkVars, jobVars, remoteVars, rjob, orphans, conn>>

\* @env: kubernetes: the Pods of the remote Job complete, and the Job
\*       controller of the worker writes the terminal condition.
WorkerJobComplete(w, c) ==
    /\ rjob[w, c] \in {"Running", "Suspended"} /\ rpods[w, c] > 0
    /\ rjob'  = [rjob  EXCEPT ![w, c] = "Done"]
    /\ rpods' = [rpods EXCEPT ![w, c] = 0]
    /\ UNCHANGED <<mgrVars, mkVars, jobVars, remoteVars, orphans, conn>>

\* @env: kubernetes: the garbage collector of the worker deletes a Pod of
\*       a deleted remote Job.
PodGC(w, c) ==
    /\ orphans[w, c] > 0
    /\ orphans' = [orphans EXCEPT ![w, c] = @ - 1]
    /\ UNCHANGED <<mgrVars, mkVars, jobVars, remoteVars, rjob, rpods, conn>>

-----------------------------------------------------------------------------
(* The connection to a worker                                              *)

\* @env: api-server: the watch of the worker ends, or its API server does
\*       not answer. The manager marks the worker as disconnected.
Disconnect(c) ==
    /\ Disconnects /\ conn[c]
    /\ conn' = [conn EXCEPT ![c] = FALSE]
    /\ UNCHANGED <<mgrVars, mkVars, jobVars, remoteVars, podVars>>

\* The clustersReconciler connects again and opens the watches. The resync
\* queues the Workloads of the worker; the model reconciles at any time.
\* @code: pkg/controller/admissionchecks/multikueue.remoteClient.updateConfigAndRefreshWatchers
Reconnect(c) ==
    /\ ~conn[c]
    /\ conn' = [conn EXCEPT ![c] = TRUE]
    /\ UNCHANGED <<mgrVars, mkVars, jobVars, remoteVars, podVars>>

-----------------------------------------------------------------------------
(* Specification                                                           *)

\* All manager Workloads are finished, no remote object exists, and no Pod
\* runs. This is the expected terminal state.
Done ==
    /\ \A w \in Workloads : finished[w]
    /\ \A w \in Workloads, c \in Workers :
           ~rexists[w, c] /\ rjob[w, c] = "None" /\ orphans[w, c] = 0

\* @env: model: the run ends; TLC needs a step that stutters.
Terminate == Done /\ UNCHANGED vars

\* The steps of the manager and of MultiKueue for w, without the
\* disruptions.
ManagerStep(w) ==
    \/ Reserve(w) \/ AdmitAfterChecks(w) \/ EvictForRetry(w)
    \/ EvictInactive(w) \/ StartJob(w) \/ StopJob(w)
    \/ ReleaseAfterEviction(w) \/ MarkFinished(w) \/ MKFinishRemote(w)
    \/ MKResetLocalStatus(w) \/ MKSetRetry(w) \/ MKSetDT(w)
    \/ MKMarkReady(w) \/ MKNominate(w) \/ IncNominate(w)

\* The steps of MultiKueue and of the worker for w on c, without the
\* disruptions.
RemoteStep(w, c) ==
    \/ MKDeleteRemoteJob(w, c) \/ MKDeleteRemoteWl(w, c)
    \/ MKCreateRemoteJob(w, c) \/ MKCopyStatus(w, c)
    \/ MKCreateRemoteWl(w, c)
    \/ WorkerReserve(w, c) \/ WorkerDeactivate(w, c)
    \/ WorkerEvictInactive(w, c) \/ WorkerStartJob(w, c)
    \/ WorkerStopJob(w, c) \/ WorkerRelease(w, c)
    \/ WorkerMarkFinished(w, c) \/ WorkerPodStart(w, c)
    \/ WorkerPodStop(w, c) \/ WorkerJobComplete(w, c) \/ PodGC(w, c)

\* The disruptions: evictions on the manager and on a worker, and the user
\* steps.
DisruptionStep(w) ==
    \/ Evict(w) \/ Deactivate(w) \/ Reactivate(w)
    \/ \E c \in Workers : WorkerEvict(w, c)

Next ==
    \/ \E w \in Workloads :
           \/ ManagerStep(w) \/ DisruptionStep(w)
           \/ \E c \in Workers : RemoteStep(w, c)
    \/ \E c \in Workers : Disconnect(c) \/ Reconnect(c)
    \/ Terminate

Spec == Init /\ [][Next]_vars

\* The runs without disruptions and without a lost connection.
ProgressNext ==
    \/ \E w \in Workloads :
           \/ ManagerStep(w)
           \/ \E c \in Workers : RemoteStep(w, c)
    \/ Terminate

\* Each step has its own weak fairness. The scheduler of the manager and
\* of a worker gets strong fairness: another Workload can take the quota
\* and free it again.
ProgressSpec ==
    /\ Init /\ [][ProgressNext]_vars
    /\ \A w \in Workloads :
           /\ SF_vars(Reserve(w)) /\ WF_vars(AdmitAfterChecks(w))
           /\ WF_vars(EvictForRetry(w)) /\ WF_vars(EvictInactive(w))
           /\ WF_vars(StartJob(w)) /\ WF_vars(StopJob(w))
           /\ WF_vars(ReleaseAfterEviction(w)) /\ WF_vars(MarkFinished(w))
           /\ WF_vars(MKFinishRemote(w)) /\ WF_vars(MKResetLocalStatus(w)) /\ WF_vars(MKSetRetry(w))
           /\ WF_vars(MKSetDT(w)) /\ WF_vars(MKMarkReady(w))
           /\ WF_vars(MKNominate(w)) /\ WF_vars(IncNominate(w))
           /\ \A c \in Workers :
                  /\ WF_vars(MKDeleteRemoteJob(w, c)) /\ WF_vars(MKDeleteRemoteWl(w, c))
                  /\ WF_vars(MKCreateRemoteJob(w, c)) /\ WF_vars(MKCopyStatus(w, c))
                  /\ WF_vars(MKCreateRemoteWl(w, c))
                  /\ SF_vars(WorkerReserve(w, c)) /\ WF_vars(WorkerDeactivate(w, c))
                  /\ WF_vars(WorkerEvictInactive(w, c)) /\ WF_vars(WorkerStartJob(w, c))
                  /\ WF_vars(WorkerStopJob(w, c)) /\ WF_vars(WorkerRelease(w, c))
                  /\ WF_vars(WorkerMarkFinished(w, c)) /\ WF_vars(WorkerPodStart(w, c))
                  /\ WF_vars(WorkerPodStop(w, c)) /\ WF_vars(WorkerJobComplete(w, c))
                  /\ WF_vars(PodGC(w, c))

\* The cleanup steps of w: the components of the manager and of the
\* workers keep working, and a lost connection comes back. Evictions,
\* reservations and user steps get no fairness. A worker can lose its
\* connection again and again, and the branch of reconcileGroup can change
\* with each event, so the steps of the controller get strong fairness.
\* The job reconciler of the manager releases the quota with strong
\* fairness: the copy of status.active can go up and down while the
\* workers evict and admit the remote copies again and again.
\*
\* TLC checks a liveness property P through the negation of
\* FairSpec => P in disjunctive normal form. Each SF_ condition is a
\* disjunction (<>[]~ENABLED A \/ []<>A), so n SF_ conditions give 2^n
\* cases (docs/check-performance.md, step 5). With one SF_ condition for
\* each step and worker, n was 13, and the liveness check took more than
\* 16 minutes. So each SF_ condition below is for a group of steps of the
\* same kind. SF_v(A) /\ SF_v(B) implies SF_v(A \/ B), so the strong
\* fairness of each step implies this fairness: a pass also shows the
\* property under the fairness of each step. If a check fails, the cause can be too little fairness: that is not a
\* finding. Split the group, and run the check again.
FreeQuotaStep(w) == ReleaseAfterEviction(w) \/ MKFinishRemote(w)
RetryStep(w) == EvictForRetry(w) \/ MKSetRetry(w) \/ MKSetDT(w)
DeleteJobStep(w) == \E c \in Workers : MKDeleteRemoteJob(w, c)
DeleteWlStep(w) == \E c \in Workers : MKDeleteRemoteWl(w, c)
SyncStep(w) ==
    \/ MKResetLocalStatus(w)
    \/ \E c \in Workers : MKCopyStatus(w, c) \/ MKCreateRemoteJob(w, c)

CleanupFairness(w) ==
    /\ WF_vars(StopJob(w)) /\ WF_vars(EvictInactive(w)) /\ WF_vars(MarkFinished(w))
    /\ SF_vars(FreeQuotaStep(w)) /\ SF_vars(RetryStep(w))
    /\ SF_vars(DeleteJobStep(w)) /\ SF_vars(DeleteWlStep(w))
    /\ SF_vars(SyncStep(w))
    /\ \A c \in Workers :
           /\ WF_vars(WorkerDeactivate(w, c)) /\ WF_vars(WorkerEvictInactive(w, c))
           /\ WF_vars(WorkerStopJob(w, c)) /\ WF_vars(WorkerRelease(w, c))
           /\ WF_vars(WorkerMarkFinished(w, c)) /\ WF_vars(WorkerPodStop(w, c))
           /\ WF_vars(PodGC(w, c))

\* A lost connection comes back.
ReconnectFairness == \A c \in Workers : WF_vars(Reconnect(c))

FairSpec == Spec /\ ReconnectFairness /\ \A w \in Workloads : CleanupFairness(w)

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
    /\ check     \in [Workloads -> CheckStates]
    /\ cluster   \in [Workloads -> Workers \cup {None}]
    /\ nominated \in [Workloads -> SUBSET Workers]
    /\ suspended \in [Workloads -> BOOLEAN]
    /\ running   \in [Workloads -> 0..MaxCount]
    /\ jobDone   \in [Workloads -> BOOLEAN]
    /\ rexists   \in [Workloads \X Workers -> BOOLEAN]
    /\ rres      \in [Workloads \X Workers -> BOOLEAN]
    /\ rev       \in [Workloads \X Workers -> BOOLEAN]
    /\ rfin      \in [Workloads \X Workers -> BOOLEAN]
    /\ ract      \in [Workloads \X Workers -> ActiveStates]
    /\ \A w \in Workloads :
           /\ admOrder[w] \in Seq(Workers) /\ Len(admOrder[w]) <= Len(WorkerOrder)
           /\ evOrder[w]  \in Seq(Workers) /\ Len(evOrder[w])  <= Len(WorkerOrder)
    /\ rjob      \in [Workloads \X Workers -> JobStates]
    /\ rpods     \in [Workloads \X Workers -> 0..MaxCount]
    /\ orphans   \in [Workloads \X Workers -> Nat]
    /\ conn      \in [Workers -> BOOLEAN]

\* The quota that the remote Workloads charge on a worker never exceeds
\* the quota of the worker.
\* Origin: upstream intent (each worker admits its copies in its own
\* quota, as any Workload).
WorkerQuotaSafety == \A c \in Workers : WorkerUsage(c) <= WorkerQuota

\* The Pods that run on a worker never exceed the quota of the worker.
\* Origin: model requirement, as Lifecycle!CapacitySafety for each worker:
\* the worker keeps the quota of an evicted Workload until its Job stops
\* (reconcileEvicted). No upstream text says that MultiKueue must keep the
\* remote Workload until the Pods of the deleted remote Job stop.
WorkerCapacitySafety == \A c \in Workers : WorkerPods(c) <= WorkerQuota

\* No Pod of a remote Job runs after the manager Job is done.
\* Origin: upstream intent: the comment of the gate
\* MultiKueueBatchJobClearingTTLSecondsAfterFinishedOnWorkerCluster in
\* SyncJob names "the completed Job to be dispatched again" as the bug that
\* it prevents.
DoneJobNotRerun ==
    \A w \in Workloads, c \in Workers : jobDone[w] => rpods[w, c] = 0

\* The Pods of a Job run on at most one worker.
\* Origin: upstream intent: the manager deletes the remote objects on the
\* other workers before it creates the Job on the admitting worker
\* (reconcileAdmittingRemote: "remove the non-selected worker
\* workloads"), and the wiki describes MultiKueue as the dispatch of a Job
\* to one worker.
AtMostOneWorkerRuns == \A w \in Workloads : Cardinality(RunningOn(w)) <= 1

\* The Pods of a Job run on a worker only while the manager Workload holds
\* quota.
\* Origin: model requirement, from the design of the code: the manager
\* keeps the quota of an evicted Workload until status.active of the
\* manager Job is 0, and SyncJob copies status.active from the remote Job
\* while both Jobs are suspended ("This is needed to await for updating
\* the status.active field when the remote Job is evicted", PR #8151;
\* ResetLocalStatus: "nothing else sets status.active to zero and the
\* evicted Workload keeps its quota"). Open finding MK1 breaks it, so only
\* the finding configuration checks it.
RemoteRunsOnlyWhileCharged ==
    \A w \in Workloads : RunningOn(w) # {} => Charged(w)

\* The facts of the manager Workload, of the check and of the remote
\* objects agree with each other.
\* Origin: upstream intent (the check is Ready only with a clusterName and
\* a reservation; the eviction resets the check and the nomination; a
\* remote Workload is Admitted only with a reservation; the condition
\* order holds the workers with the condition).
MKConsistent ==
    /\ \A w \in Workloads :
           /\ check[w] = "Ready" => reserved[w] /\ ~evicted[w]
           /\ check[w] = "Retry" => reserved[w] /\ ~evicted[w]
           /\ cluster[w] # None <=> check[w] # "Pending"
           /\ cluster[w] # None => nominated[w] = {}
           /\ ~reserved[w] \/ evicted[w] =>
                  check[w] = "Pending" /\ nominated[w] = {}
           /\ \A c \in Workers : InSeq(admOrder[w], c) <=> rexists[w, c] /\ rres[w, c]
           /\ \A c \in Workers : InSeq(evOrder[w], c)  <=> rexists[w, c] /\ rev[w, c]
    /\ \A w \in Workloads, c \in Workers :
           /\ ~rexists[w, c] => ~rres[w, c] /\ ~rev[w, c] /\ ~rfin[w, c]
                                /\ ract[w, c] = "Active" /\ rjob[w, c] = "None"
           /\ rfin[w, c] => rjob[w, c] # "Running"
           /\ rjob[w, c] \notin {"Running", "Suspended"} => rpods[w, c] = 0

-----------------------------------------------------------------------------
(* The inductive invariant                                                 *)

\* The lemmas of IndInv about one remote Workload and its Job. RemoteLemma
\* is the lemma that MCMultiKueue.broken-inductive-lemma.cfg removes.
RemoteLemma(w, c) ==
    /\ rjob[w, c] \in {"Running", "Done"} => rres[w, c]
    /\ rjob[w, c] = "Running" => ~rfin[w, c]
    /\ rfin[w, c] => rres[w, c]
    /\ rpods[w, c] > 0 =>
           /\ rres[w, c] /\ ~rfin[w, c]
           /\ rjob[w, c] = "Running" \/ (rjob[w, c] = "Suspended" /\ rev[w, c])
    /\ orphans[w, c] > 0 =>
           rres[w, c] /\ ~rfin[w, c] /\ rjob[w, c] = "None"
    /\ rpods[w, c] + orphans[w, c] <= count[w]

\* The lemmas of IndInv about the manager Workload w and its Job. A
\* finished remote Workload without its done Job is left from an earlier
\* reservation: without a lost worker, branch 3 finishes the manager
\* Workload before the check can become Ready.
ManagerLemma(w) ==
    /\ admitted[w] /\ ~evicted[w] /\ ~finished[w] => check[w] \in {"Ready", "Retry"}
    /\ ~Disconnects =>
           \A c \in Workers :
               /\ rfin[w, c] /\ rjob[w, c] # "Done" =>
                      finished[w] \/ (~admitted[w] /\ check[w] = "Pending")
               /\ jobDone[w] =>
                      \/ rjob[w, c] \in {"None", "Done"}
                      \/ rjob[w, c] = "Suspended" /\ rfin[w, c]

\* The part of IndInv after TypeOK. Without a lost worker, it also holds
\* AtMostOneWorkerRuns and DoneJobNotRerun, which a lost worker breaks
\* (see the header).
IndBody ==
    /\ Contract!IndBody
    /\ WorkerQuotaSafety
    /\ WorkerCapacitySafety
    /\ MKConsistent
    /\ \A w \in Workloads :
           /\ ManagerLemma(w)
           /\ \A c \in Workers : RemoteLemma(w, c)
    /\ ~Disconnects => AtMostOneWorkerRuns /\ DoneJobNotRerun

\* An inductive invariant: it holds in Init, and every step from a state
\* that satisfies it reaches a state that satisfies it.
\* MCMultiKueue.inductive.cfg checks this.
IndInv == TypeOK /\ IndBody

-----------------------------------------------------------------------------
(* Temporal properties. Each one has a form for one Workload, so that a    *)
(* configuration gives it only the fairness that it needs.                 *)

\* The remote objects of a finished manager Workload are eventually gone.
\* Origin: upstream intent (reconcileGroup, branch 2: "Delete all remote
\* workloads when the local workload is finished").
RemoteCleanupFor(w) ==
    finished[w] ~> \A c \in Workers : ~rexists[w, c] /\ rjob[w, c] = "None"

\* Without disruptions, every Workload finishes, and no remote object is
\* left.
\* Origin: model assumption (each Job completes once it runs).
Progress == <>Done

-----------------------------------------------------------------------------
(* The contract                                                            *)

\* The refinement: each step is a step of Lifecycle for the manager
\* Workloads and Jobs, or leaves their facts unchanged.
ContractSpec == Contract!RefinementSpec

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
