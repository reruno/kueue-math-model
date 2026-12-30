---- MODULE MCConcurrentAdmissionCopy ----
EXTENDS ConcurrentAdmissionCopy

CopyOnlyToActiveParent == parentActive
NoJobStarted == ~jobRunning
NoDeactivation == ~(~parentActive /\ ~variantActive /\ ~parentAdmitted)

====
