---- MODULE MCTASReplacement ----
EXTENDS TASReplacement

WaitForOldPodFailure == oldPod = "failed"
NoReplacementBind == newPod # "bound"

====
