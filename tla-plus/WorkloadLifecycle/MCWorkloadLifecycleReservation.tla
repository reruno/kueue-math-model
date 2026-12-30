---- MODULE MCWorkloadLifecycleReservation ----
EXTENDS WorkloadLifecycleReservation

Protect == TRUE
Reject == FALSE
NoInactiveWithRequest == ~(deactivated /\ request = "sent")
NoPoppedDeletedQueue == ~(~queueLive /\ request = "popped")
NoCommit == ~(request = "committed")
NoRestartWithSecond == ~(restarted /\ secondReserved)
NoTakeover == ~restarted
NoCommitAfterReactivation == ~(active /\ deactivated /\ request = "committed")
====
