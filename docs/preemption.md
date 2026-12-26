# The Preemption spec

Status: in use in `tla-plus/Preemption/`. Kueue ref:
`e79c27d20973ccf21853e6f220e5789a8e42dab4`.

## What the spec answers

`Lifecycle` allows an eviction at any time: it has no priorities and no
preemption policy. `Controllers` models the eviction write of the
preemptor from an old cache copy, but it does not model how the preemptor
selects the targets. `Preemption` fills this gap. It asks three
questions:

1. Does the scheduler preempt only the Workloads that the policies of the
   ClusterQueue allow (`PreemptsPerPolicy`)?
2. Can preemptions go on without an end (`PreemptionsStop`)?
3. Do the preemptions keep the contract: the quota, the running Pods, and
   the release of the quota after each eviction (`ContractSpec`,
   `ContractEvictionCompletesIfFair` and the contract invariants)?
4. With partial preemption (gate `PartialPreemption`, Alpha, off): does a
   shrink stay above the floor (`RetainedWithinFloor`), does the quota
   stay charged until the Pods above the retained count stop (the
   contract invariants), and does a shrink complete
   (`PartialPreemptionCompletesIfFair`)?
5. With Fair Sharing (`fairSharing` in the Kueue configuration): does
   each preemption in another ClusterQueue follow a configured strategy
   or the rule of the nominal quota (`FairTargetsJustified`), and do the
   Fair Sharing preemptions stop (`PreemptionsStop`)?
6. When the priority of a Workload changes: do the policies still hold
   with the new priority (`PreemptsPerPolicy`), and does a finite number
   of changes start only a finite number of preemptions
   (`PreemptionsStop`)?
7. Does the requeue worker retry an inadmissible Workload that fits in
   the free quota (`InadmissibleRetriedIfFair`)? With partial preemption,
   it does not: open finding P3.

## The level of detail

`Preemption` refines `Lifecycle` directly, as `Controllers` does. It is
not built on `Controllers`: each step sees the current state of the API
server, as in `Lifecycle`. So the spec does not repeat the findings of
`Controllers` about writes from an old copy (5, 10, 12, 13 and 14).

The quota of the contract is the sum of the nominal quotas of the
ClusterQueues. All ClusterQueues form one Cohort with one level, and no
ClusterQueue has a borrowing limit or a lending limit, so the Cohort can
lend all unused quota.

The snapshot of the search is a function: the usage of each Workload in
it. An evicted target has the usage 0, and a partial target has its
retained count (`SimulateWorkloadRemoval` with a `Reduced` copy). The
targets of an entry are a target map: each target with what it keeps
(0 for an eviction, or the retained count).

## The state

| Variable | Fact |
|---|---|
| `count`, `reserved`, `admission`, `admitted`, `evicted`, `finished` | The Workload, as in `Lifecycle`. The count of the probe is 0 until the job reconciler creates it. |
| `prio` | The effective priority of each Workload (`priority.EffectivePriority`): `spec.priority`, plus `spec.priorityBoost` with the gate `PriorityBoost`. |
| `prioChanges` | The number of priority changes so far. It is a bound of the model, not a fact of Kueue. |
| `retained` | `psa.partialPreemption.retainedCount` of the Workload: the count that a partial preemption asked for; 0 if unset. It goes with `status.admission`. |
| `suspended`, `running`, `jobDone` | The Job and its Pods, as in `Lifecycle`. Each Workload has its own `batch/v1` Job, and the probe has the Job of the elastic Workload. For the elastic Workload, `running` counts only the Pods without the scheduling gate. |
| `parallelism` | `spec.parallelism` of each Job. It does not change, so it is the count of the Workload of the Job. The probe gets it as its count. |
| `cycle` | The entries of the scheduling cycle that the scheduler did not process yet, in the entry order. An entry is a record: the Workload, the mode `Fit`, and the target map of the nomination. |
| `booked` | The entries of the cycle that booked their usage in the snapshot without a reservation (`bookUsage`): a preemptor, or an entry that waits for the preemptions of an earlier entry. |
| `cyclePreempted` | The target map of the entries of the cycle (`preemptedWorkloads`). |
| `issuing`, `issuer` | The writes of `IssuePreemptions` that are not done (a target map), and their preemptor. |
| `sticky` | For each ClusterQueue, the preemptor that the queue keeps at the head (`preemptorWorkload`, BestEffortFIFO). |
| `arrived` | The number of Workloads that a user created, in the order of `Rank`. The queue has only these Workloads. |
| `inadm` | The pending Workloads in the inadmissible list of their ClusterQueue (`inadmissibleWorkloads`, BestEffortFIFO). The heap of a ClusterQueue is not a variable: it is each other pending Workload that a user created (`Heap`). |
| `bulkMoved` | The pairs of a ClusterQueue and a scheduling hash that the inadmissible list sends back to the heap at once (`hashToBulkMoveReason`): the count, the priority, and the annotation `replacement-for` of the probe (`Hash`). |
| `retryReq` | The requeue worker has a request to move the inadmissible Workloads back (`workqueueRequeuer`). |
| `retried` | The requeue worker ran after the last pop of the heads (`queueInadmissibleCycle >= popCycle`), so a NoFit entry of this cycle goes back to the heap. |

The constants give the bounds: the queueing strategy of all
ClusterQueues (`QueueingStrategy`, `BestEffortFIFO` or `StrictFIFO`), the Workloads, the ClusterQueues
(`CQs`, `CQOf`, `Nominal`), the priorities at the creation (`Prio`), the creation order
(`Rank`), the largest count, and the three preemption policies of the
ClusterQueues (`WithinCQPolicy`, `ReclaimPolicy`, `BorrowPolicy` and
`BorrowMaxPriority`). All ClusterQueues have the same policies. Three
constants are for Fair Sharing: `FairSharing` (on or off), the weight of
each ClusterQueue (`Weight`, `fairSharing.weight`), and the strategies
(`FsStrategies`, `fairSharing.preemptionStrategies`). Three
constants are for partial preemption: the gate (`PartialPreemption`), the
elastic Workload that opts in (`Elastic`, or `"none"`), and its floor
(`MinRetained`, `minRetainedCount`). The constant `Probe` names the
scale-up probe of the elastic Job (or `"none"`). Three constants are for the
priority changes: the values that a change can set (`PrioValues`), the
largest number of changes in a run (`PrioBudget`; 0 keeps the
priorities fixed), and the gate `PriorityBoost`.

The elastic Workload and the probe are the slots of the elastic Job of
the contract (`ElasticSlices <- <<<<Elastic, Probe>>>>`). The probe has the
annotation `replacement-for` of the elastic Workload (`replFor`). The
cache charges only the slot that covers the other one (`ChargeFn`,
`sliceTracker`). The Job does not scale, so `parallelism` stays equal to
the count of the Workload of the Job.

After the release of a partial preemption, the elastic Workload is
admitted with fewer Pods than its count. The job reconciler then creates
the probe for the full count (`EnsureWorkloadSlices`). The scheduler
admits the probe with the usage of the old slice as a credit (`Credit`,
`replacedSliceRequest`). After the admission patch, the scheduler
finishes the old slice (`replaceWorkloadSlice`). While both slots exist,
the job reconciler selects one of them (`normalizeActiveSlices`), and
finishes or deletes the other one.

## The steps

| Step | Kueue event | Code |
|---|---|---|
| `Arrive(w)` | A user creates the next Workload, and the queue manager pushes it to the heap. The contract stutters: the Workload is pending in the contract from the start. | `handleCreate`, `Manager.AddOrUpdateWorkload` |
| `StartCycle` | The queue manager pops the head of each ClusterQueue with a non-empty heap: the sticky preemptor, else the first Workload in the queue order (priority, then creation time). The scheduler nominates each head (the flavor assigner, then the target search for a head that does not fit), and orders the entries. With Fair Sharing, the entries keep the queue order, and each step below takes the winner of the tournament (`NextIdx`). | `Scheduler.schedule`, `Scheduler.nominate`, `compareEntries`, `fairSharingIterator.pop` |
| `ReserveEntry` | An entry that fits gets its quota reservation. | `Scheduler.admit` |
| `PreemptEntry` | An entry with targets books its usage, and the queue keeps it as the preemptor. If its targets overlap the targets of an earlier entry, the scheduler searches again without those targets. | `processEntry`, `updateAssignmentIfNeeded`, `issuePreemptions` |
| `DeferEntry` | The targets overlap, and the entry fits after the earlier preemptions. It books its usage and waits. | `deferUntilPreemptionsComplete` |
| `RequeueEntry` | The entry no longer fits after the earlier entries of the cycle. It goes back to the heap (`FailedAfterNomination`). | `skipOverlappingOrNoLongerFits`, `requeueAndUpdate` |
| `RejectEntry` | NoFit, no candidates, or no targets after the recompute. With BestEffortFIFO, the entry goes to the inadmissible list, unless the requeue worker ran after the pop or its hash is bulk-moved. With StrictFIFO, it goes back to the heap. | `blockPreempt`, `requeueIfNotPresent`, `handleInadmissibleHash` |
| `RetryInadmissible` | The requeue worker moves all inadmissible Workloads of the Cohort back to the heap and clears the bulk moves. A finished Workload, a release after an eviction, and a priority change of a reserved Workload send it a request. The release of a partial preemption sends no request (open finding P3). | `Manager.queueInadmissibleWorkloadsWithRetry`, `workqueueRequeuer` |
| `IssueEviction(t)` | One eviction write of the preemptor. | `Preemptor.IssuePreemptions`, `workload.Evict` |
| `SkipEviction(t)` | The target finished before its eviction write. | `Preemptor.IssuePreemptions` |
| `IssuePartial(t)` | One partial preemption write: the retained count (only lower) and `PartiallyPreempted=True`. The quota stays charged. | `Preemptor.partiallyPreempt`, `setRetainedCount` |
| `ReclaimPod(w)` | The job reconciler evicts one Pod above the retained count (contract: `PodFail`). | `JobReconciler.reconcilePartialPreemption`, `PodsAboveTargets`, `evictPodForReclaim` |
| `ReleaseReclaimedQuota(w)` | The ungater lowers the admitted count to the running Pods, not below the retained count (contract: `ShrinkAdmission`). The update of the Workload does not send a request to the requeue worker (`ShrinkRequeues`, open finding P3). | `elasticJobUngater.releaseReclaimedQuota`, `WorkloadReconciler.handleUpdate` |
| `CreateProbe` | The job reconciler creates the probe: the elastic Workload is admitted with fewer Pods than its count, it is not evicted, and its partial preemption request is done. The probe has the full count and the priority of the elastic Workload. Its hash is new, so it goes to the heap (contract: `CreateSlice`). | `Manager.EnsureWorkloadSlices`, `isPartiallyAdmitted`, `prepareWorkloadSlice`, `handleCreate` |
| `FinishSlice(w)` | The scheduler or the job reconciler finishes the slot that `normalizeActiveSlices` drops (`WorkloadSliceReplaced` or `OutOfSync`), or the job reconciler deletes the waiting probe after a new partial preemption of the old slice. The Workload event handler sends a request to the requeue worker (contract: `RetireSlice`). | `replaceWorkloadSlice`, `normalizeActiveSlices`, `workload.Finish`, `workload.Delete`, `handleDelete` |
| `UpdatePriority(w)` | The job reconciler writes a new `spec.priority` from the priority class of the Job, or the WorkloadPriorityClass reconciler writes the new value of the class. One `Update` call writes the value. | `jobframework.updateWorkloadPriority`, `WorkloadPriorityClassReconciler.Reconcile` |
| `BoostPriority(w)` | With the gate `PriorityBoost`, an external controller writes `spec.priorityBoost` (KEP-7990). | none (`@env`) |
| The job steps | The contract steps of the job reconciler and the Job controller: start, stop, release after the eviction, Pods, completion, `Finished`. `PodStart` of the elastic Workload has the cap of the ungater: no Pod above the retained count (`UngateWithinRetained`). | `JobReconciler`, `elasticJobUngater.podsToUngate` |

## The target search

The search follows the classical algorithm of `Preemptor.getTargets` with
the cache iterator (`ClassicalPreemptionCandidateOrderCache`, Beta, on).
Steps 1 to 4 are in the shared module `tla-plus/PreemptionTargets.tla`
(`Classic`). `Scheduler` uses the same module with its quota tree. This
spec gives the module the classes of a one-level Cohort (`ClassIn`), the
fit (`QuotaFitsIn`) and the bucket check (a ClusterQueue that still
borrows), and keeps the names of the operators with their links to the
code (`Variant`, `Orders`, `EvictionWalk` and the others).

1. `Variant` classifies each Workload with a charge:
   - the same ClusterQueue: `WithinCQ` if `withinClusterQueue` allows it;
   - another ClusterQueue: only if that ClusterQueue uses more than its
     nominal quota, and `reclaimWithinCohort` allows it. Then
     `Hierarchy` if the preemptor fits in its own nominal quota,
     `ReclaimWithoutBorrowing` if `borrowWithinCohort` is `Never` or the
     candidate is above the threshold, else `ReclaimWhileBorrowing`.
2. `Orders` gives every candidate order that the iterator can give: the
   evicted Workloads first, then the segments `Hierarchy`, the other
   ClusterQueues, and the same ClusterQueue, each one by the lower
   priority first. The model has no reservation time and no UID, so TLC
   checks every order of the candidates with the same key.
3. `Attempts` gives the attempts with and without borrowing
   (`classicalPreemptionStrategy`).
4. `EvictionWalk` takes the valid candidates (`Valid`, from
   `advanceToEligible`) until the preemptor fits (`workloadQuotaFits`).
   `FillBackFrom` then puts targets back from the second-to-last one
   (`fillBackWorkloads`).
5. With the gate, each attempt uses the partial plan (`PlanTargets`,
   `partialPlan`):
   - The shrink pass (`ShrinkWalk`) offers every valid candidate and puts
     it back with `Shrunk`: the floor if it can shrink (`CanShrink`),
     else what an eviction or a shrink in progress leaves it
     (`InProgress`). If a victim can shrink and the preemptor fits, the
     fill-back of the plan gives the targets.
   - Else the walk of step 4 runs. If a victim could shrink, the eviction
     pass (`EvictionPassTargets`) shrinks all victims and evicts the
     targets of the walk on top, in the order of the walk, until the
     preemptor fits.
   - The fill-back of the plan (`PlanFillBack`) has the four passes of
     `partialPlan.fillBack`: A (an evicted victim keeps its floor), B (an
     evicted victim is not evicted), C (a shrunk victim keeps more, with
     the bisection), D (a victim in progress is left out).
   - The recompute after an overlap removes each target of the cycle
     whole, also a partial target (`simulateOtherPreemptions` has no
     `Reduced` copy). The fit check of the entry (`checkFits`) uses the
     `Reduced` copy.

## The target search with Fair Sharing

With `FairSharing`, the search follows `fairPreemptionStrategy`
(`FsTargets`). All Fair Sharing gates of Beta are on.

1. The candidates are the same as in the classical search (`Variant`),
   with borrowing allowed. `FsOrders` gives every order of
   `CandidatesOrdering`: the evicted Workloads first, then the other
   ClusterQueues, then the lower priority. TLC checks every order of the
   candidates with the same key.
2. The DRS of a ClusterQueue (`Share`, `CompareDRS`) is its borrowed
   quota divided by its weight. A weight of 0 with borrowed quota is
   larger than all other shares. A ClusterQueue that does not borrow has
   the share 0. The model compares the shares exactly: one resource, and
   the same lendable quota for all ClusterQueues.
3. The first pass (`FsFirst`) takes the ClusterQueue with the highest
   share (`FsNextCQ`) and its first candidate. A candidate of the
   ClusterQueue of the preemptor is always a target. If the preemptor
   fits in its nominal quota, the target is allowed too
   (`FairSharingPreemptWithinNominal`). Else the first strategy must
   pass with the share of the target ClusterQueue after the removal
   (`StrategyPasses`). A candidate that fails waits for the second pass.
4. If the first pass yielded a target of the ClusterQueue of the
   preemptor, the first pass runs again
   (`FairSharingReevaluatePreemptionCandidates`). The second pass
   (`FsSecond`) tries `LessThanInitialShare` with one candidate for each
   ClusterQueue.
5. The search takes the targets in this order until the preemptor fits
   (`FirstFit`), then does the fill-back (`FillBackFrom`).
6. The final check (`FsVerify`, `FairSharingVerifyFinalTargets`) checks
   each target of another ClusterQueue again, with all targets removed.
   If a target fails, the search has no targets. Then the search tries
   only the candidates of the ClusterQueue of the preemptor
   (`FairSharingPreemptWithinClusterQueueFallback`).
7. The entry order of the cycle (`NextIdx`, `EntryLess`): an entry whose
   ClusterQueue does not borrow first, then the lower share with the
   usage that the earlier entries booked, then the higher priority, then
   the earlier creation.

## Priority changes

The effective priority of a Workload is state (`prio`), not a constant.
Three writers change it:

- The job reconciler (`updateWorkloadPriority`) writes `spec.priority`
  and `spec.priorityClassRef` when the priority class of the Job
  changes. It does so also for a Workload with a quota reservation if
  the kind of the class stays the same. It skips a Workload with a Pod
  PriorityClass.
- The WorkloadPriorityClass reconciler writes the new value of the class
  to the Workloads of the class. With the gate
  `WorkloadPriorityClassWatchesWorkloads` (Beta, on), it also writes the
  value back after a direct edit of `spec.priority`. `UpdatePriority`
  covers both writers: each write is one `Update` call.
- With the gate `PriorityBoost` (Alpha, off), an external controller
  writes `spec.priorityBoost` (KEP-7990). `BoostPriority` is this step.

The new priority has the real effect on all readers: the entry order of
the cycle, the candidates and the variants, the preemption policies, the
Fair Sharing order, and the properties. The sticky preemptor of a
ClusterQueue does not read the priority (`stickyMatches`), so a
preemptor that gets a lower priority keeps its place at the head.
`witness-sticky-lower-priority` shows it. `IssuePreemptions` reads the
priority only for its log messages.

A change happens between two cycles, after the eviction writes of the
last cycle. This is a reduction, not a limit: a cycle uses its snapshot,
and the eviction writes and the job steps do not read the priority. So a
change in a cycle has the same effect as a change after it.

KEP-7990 accepts that two Workloads can preempt each other again and
again if an external controller changes their priorities again and
again ("The external controller sets the pace"). So `PreemptionsStop`
holds only for a finite number of changes (`PrioBudget`).
`MCPreemption.broken-priority-flapping.cfg` has no bound
(`PrioChangeAllowed <- PrioChangeAlways`), and TLC finds the loop.

The model has no step for these writers in `Controllers`:
`Controllers.tla` lists `WorkloadPriorityClassReconciler.Reconcile` as
`@not-modeled`, and this work does not change `Controllers.tla`.

## The properties

| Property | Kind | Rule | Origin |
|---|---|---|---|
| `PreemptsPerPolicy` | step property | Each eviction and each shrink request comes from a preemptor, and the policy of the ClusterQueue allows it. The property restates the API documentation, independent of `SatisfiesPolicy`. | upstream intent |
| `PreemptionsStop` | liveness, without fairness | A run has a finite number of evictions and shrink requests: no preemption loop. With priority changes, a finite number of changes starts only a finite number of preemptions. | upstream intent (issue #2821; KEP-7990 for the priority changes) |
| `ContractEvictionCompletesIfFair` | liveness | Under the fairness of the cleanup steps, an evicted Workload frees its quota. | upstream intent |
| `ContractSpec` and the contract invariants | refinement | Every step is a step of `Lifecycle`. | the three-level plan |
| `RetainedWithinFloor` | invariant | A retained count is never below `minRetainedCount`. | upstream intent (the Workload webhook, KEP-975) |
| `PartialPreemptionCompletesIfFair` | liveness | Under the fairness of `ReclaimPod`, `ReleaseReclaimedQuota` and the cleanup steps, a pending shrink frees the quota above the retained count, or the Workload is evicted or finishes. | upstream intent (`partiallyPreempt`, the integration test of PR #14590) |
| `FairTargetsJustified` | step property | With Fair Sharing, each target of another ClusterQueue of a new cycle has a reason: the preemptor stays in its nominal quota, or a configured strategy passes with all targets removed. The property restates KEP-1714 and does not use `FsTargets`. | upstream intent (KEP-1714 rules S2-a and S2-b, PR #16343) |
| `StrictFIFOOrder` | step property | With StrictFIFO, each new cycle takes the head of each ClusterQueue: the pending Workload of the highest priority, then the oldest. A Workload that does not fit blocks the Workloads behind it. | upstream intent (the API documentation of `QueueingStrategy`) |
| `InadmissibleRetriedIfFair` | liveness | Under the fairness of `RetryInadmissible`, an inadmissible Workload that fits in the free quota of the ClusterQueue leaves the inadmissible list, or the free quota becomes too small again. | upstream intent (`QueueAssociatedInadmissibleWorkloadsAfter`; the requeue after a scale-down, PR #6395) |
| `IndInv` | inductive invariant | `TypeOK`, the lemmas of the contract, the lemmas of the scheduler (`BookedLemma`, `CycleLemma`, `IssuingLemma`, `StickyLemma`, `QueueLemma`, `BulkLemma`), `ArrivalLemma` (a Workload that a user did not create is pending and has no reservation), `ElasticLemma` (the Job of a pending elastic Workload is not done), and `RetainedWithinFloor`. | model |

## The configurations

All configurations use one ResourceFlavor, counts from 1 to the largest
count, and the open finding S1 turned off (`ReserveFits <-
ReserveFitsWithTargets`), except its finding configuration. The
configurations without Fair Sharing set `FairSharing = FALSE`, so they
keep their state counts. The configurations without priority changes set
`PrioBudget = 0`, so they keep their state counts too, except the
inductive checks: their start states now have each priority of
`Priorities`. A Fair Sharing configuration with the default strategies
does not check `PreemptionsStop` (open finding P1), and
`MCPreemption.priority-cohort-any.cfg` does not check it either (open
finding P2). All configurations use BestEffortFIFO, except the
StrictFIFO configurations. The numbers are the TLC times from
`make check-ci` on 2026-12-25 (GitHub Actions;
a local run is about two times faster).

| Configuration | Bounds | Distinct states | Time | Result |
|---|---|---|---|---|
| `MCPreemption.cfg` | 1 ClusterQueue (nominal quota 2), 3 Workloads with the priorities 1, 2, 3, counts 1..2, `LowerPriority` | 15,584 | 7 s | No error: `ContractSpec`, the contract invariants, `IndInv`, `PreemptsPerPolicy`, `PreemptionsStop`, `ContractEvictionCompletesIfFair`. |
| `MCPreemption.cohort.cfg` | 2 ClusterQueues (nominal quota 1 each), 3 Workloads, `reclaimWithinCohort` and `borrowWithinCohort` `LowerPriority` | 9,820 | 5 s | No error. |
| `MCPreemption.cohort-any.cfg` | the same, `reclaimWithinCohort: Any`, `borrowWithinCohort: Never` | 7,350 | 4 s | No error. |
| `MCPreemption.three.cfg` | 3 ClusterQueues (nominal quota 2, 1, 1), 4 Workloads, counts 1..3 | 1,400,360 | 3 min 30 s | No error: the safety properties and `ContractSpec`. |
| `MCPreemption.inductive.cfg` | 2 ClusterQueues, 2 Workloads, with AdmissionChecks | 440,760 | 50 s | No error: `IndInv` is inductive. The start states have each priority of `Priorities`. |
| `MCPreemption.partial.cfg` | the bounds of `MCPreemption.cfg`, gate `PartialPreemption` on, "w1" is the elastic Workload with the floor 1 | 17,386 | 4 s | No error: the properties of `MCPreemption.cfg`, `RetainedWithinFloor`, `PartialPreemptionCompletesIfFair`. |
| `MCPreemption.partial-gate-off.cfg` | the same, gate off | 15,584 | 6 s | No error. The gate off gives the same states as `MCPreemption.cfg`. |
| `MCPreemption.partial-three.cfg` | the same, nominal quota 3, counts 1..3 | 63,562 | 20 s | No error. |
| `MCPreemption.partial-retry.cfg` | 1 ClusterQueue (nominal quota 3), 4 Workloads with the priorities 1, 2, 0, 4 (`PrioRetry`), "w1" (count 2) is elastic with the floor 1, gate on, `ShrinkRequeues <- ShrinkRequeuesAlways` | 7,384 | 6 s | No error: the properties of `MCPreemption.partial.cfg` and `InadmissibleRetriedIfFair`. |
| `MCPreemption.partial-cohort.cfg` | the bounds of `MCPreemption.cohort.cfg`, gate on, "w1" is elastic | 10,504 | 6 s | No error. |
| `MCPreemption.inductive-partial.cfg` | the bounds of `MCPreemption.inductive.cfg`, gate on, "w1" is elastic | 3,527,240 | 4 min 5 s | No error: `IndInv` is inductive. |
| `MCPreemption.fair.cfg` | Fair Sharing, 2 ClusterQueues (nominal quota 1 each), "w1" and "w3" in "a", "w2" in "b", weights 1, the default strategies, `reclaimWithinCohort: Any` | 7,308 | 3 s | No error: the properties of `MCPreemption.cfg` without `PreemptionsStop`, and `FairTargetsJustified`. |
| `MCPreemption.fair-weights.cfg` | the same, the weight of "a" is 2 | 7,246 | 3 s | No error. |
| `MCPreemption.fair-zero-weight.cfg` | the same, the weight of "b" is 0 | 7,259 | 2 s | No error. |
| `MCPreemption.fair-lender.cfg` | Fair Sharing, "a" and "b" have no nominal quota, "c" lends 4, "w1" and "w2" in "a", "w3" in "b", counts 1..3 | 40,332 | 10 s | No error. |
| `MCPreemption.fair-lender-final.cfg` | the same, `LessThanOrEqualToFinalShare` only | 33,408 | 6 s | No error: also `PreemptionsStop`. |
| `MCPreemption.fair-three.cfg` | Fair Sharing, 3 ClusterQueues (nominal quota 2, 1, 1), 4 Workloads, counts 1..2 | 223,669 | 41 s | No error: the safety properties, `ContractSpec`, `PreemptsPerPolicy`, `FairTargetsJustified`. |
| `MCPreemption.inductive-fair.cfg` | the bounds of `MCPreemption.inductive.cfg`, Fair Sharing | 440,760 | 35 s | No error: `IndInv` is inductive. |
| `MCPreemption.priority.cfg` | the bounds of `MCPreemption.cfg`, at most 2 changes of a priority to 0 or 4, gate `PriorityBoost` on | 1,228,617 | 4 min 14 s | No error: the properties of `MCPreemption.cfg`. |
| `MCPreemption.priority-cohort.cfg` | the bounds of `MCPreemption.cohort.cfg`, the same changes | 634,177 | 1 min 11 s | No error: the properties of `MCPreemption.cohort.cfg`, also `PreemptionsStop`. |
| `MCPreemption.priority-cohort-any.cfg` | the bounds of `MCPreemption.cohort-any.cfg`, the same changes | 411,531 | 1 min 19 s | No error, without `PreemptionsStop`: the changes reach the priorities of the open finding P2. |
| `MCPreemption.priority-partial.cfg` | the bounds of `MCPreemption.partial.cfg`, at most 1 change | 226,291 | 40 s | No error: the properties of `MCPreemption.partial.cfg`. |
| `MCPreemption.priority-fair.cfg` | the bounds of `MCPreemption.fair-lender-final.cfg`, at most 1 change | 361,182 | 1 min 25 s | No error: also `PreemptionsStop`. |
| `MCPreemption.inductive-priority.cfg` | the bounds of `MCPreemption.inductive.cfg`, at most 1 change of a priority to 2 | 2,599,952 | 2 min 33 s | No error: `IndInv` is inductive. |
| `MCPreemption.broken-fair-verify.cfg` | the bounds of `MCPreemption.fair-lender.cfg`, `FsVerify <- FsVerifyNone` | 2,614 | 4 s | Fails on `FairTargetsJustified`: without the final check, a target fails both strategies. |
| `MCPreemption.broken-fair-strategy.cfg` | 2 Workloads, Fair Sharing, `StrategyPasses <- StrategyAny` | 736 | 2 s | Fails on `PreemptionsStop`: "w1" and "w2" preempt each other. |
| `MCPreemption.broken-policy.cfg` | 1 ClusterQueue, 2 Workloads, `SatisfiesPolicy <- SatisfiesAny` | 102 | 2 s | Fails on `PreemptsPerPolicy`, as expected. |
| `MCPreemption.broken-loop.cfg` | the same | 1,340 | 4 s | Fails on `PreemptionsStop`: two Workloads preempt each other. |
| `MCPreemption.broken-inductive-lemma.cfg` | the same as the inductive check, `CycleLemma <- NoLemma` | 597,049 | 1 min 16 s | Fails on `IndInv`, as expected. |
| `MCPreemption.broken-inductive-elastic-lemma.cfg` | the same as the partial inductive check, `ElasticLemma <- NoLemma` | 4,721,481 | 6 min 13 s | Fails on `IndInv`: `MarkFinished` finishes an entry of the cycle. |
| `MCPreemption.broken-priority-flapping.cfg` | 1 ClusterQueue, 2 Workloads, priority changes without a bound (`PrioChangeAllowed <- PrioChangeAlways`) | 94,529 | 18 s | Fails on `PreemptionsStop`: the two Workloads preempt each other after each change (KEP-7990 accepts this). |
| `MCPreemption.broken-floor.cfg` | 2 Workloads, gate on, floor 2, `PlanFloor <- FloorBelow` | 264 | 2 s | Fails on `RetainedWithinFloor`, as expected. |
| `MCPreemption.broken-release.cfg` | 2 Workloads, gate on, `ReleasedCount <- ReleasedToTarget` | 306 | 3 s | Fails on `ContractRunOnlyWithinAdmission`: the ungater releases the quota of running Pods. |
| `MCPreemption.strict.cfg` | the bounds of `MCPreemption.cfg`, StrictFIFO | 12,068 | 5 s | No error: the properties of `MCPreemption.cfg` and `StrictFIFOOrder`. |
| `MCPreemption.strict-cohort.cfg` | the bounds of `MCPreemption.cohort.cfg`, StrictFIFO | 8,000 | 2 s | No error: the properties of `MCPreemption.cohort.cfg` and `StrictFIFOOrder`. |
| `MCPreemption.broken-strict-requeue.cfg` | 1 ClusterQueue, 2 Workloads, StrictFIFO, `NoFitToHeap <- NoFitToHeapNever` | 515 | 2 s | Fails on `StrictFIFOOrder`: a NoFit head goes to the inadmissible list, and the next Workload goes before it. |
| `MCPreemption.broken-finish-no-requeue.cfg` | the bounds of `witness-inadmissible-skip`, `FinishRequeues <- FinishRequeuesNever` | 2,528 | 3 s | Fails on `InadmissibleRetriedIfFair`: a finished Workload frees the quota, and the inadmissible Workload stays in the list. |
| `MCPreemption.broken-ungate-cap.cfg` | 2 Workloads, gate on, `UngateWithinRetained <- UngateAny` | 603 | 2 s | Fails on `PartialPreemptionCompletesIfFair`: the Job creates the evicted Pods again, and they start. |
| 19 witness configurations | 2 or 3 Workloads | 22 to 11,653 | 2 to 5 s | Each scenario is reachable: a preemptor gets its reservation, a reclaim in the Cohort, a target of `ReclaimWhileBorrowing`, a deferred entry, a target that finishes before its eviction, another ClusterQueue that borrows the freed quota, all Workloads finish, a partial preemption, a reservation next to a shrunk Workload. With Fair Sharing: a target in another ClusterQueue while the preemptor borrows (`witness-fair-preemption`), an entry before an entry of a higher priority (`witness-fair-order`), and a search whose targets the final check rejects (`witness-fair-rejected`). With priority changes: a preemption of a Workload that had a higher priority at the creation (`witness-priority-reversal`), and a sticky preemptor with a lower priority than a pending Workload (`witness-sticky-lower-priority`). The queue: a StrictFIFO head that blocks a newer Workload that fits (`witness-strict-blocks`), a reservation while an older Workload waits in the inadmissible list (`witness-inadmissible-skip`), a NoFit entry that goes back to the heap because the requeue worker ran after the pop (`witness-retry-after-pop`), a Workload of the heap that the bulk move takes to the inadmissible list (`witness-bulk-move`), and an inadmissible Workload that fits in the free quota (`witness-fit-inadmissible`). |
| `MCPreemption.finding-fit-uses-preempted-quota.cfg` | the same as `MCPreemption.three.cfg`, without the override | 29,826 | 19 s | Fails on `ContractQuotaSafety`: open finding S1. |
| `MCPreemption.finding-fair-share-loop.cfg` | the same as `MCPreemption.fair-lender.cfg` | 40,332 | 14 s | Fails on `PreemptionsStop`: open finding P1. |
| `MCPreemption.finding-reclaim-any-loop.cfg` | the same as `MCPreemption.cohort-any.cfg`, the priorities 0, 4 and 3 (`PrioLoop`) | 7,852 | 11 s | Fails on `PreemptionsStop`: open finding P2. |
| `MCPreemption.finding-shrink-stays-inadmissible.cfg` | the same as `MCPreemption.partial-retry.cfg`, without the override | 6,984 | 6 s | Fails on `InadmissibleRetriedIfFair`: open finding P3. |

`MCPreemption.cfg`, `MCPreemption.cohort.cfg`,
`MCPreemption.cohort-any.cfg`, `MCPreemption.fair-lender.cfg` and
`MCPreemption.priority-cohort.cfg` also check `InadmissibleRetriedIfFair`.
They have the gate `PartialPreemption` off, so P3 cannot occur.

The correct configurations add about 22 minutes of TLC time to
`make check` in one runner.

## The open finding S1

The scheduler checks an entry in the mode Fit in a snapshot without the
targets of the earlier entries of the cycle (`checkFits` with
`simulatePreemptions`). The targets still hold their quota until the job
reconciler releases it. A preemptor books only what it needs, so an entry
in the mode Fit can take the rest of the quota of a target, and the
Cohort is overcommitted while the target stops. The Scheduler spec has
the same finding (S1), with a Go unit test that fails at the pinned ref.
`Preemption` shows it for a reclaim in the Cohort: "w4" in "c" reclaims
"w2" (count 3) from "a", needs 2, and "w1" in "a" takes the last unit
before "w2" stops.

## The open finding P1

With Fair Sharing and the default strategies
(`LessThanOrEqualToFinalShare`, then `LessThanInitialShare`), the
preemptions can go on without an end. TLC found the loop in the setup of
`MCPreemption.fair-lender.cfg`: "c" lends 4, "w1" (count 2, priority 1)
and "w2" (count 3, priority 2) are in "a", and "w3" (count 3, priority 3)
is in "b".

1. "w1" preempts "w3" by `LessThanInitialShare`: "a" with "w1" has the
   DRS 500, and "b" has 750.
2. "w2" preempts "w1" in "a" by priority. Kueue does not compare shares
   for this preemption.
3. "w2" and "w3" both fit in the next cycle. Both ClusterQueues have the
   DRS 0, so "w3" goes first by priority and gets the quota.
4. Step 1 repeats.

This is the open upstream issue #21486 (setup 2, one Cohort). The
correct configurations with the default strategies do not check
`PreemptionsStop`. `MCPreemption.fair-lender-final.cfg` checks it with
`LessThanOrEqualToFinalShare` only, the workaround of the issue.
`MCPreemption.finding-fair-share-loop.cfg` keeps the default strategies
and must fail. The draft report is
`findings/2026-12-25-preemption-fair-share-loop.md`.

## The open finding P2

With `reclaimWithinCohort: Any`, the classical preemption can go on
without an end. The loop needs three Workloads with the priority order
w1 < w3 < w2: "w1" (count 1) and "w3" (count 2) in "a", "w2" (count 2) in
"b", a nominal quota of 1 for each ClusterQueue, and
`borrowWithinCohort: Never`. The trace of
`MCPreemption.finding-reclaim-any-loop.cfg` follows the queue of Kueue:
the queue order, the inadmissible list, and the requeue worker.

1. "w2" borrows 1 from "a". "w3" is the head of "a". It has no targets:
   it still borrows after a removal of "w2". So it goes to the
   inadmissible list (`RejectEntry`).
2. "w1" is now the head of "a". It fits in the nominal quota of "a", so
   it has the hierarchical advantage, and `Any` accepts "w2". "w1"
   preempts "w2" and stays the sticky preemptor of "a".
3. The release of "w2" sends a request to the requeue worker, and the
   worker moves "w3" back to the heap. "w1" stays the head of "a": it is
   the sticky preemptor. "w1" and "w2" both fit. "w1" goes first because
   it does not borrow, and "w2" no longer fits (`RequeueEntry`).
4. In the next cycle, "w2" has no targets ("w1" does not borrow), so it
   goes to the inadmissible list. "w3" is the head of "a". It preempts
   "w1" by priority and needs to borrow 1.
5. The release of "w1" moves "w2" back. "w2" and "w3" both fit and both
   borrow, so the higher priority goes first: "w2" gets the quota, and
   "w3" no longer fits. Then step 1 again.

TLC found it in `MCPreemption.priority-cohort-any.cfg`, after two priority
changes. The loop needs no change: `MCPreemption.finding-reclaim-any-loop.cfg`
has the priorities from the start (`PrioLoop`). The draft report is
`findings/2026-12-25-preemption-reclaim-any-loop.md`. A Go integration
test must confirm it.

Before the model of the queue, the head of a ClusterQueue was any pending
Workload. Then `MCPreemption.priority-cohort.cfg`
(`reclaimWithinCohort: LowerPriority`) failed on `PreemptionsStop` with a
false loop: the model took "w1" as the head of "a" while "w3" (a higher
priority) waited in the heap. With the queue order, the configuration
checks `PreemptionsStop` and passes. `MCPreemption.priority-cohort-any.cfg`
still does not check it, because its priority changes reach the
priorities of P2.

## The open finding P3

With partial preemption, a Workload can stay in the inadmissible list
while it fits in the free quota. The release of the quota of a shrunk
Workload does not send a request to the requeue worker. The trace of
`MCPreemption.finding-shrink-stays-inadmissible.cfg` has one ClusterQueue
with a nominal quota of 3, `withinClusterQueue: LowerPriority`, and four
Workloads: "w1" (count 2, priority 1, elastic with the floor 1), "w2"
(count 1, priority 2), "w3" (count 1, priority 0) and "w4" (count 1,
priority 4).

1. The scheduler admits "w1" and "w2". The ClusterQueue uses 3.
2. "w3" does not fit and has no targets. It goes to the inadmissible
   list.
3. "w4" shrinks "w1" to 1 Pod (`IssuePartial`). The quota stays charged.
4. "w2" finishes. The release sends a request to the requeue worker, and
   the worker moves "w3" back to the heap.
5. "w4" (the sticky preemptor) gets the free quota of "w2". "w3" does not
   fit, and goes to the inadmissible list again.
6. The job reconciler stops the second Pod of "w1", and the ungater
   lowers the admitted count of "w1" to 1 (`ReleaseReclaimedQuota`). The
   ClusterQueue uses 2 of 3, and "w3" fits.
7. Nothing sends a request to the requeue worker. "w3" stays in the
   inadmissible list until an unrelated event of the Cohort.

The code: `elasticJobUngater.releaseReclaimedQuota` lowers only
`status.admission.podSetAssignments[].count`. `WorkloadReconciler.handleUpdate`
calls `QueueAssociatedInadmissibleWorkloadsAfter` only if
`shouldRequeueInadmissibleWorkloads` is true. That function compares the
counts of `ExtractPodSetCountsFromWorkload`, which reads `spec.podSets`,
not the admission. The other branch of `handleUpdate` only updates the
cache. The draft report is
`findings/2026-12-25-preemption-shrink-stays-inadmissible.md`. A Go
integration test must confirm it.

The correct configurations with the gate on turn P3 off with
`ShrinkRequeues <- ShrinkRequeuesAlways`, or do not check
`InadmissibleRetriedIfFair`. `make findings` checks it.

## Model limits

Each limit removes behaviors, so TLC can miss an issue. Limits 3 and 6
also add behaviors: a release can count earlier than in Kueue. Limit 10
also adds behaviors: the job reconciler can finish each slot of a done
Job in any order.

1. One Cohort with one level, no borrowing limit, no lending limit, no
   Admission Fair Sharing, no configurable preemption
   (`ConfigurablePreemptions`, Alpha, off), no TAS, no
   `PrioritizePreemptorWorkloads` (Alpha, off).
2. The evictions come only from preemption. No deactivation, no deletion,
   no stop of a queue, no failed start of a Job.
3. The nomination and the processing of an entry see the current state,
   plus the usage that the earlier entries of the cycle booked. Kueue uses
   one snapshot for the cycle, so it sees a release during the cycle only
   in the next cycle.
4. No second pass, no preemption gate. (The refill pass needs Fair
   Sharing.)
5. Partial preemption: at most one Workload opts in, for the
   one elastic Job of this spec. Its `spec.parallelism` does not change.
   Its Job has at most one probe in a run: if the job reconciler deletes
   the probe, it does not create a second one. Kueue copies the
   annotation of partial preemption to the probe, but in the model the
   probe does not opt in, so the scheduler evicts it whole. The probe is
   newer than all other Workloads, and it gets the effective priority of
   the elastic Workload (Kueue copies `spec.priority`, not
   `spec.priorityBoost`). The floor is at least 1: a floor of 0 needs a second PodSet. No
   `WaitForPodsReady` (each Workload counts as ready), no MultiKueue, no
   PodDisruptionBudget (each Pod eviction succeeds).
6. A Pod that Kueue evicts leaves `running` at once, as in the contract.
   The ungater counts a terminating Pod until it is terminated, so the
   model can release the quota of a partial target earlier than Kueue.
7. Fair Sharing: one resource and one Cohort level, so the DRS is the
   borrowed quota divided by the weight. The weights are 0, 1, 2 or 4,
   so the exact comparison of the model gives the float64 order of
   Kueue. The `FairSharing*` gates of Beta are on only. No
   `FairSharingRefill` (Alpha, off) and no Fair Sharing together with
   partial preemption (the plan of PR #18851 is not merged).
8. Priority changes: at most `PrioBudget` changes in a run, to the values
   of `PrioValues`, between two cycles. No Pod PriorityClass and no
   `PrioritizePreemptorWorkloads` (Alpha, off).
9. The queue: all ClusterQueues have the same `QueueingStrategy`. A user
   creates each Workload once, in the order of `Rank`, and never deletes
   it. No requeue backoff (`requeueState`), no namespace selector, no
   inactive ClusterQueue, no second pass, no timed retry (`retryAt` needs
   `ConfigurablePreemptions`). The requeue worker runs once for all
   requests before it, and its Namespace reads do not fail. No Admission
   Fair Sharing in the queue order. The informer delivers each Workload
   event at once (`Controllers` models the informer delay).
10. The slots of the elastic Job: the model finishes the old slice for
    the probe only after the probe is admitted. The job reconciler of
    Kueue can finish it when the probe has only a reservation and waits
    for its AdmissionChecks. A step that finishes a slot of a Job with
    two slots waits until the scheduling cycle does not have the slot
    (`NotInCycle`). For a done Job, the model lets the job reconciler
    finish each slot; `ElasticJob` models the order of these finishes in
    depth. If both slots are evicted, the job reconciler finishes both,
    and the model does not create a third Workload.

## Admission Fair Sharing: design note

Admission Fair Sharing (`AdmissionFairSharing`, Beta, on;
`admissionFairSharing` in the Kueue configuration) is not in the model.
It changes two orders:

1. The order of the queue of a ClusterQueue: the LocalQueue with the
   lower past usage first (`pkg/cache/queue/afs`). The model already
   takes the head of the queue order (`HeadOf`), so it does not cover
   this order. A sound abstraction: any order of the LocalQueues in
   each pop.
2. The candidate order of the preemption in the ClusterQueue of the
   preemptor (`CandidatesOrdering`, step 2): the Workload of the
   LocalQueue with the higher usage first, before the priority. The
   candidates of each ClusterQueue are sorted, then merged
   (`sortPerClusterQueue`).

The past usage decays with time, so the model cannot track it. A sound
abstraction for item 2: a constant `LocalQueueOf(w)`, and in each search,
any order of the LocalQueues (`\E u \in [LocalQueues -> 1..N]`). Then
`Orders` and `FsOrders` compare the priority only for two Workloads of
the same LocalQueue. This adds behaviors and keeps the state space small.
The open question is whether the merge of `sortPerClusterQueue` (a
comparator that is not transitive across ClusterQueues) gives orders
that this abstraction does not cover.

## Partial preemption

At the ref, partial preemption (`PartialPreemption`, Alpha, off) applies
only to an elastic Job with WorkloadSlices and the annotation
`kueue.x-k8s.io/partial-preemption`. The flow has three steps:

1. The preemptor writes `psa.PartialPreemption.RetainedCount` and
   `PartiallyPreempted=True` in place of an eviction (`IssuePartial`,
   `partiallyPreempt`). The quota stays charged at the admitted count.
2. The job reconciler evicts the Pods above the retained count
   (`ReclaimPod`, `reconcilePartialPreemption`). The Job controller
   creates them again, but the ungater keeps them gated
   (`UngateWithinRetained`).
3. The ungater lowers `psa.Count` to the Pods that still run, but not
   below the retained count (`ReleaseReclaimedQuota`,
   `releaseReclaimedQuota`). Then the preemptor fits.

The contract got one new step for step 3: `ShrinkAdmission` in
`Lifecycle.tla`. It lowers the admitted count of an admitted slot, and
the running Pods must stay within the new count. Step 2 is the contract
step `PodFail` (a Pod that an actor deletes): its comment now names
Kueue too. The upstream evidence is PR #14590 and its integration test
"shrinks the victim to admit a preemptor, then re-grows it once the
preemptor leaves" (`test/integration/singlecluster/controller/jobs/job/
job_controller_partial_preemption_test.go`): "draining the victim's
excess Pods down to the target", then "releasing the quota by lowering
the admitted count once drained".
