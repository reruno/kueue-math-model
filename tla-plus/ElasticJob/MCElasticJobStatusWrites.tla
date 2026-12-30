---- MODULE MCElasticJobStatusWrites ----
EXTENDS ElasticJobStatusWrites

\* The focused runs select one scheduler outcome when they read the copy.
ReadAdmission == ReadOriginal /\ write' = "admit"
ReadNoFit == ReadOriginal /\ write' = "no-fit"
AdmissionOnlyNext == ReadAdmission \/ FinishOriginal \/ ApplyAdmission \/ RejectWrite \/ Done
NoFitOnlyNext == ReadNoFit \/ FinishOriginal \/ ApplyNoFit \/ RejectWrite \/ Done
RejectFinished == original # "finished"
NoRejectedWrite == ~(retired /\ write = "rejected")

====
