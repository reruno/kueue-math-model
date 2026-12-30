# Focused model migration

The migration uses the Kueue revision pinned in the [README](../README.md).
The full model at `3785437` is the reference for the coverage map.

| Folder | Focused checks |
| --- | --- |
| `Scheduler/` | S1 checks quota accounting across fit and preemption decisions for two orders of the scheduling cycle. |
| `Scheduler/Preemption/` | P1 and P2 check progress in Fair Sharing and classical preemption. P3 checks retry after partial preemption releases quota. S1 runs under `Scheduler/`. |
| `Scheduler/TAS/` | T3 checks capacity for residual Pods. The spreading model checks the required share across two racks, including a gate-off witness. |
| `TAS/` | T1 checks unhealthy-node state after quota release. T2 checks node replacement when a previous Pod appears late. |
| `ConcurrentAdmission/` | CA1–CA5 check admission copy, per-flavor quota, reservation release, concurrent admission, and which Variant eviction affects the Parent. |
| `WorkloadLifecycle/` | The lifecycle check covers admission after an AdmissionCheck, quota retention during eviction, and eventual release under fairness. Four smaller models cover the numbered controller findings. |
| `ElasticJob/` | The original pilot suite continues to run. |

## Workload Lifecycle coverage

| Model | Legacy findings |
| --- | --- |
| `WorkloadLifecycleReservation` | 1, 2, 3 (ambiguous response and lost cache charge), 5, 6, 9, 20, 21 |
| `WorkloadLifecycleDrain` | 4, 7, 8 |
| `WorkloadLifecycleObservation` | 3 (NoFit), 10–16, 18 |
| `WorkloadLifecycleRetry` | 17, 19 |

The controller probes begin after their enabling history. For example,
the observation model begins when a writer can capture an old status.
Its configurations map each legacy symptom to a stale observation or
status write. They do not reconstruct the preceding queue, retry, or
eviction state. The deletion check assumes the old suspension behavior
that can remove a finalizer before Pods drain.

## What remains in the full model

- Scheduler and Preemption still have broader Cohort and ResourceFlavor
  bounds, borrowing and lending, target eligibility, priority changes,
  and policy combinations.
- TAS still has broader packing and hierarchy bounds, node and Pod
  combinations, progress, and interactions between placement and
  controllers. The new spreading check covers one required share.
- Concurrent Admission still has general refinement, cleanup and
  progress, migration preferences, RetainFirstAdmission, and broader
  Parent and flavor combinations.
- Lifecycle and Controllers still have whole-lifecycle refinement,
  induction, changes to nominal quota, mixed failure orders, and
  progress across multiple Workloads. The individual controls establish
  only the bounds stated in their focused models.

Use revision `3785437` for those guarantees and for the legacy trace
conformance checks. The focused suite also omits MultiKueue and PodGroup.

## Run the checks

Use `make check-ci` for the integrated suite. Use `make list-cfgs
SPEC=Scheduler` to list quota, Preemption, and placement checks.
Use `SPEC=Scheduler/TAS` for placement only. The drift linter also
discovers nested modules.
