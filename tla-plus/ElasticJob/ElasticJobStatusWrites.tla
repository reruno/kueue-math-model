---- MODULE ElasticJobStatusWrites ----

\* E2 starts with an old WorkloadSlice eligible for another scheduling
\* attempt, and a replacement that the Job reconciler can select.
VARIABLES
    \* The API server's phase of the original WorkloadSlice.
    \* @writes: api kueue.x-k8s.io/Workload
    original,
    \* Whether normalization has finished the original at least once.
    \* @writes: none: Record the normalization event for the invariant.
    retired,
    \* The scheduler has a copy without Finished and a write to send.
    \* @writes: none: Represent the scheduler's in-flight status write.
    write

vars == <<original, retired, write>>

Init ==
    /\ original = "pending"
    /\ retired = FALSE
    /\ write = "none"

\* @code: pkg/scheduler.Scheduler.schedule
ReadOriginal ==
    /\ original = "pending"
    /\ write = "none"
    /\ write' \in {"admit", "no-fit"}
    /\ UNCHANGED <<original, retired>>

\* @code: pkg/workloadslicing.normalizeActiveSlices
FinishOriginal ==
    /\ ~retired
    /\ original' = "finished"
    /\ retired' = TRUE
    /\ UNCHANGED write

CanApplyWrite == TRUE

\* The loose apply writes the scheduler's copy of the admission conditions.
\* @code: pkg/scheduler.Scheduler.patchWorkloadAdmission
\* @code: pkg/workload/patching.admissionStatusPatch
ApplyAdmission ==
    /\ write = "admit"
    /\ CanApplyWrite
    /\ original' = "admitted"
    /\ write' = "done"
    /\ UNCHANGED retired

\* A NoFit status apply also omits Finished from the managed conditions.
\* @code: pkg/scheduler.Scheduler.requeueAndUpdate
\* @code: pkg/workload/patching.admissionStatusPatch
ApplyNoFit ==
    /\ write = "no-fit"
    /\ CanApplyWrite
    /\ original' = "pending"
    /\ write' = "done"
    /\ UNCHANGED retired

\* @env: model: Reject the stale write under the control guard.
RejectWrite ==
    /\ write \in {"admit", "no-fit"}
    /\ ~CanApplyWrite
    /\ write' = "rejected"
    /\ UNCHANGED <<original, retired>>

\* @env: model: End after normalization and the write or its rejection.
Done ==
    /\ retired
    /\ write \in {"done", "none", "rejected"}
    /\ UNCHANGED vars

\* Origin: the full model's Lifecycle refinement.
FinishedStaysFinished == retired => original = "finished"

====
