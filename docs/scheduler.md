# The Scheduler subsystem

`tla-plus/Scheduler/` models the quota decision of the Kueue scheduler for
one scheduling cycle, and its effects on the Workloads. It is a spec of
level 3: it refines the contract `Lifecycle` (`ContractSpec`). The header
of `tla-plus/Scheduler/Scheduler.tla` is the reference. This page gives a
summary for a reader who learns the spec.

Kueue ref: `kubernetes-sigs/kueue` at
[`e79c27d20973ccf21853e6f220e5789a8e42dab4`](https://github.com/kubernetes-sigs/kueue/tree/e79c27d20973ccf21853e6f220e5789a8e42dab4).
Feature gates: the defaults of that ref. These gates change the
scheduler:

| Gate | State | Effect in the model |
|---|---|---|
| `PartialAdmission` | Beta, on | A PodSet with a `minCount` can get a smaller count. |
| `FlavorFungibility` | Beta, on | `whenCanBorrow` and `whenCanPreempt` select when the scan goes to the next flavor. |
| `FlavorFungibilityPreserveScanProgress` | Beta, on | The scan can start after the flavors that an earlier cycle tried (model limit 4). |
| `PrioritySortingWithinCohort` | on | The entries are sorted by the borrowing level, then by the priority. |
| `RecomputeAssignmentUponPreemptionTargetsOverlap` | Beta, on | On an overlap of the targets, the scheduler computes the assignment again. A Fit becomes a DeferredFit. |
| `PrioritizePreemptorWorkloads`, `ConfigurablePreemptionLimits`, `FairSharingRefill`, `ConcurrentAdmission` | off | Not modeled. |

## What the spec covers

- ClusterQueues in a Cohort, and a hierarchical Cohort: the quota tree of
  `pkg/cache/scheduler/resource_node.go` (`SubtreeQuota`, the local
  quota, `available`, `potentialAvailable`).
- Nominal quota, borrowing, `borrowingLimit` and `lendingLimit`.
- More than one ResourceFlavor, the flavor assigner
  (`fitsResourceQuota`, the preemption oracle, `isPreferred`,
  `shouldTryNextFlavor`) and flavor fungibility.
- Partial admission: the binary search of `PodSetReducer` over the counts
  from `minCount` to `count`.
- The decision NoFit, Fit or Preempt for each head, the order of the
  entries, and `processEntry`: the fit check with the earlier preemption
  targets removed, the reservation of capacity for a preemptor without
  candidates, the recompute on an overlap, the skip of an entry that no
  longer fits, and the booking of the usage in the snapshot.
- The admission: the scheduler assumes the Workload in the cache, and a
  separate step writes the reservation (the async admission patch).
- The Job: start with `parallelism` set to the admitted count
  (`Job.RunWithPodSetsInfo`), stop with the count restored
  (`Job.RestorePodSetsInfo`), and the Pods.

The preemption targets come from the classical target search of Kueue
(model limit 2). The search is in the shared module
`tla-plus/PreemptionTargets.tla`, and `Preemption` uses the same module.
`Setup` gives the search the real values of the preemption policies:
`withinClusterQueue` (`Never`, `LowerPriority` or
`LowerOrNewerEqualPriority`), `reclaimWithinCohort`, and
`borrowWithinCohort` with its `maxPriorityThreshold`. `Setup.rank` is the
creation order of the Workloads. The search uses it as the queue order
timestamp of `LowerOrNewerEqualPriority`.

## The target search

The preemption oracle (`PreemptionOracle.SimulatePreemption`) runs the
classical search of `Preemptor.getTargets` for one flavor and one count.
`Oracle` gives one result for each order of the candidates. A search is a
record `[w, f, n, need, req]`: the preemptor, the flavor, the count, the
resources that need preemption (`frsNeedPreemption`), and the resources
that the search must fit (the request). The spec gives the shared module
the parts that read its quota tree:

| Part | Operator | Kueue code |
|---|---|---|
| The class of the ClusterQueue of a candidate: the same ClusterQueue, the hierarchy class, the priority class, or none. The walk goes from the parent of the preemptor ClusterQueue to the root. A ClusterQueue of another subtree is a candidate only if it and each Cohort between it and the lowest common ancestor use more than their quota. The class is `hierarchy` if the preemptor has the advantage before this ancestor. | `ClassIn`, `AdvAt`, `BelowOver` | `collectHierarchicalReclaimCQs`, `collectSubtreeCQs`, `QuantitiesFitInQuota`, `IsWithinNominalInResources` |
| The bucket of a ClusterQueue of another subtree is valid while the same nodes still use more than their quota in the current snapshot. | `BucketValidIn` | `isAnyNodeBelowAncestorWithinNominal`, `advanceToEligible` |
| The preemptor fits: each resource of the request is available, and an attempt without borrowing also needs no borrowing. | `QuotaFitsIn` | `workloadQuotaFits` |
| A candidate uses at least one resource that needs preemption. | `UsesNeeded` | `WorkloadUsesResources` |
| The snapshot without the targets. | `SimRemoveIn` | `SimulateWorkloadRemoval` |

The shared module gives the variant (`classifyPreemptionVariant`), the
candidate order of the cache iterator, the attempts with and without
borrowing (`classicalPreemptionStrategy`), the walk and the fill-back.
No targets give `NoCandidates`, or `NoFit` for the call of
`canPreemptWithinClusterQueue`. A target in the same ClusterQueue gives
`Preempt`, else `Reclaim`. The oracle searches for one resource of the
flavor (`need = req = {r}`).

The planner (`nativePlanner.Plan`, `PlanOf`) computes the final targets
of an assignment in the mode `Preempt`. Its search needs preemption for
each resource in the mode `Preempt`, also `NoCandidates`
(`flavorResourcesNeedPreemption`), and it must fit all the requested
resources. If the Workload requests one resource, this search is the
search of the oracle with the same snapshot and the same order, so the
final targets are the targets of the oracle. Without final targets, the
entry is `NoCandidates`.

## More than one resource

`Setup.resources` are the resources of the one resource group, and
`Setup.request[w][r]` is the request of one Pod. The quota tree, the
usage and the snapshot are for a flavor-resource pair `<<f, r>>`
(`FRs`). The flavor assigner evaluates each requested resource of a
flavor (`ResResults`, `fitsResourceQuota`). The flavor gets the worst
preemption mode and the deepest borrowing level of its resources
(`FlavorResults`, `evaluateFlavorResources`, PR #18823). So the scarce
(dominant) resource of the Workload decides the mode of the flavor. The
fit check of `processEntry`, the booking and the reservation of
capacity use all the resources of the assignment.

The contract counts Pods. Each Pod requests at least 1 of a resource, so
the contract quota is the sum of the nominal quota of all flavors and
resources (`TotalQuota`).

## Why this level of abstraction

- A scheduling cycle is one atomic step (`Cycle`). The scheduler reads a
  snapshot, and only the scheduler adds usage to the cache. The other
  events in a cycle only free quota, and the snapshot does not see them.
  So an atomic cycle covers the quota decisions of all interleavings.
- Each component sees the current state, as in `Lifecycle`. The informer
  lag, the patch errors, deactivation and the event handler are in
  `Controllers`. `Scheduler` does not extend `Controllers`, because the
  state space of `Controllers` is large, and the quota decision does not
  need it.
- The scheduler cache is derived (rule 9): `grant[w]` and `flavor[w]` are
  the cache entry of `w`. The usage of each ClusterQueue and Cohort comes
  from the entries.
- The setup is one constant record (`Setup`): the tree, the quotas, the
  Workloads and the policies. A configuration selects one setup from
  `MCScheduler.tla`.

## Variables: the facts that Kueue tracks

| Variable | Fact |
|---|---|
| `reserved[w]` | `w` has `QuotaReserved` (the admission patch committed). |
| `admission[w]` | The Pod count in `status.admission` of `w`. |
| `evicted[w]` | `w` has `Evicted=True`. |
| `finished[w]` | `w` has `Finished=True`. |
| `suspended[w]` | The Job of `w` is suspended. |
| `jobDone[w]` | The Job of `w` is complete. |
| `parallelism[w]` | `spec.parallelism` of the Job of `w`. |
| `running[w]` | The running Pods of the Job of `w`. |
| `grant[w]` | The Pod count of the cache entry of `w` (0 if no entry). |
| `flavor[w]` | The ResourceFlavors of the cache entry of `w`, in PodSet order. |

## Actions: the possible next events

| Action | Kueue event |
|---|---|
| `Cycle` | One scheduling cycle: the heads, the nomination, the order, `processEntry` for each entry. The scheduler assumes each entry in the mode Fit in the cache. |
| `Patch(w)` | The async admission patch of `w` commits: `QuotaReserved` and `status.admission`. |
| `Evict(w)` | A preemption or another eviction of `w` (only with `Setup.evictions`). |
| `StartJob(w)`, `StopJob(w)` | The job reconciler starts or stops the Job, and sets or restores `parallelism`. |
| `PodStart(w)`, `PodStop(w)`, `JobComplete(w)` | The Pods and the Job controller. |
| `ReleaseAfterEviction(w)`, `MarkFinished(w)` | The quota of `w` becomes free, and the cache entry goes away. |
| `Terminate` | All Workloads are finished: the model stutters (rule 15). |

## Properties

| Property | Kind | Rule |
|---|---|---|
| `CohortQuotaSafety` | invariant | The cache usage of the ClusterQueues of a tree is never more than the subtree quota of the root. |
| `BorrowingLimitSafety` | invariant | A node never uses more than its subtree quota plus its `borrowingLimit`. |
| `LendingLimitSafety` | invariant | The other ClusterQueues of a tree never use the quota that a ClusterQueue does not lend (`nominal - lendingLimit`). |
| `GrantWithinBounds` | invariant | A cache entry has a flavor and a count from `minCount` to `count`. |
| `CacheCoversReservations` | invariant | The cache has an entry with the admitted count for each reservation that is not finished. A finished Workload has no entry. |
| `IndInv` | inductive invariant | The contract lemmas, the two lemmas above, and the three quota rules. |
| The contract | refinement and invariants | `ContractSpec`, `QuotaSafety`, `CapacitySafety`, `RunOnlyWithinAdmission`, `RunOnlyWhenAdmitted`, `ConditionsConsistent`, `FinishedIsTerminal`, `UnchargeOnlyWhenDrained`, `Progress`. |

## Quota decisions with a stale Workload copy

`MCControllers.scheduler-copy.cfg` checks the quota decision of a single
ClusterQueue with one unit of quota. `Pop` and `RejectNoFit` read the queue
head and the cache snapshot. `Assume` charges the cache before the patch
commits. A finish write can make the Workload copy stale.

The witness `witness-rejection-on-stale-quota` reaches a NoFit decision
after the first Workload finishes in the API. Its event has yet to reach
the cache. The correct configuration checks that both Workloads finish.
The variant `broken-scheduler-reads-finished` uses current API state for
the finish. When the scheduler assumes the second Workload, the cache
exceeds the quota.

This case uses one flavor, fixed counts and successful admission patches.
The quota tree, preemption and multiple PodSets stay in the Scheduler
configurations.

## The change of the contract

Partial admission needed a change of `Lifecycle`:

- The new operator `MinCount(w)` is the smallest count that the scheduler
  can admit. It is `count[w]` by default, so the other specs do not
  change. A configuration with partial admission replaces it
  (`MinCount <- [Lifecycle] MinCountOf`).
- A reservation can have an admission from `MinCount(w)` to `count[w]`.
- `StartJob` sets `parallelism` to the admitted count, and `StopJob`
  restores the count, for a Workload that is not an elastic slot.
- `TypeOK` and `AdmissionLemma` allow and check the new values.
- New configurations: `MCLifecycle.partial.cfg`,
  `MCLifecycle.inductive-partial.cfg` and
  `MCLifecycle.witness-partial-run.cfg`.

## Configurations

The setups are in `MCScheduler.tla`:

- `SetupFlat`: one Cohort with `cqA` and `cqB`, two flavors, three
  Workloads. `cqA` has a `borrowingLimit` for `f1`, preempts in its queue
  and reclaims any borrowed quota. `cqB` lends nothing for `f1`, cannot
  borrow `f2`, and can preempt while it borrows. `w1` can get a partial
  admission.
- `SetupThree`: one Cohort with three ClusterQueues and one flavor. The
  setup of the finding S1.
- `SetupTree`: a hierarchical Cohort with a Cohort that has its own
  quota and a Cohort with a `borrowingLimit`.
- `SetupRes`: two resources (`cpu` and `mem`), one Cohort with `cqA`
  (2 cpu, 2 mem) and `cqB` (1 cpu, 1 mem, no Workloads), one flavor.
  `w1` (1 cpu, 2 mem), `w2` (1 cpu, 1 mem, count 2, minCount 1) and `w3`
  (1 cpu, no mem) are in `cqA`. `SetupResLend` gives `cqB` 2 cpu.
  `SetupResInd` has only `w1` and `w2`, for the inductive check.
- `SetupPolicies`: one Cohort with `cqA` and `cqB`, one flavor, nominal
  1 each. `cqA` preempts in its queue with `LowerOrNewerEqualPriority`.
  `cqB` reclaims and preempts while it borrows, with a
  `maxPriorityThreshold` of 0. `w2` (`cqA`, 2 Pods) can borrow the quota
  of `cqB`. Then `w1` (`cqA`, the same priority, older) can preempt it,
  and the threshold keeps `w2` from the borrowing preemption of `w3`
  (`cqB`, a higher priority).

| Configuration | Setup | Distinct states | Result |
|---|---|---|---|
| `MCScheduler.cfg` | `SetupFlat`, with evictions | 6,620 | No error: 5 Scheduler invariants, `IndInv`, the contract invariants, `ContractSpec` and 2 step properties. |
| `MCScheduler.three.cfg` | `SetupThree` | 40,900 | No error. |
| `MCScheduler.tree.cfg` | `SetupTree` | 2,720 | No error. |
| `MCScheduler.policies.cfg` | `SetupPolicies` | 1,175 | No error. |
| `MCScheduler.resources.cfg` | `SetupRes` | 2,720 | No error. |
| `MCScheduler.inductive-resources.cfg` | `SetupResInd` | 3,828 start states | No error: `IndInv` is inductive with two resources. |
| `MCScheduler.progress.cfg` | `SetupFlat`, no evictions, `FairSpec` | 424 | No error: `ContractProgress`. |
| `MCScheduler.inductive.cfg` | `SetupFlat` with 2 Workloads | 5,368 start states | No error: `IndInv` is inductive. |
| 6 broken configurations | `SetupFlat`, `SetupInd` or `SetupRes` | 2 to 34,549 | Each fails on its own property, as expected. `broken-inductive-lemma` removes the lemma `GrantWithinBounds`. `broken-one-resource` checks only the quota of cpu (`CheckedRes <- CheckedResCpu`). |
| 12 witness configurations | `SetupFlat`, `SetupTree`, `SetupPolicies`, `SetupRes` or `SetupResLend` | 2 to 49 | Each scenario is reachable: borrowing, partial admission, the second flavor, a Job that runs with a partial admission, a Cohort that borrows from its parent, two admissions in one cycle, a reclaim with a hierarchical advantage (`witness-hierarchy-target`), a target of the same priority that is newer (`witness-newer-equal`), a candidate that the `maxPriorityThreshold` keeps from the borrowing preemption (`witness-threshold-block`), a preemption for memory while the cpu fits (`witness-preempt-other-fits`), final targets of the planner that differ from the targets of the oracle of one resource (`witness-planner-targets`), and a Workload with a lower priority that is not a candidate, because it requests no memory (`witness-unused-resource`). |
| `MCScheduler.finding-fit-after-other-preemptions.cfg` | `SetupThree`, S1 on | 12 | Fails on `CohortQuotaSafety`, as expected. |

## Two independent PodSets

`MCScheduler.two-podsets.cfg` checks two PodSets in one Workload. Each
PodSet needs one CPU. The ClusterQueue has one CPU in each of two flavors.

The scheduler assigns the PodSets in order. The first assignment uses
quota in the snapshot for the second check (`WithFirstPodSet`). The
scheduler admits the Workload only if both PodSets fit. Cache accounting
uses the flavor of each PodSet. The Lifecycle projection uses their total
count.

- `witness-split-podset-reservation` reaches one reservation with a
  different flavor for each PodSet.
- `witness-second-podset-blocked` reaches a state where an assumed or
  reserved Workload holds one CPU. The first PodSet fits, and the second
  has no quota left.
- `broken-ignores-first-podset` makes both PodSets check the same snapshot.
  It violates `TwoPodSetNominationsFit`.
- `inductive-two-podsets` checks that each step keeps `IndInv`.

## Open finding S1

`FitsRemoves`: the fit check of an entry in the mode Fit also removes the
targets of the earlier entries of the cycle
(`simulatePreemptions`). A preemptor books only its own usage, but the
later entries see the full usage of its victim as free. With three
ClusterQueues, two Fit entries can then use the quota that the victim
still holds:

1. The scheduler admits `x` (2 cpu) in `cqA`. The Cohort has 4 cpu.
2. In one cycle, `e1` (`cqA`, 1 cpu) preempts `x`, and books 1 cpu.
3. `e0` (`cqB`, 1 cpu) fits with `x` removed. The scheduler admits it.
4. `e2` (`cqC`, 2 cpu) fits with `x` removed. The scheduler admits it.
5. The cache charges `x`, `e0` and `e2`: 5 cpu of 4.

A Go unit test at the pinned ref gives the same result. The draft report
is `findings/2026-12-24-scheduler-fit-after-other-preemptions.md`. The
correct configurations turn S1 off with `FitsRemovesIfPreempting`, and
`make findings` checks it.

## Model limits

The header of `Scheduler.tla` lists them. In short:

1. One resource group. The group can have more than one resource. All
   ClusterQueues list the flavors in the same order. The two-PodSet case
   has one ClusterQueue and no Cohort. The PodSets are separate groups
   with fixed counts and the same resource requests per Pod. This case
   has no preemption, partial admission or saved flavor scan state.
2. The preemption targets come from the classical search, with the
   policies of `Setup`. The queue order timestamp is the creation order
   (`Setup.rank`), because the spec has no eviction by a PodsReady
   timeout or an AdmissionCheck. Not modeled: fair sharing, partial
   preemption and priority changes. Every order of the candidates with
   the same key is possible. With more than one resource, the search of
   the planner takes its own order: a superset of the code.
3. The heads are any set with at most one Workload for each ClusterQueue.
   The FIFO timestamps are free.
4. The flavor scan state is free (a superset of the code).
5. Not modeled: fair sharing, TAS, DRA, second passes, Concurrent
   Admission, elastic jobs, AdmissionChecks, deactivation, Workload
   deletion, WaitForPodsReady, preemption limits, the refill pass, and a
   failed admission patch. With fair sharing, Kueue orders the entries by
   the DRS with the hierarchical tournament (`fairSharingIterator`). This
   spec has only the classical order (`Orders`). `Preemption` models the
   tournament for one Cohort level (`NextIdx`, `docs/preemption.md`).
   The tournament of a hierarchical Cohort compares the DRS of a subtree
   at each level, with the lendable quota of that level, so the model
   needs a rational DRS for each node of the tree. Admission Fair Sharing
   changes only the order of the queue of a ClusterQueue, and limit 3
   covers it.
6. A Job cannot fail to start, and the LocalQueue is never stopped.

## Operators that other specs can share

The target search is shared: `tla-plus/PreemptionTargets.tla`. These
operators are local to `Scheduler.tla` now (rule 4). Move them to a
shared module when a second spec uses them, for example `Preemption`
with a hierarchical Cohort:

- The quota tree: `SQ`, `LQ`, `PotentialAvailable`, `NodeUsage`,
  `LocalAvailable`, `ParentShare`, `AvailableOf`, `Available`,
  `BorrowingWith`, `LowestSubtree`.
- The snapshot: `CacheUsage`, `SimRemove`.
- The classes of the hierarchy: `ClassIn`, `AdvAt`, `BelowOver`,
  `BucketValidIn`.
- The pattern of one `Setup` record for each configuration.
