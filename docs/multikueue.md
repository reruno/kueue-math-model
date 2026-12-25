# MultiKueue in the model

Status: in use in `tla-plus/MultiKueue/`. Kueue ref:
`e79c27d20973ccf21853e6f220e5789a8e42dab4`. MultiKueue is Beta and on at
that ref. The spec models the AdmissionCheck controller
`kueue.x-k8s.io/multikueue` with the `batch/v1` Job adapter.

## What the feature does

A manager cluster runs Kueue with a MultiKueue AdmissionCheck on its
ClusterQueue. The worker clusters run their own Kueue. A user creates a
Job on the manager. The Job has `spec.managedBy:
kueue.x-k8s.io/multikueue`, so the Job controller of the manager does not
run its Pods.

1. The manager scheduler reserves quota for the Workload. The check is
   `Pending`, so the Workload is not `Admitted`.
2. The MultiKueue Workload controller (`wlReconciler`) nominates worker
   clusters (`status.nominatedClusterNames`). The AllAtOnce dispatcher
   nominates all connected workers. The incremental dispatcher adds the
   workers in steps.
3. The controller creates a copy of the Workload (the remote Workload) on
   each nominated worker. The Kueue of each worker admits its copy in its
   own quota.
4. The controller takes the remote Workload with the earliest `Admitted`
   condition. It deletes the copies on the other workers, creates the Job
   on the admitting worker (`SyncJob`), and sets the check `Ready` with
   `status.clusterName`.
5. The manager Workload becomes `Admitted`, and the job reconciler of the
   manager unsuspends the manager Job. The Pods run on the worker.
   `SyncJob` copies the status of the remote Job to the manager Job.
6. The remote Workload finishes. The controller finishes the manager
   Workload and deletes the remote objects.

Disruptions:

- An eviction on the manager makes the controller set a
  `DeactivationTarget` on the remote Workload. The worker drains the
  remote Job.
- An eviction on a worker makes the controller set the check to `Retry`.
  The Workload reconciler of the manager evicts the manager Workload, and
  the dispatch starts again.
- A change of `spec.active` on the manager makes the remote spec out of
  sync. The controller deletes the remote objects.
- A lost worker keeps its Pods running. After `workerLostTimeout`, the
  controller sets the check to `Retry`, and the manager can dispatch the
  Workload to another worker.

## The abstraction

`MultiKueue.tla` is a standalone spec at the level of detail of
`Lifecycle`: each action is one write of one component, and each
component reads the current state. It does not extend `Controllers`.

The order of `reconcileGroup` is in the guards. Each branch holds only if
no earlier branch applies, so a step of the controller is enabled only in
the branch that does it:

| Model | Branch of `reconcileGroup` |
|---|---|
| `Br2` | 2: the manager Workload is finished or has no reservation (`deleteRemoteWorkloads`). |
| `Br3` | 3: a remote Workload is finished (`reconcileRemoteFinished`). |
| `Br4` | 4: a remote Workload is evicted, and the manager Workload is evicted or the check is `Ready` (`reconcileRemoteEviction`). |
| `OutOfSync` | 5: the spec of a remote Workload is out of sync. |
| `Br6a` | 6a: the check is `Ready`, and no admitted remote Workload is visible (`reconcileAdmittingRemoteLost`). |
| `Br6b` | 6b: an admitted remote Workload is visible (`reconcileAdmittingRemote`). |
| `Past6` | 6c: no admitted remote Workload, the check is not `Ready`. |
| `NominationPhase` | 8 and 9: the nomination and the creation of the remote Workloads. |

| Model | Kueue |
|---|---|
| `Workloads` | The manager Workloads. Each one belongs to its own `batch/v1` Job. |
| `WorkerOrder` | `spec.clusters` of the MultiKueueConfig, in order. |
| `Quota`, `WorkerQuota` | The nominal quota of the manager ClusterQueue and of the ClusterQueue of each worker. |
| `count`, `active`, `reserved`, `admission`, `admitted`, `evicted`, `finished` | The facts of the manager Workload, with the names of `Lifecycle`. |
| `check`, `cluster`, `nominated` | The state of the MultiKueue check, `status.clusterName`, `status.nominatedClusterNames`. |
| `suspended`, `running`, `jobDone` | The manager Job. `running` is `status.active`: the copy of the remote Job. |
| `rexists`, `rres`, `rev`, `rfin`, `ract` | The remote Workload on each worker. |
| `admOrder`, `evOrder` | The workers in the order of the `lastTransitionTime` of the `Admitted` and `Evicted` conditions (`bestMatchByCondition`). |
| `rjob`, `rpods`, `orphans` | The remote Job, its running Pods, and the running Pods of a deleted remote Job. |
| `conn` | The connection of the manager to each worker. |

## The contract

The manager Workloads and the manager Jobs are the Workloads and the Jobs
of `Lifecycle`, with `AdmissionChecks = TRUE`. The running Pods of the
contract are `status.active` of the manager Job. The real Pods on the
workers are facts of this spec only.

Each manager Job has an external controller: each configuration sets
`ExternalJobs <- [Lifecycle] ManagerJobs`. For such a Job, the contract
allows the two copies of `SyncJob` that the earlier contract did not
allow (the earlier gaps MK2 and MK3):

- `Lifecycle!PodMayStart`: the copy of `status.active` rises while the
  manager Job is suspended (both Jobs are suspended,
  `determineStatusUpdate`, PR #8151). The quota must be charged, and the
  copy stays within the admitted count.
- `Lifecycle!CanComplete`: the copy of the terminal condition comes while
  `status.active` is 0 (the remote Job completed before any copy of a
  running Pod). The quota must be charged.

Each step that changes a fact of the contract is a contract step:

| Step of the spec | Step of the contract |
|---|---|
| `Reserve`, `AdmitAfterChecks`, `Evict`, `EvictForRetry`, `EvictInactive`, `Deactivate`, `Reactivate`, `StartJob`, `StopJob`, `MarkFinished` | The same step. |
| `ReleaseAfterEviction` | `ReleaseAfterEviction` (own guard `ManagerJobInactive`). |
| `MKCopyStatus` | `PodStart` (also while the manager Job is suspended, `PodMayStart`), `PodFail` or `JobComplete` (also while `status.active` is 0, `CanComplete`): the copy changes `status.active` by one Pod (count 1). |
| `MKResetLocalStatus` | `PodFail`. |
| `MKFinishRemote` | `MarkFinished` if the manager Job is done. |


## Properties

| Property | Kind | Origin |
|---|---|---|
| `WorkerQuotaSafety` | invariant | Upstream intent: each worker admits its copies in its own quota. |
| `WorkerCapacitySafety` | invariant | Model requirement, as `Lifecycle!CapacitySafety` for each worker. |
| `AtMostOneWorkerRuns` | invariant | Upstream intent: the controller deletes the copies on the other workers before it creates the Job. |
| `DoneJobNotRerun` | invariant | Upstream intent: the comment of the TTL gate in `SyncJob` says that a completed Job must not be dispatched again. |
| `RemoteRunsOnlyWhileCharged` | invariant | Model requirement from the design of the code (PR #8151, `ResetLocalStatus`). Only the finding configuration of MK1 checks it. |
| `MKConsistent` | invariant | Upstream intent: the check, the nomination and the remote conditions agree. |
| `IndInv` | inductive invariant | The lemmas `RemoteLemma` and `ManagerLemma`, and `Contract!IndBody`. |
| `ContractSpec` and the contract invariants | refinement | `Lifecycle`. |
| `RemoteCleanupFor` | liveness, `FairSpec` | Upstream intent: branch 2 deletes the remote objects of a finished Workload. |
| `StableConnections => P` | liveness, `FairSpec`, with a lost worker | Model assumption: the losses of the connection stop at some point. |
| `Progress` | liveness, `ProgressSpec` | Model assumption: each Job completes once it runs. |

The liveness configurations keep the code behavior of all open findings.
The state constraint `OrphanBound` allows at most `MaxCount` Pods of
deleted remote Jobs on each worker: without a bound, a user who
deactivates and activates the Workload again and again makes the number
grow without an end (MK4). TLC drops each behavior that leaves the
bound, so the bound can hide a behavior, but it cannot make a false
violation. Two earlier tries used the overrides of MK4 and MK7 instead.
The override of MK4 keeps the remote Workload until the Pods are gone,
and that made a false cycle (CI run 51704230472). The override of MK7
removes the only step of branch 4 for an evicted manager Workload, and
that made a false dead end (CI run 51712326666).

`FairSpec` gives strong fairness to groups of steps of the same kind
(`FreeQuotaStep`, `RetryStep`, `DeleteJobStep`, `DeleteWlStep`,
`SyncStep`), not to each step. With one condition for each step, TLC
checked 2^13 cases, and the check took more than 16 minutes. The
strong fairness of each step implies the fairness of the group, so a
pass also holds for the fairness of each step
(`docs/check-performance.md`, step 5).

The configurations with a lost worker check each liveness property `P`
as `StableConnections => P` (`MCMultiKueue.tla`): a worker can lose its
connection any number of times, but the losses stop at some point.
Without this condition, TLC found a schedule that no controller can
beat: a worker evicts and admits its copy again and again, and the
manager loses the connection exactly while the copy is admitted. The
controller then reads the copy only while it is evicted, and branch 4
only syncs the status (CI run 51709503026).

`MCMultiKueue.liveness-disconnects.cfg` has one worker. With two workers
and a lost worker, the state space has about 2 million states, and the
liveness check did not end in 30 minutes. The deep configuration
`MCMultiKueue.liveness-disconnects-two.cfg` checks two workers. Only the
deep mode runs it.

The configurations with a lost worker (`Disconnects = TRUE`) do not check
`AtMostOneWorkerRuns` and `DoneJobNotRerun`: a lost worker breaks them by
design. `MCMultiKueue.witness-lost-worker.cfg` shows the
scenario.

## Open findings

The header of `MultiKueue.tla` explains each finding. The reports are
local drafts in `findings/`.

| # | Operator | Override | Rule that fails |
|---|---|---|---|
| MK1 | `ManagerJobInactive` | none (only the finding configuration checks the rule) | `RemoteRunsOnlyWhileCharged` |
| MK4 | `RemoteJobGone` | `RemoteJobGoneAfterPods` | `WorkerCapacitySafety` |
| MK5 | `RemoteFinishMatches` | `RemoteFinishWithDoneJob` | `ContractSpec` |
| MK6 | `RemoteJobCreateForDone` | `NoCreateForDoneJob` | `DoneJobNotRerun` |
| MK7 | `RemoteJobCreateForEvicted` | `NoCreateForEvicted` | `AtMostOneWorkerRuns` |

The finding configurations are `MCMultiKueue.finding-<name>.cfg`:

| # | Configuration |
|---|---|
| MK1 | `finding-release-before-remote-stops` |
| MK4 | `finding-orphan-pods` |
| MK5 | `finding-finish-from-stale-remote` |
| MK6 | `finding-done-job-rerun` |
| MK7 | `finding-sync-creates-on-evicted` |

A finding counts in a configuration only if the configuration checks a
rule that the finding breaks (`hack/check-findings.sh`). The other
configurations, for example the liveness and the progress
configurations, run the code behavior without the override.

## Model limits

The header of `MultiKueue.tla` lists the limits. In short:

1. One manager ClusterQueue and one ClusterQueue on each worker, one
   resource, no Cohort. The MultiKueueConfig does not change. No garbage
   collector of the remote objects.
2. Count 1.
3. No preemption policy on the workers, no preemption gates
   (`MultiKueueOrchestratedPreemption`).
4. Of the spec of a Workload, only `spec.active` changes. No sync failure
   (`OutOfSync`, `OwnerNotFound`).
5. No Workload deletion, no `FailToStart`, no queue stop, no
   WaitForPodsReady, no elastic Job, no `Rejected` check, no informer lag.
6. No time: `workerLostTimeout`, the round timeout of the incremental
   dispatcher and the requeue delays can end at any time.
7. The incremental dispatcher uses `stepSize` 1.
8. The Kueue Job webhook of the worker suspends a new remote Job.
9. The Pods of a deleted remote Job run until the garbage collector
   deletes them.

## Open questions

1. Done: MK2 and MK3 were gaps of the contract. `Lifecycle` allows both
   copies for a Job with an external controller (`ExternalJobs`), so the
   overrides and the finding configurations are gone.
2. The queue stop and `FailToStart` of a manager Workload are not in the
   spec (limit 5). The contract makes them wait for a copy of
   `status.active` of 0 (`Lifecycle!ExternalDrained`, a model
   requirement). The Workload reconciler does not examine the Job when it
   removes the reservation for a stopped queue, so a model of the queue
   stop can find a case like MK1.
3. The AdmissionCheck states of `Lifecycle` (`Retry`, `Rejected`): this
   spec models `Retry` itself (`check`). When `Lifecycle` gets the check
   states, `check` can become the contract fact.
4. MK1 has no override. A fix must keep the quota of the manager Workload
   until the remote Job is stopped, but the manager job reconciler knows
   only `status.active`, a late copy. A fix needs a design change in Kueue
   (for example, the release waits for the remote objects to be gone). The
   correct configurations therefore do not check
   `RemoteRunsOnlyWhileCharged`. MK5 follows from the same lag. Its
   override turns off only its own step.
