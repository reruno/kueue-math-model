-------------------------- MODULE MCTraceMultiKueue -------------------------
EXTENDS MultiKueue, TraceData

TraceWorkloads == {"w"}
TraceSites == Workers \cup {"manager"}

VARIABLE line

\* A manager Workload and Job share one log. Each worker has its own log.
\* The Job status is the worker Pod count for this envtest trace.
Observation(site) ==
    IF site = "manager"
      THEN [exists |-> FALSE, reserved |-> reserved["w"],
            admission |-> admission["w"], admitted |-> admitted["w"],
            finished |-> finished["w"], check |-> check["w"],
            cluster |-> cluster["w"], nominated |-> nominated["w"],
            job |-> (IF jobDone["w"] THEN "Done"
                     ELSE IF suspended["w"] THEN "Suspended" ELSE "Running"),
            running |-> running["w"]]
      ELSE [exists |-> rexists["w", site], reserved |-> rres["w", site],
            admission |-> 0, admitted |-> FALSE, finished |-> rfin["w", site],
            check |-> "Pending", cluster |-> None, nominated |-> {},
            job |-> rjob["w", site], running |-> rpods["w", site]]

TraceInit ==
    /\ Init
    /\ line = [site \in TraceSites |-> 1]
    /\ \A site \in TraceSites : Observation(site) = TraceLog[site][1]

\* Keep the order within each log. TLC can try different orders between
\* API servers for requests that overlap. The resourceVersions of one\n\* API server do not determine the order on another one.
TraceNext ==
    /\ Next
    /\ \E site \in TraceSites :
         /\ line[site] < Len(TraceLog[site])
         /\ \A other \in TraceSites \ {site} :
              line[other] >= TraceBefore[site][line[site]][other]
         /\ Observation(site)' # Observation(site)
         /\ Observation(site)' = TraceLog[site][line[site] + 1]
         /\ \A other \in TraceSites \ {site} : UNCHANGED Observation(other)
         /\ line' = [line EXCEPT ![site] = @ + 1]
         /\ PrintT(<<"trace matched", 1 + SumOver(
                          [s \in TraceSites |-> line'[s] - 1], TraceSites)>>)

TraceIncomplete == \E site \in TraceSites : line[site] # Len(TraceLog[site])
=============================================================================
