---- MODULE TASReplacement ----

\* T2 starts with a pending Pod whose node selector names the original node.
\* The node controller already selected this Pod for failure when it marks
\* the Workload. The two status writes can occur in either scheduling cycle.

VARIABLES
    \* The original node fails during this scenario and recovers once.
    \* @writes: api core/Node
    originalNode,
    \* The Workload records the failed node and can move its assignment.
    \* @writes: api kueue.x-k8s.io/Workload
    marked, assignment,
    \* The old Pod is still pending when the node fails.
    \* Kueue can fail it and the Job can create a new gated Pod.
    \* @writes: api core/Pod
    oldPod, newPod

vars == <<originalNode, marked, assignment, oldPod, newPod>>

Init ==
    /\ originalNode = "ready"
    /\ marked = FALSE
    /\ assignment = "original"
    /\ oldPod = "pending"
    /\ newPod = "absent"

\* @env: kubernetes: The original node becomes NotReady.
FailNode ==
    /\ originalNode = "ready"
    /\ originalNode' = "down"
    /\ UNCHANGED <<marked, assignment, oldPod, newPod>>

\* @code: pkg/controller/tas.nodeReconciler.addUnhealthyNode
MarkWorkload ==
    /\ originalNode = "down"
    /\ assignment = "original"
    /\ ~marked
    /\ marked' = TRUE
    /\ UNCHANGED <<originalNode, assignment, oldPod, newPod>>

CanReplace == TRUE

\* The second pass moves the assignment to another node and clears the mark.
\* @code: pkg/cache/scheduler.TASFlavorSnapshot.findReplacementAssignment
\* @code: pkg/scheduler.Scheduler.patchWorkloadAdmission
\* @code: pkg/scheduler.updateUnhealthyNodesAfterTASReplacement
MoveAssignment ==
    /\ marked
    /\ CanReplace
    /\ assignment' = "replacement"
    /\ marked' = FALSE
    /\ UNCHANGED <<originalNode, oldPod, newPod>>

\* The earlier node reconcile can finish its Pod status write after the move.
\* @code: pkg/controller/tas.nodeReconciler.markPodsFailed
FailOldPod ==
    /\ originalNode # "ready"
    /\ marked \/ assignment = "replacement"
    /\ oldPod = "pending"
    /\ oldPod' = "failed"
    /\ UNCHANGED <<originalNode, marked, assignment, newPod>>

\* @env: kubernetes: The original node recovers after the second pass.
RecoverNode ==
    /\ originalNode = "down"
    /\ assignment = "replacement"
    /\ originalNode' = "recovered"
    /\ UNCHANGED <<marked, assignment, oldPod, newPod>>

\* @env: kubernetes: Bind the still-pending Pod to its original selector.
BindOldPod ==
    /\ originalNode = "recovered"
    /\ oldPod = "pending"
    /\ oldPod' = "bound"
    /\ UNCHANGED <<originalNode, marked, assignment, newPod>>

\* @env: kubernetes: The Job creates a gated replacement for the failed Pod.
CreateNewPod ==
    /\ oldPod = "failed"
    /\ newPod = "absent"
    /\ newPod' = "gated"
    /\ UNCHANGED <<originalNode, marked, assignment, oldPod>>

\* @code: pkg/controller/tas.topologyUngater.Reconcile
UngateNewPod ==
    /\ assignment = "replacement"
    /\ newPod = "gated"
    /\ newPod' = "pending"
    /\ UNCHANGED <<originalNode, marked, assignment, oldPod>>

\* @env: kubernetes: Bind the replacement Pod on the assigned node.
BindNewPod ==
    /\ newPod = "pending"
    /\ newPod' = "bound"
    /\ UNCHANGED <<originalNode, marked, assignment, oldPod>>

\* @env: model: End after a Pod binds.
FinishScenario == (oldPod = "bound" \/ newPod = "bound") /\ UNCHANGED vars

Next ==
    \/ FailNode
    \/ MarkWorkload
    \/ MoveAssignment
    \/ FailOldPod
    \/ RecoverNode
    \/ BindOldPod
    \/ CreateNewPod
    \/ UngateNewPod
    \/ BindNewPod
    \/ FinishScenario

\* Origin: the legacy TAS rule for Pods bound within their assignment.
PodsWithinAssignment ==
    /\ oldPod = "bound" => assignment = "original"
    /\ newPod = "bound" => assignment = "replacement"

====
