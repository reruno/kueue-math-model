---- MODULE MCElasticJobScheduler ----
EXTENDS ElasticJobScheduler

RetainInactive == TRUE
NoDeactivation == FALSE
AdmitImmediately == {"admitted"}
ReserveFirst == {"reserved"}
FinishOnlyAdmitted == probe = "admitted"
NoAdmittedHandoff == ~(originalFinished /\ probe = "admitted")
FinishOnlyActive == originalActive

NoCopiedHandoff ==
    ~(snapshot = "inactive" /\ originalFinished /\ probe = "admitted" /\ ~probeActive)

NoCancellationWins ==
    ~(snapshot # "none" /\ probe = "deleted")

NoAdmissionWins ==
    ~(cancelRead /\ probe = "admitted")

====
