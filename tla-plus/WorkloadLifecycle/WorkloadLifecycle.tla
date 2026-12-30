---- MODULE WorkloadLifecycle ----

\* One active Workload, one required AdmissionCheck, and one Job.
\* The run ends when Kueue releases the eviction reservation.

VARIABLES
    \* Workload status and the AdmissionCheck decision.
    \* @writes: api kueue.x-k8s.io/Workload
    phase, ready,
    \* Whether the Job can start new Pods.
    \* @writes: api batch/Job
    suspended,
    \* Whether the Job has an active Pod.
    \* @writes: api core/Pod
    running

vars == <<phase, ready, suspended, running>>

Init ==
    /\ phase = "pending"
    /\ ready = FALSE
    /\ suspended = TRUE
    /\ running = FALSE

\* @code: pkg/scheduler.Scheduler.prepareWorkload
Reserve ==
    /\ phase = "pending"
    /\ phase' = "reserved"
    /\ UNCHANGED <<ready, suspended, running>>

\* @env: model: The required AdmissionCheck becomes ready once.
CheckReady ==
    /\ phase = "reserved"
    /\ ~ready
    /\ ready' = TRUE
    /\ UNCHANGED <<phase, suspended, running>>

CanAdmit == ready

\* @code: pkg/controller/core.WorkloadReconciler.syncAdmittedCondition
Admit ==
    /\ phase = "reserved"
    /\ CanAdmit
    /\ phase' = "admitted"
    /\ UNCHANGED <<ready, suspended, running>>

\* @code: pkg/controller/jobframework.JobReconciler.startJob
StartJob ==
    /\ phase = "admitted"
    /\ suspended
    /\ suspended' = FALSE
    /\ UNCHANGED <<phase, ready, running>>

\* @env: kubernetes: The Job starts one Pod.
StartPod ==
    /\ phase = "admitted"
    /\ ~suspended
    /\ ~running
    /\ running' = TRUE
    /\ UNCHANGED <<phase, ready, suspended>>

\* @code: pkg/workload.Evict
Evict ==
    /\ phase = "admitted"
    /\ phase' = "evicted"
    /\ ready' = FALSE
    /\ UNCHANGED <<suspended, running>>

\* @code: pkg/controller/jobframework.JobReconciler.stopJob
SuspendJob ==
    /\ phase = "evicted"
    /\ ~suspended
    /\ suspended' = TRUE
    /\ UNCHANGED <<phase, ready, running>>

\* @env: kubernetes: The active Pod stops after suspension.
DrainPod ==
    /\ suspended
    /\ running
    /\ running' = FALSE
    /\ UNCHANGED <<phase, ready, suspended>>

CanRelease == ~running

\* @code: pkg/controller/jobframework.JobReconciler.clearAdmissionAfterEviction
Release ==
    /\ phase = "evicted"
    /\ suspended
    /\ CanRelease
    /\ phase' = "released"
    /\ UNCHANGED <<ready, suspended, running>>

\* @env: model: End after quota release.
Done == phase = "released" /\ UNCHANGED vars

Next ==
    \/ Reserve \/ CheckReady \/ Admit \/ StartJob \/ StartPod
    \/ Evict \/ SuspendJob \/ DrainPod \/ Release \/ Done

Spec == Init /\ [][Next]_vars /\ WF_vars(SuspendJob)
        /\ WF_vars(DrainPod) /\ WF_vars(Release)

\* Origin: the legacy Workload lifecycle admission contract.
AdmissionNeedsReady == phase = "admitted" => ready
\* Origin: the legacy Workload lifecycle quota contract.
RunningNeedsQuota == running => phase \in {"admitted", "evicted"}
\* Origin: the legacy Workload lifecycle eviction progress contract.
EvictionReleasesQuota == (phase = "evicted") ~> (phase = "released")

====
