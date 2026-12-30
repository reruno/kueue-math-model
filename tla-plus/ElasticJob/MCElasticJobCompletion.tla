---- MODULE MCElasticJobCompletion ----
EXTENDS ElasticJobCompletion

FinishListedSlices ==
    {slice \in {"original", "replacement"} :
        IF slice = "original" THEN ~originalFinished ELSE ~replacementFinished}

NoCompletedCleanup == ~(jobDone /\ originalFinished /\ replacementFinished)

====
