#!/bin/sh
# Check which open findings each configuration of Controllers, ElasticJob,
# Scheduler, ConcurrentAdmission, Preemption, TAS, PodGroup and MultiKueue
# keep on (the headers of tla-plus/Controllers/Controllers.tla,
# tla-plus/ElasticJob/ElasticJob.tla, tla-plus/Scheduler/Scheduler.tla,
# tla-plus/ConcurrentAdmission/ConcurrentAdmission.tla,
# tla-plus/Preemption/Preemption.tla, tla-plus/TAS/TAS.tla,
# tla-plus/PodGroup/PodGroup.tla and tla-plus/MultiKueue/MultiKueue.tla list
# the findings):
#   - a correct or witness configuration turns all findings off;
#   - a finding configuration keeps exactly one finding on;
#   - a broken configuration keeps at most one finding on.
# Two findings can break the same property, so the "expect:" line alone
# does not show that a configuration fails for the correct finding.
# When a finding is fixed (AGENTS.md, rule 16), remove it here too.
set -e
cd "$(dirname "$0")/../tla-plus"
rc=0
for cfg in Controllers/MCControllers*.cfg ElasticJob/MCElasticJob*.cfg \
           Scheduler/MCScheduler*.cfg ConcurrentAdmission/MCConcurrentAdmission*.cfg \
           Preemption/MCPreemption*.cfg TAS/MCTAS*.cfg PodGroup/MCPodGroup*.cfg \
           MultiKueue/MCMultiKueue*.cfg; do
  on=$(awk '
    # The names that the configuration checks.
    /^(INVARIANTS|PROPERTIES)/ { sec = 1 }
    /^[A-Z]/ && !/^(INVARIANTS|PROPERTIES)/ { sec = 0 }
    sec && $1 ~ /^[A-Z]/ && $1 !~ /^(INVARIANTS|PROPERTIES)$/ { chk[$1] = 1 }
    $2 == "<-" { ov[$1] = $3 }
    $2 == "="  { c[$1] = $3 }
    /^INVARIANTS/ { inv = 1; next }
    /^PROPERTIES/ { prop = 1; next }
    /^[A-Z]/ { inv = 0; prop = 0 }
    inv && $1 == "PodCapacitySafety" { podcap = 1 }
    prop && $1 == "PreemptionsStop" { stop = 1 }
    prop && $1 == "InadmissibleRetriedIfFair" { retry = 1 }
    END {
      # The findings of Scheduler (S1). The other findings are not in its
      # configurations.
      if (FILENAME ~ /MCScheduler/) {
        if (ov["FitsRemoves"] != "FitsRemovesIfPreempting") f = f " S1"
        print f
        exit
      }
      # The findings of Preemption: S1 of Scheduler, in the operator
      # ReserveFits, P1, P2 and P3. Preemption does not extend Controllers,
      # so it has none of the other findings. P1 and P2 are preemption
      # loops: they break only PreemptionsStop. P1 needs Fair Sharing and
      # the strategy LessThanInitialShare. P2 needs the classical
      # preemption, a Cohort, reclaimWithinCohort Any, and the priority
      # order of PrioLoop (fixed, or reached by priority changes). P3 needs
      # the gate PartialPreemption, and it breaks only
      # InadmissibleRetriedIfFair. The one-unit release regression keeps
      # the code behavior because the probe takes the full release.
      if (FILENAME ~ /MCPreemption/) {
        if (ov["ReserveFits"] != "ReserveFitsWithTargets") f = f " S1"
        if (c["FairSharing"] == "TRUE" && ov["FsStrategies"] != "StrategiesFinal" && stop) f = f " P1"
        if (c["FairSharing"] != "TRUE" && c["ReclaimPolicy"] == "\"Any\"" && ov["CQOf"] != "CQOfOne" &&
            (ov["Prio"] == "PrioLoop" || c["PrioBudget"] != "0") && stop) f = f " P2"
        if (c["PartialPreemption"] == "TRUE" && ov["ShrinkRequeues"] != "ShrinkRequeuesAlways" &&
            retry && FILENAME !~ /[.]probe-restores-quota-use[.]cfg$/) f = f " P3"
        print f
        exit
      }
      # The findings of MultiKueue (MK1 and MK4 to MK7; MK2 and MK3 were
      # gaps of the contract, see Lifecycle!ExternalJobs). A finding is on
      # only in a configuration that checks a rule that it breaks: the
      # other configurations keep the code behavior. MK1 has no override,
      # so it is on in each configuration that checks
      # RemoteRunsOnlyWhileCharged. MK5 breaks only the refinement.
      if (FILENAME ~ /MCMultiKueue/) {
        if (chk["RemoteRunsOnlyWhileCharged"]) f = f " MK1"
        if (chk["ContractSpec"] && ov["RemoteFinishMatches"] != "RemoteFinishWithDoneJob") f = f " MK5"
        if ((chk["DoneJobNotRerun"] || chk["IndInv"]) &&
            ov["RemoteJobCreateForDone"] != "NoCreateForDoneJob") f = f " MK6"
        if ((chk["AtMostOneWorkerRuns"] || chk["DoneJobNotRerun"] || chk["IndInv"]) &&
            ov["RemoteJobCreateForEvicted"] != "NoCreateForEvicted") f = f " MK7"
        if ((chk["WorkerCapacitySafety"] || chk["AtMostOneWorkerRuns"] ||
             chk["RemoteRunsOnlyWhileCharged"] || chk["IndInv"]) &&
            ov["RemoteJobGone"] != "RemoteJobGoneAfterPods") f = f " MK4"
        print f
        exit
      }
      # The findings of TAS (T1 to T3). TAS does not extend Controllers, so
      # the findings of Controllers do not apply.
      if (FILENAME ~ /MCTAS/) {
        if (ov["UnreserveUnhealthy"] != "UnreserveClearsNodes") f = f " T1"
        if (ov["SecondPassPicksAnyNode"] != "ReplaceAfterLatePodsFail") f = f " T2"
        if (ov["CoveredResidual"] != "CoveredResidualOverCount") f = f " T3"
        print f
        exit
      }
      # The findings of PodGroup (PG1, PG2, PG3). PodGroup does not extend
      # Controllers, so the findings of Controllers do not apply. PG1 needs
      # WorkloadDeletion. PG2 is a model requirement, as 7 of Controllers:
      # it is on when a configuration has single Pods and checks
      # PodCapacitySafety. PG3 needs PodLag.
      if (FILENAME ~ /MCPodGroup/) {
        if (c["WorkloadDeletion"] != "FALSE" &&
            ov["DeletionWaitsForPods"] != "NoRunningPods") f = f " PG1"
        if (c["Singles"] != "" && c["Singles"] != "{}" && podcap) f = f " PG2"
        if (c["PodLag"] == "TRUE" &&
            ov["ReleaseFromList"] != "ReleaseReadsCurrent") f = f " PG3"
        print f
        exit
      }
      # 1 and 6: DropFromCache. The override of 6 also needs
      # RequeueOnPatchFailAlways. Another variant of DropFromCache is a
      # broken variant: it turns 1 off.
      d = ov["DropFromCache"]
      if (d == "" || d == "DropFromCacheKeepAssumed") f = f " 1"
      if (d == "" || d == "DropFromCacheKeepReserved" ||
          ov["RequeueOnPatchFail"] != "RequeueOnPatchFailAlways") f = f " 6"
      p = ov["PatchApplies"]
      if (p != "PatchAppliesIfActive" && p != "PatchAppliesIfActiveNotFinished") f = f " 2"
      if (c["AmbiguousErrors"] != "FALSE") f = f " 3"
      if (c["JobStatusLag"] != "FALSE") f = f " 4"
      if (c["EvictInFlight"] != "FALSE") f = f " 5"
      if (c["TerminatingPods"] != "FALSE" && podcap) f = f " 7"
      # 8: before Kubernetes 1.36, write 3 of Job.Stop does not wait for
      # status.active = 0 (StopWaitsForPods = FALSE).
      if (c["WorkloadDeletion"] != "FALSE" && c["StopWaitsForPods"] != "TRUE") f = f " 8"
      if (c["CQDeletion"] != "FALSE" && ov["CQAcceptsAssume"] != "CQAcceptsAssumeIfActive") f = f " 9"
      # 10 needs a DeactivationTarget: WaitForPodsReady, or a Rejected
      # check (tracked check states, CheckNames).
      if ((c["WaitForPodsReady"] != "FALSE" || ov["CheckNames"] != "") &&
          ov["PreemptDT"] != "PreemptKeepsDT") f = f " 10"
      # 11 in ElasticJob with PartialScaleUp: the job reconciler also reads
      # minCount from its copy (JobCopyMin).
      if (ov["JobCopy"] != "JobReadsCurrent" ||
          (c["PartialScaleUp"] == "TRUE" && ov["JobCopyMin"] != "JobReadsCurrentMin")) f = f " 11"
      if (ov["PreemptApplies"] != "PreemptAppliesIfNotFinished") f = f " 12"
      if (ov["PreemptAdmitted"] != "PreemptKeepsAdmitted") f = f " 13"
      if (ov["PreemptAppliesToReleased"] != "PreemptAppliesIfReserved") f = f " 14"
      # 15 to 18 need the tracked check states (CheckNames).
      if (ov["CheckNames"] != "" && ov["NoFitChecks"] != "NoFitKeepsChecks") f = f " 15"
      if (ov["CheckNames"] != "" && ov["PatchChecks"] != "PatchKeepsChecks") f = f " 16"
      if (ov["CheckNames"] != "" &&
          ov["InadmissibleStays"] != "InadmissibleLeavesOnCheckReset") f = f " 17"
      if (ov["CheckNames"] != "" && ov["NoFitDT"] != "NoFitKeepsDT") f = f " 18"
      # 19 needs the stop policies (StopPolicies): only a stopped
      # LocalQueue is missing from the queue manager.
      if (ov["StopPolicies"] != "" && ov["RequeueFindsCQ"] != "RequeueFindsCQAlways") f = f " 19"
      # 20 and 21 need the restart of the manager (MaxRestarts).
      if (ov["MaxRestarts"] != "" && ov["TakeoverLags"] != "TakeoverLagsNever") f = f " 20"
      if (ov["MaxRestarts"] != "" && ov["OrphanPatchesStay"] != "OrphanPatchesStayNever") f = f " 21"
      # The findings of ConcurrentAdmission (CA1 to CA5). They have their
      # own spec, so the findings of Controllers do not apply. CA4 and CA5
      # need AdmissionChecks. Another variant of ParentHolds is a broken
      # variant: it turns CA5 off.
      if (FILENAME ~ /MCConcurrentAdmission/) {
        f = ""
        if (ov["CopyAllowed"] != "CopyIfParentActive") f = f " CA1"
        if (ov["CacheHolds"] != "CacheHoldsInactive") f = f " CA2"
        if (ov["GetClears"] != "GetClearsIfParentFree") f = f " CA3"
        if (c["AdmissionChecks"] != "FALSE" &&
            ov["AdmitVariantAllowed"] != "AdmitIfNoAdmittedSibling") f = f " CA4"
        if (c["AdmissionChecks"] != "FALSE" && ov["ParentHolds"] == "") f = f " CA5"
        print f
        exit
      }
      # The findings of ElasticJob (E1 to E4, E6 to E9). The override of E2
      # for the admission patch also turns finding 2 off. E8 needs
      # AdmissionChecks. E7 needs E8, so a configuration with E7 on counts
      # E7 only.
      if (FILENAME ~ /MCElasticJob/) {
        if (ov["UngateAllowed"] != "UngateWhenJobRuns") f = f " E1"
        if (p != "PatchAppliesIfActiveNotFinished" ||
            ov["NoFitWriteApplies"] != "NoFitWriteAppliesIfNotFinished") f = f " E2"
        if (ov["FinishReplacedAllowed"] != "FinishReplacedIfCharged") f = f " E3"
        if (ov["UngaterCopy"] != "UngaterReadsCurrent") f = f " E4"
        if (ov["DoneFinishSlots"] != "DoneFinishesListed") f = f " E6"
        e7 = ov["UnreserveAllowed"] != "UnreserveIfCovered"
        if (e7) f = f " E7"
        if (c["AdmissionChecks"] != "FALSE" && !e7 &&
            ov["FinishOnReservation"] != "FinishWhenAdmitted") f = f " E8"
        # E9 needs PartialScaleUp.
        if (c["PartialScaleUp"] == "TRUE" && ov["ReducerFloor"] != "ReducerFloorAdmitted") f = f " E9"
      }
      print f
    }' "$cfg")
  n=$(echo $on | wc -w)
  case $cfg in
    *.finding-*) ok=$([ "$n" -eq 1 ] && echo y || echo n); want="exactly one" ;;
    *.broken-*)  ok=$([ "$n" -le 1 ] && echo y || echo n); want="at most one" ;;
    *)           ok=$([ "$n" -eq 0 ] && echo y || echo n); want="no" ;;
  esac
  if [ "$ok" = n ]; then
    echo "FAIL: tla-plus/$cfg: open findings on:${on:- none}; want $want"
    rc=1
  fi
done
[ $rc -eq 0 ] && echo "findings: each configuration keeps the expected open findings on"
exit $rc
