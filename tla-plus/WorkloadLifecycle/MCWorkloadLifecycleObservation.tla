---- MODULE MCWorkloadLifecycleObservation ----
EXTENDS WorkloadLifecycleObservation

Protect == TRUE
RaceNext ==
    \/ Capture \/ UpdateStatus
    \/ updated /\ (WriteOldStatus \/ StartOnOldAdmission)
    \/ Stop
NoHandledStaleCopy == ~(updated /\ wrote)
====
