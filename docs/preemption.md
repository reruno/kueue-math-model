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

## The level of detail

`Preemption` refines `Lifecycle` directly, as `Controllers` does. It is
not built on `Controllers`: each step sees the current state of the API
server, as in `Lifecycle`. So the spec does not repeat the findings of
`Controllers` about writes from an old copy (5, 10, 12, 13 and 14).

The quota of the contract is the sum of the nominal quotas of the
ClusterQueues. All ClusterQueues form one Cohort with one level, and no
ClusterQueue has a borrowing limit or a lending limit, so the Cohort can
lend all unused quota.

## The state

| Variable | Fact |
|---|---|
| `count`, `reserved`, `admission`, `admitted`, `evicted`, `finished` | The Workload, as in `Lifecycle`. |
| `suspended`, `running`, `jobDone` | The Job and its Pods, as in `Lifecycle`. Each Workload has its own `batch/v1` Job. |
| `cycle` | The entries of the scheduling cycle that the scheduler did not process yet, in the entry order. An entry is a record: the Workload, the mode `Fit`, and the targets of the nomination. |
| `booked` | The entries of the cycle that booked their usage in the snapshot without a reservation (`bookUsage`): a preemptor, or an entry that waits for the preemptions of an earlier entry. |
| `cyclePreempted` | The targets of the entries of the cycle (`preemptedWorkloads`). |
| `issuing`, `issuer` | The eviction writes of `IssuePreemptions` that are not done, and their preemptor. |
| `sticky` | For each ClusterQueue, the preemptor that the queue keeps at the head (`preemptorWorkload`, BestEffortFIFO). |

The constants give the bounds: the Workloads, the ClusterQueues
(`CQs`, `CQOf`, `Nominal`), the priorities (`Prio`), the creation order
(`Rank`), the largest count, and the three preemption policies of the
ClusterQueues (`WithinCQPolicy`, `ReclaimPolicy`, `BorrowPolicy` and
`BorrowMaxPriority`). All ClusterQueues have the same policies.

## The steps

| Step | Kueue event | Code |
|---|---|---|
| `StartCycle` | The scheduler takes one head of each ClusterQueue, nominates each head (the flavor assigner, then the target search for a head that does not fit), and orders the entries. | `Scheduler.schedule`, `Scheduler.nominate`, `compareEntries` |
| `ReserveEntry` | An entry that fits gets its quota reservation. | `Scheduler.admit` |
| `PreemptEntry` | An entry with targets books its usage, and the queue keeps it as the preemptor. If its targets overlap the targets of an earlier entry, the scheduler searches again without those targets. | `processEntry`, `updateAssignmentIfNeeded`, `issuePreemptions` |
| `DeferEntry` | The targets overlap, and the entry fits after the earlier preemptions. It books its usage and waits. | `deferUntilPreemptionsComplete` |
| `RequeueEntry` | NoFit, no candidates, no targets after the recompute, or the entry no longer fits after the earlier entries of the cycle. | `blockPreempt`, `skipOverlappingOrNoLongerFits` |
| `IssueEviction(t)` | One eviction write of the preemptor. | `Preemptor.IssuePreemptions`, `workload.Evict` |
| `SkipEviction(t)` | The target finished before its eviction write. | `Preemptor.IssuePreemptions` |
| The job steps | The contract steps of the job reconciler and the Job controller: start, stop, release after the eviction, Pods, completion, `Finished`. | `JobReconciler` |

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
4. `WalkFrom` takes the valid candidates (`Valid`, from
   `advanceToEligible`) until the preemptor fits (`workloadQuotaFits`).
   `FillBackFrom` then puts targets back from the second-to-last one
   (`fillBackWorkloads`).

## The properties

| Property | Kind | Rule | Origin |
|---|---|---|---|
| `PreemptsPerPolicy` | step property | Each eviction comes from a preemptor, and the policy of the ClusterQueue allows it. The property restates the API documentation, independent of `SatisfiesPolicy`. | upstream intent |
| `PreemptionsStop` | liveness, without fairness | A run has a finite number of evictions: no preemption loop. | upstream intent (issue #2821) |
| `ContractEvictionCompletesIfFair` | liveness | Under the fairness of the cleanup steps, an evicted Workload frees its quota. | upstream intent |
| `ContractSpec` and the contract invariants | refinement | Every step is a step of `Lifecycle`. | the three-level plan |
| `IndInv` | inductive invariant | `TypeOK`, the lemmas of the contract and the lemmas of the scheduler (`BookedLemma`, `CycleLemma`, `IssuingLemma`, `StickyLemma`). | model |

## The configurations

RESULTS

## Model limits

Each limit removes behaviors, so TLC can miss an issue:

1. One Cohort with one level, no borrowing limit, no lending limit, no
   Fair Sharing, no Admission Fair Sharing, no configurable preemption
   (`ConfigurablePreemptions`, Alpha, off), no TAS, no
   `PrioritizePreemptorWorkloads` (Alpha, off).
2. The evictions come only from preemption. No deactivation, no deletion,
   no stop of a queue, no failed start of a Job.
3. The key "borrows" of the entry order is exact for an entry that fits.
   For an entry that needs preemption, the model takes both values.
4. The nomination and the processing of an entry see the current state,
   plus the usage that the earlier entries of the cycle booked. Kueue uses
   one snapshot for the cycle, so it sees a release during the cycle only
   in the next cycle.
5. No refill pass, no second pass, no preemption gate.
6. No partial preemption. See the next section.

## Partial preemption: not modeled yet

At the ref, partial preemption (`PartialPreemption`, Alpha, off) applies
only to an elastic Job with WorkloadSlices and the annotation
`kueue.x-k8s.io/partial-preemption`. The preemptor lowers
`psa.PartialPreemption.RetainedCount` of an admitted PodSet in place of an
eviction (`partiallyPreempt`). Then the job reconciler evicts the Pods
above the retained count (`reconcilePartialPreemption`), and the elastic
ungater lowers `psa.Count` when the Pods are gone
(`releaseReclaimedQuota`).

The contract has no step for this. It needs two new steps:

- a Kueue eviction of one Pod of a running Job (`ReclaimPod`);
- a shrink of the admission of a Workload with a reservation, down to the
  running Pods (`ShrinkAdmission`).

`Lifecycle!CanResize` does not cover it: it changes `count`, not the
admission. The model of the partial plan (`partialPlan`: the shrink pass,
the eviction pass and the fill-back) also needs the elastic slots of
`ElasticJob`. This is the next step for this spec.
