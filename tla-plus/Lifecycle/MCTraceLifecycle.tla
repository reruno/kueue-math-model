-------------------------- MODULE MCTraceLifecycle --------------------------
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
(* Only TLC uses this module, so its name starts with MC. Its              *)
(* configuration TraceLifecycle.cfg does not match MC*.cfg: "make check"   *)
(* does not run it, because TraceData exists only after a test run.        *)
(* "make trace" runs it.                                                   *)
(***************************************************************************)
EXTENDS Lifecycle, TraceData

\* The trace has no elastic Job (hack/tools/trace skips its traces).
TraceElasticSlices == <<>>

VARIABLE line \* The index in TraceLog of the current state.

\* The variables of Lifecycle take the values of TraceLog[i]. created and
\* replFor have one value: there is no elastic Job. checks has one value:
\* the trace check uses the abstract check states (CheckNames = {}).
\* nominalQuota has one value: the traces do not change the quota.
\* reclaimable and succeeded have one value: the trace check uses the
\* default ReclaimablePods = FALSE.
IsLine(i) ==
    /\ count        = TraceLog[i].count
    /\ active       = TraceLog[i].active
    /\ reserved     = TraceLog[i].reserved
    /\ admission    = TraceLog[i].admission
    /\ admitted     = TraceLog[i].admitted
    /\ evicted      = TraceLog[i].evicted
    /\ finished     = TraceLog[i].finished
    /\ deleting     = TraceLog[i].deleting
    /\ created      = [w \in Workloads |-> TRUE]
    /\ replFor      = [w \in Workloads |-> NoSlice]
    /\ checks       = [w \in Workloads |-> PendingChecks]
    /\ suspended    = TraceLog[i].suspended
    /\ running      = TraceLog[i].running
    /\ jobDone      = TraceLog[i].jobDone
    /\ parallelism  = TraceLog[i].parallelism
    /\ reclaimable  = [w \in Workloads |-> 0]
    /\ succeeded    = [j \in Jobs |-> 0]
    /\ nominalQuota = Quota

\* The same for the next state. TLC does not assign the variables in a
\* primed operator application (IsLine(i)'), so the primes are explicit.
IsNextLine(i) ==
    /\ count'       = TraceLog[i].count
    /\ active'      = TraceLog[i].active
    /\ reserved'    = TraceLog[i].reserved
    /\ admission'   = TraceLog[i].admission
    /\ admitted'    = TraceLog[i].admitted
    /\ evicted'     = TraceLog[i].evicted
    /\ finished'    = TraceLog[i].finished
    /\ deleting'    = TraceLog[i].deleting
    /\ created'     = [w \in Workloads |-> TRUE]
    /\ replFor'     = [w \in Workloads |-> NoSlice]
    /\ checks'      = [w \in Workloads |-> PendingChecks]
    /\ suspended'   = TraceLog[i].suspended
    /\ running'     = TraceLog[i].running
    /\ jobDone'     = TraceLog[i].jobDone
    /\ parallelism' = TraceLog[i].parallelism
    /\ reclaimable' = [w \in Workloads |-> 0]
    /\ succeeded'   = [j \in Jobs |-> 0]
    /\ nominalQuota' = Quota

TraceInit == line = 1 /\ IsLine(1)

-----------------------------------------------------------------------------
(* Steps that one write merges                                             *)
(*                                                                         *)
(* The Job controller writes status.active one time for all Pod events of  *)
(* one sync. So one write of the Job status can be several steps of the    *)
(* Job controller in Lifecycle, and no Kueue step comes between them,      *)
(* because Kueue sees only the write. These operators are exactly such     *)
(* sequences of Lifecycle steps: they do not add a behavior to Lifecycle.  *)

\* PodStart(j), k >= 2 times: each step keeps the guard of PodStart,
\* because running only grows to running'[j] <= PodLimit(j).
\* PodStop(j), k >= 2 times: each step from r to r - 1 keeps the guard of
\* PodStop (suspended[j] or r > parallelism[j]), because
\* r > running'[j] >= parallelism[j] if the Job is not suspended.
PodSteps(j) ==
    /\ \A k \in Jobs \ {j} : running'[k] = running[k]
    /\ \/ /\ running'[j] > running[j] + 1
          /\ ~suspended[j] /\ ~jobDone[j]
          /\ running'[j] <= PodLimit(j)
       \/ /\ running'[j] < running[j] - 1
          /\ suspended[j] \/ running'[j] >= parallelism[j]
    /\ UNCHANGED <<wlVars, suspended, jobDone, parallelism, succeeded>>

\* PodSteps(j) or PodStart(j), then JobComplete(j): Pods start, and the Job
\* completes in the same sync. The guard of JobComplete needs a running
\* Pod, so the Job must be able to start a Pod (PodLimit(j) > 0).
PodsThenJobComplete(j) ==
    /\ running[j] = 0 /\ ~jobDone[j]
    /\ ~suspended[j] /\ PodLimit(j) > 0
    /\ jobDone' = [jobDone EXCEPT ![j] = TRUE]
    /\ running' = running
    /\ UNCHANGED <<wlVars, suspended, parallelism, succeeded>>

\* The next write is one step of Lifecycle, a sequence of steps that one
\* write merges, or a write that changes no variable.
TraceNext ==
    /\ line < Len(TraceLog)
    /\ line' = line + 1
    /\ IsNextLine(line + 1)
    /\ \/ [Next]_vars
       \/ \E j \in Jobs : PodSteps(j) \/ PodsThenJobComplete(j)

\* The end of the trace stutters, so that TLC reports a deadlock only for
\* a write that no step explains.
TraceEnd == line = Len(TraceLog) /\ UNCHANGED <<vars, line>>

TraceSpec == TraceInit /\ [][TraceNext \/ TraceEnd]_<<vars, line>>

\* The start state is a state of Lifecycle!Init. An invariant, not a part
\* of TraceInit, so that TLC names the problem.
StartIsInit == line = 1 => Init

=============================================================================
