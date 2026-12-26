------------------------ MODULE WorkloadSliceRules ------------------------
EXTENDS Naturals

\* One modeled resource represents the usage of each slice.
CoversSlice(usage, otherUsage, newer) ==
    usage > otherUsage \/ (usage = otherUsage /\ newer)

\* The replacement gets credit for the usage left in the snapshot.
ReplacementCredit(replaced, noSlice, Usage(_)) ==
    IF replaced = noSlice THEN 0 ELSE Usage(replaced)

\* An admitted slice that is not evicted can take over the Pods.
TakesOverPods(admitted, evicted) == admitted /\ ~evicted

\* An evicted slice still owns Pods if it holds quota and has no takeover.
EvictedSliceOwnsPods(w, evicted, reserved, Replaced(_)) ==
    evicted /\ reserved /\ ~Replaced(w)

\* Choose the slice that the job reconciler uses after normalization.
SelectNormalizedSlice(pending, reserved, latest, noSlice, cancelPending) ==
    IF cancelPending THEN reserved
    ELSE IF pending # noSlice THEN pending
    ELSE IF reserved # noSlice THEN reserved
    ELSE latest

===========================================================================
