#!/bin/sh
# Check the properties of the migrated findings.
set -eu
cd "$(dirname "$0")/../tla-plus"

check_finding() {
    expected=$1
    cfg=$2
    if ! grep -Fxq "\* expect: $expected" "$cfg"; then
        echo "FAIL: $cfg must expect $expected"
        exit 1
    fi
}

check_finding InactiveParentStaysUnadmitted ConcurrentAdmission/MCConcurrentAdmissionCopy.finding-copy-to-inactive.cfg
check_finding FlavorQuotaSafety ConcurrentAdmission/MCConcurrentAdmissionQuota.finding-deactivation-frees-variant.cfg
check_finding RunsOnChargedVariant ConcurrentAdmission/MCConcurrentAdmissionRelease.finding-get-clears-running.cfg
check_finding NoNeedlessParentEviction ConcurrentAdmission/MCConcurrentAdmissionSiblings.finding-evict-for-other-variant.cfg
check_finding AtMostOneAdmittedVariant ConcurrentAdmission/MCConcurrentAdmissionSiblings.finding-two-admitted.cfg
check_finding OriginalPodHasAdmission ElasticJob/MCElasticJob.finding-finish-before-checks.cfg
check_finding OriginalPodHasQuota ElasticJob/MCElasticJob.finding-unreserve-new-slot.cfg
check_finding ContractJobCompletionFreesQuota ElasticJob/MCElasticJobCompletion.finding-done-job-keeps-slot.cfg
check_finding RunningPodsWithinReplacementGrant ElasticJob/MCElasticJobPartial.finding-partial-floor-capped.cfg
check_finding OriginalPodHasAdmission ElasticJob/MCElasticJob.finding-scheduler-finish-before-checks.cfg
check_finding DeactivationPreserved ElasticJob/MCElasticJob.finding-scheduler-lost-deactivation.cfg
check_finding NoStartAfterDeactivation ElasticJob/MCElasticJob.finding-scheduler-restarts-deactivated-job.cfg
check_finding RestartKeepsAdmission ElasticJob/MCElasticJobRetirement.finding-late-finish.cfg
check_finding FinishedStaysFinished ElasticJob/MCElasticJobStatusWrites.finding-stale-admission.cfg
check_finding FinishedStaysFinished ElasticJob/MCElasticJobStatusWrites.finding-stale-no-fit.cfg
check_finding GateRequiresCurrentAdmission ElasticJob/MCElasticJobUngating.finding-ungate-stale-copy.cfg
check_finding GateProtectsSuspendedJob ElasticJob/MCElasticJobUngating.finding-ungate-suspended.cfg
check_finding CohortQuotaSafety Scheduler/MCSchedulerQuota.finding-fit-after-preemption-in-queue.cfg
check_finding CohortQuotaSafety Scheduler/MCSchedulerQuota.finding-fit-after-preemption-reclaim.cfg
check_finding PreemptionsStop Scheduler/Preemption/MCPreemptionPolicy.finding-fair-share-loop.cfg
check_finding PreemptionsStop Scheduler/Preemption/MCPreemptionPolicy.finding-reclaim-any-loop.cfg
check_finding InadmissibleRetriedIfFair Scheduler/Preemption/MCPreemptionRelease.finding-shrink-gap.cfg
check_finding NodeCapacitySafety Scheduler/TAS/MCTASCapacity.finding-covers-extra-pods.cfg
check_finding NoStaleUnhealthyNode TAS/MCTASNodeHealth.finding-stale-unhealthy-node.cfg
check_finding PodsWithinAssignment TAS/MCTASReplacement.finding-late-pod-binds.cfg
check_finding ActivePodKeepsQuota WorkloadLifecycle/MCWorkloadLifecycleDrain.finding-job-status-lag.cfg
check_finding PodCapacitySafety WorkloadLifecycle/MCWorkloadLifecycleDrain.finding-terminating-pods.cfg
check_finding PodCapacitySafety WorkloadLifecycle/MCWorkloadLifecycleDrain.finding-workload-deletion.cfg
check_finding NewerStatusSurvives WorkloadLifecycle/MCWorkloadLifecycleObservation.finding-ambiguous-patch-nofit.cfg
check_finding NewerStatusSurvives WorkloadLifecycle/MCWorkloadLifecycleObservation.finding-nofit-removes-target.cfg
check_finding NewerStatusSurvives WorkloadLifecycle/MCWorkloadLifecycleObservation.finding-nofit-restores-retry.cfg
check_finding NewerStatusSurvives WorkloadLifecycle/MCWorkloadLifecycleObservation.finding-patch-restores-ready.cfg
check_finding NewerStatusSurvives WorkloadLifecycle/MCWorkloadLifecycleObservation.finding-preempt-after-queue-stop.cfg
check_finding NewerStatusSurvives WorkloadLifecycle/MCWorkloadLifecycleObservation.finding-preempt-drops-admitted.cfg
check_finding NewerStatusSurvives WorkloadLifecycle/MCWorkloadLifecycleObservation.finding-preempt-finished.cfg
check_finding EvictedJobStaysSuspended WorkloadLifecycle/MCWorkloadLifecycleObservation.finding-stale-job-start.cfg
check_finding NewerStatusSurvives WorkloadLifecycle/MCWorkloadLifecycleObservation.finding-stale-preemption.cfg
check_finding QuotaSafety WorkloadLifecycle/MCWorkloadLifecycleReservation.finding-ambiguous-patch-error.cfg
check_finding NoReservationInDeletedQueue WorkloadLifecycle/MCWorkloadLifecycleReservation.finding-cq-deletion.cfg
check_finding QuotaSafety WorkloadLifecycle/MCWorkloadLifecycleReservation.finding-deactivation-frees-cache.cfg
check_finding QuotaSafety WorkloadLifecycle/MCWorkloadLifecycleReservation.finding-evict-in-flight.cfg
check_finding QuotaSafety WorkloadLifecycle/MCWorkloadLifecycleReservation.finding-late-patch-after-restart.cfg
check_finding InactiveNeverReserved WorkloadLifecycle/MCWorkloadLifecycleReservation.finding-patch-reserves-inactive.cfg
check_finding QuotaSafety WorkloadLifecycle/MCWorkloadLifecycleReservation.finding-reactivation-during-patch.cfg
check_finding QuotaSafety WorkloadLifecycle/MCWorkloadLifecycleReservation.finding-takeover-lag.cfg
check_finding InadmissibleRetried WorkloadLifecycle/MCWorkloadLifecycleRetry.finding-requeue-after-lq-stop.cfg
check_finding InadmissibleRetried WorkloadLifecycle/MCWorkloadLifecycleRetry.finding-retry-stays-inadmissible.cfg

echo "findings: all migrated findings check the expected properties"
