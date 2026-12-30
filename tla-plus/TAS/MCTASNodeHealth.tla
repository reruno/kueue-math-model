---- MODULE MCTASNodeHealth ----
EXTENDS TASNodeHealth

ClearUnhealthyOnRelease == FALSE

\* Require a real mark before the witness releases quota.
HasMark == unhealthy
NoRelease == reserved

====
