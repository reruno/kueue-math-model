---- MODULE WorkloadLifecycleDrain ----

\* Controller findings 4, 7 and 8. Start with one admitted Job.
\* Use one original Pod and one unit of quota. The replacement Pod can
\* belong to the same Job after readmission or to a different Job.
CONSTANT Scenario
VARIABLES
    \* Events that mark an eviction or a Workload deletion.
    \* @writes: api kueue.x-k8s.io/Workload
    evicted, deleting, released, newReserved,
    \* The Job suspension state and the active count that its controller sees.
    \* @writes: api batch/Job
    suspended, statusActive,
    \* Whether each Pod still uses capacity.
    \* @writes: api core/Pod
    originalPod, newPod

vars == <<evicted, deleting, released, newReserved, suspended,
          statusActive, originalPod, newPod>>

Init ==
    /\ evicted = FALSE /\ deleting = FALSE /\ released = FALSE
    /\ newReserved = FALSE /\ suspended = FALSE /\ newPod = FALSE
    /\ originalPod = IF Scenario = "status-lag" THEN "absent" ELSE "active"
    /\ statusActive = (originalPod = "active")

\* @code: pkg/workload.Evict
Evict ==
    /\ Scenario # "deletion" /\ ~evicted
    /\ evicted' = TRUE
    /\ UNCHANGED <<deleting, released, newReserved, suspended,
                   statusActive, originalPod, newPod>>

\* @env: user: Delete the original Workload.
Delete ==
    /\ Scenario = "deletion" /\ ~deleting
    /\ deleting' = TRUE
    /\ UNCHANGED <<evicted, released, newReserved, suspended,
                   statusActive, originalPod, newPod>>

\* @env: kubernetes: Start the Pod before the Job suspension takes effect.
StartLatePod ==
    /\ Scenario = "status-lag" /\ evicted /\ ~suspended
    /\ originalPod = "absent"
    /\ originalPod' = "active"
    /\ UNCHANGED <<evicted, deleting, released, newReserved, suspended,
                   statusActive, newPod>>

\* @code: pkg/controller/jobframework.JobReconciler.stopJob
Suspend ==
    /\ (evicted \/ deleting) /\ ~suspended
    /\ suspended' = TRUE
    /\ UNCHANGED <<evicted, deleting, released, newReserved, statusActive,
                   originalPod, newPod>>

\* @env: kubernetes: Move the suspended Job's Pod to termination.
BeginTermination ==
    /\ suspended /\ originalPod = "active"
    /\ originalPod' = "terminating"
    /\ UNCHANGED <<evicted, deleting, released, newReserved, suspended,
                   statusActive, newPod>>

\* @env: kubernetes: Update the Job's active count.
ObserveActive ==
    /\ statusActive # (originalPod = "active")
    /\ statusActive' = (originalPod = "active")
    /\ UNCHANGED <<evicted, deleting, released, newReserved, suspended,
                   originalPod, newPod>>

\* @env: kubernetes: Finish terminating the original Pod.
RemovePod ==
    /\ originalPod = "terminating"
    /\ originalPod' = "gone"
    /\ UNCHANGED <<evicted, deleting, released, newReserved, suspended,
                   statusActive, newPod>>

WaitForActualDrain == FALSE

\* With the old deletion behavior, the finalizer can leave before Pods stop.
\* @code: pkg/controller/jobframework.JobReconciler.clearAdmissionAfterEviction
\* @code: pkg/controller/jobframework.JobReconciler.ReconcileGenericJob
Release ==
    /\ suspended /\ ~released
    /\ (Scenario = "deletion" \/ ~statusActive)
    /\ ~WaitForActualDrain \/ originalPod \in {"absent", "gone"}
    /\ released' = TRUE
    /\ UNCHANGED <<evicted, deleting, newReserved, suspended, statusActive,
                   originalPod, newPod>>

\* @code: pkg/scheduler.Scheduler.prepareWorkload
ReserveNext ==
    /\ released /\ ~newReserved
    /\ newReserved' = TRUE
    /\ UNCHANGED <<evicted, deleting, released, suspended, statusActive,
                   originalPod, newPod>>

\* @env: kubernetes: Start the new admitted Pod.
StartNextPod ==
    /\ newReserved /\ ~newPod
    /\ newPod' = TRUE
    /\ UNCHANGED <<evicted, deleting, released, newReserved, suspended,
                   statusActive, originalPod>>

\* @env: model: This bounded check can stop at any state.
Stop == UNCHANGED vars

Next ==
    \/ Evict \/ Delete \/ StartLatePod \/ Suspend \/ BeginTermination
    \/ ObserveActive \/ RemovePod \/ Release \/ ReserveNext \/ StartNextPod \/ Stop

\* Origin: legacy Controllers finding 4.
ActivePodKeepsQuota == originalPod = "active" => ~released
\* Origin: legacy Controllers findings 7 and 8, including terminating Pods.
PodCapacitySafety == ~newPod \/ originalPod \in {"absent", "gone"}

====
