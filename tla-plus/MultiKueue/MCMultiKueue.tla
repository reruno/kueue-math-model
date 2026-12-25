---------------------------- MODULE MCMultiKueue ----------------------------
(***************************************************************************)
(* Model checking for MultiKueue. This module holds only what TLC needs:   *)
(* the bounds, the overrides that turn the open findings off, the broken   *)
(* variants, the witnesses, the inductive start and the symmetry.          *)
(***************************************************************************)
EXTENDS MultiKueue, TLC

-----------------------------------------------------------------------------
(* Bounds *)

\* The worker clusters. A .cfg file sets them as model values.
CONSTANTS wk1, wk2

\* The orders of spec.clusters of the MultiKueueConfig. A .cfg file has no
\* tuples, so the configurations set WorkerOrder with an override.
TwoWorkers == <<wk1, wk2>>
OneWorker  == <<wk1>>

\* State constraint of the configurations with two Workloads: only the
\* runs of at most ShortRunDepth states (TLCGet("level"); an initial state
\* has level 1). TLC checks each of these runs, but no longer run.
ShortRunDepth == 18
ShortRun == TLCGet("level") <= ShortRunDepth

\* The symmetry of the Workloads and of the workers, for the safety
\* configurations with the AllAtOnce dispatcher. The incremental
\* dispatcher reads the order of the workers, so they are not symmetric
\* there.
Symmetry == Permutations(Workloads) \cup Permutations(Workers)
WorkloadSymmetry == Permutations(Workloads)

-----------------------------------------------------------------------------
(* Contract overrides: each one turns one open finding off *)

\* MK1 has no override: a guard that keeps the quota until the remote Job
\* cannot start again needs a design change (docs/multikueue.md, open
\* question 4). Only MCMultiKueue.finding-release-before-remote-stops.cfg
\* checks RemoteRunsOnlyWhileCharged.

\* MK2: SyncJob copies the terminal condition only after it copied a
\* running Pod.
CompleteCopyAfterRun(w) == running[w] > 0

\* MK3: SyncJob does not raise status.active of a suspended manager Job.
SyncedActiveNoRise(w, c) ==
    IF suspended[w] THEN Min(rpods[w, c], running[w]) ELSE rpods[w, c]

\* MK4: the remote Job is gone only after its Pods stop (as with
\* foreground propagation).
RemoteJobGoneAfterPods(w, c) == rjob[w, c] = "None" /\ orphans[w, c] = 0

\* MK5: reconcileRemoteFinished finishes the manager Workload only for a
\* remote Workload whose Job is done.
RemoteFinishWithDoneJob(w, c) == rjob[w, c] = "Done"

\* MK6: SyncJob does not create a remote Job from a done manager Job.
NoCreateForDoneJob(w) == ~jobDone[w]

\* MK7: branch 4 does not create a remote Job; SyncJob there only copies
\* the status.
NoCreateForEvicted(w) == FALSE

-----------------------------------------------------------------------------
(* Broken variants *)

\* The scheduler of a worker skips the quota check.
\* MCMultiKueue.broken-worker-quota.cfg: WorkerQuotaSafety must fail.
WorkerFitsAlways(w, c) == TRUE

\* The controller syncs the Job to every admitted remote Workload, not
\* only to the admitting one after the others are deleted.
\* MCMultiKueue.broken-sync-all.cfg: AtMostOneWorkerRuns must fail.
AllAdmittedTargets(w) == {c \in Connected : InSeq(admOrder[w], c)}

\* The manager job reconciler releases the quota of an evicted Workload
\* when the manager Job is suspended, also while status.active > 0.
\* MCMultiKueue.broken-release-early.cfg: ContractSpec must fail.
ReleaseWhenSuspended(w) == suspended[w]

\* The eviction resets the check, but keeps status.clusterName.
\* MCMultiKueue.broken-keep-cluster.cfg: MKConsistent must fail.
ResetKeepsCluster(w) ==
    /\ check'     = [check     EXCEPT ![w] = "Pending"]
    /\ nominated' = [nominated EXCEPT ![w] = {}]
    /\ UNCHANGED cluster

\* Branch 2 never deletes the remote objects.
\* MCMultiKueue.broken-cleanup-never.cfg: RemoteCleanup must fail.
CleanupNever(w) == FALSE

\* A lemma of IndInv that a broken inductive configuration removes:
\* RemoteLemma <- NoLemma. TLC must find a violation of IndInv.
NoLemma(w, c) == TRUE

-----------------------------------------------------------------------------
(* The liveness properties for all Workloads. The configurations check     *)
(* them under FairSpec.                                                    *)

RemoteCleanup == \A w \in Workloads : RemoteCleanupFor(w)

\* The state constraint of the liveness configurations: at most MaxCount
\* Pods of deleted remote Jobs run on each worker. Without a bound, a user
\* who deactivates and activates the Workload again and again makes the
\* number grow without an end (finding MK4), and the state space is not
\* finite. TLC drops each behavior that leaves the bound, so the bound can
\* hide a behavior, but it cannot make a false violation. The liveness
\* configurations keep the code behavior of all open findings: the
\* overrides of MK4 and MK7 made false cycles and false dead ends there
\* (CI runs 51704230472 and 51712326666).
OrphanBound == \A w \in Workloads, c \in Workers : orphans[w, c] <= MaxCount

\* The configurations with a lost worker check each liveness property P as
\* StableConnections => P: a worker can lose its connection any number of
\* times, but the losses stop at some point. Without it, the environment
\* can hide each step of the controller: a worker evicts and admits its
\* copy again and again, and the manager loses the connection exactly
\* while the copy is admitted. Then the controller reads the copy only
\* while it is evicted, and branch 4 only syncs the status, so the quota
\* of an evicted manager Workload is never free (CI run 51709503026). No
\* controller can make progress against such a schedule.
\* Origin: model assumption (eventual stability of the connections).
StableConnections == <>[](\A c \in Workers : conn[c])

RemoteCleanupIfStable == StableConnections => RemoteCleanup
ContractEvictionCompletesIfStable ==
    StableConnections => ContractEvictionCompletes
ContractJobCompletionFreesQuotaIfStable ==
    StableConnections => ContractJobCompletionFreesQuota
ContractDeactivationFreesQuotaIfStable ==
    StableConnections => ContractDeactivationFreesQuota

-----------------------------------------------------------------------------
(* Witnesses: each invariant is FALSE in a scenario that must be reachable *)

\* The AllAtOnce dispatcher creates the remote Workload on both workers.
NoTwoRemotes ==
    ~\E w \in Workloads : \A c \in Workers : rexists[w, c]

\* The manager Workload is admitted, and SyncJob copied a running Pod of
\* the remote Job to the manager Job.
NoRemoteRun == ~\E w \in Workloads : admitted[w] /\ running[w] > 0

\* All manager Workloads finish, and no remote object is left.
NotAllFinished == ~Done

\* A worker evicts the remote Workload of an admitted manager Workload,
\* and the controller sets the check to Retry.
NoRetry == ~\E w \in Workloads : check[w] = "Retry"

\* The manager evicts an admitted Workload. The worker deactivates the
\* remote Workload for the DeactivationTarget, and its Pods drain.
NoDrainAfterManagerEviction ==
    ~\E w \in Workloads, c \in Workers :
        /\ evicted[w] /\ ract[w, c] = "Inactive"
        /\ rjob[w, c] = "Suspended" /\ rpods[w, c] > 0

\* The incremental dispatcher nominates the second worker.
NoSecondNomination == ~\E w \in Workloads : nominated[w] = Workers

\* A lost worker keeps the remote Workload of a finished manager
\* Workload: the controller can delete it only after the worker comes
\* back (MCMultiKueue.liveness-disconnects.cfg checks that it does).
NoRemoteOnLostWorker ==
    ~\E w \in Workloads, c \in Workers :
        finished[w] /\ ~conn[c] /\ rexists[w, c]

-----------------------------------------------------------------------------
(* Inductive check *)

\* The states of one remote Workload, its Job and its Pods that satisfy
\* the part of MKConsistent about one pair. RemoteLemma is not here, so
\* that MCMultiKueue.broken-inductive-lemma.cfg starts from more states.
RemoteStates ==
    {r \in [ex: BOOLEAN, res: BOOLEAN, ev: BOOLEAN, fin: BOOLEAN,
            act: ActiveStates, job: JobStates, pods: 0..MaxCount,
            orph: 0..MaxCount] :
        /\ ~r.ex => ~r.res /\ ~r.ev /\ ~r.fin /\ r.act = "Active" /\ r.job = "None"
        /\ r.fin => r.job # "Running"
        /\ r.job \notin {"Running", "Suspended"} => r.pods = 0}

\* The sequences that hold each element of S once.
Orders(S) ==
    {f \in [1..Cardinality(S) -> S] : \A i, k \in DOMAIN f : i # k => f[i] # f[k]}

\* The start states of the inductive check: all states that satisfy IndInv.
\* TLC evaluates the conjuncts in order, so each conjunct that is a part of
\* IndInv removes the states that cannot satisfy it before TLC enumerates
\* the next variables. The last conjunct checks all of IndInv.
IndInit ==
    /\ count     \in [Workloads -> 1..MaxCount]
    /\ reserved  \in [Workloads -> BOOLEAN]
    /\ admission = [w \in Workloads |-> IF reserved[w] THEN count[w] ELSE 0]
    /\ admitted  \in [Workloads -> BOOLEAN]
    /\ \A w \in Workloads : admitted[w] => reserved[w]
    /\ active    \in [Workloads -> BOOLEAN]
    /\ evicted   \in [Workloads -> BOOLEAN]
    /\ finished  \in [Workloads -> BOOLEAN]
    /\ suspended \in [Workloads -> BOOLEAN]
    /\ running   \in [Workloads -> 0..MaxCount]
    /\ jobDone   \in [Workloads -> BOOLEAN]
    /\ Contract!IndBody
    /\ check     \in [Workloads -> CheckStates]
    /\ cluster   \in [Workloads -> Workers \cup {None}]
    /\ nominated \in [Workloads -> SUBSET Workers]
    /\ \A w \in Workloads :
           /\ check[w] # "Pending" => reserved[w] /\ ~evicted[w]
           /\ cluster[w] # None <=> check[w] # "Pending"
           /\ cluster[w] # None \/ ~reserved[w] \/ evicted[w] => nominated[w] = {}
           /\ admitted[w] /\ ~evicted[w] /\ ~finished[w] => check[w] # "Pending"
    /\ conn \in [Workers -> BOOLEAN]
    /\ ~Disconnects => conn = [c \in Workers |-> TRUE]
    /\ \E r \in [Workloads \X Workers -> RemoteStates] :
           /\ rexists = [p \in Workloads \X Workers |-> r[p].ex]
           /\ rres    = [p \in Workloads \X Workers |-> r[p].res]
           /\ rev     = [p \in Workloads \X Workers |-> r[p].ev]
           /\ rfin    = [p \in Workloads \X Workers |-> r[p].fin]
           /\ ract    = [p \in Workloads \X Workers |-> r[p].act]
           /\ rjob    = [p \in Workloads \X Workers |-> r[p].job]
           /\ rpods   = [p \in Workloads \X Workers |-> r[p].pods]
           /\ orphans = [p \in Workloads \X Workers |-> r[p].orph]
    /\ WorkerQuotaSafety
    /\ WorkerCapacitySafety
    /\ admOrder \in [Workloads -> UNION {Orders(S) : S \in SUBSET Workers}]
    /\ evOrder  \in [Workloads -> UNION {Orders(S) : S \in SUBSET Workers}]
    /\ IndInv

=============================================================================
