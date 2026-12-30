---- MODULE MCConcurrentAdmissionRelease ----
EXTENDS ConcurrentAdmissionRelease

ClearAfterParentRelease == parentPhase = "released"
NoDrainedCleanup == ~(variantPhase = "released" /\ ~jobRunning)

====
