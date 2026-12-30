---- MODULE MCWorkloadLifecycle ----
EXTENDS WorkloadLifecycle

IgnoreCheck == TRUE
IgnoreActivePod == TRUE
NoRunningPodAfterEviction == ~(phase = "evicted" /\ running)
====
