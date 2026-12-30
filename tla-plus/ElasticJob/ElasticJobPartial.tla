---- MODULE ElasticJobPartial ----
EXTENDS Naturals

\* KEP-77 scale-down and KEP-12100 partial scale-up, in one PodSet.
\* A Job changes from 3 to 1 to 3 while the two excess Pods can still run.

CONSTANTS
    \* The ClusterQueue has three units of quota. The second Job uses one.
    NominalQuota, OtherJobQuota,
    \* The original Job requests three Pods, then one, then three.
    FullCount, DownCount

VARIABLES
    \* The user writes the Job's requested count.
    \* @writes: api batch/Job
    requested,
    \* The original Pods stay running until the Job controller removes them.
    \* @writes: api core/Pod
    running,
    \* The original WorkloadSlice keeps its granted count in status.
    \* @writes: api kueue.x-k8s.io/Workload
    originalCount, originalFinished, replacementCreated, replacementGrant,
    \* The other Job takes a share of the ClusterQueue.
    \* @writes: call pkg/scheduler.Scheduler.assumeWorkload
    otherCharge

vars == <<requested, running, originalCount, originalFinished,
          replacementCreated, replacementGrant, otherCharge>>

Init ==
    /\ requested = FullCount
    /\ running = FullCount
    /\ originalCount = FullCount
    /\ originalFinished = FALSE
    /\ replacementCreated = FALSE
    /\ replacementGrant = 0
    /\ otherCharge = 0

\* @env: user: Request scale-down.
RequestScaleDown ==
    /\ requested = FullCount
    /\ originalCount = FullCount
    /\ requested' = DownCount
    /\ UNCHANGED <<running, originalCount, originalFinished,
                   replacementCreated, replacementGrant, otherCharge>>

\* Update the admitted slice in place. Its charge drops before Pods stop.
\* @code: pkg/workloadslicing.Manager.resizeExistingSlice
ResizeOriginal ==
    /\ requested = DownCount
    /\ originalCount = FullCount
    /\ originalCount' = DownCount
    /\ UNCHANGED <<requested, running, originalFinished,
                   replacementCreated, replacementGrant, otherCharge>>

\* @env: kubernetes: Remove one excess Pod during scale-down.
RemoveExcessPod ==
    /\ requested = DownCount
    /\ running > DownCount
    /\ running' = running - 1
    /\ UNCHANGED <<requested, originalCount, originalFinished,
                   replacementCreated, replacementGrant, otherCharge>>

\* @env: user: Request scale-up after the in-place resize.
RequestScaleUp ==
    /\ requested = DownCount
    /\ originalCount = DownCount
    /\ requested' = FullCount
    /\ UNCHANGED <<running, originalCount, originalFinished,
                   replacementCreated, replacementGrant, otherCharge>>

\* The admitted original cannot grow in place.
\* @code: pkg/workloadslicing.Manager.EnsureWorkloadSlices
CreateReplacement ==
    /\ requested = FullCount
    /\ originalCount = DownCount
    /\ ~replacementCreated
    /\ replacementCreated' = TRUE
    /\ UNCHANGED <<requested, running, originalCount, originalFinished,
                   replacementGrant, otherCharge>>

\* The scheduler assumes the other Job against the quota the resize frees.
\* @code: pkg/scheduler.Scheduler.assumeWorkload
ChargeOtherJob ==
    /\ otherCharge = 0
    /\ originalCount + OtherJobQuota <= NominalQuota
    /\ replacementGrant = 0
    /\ otherCharge' = OtherJobQuota
    /\ UNCHANGED <<requested, running, originalCount, originalFinished,
                   replacementCreated, replacementGrant>>

\* The replacement gets back the charge of the original WorkloadSlice.
AvailableForReplacement == NominalQuota - otherCharge

\* The original status grant is FullCount. Kueue caps the reducer floor at
\* the current PodSet count, which can fall before the extra Pods disappear.
\* @code: pkg/scheduler.effectiveReducerPodSets
\* @code: pkg/workload.ExtractGrantedPodSetCounts
ReducerFloor == originalCount

\* For one PodSet, the largest count that fits is the available quota.
\* The partial assignment must grow beyond the reducer floor.
CanAdmit ==
    \/ requested <= AvailableForReplacement
    \/ AvailableForReplacement > ReducerFloor

\* The scenario has no AdmissionChecks. The same write admits the slice.
\* @code: pkg/scheduler.Scheduler.computeAssignmentPlan
\* @code: pkg/scheduler.Scheduler.admit
AdmitReplacement ==
    /\ replacementCreated
    /\ replacementGrant = 0
    /\ CanAdmit
    /\ replacementGrant' = IF requested <= AvailableForReplacement
                           THEN requested ELSE AvailableForReplacement
    /\ UNCHANGED <<requested, running, originalCount, originalFinished,
                   replacementCreated, otherCharge>>

\* The scheduler finishes the replaced WorkloadSlice in a separate write.
\* @code: pkg/scheduler.Scheduler.replaceWorkloadSlice
FinishOriginal ==
    /\ replacementGrant > 0
    /\ ~originalFinished
    /\ originalFinished' = TRUE
    /\ UNCHANGED <<requested, running, originalCount, replacementCreated,
                   replacementGrant, otherCharge>>

\* @env: model: Wait for quota or keep the completed handoff.
Pause ==
    /\ (originalFinished \/ (replacementCreated /\ ~CanAdmit))
    /\ UNCHANGED vars

Next ==
    \/ RequestScaleDown
    \/ ResizeOriginal
    \/ RemoveExcessPod
    \/ RequestScaleUp
    \/ CreateReplacement
    \/ ChargeOtherJob
    \/ AdmitReplacement
    \/ FinishOriginal
    \/ Pause

\* Origin: the full model's RunOnlyWithinAdmission contract. The original
\* grant can still cover excess Pods after a scale-down. Once the original
\* finishes, the replacement grant must cover them.
RunningPodsWithinReplacementGrant ==
    originalFinished => running <= replacementGrant

====
