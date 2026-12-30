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

RetainInactive == TRUE
NoDeactivation == FALSE
AdmitImmediately == {"admitted"}
NoAdmittedHandoff == ~(originalFinished /\ replacement = "admitted")
FinishOnlyActive == originalActive

NoCopiedHandoff ==
    ~(snapshot = "inactive" /\ originalFinished /\ replacement = "admitted" /\ ~replacementActive)

NoCancellationWins ==
    ~(snapshot # "none" /\ replacement = "deleted")

NoAdmissionWins ==
    ~(cancelRead # "none" /\ replacement = "admitted")


\* Start the drain check with a Job that is still active on the original.
InitDeactivation == InitHandoff(TRUE)

\* Assume that enabled controller steps and Pod drain eventually succeed.
DeactivationFairness ==
    /\ WF_vars(ReadPendingProbeForCancellation)
    /\ WF_vars(RequestProbeDeletion)
    /\ WF_vars(FinishProbeDeletion)
    /\ WF_vars(CopyDeactivation)
    /\ WF_vars(ReconcilerFinishOriginal)
    /\ WF_vars(EvictOriginal)
    /\ WF_vars(EvictReplacement)
    /\ WF_vars(StopDeactivatedJob)
    /\ WF_vars(ReleaseOriginalQuota)
    /\ WF_vars(ReleaseReplacementQuota)

DeactivationSpec ==
    /\ InitDeactivation
    /\ [][DeactivationNext]_vars
    /\ DeactivationFairness

NoFreshReservation ==
    ~(snapshot = "absent" /\ replacement \in {"reserved", "admitted"})

NoCancellationDrain == ~(replacement = "deleted" /\ DeactivationComplete)
NoReservationDrain == ~(replacement = "released" /\ DeactivationComplete)


\* Schedule and retry an enabled write when its inputs stay the same.
\* An admission check eventually succeeds when the probe keeps its reservation.
WithdrawalSpec ==
    /\ InitInteraction
    /\ [][WithdrawalNext]_vars
    /\ WF_vars(ReadWithdrawalProbe)
    /\ WF_vars(RemoveWithdrawalFinalizer)
    /\ WF_vars(RetryWithdrawal)
    /\ WF_vars(DeleteWithdrawnProbe)
    /\ WF_vars(AdmitReplacement)
    /\ WF_vars(ReconcilerFinishOriginal)

IgnoreWithdrawalPreconditions == TRUE
NoWithdrawalDelete == FALSE

NoWithdrawalRetryAfterStatusWrite ==
    ~(withdrawal.hadConflict /\ withdrawal.statusChanged /\ replacement = "deleted")

NoWithdrawalRetryAfterRecreation ==
    ~(withdrawal.hadConflict /\ withdrawal.recreated /\ replacement = "deleted")

NoWithdrawalSurvivor ==
    ~(withdrawal.hadConflict /\ ~withdrawal.finalizer
      /\ ~withdrawal.statusChanged /\ ~withdrawal.recreated
      /\ replacement = "admitted" /\ originalFinished)


CombinedSpec ==
    /\ InitDeactivation
    /\ [][CombinedNext]_vars
    /\ DeactivationFairness

NoCancellationDelete == FALSE

NoClearedWithdrawalWithDeletion ==
    ~(originalActive /\ drain.reclaim = "complete" /\ replacement = "deleting")

NoDeactivationAfterWithdrawalRead ==
    ~(~originalActive /\ drain.reclaim = "pending" /\ cancelRead = "withdrawal"
      /\ replacement = "released" /\ DeactivationComplete)

====
