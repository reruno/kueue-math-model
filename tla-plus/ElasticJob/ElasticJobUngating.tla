---- MODULE ElasticJobUngating ----

\* E1 and E4: one Job, one gated Pod with room in the grant, and one rollover.
\* Start with the Pod present and the replacement pending. Keep the Pod until
\* the ungater decides. Stop the trace at the gate removal.

VARIABLES
    \* The API and informer can disagree on which slice can ungate the Pod.
    \* @writes: api kueue.x-k8s.io/Workload
    admittedSlice, observedSlice,
    \* The Job integration can suspend the Job, then resume it once.
    \* @writes: api batch/Job
    jobState,
    \* The Pod starts with the elastic scheduling gate.
    \* @writes: api core/Pod
    gated

vars == <<admittedSlice, observedSlice, jobState, gated>>

Init ==
    /\ admittedSlice = "original"
    /\ observedSlice = "original"
    /\ jobState = "running"
    /\ gated = TRUE

\* Eviction makes the original slice ineligible to ungate the Pod.
\* @code: pkg/workload.Evict
EvictOriginal ==
    /\ gated
    /\ admittedSlice = "original"
    /\ admittedSlice' = "none"
    /\ UNCHANGED <<observedSlice, jobState, gated>>

\* The job reconciler suspends the Job while no slice supports it.
\* @code: pkg/controller/jobs/job.Job.Stop
SuspendJob ==
    /\ gated
    /\ admittedSlice = "none"
    /\ jobState = "running"
    /\ jobState' = "suspended"
    /\ UNCHANGED <<admittedSlice, observedSlice, gated>>

\* The scheduler admits the pending replacement in this rollover.
\* @code: pkg/scheduler.Scheduler.admit
AdmitReplacement ==
    /\ gated
    /\ admittedSlice = "none"
    /\ admittedSlice' = "replacement"
    /\ UNCHANGED <<observedSlice, jobState, gated>>

\* The informer delivers the new Workload state.
\* @env: kubernetes: Deliver the changed Workload state to the informer.
ObserveSlice ==
    /\ gated
    /\ observedSlice # admittedSlice
    /\ observedSlice' = admittedSlice
    /\ UNCHANGED <<admittedSlice, jobState, gated>>

\* The job reconciler resumes the Job after it sees the new admission.
\* @code: pkg/controller/jobs/job.Job.RunWithPodSetsInfo
ResumeJob ==
    /\ gated
    /\ jobState = "suspended"
    /\ observedSlice = "replacement"
    /\ jobState' = "resumed"
    /\ UNCHANGED <<admittedSlice, observedSlice, gated>>

UngaterSlice == observedSlice
CanUngateJob == TRUE

\* The ungater selects a slice from its client and patches the Pod.
\* @code: pkg/controller/elasticjobs.elasticJobUngater.Reconcile
\* @code: pkg/workloadslicing.FindActiveWorkload
UngatePod ==
    /\ gated
    /\ UngaterSlice # "none"
    /\ CanUngateJob
    /\ gated' = FALSE
    /\ UNCHANGED <<admittedSlice, observedSlice, jobState>>

\* @env: model: Keep the final state after the gate removal.
FinishScenario == ~gated /\ UNCHANGED vars

Next ==
    \/ EvictOriginal
    \/ SuspendJob
    \/ AdmitReplacement
    \/ ObserveSlice
    \/ ResumeJob
    \/ UngatePod
    \/ FinishScenario

\* Origin: the full model's Lifecycle refinement, finding E1.
GateProtectsSuspendedJob == jobState = "suspended" => gated

\* Origin: the full model's Lifecycle refinement, finding E4.
\* The ungater's observation cannot supply admission after eviction.
GateRequiresCurrentAdmission == ~gated => admittedSlice # "none"

====
