---- MODULE MCSchedulerQuota ----
EXTENDS SchedulerQuota

InQueueLaterFits == <<1, 2>>
ReclaimLaterFits == <<1>>

CountEarlierVictim == FALSE

\* The control must process every entry and keep a real reservation.
NoVerifiedCycle == ~(preempting /\ nextEntry > Len(LaterFits) /\ chargedFits > 0)

====
