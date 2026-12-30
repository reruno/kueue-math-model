---- MODULE MCElasticJobPartial ----
EXTENDS ElasticJobPartial

\* Keep the original status grant as the floor across the scale-down.
UncappedReducerFloor == FullCount

NoFullHandoff == ~(originalFinished /\ replacementGrant = FullCount)

NoDrainedPartialHandoff ==
    ~(originalFinished /\ replacementGrant < FullCount /\ running = DownCount)

====
