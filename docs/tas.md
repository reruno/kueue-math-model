# TAS: Topology-Aware Scheduling

`tla-plus/TAS/TAS.tla` models Topology-Aware Scheduling (TAS) of Kueue at
the pinned ref (see `README.md`). It is a level 3 spec: it refines the
contract `Lifecycle` (`PROPERTY ContractSpec`) and keeps the contract
invariants.

## What the spec models

The spec has one TAS ResourceFlavor with the Topology levels `block`,
`rack` and `kubernetes.io/hostname`. Each Workload has one PodSet with a
topology request at the level `ReqLevel` (`rack` or `block`). The request
is required (`podset-required-topology`) or preferred
(`podset-preferred-topology`). One Pod uses one unit of quota and one Pod
slot of a node.

These are the steps, in the order of a normal run:

1. The Kueue scheduler reserves quota and writes the topology assignment
   in the same status write (`Reserve`). The assignment gives a Pod count
   to each node (`assign[w][n]`).
2. The job reconciler starts the Job (`StartJob`). The Job controller
   creates each Pod with the scheduling gate `kueue.x-k8s.io/topology`
   (`PodCreate`).
3. The topology ungater removes the gate and puts a node in the
   `nodeSelector` of the Pod, up to the count of the node in the
   assignment (`Ungate`).
4. kube-scheduler binds the Pod to the node, if the node is Ready and has
   a free Pod slot (`Bind`).
5. The Job completes (`JobComplete`), and the job reconciler finishes the
   Workload (`MarkFinished`). The TAS cache stops to charge the Workload.

The node failure steps:

1. A node becomes NotReady (`NodeFail`) and Ready again (`NodeRecover`).
   The constant `FailBudget` bounds the failures in a run.
2. The taint manager deletes the running Pods on a NotReady node. The Pods
   stay terminating while the kubelet is down (`TaintEvict`).
3. The node controller records the node in `status.unhealthyNodes` when
   the Workload has no progressing Pod on the node (`MarkUnhealthy`). The
   node controller finds only an admitted Workload with an assignment on
   the node, or a Workload with a Pod that has the node in its
   `nodeSelector` (`FindsOn`). It
   sets the phase `Failed` on the pending Pods with the node in the
   `nodeSelector` (`FailLatePod`), in a separate API call.
4. The second pass of the scheduler replaces the node in the assignment
   (`ReplaceNode`). If no replacement fits, the scheduler evicts the
   Workload (`EvictAfterFailedReplacement`). A second failed node evicts
   the Workload (`EvictOnSecondFailure`).
5. If the node is Ready again and the node controller finds the Workload,
   it removes the entry (`ClearUnhealthy`). Each admission write of the
   scheduler (`Reserve`, `ReplaceNode`) and each eviction also clear the
   entry.

The disruption steps are the steps of the contract: `Evict`,
`EvictInactive`, `UnreserveOnQueueStop`, `Deactivate`, `Reactivate`,
`StopJob`, `PodStop`, `ReleaseAfterEviction`, `FailToStart`.

## The abstraction

The model does not copy the placement algorithm (the scoring, the sort
order of the domains, BestFit). The function `Placements(w)` gives all
assignments that the algorithm can return, and TLC picks any of them:

- Each node of the assignment is Ready and has space in the TAS cache:
  `TASUsage(n) + ResidualUsage(n) + A[n] <= NodeCap` (`FitsNodes`).
- A required request puts all Pods in one domain of `ReqLevel`
  (`OneDomain`).
- A preferred request uses one domain of the lowest level from `ReqLevel`
  up that has space. If no block has space, the PodSet can split over the
  blocks (`PreferredPlacements`).
- With `Spreading`, the rule removes the domains over the share
  (`SpreadAllowed`).

This is a superset of the results of the algorithm for one PodSet. So a
clean run covers each assignment that Kueue can pick. A trace can use an
assignment that BestFit does not pick in the same state. Examine each
trace against the algorithm before you report it.

The TAS cache is derived state (rule 9):

- `TASUsage(n)`: the sum of the assignments of the Workloads that the
  cache holds (a reservation, not finished).
- `ResidualUsage(n)` (`TASResidualPodAccounting`): the bound Pods that no
  reservation covers. A reservation covers the Pods of its Workload on
  each hostname that its assignment names (`tasReservation.covers`). The
  count is not part of the check (`CoveredResidual`, open finding T3).

The variables of the Pods are counts for each Workload and node: `gated`,
`pend` (ungated, not bound), `run` (bound and running) and `term` (bound
and terminating). The contract variable `running` is the count of the
running Pods (`RunCount`).

The spec refines `Lifecycle` directly. It does not extend `Controllers`:
each component reads the current objects, as in the contract. The open
findings of `Controllers` (informer lag, the async admission patch) are
out of scope here.

## First-pass placement with a stale Workload copy

`MCControllers.tas-copy.cfg` checks the placement decision in Controllers.
Two Workloads share one ResourceFlavor and one Ready hostname. Each asks
for one Pod. Quota covers both Workloads, but the hostname has one slot.
Each assignment uses that hostname, so the topology usage is the cache
charge. An assumed Workload also uses the slot before its patch commits.

In `witness-rejection-on-stale-topology`, a finish write reaches the API
before the event handler updates the cache. A new queue head fits the
quota. Its topology request fails until the event releases the slot.
The correct configuration checks that both Workloads finish.
`broken-tas-reads-finished` reads the finish from the API and assumes
another assignment too soon. The cache then charges two slots on
the hostname.

This check covers the first admission pass. It has no node or Pod informer
lag, residual usage, spreading, or node replacement. The TAS configurations check residual usage, spreading and the second pass
with current Workload state.

## The topologies of the configurations

`MCTAS.tla` defines the nodes. The racks alternate: `n1` and `n3` are in
rack `r1`, `n2` and `n4` are in rack `r2`.

- `Nodes1`: one node.
- `Nodes2`: one node in each rack.
- `Nodes3`: two nodes in `r1` and one node in `r2`. A PodSet of 2 Pods fits
  only in `r1`, and a node failure in `r1` can move a Pod to the other node
  of the rack.
- `OneBlock`: both racks are in one block. `BlockPerRack`: each rack is in
  its own block.

## Mapping to the code

The `@code` fields in `TAS.tla` name the Kueue functions of each step.
`make lint` checks them against the pinned ref. The main functions:

| Step | Kueue code |
|---|---|
| `Reserve` | `pkg/scheduler/flavorassigner.FlavorAssigner.AssignTopology`, `pkg/cache/scheduler.TASFlavorSnapshot.FindTopologyAssignmentsForFlavor`, `pkg/scheduler.updateUnhealthyNodesAfterTASReplacement` |
| `ReplaceNode` | `pkg/cache/scheduler.TASFlavorSnapshot.findReplacementAssignment`, `pkg/scheduler.Scheduler.patchWorkloadAdmission` |
| `EvictAfterFailedReplacement` | `pkg/scheduler.Scheduler.handleFailedTASReplacement` |
| `Ungate` | `pkg/controller/tas.topologyUngater.Reconcile` |
| `MarkUnhealthy`, `EvictOnSecondFailure`, `FailLatePod`, `ClearUnhealthy` | `pkg/controller/tas.nodeReconciler.Reconcile` |
| `FindsOn` | `pkg/workload.TASAssignedNodeNames` (the index `AdmittedWorkloadNodesKey`), `pkg/controller/tas.nodeReconciler.getWorkloadsFromPodsOnNode` |
| `FitsNodes`, `ResidualUsage` | `pkg/cache/scheduler.TASFlavorSnapshot.Fits`, `pkg/cache/scheduler.nonTasUsageCache.markResidualTASPod` |
| `SpreadAllowed` | `pkg/cache/scheduler.TASFlavorSnapshot.bannedBySpreading` |

## The TAS feature gates

The defaults of the pinned ref apply. The table lists the gates that
change the modeled behavior.

| Gate | Default | In the model |
|---|---|---|
| `TopologyAwareScheduling` | Beta, on | Yes. |
| `TASFailedNodeReplacement` | Beta, on | Yes: `MarkUnhealthy`, `ReplaceNode`. |
| `TASFailedNodeReplacementFailFast` | Beta, on | Yes: `EvictAfterFailedReplacement`. |
| `TASReplaceNodeOnPodTermination` | Beta, on | Yes: a node is unhealthy only when the Workload has no progressing Pod on it. |
| `TASResidualPodAccounting` | Beta, on | Yes: `ResidualUsage`. |
| `TASTopologySpreading` | Alpha, off | Yes, as the constant `Spreading` (off in most configurations). |
| `TASNodeReplacementDeferFailFastWhenUsefulInflightEvictions` | Beta, on | No: it needs a WaitForPodsReady recovery timeout, which is off by default. |
| `TASKeepNodeWithSucceededPods` | Beta, on | No: no Pod succeeds before its Job completes. |
| `TASReplaceNodeOnNodeTaints` | Beta, on | No: the model has no node taints. |
| `TASReplaceMultipleFailedNodes` | Alpha, off | No: a second failed node evicts the Workload, as with the gate off. |
| `TASBalancedPlacement` | Alpha, off | No: the model does not copy the placement order. |
| `ElasticJobsViaWorkloadSlicesWithTAS` | Alpha, off | No. |
| `SchedulerLibraryIntegration` | Alpha, off | No: the nodes cache drops a NotReady node, as with the gate off. |

The other TAS gates (`TASProfileMixed`, `TASMultiLayerTopology`,
`TASPartialSlices`, the cache and encoding gates and others) change parts
that the model does not have: slices, PodSet groups, several flavors,
the encoding of the assignment, or the speed of the algorithm.

## The properties

| Property | Kind | Rule |
|---|---|---|
| `AssignmentShape` | invariant | The assignment has the admitted Pod count, is in one domain of a required level, and is unset without a reservation. |
| `NodeCapacitySafety` | invariant | The bound Pods and the assignments on a node fit the node. |
| `PodsWithinAssignment` | invariant | The running Pods of a Workload are on the nodes of its assignment, up to the count of each node. |
| `NoStaleUnhealthyNode` | invariant | An unhealthy node entry exists only for a Workload with a reservation. Kueue resets the entry in each eviction and in each admission write, so a stale entry stays until the next reservation. |
| `SpreadingKept` | step property | A reservation puts a Workload only into the domains that the spreading rule allows. |
| `NodeFailureResolvesIfFair` | liveness | Each unhealthy node entry ends, if the second pass and the node controller run. `AdmitAfterChecks` and `EvictInactive` have strong fairness, because a user can change `spec.active` again and again. |
| `Progress` | liveness | Without disruptions and node failures, every Workload finishes. |
| `IndInv` | inductive invariant | The invariants above, the contract lemmas, and `PodLemma`, `StateLemma` and `NodeLemma`. |

Two configurations check that `IndInv` is inductive. With 2 Workloads on
2 nodes, the start set has more than 7 million states, so the check is
split:

- `MCTAS.inductive.cfg`: 2 Workloads on one node. It covers the capacity
  of the node and the residual Pods.
- `MCTAS.inductive-replace.cfg`: one Workload on two nodes in two racks.
  It covers the node replacement.

Node replacement does not apply the spreading rule. This is on purpose: a
comment in `findReplacementAssignment` says that node replacement does not
spread an admitted Workload again. So `SpreadingKept` examines only the
steps that reserve quota.

## The open findings

The header of `TAS.tla` lists them. The reports are drafts in
`findings/`.

- T1, `UnreserveUnhealthy`: the Workload reconciler removes the
  reservation of a Workload that is not admitted (a stopped queue) and
  keeps `status.unhealthyNodes`. The node controller finds a Workload that
  waits for its AdmissionChecks only through an old Pod on the node, for
  example a terminating Pod of an earlier admission. The entry stays until
  the next reservation. Configuration:
  `MCTAS.finding-stale-unhealthy-node.cfg` (2 Pod slots for each node, so
  that the new reservation fits next to the terminating Pod).
- T2, `SecondPassPicksAnyNode`: the second pass does not examine the Pods
  of the Workload. A Pod that the ungater sent to the failed node before
  the failure can bind there after the replacement, if the node is Ready
  again before the node controller fails the Pod. Configuration:
  `MCTAS.finding-late-pod-binds.cfg`.
- T3, `CoveredResidual`: a new reservation covers all old bound Pods of
  its Workload on each node of its assignment, also more Pods than its
  count on the node. The TAS cache does not charge the extra terminating
  Pods, and the scheduler can admit another Workload into their Pod
  slots. Configuration: `MCTAS.finding-covers-extra-pods.cfg`.

## The limits

Each limit removes behaviors. The header of `TAS.tla` has the full list.

1. One ResourceFlavor, one ClusterQueue, no Cohort, no preemption policy,
   no non-TAS Pods, no node taints, no node deletion.
2. One PodSet for each Workload: no PodSet groups, no slices, no
   rank-based ungating.
3. The Job controller deletes the gated and pending Pods in the step that
   stops the Job and in the step that completes it.
4. No informer lag and no admission patch in flight.
5. The gates in the table above that the model does not have.
6. One Required spreading rule for one group of all Workloads.
7. At most `FailBudget` node failures in a run.
8. The model has no Failed Pods. In Kueue, a Failed Pod with the node in
   its `nodeSelector` also lets the node controller find the Workload for
   the node (`FindsOn`). A terminating Pod does the same in the model, but
   only while it uses a Pod slot.
