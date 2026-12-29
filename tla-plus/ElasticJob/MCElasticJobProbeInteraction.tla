---- MODULE MCElasticJobProbeInteraction ----
EXTENDS ElasticJobProbeInteraction

RetainInactive == TRUE
FinishOnlyActive == originalActive

NoCopiedHandoff ==
    ~(snapshot = "inactive" /\ originalFinished /\ probe = "admitted" /\ ~probeActive)

NoCancellationWins ==
    ~(snapshot # "none" /\ probe = "deleted")

NoAdmissionWins ==
    ~(cancelRead /\ probe = "admitted")

====
