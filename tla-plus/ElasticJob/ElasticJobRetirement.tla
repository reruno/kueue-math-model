---- MODULE ElasticJobRetirement ----

\* E3 starts with one pending replacement and an admitted original slice.
VARIABLES
    \* The replacement gets admitted, gets evicted, and can finish.
    \* @writes: api kueue.x-k8s.io/Workload
    replacement, originalFinished,
    \* The user restores the old Job size, then the Job can restart.
    \* @writes: api batch/Job
    oldSizeRequested, originalRuns

vars == <<replacement, originalFinished, oldSizeRequested, originalRuns>>

Init ==
    /\ replacement = "pending"
    /\ originalFinished = FALSE
    /\ oldSizeRequested = FALSE
    /\ originalRuns = FALSE

\* @code: pkg/scheduler.Scheduler.patchWorkloadAdmission
CommitAdmission ==
    /\ replacement = "pending"
    /\ replacement' = "admitted"
    /\ UNCHANGED <<originalFinished, oldSizeRequested, originalRuns>>

\* @code: pkg/workload.Evict
EvictReplacement ==
    /\ replacement = "admitted"
    /\ ~originalFinished
    /\ replacement' = "evicted"
    /\ UNCHANGED <<originalFinished, oldSizeRequested, originalRuns>>

\* @code: pkg/workloadslicing.normalizeActiveSlices
FinishEvictedReplacement ==
    /\ replacement = "evicted"
    /\ replacement' = "finished"
    /\ UNCHANGED <<originalFinished, oldSizeRequested, originalRuns>>

\* @env: user: Restore the Job to the old size.
RestoreOldSize ==
    /\ replacement = "finished"
    /\ ~oldSizeRequested
    /\ oldSizeRequested' = TRUE
    /\ UNCHANGED <<replacement, originalFinished, originalRuns>>

\* The user has restored the old size. The Job reconciler can use the
\* original admission again after the replacement finishes.
\* @code: pkg/workloadslicing.Manager.EnsureWorkloadSlices
RestartOnOriginal ==
    /\ oldSizeRequested
    /\ replacement = "finished"
    /\ ~originalFinished
    /\ ~originalRuns
    /\ originalRuns' = TRUE
    /\ UNCHANGED <<replacement, originalFinished, oldSizeRequested>>

CanFinishOriginal == TRUE

\* The scheduler has a delayed finish from the replacement's admission.
\* @code: pkg/scheduler.Scheduler.replaceWorkloadSlice
FinishOriginal ==
    /\ replacement # "pending"
    /\ ~originalFinished
    /\ CanFinishOriginal
    /\ originalFinished' = TRUE
    /\ UNCHANGED <<replacement, oldSizeRequested, originalRuns>>

\* @env: model: End after the handoff or the protected restart.
Done ==
    /\ (originalFinished \/ (originalRuns /\ ~CanFinishOriginal))
    /\ UNCHANGED vars

Next ==
    \/ CommitAdmission
    \/ EvictReplacement
    \/ FinishEvictedReplacement
    \/ RestoreOldSize
    \/ RestartOnOriginal
    \/ FinishOriginal
    \/ Done

\* Origin: the full model's RunOnlyWhenAdmitted contract.
RestartKeepsAdmission == ~(originalRuns /\ originalFinished)

====
