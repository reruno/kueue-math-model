---- MODULE WorkloadDeactivation ----

\* Set spec.active to false on an active Workload.
Deactivate(isActive) ==
    /\ isActive
    /\ isActive' = FALSE

====
