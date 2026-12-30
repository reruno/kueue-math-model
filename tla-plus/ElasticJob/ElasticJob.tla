---- MODULE ElasticJob ----

\* KEP-77, Story 2: one admitted batch Job grows from one Pod to two.
\* https://github.com/kubernetes-sigs/kueue/tree/e79c27d20973ccf21853e6f220e5789a8e42dab4/keps/77-dynamically-sized-jobs

VARIABLES
    \* One request raises Job parallelism from one to two.
    \* @writes: api batch/Job
    scaleRequested,
    \* The replacement is absent, pending, reserved, or admitted.
    \* The original WorkloadSlice starts admitted and can finish.
    \* @writes: api kueue.x-k8s.io/Workload
    replacement, originalFinished,
    \* The extra Pod can be absent, gated, or eligible for scheduling.
    \* @writes: api core/Pod
    extraPod,
    \* The user can hold the LocalQueue during the handoff.
    \* @writes: api kueue.x-k8s.io/LocalQueue
    queueHeld

vars == <<scaleRequested, replacement, originalFinished, extraPod, queueHeld>>

Init ==
    /\ scaleRequested = FALSE
    /\ replacement = "absent"
    /\ originalFinished = FALSE
    /\ extraPod = "absent"
    /\ queueHeld = FALSE

\* The user requests one additional Pod.
\* @env: user: Increase the Job parallelism to two.
RequestScaleUp ==
    /\ ~scaleRequested
    /\ scaleRequested' = TRUE
    /\ UNCHANGED <<replacement, originalFinished, extraPod, queueHeld>>

\* The Job reconciler creates a replacement WorkloadSlice.
\* @code: pkg/workloadslicing.Manager.EnsureWorkloadSlices
CreateReplacement ==
    /\ scaleRequested
    /\ replacement = "absent"
    /\ replacement' = "pending"
    /\ UNCHANGED <<scaleRequested, originalFinished, extraPod, queueHeld>>

\* The Job controller creates the extra Pod with the Kueue gate.
\* @env: kubernetes: Create the additional Pod with its scheduling gate.
CreateExtraPod ==
    /\ scaleRequested
    /\ extraPod = "absent"
    /\ extraPod' = "gated"
    /\ UNCHANGED <<scaleRequested, replacement, originalFinished, queueHeld>>

ReservationResults == {"reserved", "admitted"}

\* The scheduler reserves quota for the replacement. The same patch can
\* admit it when its AdmissionChecks are ready.
\* @code: pkg/scheduler.Scheduler.admit
ReserveReplacement ==
    /\ replacement = "pending"
    /\ replacement' \in ReservationResults
    /\ UNCHANGED <<scaleRequested, originalFinished, extraPod, queueHeld>>

CanFinishOriginal == replacement \in {"reserved", "admitted"}

\* The scheduler finishes the original WorkloadSlice in a separate write.
\* @code: pkg/scheduler.Scheduler.replaceWorkloadSlice
FinishOriginal ==
    /\ CanFinishOriginal
    /\ ~originalFinished
    /\ originalFinished' = TRUE
    /\ UNCHANGED <<scaleRequested, replacement, extraPod, queueHeld>>

\* The Workload reconciler admits the replacement after its checks pass.
\* @code: pkg/workload.SyncAdmittedCondition
AdmitReplacement ==
    /\ replacement = "reserved"
    /\ ~queueHeld
    /\ replacement' = "admitted"
    /\ UNCHANGED <<scaleRequested, originalFinished, extraPod, queueHeld>>

\* @env: user: Hold the LocalQueue while the replacement waits for admission.
HoldQueue ==
    /\ replacement = "reserved"
    /\ ~queueHeld
    /\ queueHeld' = TRUE
    /\ UNCHANGED <<scaleRequested, replacement, originalFinished, extraPod>>

CanReleaseReplacement == TRUE

\* @code: pkg/controller/core.WorkloadReconciler.reconcileOnLocalQueueActiveState
\* @code: pkg/controller/core.WorkloadReconciler.markUnadmitted
ReleaseReplacement ==
    /\ queueHeld
    /\ replacement = "reserved"
    /\ CanReleaseReplacement
    /\ replacement' = "released"
    /\ UNCHANGED <<scaleRequested, originalFinished, extraPod, queueHeld>>

CanUngate == replacement = "admitted"

\* The ungater removes the scheduling gate from the extra Pod.
\* @code: pkg/controller/elasticjobs.elasticJobUngater.podsToUngate
UngateExtraPod ==
    /\ extraPod = "gated"
    /\ CanUngate
    /\ extraPod' = "ungated"
    /\ UNCHANGED <<scaleRequested, replacement, originalFinished, queueHeld>>

\* This scenario ends after the WorkloadSlice handoff and Pod ungate.
\* @env: model: Keep the final state.
FinishScenario ==
    /\ replacement = "admitted"
    /\ originalFinished
    /\ extraPod = "ungated"
    /\ UNCHANGED vars

Next ==
    \/ RequestScaleUp
    \/ CreateReplacement
    \/ CreateExtraPod
    \/ ReserveReplacement
    \/ FinishOriginal
    \/ AdmitReplacement
    \/ UngateExtraPod
    \/ FinishScenario

\* Origin: the full model's RunOnlyWhenAdmitted contract. The original Pod
\* stays running throughout this slice. Upstream intent remains open.
OriginalPodHasAdmission == originalFinished => replacement = "admitted"

\* Origin: the full model's RunOnlyWithinAdmission contract. In this
\* scenario either the original or replacement slice must hold quota.
OriginalPodHasQuota ==
    originalFinished => replacement \in {"reserved", "admitted"}

\* Origin: KEP-77, Story 2.
UngateAfterAdmission == extraPod = "ungated" => replacement = "admitted"

\* Origin: model assumptions for one scale-up and no eviction.
IndInv ==
    /\ queueHeld = FALSE
    /\ scaleRequested \in BOOLEAN
    /\ replacement \in {"absent", "pending", "reserved", "admitted"}
    /\ originalFinished \in BOOLEAN
    /\ extraPod \in {"absent", "gated", "ungated"}
    /\ (replacement # "absent" \/ extraPod # "absent") => scaleRequested
    /\ originalFinished => replacement \in {"reserved", "admitted"}
    /\ UngateAfterAdmission

====
