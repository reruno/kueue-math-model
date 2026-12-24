------------------------ MODULE MCConcurrentAdmission ------------------------
(***************************************************************************)
(* Model checking for ConcurrentAdmission. This module holds only what TLC *)
(* needs: the bounds, the overrides that turn the open findings off, the   *)
(* broken variants, the witnesses, the inductive start and the symmetry.   *)
(***************************************************************************)
EXTENDS ConcurrentAdmission, TLC

-----------------------------------------------------------------------------
(* Bounds *)

\* Two flavors: f1 is more preferred than f2. A .cfg file has no tuples,
\* so the configurations set FlavorOrder with an override.
TwoFlavors == <<"f1", "f2">>

\* State constraint of the configurations with two Parents: only the runs
\* of at most ShortRunDepth states (TLCGet("level"); an initial state has
\* level 1). TLC checks each of these runs, but no longer run.
\* MCConcurrentAdmission.two.cfg (long) checks all runs with the same
\* bounds.
ShortRunDepth == 16
ShortRun == TLCGet("level") <= ShortRunDepth

\* The symmetry of the Parents, for the safety configurations. The flavors
\* have an order, so they are not symmetric.
Symmetry == Permutations(Parents)

-----------------------------------------------------------------------------
(* Contract overrides: each one turns one open finding off *)

\* CA1: the variant controller copies the admission only to an active
\* Parent.
CopyIfParentActive(p) == active[p]

\* CA2: the scheduler cache keeps the reservation of an inactive Variant
\* until the release, as Lifecycle!Charged.
CacheHoldsInactive(v) == vreserved[v] /\ ~vfinished[v]

\* CA3: the Get after the Update releases the reservation only if the
\* Parent does not hold it.
GetClearsIfParentFree(v) == vevicted[v] /\ vreserved[v] /\ ~ParentHolds(v)

\* CA4: the Workload reconciler admits a Variant only if no other Variant
\* of its Parent is admitted.
AdmitIfNoAdmittedSibling(v) ==
    ~\E u \in VariantsOf(ParentOf(v)) \ {v} : vadmitted[u] /\ ~vfinished[u]

\* CA5: the variant controller evicts the Parent only for the eviction of
\* the Variant of the flavor of the Parent.
ParentHoldsOwn(v) ==
    reserved[ParentOf(v)] /\ pflavor[ParentOf(v)] = FlavorOf(v)

-----------------------------------------------------------------------------
(* Broken variants *)

\* The scheduler skips the quota check of the flavor.
\* MCConcurrentAdmission.broken-flavor-quota.cfg: FlavorQuotaSafety must
\* fail.
FlavorFitsIgnoreQuota(v) == TRUE

\* The variant controller releases the reservation of an evicted Variant
\* at once, also while the Parent holds it.
\* MCConcurrentAdmission.broken-clear-early.cfg: RunsOnChargedVariant must
\* fail. MCConcurrentAdmission.broken-capacity.cfg: FlavorCapacitySafety
\* must fail.
ParentHoldsNever(v) == FALSE

\* The variant controller never releases the reservation of an evicted
\* Variant.
\* MCConcurrentAdmission.broken-clear-never.cfg: VariantEvictionCompletes
\* must fail.
ParentHoldsAlways(v) == TRUE

\* The scheduler does not examine the admitted siblings.
\* MCConcurrentAdmission.broken-skip-sibling.cfg: AtMostOneAdmittedVariant
\* must fail.
AdmittedSiblingsIgnored(v) == {}

\* The variant controller never finishes the Variants of a finished
\* Parent.
\* MCConcurrentAdmission.broken-finish-never.cfg:
\* FinishedParentFinishesVariants must fail.
SyncsFinishedNever(p) == FALSE

\* The variant controller deactivates the Variants only for an admitted
\* sibling, not for an inactive Parent.
\* MCConcurrentAdmission.broken-deactivate-ignores-parent.cfg:
\* InactiveParentFreesVariants must fail.
ShouldDeactivateIgnoresParent(v) ==
    LET a == AdmittedVariant(ParentOf(v))
    IN  /\ a # NoVariant
        /\ IF RetainFirst THEN v # a ELSE Rank(FlavorOf(v)) > Rank(FlavorOf(a))

\* A lemma of IndInv that a broken inductive configuration removes:
\* ParentBackedLemma <- NoLemma. TLC must find a violation of IndInv.
NoLemma(p) == TRUE

-----------------------------------------------------------------------------
(* The liveness properties for all Parents and Variants. The               *)
(* configurations check them under FairSpec.                               *)

VariantEvictionCompletes == \A v \in Variants : VariantEvictionCompletesFor(v)
FinishedParentFinishesVariants == \A p \in Parents : FinishedParentFinishesVariantsFor(p)
InactiveParentFreesVariants == \A p \in Parents : InactiveParentFreesVariantsFor(p)

-----------------------------------------------------------------------------
(* Witnesses: each invariant is FALSE in a scenario that must be reachable *)

\* The scheduler evicts an admitted Variant for a migration to a more
\* preferred flavor. An action property: TLC reports the step.
NoMigration == [][\A v \in Variants : ~MigrateFrom(v)]_vars

\* A Parent runs its Job on the more preferred flavor, after a migration
\* evicted its Variant of the less preferred flavor.
NoRunAfterMigration ==
    ~\E p \in Parents :
        /\ running[p] > 0 /\ pflavor[p] = FlavorOrder[1]
        /\ vevicted[<<p, FlavorOrder[2]>>]

\* Two Variants of one Parent have a reservation at the same time (with
\* AdmissionChecks).
NoTwoReserved ==
    ~\E p \in Parents :
        Cardinality({v \in VariantsOf(p) : vreserved[v] /\ ~vfinished[v]}) > 1

\* An evicted Variant keeps its reservation while the Job of its Parent
\* still runs.
NoDrainAfterVariantEviction ==
    ~\E p \in Parents :
        /\ running[p] > 0 /\ pflavor[p] # None
        /\ vevicted[<<p, pflavor[p]>>]

\* All Parents and Variants finish.
NotAllFinished == ~Done

\* A Variant waits in the queue, because the Variant of the other Parent
\* holds the quota of its flavor (two Parents).
NoContention ==
    ~\E v \in Variants :
        /\ vcreated[v] /\ vactive[v] /\ ~vreserved[v] /\ ~vfinished[v]
        /\ ~FlavorFits(v)

-----------------------------------------------------------------------------
(* Inductive check *)

\* The start states of the inductive check: all states that satisfy IndInv.
\* TLC evaluates the conjuncts in order, so each conjunct that is a part of
\* IndInv removes the states that cannot satisfy it before TLC enumerates
\* the next variables. The last conjunct checks all of IndInv.
IndInit ==
    /\ count     \in [Parents -> 1..MaxCount]
    /\ finished  \in [Parents -> BOOLEAN]
    /\ reserved  \in [Parents -> BOOLEAN]
    /\ admitted  = reserved
    /\ admission = [p \in Parents |-> IF reserved[p] THEN count[p] ELSE 0]
    /\ pflavor   \in [Parents -> Flavors \cup {None}]
    /\ \A p \in Parents : reserved[p] <=> pflavor[p] # None
    /\ active    \in [Parents -> BOOLEAN]
    /\ evicted   \in [Parents -> BOOLEAN]
    /\ suspended \in [Parents -> BOOLEAN]
    /\ jobDone   \in [Parents -> BOOLEAN]
    /\ running   \in [Parents -> 0..MaxCount]
    /\ Contract!IndBody
    /\ vcreated  \in [Variants -> BOOLEAN]
    /\ vfinished \in [Variants -> BOOLEAN]
    /\ \A v \in Variants : vfinished[v] => vcreated[v] /\ finished[ParentOf(v)]
    /\ vreserved \in [Variants -> BOOLEAN]
    /\ \A v \in Variants : vreserved[v] => vcreated[v]
    /\ \A p \in Parents : ParentBackedLemma(p)
    /\ FlavorQuotaSafety
    /\ vadmitted \in [Variants -> BOOLEAN]
    /\ \A v \in Variants : vadmitted[v] => vreserved[v]
    /\ AtMostOneAdmittedVariant
    /\ vevicted  \in [Variants -> BOOLEAN]
    /\ vactive   \in [Variants -> BOOLEAN]
    /\ getPending \in [Parents -> Variants \cup {NoVariant}]
    /\ IndInv

=============================================================================
