----------------------------- MODULE MCLifecycle -----------------------------
(***************************************************************************)
(* Model checking for Lifecycle. This module holds only what TLC needs.    *)
(*                                                                         *)
(* - Broken variants: a MCLifecycle.broken-<name>.cfg replaces one         *)
(*   operator of Lifecycle with a variant (Op <- BrokenOp). TLC must find  *)
(*   a violation. This shows that the property can fail.                   *)
(* - Witnesses: a MCLifecycle.witness-<name>.cfg checks an invariant that  *)
(*   says "this scenario never happens". TLC must find a violation. The    *)
(*   trace shows that the model reaches the scenario.                      *)
(* - IndInit: the start states of the inductive check.                     *)
(***************************************************************************)
EXTENDS Lifecycle

-----------------------------------------------------------------------------
(* Broken variants *)

\* The scheduler skips the quota check.
\* MCLifecycle.broken-quota.cfg: QuotaSafety must fail.
FitsIgnoreQuota(w) == TRUE

\* The job reconciler releases the quota while Pods still run.
\* MCLifecycle.broken-release-before-drain.cfg: CapacitySafety must fail,
\* although QuotaSafety holds.
CanReleaseWithoutDrain(w) == TRUE

\* The job reconciler starts the Job when the quota is reserved, before the
\* AdmissionChecks are Ready.
\* MCLifecycle.broken-start-before-checks.cfg: RunOnlyWhenAdmitted must fail.
CanStartWhenReserved(w) == reserved[w] /\ ~evicted[w]

\* The scheduler also considers inactive Workloads (issue #6711).
\* MCLifecycle.broken-reserve-inactive.cfg: InactiveNeverReserved must fail.
SchedulableEvenIfInactive(w) == TRUE

\* IndInv without the lemma "reserved => admission = count". It is true in
\* every reachable state, but it is not inductive: a reserved Workload with
\* an admission below its count can start more Pods than admitted.
\* MCLifecycle.broken-inductive-lemma.cfg: the inductive check must fail.
\* This shows that the inductive check is not vacuous and the lemma matters.
IndInvWithoutAdmissionLemma ==
    /\ TypeOK
    /\ QuotaSafety
    /\ RunOnlyWithinAdmission
    /\ RunOnlyWhenAdmitted
    /\ ConditionsConsistent
    /\ \A w \in Workloads :
        /\ Pending(w) => /\ running[w] = 0
                         /\ suspended[w] \/ jobDone[w]
                         /\ jobDone[w] => deleting[w]
        /\ jobDone[w] => running[w] = 0
        /\ suspended[w] /\ running[w] > 0 => evicted[w] \/ deleting[w]

\* IndInv without the lemma "a suspended Job with running Pods belongs to
\* an evicted Workload". It is true in every reachable state, but it is
\* not inductive: FailToStart can finish a Workload whose suspended Job
\* still has running Pods.
\* MCLifecycle.broken-inductive-stopping-lemma.cfg: the inductive check
\* must fail.
IndInvWithoutStoppingLemma ==
    /\ TypeOK
    /\ QuotaSafety
    /\ RunOnlyWithinAdmission
    /\ RunOnlyWhenAdmitted
    /\ ConditionsConsistent
    /\ \A w \in Workloads :
        /\ reserved[w] => admission[w] = count[w]
        /\ Pending(w) => /\ running[w] = 0
                         /\ suspended[w] \/ jobDone[w]
                         /\ jobDone[w] => deleting[w]
        /\ jobDone[w] => running[w] = 0

\* IndInv without the lemma "a done Job has no running Pods". It is true in
\* every reachable state, but it is not inductive: MarkFinished can finish
\* a Workload whose done Job still has running Pods.
\* MCLifecycle.broken-inductive-jobdone-lemma.cfg: the inductive check
\* must fail.
IndInvWithoutJobDoneLemma ==
    /\ TypeOK
    /\ QuotaSafety
    /\ RunOnlyWithinAdmission
    /\ RunOnlyWhenAdmitted
    /\ ConditionsConsistent
    /\ \A w \in Workloads :
        /\ reserved[w] => admission[w] = count[w]
        /\ Pending(w) => /\ running[w] = 0
                         /\ suspended[w] \/ jobDone[w]
                         /\ jobDone[w] => deleting[w]
        /\ suspended[w] /\ running[w] > 0 => evicted[w] \/ deleting[w]

\* The cache keeps a finished Workload, so its quota is never free.
\* MCLifecycle.broken-finished-keeps-quota.cfg: JobCompletionFreesQuota
\* must fail.
ChargedEvenIfFinished(w) == reserved[w]

\* The job reconciler never removes the finalizer of a deleted Workload with
\* a reservation, so the deletion never completes.
\* MCLifecycle.broken-deletion-keeps-quota.cfg: DeletionFreesQuota must
\* fail.
CanRemoveNever(w) == FALSE

\* The Workload reconciler admits a Workload after its checks, also when
\* the Workload is inactive.
\* MCLifecycle.broken-admit-inactive.cfg: InactiveNeverAdmitted must fail.
CanAdmitEvenIfInactive(w) == TRUE

\* The job reconciler does not examine a done Job first. It releases the
\* quota of an evicted Workload whose suspended Job is done, so the
\* Workload goes back to the queue with a done Job.
\* MCLifecycle.broken-job-done-ignored.cfg: IndInv must fail (the lemma
\* "Pending => ~jobDone"). This shows that the lemma needs JobNotDone.
JobNotDoneIgnored(w) == TRUE

-----------------------------------------------------------------------------
(* Witnesses: each invariant is FALSE in a scenario that must be reachable *)

\* A Workload waits because the free quota is too small.
NoWorkloadWaitsForQuota ==
    ~\E w \in Workloads : Pending(w) /\ Schedulable(w) /\ ~Fits(w)

\* An evicted Workload keeps its quota while its Pods still run.
NoDrainAfterEviction ==
    ~\E w \in Workloads : evicted[w] /\ Charged(w) /\ running[w] > 0

\* A Workload has a reservation and waits for its AdmissionChecks.
NoWaitForChecks ==
    ~\E w \in Workloads : reserved[w] /\ ~admitted[w] /\ ~evicted[w] /\ ~finished[w]

\* An evicted Workload released its quota and is back in the queue, so the
\* scheduler can reserve quota for it again.
NoRequeueAfterEviction ==
    ~\E w \in Workloads : evicted[w] /\ Pending(w) /\ Schedulable(w)

\* All Workloads finish.
NotAllFinished == ~Done

\* The Job controller completes a Job that Kueue suspended.
NoSuspendedJobCompletes == ~\E w \in Workloads : suspended[w] /\ jobDone[w]

\* The Job of an admitted Workload cannot start, and the job reconciler
\* sets Finished without a done Job.
NoFinishedWithoutJobDone == ~\E w \in Workloads : finished[w] /\ ~jobDone[w]

\* A deleted Workload keeps its quota while the Pods of its stopped Job
\* still run.
NoDrainAfterDeletion ==
    ~\E w \in Workloads : deleting[w] /\ Charged(w) /\ suspended[w] /\ running[w] > 0

-----------------------------------------------------------------------------
(* Inductive check *)

\* All states that satisfy TypeOK and IndInv. TLC enumerates TypeOK first.
IndInit == TypeOK /\ IndInv

=============================================================================
