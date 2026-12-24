------------------------------- MODULE MCTAS -------------------------------
(***************************************************************************)
(* Model checking for TAS. This module holds only what TLC needs.          *)
(*                                                                         *)
(* - The topologies: the node names, the racks and the blocks.             *)
(* - Contract overrides: they turn off an open finding, so that a correct  *)
(*   configuration checks all other orders of events. Each one changes     *)
(*   only the case of its finding.                                         *)
(* - Broken variants, witnesses, the liveness properties with their        *)
(*   fairness, IndInit and the symmetry.                                   *)
(* - Each broken, witness and finding configuration starts with a line     *)
(*   "\* expect: <Property>": the property that must fail.                 *)
(***************************************************************************)
EXTENDS TAS, TLC

-----------------------------------------------------------------------------
(* Bounds *)

\* No elastic Job. A .cfg file has no tuples.
NoElasticSlices == <<>>

\* The node sets. The racks alternate: n1 and n3 are in r1, n2 and n4 are
\* in r2. So Nodes1 has one node, Nodes2 has one node in each rack, Nodes3 has two nodes in r1
\* and one node in r2, and Nodes4 has two nodes in each rack.
Nodes1 == {"n1"}
Nodes2 == {"n1", "n2"}
Nodes3 == {"n1", "n2", "n3"}
Nodes4 == {"n1", "n2", "n3", "n4"}

MCRackOf(n) == IF n \in {"n1", "n3"} THEN "r1" ELSE "r2"

\* One block holds both racks.
OneBlock(n) == "b1"

\* Each rack is in its own block.
BlockPerRack(n) == IF MCRackOf(n) = "r1" THEN "b1" ELSE "b2"

-----------------------------------------------------------------------------
(* Contract overrides *)

\* Open finding T1 off: the release of the reservation without an
\* eviction also resets status.unhealthyNodes, as the eviction does.
UnreserveClearsNodes(w) == NoNode

\* Open finding T2 off: the second pass replaces the node only when no Pod
\* of w is pending or running on it. Then no Pod can bind to the node after
\* the assignment leaves it.
ReplaceAfterLatePodsFail(w) ==
    pend[w][unhealthy[w]] + run[w][unhealthy[w]] = 0

\* Open finding T3 off: a reservation covers the bound Pods of its Workload
\* on a node only up to its count there. The TAS cache charges the other
\* bound Pods as residual Pods.
CoveredResidualOverCount(w, n) == Max(0, Bound(w, n) - assign[w][n])

-----------------------------------------------------------------------------
(* Broken variants: each one breaks one guard (one property must fail)    *)

\* AssignmentShape: the scheduler ignores the required level.
BrokenOneDomain(k, l) == Fitting(k)

\* NodeCapacitySafety: the TAS cache does not charge the residual Pods
\* (TASResidualPodAccounting off). The bound Pods of a released Workload
\* still use their Pod slots.
BrokenFitsNodes(A) ==
    \A n \in NodesOf(A) : ready[n] /\ TASUsage(n) + A[n] <= NodeCap

\* PodsWithinAssignment: the ungater sends a Pod to any node.
BrokenUngateSlot(w, n) == TRUE

\* SpreadingKept: the scheduler ignores the spreading rule.
BrokenSpreadAllowed(w, S) == S

\* NodeFailureResolves: the scheduler never runs the second pass.
BrokenNeedsSecondPass(w) == FALSE

\* IndInv: LocalOK without the first lemma of PodLemma.
NoLocalStopLemma(r) == TRUE

\* IndInv: without the first lemma of PodLemma (a stopped Job has no
\* gated or pending Pods), IndInv is not inductive.
BrokenPodLemma(w) ==
    /\ Live(w) <= parallelism[w]
    /\ ~reserved[w] => pend[w] = Zero /\ gated[w] = 0
    /\ jobDone[w] => run[w] = Zero
    /\ ~Contract!Charged(w) => run[w] = Zero
    /\ \A n \in Nodes : pend[w][n] + run[w][n] <= assign[w][n]

-----------------------------------------------------------------------------
(* Witnesses: each one must fail, to show that TLC reaches the scenario   *)

\* A replacement Pod of w runs: all running Pods of w are on Ready nodes,
\* and w still has a terminating Pod on a NotReady node.
NoReplacementRuns ==
    ~\E w \in Workloads :
        /\ RunCount[w] = count[w]
        /\ \A n \in Nodes : run[w][n] > 0 => ready[n]
        /\ \E n \in Nodes : ~ready[n] /\ term[w][n] > 0

\* The TAS cache charges a residual Pod.
NoResidualUsage == \A n \in Nodes : ResidualUsage(n) = 0

\* The spreading rule bans a domain for a pending Workload.
NoSpreadBan ==
    ~\E w \in Workloads : \E n \in Nodes :
        Contract!Pending(w) /\ BannedAt(w, n)

-----------------------------------------------------------------------------
(* Liveness properties with their fairness                                 *)

\* The Kueue steps that end an unhealthy node entry: the second pass, the
\* node controller (also the step that fails the pending Pods, which the
\* override of T2 waits for), and the steps that lead to the second pass
\* (Admitted, or the eviction of an inactive Workload). A user can deactivate and
\* reactivate w again and again, so the steps that need an active or an
\* inactive Workload have strong fairness: the Workload reconciler handles
\* each change of spec.active.
ResolveFairness(w) ==
    /\ WF_vars(SecondPass(w))
    /\ WF_vars(ClearUnhealthy(w))
    /\ WF_vars(\E n \in Nodes : FailLatePod(w, n))
    /\ SF_vars(AdmitAfterChecks(w))
    /\ SF_vars(EvictInactive(w))

NodeFailureResolvesIfFair ==
    \A w \in Workloads : ResolveFairness(w) => NodeFailureResolvesFor(w)

-----------------------------------------------------------------------------
(* Inductive start states                                                  *)

\* The facts of one Workload, as a record.
LocalType ==
    [count : 1..MaxCount, active : BOOLEAN, reserved : BOOLEAN,
     admission : 0..MaxCount, admitted : BOOLEAN, evicted : BOOLEAN,
     finished : BOOLEAN, assign : [Nodes -> 0..MaxCount],
     unhealthy : Nodes \cup {NoNode}, suspended : BOOLEAN, jobDone : BOOLEAN,
     gated : 0..MaxCount, pend : [Nodes -> 0..MaxCount],
     run : [Nodes -> 0..NodeCap], term : [Nodes -> 0..NodeCap]]

\* The first lemma of PodLemma, for one record.
LocalStopLemma(r) == r.suspended \/ r.jobDone => r.gated = 0 /\ r.pend = Zero

\* The conjuncts of IndInv about one Workload. IndInit filters the full
\* state with IndInv again, so this filter only needs to be weaker than
\* IndInv.
LocalOK(r) ==
    LET running == Total(r.run)
        charged == r.reserved /\ ~r.finished
        live    == r.gated + Total(r.pend) + running
    IN  /\ r.admitted => r.reserved
        /\ r.reserved <=> r.admission # 0
        /\ r.reserved => r.admission = r.count
        /\ ~r.admitted /\ ~r.finished =>
               running = 0 /\ r.suspended /\ ~r.jobDone
        /\ r.jobDone => running = 0
        /\ r.suspended /\ running > 0 => r.evicted
        /\ running > 0 => charged /\ running <= r.admission
        /\ ~r.suspended /\ ~r.jobDone => charged /\ (r.admitted \/ r.evicted)
        /\ r.reserved => Total(r.assign) = r.admission
        /\ r.reserved /\ Required => InOneDomain(r.assign, ReqLevel)
        /\ ~r.reserved => r.assign = Zero
        /\ \A n \in Nodes : r.pend[n] + r.run[n] <= r.assign[n]
        /\ r.unhealthy # NoNode /\ ~r.finished => r.reserved
        /\ r.unhealthy # NoNode => r.assign[r.unhealthy] > 0 \/ r.finished
        /\ LocalStopLemma(r)
        /\ live <= r.count
        /\ ~r.reserved => r.pend = Zero /\ r.gated = 0
        /\ ~charged => r.run = Zero
        /\ r.unhealthy # NoNode => ~r.evicted
        /\ ~AdmissionChecks /\ r.reserved => r.admitted

\* The records of one Workload that satisfy LocalOK. The dummy argument
\* stops TLC from computing the set at the start of each run (see
\* MCControllers).
LocalStates(unused) == {r \in LocalType : LocalOK(r)}

\* Sets the variables from f, a function from Workloads to records, and
\* from the node facts.
AssignLocal(f) ==
    /\ count       = [w \in Workloads |-> f[w].count]
    /\ active      = [w \in Workloads |-> f[w].active]
    /\ reserved    = [w \in Workloads |-> f[w].reserved]
    /\ admission   = [w \in Workloads |-> f[w].admission]
    /\ admitted    = [w \in Workloads |-> f[w].admitted]
    /\ evicted     = [w \in Workloads |-> f[w].evicted]
    /\ finished    = [w \in Workloads |-> f[w].finished]
    /\ deleting    = [w \in Workloads |-> FALSE]
    /\ created     = [w \in Workloads |-> TRUE]
    /\ replFor     = [w \in Workloads |-> Contract!NoSlice]
    /\ assign      = [w \in Workloads |-> f[w].assign]
    /\ unhealthy   = [w \in Workloads |-> f[w].unhealthy]
    /\ suspended   = [w \in Workloads |-> f[w].suspended]
    /\ jobDone     = [w \in Workloads |-> f[w].jobDone]
    /\ parallelism = [w \in Workloads |-> f[w].count]
    /\ gated       = [w \in Workloads |-> f[w].gated]
    /\ pend        = [w \in Workloads |-> f[w].pend]
    /\ run         = [w \in Workloads |-> f[w].run]
    /\ term        = [w \in Workloads |-> f[w].term]
    /\ ready       \in [Nodes -> BOOLEAN]
    /\ fails       \in 0..FailBudget
    /\ IndInv

\* Picks a record (LocalStates) for each Workload in S, one at a time, so
\* that TLC does not build the set of all functions (see MCControllers).
RECURSIVE PickLocal(_, _, _)
PickLocal(S, f, states) ==
    IF S = {} THEN AssignLocal(f)
    ELSE LET w == CHOOSE x \in S : TRUE
         IN  \E r \in states : PickLocal(S \ {w}, f @@ (w :> r), states)

\* All states that satisfy IndInv.
IndInit == PickLocal(Workloads, [x \in {} |-> 0], LocalStates(0))

\* The Workloads are symmetric: each one has its own Job, and no step
\* depends on the name of a Workload. Only the configurations without a
\* liveness property use it.
Symmetry == Permutations(Workloads)

=============================================================================
