---- MODULE WorkloadLifecycleReservation ----

\* Controller findings 1, 2, 3, 5, 6, 9, 20 and 21.
\* Two Workloads compete for one unit of quota. The API server and the
\* current manager can disagree on whether the first claim uses it.
Lifecycle == INSTANCE WorkloadDeactivation

CONSTANT Scenario
VARIABLES
    \* The first Workload is active and may own an API reservation.
    \* @writes: api kueue.x-k8s.io/Workload
    active, firstReserved, secondReserved,
    \* Whether the ClusterQueue finalizer still protects the queue.
    \* @writes: api kueue.x-k8s.io/ClusterQueue
    queueLive,
    \* The manager's charge and the state of the admission request.
    \* @writes: none: Represent the scheduler cache and the admission request.
    charged, request, restarted, deactivated

vars == <<active, firstReserved, secondReserved, queueLive,
          charged, request, restarted, deactivated>>

Init ==
    /\ active = TRUE
    /\ firstReserved = FALSE
    /\ secondReserved = FALSE
    /\ queueLive = TRUE
    /\ charged = FALSE
    /\ request = "idle"
    /\ restarted = FALSE
    /\ deactivated = FALSE

\* @code: pkg/scheduler.Scheduler.schedule
Pop ==
    /\ request = "idle"
    /\ ~secondReserved
    /\ request' = "popped"
    /\ UNCHANGED <<active, firstReserved, secondReserved, queueLive,
                   charged, restarted, deactivated>>

\* @env: user: Delete the ClusterQueue after the scheduler takes its snapshot.
DeleteQueue ==
    /\ Scenario = "deleted-queue"
    /\ request = "popped"
    /\ queueLive
    /\ queueLive' = FALSE
    /\ UNCHANGED <<active, firstReserved, secondReserved, charged,
                   request, restarted, deactivated>>

MayAssumeDeletedQueue == TRUE

\* @code: pkg/scheduler.Scheduler.assumeWorkload
Assume ==
    /\ request = "popped"
    /\ queueLive \/ MayAssumeDeletedQueue
    /\ Scenario # "deleted-queue" \/ ~queueLive
    /\ charged' = TRUE
    /\ request' = "sent"
    /\ UNCHANGED <<active, firstReserved, secondReserved, queueLive,
                   restarted, deactivated>>

\* @env: user: Deactivate the first Workload.
Deactivate ==
    /\ Scenario \in {"inactive", "reactivation", "deactivation"}
    /\ ~deactivated
    /\ IF Scenario = "deactivation" THEN firstReserved ELSE request = "sent"
    /\ Lifecycle!Deactivate(active)
    /\ deactivated' = TRUE
    /\ UNCHANGED <<firstReserved, secondReserved, queueLive,
                   charged, request, restarted>>

KeepCharge == FALSE

\* @code: pkg/controller/core.WorkloadReconciler.handleUpdate
ObserveInactive ==
    /\ ~active
    /\ charged
    /\ Scenario \in {"deactivation", "reactivation"}
    /\ ~KeepCharge
    /\ charged' = FALSE
    /\ UNCHANGED <<active, firstReserved, secondReserved, queueLive,
                   request, restarted, deactivated>>

\* @env: user: Make the first Workload active again before the write.
Reactivate ==
    /\ Scenario = "reactivation"
    /\ ~active /\ (~charged \/ KeepCharge)
    /\ request = "sent"
    /\ active' = TRUE
    /\ UNCHANGED <<firstReserved, secondReserved, queueLive, charged,
                   request, restarted, deactivated>>

VerifyActiveBeforeCommit == FALSE
VerifyChargeAfterRestart == FALSE
PermitEvictionOfAssumption == TRUE

\* @code: pkg/workload.Evict
MarkAssumedEvicted ==
    /\ Scenario = "evict-in-flight"
    /\ request = "sent" /\ charged
    /\ PermitEvictionOfAssumption
    /\ request' = "evicted"
    /\ UNCHANGED <<active, firstReserved, secondReserved, queueLive,
                   charged, restarted, deactivated>>

\* @code: pkg/workload.ReleaseQuotaAfterEviction
ReleaseEvictedClaim ==
    /\ request = "evicted" /\ charged
    /\ charged' = FALSE
    /\ UNCHANGED <<active, firstReserved, secondReserved, queueLive,
                   request, restarted, deactivated>>

\* @code: pkg/scheduler.Scheduler.patchWorkloadAdmission
Commit ==
    /\ request \in {"sent", "evicted"}
    /\ ~VerifyActiveBeforeCommit \/ active
    /\ ~VerifyChargeAfterRestart \/ ~restarted \/ ~secondReserved
    /\ CASE Scenario = "inactive" -> deactivated
          [] Scenario = "reactivation" -> deactivated /\ active
          [] Scenario = "evict-in-flight" -> request = "sent" \/ (~charged /\ secondReserved)
          [] Scenario = "late-patch" -> restarted /\ secondReserved
          [] OTHER -> TRUE
    /\ firstReserved' = TRUE
    /\ request' = "committed"
    /\ UNCHANGED <<active, secondReserved, queueLive, charged,
                   restarted, deactivated>>

\* @code: pkg/scheduler.Scheduler.admit
ForgetAfterError ==
    /\ Scenario = "ambiguous-error"
    /\ request = "committed" /\ charged /\ ~KeepCharge
    /\ charged' = FALSE
    /\ UNCHANGED <<active, firstReserved, secondReserved, queueLive,
                   request, restarted, deactivated>>

\* @env: model: The new leader starts before it observes the reservation.
TakeOver ==
    /\ Scenario = "takeover" /\ request = "committed"
    /\ ~restarted
    /\ restarted' = TRUE
    /\ charged' = (charged /\ KeepCharge)
    /\ UNCHANGED <<active, firstReserved, secondReserved, queueLive,
                   request, deactivated>>

\* @env: model: Restart the manager while its admission request is in flight.
Restart ==
    /\ Scenario = "late-patch" /\ request = "sent"
    /\ ~restarted
    /\ restarted' = TRUE
    /\ charged' = FALSE
    /\ UNCHANGED <<active, firstReserved, secondReserved, queueLive,
                   request, deactivated>>

\* @code: pkg/scheduler.Scheduler.prepareWorkload
ReserveSecond ==
    /\ ~charged /\ ~secondReserved /\ queueLive
    /\ CASE Scenario \in {"deactivation", "reactivation", "ambiguous-error", "takeover"} ->
              firstReserved
          [] Scenario = "evict-in-flight" -> request = "evicted"
          [] Scenario = "late-patch" -> restarted
          [] OTHER -> FALSE
    /\ secondReserved' = TRUE
    /\ UNCHANGED <<active, firstReserved, queueLive, charged,
                   request, restarted, deactivated>>

\* @env: model: This bounded check can stop at any state.
Stop == UNCHANGED vars

Next ==
    \/ Pop \/ DeleteQueue \/ Assume \/ Deactivate \/ ObserveInactive
    \/ Reactivate \/ MarkAssumedEvicted \/ ReleaseEvictedClaim \/ Commit
    \/ ForgetAfterError \/ TakeOver \/ Restart \/ ReserveSecond \/ Stop

\* Origin: the legacy Controllers quota and reservation contracts.
QuotaSafety == ~(firstReserved /\ secondReserved)
InactiveNeverReserved == active \/ ~firstReserved
NoReservationInDeletedQueue == queueLive \/ ~firstReserved

====
