---- MODULE ElasticJobCompletion ----

\* E6: a Job completes while its replacement WorkloadSlice waits.
\* The original starts admitted. The replacement holds no reservation.
\* No reservation for the replacement arrives before cleanup.

VARIABLES
    \* The Job completion condition.
    \* @writes: api batch/Job
    jobDone,
    \* The Finished conditions of the reserved original and pending replacement.
    \* @writes: api kueue.x-k8s.io/Workload
    originalFinished, replacementFinished

vars == <<jobDone, originalFinished, replacementFinished>>

Init ==
    /\ jobDone = FALSE
    /\ originalFinished = FALSE
    /\ replacementFinished = FALSE

\* @env: kubernetes: Mark the Job complete.
CompleteJob ==
    /\ ~jobDone
    /\ jobDone' = TRUE
    /\ UNCHANGED <<originalFinished, replacementFinished>>

\* Select the pending replacement. After it finishes, the manager sees
\* only the original. Its counts are below the Job request, so the scale-up
\* path returns no WorkloadSlice.
\* @code: pkg/workloadslicing.normalizeActiveSlices
\* @code: pkg/workloadslicing.Manager.resizeExistingSlice
SelectedForFinish == IF replacementFinished THEN {} ELSE {"replacement"}

\* Finish the selected WorkloadSlice after the Job completes.
\* @code: pkg/controller/jobframework.JobReconciler.reconcileFinishedJob
FinishSlice ==
    /\ jobDone
    /\ \/ /\ "replacement" \in SelectedForFinish
          /\ ~replacementFinished
          /\ replacementFinished' = TRUE
          /\ UNCHANGED originalFinished
       \/ /\ "original" \in SelectedForFinish
          /\ ~originalFinished
          /\ originalFinished' = TRUE
          /\ UNCHANGED replacementFinished
    /\ UNCHANGED jobDone

\* @env: model: Keep the final state after Job completion.
IdleAfterCompletion == jobDone /\ UNCHANGED vars

Next == CompleteJob \/ FinishSlice \/ IdleAfterCompletion

Spec == Init /\ [][Next]_vars /\ WF_vars(FinishSlice)

\* Origin: the full model's JobCompletionFreesQuota contract.
\* Only the original can hold quota in this slice.
ContractJobCompletionFreesQuota == jobDone ~> originalFinished

====
