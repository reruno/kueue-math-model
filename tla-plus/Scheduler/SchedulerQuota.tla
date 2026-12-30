---- MODULE SchedulerQuota ----
EXTENDS Naturals, Sequences

\* S1 covers one Cohort, one resource, and a single scheduling cycle.
\* A victim still holds quota after Kueue issues preemption. The scheduling
\* snapshot books a preemptor even though the preemptor waits for quota.

CONSTANTS CohortQuota, VictimQuota, EarlierFit, BookedPreemption,
          LaterFits, PreemptFirst

VARIABLES
    \* Which of the chosen entries the scheduler has processed.
    \* @writes: none: Represent the order of the scheduling cycle.
    phase, nextEntry,
    \* An earlier preemption is in flight.
    \* @writes: api kueue.x-k8s.io/Workload
    preempting,
    \* Quota charged to Fit entries in this cycle.
    \* @writes: call pkg/scheduler.Scheduler.assumeWorkload
    chargedFits,
    \* Quota booked for the preemptor in the scheduling snapshot.
    \* @writes: none: Represent the scheduling cycle snapshot.
    booked

vars == <<phase, nextEntry, preempting, chargedFits, booked>>

Init ==
    /\ phase = IF PreemptFirst THEN "preempt" ELSE "early-fit"
    /\ nextEntry = 1
    /\ preempting = FALSE
    /\ chargedFits = 0
    /\ booked = 0

\* @code: pkg/scheduler.Scheduler.assumeWorkload
AdmitEarlierFit ==
    /\ phase = "early-fit"
    /\ VictimQuota + chargedFits + EarlierFit <= CohortQuota
    /\ chargedFits' = chargedFits + EarlierFit
    /\ phase' = "preempt"
    /\ UNCHANGED <<nextEntry, preempting, booked>>

\* These bounds select an eligible target from the same ClusterQueue, or
\* a borrower for a reclaim. Neither case releases its live reservation.
\* @code: pkg/scheduler.Scheduler.issuePreemptions
\* @code: pkg/scheduler.bookUsage
IssueEarlierPreemption ==
    /\ phase = "preempt"
    /\ chargedFits + BookedPreemption <= CohortQuota
    /\ preempting' = TRUE
    /\ booked' = BookedPreemption
    /\ phase' = "later-fit"
    /\ UNCHANGED <<nextEntry, chargedFits>>

\* The local entry has no targets. The pinned fit check also simulates
\* the removal of targets from earlier entries.
\* @code: pkg/scheduler.fits
\* @code: pkg/scheduler.simulatePreemptions
HideEarlierVictim == preempting

FitsLater(demand) ==
    chargedFits + booked + demand + (IF HideEarlierVictim THEN 0 ELSE VictimQuota)
        <= CohortQuota

\* @code: pkg/scheduler.Scheduler.assumeWorkload
\* @code: pkg/scheduler.skipOverlappingOrNoLongerFits
ProcessLaterFit ==
    /\ phase = "later-fit"
    /\ nextEntry <= Len(LaterFits)
    /\ LET demand == LaterFits[nextEntry] IN
       chargedFits' = IF FitsLater(demand) THEN chargedFits + demand ELSE chargedFits
    /\ nextEntry' = nextEntry + 1
    /\ UNCHANGED <<phase, preempting, booked>>

\* @env: model: Stop after all entries in the cycle have been processed.
Finish == phase = "later-fit" /\ nextEntry > Len(LaterFits) /\ UNCHANGED vars

Next == AdmitEarlierFit \/ IssueEarlierPreemption \/ ProcessLaterFit \/ Finish

\* Origin: the full model's S1 Cohort quota safety property.
CohortQuotaSafety == chargedFits + VictimQuota <= CohortQuota

====
