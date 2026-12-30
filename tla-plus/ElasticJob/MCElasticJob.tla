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
InitInteraction ==
    /\ scaleRequested = TRUE
    /\ replacement = "pending"
    /\ originalFinished = FALSE
    /\ extraPod = "absent"
    /\ queueHeld = FALSE
    /\ InteractionStateInit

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

====
