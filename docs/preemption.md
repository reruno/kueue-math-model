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
| `count`, `reserved`, `admission`, `admitted`, `evicted`, `finished` | The Workload, as in `Lifecycle`. |
| `retained` | `psa.partialPreemption.retainedCount` of the Workload: the count that a partial preemption asked for; 0 if unset. It goes with `status.admission`. |
| `suspended`, `running`, `jobDone` | The Job and its Pods, as in `Lifecycle`. Each Workload has its own `batch/v1` Job. For the elastic Workload, `running` counts only the Pods without the scheduling gate. |
| `cycle` | The entries of the scheduling cycle that the scheduler did not process yet, in the entry order. An entry is a record: the Workload, the mode `Fit`, and the target map of the nomination. |
| `booked` | The entries of the cycle that booked their usage in the snapshot without a reservation (`bookUsage`): a preemptor, or an entry that waits for the preemptions of an earlier entry. |
| `cyclePreempted` | The target map of the entries of the cycle (`preemptedWorkloads`). |
| `issuing`, `issuer` | The writes of `IssuePreemptions` that are not done (a target map), and their preemptor. |
| `sticky` | For each ClusterQueue, the preemptor that the queue keeps at the head (`preemptorWorkload`, BestEffortFIFO). |

The constants give the bounds: the Workloads, the ClusterQueues
(`CQs`, `CQOf`, `Nominal`), the priorities (`Prio`), the creation order
(`Rank`), the largest count, and the three preemption policies of the
ClusterQueues (`WithinCQPolicy`, `ReclaimPolicy`, `BorrowPolicy` and
`BorrowMaxPriority`). All ClusterQueues have the same policies. Three
constants are for Fair Sharing: `FairSharing` (on or off), the weight of
each ClusterQueue (`Weight`, `fairSharing.weight`), and the strategies
(`FsStrategies`, `fairSharing.preemptionStrategies`). Three
constants are for partial preemption: the gate (`PartialPreemption`), the
elastic Workload that opts in (`Elastic`, or `"none"`), and its floor
(`MinRetained`, `minRetainedCount`).

The elastic Workload is the one slot of the elastic Job of the contract
(`ElasticSlices <- <<Elastic>>`). Its Job does not scale, so the contract
facts `count` and `parallelism` stay equal, as for the other Jobs.

## The steps

| Step | Kueue event | Code |
|---|---|---|
| `StartCycle` | The scheduler takes at most one head of each ClusterQueue (always the pending preemptor of a ClusterQueue), nominates each head (the flavor assigner, then the target search for a head that does not fit), and orders the entries. With Fair Sharing, the entries keep the queue order, and each step below takes the winner of the tournament (`NextIdx`). | `Scheduler.schedule`, `Scheduler.nominate`, `compareEntries`, `fairSharingIterator.pop` |
| `ReserveEntry` | An entry that fits gets its quota reservation. | `Scheduler.admit` |
| `PreemptEntry` | An entry with targets books its usage, and the queue keeps it as the preemptor. If its targets overlap the targets of an earlier entry, the scheduler searches again without those targets. | `processEntry`, `updateAssignmentIfNeeded`, `issuePreemptions` |
| `DeferEntry` | The targets overlap, and the entry fits after the earlier preemptions. It books its usage and waits. | `deferUntilPreemptionsComplete` |
| `RequeueEntry` | NoFit, no candidates, no targets after the recompute, or the entry no longer fits after the earlier entries of the cycle. | `blockPreempt`, `skipOverlappingOrNoLongerFits` |
| `IssueEviction(t)` | One eviction write of the preemptor. | `Preemptor.IssuePreemptions`, `workload.Evict` |
| `SkipEviction(t)` | The target finished before its eviction write. | `Preemptor.IssuePreemptions` |
| `IssuePartial(t)` | One partial preemption write: the retained count (only lower) and `PartiallyPreempted=True`. The quota stays charged. | `Preemptor.partiallyPreempt`, `setRetainedCount` |
| `ReclaimPod(w)` | The job reconciler evicts one Pod above the retained count (contract: `PodFail`). | `JobReconciler.reconcilePartialPreemption`, `PodsAboveTargets`, `evictPodForReclaim` |
| `ReleaseReclaimedQuota(w)` | The ungater lowers the admitted count to the running Pods, not below the retained count (contract: `ShrinkAdmission`). | `elasticJobUngater.releaseReclaimedQuota` |
| The job steps | The contract steps of the job reconciler and the Job controller: start, stop, release after the eviction, Pods, completion, `Finished`. `PodStart` of the elastic Workload has the cap of the ungater: no Pod above the retained count (`UngateWithinRetained`). | `JobReconciler`, `elasticJobUngater.podsToUngate` |

## The target search

The search follows the classical algorithm of `Preemptor.getTargets` with
the cache iterator (`ClassicalPreemptionCandidateOrderCache`, Beta, on).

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

## The properties

| Property | Kind | Rule | Origin |
|---|---|---|---|
| `PreemptsPerPolicy` | step property | Each eviction and each shrink request comes from a preemptor, and the policy of the ClusterQueue allows it. The property restates the API documentation, independent of `SatisfiesPolicy`. | upstream intent |
| `PreemptionsStop` | liveness, without fairness | A run has a finite number of evictions and shrink requests: no preemption loop. | upstream intent (issue #2821) |
| `ContractEvictionCompletesIfFair` | liveness | Under the fairness of the cleanup steps, an evicted Workload frees its quota. | upstream intent |
| `ContractSpec` and the contract invariants | refinement | Every step is a step of `Lifecycle`. | the three-level plan |
| `RetainedWithinFloor` | invariant | A retained count is never below `minRetainedCount`. | upstream intent (the Workload webhook, KEP-975) |
| `PartialPreemptionCompletesIfFair` | liveness | Under the fairness of `ReclaimPod`, `ReleaseReclaimedQuota` and the cleanup steps, a pending shrink frees the quota above the retained count, or the Workload is evicted or finishes. | upstream intent (`partiallyPreempt`, the integration test of PR #14590) |
| `FairTargetsJustified` | step property | With Fair Sharing, each target of another ClusterQueue of a new cycle has a reason: the preemptor stays in its nominal quota, or a configured strategy passes with all targets removed. The property restates KEP-1714 and does not use `FsTargets`. | upstream intent (KEP-1714 rules S2-a and S2-b, PR #16343) |
| `IndInv` | inductive invariant | `TypeOK`, the lemmas of the contract, the lemmas of the scheduler (`BookedLemma`, `CycleLemma`, `IssuingLemma`, `StickyLemma`), `ElasticLemma` (the Job of a pending elastic Workload is not done), and `RetainedWithinFloor`. | model |

## The configurations

All configurations use one ResourceFlavor, counts from 1 to the largest
count, and the open finding S1 turned off (`ReserveFits <-
ReserveFitsWithTargets`), except its finding configuration. The
configurations without Fair Sharing set `FairSharing = FALSE`, so they
keep their state counts. A Fair Sharing configuration with the default
strategies does not check `PreemptionsStop` (open finding P1). The numbers
are the TLC times from `make check-ci` on 2026-12-24 (GitHub Actions; a
local run is about two times faster).

| Configuration | Bounds | Distinct states | Time | Result |
|---|---|---|---|---|
| `MCPreemption.cfg` | 1 ClusterQueue (nominal quota 2), 3 Workloads with the priorities 1, 2, 3, counts 1..2, `LowerPriority` | 5,941 | 3 s | No error: `ContractSpec`, the contract invariants, `IndInv`, `PreemptsPerPolicy`, `PreemptionsStop`, `ContractEvictionCompletesIfFair`. |
| `MCPreemption.cohort.cfg` | 2 ClusterQueues (nominal quota 1 each), 3 Workloads, `reclaimWithinCohort` and `borrowWithinCohort` `LowerPriority` | 5,418 | 3 s | No error. |
| `MCPreemption.cohort-any.cfg` | the same, `reclaimWithinCohort: Any`, `borrowWithinCohort: Never` | 5,780 | 3 s | No error. |
| `MCPreemption.three.cfg` | 3 ClusterQueues (nominal quota 2, 1, 1), 4 Workloads, counts 1..3 | 729,403 | 1 min 41 s | No error: the safety properties and `ContractSpec`. |
| `MCPreemption.inductive.cfg` | 2 ClusterQueues, 2 Workloads, with AdmissionChecks | 33,476 | 14 s | No error: `IndInv` is inductive. |
| `MCPreemption.partial.cfg` | the bounds of `MCPreemption.cfg`, gate `PartialPreemption` on, "w1" is the elastic Workload with the floor 1 | 7,041 | 4 s | No error: the properties of `MCPreemption.cfg`, `RetainedWithinFloor`, `PartialPreemptionCompletesIfFair`. |
| `MCPreemption.partial-gate-off.cfg` | the same, gate off | 5,941 | 4 s | No error. The gate off gives the same states as `MCPreemption.cfg`. |
| `MCPreemption.partial-three.cfg` | the same, nominal quota 3, counts 1..3 | 27,274 | 8 s | No error. |
| `MCPreemption.partial-cohort.cfg` | the bounds of `MCPreemption.cohort.cfg`, gate on, "w1" is elastic | 6,334 | 3 s | No error. |
| `MCPreemption.inductive-partial.cfg` | the bounds of `MCPreemption.inductive.cfg`, gate on, "w1" is elastic | 266,412 | 34 s | No error: `IndInv` is inductive. |
| `MCPreemption.fair.cfg` | Fair Sharing, 2 ClusterQueues (nominal quota 1 each), "w1" and "w3" in "a", "w2" in "b", weights 1, the default strategies, `reclaimWithinCohort: Any` | 5,741 | 4 s | No error: the properties of `MCPreemption.cfg` without `PreemptionsStop`, and `FairTargetsJustified`. |
| `MCPreemption.fair-weights.cfg` | the same, the weight of "a" is 2 | 6,843 | 3 s | No error. |
| `MCPreemption.fair-zero-weight.cfg` | the same, the weight of "b" is 0 | 6,869 | 4 s | No error. |
| `MCPreemption.fair-lender.cfg` | Fair Sharing, "a" and "b" have no nominal quota, "c" lends 4, "w1" and "w2" in "a", "w3" in "b", counts 1..3 | 21,267 | 8 s | No error. |
| `MCPreemption.fair-lender-final.cfg` | the same, `LessThanOrEqualToFinalShare` only | 16,569 | 6 s | No error: also `PreemptionsStop`. |
| `MCPreemption.fair-three.cfg` | Fair Sharing, 3 ClusterQueues (nominal quota 2, 1, 1), 4 Workloads, counts 1..2 | 148,585 | 28 s | No error: the safety properties, `ContractSpec`, `PreemptsPerPolicy`, `FairTargetsJustified`. |
| `MCPreemption.inductive-fair.cfg` | the bounds of `MCPreemption.inductive.cfg`, Fair Sharing | 33,476 | 13 s | No error: `IndInv` is inductive. |
| `MCPreemption.broken-fair-verify.cfg` | the bounds of `MCPreemption.fair-lender.cfg`, `FsVerify <- FsVerifyNone` | 755 | 4 s | Fails on `FairTargetsJustified`: without the final check, a target fails both strategies. |
| `MCPreemption.broken-fair-strategy.cfg` | 2 Workloads, Fair Sharing, `StrategyPasses <- StrategyAny` | 498 | 3 s | Fails on `PreemptionsStop`: "w1" and "w2" preempt each other. |
| `MCPreemption.broken-policy.cfg` | 1 ClusterQueue, 2 Workloads, `SatisfiesPolicy <- SatisfiesAny` | 70 | 3 s | Fails on `PreemptsPerPolicy`, as expected. |
| `MCPreemption.broken-loop.cfg` | the same | 680 | 3 s | Fails on `PreemptionsStop`: two Workloads preempt each other. |
| `MCPreemption.broken-inductive-lemma.cfg` | the same as the inductive check, `CycleLemma <- NoLemma` | 42,725 | 25 s | Fails on `IndInv`, as expected. |
| `MCPreemption.broken-inductive-elastic-lemma.cfg` | the same as the partial inductive check, `ElasticLemma <- NoLemma` | 331,693 | 40 s | Fails on `IndInv`: `MarkFinished` finishes an entry of the cycle. |
| `MCPreemption.broken-floor.cfg` | 2 Workloads, gate on, floor 2, `PlanFloor <- FloorBelow` | 177 | 2 s | Fails on `RetainedWithinFloor`, as expected. |
| `MCPreemption.broken-release.cfg` | 2 Workloads, gate on, `ReleasedCount <- ReleasedToTarget` | 207 | 2 s | Fails on `ContractRunOnlyWithinAdmission`: the ungater releases the quota of running Pods. |
| `MCPreemption.broken-ungate-cap.cfg` | 2 Workloads, gate on, `UngateWithinRetained <- UngateAny` | 337 | 3 s | Fails on `PartialPreemptionCompletesIfFair`: the Job creates the evicted Pods again, and they start. |
| 12 witness configurations | 2 or 3 Workloads | 18 to 4,805 | 1 to 5 s | Each scenario is reachable: a preemptor gets its reservation, a reclaim in the Cohort, a target of `ReclaimWhileBorrowing`, a deferred entry, a target that finishes before its eviction, another ClusterQueue that borrows the freed quota, all Workloads finish, a partial preemption, a reservation next to a shrunk Workload. With Fair Sharing: a target in another ClusterQueue while the preemptor borrows (`witness-fair-preemption`), an entry before an entry of a higher priority (`witness-fair-order`), and a search whose targets the final check rejects (`witness-fair-rejected`). |
| `MCPreemption.finding-fit-uses-preempted-quota.cfg` | the same as `MCPreemption.three.cfg`, without the override | 32,329 | 20 s | Fails on `ContractQuotaSafety`: open finding S1. |
| `MCPreemption.finding-fair-share-loop.cfg` | the same as `MCPreemption.fair-lender.cfg` | 21,267 | 6 s | Fails on `PreemptionsStop`: open finding P1. |

The correct configurations add about 4.5 minutes of TLC time to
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

## Model limits

Each limit removes behaviors, so TLC can miss an issue. Limits 3 and 6
also add behaviors: a release can count earlier than in Kueue.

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
5. Partial preemption: at most one Workload opts in, because the
   contract has one elastic Job. Its Job has one slot and does not
   scale, so a shrunk Workload does not grow back (no scale-up slice).
   The floor is at least 1: a floor of 0 needs a second PodSet. No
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

## Admission Fair Sharing: design note

Admission Fair Sharing (`AdmissionFairSharing`, Beta, on;
`admissionFairSharing` in the Kueue configuration) is not in the model.
It changes two orders:

1. The order of the queue of a ClusterQueue: the LocalQueue with the
   lower past usage first (`pkg/cache/queue/afs`). The model already
   takes any pending Workload as the head of a ClusterQueue
   (`HeadSets`), so it already covers this order.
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
