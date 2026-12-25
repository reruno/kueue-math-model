----------------------------- MODULE MCPodGroup -----------------------------
(***************************************************************************)
(* Model checking for PodGroup. This module holds only what TLC needs.     *)
(*                                                                         *)
(* - Contract overrides: they turn off an open finding, so that a correct  *)
(*   configuration checks all other orders of events.                      *)
(* - Broken variants, witnesses, IndInit and the symmetry.                 *)
(* - Each broken, witness and finding configuration starts with a line     *)
(*   "\* expect: <Property>": the property that must fail.                 *)
(***************************************************************************)
EXTENDS PodGroup, TLC, Sequences

-----------------------------------------------------------------------------
(* Bounds *)

\* No elastic Job. A .cfg file has no tuples.
NoElasticSlices == <<>>

-----------------------------------------------------------------------------
(* Contract overrides *)

\* Open finding PG1 off: the job reconciler removes the finalizer of a
\* deleted Workload only when no Pod of the group runs.
NoRunningPods(g) == ~IsActive(g)

-----------------------------------------------------------------------------
(* Broken variants: each one breaks one guard (one property must fail)    *)

\* UngatedWithinCount: Run ungates every gated Pod, also an excess Pod.
BrokenKept(g, s, A) == TRUE

\* UngateOnlyWhenAdmitted: Run does not wait for the admission.
BrokenCanUngate(g) == exists[g] /\ ~finished[g] /\ ~deleting[g]

\* FinalizersReleasedFor: finalizeJob does not remove the finalizers.
BrokenFinalizesFinished(g) == FALSE

\* DeletedSingleNotRequeued: the queue takes back a parked Workload.
BrokenInQueue(g) == TRUE

\* StoppedSingleFinishes: finalizeWorkloads does not finish the Workload
\* of a gone single Pod.
BrokenCanFinishOrphan(g) == FALSE

\* WorkloadCreatedFor: the job reconciler never creates the Workload.
BrokenHasAllPods(g) == FALSE

\* IndInv: PodLemma without its first lemma (an ungated Pod that does not
\* end belongs to a started group).
BrokenPodLemma(g) ==
    /\ ~IsSingle(g) /\ Num(g, {"G0", "P0", "R0", "Rx", "S0"}) > 0 =>
           finished[g] \/ deleting[g]
    /\ GroupFinished(g) => groupDone[g]
    /\ groupDone[g] /\ ~finished[g] /\ ~deleting[g] => GroupFinished(g)
    /\ groupDone[g] => Num(g, {"P", "P0"}) = 0
    /\ pods[g]["P0"] = 0 /\ pods[g]["R0"] = 0

-----------------------------------------------------------------------------
(* Witnesses: each one must fail, to show that TLC reaches the scenario   *)

\* A new Pod runs for a Failed Pod of the group.
NoReplacementRuns ==
    \A g \in Workloads : Num(g, Failed) + Num(g, Running) <= count[g]

\* The group has more active Pods than its total count: Kueue must delete
\* the excess Pods.
NoExcessPods == \A g \in Workloads : Num(g, Active) <= count[g]

\* The Workload is admitted again while the deleted Pods of an earlier
\* admission still have the finalizer.
NoAdmittedWithDeletedPods ==
    ~\E g \in Workloads :
        /\ admitted[g] /\ ~evicted[g]
        /\ Num(g, {"Sd", "Fd"}) > 0
        /\ Num(g, {"P", "R"}) > 0

\* The API server removes a deleted Workload.
NoWorkloadRemoved == ~\E g \in Workloads : deleting[g] /\ ~exists[g]

\* Kueue removes the finalizers of a finished group with Succeeded Pods.
NoFinalizedFinish ==
    ~\E g \in Workloads : finished[g] /\ NoFinalizer(g) /\ Num(g, Succeeded) > 0

\* Kueue finishes the Workload of a single Pod that is gone: Kueue deleted
\* the Pod for an eviction (FinishOrphan).
NoOrphanFinish == ~\E g \in Singles : finished[g] /\ ~groupDone[g]

\* Kueue finishes the Workload of a single Pod that failed.
NoFailedSingleFinish == ~\E g \in Singles : finished[g] /\ Num(g, Failed) > 0

-----------------------------------------------------------------------------
(* Inductive start states                                                  *)

\* The Pod states in a fixed order.
StateSeq == <<"G", "G0", "Gd", "P", "P0", "Pd", "R", "R0", "Rd", "Rx",
              "S", "S0", "Sd", "F", "F0", "Fd">>

\* The bags of the states StateSeq[i..16] with at most n Pods. The
\* argument i is the first index.
RECURSIVE BagsFrom(_, _)
BagsFrom(i, n) ==
    IF i > Len(StateSeq) THEN {[s \in {} |-> 0]}
    ELSE UNION {{(StateSeq[i] :> k) @@ b : b \in BagsFrom(i + 1, n - k)} :
                k \in 0..n}

\* All bags of at most PodBudget Pods. The dummy argument stops TLC from
\* computing the set at the start of each run (see MCControllers).
AllBags(unused) == BagsFrom(1, PodBudget)

\* All states that satisfy IndInv. The cheap lemmas come first, so that
\* TLC drops a part of a state early.
IndInit ==
    /\ count     \in Counts
    /\ exists    \in [Workloads -> BOOLEAN]
    /\ deleting  \in [Workloads -> IF WorkloadDeletion THEN BOOLEAN ELSE {FALSE}]
    /\ started   \in [Workloads -> BOOLEAN]
    /\ groupDone \in [Workloads -> BOOLEAN]
    /\ finished  \in [Workloads -> BOOLEAN]
    /\ pods      \in [Workloads -> AllBags(0)]
    /\ UngatedWithinCount
    /\ \A g \in Workloads : PodLemma(g)
    /\ parked    \in [Workloads -> BOOLEAN]
    /\ stopping  \in [Workloads -> BOOLEAN]
    /\ made      \in [Workloads -> 0..PodBudget]
    /\ active    \in [Workloads -> BOOLEAN]
    /\ reserved  \in [Workloads -> BOOLEAN]
    /\ admission \in [Workloads -> 0..MaxCount]
    /\ admitted  \in [Workloads -> BOOLEAN]
    /\ evicted   \in [Workloads -> BOOLEAN]
    /\ created   = [g \in Workloads |-> TRUE]
    /\ replFor   = [g \in Workloads |-> Contract!NoSlice]
    /\ IndInv

\* The groups are symmetric, and the single Pods are symmetric: no step
\* depends on the name of a group or of a single Pod. Only the
\* configurations without a liveness property use it.
Symmetry == Permutations(Workloads \ Singles) \cup Permutations(Singles)

=============================================================================
