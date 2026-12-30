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
    ~(cancelRead /\ replacement = "admitted")


\* Start the drain check with a Job that is still active on the original.
InitDeactivation == InitHandoff(TRUE)

\* Assume that enabled controller steps and Pod drain eventually succeed.
DeactivationSpec ==
    /\ InitDeactivation
    /\ [][DeactivationNext]_vars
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

NoFreshReservation ==
    ~(snapshot = "absent" /\ replacement \in {"reserved", "admitted"})

NoCancellationDrain == ~(replacement = "deleted" /\ DeactivationComplete)
NoReservationDrain == ~(replacement = "released" /\ DeactivationComplete)

====
