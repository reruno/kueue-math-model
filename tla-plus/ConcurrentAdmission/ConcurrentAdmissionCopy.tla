---- MODULE ConcurrentAdmissionCopy ----

\* CA1 starts with an admitted Variant. The Parent has yet to receive
\* its first admission.

VARIABLES
    \* The user or Variant controller can deactivate a Workload.
    \* @writes: api kueue.x-k8s.io/Workload
    parentActive, variantActive,
    \* The Parent receives the Variant's admission.
    \* @writes: api kueue.x-k8s.io/Workload
    parentAdmitted,
    \* The Job reconciler can start the Job.
    \* @writes: api batch/Job
    jobRunning

vars == <<parentActive, variantActive, parentAdmitted, jobRunning>>

Init ==
    /\ parentActive = TRUE
    /\ variantActive = TRUE
    /\ parentAdmitted = FALSE
    /\ jobRunning = FALSE

\* This check models deactivation before the first admission copy.
\* @env: user: Deactivate the Parent.
DeactivateParent ==
    /\ parentActive
    /\ ~parentAdmitted
    /\ parentActive' = FALSE
    /\ UNCHANGED <<variantActive, parentAdmitted, jobRunning>>

\* The update changes spec.active. The Variant can still be Admitted.
\* @code: pkg/controller/concurrentadmission.variantReconciler.deactivateVariants
\* @code: pkg/controller/concurrentadmission.variantReconciler.deactivateVariant
DeactivateVariant ==
    /\ ~parentActive
    /\ variantActive
    /\ variantActive' = FALSE
    /\ UNCHANGED <<parentActive, parentAdmitted, jobRunning>>

CanCopyAdmission == TRUE

\* On the inactive path, the same reconcile deactivates the Variant first.
\* The Variant keeps its admission until the Workload reconciler evicts it.
\* @code: pkg/controller/concurrentadmission.variantReconciler.syncAdmissionStatus
CopyAdmission ==
    /\ ~parentAdmitted
    /\ (parentActive \/ ~variantActive)
    /\ CanCopyAdmission
    /\ parentAdmitted' = TRUE
    /\ UNCHANGED <<parentActive, variantActive, jobRunning>>

\* @code: pkg/controller/jobframework.JobReconciler.startJob
StartJob ==
    /\ parentAdmitted
    /\ ~jobRunning
    /\ jobRunning' = TRUE
    /\ UNCHANGED <<parentActive, variantActive, parentAdmitted>>

\* @env: model: Keep the outcome of the copy and start decisions.
Done ==
    /\ (jobRunning \/ (~variantActive /\ ~CanCopyAdmission))
    /\ UNCHANGED vars

Next == DeactivateParent \/ DeactivateVariant \/ CopyAdmission \/ StartJob \/ Done

\* Origin: the inactive admission rule in the full model's Lifecycle refinement.
InactiveParentStaysUnadmitted == ~parentActive => ~parentAdmitted

====
