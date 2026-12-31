# Kueue math model

**[Read the full demo — Can a scale-up undo deactivation?](DEMO.md)**

[Elastic Job demo after review and Go revisions](results.md) · `design/ikhun-after`

The focused TLA+ models check Kueue rules and orders of events within
small scenarios. The suite covers Scheduler, Preemption, TAS,
Concurrent Admission, Workload lifecycle, and Elastic Job handoffs.

- **Kueue ref:** [e79c27d](https://github.com/kubernetes-sigs/kueue/tree/e79c27d20973ccf21853e6f220e5789a8e42dab4).
- [Model folders, findings, and coverage](docs/focused-migration.md).

Run the default suite with `make check-ci`. If GitHub is unavailable,
run `make check`.

## Elastic Job scale-up

The first Elastic Job model checks when the extra Pod can lose its
scheduling gate during an atomic scale-up.

- **Requirement:** [KEP-77, Story 2](https://github.com/kubernetes-sigs/kueue/blob/e79c27d20973ccf21853e6f220e5789a8e42dab4/keps/77-dynamically-sized-jobs/README.md#story-2---batchv1job-scale-up).
- **Bounds:** One Job, one original WorkloadSlice, one replacement, and one
  extra Pod. The Job opts in to WorkloadSlices and uses atomic scale-up.

The Job controller can create the extra Pod before the replacement exists.
The scheduler can reserve and admit the replacement in one write when all
AdmissionChecks are ready. Otherwise, a later write can admit it. The
scheduler finishes the original WorkloadSlice in a separate write.

The model assumes that quota is available. It represents when pending
AdmissionChecks can allow admission without modeling their controllers.
The witness checks reachability. It does not check eventual progress. It omits
stale cache reads, failed writes, eviction, and partial scale-up. It stops
at the removal of the Pod gate. It does not model Pod placement or prove
that the Go implementation follows the model.

The pilot also exercises two known findings. In both, the original Pod
keeps running. In one branch of the scenario, the user holds the
LocalQueue while the replacement waits for admission.

## Check the model

Use the repository's existing TLC runner.

```sh
make check-ci
```

If GitHub is unavailable, run `make check`. Use the following command to
read a single trace.

```sh
make tlc CFG=tla-plus/ElasticJob/MCElasticJob.broken-ungate-on-reservation.cfg
```

| Configuration | Expected result |
| --- | --- |
| `MCElasticJob.cfg` | Every reachable state keeps the extra Pod gated until admission. |
| `MCElasticJob.inductive.cfg` | Every step from a state that satisfies `IndInv` preserves it. |
| `MCElasticJob.broken-ungate-on-reservation.cfg` | TLC finds that the extra Pod can lose its gate after reservation and before admission. |
| `MCElasticJob.witness-completed-handoff.cfg` | TLC reaches a valid handoff with the original WorkloadSlice finished and the extra Pod ungated. |

The expected violations in the last two configurations count as passes
in the check suite. The broken guard is deliberate. It does not describe
a known Kueue bug.

The broader suite is in commit `3785437`. Use that revision for the
legacy trace conformance and test generation targets.

## Compare the pilot with the full model

The pilot reproduced both known findings from the full model at
`3785437`. The table counts distinct states discovered before TLC
reported each violation. Trace lengths exclude the initial state.
The pilot starts with the original Pod running, which also shortens
the trace.

| Finding | Full model states / events | Pilot states / events |
| --- | ---: | ---: |
| E8. The scheduler finishes the original WorkloadSlice before the replacement is admitted. | 16,904 / 14 | 10 / 4 |
| E7. A queue hold releases the replacement reservation after the original WorkloadSlice finishes. | 253,209 / 18 | 22 / 6 |

The standard full-model E7 configuration abstracts the queue stop.
The pilot makes the LocalQueue hold a separate event.

The E8 control waits for admission before it finishes the original.
Its witness reserves the replacement first and then reaches the completed
handoff. The E7 control keeps the reservation while the original Pod
needs it. Its witness reaches the held queue with the original
WorkloadSlice finished and the replacement still charged. These controls
test the model's sensitivity. They are not proposed Go fixes.

The focused [Go probes](docs/elastic-scale-up-go-probes.patch) passed at
the pinned revision. The scheduler probe prepares a reserved replacement
with a pending AdmissionCheck, then confirms that the replacement operation
finishes the original. The controller probe confirms that a queue hold
clears the replacement reservation. The probes exercise the Go functions
with a fake client. They do not run the whole sequence in a cluster.

To rerun the probes, apply the patch in a clean checkout at the pinned
Kueue revision. Run these commands from that checkout.

```sh
go test ./pkg/scheduler ./pkg/controller/core ./pkg/controller/elasticjobs \
  ./pkg/controller/jobframework -run '^TestPilot' -count=1
```

E7 depends on the interval exposed by E8. The experiment validates a
small model for this handoff. It does not measure coverage of other
Elastic Job paths, such as stale informer reads or partial scale-up.

## Migrated findings

Each check starts near the event order that matters. The first state
can contain an existing reservation, Pod, or replacement WorkloadSlice.
The modules name these assumptions and link their actions to the pinned
Go code.

| Finding | Focused model | What TLC finds |
| --- | --- | --- |
| E1 | `ElasticJobUngating` | The ungater removes the gate while the Job is suspended. |
| E2 | `ElasticJobStatusWrites` | A stale admission or NoFit write removes `Finished`. Each write path has its own check. |
| E3 | `ElasticJobRetirement` | A delayed finish retires the original slice after the Job restarts on it. |
| E4 | `ElasticJobUngating` | The ungater uses an informer observation from before an eviction. |
| E6 | `ElasticJobCompletion` | The Job is done, but the original WorkloadSlice can keep its quota indefinitely. |
| E7 | `ElasticJob` | Holding the LocalQueue clears the only remaining reservation while the original Pod runs. |
| E8 | `ElasticJob` | The scheduler finishes the original WorkloadSlice while the replacement waits for admission. |
| E9 | `ElasticJobPartial` | After a scale-down and scale-up, the replacement grants fewer Pods than still run. |

Use the matching `.finding-*.cfg` with `make tlc CFG=…` for one trace.
Use `make check-ci` for the full set. The guard controls and witness
configurations show that the relevant paths are reachable and that
changing the guard can prevent the violation.

The migrated checks cover the legacy Elastic Job finding configurations.
They do not replace the full model's coverage of interactions between
subsystems. E4 covers its eviction trace. The other stale-grant scenario
after scale-down remains outside the migrated checks.

The Go probes also exercise the delayed finish (E3), ungating reads
(E1 and E4), Job completion (E6), and the partial assignment reducer
(E9). They confirm individual Go transitions with a fake client where
needed. The E2 check models the loose server-side apply path from the
pinned source. The probes do not replay E2 against an API server.

## Scheduler and lifecycle migration

See the [focused migration map](docs/focused-migration.md) for the other
subsystems, their finding checks, and the remaining coverage.
