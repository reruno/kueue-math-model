---- MODULE PreemptionPolicy ----
EXTENDS Naturals

\* P1 and P2 each have three Workloads and one Cohort. Each pair exceeds
\* the Cohort quota. A current reservation must drain before a new one
\* can fit. A blocked or evicted Workload can wait for a queue update.

CONSTANTS Demand, Priority, Queue, Nominal, InitialOwner, FairSharing,
          InitialShareStrategy, ReclaimAny

VARIABLES
    \* The reservation and preemption status in the cache.
    \* @writes: api kueue.x-k8s.io/Workload
    owner, draining,
    \* Workloads which the queue can reconsider after a release.
    \* @writes: call pkg/cache/queue.workqueueRequeuer.reconcile
    queued, retryReady

vars == <<owner, draining, queued, retryReady>>
Workloads == DOMAIN Demand
None == "none"

Init ==
    /\ owner = InitialOwner
    /\ draining = FALSE
    /\ queued = Workloads \ {owner}
    /\ retryReady = {}

Borrowed(w) ==
    LET q == Queue[w] IN
    IF Demand[w] > Nominal[q] THEN Demand[w] - Nominal[q] ELSE 0

\* No other Workload remains in a target ClusterQueue in these bounds,
\* so its final share is zero. The weight and lending denominator match.
\* @code: pkg/scheduler/preemption/fairsharing.LessThanOrEqualToFinalShare
\* @code: pkg/scheduler/preemption/fairsharing.LessThanInitialShare
FairTarget(w, target) ==
    /\ Borrowed(target) > 0
    /\ \/ Borrowed(w) = 0
       \/ InitialShareStrategy /\ Borrowed(w) < Borrowed(target)

\* BorrowWithinCohort is Never. A cross-queue reclaim must fit in the
\* nominal quota of its own ClusterQueue, and the target must borrow.
\* @code: pkg/scheduler/preemption/classical.candidateIterator.candidateIsValid
\* @code: pkg/scheduler/preemption/policy.SatisfiesPreemptionPolicy
ClassicalTarget(w, target) ==
    /\ Borrowed(w) = 0
    /\ Borrowed(target) > 0
    /\ (ReclaimAny \/ Priority[w] > Priority[target])

CanPreempt(w) ==
    IF owner = None THEN FALSE
    ELSE IF Queue[w] = Queue[owner] THEN Priority[w] > Priority[owner]
    ELSE IF FairSharing THEN FairTarget(w, owner) ELSE ClassicalTarget(w, owner)

Better(w, v) ==
    IF Queue[w] = Queue[v] THEN Priority[w] > Priority[v]
    ELSE IF (Borrowed(w) = 0) # (Borrowed(v) = 0) THEN Borrowed(w) = 0
    ELSE IF FairSharing /\ Borrowed(w) # Borrowed(v) THEN Borrowed(w) < Borrowed(v)
    ELSE Priority[w] > Priority[v]

\* BestEffortFIFO can remove an infeasible head before its next candidate.
\* @code: pkg/scheduler.Scheduler.requeueAndUpdate
Reject(w) ==
    /\ owner # None
    /\ ~draining
    /\ w \in queued
    /\ ~CanPreempt(w)
    /\ queued' = queued \ {w}
    /\ UNCHANGED <<owner, draining, retryReady>>

Feasible == {w \in queued : owner = None \/ CanPreempt(w)}
Head(w) == w \in Feasible /\ ~\E v \in Feasible : Better(v, w)

\* @code: pkg/scheduler.Scheduler.issuePreemptions
Evict(w) ==
    /\ owner # None
    /\ ~draining
    /\ Head(w)
    /\ draining' = TRUE
    /\ UNCHANGED <<owner, queued, retryReady>>

IssuePreemption == \E w \in Workloads : Evict(w)

\* The victim drains. The release makes rejected Workloads eligible for
\* a queue update. The update can arrive after the next scheduling cycle.
\* @code: pkg/controller/core.WorkloadReconciler.handleUpdate
Release ==
    /\ draining
    /\ owner' = None
    /\ draining' = FALSE
    /\ retryReady' = Workloads \ queued
    /\ UNCHANGED queued

\* @code: pkg/cache/queue.workqueueRequeuer.reconcile
Retry(w) ==
    /\ w \in retryReady
    /\ queued' = queued \cup {w}
    /\ retryReady' = retryReady \ {w}
    /\ UNCHANGED <<owner, draining>>

\* @code: pkg/scheduler.Scheduler.assumeWorkload
Reserve(w) ==
    /\ owner = None
    /\ Head(w)
    /\ owner' = w
    /\ queued' = queued \ {w}
    /\ UNCHANGED <<draining, retryReady>>

NextChange ==
    \/ IssuePreemption
    \/ Release
    \/ \E w \in Workloads : Reject(w) \/ Retry(w) \/ Reserve(w)

\* @env: model: Stop when no remaining Workload can progress.
Quiescent == ~ENABLED NextChange /\ UNCHANGED vars

Next == NextChange \/ Quiescent
Spec == Init /\ [][Next]_vars

\* Origin: the full model's P1 and P2 preemption progress property.
PreemptionsStop == <>[][~IssuePreemption]_vars

====
