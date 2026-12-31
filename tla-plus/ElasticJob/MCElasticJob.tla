---- MODULE MCElasticJob ----
EXTENDS ElasticJob

AllowUngateOnReservation == replacement \in {"reserved", "admitted"}

NoCompletedHandoff == ~(originalFinished /\ extraPod = "ungated")

ReserveWithoutAdmission == {"reserved"}

NoHoldWithQuota == ~(queueHeld /\ originalFinished /\ replacement = "reserved")

FinishAfterAdmission == replacement = "admitted"

KeepQuotaWhileOriginalPodRuns == ~originalFinished

QueueStopNext ==
    \/ Next
    \/ HoldQueue
    \/ ReleaseReplacement
    \/ queueHeld /\ UNCHANGED vars

\* Start with an admitted original slice and a pending replacement.
InitHandoff(jobRunning) ==
    /\ scaleRequested = TRUE
    /\ replacement = "pending"
    /\ originalFinished = FALSE
    /\ extraPod = "absent"
    /\ queueHeld = FALSE
    /\ InteractionStateInit(jobRunning)

InitInteraction == InitHandoff(FALSE)

AdmitImmediately == {"admitted"}

\* Start the drain check with a Job that is still active on the original.
InitDeactivation == InitHandoff(TRUE)

\* First head of https://github.com/kubernetes-sigs/kueue/pull/19219
\* 3c673f1fffbaee2a58c9a0d49946987305029136, before the split.
\* A fresh predecessor read at nomination blocks a new pick of inactive A.
\* A successful nomination can still commit after A changes.
FirstRead == ~originalActive /\ ReadWithdrawalProbe

\* normalizeActiveSlices finishes A without a transfer. The controller
\* must complete its pending delete or retry before another reconcile.
FirstFinish == withdrawal.phase = "idle" /\ FinishOriginal

FirstNext ==
    \/ DeactivateOriginal \/ ObserveDeactivation
    \/ SelectProbe
    \/ (snapshot = "active" /\ ReserveReplacement)
    \/ AdmitReplacement
    \/ FirstRead \/ RemoveWithdrawalFinalizer \/ DeleteWithdrawnProbe \/ RetryWithdrawal
    \/ FirstFinish \/ StartOnProbe
    \/ EvictOriginal \/ StopDeactivatedJob \/ ReleaseOriginalQuota \/ Wait

FirstSpec ==
    /\ InitDeactivation
    /\ [][FirstNext]_vars
    /\ WF_vars(FirstRead)
    /\ WF_vars(RemoveWithdrawalFinalizer)
    /\ WF_vars(DeleteWithdrawnProbe)
    /\ WF_vars(RetryWithdrawal)
    /\ WF_vars(FirstFinish)
    /\ WF_vars(EvictOriginal)
    /\ WF_vars(StopDeactivatedJob)
    /\ WF_vars(ReleaseOriginalQuota)

====
