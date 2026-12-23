---------------------------- MODULE TraceLifecycle ----------------------------
(***************************************************************************)
(* Trace validation of Lifecycle (docs/conformance.md, layer 3).           *)
(*                                                                         *)
(* A trace is the list of the committed writes of one ClusterQueue in a    *)
(* Kueue envtest run, in resourceVersion order. hack/tools/trace reads the *)
(* API server audit log, maps the Workloads to w1, w2, ..., and gives the  *)
(* state of the Lifecycle variables after each write (TraceLog in the      *)
(* module TraceData, which it makes for each trace).                       *)
(*                                                                         *)
(* All variables of Lifecycle are fields of API objects, so each state of  *)
(* the trace is complete: TLC does not search for hidden values. The check *)
(* is: the start state is a state of Init, and each write is one step of   *)
(* Next, or a write that changes no variable (a stutter, for example a     *)
(* write of a field that the model does not track).                        *)
(*                                                                         *)
(* How TLC reports a result:                                               *)
(*   - No error: the trace is a behavior of Lifecycle.                     *)
(*   - Deadlock: no step of Lifecycle explains the write after             *)
(*     TraceLog[line]. hack/tools/trace prints the write and the changed   *)
(*     variables.                                                          *)
(*   - An invariant or a property fails: the trace breaks a rule. TLC      *)
(*     checks the rules of Lifecycle also here, because a trace can have   *)
(*     more Workloads and a larger quota than the MC configurations.       *)
(*                                                                         *)
(* This module is not an MC<Spec> module, and TraceLifecycle.cfg does not  *)
(* match MC*.cfg: "make check" does not run it, because TraceData exists   *)
(* only after a test run. "make trace" runs it.                            *)
(***************************************************************************)
EXTENDS Lifecycle, TraceData

\* The trace has no elastic Job (hack/tools/trace skips its traces).
TraceElasticSlices == <<>>

VARIABLE line \* The index in TraceLog of the current state.

\* The variables of Lifecycle take the values of TraceLog[i]. created and
\* replFor have one value: there is no elastic Job.
IsLine(i) ==
    /\ count       = TraceLog[i].count
    /\ active      = TraceLog[i].active
    /\ reserved    = TraceLog[i].reserved
    /\ admission   = TraceLog[i].admission
    /\ admitted    = TraceLog[i].admitted
    /\ evicted     = TraceLog[i].evicted
    /\ finished    = TraceLog[i].finished
    /\ deleting    = TraceLog[i].deleting
    /\ created     = [w \in Workloads |-> TRUE]
    /\ replFor     = [w \in Workloads |-> NoSlice]
    /\ suspended   = TraceLog[i].suspended
    /\ running     = TraceLog[i].running
    /\ jobDone     = TraceLog[i].jobDone
    /\ parallelism = TraceLog[i].parallelism

TraceInit == line = 1 /\ IsLine(1)

\* The next write is one step of Lifecycle, or it changes no variable.
TraceNext ==
    /\ line < Len(TraceLog)
    /\ line' = line + 1
    /\ IsLine(line)'
    /\ [Next]_vars

\* The end of the trace stutters, so that TLC reports a deadlock only for
\* a write that no step explains.
TraceEnd == line = Len(TraceLog) /\ UNCHANGED <<vars, line>>

TraceSpec == TraceInit /\ [][TraceNext \/ TraceEnd]_<<vars, line>>

\* The start state is a state of Lifecycle!Init. An invariant, not a part
\* of TraceInit, so that TLC names the problem.
StartIsInit == line = 1 => Init

=============================================================================
