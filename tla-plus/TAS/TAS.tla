--------------------------------- MODULE TAS ---------------------------------
(***************************************************************************)
(* Topology-Aware Scheduling (TAS): level 3 of the model.                  *)
(*                                                                         *)
(* One TAS ResourceFlavor with the Topology levels block, rack and         *)
(* kubernetes.io/hostname. Each Workload has one PodSet with a topology    *)
(* request at the level ReqLevel (rack or block): required                 *)
(* (podset-required-topology) or preferred (podset-preferred-topology).    *)
(* One Pod uses one unit of quota and one Pod slot of a node.              *)
(*                                                                         *)
(* The steps:                                                              *)
(*   - The Kueue scheduler reserves quota and writes the topology          *)
(*     assignment in the same status write (Reserve). The assignment       *)
(*     gives a Pod count to each node. The model does not copy the         *)
(*     placement algorithm. It picks any assignment that the algorithm     *)
(*     can return (Placements): the free capacity of the TAS cache, one    *)
(*     domain of the required level, and for a preferred request the       *)
(*     lowest level that has one domain with space.                        *)
(*   - The Job controller creates each Pod with the scheduling gate        *)
(*     kueue.x-k8s.io/topology (PodCreate). The topology ungater removes   *)
(*     the gate and puts the node in the nodeSelector of the Pod, up to    *)
(*     the count of the node in the assignment (Ungate). kube-scheduler    *)
(*     binds the Pod to the node if the node is Ready and has a free Pod   *)
(*     slot (Bind).                                                        *)
(*   - The TAS cache charges each Workload with a reservation by its       *)
(*     assignment (TASUsage). With TASResidualPodAccounting, it also       *)
(*     charges the bound Pods that no reservation covers (Residual).       *)
(*   - A node can become NotReady (NodeFail) and Ready again               *)
(*     (NodeRecover). The taint manager deletes the Pods on a NotReady     *)
(*     node, and they stay terminating while the kubelet is down           *)
(*     (TaintEvict). The node failure controller records the node in       *)
(*     status.unhealthyNodes when the Workload has no progressing Pod on   *)
(*     the node (MarkUnhealthy). The scheduler then replaces the node in   *)
(*     the assignment (ReplaceNode), or evicts the Workload if no          *)
(*     replacement fits (EvictAfterFailedReplacement). A second failed     *)
(*     node evicts the Workload (EvictOnSecondFailure).                    *)
(*   - With TASTopologySpreading (constant Spreading), the scheduler does  *)
(*     not place a Workload in a domain that has more than the share of    *)
(*     the Workloads of its group (SpreadAllowed).                         *)
(*                                                                         *)
(* This spec refines Lifecycle directly (ContractSpec). It does not        *)
(* extend Controllers: each component sees the current state, as in the    *)
(* contract. The contract variable running is the count of the bound Pods  *)
(* that are not terminating (RunCount). A Pod that the taint manager       *)
(* deletes is the contract step PodFail.                                   *)
(*                                                                         *)
(* Open findings (the reports are drafts in findings/). The correct        *)
(* configurations turn each one off with an override from MCTAS.tla:       *)
(*   T1. UnreserveUnhealthy: the Workload reconciler removes the           *)
(*       reservation of a Workload that is not admitted (a stopped queue), *)
(*       and keeps status.unhealthyNodes. The node controller finds such a *)
(*       Workload through an old Pod on the node. The entry stays until    *)
(*       the next reservation. Override: UnreserveClearsNodes.             *)
(*       Configuration: finding-stale-unhealthy-node.                      *)
(*   T2. SecondPassPicksAnyNode: the second pass of the scheduler does not *)
(*       examine the Pods of the Workload. If the failed node is Ready     *)
(*       again, a Pod that the ungater sent to it before the failure can   *)
(*       bind there after the replacement. Override:                       *)
(*       ReplaceAfterLatePodsFail. Configuration: finding-late-pod-binds.  *)
(*   T3. CoveredResidual: a new reservation covers all old bound Pods of  *)
(*       the Workload on each node of its assignment, also more Pods than *)
(*       its count there. The TAS cache does not charge the extra Pods.   *)
(*       Override: CoveredResidualOverCount. Configuration:               *)
(*       finding-covers-extra-pods.                                        *)
(*                                                                         *)
(* Node replacement does not apply the spreading rule. This is on purpose  *)
(* (a comment in findReplacementAssignment), so SpreadingKept examines     *)
(* only the steps that reserve quota.                                      *)
(*                                                                         *)
(* Model limits (each one removes behaviors):                              *)
(*   1. One ResourceFlavor, one ClusterQueue, no Cohort, no preemption     *)
(*      policy (Evict can happen at any time), no non-TAS Pods, no         *)
(*      node taints (TASReplaceNodeOnNodeTaints has nothing to do), no     *)
(*      node deletion, and the node set does not change.                   *)
(*   2. One PodSet per Workload, with the full count (MinCount is the      *)
(*      default of the contract: no partial admission): no PodSet groups,  *)
(*      no slices                                                          *)
(*      (podset-slice-required-topology), no rank-based ungating. The      *)
(*      ungater fills the nodes in any order (assignGatedPodsToDomains-    *)
(*      Greedy).                                                           *)
(*   3. The Job controller deletes the gated and the pending Pods in the   *)
(*      step that stops the Job (StopJob) and in the step that completes   *)
(*      it (JobComplete). kube-scheduler cannot bind such a Pod first.     *)
(*   4. No informer lag and no admission patch in flight (see              *)
(*      Controllers): the scheduler, the ungater and the node controller   *)
(*      read the current objects.                                          *)
(*   5. Out of scope, gates off by default at the ref: ElasticJobsVia-     *)
(*      WorkloadSlicesWithTAS, TASReplaceMultipleFailedNodes,              *)
(*      TASBalancedPlacement, SchedulerLibraryIntegration. Out of scope,   *)
(*      gates on: TASFailedNodeReplacementFailFast's deferral              *)
(*      (TASNodeReplacementDeferFailFastWhenUsefulInflightEvictions needs  *)
(*      the WaitForPodsReady recovery timeout, which is off by default),   *)
(*      TASKeepNodeWithSucceededPods (no Pod succeeds before the Job       *)
(*      completes), the delayed topology request of ProvisioningRequest.   *)
(*   6. The spreading rule has one Required rule for one group of all      *)
(*      Workloads.                                                         *)
(*   7. A run has at most FailBudget node failures.                        *)
(*   8. The model has no Failed Pods. In Kueue, a Failed Pod with the node *)
(*      in its nodeSelector also lets the node controller find the         *)
(*      Workload for the node (FindsOn). A terminating Pod does the same   *)
(*      in the model, so the model keeps these paths, but only while the   *)
(*      old Pod uses a Pod slot.                                           *)
(*                                                                         *)
(* Deadlock check: in Spec, Deactivate or Reactivate is always enabled,    *)
(* as in Lifecycle. ProgressSpec has no disruptions, and                   *)
(* MCTAS.progress.cfg checks it for a deadlock.                            *)
(*                                                                         *)
(* Kueue ref: kubernetes-sigs/kueue                                        *)
(*   e79c27d20973ccf21853e6f220e5789a8e42dab4 (main, 2026-12-23).          *)
(* Feature gates: the defaults of that ref. TopologyAwareScheduling,       *)
(* TASFailedNodeReplacement, TASFailedNodeReplacementFailFast,             *)
(* TASReplaceNodeOnPodTermination and TASResidualPodAccounting are Beta    *)
(* and on. TASTopologySpreading is Alpha and off: the constant Spreading   *)
(* turns it on.                                                            *)
(* Wiki (background; the code is the truth):                               *)
(*   https://github.com/reruno/kueue-llm-wiki/blob/main/wiki/              *)
(*   topology-aware-scheduling.md                                          *)
(***************************************************************************)
\* The Kueue code below writes a fact of this spec, and the spec has no
\* step for it on purpose.
\* @not-modeled: pkg/controller/tas.topologyUngater.reconcileElasticShrink:
\*       ElasticJobsViaWorkloadSlicesWithTAS is off by default.
\* @not-modeled: pkg/scheduler.Scheduler.tryDeferFailedTASReplacement:
\*       it needs a WaitForPodsReady recovery timeout, which is off by
\*       default.

EXTENDS Naturals, FiniteSets, KueueUtils

CONSTANTS
    \* The constants of the contract (see Lifecycle).
    Workloads,        \* The Workloads. Each one has its own batch/v1 Job.
    Quota,            \* The nominal quota of the ClusterQueue, in Pods.
    MaxCount,         \* The largest Pod count of one Workload.
    AdmissionChecks,  \* TRUE if the ClusterQueue has AdmissionChecks.
    WorkloadDeletion, \* Must be FALSE: out of scope.
    ElasticSlices,    \* Must be <<>>: no elastic Job.
    \* The nodes of the TAS ResourceFlavor and the Topology.
    Nodes,            \* The kubernetes.io/hostname values of the nodes.
    RackOf(_),        \* RackOf(n): the rack label of the node n.
    BlockOf(_),       \* BlockOf(n): the block label of the node n.
    NodeCap,          \* The Pod slots of each node (allocatable pods).
    \* The topology request of each PodSet.
    ReqLevel,         \* The level: "rack" or "block".
    Required,         \* TRUE: podset-required-topology. FALSE:
                      \* podset-preferred-topology.
    \* The environment.
    FailBudget,       \* The largest count of node failures in a run.
    \* The spreading rule (TASTopologySpreading).
    Spreading,        \* TRUE: the gate is on, and each PodSet has the
                      \* annotation podset-topology-spreading with one
                      \* Required rule. All Workloads are in one group.
    SpreadLevel,      \* The topologyKey of the rule: "rack" or "block".
    SpreadNum,        \* maxShareAllowingPlacement is SpreadNum / SpreadDen.
    SpreadDen

Levels == {"rack", "block"}

\* The order of the levels, from the lowest.
LevelRank(l) == IF l = "rack" THEN 1 ELSE 2

ASSUME
    /\ ElasticSlices = <<>>
    /\ WorkloadDeletion = FALSE
    /\ Nodes # {}
    /\ NodeCap \in Nat \ {0}
    /\ ReqLevel \in Levels
    /\ Required \in BOOLEAN
    /\ FailBudget \in Nat
    /\ Spreading \in BOOLEAN
    \* The job webhook accepts spreading only with a required topology,
    \* and the scheduler rejects a rule below the requested level.
    /\ Spreading => Required /\ SpreadLevel \in Levels
                    /\ LevelRank(SpreadLevel) >= LevelRank(ReqLevel)
                    /\ 0 < SpreadNum /\ SpreadNum < SpreadDen

\* The value of unhealthy for no unhealthy node.
NoNode == "none"

VARIABLES
    \* The Workload object (see Lifecycle).
    \* @writes: api kueue.x-k8s.io/Workload
    count,         \* count[w]: spec.podSets[0].count.
    active,        \* active[w]: spec.active.
    reserved,      \* reserved[w]: QuotaReserved=True.
    admission,     \* admission[w]: the Pod count in status.admission; 0
                   \* if unset.
    admitted,      \* admitted[w]: Admitted=True.
    evicted,       \* evicted[w]: Evicted=True.
    finished,      \* finished[w]: Finished=True.
    deleting,      \* deleting[w]: always FALSE (WorkloadDeletion).
    created,       \* created[w]: always TRUE (no elastic Job).
    replFor,       \* replFor[w]: always NoSlice (no elastic Job).
    assign,        \* assign[w][n]: the Pod count of the node n in
                   \* status.admission.podSetAssignments[0].
                   \* topologyAssignment. 0 for each node if
                   \* status.admission is unset.
    unhealthy,     \* unhealthy[w]: status.unhealthyNodes: one node, or
                   \* NoNode. TASReplaceMultipleFailedNodes is off, so a
                   \* second node evicts the Workload.
    \* The Job object.
    \* @writes: api batch/Job
    suspended,     \* suspended[w]: the Job is stopped (see Lifecycle).
    jobDone,       \* jobDone[w]: the Job has a terminal condition.
    parallelism,   \* parallelism[w]: spec.parallelism, always count[w].
    \* The Pods of the Job of w.
    \* @writes: api core/Pod
    gated,         \* gated[w]: the Pods with the scheduling gate
                   \* kueue.x-k8s.io/topology.
    pend,          \* pend[w][n]: the Pods without the gate, with the node
                   \* n in the nodeSelector, not bound yet.
    run,           \* run[w][n]: the Pods bound to n that run: not
                   \* terminating.
    term,          \* term[w][n]: the Pods bound to n that terminate: they
                   \* have a deletionTimestamp and still use a Pod slot.
    \* The Node objects.
    \* @writes: none: Kueue does not write the Node objects. The kubelet
    \*       writes the Ready condition.
    ready,         \* ready[n]: the node is Ready.
    \* @writes: none: a bound of the model, not a fact of Kueue.
    fails          \* fails: the count of node failures so far.

wlVars  == <<count, active, reserved, admission, admitted, evicted, finished,
             deleting, created, replFor>>
tasVars == <<assign, unhealthy>>
jobVars == <<suspended, jobDone, parallelism>>
podVars == <<gated, pend, run, term>>
envVars == <<ready, fails>>
vars    == <<wlVars, tasVars, jobVars, podVars, envVars>>

-----------------------------------------------------------------------------
(* The contract                                                            *)

\* The Pods of the Job of w that run: bound and not terminating. This is
\* running of the contract.
RunCount == [w \in Workloads |-> SumOver(run[w], Nodes)]

Contract == INSTANCE Lifecycle WITH
    running <- RunCount,
    nominalQuota <- Quota,
    \* The spec does not track the AdmissionCheck states (the default
    \* CheckNames = {} of Lifecycle): the checks are abstract.
    checks  <- [w \in Workloads |-> [c \in {} |-> "Pending"]],
    \* The spec has no succeeded Pods (the default ReclaimablePods = FALSE
    \* of Lifecycle).
    reclaimable <- [w \in Workloads |-> 0],
    succeeded   <- [w \in Workloads |-> 0]

-----------------------------------------------------------------------------
(* The topology                                                            *)

\* The domain of the node n at the level l.
Dom(n, l) == IF l = "rack" THEN RackOf(n) ELSE BlockOf(n)

\* A function from the nodes to 0, for a Workload without an assignment.
Zero == [n \in Nodes |-> 0]

\* The Pod count of the assignment A.
Total(A) == SumOver(A, Nodes)

\* The nodes that the assignment A names.
NodesOf(A) == {n \in Nodes : A[n] > 0}

\* All nodes of A are in one domain of the level l.
InOneDomain(A, l) == \A m, n \in NodesOf(A) : Dom(m, l) = Dom(n, l)

\* The sum of two assignments.
Plus(A, B) == [n \in Nodes |-> A[n] + B[n]]

-----------------------------------------------------------------------------
(* The TAS cache and the free capacity                                     *)

\* The bound Pods of w on n: running or terminating.
Bound(w, n) == run[w][n] + term[w][n]

\* The bound Pods on n, as kube-scheduler and the kubelet see them.
BoundOn(n) == SumOver([w \in Workloads |-> Bound(w, n)], Workloads)

\* The reservation of w covers its bound Pods on n: the TAS cache holds
\* w, and the assignment names the hostname of the Pods.
\* @code: pkg/cache/scheduler.tasReservation.assignedElsewhere
Covers(w, n) == Contract!Charged(w) /\ assign[w][n] > 0

\* The usage that the TAS flavor cache charges for w on n: the count of
\* the assignment (workload.Info.TASUsage), not the bound Pods.
\* @code: pkg/cache/scheduler.TASFlavorCache.updateUsage
CoveredUsage(w, n) == assign[w][n]

\* The TAS usage of n: the Workloads that the cache holds (a reservation,
\* not finished).
TASUsage(n) ==
    SumOver([w \in Workloads |-> IF Contract!Charged(w) THEN CoveredUsage(w, n) ELSE 0],
            Workloads)

\* The residual usage of the bound Pods of w on n that the reservation of
\* w covers. Kueue checks only the owner and the hostname, not the count:
\* a new reservation of 1 Pod on n covers all old terminating Pods of w on
\* n (open finding T3).
\* @code: pkg/cache/scheduler.tasReservation.covers
CoveredResidual(w, n) == 0

\* The residual usage of n (TASResidualPodAccounting): the bound Pods that
\* no reservation covers. A Pod with a deletionTimestamp counts too: the
\* scheduler only simulates its release, for a DeferredFit
\* (SimulateResidualTASPodRelease).
\* @code: pkg/cache/scheduler.nonTasUsageCache.markResidualTASPod
\* @code: pkg/cache/scheduler.nonTasUsageCache.unreservedTASUsageAndPods
ResidualUsage(n) ==
    SumOver([w \in Workloads |->
                IF Covers(w, n) THEN CoveredResidual(w, n) ELSE Bound(w, n)],
            Workloads)

\* The assignment A fits the free capacity of the snapshot. The nodes
\* cache drops a NotReady node (SchedulerLibraryIntegration is off).
\* @code: pkg/cache/scheduler.TASFlavorSnapshot.Fits
FitsNodes(A) ==
    \A n \in NodesOf(A) :
        /\ ready[n]
        /\ TASUsage(n) + ResidualUsage(n) + A[n] <= NodeCap

-----------------------------------------------------------------------------
(* The placements that the TAS algorithm can return                        *)

\* The assignments of k Pods that fit.
Fitting(k) == {A \in [Nodes -> 0..k] : Total(A) = k /\ FitsNodes(A)}

\* The assignments of k Pods that fit in one domain of the level l.
OneDomain(k, l) == {A \in Fitting(k) : InOneDomain(A, l)}

\* The assignments for a preferred request: one domain of the lowest
\* level, from ReqLevel up, that has a domain with space; at the top
\* level, also a split over several domains.
\* @code: pkg/cache/scheduler.TASFlavorSnapshot.findLevelWithFitDomains
PreferredPlacements(k) ==
    LET r == OneDomain(k, "rack")
        b == OneDomain(k, "block")
    IN  IF ReqLevel = "rack" /\ r # {} THEN r
        ELSE IF b # {} THEN b
        ELSE Fitting(k)

\* The Workload v occupies the domain d of the spreading level: the cache
\* holds v, and its assignment has a Pod in d.
Occupies(v, d) ==
    Contract!Charged(v) /\ \E m \in Nodes : assign[v][m] > 0 /\ Dom(m, SpreadLevel) = d

\* The count of the other Workloads in the domain d of the spreading
\* level, and in the parent domain of the node n (all of them at the top
\* level).
\* @code: pkg/cache/scheduler.ClusterQueueSnapshot.topologySpreadCountsForFlavor
\* @code: pkg/cache/scheduler.TASFlavorSnapshot.populateSpreadCounts
SpreadCount(w, d) == Cardinality({v \in Workloads \ {w} : Occupies(v, d)})
SpreadParent(w, n) ==
    IF SpreadLevel = "rack"
    THEN Cardinality({v \in Workloads \ {w} :
                         Contract!Charged(v) /\ \E m \in NodesOf(assign[v]) : BlockOf(m) = BlockOf(n)})
    ELSE Cardinality({v \in Workloads \ {w} : Contract!Charged(v)})

\* The rule bans the domain of the node n for w: its count is above the
\* share of the count of its parent (ExceedsShare).
\* @code: pkg/cache/scheduler.TASFlavorSnapshot.bannedBySpreading
\* @code: pkg/util/tas.SpreadingRule.ExceedsShare
BannedAt(w, n) ==
    SpreadCount(w, Dom(n, SpreadLevel)) * SpreadDen > SpreadNum * SpreadParent(w, n)

\* The assignments of S that the spreading rule allows.
SpreadAllowed(w, S) ==
    IF Spreading THEN {A \in S : \A n \in NodesOf(A) : ~BannedAt(w, n)} ELSE S

\* The assignments that the scheduler can write for w.
\* @code: pkg/cache/scheduler.TASFlavorSnapshot.FindTopologyAssignmentsForFlavor
\* @code: pkg/cache/scheduler.TASFlavorSnapshot.findTopologyAssignment
Placements(w) ==
    IF Required THEN SpreadAllowed(w, OneDomain(count[w], ReqLevel))
    ELSE PreferredPlacements(count[w])

-----------------------------------------------------------------------------
(* Actions of the Kueue scheduler                                          *)

\* The scheduler reserves quota for w and writes the topology assignment
\* in the same status write. If no assignment fits, w stays pending
\* (TopologyPlacementFailed). The same write clears status.unhealthyNodes
\* (TASReplaceMultipleFailedNodes is off).
\* @code: pkg/scheduler.Scheduler.schedule
\* @code: pkg/scheduler/flavorassigner.FlavorAssigner.AssignTopology
\* @code: pkg/scheduler.Scheduler.admit
\* @code: pkg/scheduler.Scheduler.assumeWorkload
\* @code: pkg/scheduler.Scheduler.patchWorkloadAdmission
\* @code: pkg/scheduler.updateUnhealthyNodesAfterTASReplacement
Reserve(w) ==
    /\ \E A \in Placements(w) : assign' = [assign EXCEPT ![w] = A]
    /\ unhealthy' = [unhealthy EXCEPT ![w] = NoNode]
    /\ UNCHANGED <<podVars, envVars>>
    /\ Contract!Reserve(w)

\* The second pass needs w: it is admitted, and its assignment names its
\* unhealthy node.
\* @code: pkg/workload.NeedsSecondPass
\* @code: pkg/workload.HasTopologyAssignmentWithUnhealthyNode
NeedsSecondPass(w) ==
    /\ unhealthy[w] # NoNode
    /\ reserved[w] /\ admitted[w] /\ ~evicted[w] /\ ~finished[w] /\ ~deleting[w]
    /\ assign[w][unhealthy[w]] > 0

\* The assignment of w without its unhealthy node.
Rest(w) == [assign[w] EXCEPT ![unhealthy[w]] = 0]

\* The new nodes for the Pods of the unhealthy node. For a required
\* request with other assigned nodes, the domain of those nodes that the
\* snapshot has (a Ready node). If none is Ready, no replacement fits.
\* Without other nodes, a placement of the Pods anywhere. Kueue passes no
\* spread counts: the replacement does not apply the spreading rule.
\* @code: pkg/cache/scheduler.TASFlavorSnapshot.findReplacementAssignment
\* @code: pkg/cache/scheduler.TASFlavorSnapshot.requiredReplacementDomain
ReplacementPlacements(w) ==
    LET k    == assign[w][unhealthy[w]]
        rest == Rest(w)
        live == {n \in NodesOf(rest) : ready[n]}
    IN  IF ~Required THEN PreferredPlacements(k)
        ELSE IF rest = Zero THEN OneDomain(k, ReqLevel)
        ELSE IF live = {} THEN {}
        ELSE LET d == Dom(CHOOSE n \in live : TRUE, ReqLevel)
             IN  {B \in OneDomain(k, ReqLevel) :
                      \A n \in NodesOf(B) : Dom(n, ReqLevel) = d}

\* The second pass replaces the unhealthy node. Kueue does not examine
\* the Pods of w (open finding T2).
SecondPassPicksAnyNode(w) == TRUE

\* The second pass finds a replacement and writes the new assignment. The
\* same write removes the replaced node from status.unhealthyNodes.
\* @code: pkg/scheduler.Scheduler.processEntry
\* @code: pkg/scheduler.Scheduler.patchWorkloadAdmission
\* @code: pkg/scheduler.updateUnhealthyNodesAfterTASReplacement
\* @code: pkg/scheduler/flavorassigner.Assignment.ToAPI
ReplaceNode(w) ==
    /\ NeedsSecondPass(w)
    /\ SecondPassPicksAnyNode(w)
    /\ \E B \in ReplacementPlacements(w) :
           assign' = [assign EXCEPT ![w] = Plus(Rest(w), B)]
    /\ unhealthy' = [unhealthy EXCEPT ![w] = NoNode]
    /\ UNCHANGED <<wlVars, jobVars, podVars, envVars>>

\* No replacement fits. With TASFailedNodeReplacementFailFast, the
\* scheduler evicts w (reason NodeFailures). The eviction write resets
\* status.unhealthyNodes.
\* @code: pkg/scheduler.shouldFailFastTASReplacement
\* @code: pkg/scheduler.Scheduler.handleFailedTASReplacement
\* @code: pkg/scheduler.Scheduler.evictWorkloadAfterFailedTASReplacement
\* @code: pkg/workload.Evict
EvictAfterFailedReplacement(w) ==
    /\ NeedsSecondPass(w)
    /\ SecondPassPicksAnyNode(w)
    /\ ReplacementPlacements(w) = {}
    /\ unhealthy' = [unhealthy EXCEPT ![w] = NoNode]
    /\ UNCHANGED <<assign, podVars, envVars>>
    /\ Contract!Evict(w)

\* The second pass for w: the replacement or the eviction. One of them is
\* always enabled while w needs it.
SecondPass(w) == ReplaceNode(w) \/ EvictAfterFailedReplacement(w)

-----------------------------------------------------------------------------
(* Actions of the Workload reconciler and of the evictors                  *)

\* A component evicts w for another reason (see Lifecycle!Evict). The
\* eviction write resets status.unhealthyNodes (prepareForEviction).
\* @code: pkg/controller/core.WorkloadReconciler.reconcileQuotaReserved
\* @code: pkg/workload.Evict
Evict(w) ==
    /\ unhealthy' = [unhealthy EXCEPT ![w] = NoNode]
    /\ UNCHANGED <<assign, podVars, envVars>>
    /\ Contract!Evict(w)

\* The Workload reconciler evicts an inactive Workload.
\* @code: pkg/controller/core.WorkloadReconciler.reconcileInactive
\* @code: pkg/workload.Evict
EvictInactive(w) ==
    /\ unhealthy' = [unhealthy EXCEPT ![w] = NoNode]
    /\ UNCHANGED <<assign, podVars, envVars>>
    /\ Contract!EvictInactive(w)

\* All AdmissionChecks of w are Ready. The Workload reconciler sets
\* Admitted.
\* @code: pkg/controller/core.WorkloadReconciler.syncAdmittedCondition
\* @code: pkg/workload.SyncAdmittedCondition
AdmitAfterChecks(w) ==
    /\ UNCHANGED <<tasVars, podVars, envVars>>
    /\ Contract!AdmitAfterChecks(w)

\* The value of status.unhealthyNodes after the release of a reservation
\* without an eviction. The write keeps the field (open finding T1).
\* @code: pkg/workload/patching.admissionStatusPatch
UnreserveUnhealthy(w) == unhealthy[w]

\* The Workload reconciler removes the reservation of w that is not
\* admitted, because its queue is stopped (see Lifecycle). The write
\* removes status.admission and the assignment.
\* @code: pkg/controller/core.WorkloadReconciler.reconcileOnLocalQueueActiveState
\* @code: pkg/controller/core.WorkloadReconciler.reconcileOnClusterQueueActiveState
\* @code: pkg/controller/core.WorkloadReconciler.markUnadmitted
\* @code: pkg/workload.UnsetQuotaReservationWithCondition
UnreserveOnQueueStop(w) ==
    /\ assign' = [assign EXCEPT ![w] = Zero]
    /\ unhealthy' = [unhealthy EXCEPT ![w] = UnreserveUnhealthy(w)]
    /\ UNCHANGED <<podVars, envVars>>
    /\ Contract!UnreserveOnQueueStop(w)

\* @env: user: the user sets spec.active=false.
Deactivate(w) ==
    /\ UNCHANGED <<tasVars, podVars, envVars>>
    /\ Contract!Deactivate(w)

\* @env: user: the user sets spec.active=true.
Reactivate(w) ==
    /\ UNCHANGED <<tasVars, podVars, envVars>>
    /\ Contract!Reactivate(w)

-----------------------------------------------------------------------------
(* Actions of the job reconciler                                           *)

\* The job reconciler unsuspends the Job. The Pod template gets the
\* scheduling gate kueue.x-k8s.io/topology (podset.FromAssignment).
\* @code: pkg/controller/jobframework.JobReconciler.reconcileSuspendedJob
\* @code: pkg/controller/jobframework.JobReconciler.startJob
\* @code: pkg/podset.FromAssignment
StartJob(w) ==
    /\ UNCHANGED <<tasVars, podVars, envVars>>
    /\ Contract!StartJob(w)

\* The Job cannot start for good (see Lifecycle).
\* @code: pkg/controller/jobframework.JobReconciler.reconcileSuspendedJob
\* @code: pkg/workload.Finish
FailToStart(w) ==
    /\ UNCHANGED <<tasVars, podVars, envVars>>
    /\ Contract!FailToStart(w)

\* The job reconciler stops the Job. The Job controller deletes the Pods
\* that do not run in the same step (model limit 3). The running Pods
\* stop later (PodStop).
\* @code: pkg/controller/jobframework.JobReconciler.reconcileEvicted
\* @code: pkg/controller/jobframework.JobReconciler.reconcileNotAdmittedJob
\* @code: pkg/controller/jobframework.JobReconciler.stopJob
\* @code: pkg/controller/jobs/job.Job.Stop
StopJob(w) ==
    /\ gated' = [gated EXCEPT ![w] = 0]
    /\ pend'  = [pend  EXCEPT ![w] = Zero]
    /\ UNCHANGED <<tasVars, run, term, envVars>>
    /\ Contract!StopJob(w)

\* The job reconciler releases the quota after the Job stops. The write
\* removes status.admission and the assignment.
\* @code: pkg/controller/jobframework.JobReconciler.reconcileEvicted
\* @code: pkg/controller/jobframework.JobReconciler.clearAdmissionAfterEviction
\* @code: pkg/workload.ReleaseQuotaAfterEviction
ReleaseAfterEviction(w) ==
    /\ assign' = [assign EXCEPT ![w] = Zero]
    /\ UNCHANGED <<unhealthy, podVars, envVars>>
    /\ Contract!ReleaseAfterEviction(w)

\* The job reconciler sets Finished on the Workload of a done Job. The
\* cache drops w, so its TAS usage is free. status.admission stays.
\* @code: pkg/controller/jobframework.JobReconciler.reconcileFinishedJob
\* @code: pkg/workload.Finish
MarkFinished(w) ==
    /\ UNCHANGED <<tasVars, podVars, envVars>>
    /\ Contract!MarkFinished(w)

-----------------------------------------------------------------------------
(* Actions of the topology ungater                                         *)

\* The ungater can send one more gated Pod of w to the node n: the count
\* of n in the assignment is above the Pods of w that have n in the
\* nodeSelector and are not Failed or Succeeded (also the terminating
\* ones). It skips the unhealthy node of w.
\* @code: pkg/controller/tas.topologyUngater.podsForPodSet
\* @code: pkg/controller/tas.assignGatedPodsToDomainsGreedy
\* @code: pkg/controller/tas.withoutPodsOnUnhealthyNodes
UngateSlot(w, n) ==
    /\ assign[w][n] > pend[w][n] + Bound(w, n)
    /\ unhealthy[w] # n

\* The ungater removes the gate of a Pod of an admitted w and puts n in
\* its nodeSelector. It skips a finished or evicted Workload.
\* @code: pkg/controller/tas.topologyUngater.Reconcile
\* @code: pkg/controller/tas.topologyUngater.ungatePods
\* @code: pkg/workload.IsAdmittedByTAS
Ungate(w, n) ==
    /\ admitted[w] /\ reserved[w] /\ ~finished[w] /\ ~evicted[w]
    /\ gated[w] > 0
    /\ UngateSlot(w, n)
    /\ gated' = [gated EXCEPT ![w] = @ - 1]
    /\ pend'  = [pend  EXCEPT ![w][n] = @ + 1]
    /\ UNCHANGED <<wlVars, tasVars, jobVars, run, term, envVars>>

-----------------------------------------------------------------------------
(* Actions of the node failure controller                                  *)

\* The node controller finds w for the node n in two ways. The index
\* AdmittedWorkloadNodesKey lists the admitted Workloads with an
\* assignment on n. The index of the Pods by the nodeSelector gives the
\* Workloads with a Pod that has n in its nodeSelector (a late Pod): a
\* pending, a running or a terminating Pod in the model (model limit 8).
\* @code: pkg/controller/tas.nodeReconciler.getWorkloadsOnNodeFromTASAssignment
\* @code: pkg/workload.TASAssignedNodeNames
\* @code: pkg/controller/tas.nodeReconciler.getWorkloadsFromPodsOnNode
FindsOn(w, n) ==
    \/ admitted[w] /\ assign[w][n] > 0
    \/ pend[w][n] + Bound(w, n) > 0

\* The node controller examines w for the NotReady node n: it finds w
\* (FindsOn), w is not finished or evicted, w has an assignment on n, and
\* w has no progressing Pod bound to n (TASReplaceNodeOnPodTermination).
\* @code: pkg/controller/tas.nodeReconciler.Reconcile
\* @code: pkg/controller/tas.nodeReconciler.getWorkloadStatus
\* @code: pkg/controller/tas.nodeReconciler.checkPodsOnNode
UnhealthyOn(w, n) ==
    /\ ~ready[n]
    /\ FindsOn(w, n)
    /\ reserved[w] /\ ~finished[w] /\ ~evicted[w]
    /\ assign[w][n] > 0
    /\ run[w][n] = 0

\* The node controller adds n to status.unhealthyNodes of w.
\* @code: pkg/controller/tas.nodeReconciler.handleUnhealthyNode
\* @code: pkg/controller/tas.nodeReconciler.addUnhealthyNode
MarkUnhealthy(w, n) ==
    /\ UnhealthyOn(w, n)
    /\ unhealthy[w] = NoNode
    /\ unhealthy' = [unhealthy EXCEPT ![w] = n]
    /\ UNCHANGED <<wlVars, assign, jobVars, podVars, envVars>>

\* w already has another unhealthy node. The node controller evicts w
\* (reason NodeFailures). The eviction write resets
\* status.unhealthyNodes.
\* @code: pkg/controller/tas.nodeReconciler.evictWorkloadIfNeeded
\* @code: pkg/workload.Evict
EvictOnSecondFailure(w, n) ==
    /\ UnhealthyOn(w, n)
    /\ unhealthy[w] \notin {NoNode, n}
    /\ unhealthy' = [unhealthy EXCEPT ![w] = NoNode]
    /\ UNCHANGED <<assign, podVars, envVars>>
    /\ Contract!Evict(w)

\* The node of the unhealthy entry of w is Ready, and the node controller
\* finds w for the node (FindsOn). The node controller removes the entry.
\* @code: pkg/controller/tas.nodeReconciler.handleHealthyNode
\* @code: pkg/controller/tas.nodeReconciler.removeUnhealthyNodes
ClearUnhealthy(w) ==
    /\ unhealthy[w] # NoNode
    /\ ~finished[w] /\ ~evicted[w]
    /\ ready[unhealthy[w]]
    /\ FindsOn(w, unhealthy[w])
    /\ unhealthy' = [unhealthy EXCEPT ![w] = NoNode]
    /\ UNCHANGED <<wlVars, assign, jobVars, podVars, envVars>>

\* The node controller sets the phase Failed on a pending Pod of w that
\* has n in the nodeSelector and is not bound: n is NotReady, or the
\* assignment of w does not name n (a late Pod). The Job controller then
\* creates a new Pod (PodCreate).
\* @code: pkg/controller/tas.getPodsToTerminate
\* @code: pkg/controller/tas.nodeReconciler.reconcileWorkloadsOnNode
\* @code: pkg/controller/tas.nodeReconciler.markPodsFailed
FailLatePod(w, n) ==
    /\ pend[w][n] > 0
    /\ ~finished[w] /\ ~evicted[w]
    /\ ~ready[n] \/ assign[w][n] = 0
    /\ pend' = [pend EXCEPT ![w][n] = @ - 1]
    /\ UNCHANGED <<wlVars, tasVars, jobVars, gated, run, term, envVars>>

-----------------------------------------------------------------------------
(* Actions of Kubernetes                                                   *)

\* The Pods of w that exist and do not terminate: status.active.
Live(w) == gated[w] + SumOver(pend[w], Nodes) + SumOver(run[w], Nodes)

\* @env: kubernetes: the Job controller creates a Pod with the scheduling
\*       gate, up to spec.parallelism. A terminating Pod does not count
\*       (podReplacementPolicy TerminatingOrFailed).
PodCreate(w) ==
    /\ ~suspended[w] /\ ~jobDone[w]
    /\ Live(w) < parallelism[w]
    /\ gated' = [gated EXCEPT ![w] = @ + 1]
    /\ UNCHANGED <<wlVars, tasVars, jobVars, pend, run, term, envVars>>

\* @env: kubernetes: kube-scheduler binds a pending Pod to the node of its
\*       nodeSelector, if the node is Ready and has a free Pod slot. The
\*       Pod runs.
Bind(w, n) ==
    /\ pend[w][n] > 0
    /\ ready[n]
    /\ BoundOn(n) < NodeCap
    /\ pend' = [pend EXCEPT ![w][n] = @ - 1]
    /\ run'  = [run  EXCEPT ![w][n] = @ + 1]
    /\ UNCHANGED <<tasVars, gated, term, envVars>>
    /\ Contract!PodStart(w)

\* @env: kubernetes: the Job controller deletes a running Pod of the
\*       stopped Job. The Pod terminates on its node.
PodStop(w, n) ==
    /\ run[w][n] > 0
    /\ run'  = [run  EXCEPT ![w][n] = @ - 1]
    /\ term' = [term EXCEPT ![w][n] = @ + 1]
    /\ UNCHANGED <<tasVars, gated, pend, envVars>>
    /\ Contract!PodStop(w)

\* @env: kubernetes: the kubelet of a Ready node ends a terminating Pod,
\*       and the Pod slot is free.
PodGone(w, n) ==
    /\ ready[n] /\ term[w][n] > 0
    /\ term' = [term EXCEPT ![w][n] = @ - 1]
    /\ UNCHANGED <<wlVars, tasVars, jobVars, gated, pend, run, envVars>>

\* @env: kubernetes: the Pods of the Job complete, and the Job gets a
\*       terminal condition. Only the Pods on Ready nodes can complete.
\*       The Job controller deletes the Pods that do not run (model
\*       limit 3).
JobComplete(w) ==
    /\ \A n \in Nodes : run[w][n] > 0 => ready[n]
    /\ gated' = [gated EXCEPT ![w] = 0]
    /\ pend'  = [pend  EXCEPT ![w] = Zero]
    /\ run'   = [run   EXCEPT ![w] = Zero]
    /\ UNCHANGED <<tasVars, term, envVars>>
    /\ Contract!JobComplete(w)

\* @env: kubernetes: the node n becomes NotReady: the kubelet stops. The
\*       Pods on n stay bound.
NodeFail(n) ==
    /\ ready[n] /\ fails < FailBudget
    /\ ready' = [ready EXCEPT ![n] = FALSE]
    /\ fails' = fails + 1
    /\ UNCHANGED <<wlVars, tasVars, jobVars, podVars>>

\* @env: kubernetes: the node n is Ready again.
NodeRecover(n) ==
    /\ ~ready[n]
    /\ ready' = [ready EXCEPT ![n] = TRUE]
    /\ UNCHANGED <<wlVars, tasVars, jobVars, podVars, fails>>

\* @env: kubernetes: the taint manager deletes a running Pod of w on the
\*       NotReady node n. The Pod terminates while the kubelet is down.
TaintEvict(w, n) ==
    /\ ~ready[n] /\ run[w][n] > 0
    /\ run'  = [run  EXCEPT ![w][n] = @ - 1]
    /\ term' = [term EXCEPT ![w][n] = @ + 1]
    /\ UNCHANGED <<tasVars, gated, pend, envVars>>
    /\ Contract!PodFail(w)

-----------------------------------------------------------------------------
(* Specification                                                           *)

Init ==
    /\ count       \in [Workloads -> 1..MaxCount]
    /\ active      = [w \in Workloads |-> TRUE]
    /\ reserved    = [w \in Workloads |-> FALSE]
    /\ admission   = [w \in Workloads |-> 0]
    /\ admitted    = [w \in Workloads |-> FALSE]
    /\ evicted     = [w \in Workloads |-> FALSE]
    /\ finished    = [w \in Workloads |-> FALSE]
    /\ deleting    = [w \in Workloads |-> FALSE]
    /\ created     = [w \in Workloads |-> TRUE]
    /\ replFor     = [w \in Workloads |-> Contract!NoSlice]
    /\ assign      = [w \in Workloads |-> Zero]
    /\ unhealthy   = [w \in Workloads |-> NoNode]
    /\ suspended   = [w \in Workloads |-> TRUE]
    /\ jobDone     = [w \in Workloads |-> FALSE]
    /\ parallelism = [w \in Workloads |-> count[w]]
    /\ gated       = [w \in Workloads |-> 0]
    /\ pend        = [w \in Workloads |-> Zero]
    /\ run         = [w \in Workloads |-> Zero]
    /\ term        = [w \in Workloads |-> Zero]
    /\ ready       = [n \in Nodes |-> TRUE]
    /\ fails       = 0

\* All Workloads are finished: the expected terminal state.
Done == Contract!Done

\* @env: model: all Workloads are finished, and TLC needs a step that
\*       stutters.
Terminate == Done /\ UNCHANGED vars

\* The steps of w without disruptions.
ProgressStep(w) ==
    \/ Reserve(w) \/ AdmitAfterChecks(w) \/ StartJob(w) \/ PodCreate(w)
    \/ \E n \in Nodes : Ungate(w, n) \/ Bind(w, n)
    \/ JobComplete(w) \/ MarkFinished(w)

\* The disruptions of w and their cleanup steps.
DisruptionStep(w) ==
    \/ Evict(w) \/ EvictInactive(w) \/ UnreserveOnQueueStop(w)
    \/ Deactivate(w) \/ Reactivate(w) \/ FailToStart(w)
    \/ StopJob(w) \/ ReleaseAfterEviction(w)
    \/ \E n \in Nodes : PodStop(w, n) \/ PodGone(w, n) \/ TaintEvict(w, n)

\* The steps of the node failures.
NodeStep(w) ==
    \/ SecondPass(w) \/ ClearUnhealthy(w)
    \/ \E n \in Nodes : MarkUnhealthy(w, n) \/ EvictOnSecondFailure(w, n)
                        \/ FailLatePod(w, n)

Next ==
    \/ \E w \in Workloads : ProgressStep(w) \/ DisruptionStep(w) \/ NodeStep(w)
    \/ \E n \in Nodes : NodeFail(n) \/ NodeRecover(n)
    \/ Terminate

Spec == Init /\ [][Next]_vars

\* The runs without disruptions and without node failures: every
\* component keeps working.
ProgressNext ==
    \/ \E w \in Workloads : ProgressStep(w)
    \/ Terminate

ProgressSpec ==
    /\ Init /\ [][ProgressNext]_vars
    /\ \A w \in Workloads : WF_vars(ProgressStep(w))

-----------------------------------------------------------------------------
(* Invariants                                                              *)

TypeOK ==
    /\ count       \in [Workloads -> 1..MaxCount]
    /\ active      \in [Workloads -> BOOLEAN]
    /\ reserved    \in [Workloads -> BOOLEAN]
    /\ admission   \in [Workloads -> 0..MaxCount]
    /\ admitted    \in [Workloads -> BOOLEAN]
    /\ evicted     \in [Workloads -> BOOLEAN]
    /\ finished    \in [Workloads -> BOOLEAN]
    /\ deleting    = [w \in Workloads |-> FALSE]
    /\ created     = [w \in Workloads |-> TRUE]
    /\ replFor     = [w \in Workloads |-> Contract!NoSlice]
    /\ parallelism = count
    /\ suspended   \in [Workloads -> BOOLEAN]
    /\ jobDone     \in [Workloads -> BOOLEAN]
    /\ assign      \in [Workloads -> [Nodes -> 0..MaxCount]]
    /\ unhealthy   \in [Workloads -> Nodes \cup {NoNode}]
    /\ gated       \in [Workloads -> 0..MaxCount]
    /\ pend        \in [Workloads -> [Nodes -> 0..MaxCount]]
    /\ run         \in [Workloads -> [Nodes -> 0..NodeCap]]
    /\ term        \in [Workloads -> [Nodes -> 0..NodeCap]]
    /\ ready       \in [Nodes -> BOOLEAN]
    /\ fails       \in 0..FailBudget

\* The assignment agrees with the admission: it has the admitted Pod
\* count, in one domain of a required level, and it is unset without a
\* reservation (no assignment leaks after a release).
\* Origin: upstream intent (the Workload webhook validates the
\* topologyAssignment against the PodSet count; a required request puts
\* all Pods in one domain).
AssignmentShape ==
    \A w \in Workloads :
        /\ reserved[w] => Total(assign[w]) = admission[w]
        /\ reserved[w] /\ Required => InOneDomain(assign[w], ReqLevel)
        /\ ~reserved[w] => assign[w] = Zero

\* The Pods on a node, and the Pods that the assignments still put there,
\* fit the node. A Workload with a reservation needs the larger of its
\* count on the node and its bound Pods there; the bound Pods of the other
\* Workloads use their slots. If this fails, Kueue admitted a Workload to
\* a node where kube-scheduler cannot bind its Pods.
\* Origin: upstream intent in the code. The TAS snapshot fits each
\* assignment in the free capacity of each node (leafCapacity.freeCapacity
\* minus tasUsage in pkg/cache/scheduler/tas_flavor_snapshot.go), and
\* TASResidualPodAccounting
\* (https://github.com/kubernetes-sigs/kueue/pull/16339) charges the bound
\* Pods after their reservation ends, so that the next snapshot does not
\* see used capacity as free.
Demand(n) ==
    SumOver([w \in Workloads |->
                IF Contract!Charged(w) THEN Max(assign[w][n], Bound(w, n)) ELSE Bound(w, n)],
            Workloads)
NodeCapacitySafety == \A n \in Nodes : Demand(n) <= NodeCap

\* The running Pods of w are on the nodes of its assignment, up to the
\* count of each node. With a required request, so they are in one domain.
\* Origin: upstream intent (the topology ungater puts each Pod in a domain
\* of the assignment; a required request puts all Pods in one domain).
PodsWithinAssignment ==
    \A w \in Workloads : \A n \in Nodes : run[w][n] <= assign[w][n]

\* An unhealthy node entry exists only for a Workload with a reservation:
\* each release of the reservation also resets it.
\* Origin: upstream intent in the code. The entry names a node of the
\* assignment of the reservation. Each eviction resets
\* status.unhealthyNodes (workload.prepareForEviction calls
\* resetUnhealthyNodes in pkg/workload/evict.go), and each admission write
\* of the scheduler clears it (updateUnhealthyNodesAfterTASReplacement in
\* pkg/scheduler/scheduler.go). So a stale entry stays only until the next
\* reservation. While the Workload is pending, the entry makes
\* AssignTopology skip the topology check of the preemption mode
\* (pkg/scheduler/flavorassigner/flavorassigner.go).
NoStaleUnhealthyNode ==
    \A w \in Workloads : unhealthy[w] # NoNode /\ ~finished[w] => reserved[w]

-----------------------------------------------------------------------------
(* Properties of steps                                                     *)

\* A step that reserves quota for w puts w only into the domains of the
\* spreading level that the rule allows before the step.
\* Origin: upstream intent (KEP-13746: a Required rule excludes the domains
\* over the share).
SpreadingKept ==
    [][Spreading =>
        \A w \in Workloads : \A n \in Nodes :
            ~Contract!Charged(w) /\ (Contract!Charged(w) /\ assign[w][n] > 0)'
            => ~BannedAt(w, n)]_vars

-----------------------------------------------------------------------------
(* Temporal properties                                                     *)

\* An unhealthy node entry of w ends: the scheduler replaces the node or
\* evicts w, or the node controller removes the entry.
\* Origin: upstream intent (TASFailedNodeReplacement and
\* TASFailedNodeReplacementFailFast).
NodeFailureResolvesFor(w) ==
    (unhealthy[w] # NoNode /\ ~finished[w]) ~> (unhealthy[w] = NoNode \/ finished[w])

\* Under ProgressSpec: every Workload finishes, also when the Workloads
\* compete for the nodes.
\* Origin: model assumption (each Job completes once it runs).
Progress == <>Done

-----------------------------------------------------------------------------
(* The contract properties, for the configurations                         *)

ContractSpec                    == Contract!RefinementSpec
ContractQuotaSafety             == Contract!QuotaSafety
ContractCapacitySafety          == Contract!CapacitySafety
ContractRunOnlyWithinAdmission  == Contract!RunOnlyWithinAdmission
ContractRunOnlyWhenAdmitted     == Contract!RunOnlyWhenAdmitted
ContractConditionsConsistent    == Contract!ConditionsConsistent
ContractInactiveNeverReserved   == Contract!InactiveNeverReserved
ContractInactiveNeverAdmitted   == Contract!InactiveNeverAdmitted
ContractUnchargeOnlyWhenDrained == Contract!UnchargeOnlyWhenDrained

-----------------------------------------------------------------------------
(* The inductive invariant                                                 *)

\* The lemmas of IndInv about the Pods of w. Without the first one, IndInv
\* is not inductive (MCTAS.broken-inductive-lemma.cfg).
PodLemma(w) ==
    /\ suspended[w] \/ jobDone[w] => gated[w] = 0 /\ pend[w] = Zero
    /\ Live(w) <= parallelism[w]
    /\ ~reserved[w] => pend[w] = Zero /\ gated[w] = 0
    /\ jobDone[w] => run[w] = Zero
    /\ ~Contract!Charged(w) => run[w] = Zero
    \* The ungater sends a Pod only to a node with a free count, and the
    \* second pass moves only a node without such Pods (the override of T2).
    /\ \A n \in Nodes : pend[w][n] + run[w][n] <= assign[w][n]

\* The lemmas of IndInv about the conditions of w. Each eviction resets
\* status.unhealthyNodes, and the node controller skips an evicted
\* Workload. Without AdmissionChecks, each reservation sets Admitted.
StateLemma(w) ==
    /\ unhealthy[w] # NoNode => ~evicted[w]
    /\ ~AdmissionChecks /\ reserved[w] => admitted[w]

\* The lemmas of IndInv about the nodes.
NodeLemma(n) ==
    /\ BoundOn(n) <= NodeCap
    /\ \A w \in Workloads : unhealthy[w] = n => assign[w][n] > 0 \/ finished[w]

IndInv ==
    /\ TypeOK
    /\ Contract!IndBody
    /\ AssignmentShape
    /\ NodeCapacitySafety
    /\ PodsWithinAssignment
    /\ NoStaleUnhealthyNode
    /\ \A w \in Workloads : PodLemma(w) /\ StateLemma(w)
    /\ \A n \in Nodes : NodeLemma(n)

=============================================================================
