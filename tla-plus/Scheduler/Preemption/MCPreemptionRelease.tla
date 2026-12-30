---- MODULE MCPreemptionRelease ----
EXTENDS PreemptionRelease

AlwaysRequestRetry == TRUE
NoRetriedAfterGap == ~(higherReserved /\ probeEvaluated /\ ~probeReserved /\ ~waiting)
NoRestoredQuotaUse == ~probeReserved

====
