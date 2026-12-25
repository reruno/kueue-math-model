-------------------------- MODULE MCTracePodGroup ---------------------------
EXTENDS PodGroup, Sequences, TraceData

EmptySeq == <<>>
TraceGroups == {"g"}
TraceFastGroups == IF TraceFast THEN TraceGroups ELSE {}

VARIABLE line

\* The Pod list in the API server is visible. The informer copy and the
\* step of the reconciler are hidden.
Observation ==
    [exists |-> exists["g"], reserved |-> reserved["g"],
     admission |-> admission["g"], admitted |-> admitted["g"],
     finished |-> finished["g"], pods |-> pods["g"]]

TraceInit ==
    /\ Init /\ count["g"] = TraceCount
    /\ line = 1 /\ Observation = TraceLog[1]

ObservedStep ==
    \/ ProgressStep("g")
    \/ \E s \in PodStates, t \in Failed : PodEnd("g", s, t)

TraceNext ==
    /\ line < Len(TraceLog)
    /\ ObservedStep
    /\ IF Observation' = Observation
          THEN UNCHANGED line
          ELSE /\ Observation' = TraceLog[line + 1]
               /\ line' = line + 1
               /\ PrintT(<<"trace matched", line'>>)

\* TLC searches for a witness. One hidden path can stop before another
\* path matches all observations, so this check turns deadlocks off.
TraceIncomplete == line # Len(TraceLog)
=============================================================================
