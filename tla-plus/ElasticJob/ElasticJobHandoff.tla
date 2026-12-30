---- MODULE ElasticJobHandoff ----

CONSTANT ReservationResults
VARIABLES
    \* The replacement's admission phase and the original's Finished condition.
    replacement, originalFinished

\* The scheduler can admit the replacement as part of the reservation.
ReserveReplacement ==
    /\ replacement = "pending"
    /\ replacement' \in ReservationResults
    /\ UNCHANGED originalFinished

\* The Workload reconciler admits the replacement after its checks pass.
AdmitReplacement ==
    /\ replacement = "reserved"
    /\ replacement' = "admitted"
    /\ UNCHANGED originalFinished

\* The scheduler finishes the original in a separate write.
FinishOriginal ==
    /\ replacement \in {"reserved", "admitted"}
    /\ ~originalFinished
    /\ originalFinished' = TRUE
    /\ UNCHANGED replacement

====
