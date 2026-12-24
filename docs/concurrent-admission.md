# Concurrent Admission in the model

Status: in use in `tla-plus/ConcurrentAdmission/`. Kueue ref:
`e79c27d20973ccf21853e6f220e5789a8e42dab4`. Feature gate:
`ConcurrentAdmission` (Alpha, off by default at that ref). The spec models
the gate as on, because the subsystem exists only with the gate.

## What the feature does

A ClusterQueue with `spec.concurrentAdmissionPolicy` does not admit its
Workloads directly. Each Workload of the ClusterQueue is a Parent
Workload. The variant controller
(`pkg/controller/concurrentadmission`) creates one Variant Workload for
each ResourceFlavor of the first ResourceGroup. A Variant is a copy of the
Parent that can use only its own flavor (the annotation
`kueue.x-k8s.io/workload-allowed-resource-flavors`). The Variants compete
for quota in the Kueue scheduler. The Parent never goes to the queue, and
the scheduler cache never charges it.

When a Variant is admitted, the variant controller copies its admission
to the Parent (`syncAdmissionStatus`). The job reconciler then starts the
Job of the Parent. The variant controller deactivates the other Variants
(`deactivateVariants`):

- `TryPreferredFlavors` (the default): it deactivates the Variants of less
  preferred flavors. The Variants of more preferred flavors stay in the
  queue. If one of them fits, the scheduler evicts the admitted Variant
  (`issueMigration`, reason `FlavorMigration`), and the Job moves.
- `RetainFirstAdmission`: it deactivates all other Variants, and the
  scheduler never migrates.

A Variant is not a WorkloadSlice. A WorkloadSlice replaces an older slice
of the same Job with a new count. A Variant has its own flavor, and the
Job always belongs to the Parent.

## The abstraction

`ConcurrentAdmission.tla` is a standalone spec at the level of detail of
`Lifecycle`: each action is one atomic step of one component, and each
component reads the current state. It does not extend `Controllers`: the
informer copies, the queue and the API errors of `Controllers` are not
needed for the rules of the variant controller, and they would make the
state space too large for two Parents with two Variants each.

| Model | Kueue |
|---|---|
| `Parents` | The Parent Workloads. Each one belongs to its own Job. |
| `FlavorOrder` | The flavors of `resourceGroups[0]`, most preferred first. |
| `QuotaPerFlavor` | The nominal quota of each flavor, for one resource. |
| `Variants == Parents \X Flavors` | The Variant Workloads. The variant controller names a Variant after its Parent and flavor (`GetWorkloadNameForVariant`), so the pair identifies it. |
| `count`, `active`, `reserved`, `admission`, `admitted`, `evicted`, `finished` | The facts of the Parent, with the names of `Lifecycle`. |
| `pflavor` | The flavor in `status.admission` of the Parent. |
| `suspended`, `jobDone`, `running` | The Job of the Parent and its Pods. |
| `vcreated`, `vactive`, `vreserved`, `vadmitted`, `vevicted`, `vfinished` | The facts of each Variant. |
| `getPending` | One reconcile of the variant controller between the Update of `spec.active` and the Get in `deactivateVariant`. |

The quota usage of each flavor is derived (`CacheUsage`, `ReservedUsage`).
No counter can drift.

## The contract

The spec refines `Lifecycle` (`Contract == INSTANCE Lifecycle`): the
Parents are the Workloads of the contract, and the quota of the contract
is the sum of the quotas of all flavors. The contract has one flavor, so
it cannot state the quota of each flavor. This spec states it with its
own invariants (`FlavorQuotaSafety`, `FlavorCapacitySafety`,
`RunsOnChargedVariant`).

The contract did not change. The Parent gets `Admitted` together with its
reservation (the copy of an admitted Variant), so the contract instance
has no AdmissionChecks: the AdmissionChecks of the ClusterQueue run on the
Variants. The steps of the Parent that are the same as in the contract
reuse the contract step (`Contract!Evict`, `Contract!StartJob`, and so
on). `CopyAdmission` is a `Reserve` step of the contract.

## The steps

| Component | Actions |
|---|---|
| Kueue scheduler | `ReserveVariant`, `MigrateFrom` |
| Evictors (preemption, a `Retry` check) | `EvictVariant` |
| Workload reconciler | `AdmitVariant`, `EvictInactiveVariant`, `EvictInactiveParent` |
| Variant controller | `CreateVariant`, `EvictParentForVariant`, `ClearVariant`, `DeactivateVariant`, `GetAfterDeactivate`, `ActivateVariant`, `CopyAdmission`, `EvictParentNoVariant`, `FinishVariant` |
| Job reconciler | `StartJob`, `FailToStart`, `StopJob`, `ReleaseAfterEviction`, `MarkFinished` |
| User | `DeactivateParent`, `ReactivateParent` |
| Job controller and Pods | `PodStart`, `PodStop`, `JobComplete` |

The `@code` fields in the spec give the Kueue functions of each step.

Facts of the code that the model keeps:

- `createVariants` copies the spec of the Parent, also `spec.active`. The
  API server drops the status of a create.
- `syncVariantEvictionStatus` evicts the Parent when a Variant is evicted
  with a reservation and the Parent has a reservation. It releases the
  reservation of the Variant only after the Parent lost its reservation.
  The Workload reconciler does not release a Variant
  (`reconcileEvictedWithoutOwner` is only for a Workload without an
  owner).
- `deactivateVariant` does an Update of `spec.active`, then a Get. If the
  Get shows the Variant evicted with a reservation, it releases the
  reservation.
- The scheduler cache drops a Workload without an active reservation
  (`HasActiveQuotaReservation`).
- The scheduler examines only the admitted siblings in its snapshot
  (`findAdmittedSiblingMatching`).

## Properties

| Property | Kind | Rule |
|---|---|---|
| `FlavorQuotaSafety` | invariant | The reservations of the Variants never exceed the quota of a flavor. |
| `FlavorCapacitySafety` | invariant | The running Pods on a flavor never exceed its quota. |
| `RunsOnChargedVariant` | invariant | A Job runs only while the Variant of its flavor keeps the reservation. |
| `AtMostOneAdmittedVariant` | invariant | At most one Variant of a Parent is `Admitted` (KEP-8691). |
| `CAConsistent` | invariant | The facts of a Parent and its Variants agree. |
| `IndInv` | inductive invariant | With the lemma `ParentBackedLemma`. |
| `NoNeedlessParentEviction` | step property | The controller evicts an active Parent only for its own Variant. |
| `VariantEvictionCompletes` | liveness | An evicted Variant eventually frees its quota. |
| `FinishedParentFinishesVariants` | liveness | The Variants of a finished Parent finish. |
| `InactiveParentFreesVariants` | liveness | The Variants of a Parent that stays inactive free their quota. |
| `Progress` | liveness | Without disruptions, all Parents and Variants finish. |
| `ContractSpec` and the contract invariants | refinement | The contract of `Lifecycle` for the Parents. |

## Configurations

All configurations use the flavors `f1` and `f2` with quota 1 each, and
count 1. The README has the state counts.

| Configuration | Bounds and properties |
|---|---|
| `MCConcurrentAdmission.cfg` | 1 Parent, no AdmissionChecks: the safety properties, `ContractSpec` and the step properties. |
| `.checks.cfg`, `.retain.cfg` | The same, with AdmissionChecks, and with `RetainFirstAdmission`. |
| `.two-short.cfg` | 2 Parents, the runs of at most 16 states (`ShortRun`), with symmetry. |
| `.two.cfg` (long) | 2 Parents, all runs. |
| `.liveness.cfg` | 1 Parent with AdmissionChecks, `FairSpec`: the liveness properties. |
| `.progress.cfg` | 2 Parents with AdmissionChecks, `ProgressSpec`: `Progress` and no deadlock. |
| `.inductive.cfg` | `IndInv` is inductive (1 Parent, with AdmissionChecks). |
| 9 `broken-`, 6 `witness-` and 5 `finding-` configurations | One for each property, scenario and open finding. |

`FairSpec` gives strong fairness to `ClearVariant` and
`DeactivateVariant`: an eviction of one Variant disables these steps for
the other Variants for a time, and evictions can repeat. The variant
controller reconciles after each change, so a step that is enabled again
and again eventually runs.

## Open findings

The header of `ConcurrentAdmission.tla` lists the open findings CA1 to
CA5. Each correct configuration turns them off with an override from
`MCConcurrentAdmission.tla`, and `hack/check-findings.sh` checks it.

## Limits

The header of `ConcurrentAdmission.tla` lists the model limits. The main
ones:

1. One ClusterQueue, one ResourceGroup, one resource, no Cohort. The
   flavors and the policy of the ClusterQueue do not change, so the model
   has no `deleteStaleVariants`, no `cleanupParentAndVariants` and no
   `lastAcceptableFlavorName`.
2. No partial admission, no TAS, no change of the count.
3. No preemption policy and no preemption gates. `EvictVariant` is any
   eviction of a Variant with a reservation.
4. The variant controller reads the current state at each write, except
   for the Get of `deactivateVariant`.
5. No Workload deletion, no `WaitForPodsReady`, no queue stop, no informer
   lag.
6. The AdmissionCheck states are not modeled. A `Rejected` check is not
   modeled.
7. No queue order and no requeue backoff. Without an order, the scheduler
   can reserve the less preferred Variant again after each migration, in
   a loop. In Kueue, the evicted Variant goes back to the queue with the
   time of its eviction (the default `requeuingStrategy`), behind the more
   preferred Variant. So `ProgressSpec` gives `ReserveVariant` strong
   fairness.

## Operators that `Scheduler` can share

These local operators state a part of the flavor assignment. If the spec
of the `Scheduler` subsystem states the same facts, move them to a shared
module in `tla-plus/` (rule 4 of `AGENTS.md`):

- `Rank(f)` and `FirstOf(S)`: the order of the flavors.
- `CacheHolds(v)` and `CacheUsage(f)`: the charge of the cache for each
  flavor.
- `FlavorFits(v)`: the quota check for one flavor.
- `AdmittedSiblings(v)`: `findAdmittedSiblingMatching`.

## Open questions

1. A `Rejected` AdmissionCheck on a Variant sets `DeactivationTarget`. The
   Workload reconciler deactivates the Variant. If no Variant is
   admitted, `activateVariants` activates it again. The model does not
   have check states, so it does not show if this can loop.
