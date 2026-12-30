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

====
