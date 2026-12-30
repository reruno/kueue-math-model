---- MODULE MCElasticJobUngating ----
EXTENDS ElasticJobUngating

UseCurrentSlice == admittedSlice
UseObservedCurrentSlice == IF observedSlice = admittedSlice THEN observedSlice ELSE "none"
OnlyUngateRunningJob == jobState # "suspended"

NoUngateAfterResume == ~(~gated /\ jobState = "resumed")
NoGatedPodAfterStaleEviction ==
    ~(gated /\ admittedSlice = "none" /\ observedSlice = "original" /\ jobState = "running")

====
