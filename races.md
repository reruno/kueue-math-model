# Before reruno’s review

The [November 20 proposal](https://github.com/kubernetes-sigs/kueue/commit/3c673f1fffbaee2a58c9a0d49946987305029136) predates the split into separate PRs.
The scheduler reads A when it selects B. That read can be correct even if A changes before the reservation write.
The [historical actions](tla-plus/ElasticJob/MCElasticJob.tla#L48) let the scheduler and the Job controller take separate steps.

## Race 1 — A stale delete removes a reserved probe

1. The scheduler selects B while A is active.
2. The user deactivates A. The controller reads B as pending and removes its finalizer.
3. The scheduler reserves quota for B.
4. The controller deletes B. The delete has no UID or resource version precondition.

TLC violated `WithdrawalDeleteUsesCurrentSnapshot` after 72 distinct states.
[Configuration](tla-plus/ElasticJob/MCElasticJob.finding-first-delete.cfg) · [Go delete](https://github.com/kubernetes-sigs/kueue/blob/3c673f1fffbaee2a58c9a0d49946987305029136/pkg/workload/workload.go#L1667)

## Race 2 — The replacement stays active

1. The scheduler selects B while A is active. The user deactivates A.
2. The scheduler admits B before the controller lists the slices.
3. The controller keeps B because it holds quota. It finishes A without copying deactivation.
4. A suspended Job can start on B. In the running Job scenario, B can keep its quota indefinitely.

TLC violated [NoStartAfterDeactivation](tla-plus/ElasticJob/MCElasticJob.finding-first-restart.cfg) after 46 distinct states.
It violated [DeactivationDrainsQuota](tla-plus/ElasticJob/MCElasticJob.finding-first-drain.cfg) after 132 distinct states.
[Go handoff](https://github.com/kubernetes-sigs/kueue/blob/3c673f1fffbaee2a58c9a0d49946987305029136/pkg/workloadslicing/workloadslicing.go#L428)

## Replay the controller writes

Apply [replay.patch](replay.patch) to a clean Kueue checkout at `3c673f1fffbaee2a58c9a0d49946987305029136`.
Run this command from the Kueue root.

```sh
go test ./pkg/workloadslicing -run '^TestFirstProposalRace$' -count=3 -v
```

The test passes when it reproduces the faults. A fake client injects the reservation at each boundary.
The replay confirmed deletion of a reserved probe and an active admitted replacement after A finished.
TLC predicts the downstream restart and quota retention. The replay stops before those events.

## Source revisions

The full focused suite uses [model e409729](https://github.com/reruno/kueue-math-model/commit/e40972949a123d23ee307eff142fd96b68a866c7) and [Kueue e79c27d](https://github.com/kubernetes-sigs/kueue/tree/e79c27d20973ccf21853e6f220e5789a8e42dab4).
The Elastic Job demo uses the following Go revisions.

- [PR #19219](https://github.com/kubernetes-sigs/kueue/pull/19219) at [`3c673f1fffbaee2a58c9a0d49946987305029136`](https://github.com/kubernetes-sigs/kueue/commit/3c673f1fffbaee2a58c9a0d49946987305029136)
