---- MODULE TASNodeHealth ----

\* T1 starts after readmission reserves quota with a pending AdmissionCheck.
\* A terminating Pod from the old admission still names the assigned node.

VARIABLES
    \* The node loses readiness once.
    \* @writes: api core/Node
    nodeReady,
    \* This LocalQueue can stop while the Workload waits for admission.
    \* @writes: api kueue.x-k8s.io/LocalQueue
    queueStopped,
    \* The Workload holds a reservation and may have an unhealthy node.
    \* @writes: api kueue.x-k8s.io/Workload
    reserved, unhealthy

vars == <<nodeReady, queueStopped, reserved, unhealthy>>

Init ==
    /\ nodeReady = TRUE
    /\ queueStopped = FALSE
    /\ reserved = TRUE
    /\ unhealthy = FALSE

\* @env: kubernetes: The assigned node becomes NotReady.
FailNode ==
    /\ nodeReady
    /\ nodeReady' = FALSE
    /\ UNCHANGED <<queueStopped, reserved, unhealthy>>

\* The old Pod lets the controller find the Workload before admission.
\* @code: pkg/controller/tas.nodeReconciler.getWorkloadsFromPodsOnNode
\* @code: pkg/controller/tas.nodeReconciler.addUnhealthyNode
RecordUnhealthy ==
    /\ ~nodeReady
    /\ reserved
    /\ ~unhealthy
    /\ unhealthy' = TRUE
    /\ UNCHANGED <<nodeReady, queueStopped, reserved>>

\* @env: user: Stop the LocalQueue while the AdmissionCheck is pending.
StopQueue ==
    /\ ~queueStopped
    /\ queueStopped' = TRUE
    /\ UNCHANGED <<nodeReady, reserved, unhealthy>>

CanRelease == TRUE
UnhealthyAfterRelease == unhealthy

\* The unadmitted Workload loses its reservation.
\* @code: pkg/controller/core.WorkloadReconciler.reconcileOnLocalQueueActiveState
\* @code: pkg/controller/core.WorkloadReconciler.markUnadmitted
ReleaseQuota ==
    /\ queueStopped
    /\ reserved
    /\ CanRelease
    /\ reserved' = FALSE
    /\ unhealthy' = UnhealthyAfterRelease
    /\ UNCHANGED <<nodeReady, queueStopped>>

\* @env: model: End after quota release.
FinishScenario == ~reserved /\ UNCHANGED vars

Next == FailNode \/ RecordUnhealthy \/ StopQueue \/ ReleaseQuota \/ FinishScenario

\* Origin: the legacy TAS rule for stale unhealthy-node entries.
NoStaleUnhealthyNode == unhealthy => reserved

====
