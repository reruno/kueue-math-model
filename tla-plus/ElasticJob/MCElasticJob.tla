---------------------------- MODULE MCElasticJob ----------------------------
(***************************************************************************)
(* Model checking for ElasticJob. This module holds only what TLC needs,   *)
(* as MCControllers. It extends MCControllers, so the configurations can   *)
(* use the contract overrides of Controllers.                              *)
(***************************************************************************)
EXTENDS ElasticJob, MCControllers, TLC

-----------------------------------------------------------------------------
(* Bounds *)

\* Two slots of the elastic Job. The configurations name the Workloads with
\* strings, because a .cfg file has no tuples.
TwoSlots == <<"s1", "s2">>

\* State constraint of MCElasticJob.small.cfg: only the runs of at most
\* ShortRunDepth states (TLCGet("level"); an initial state has level 1).
\* TLC checks each of these runs, but no longer run. MCElasticJob.cfg
\* (long) checks all runs with the same bounds. The traces of the finding
\* and witness configurations of ElasticJob have at most 20 states.
ShortRunDepth == 20
ShortRun == TLCGet("level") <= ShortRunDepth

\* State constraint of MCElasticJob.witness-scale-down-replacement.cfg: the
\* runs of ShortRun without an eviction and without a deactivation. The
\* scenario of the witness needs neither. With three Pods, the search to
\* its depth (20 states) took more than 30 minutes without the constraint.
UndisruptedShortRun == ShortRun /\ \A w \in Workloads : ~evicted[w] /\ active[w]

-----------------------------------------------------------------------------
(* Contract overrides *)

\* The ungater reads the current Workloads: it selects the active slot and
\* reads its counts from the current objects (open finding E4 off).
UngaterReadsCurrent(w) == Obj(w)

\* The admission patch applies only to an active slot that is not
\* finished.
PatchAppliesIfActiveNotFinished(w) == active[w] /\ ~finished[w]

\* The NoFit write applies only to a Workload that is not finished.
NoFitWriteAppliesIfNotFinished(w) == ~gone[w] /\ ~finished[w]

\* The goroutine finishes the replaced slot only while the new slot has its
\* reservation and is not evicted.
FinishReplacedIfCharged(w) == reserved[w] /\ ~evicted[w] /\ ~finished[w]

\* The ungater removes the gate only while the Job runs.
UngateWhenJobRuns == ~suspended[EJ]

\* For a done Job, the job reconciler also finishes the listed slots when
\* EnsureWorkloadSlices returns no slot (open finding E6 off). This
\* differs from DoneFinishSlots only for Kind = "create".
DoneFinishesListed ==
    IF Kind = "create" THEN Listed
    ELSE LET s == Sel IN IF s # NoSlice /\ Proceeds THEN {s} ELSE {}

-----------------------------------------------------------------------------
(* Broken variants *)

\* The slice tracker of the cache charges the smaller slot of the Job, not
\* the larger one. MCElasticJob.broken-covers-smaller.cfg: CacheCoversJobs
\* must fail.
CoveredBySmaller(w) ==
    /\ IsSlice(w)
    /\ \E v \in SlicesOf(JobOf(w)) \ {w} :
           /\ cache[v] # "none"
           /\ \/ EntryCharge(v) < EntryCharge(w)
              \/ EntryCharge(v) = EntryCharge(w) /\ SliceIndex(v) > SliceIndex(w)

-----------------------------------------------------------------------------
(* Witnesses: each invariant is FALSE in a scenario that must be reachable *)

\* A new slot is admitted, and the scheduler or the job reconciler finished
\* the slot with a reservation that it replaces: a scale-up.
NoReplacementAdmitted ==
    ~\E w \in Slots :
        /\ replFor[w] # NoSlice /\ admitted[w] /\ ~finished[w]
        /\ reserved[replFor[w]] /\ finished[replFor[w]]

\* A scale-down changed the count of a slot with a reservation in place:
\* the count is lower than the admission, and the extra Pods still run
\* above the charge of the Job (the order of KEP-77, Story 1).
NoScaleDownInPlace ==
    ~\E w \in Slots :
        /\ reserved[w] /\ ~finished[w] /\ count[w] < admission[w]
        /\ running[EJ] > Contract!JobCharge(EJ)

\* A scale-down changed the count of a pending replacement, and Kueue
\* finished the larger slot that it replaces: the extra Pods still run
\* above the admitted count of the new slot (the order of the tests of
\* PR #16771).
NoScaleDownByReplacement ==
    ~\E w \in Slots :
        LET r == replFor[w] IN
        /\ r # NoSlice /\ reserved[w] /\ ~finished[w] /\ finished[r]
        /\ count[w] < admission[r]
        /\ running[EJ] > admission[w]

=============================================================================
