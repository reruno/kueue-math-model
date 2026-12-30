---- MODULE PreemptionRelease ----
EXTENDS Naturals

\* P3 starts with a pending shrink of w1 from three units to one. Another
\* Workload uses two of five units. The one-unit request is inadmissible.
\* In the finding a higher-priority Workload takes one unit before the
\* two-unit elastic probe can fit. This leaves a unit free indefinitely.

CONSTANT HigherPriorityDemand

VARIABLES
    \* Quota grant of the elastic Workload and the competing reservation.
    \* @writes: api kueue.x-k8s.io/Workload
    elasticQuota, higherReserved, probeReserved,
    \* The status update arrives at the cache separately.
    \* @writes: call pkg/controller/core.WorkloadReconciler.handleUpdate
    observedRelease, retryRequested,
    \* The queue state of the request and its scheduling probe.
    \* @writes: call pkg/cache/queue.workqueueRequeuer.reconcile
    waiting, probeEvaluated

vars == <<elasticQuota, higherReserved, probeReserved, observedRelease,
          retryRequested, waiting, probeEvaluated>>

Init ==
    /\ elasticQuota = 3
    /\ higherReserved = FALSE
    /\ probeReserved = FALSE
    /\ observedRelease = FALSE
    /\ retryRequested = FALSE
    /\ waiting = TRUE
    /\ probeEvaluated = FALSE

Free == 5 - 2 - elasticQuota - (IF higherReserved THEN HigherPriorityDemand ELSE 0)
          - (IF probeReserved THEN 2 ELSE 0)

\* @code: pkg/controller/elasticjobs.elasticJobUngater.releaseReclaimedQuota
ReleaseShrink ==
    /\ elasticQuota = 3
    /\ elasticQuota' = 1
    /\ UNCHANGED <<higherReserved, probeReserved, observedRelease,
                   retryRequested, waiting, probeEvaluated>>

\* The pinned handler checks PodSet counts and reclaimable counts. This
\* release changes the admission count without changing those counts.
RequestRetryOnShrink == FALSE

\* @code: pkg/controller/core.WorkloadReconciler.handleUpdate
\* @code: pkg/controller/core.shouldRequeueInadmissibleWorkloads
ObserveRelease ==
    /\ elasticQuota = 1
    /\ ~observedRelease
    /\ observedRelease' = TRUE
    /\ retryRequested' = RequestRetryOnShrink
    /\ UNCHANGED <<elasticQuota, higherReserved, probeReserved, waiting, probeEvaluated>>

\* @code: pkg/scheduler.Scheduler.assumeWorkload
ReserveHigherPriority ==
    /\ observedRelease
    /\ HigherPriorityDemand > 0
    /\ ~higherReserved
    /\ higherReserved' = TRUE
    /\ UNCHANGED <<elasticQuota, probeReserved, observedRelease,
                   retryRequested, waiting, probeEvaluated>>

\* @code: pkg/scheduler.Scheduler.assumeWorkload
\* @code: pkg/scheduler.Scheduler.requeueAndUpdate
EvaluateProbe ==
    /\ observedRelease
    /\ (higherReserved \/ HigherPriorityDemand = 0)
    /\ ~probeEvaluated
    /\ probeEvaluated' = TRUE
    /\ probeReserved' = (Free >= 2)
    /\ UNCHANGED <<elasticQuota, higherReserved, observedRelease,
                   retryRequested, waiting>>

\* @code: pkg/cache/queue.workqueueRequeuer.reconcile
Requeue ==
    /\ retryRequested
    /\ waiting
    /\ waiting' = FALSE
    /\ retryRequested' = FALSE
    /\ UNCHANGED <<elasticQuota, higherReserved, probeReserved, observedRelease,
                   probeEvaluated>>

NextChange == ReleaseShrink \/ ObserveRelease \/ ReserveHigherPriority \/ EvaluateProbe \/ Requeue

\* @env: model: Stop when the queue has no further action.
Quiescent == ~ENABLED NextChange /\ UNCHANGED vars

Next == NextChange \/ Quiescent

Spec == Init /\ [][Next]_vars
    /\ WF_vars(ReleaseShrink) /\ WF_vars(ObserveRelease)
    /\ WF_vars(ReserveHigherPriority) /\ WF_vars(EvaluateProbe) /\ WF_vars(Requeue)

\* Origin: the full model's P3 progress property.
InadmissibleRetriedIfFair ==
    (waiting /\ Free >= 1) ~> (~waiting \/ Free < 1)

====
