---- MODULE MCWorkloadLifecycleDrain ----
EXTENDS WorkloadLifecycleDrain

Protect == TRUE
NoNewPodAfterDrain == ~(newPod /\ originalPod = "gone")
====
