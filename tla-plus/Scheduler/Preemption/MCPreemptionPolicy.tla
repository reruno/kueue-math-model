---- MODULE MCPreemptionPolicy ----
EXTENDS PreemptionPolicy

ClassicalDemand == [w1 |-> 1, w2 |-> 2, w3 |-> 2]
ClassicalNominal == [a |-> 1, b |-> 1]
ClassicalPriority == [w1 |-> 0, w2 |-> 4, w3 |-> 3]
ClassicalQueue == [w1 |-> "a", w2 |-> "b", w3 |-> "a"]
FairDemand == [w1 |-> 2, w2 |-> 3, w3 |-> 3]
FairNominal == [a |-> 0, b |-> 0]
FairPriority == [w1 |-> 1, w2 |-> 2, w3 |-> 3]
FairQueue == [w1 |-> "a", w2 |-> "a", w3 |-> "b"]

LowerPriorityOwner == "w1"
NoWithinQueueEviction == ~(owner = "w1" /\ draining)

====
