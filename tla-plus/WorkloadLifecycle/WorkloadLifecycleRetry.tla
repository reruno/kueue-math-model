---- MODULE WorkloadLifecycleRetry ----

\* Findings 17 and 19. One Workload waits outside the active heap.
\* A change makes it eligible and gives the scheduler enough quota.
CONSTANT Scenario
VARIABLES
    \* One event clears the retry condition, or finishes a quota holder.
    \* @writes: api kueue.x-k8s.io/Workload
    eligible,
    \* The user holds the quota holder's LocalQueue.
    \* @writes: api kueue.x-k8s.io/LocalQueue
    queueHeld,
    \* The queue manager can move the waiting Workload to the active heap.
    \* @writes: none: Represent the queue manager's view of one Workload.
    observed, inHeap

vars == <<eligible, queueHeld, observed, inHeap>>

Init ==
    /\ eligible = FALSE /\ queueHeld = FALSE /\ observed = FALSE
    /\ inHeap = FALSE

\* @env: user: Hold the LocalQueue of the quota holder.
HoldQueue ==
    /\ Scenario = "held-localqueue" /\ ~eligible /\ ~queueHeld
    /\ queueHeld' = TRUE
    /\ UNCHANGED <<eligible, observed, inHeap>>

\* The first scenario starts with free quota and a Retry check.
\* The second starts with a running quota holder and a waiting Workload.
\* @code: pkg/controller/core.WorkloadReconciler.handleUpdate
\* @code: pkg/workload/patching.SetAdmissionCheckState
BecomeEligible ==
    /\ ~eligible
    /\ Scenario = "reset-check" \/ queueHeld
    /\ eligible' = TRUE
    /\ UNCHANGED <<queueHeld, observed, inHeap>>

RetryOnEligibility == FALSE

\* @code: pkg/controller/core.WorkloadReconciler.handleUpdate
\* @code: pkg/cache/queue.Manager.QueueAssociatedInadmissibleWorkloadsAfter
Observe ==
    /\ eligible /\ ~observed
    /\ observed' = TRUE
    /\ inHeap' = RetryOnEligibility
    /\ UNCHANGED <<eligible, queueHeld>>

\* @env: model: Wait after delivery of the relevant event.
Wait == observed /\ UNCHANGED vars

Next == HoldQueue \/ BecomeEligible \/ Observe \/ Wait
Spec == Init /\ [][Next]_vars /\ WF_vars(Observe)

\* Origin: legacy Controllers InadmissibleRetried liveness checks.
InadmissibleRetried == eligible ~> inHeap

====
