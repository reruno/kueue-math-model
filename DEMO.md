# Can a scale-up undo deactivation?

A Job runs on WorkloadSlice **A**. Kueue creates a pending replacement **B** to request more Pods.
The scheduler selects B. Before it writes the reservation, the user deactivates A.

**Can the Job restart or keep quota? Can a stale delete remove B after it gains quota?**

## Read the two versions

1. [Before reruno’s review](https://github.com/reruno/kueue-math-model/blob/3b31ee649c2019037aef8142759ca5839b693792/races.md) — the [original proposal](https://github.com/kubernetes-sigs/kueue/pull/19219) at [3c673f1](https://github.com/kubernetes-sigs/kueue/commit/3c673f1fffbaee2a58c9a0d49946987305029136). TLC found two races. A Go replay reproduced both controller outcomes.
2. [After the review](results.md) — the revised checks cover conditional deletion, transfer of deactivation, Job restart, and quota release. TLC found no violation in these configurations.

The review discussed [the order of controller and scheduler writes](https://github.com/kubernetes-sigs/kueue/pull/19708#issuecomment-7376833120) and [a smaller change to withdrawal](https://github.com/kubernetes-sigs/kueue/pull/19709#issuecomment-7809003676).

## Compare the models

| Version | Full model | Configurations | CI |
| --- | --- | ---: | --- |
| Before | [design/ikhun-before at 3b31ee6](https://github.com/reruno/kueue-math-model/tree/3b31ee649c2019037aef8142759ca5839b693792) | 151 | [Historical run](https://github.com/reruno/kueue-math-model/actions/runs/52967207397) |
| After | [design/ikhun-after at 2df475d](https://github.com/reruno/kueue-math-model/tree/2df475d88a302e542ff5a51eb3b117ccf8ccc3cc) | 173 | [Revised run](https://github.com/reruno/kueue-math-model/actions/runs/52967207884) |

[Compare the model commits](https://github.com/reruno/kueue-math-model/compare/3b31ee649c2019037aef8142759ca5839b693792..2df475d88a302e542ff5a51eb3b117ccf8ccc3cc). Both use the same focused suite.
The historical runner expects each named violation. A green check means TLC reproduced it.
The revised checks below must pass without those violations.

## Before reruno’s review

The [November 20 proposal](https://github.com/kubernetes-sigs/kueue/commit/3c673f1fffbaee2a58c9a0d49946987305029136) predates the split into separate PRs.
The scheduler reads A when it selects B. That read can be correct even if A changes before the reservation write.
The [historical actions](https://github.com/reruno/kueue-math-model/blob/3b31ee649c2019037aef8142759ca5839b693792/tla-plus/ElasticJob/MCElasticJob.tla#L48) let the scheduler and the Job controller take separate steps.

### Race 1 — A stale delete removes a reserved probe

1. The scheduler selects B while A is active.
2. The user deactivates A. The controller reads B as pending and removes its finalizer.
3. The scheduler reserves quota for B.
4. The controller deletes B. The delete has no UID or resource version precondition.

TLC violated `WithdrawalDeleteUsesCurrentSnapshot` after 72 distinct states.
[Configuration](https://github.com/reruno/kueue-math-model/blob/3b31ee649c2019037aef8142759ca5839b693792/tla-plus/ElasticJob/MCElasticJob.finding-first-delete.cfg) · [Go delete](https://github.com/kubernetes-sigs/kueue/blob/3c673f1fffbaee2a58c9a0d49946987305029136/pkg/workload/workload.go#L1667)

### Race 2 — The replacement stays active

1. The scheduler selects B while A is active. The user deactivates A.
2. The scheduler admits B before the controller lists the slices.
3. The controller keeps B because it holds quota. It finishes A without copying deactivation.
4. A suspended Job can start on B. In the running Job scenario, B can keep its quota indefinitely.

TLC violated [NoStartAfterDeactivation](https://github.com/reruno/kueue-math-model/blob/3b31ee649c2019037aef8142759ca5839b693792/tla-plus/ElasticJob/MCElasticJob.finding-first-restart.cfg) after 46 distinct states.
It violated [DeactivationDrainsQuota](https://github.com/reruno/kueue-math-model/blob/3b31ee649c2019037aef8142759ca5839b693792/tla-plus/ElasticJob/MCElasticJob.finding-first-drain.cfg) after 132 distinct states.
[Go handoff](https://github.com/kubernetes-sigs/kueue/blob/3c673f1fffbaee2a58c9a0d49946987305029136/pkg/workloadslicing/workloadslicing.go#L428)

### Replay the controller writes

Apply [replay.patch](https://github.com/reruno/kueue-math-model/blob/3b31ee649c2019037aef8142759ca5839b693792/replay.patch) to a clean Kueue checkout at `3c673f1fffbaee2a58c9a0d49946987305029136`.
Run this command from the Kueue root.

```sh
go test ./pkg/workloadslicing -run '^TestFirstProposalRace$' -count=3 -v
```

The test passes when it reproduces the faults. A fake client injects the reservation at each boundary.
The replay confirmed deletion of a reserved probe and an active admitted replacement after A finished.
TLC predicts the downstream restart and quota retention. The replay stops before those events.

## After reruno’s review

The revised PRs contain two different orders for deletion. Each check follows one implementation.

### Cancel a pending probe and preserve deactivation

[Cancellation at dbd2075](https://github.com/kubernetes-sigs/kueue/pull/19708/commits/dbd2075ea34a73b02acd7dab7463e0c57275d71a) requests deletion before finalizer removal.
The delete checks the UID and resource version. The scheduler also checks the probe version when it reserves quota.
If either write wins, the other write must use fresh state.

[Transfer at 8ca3cc8](https://github.com/kubernetes-sigs/kueue/pull/20391/commits/8ca3cc8c53e8fedb4ef8ca1648ed56475c98e27b) copies deactivation to the replacement before the controller finishes A.
The Job reconciler blocks a start on an inactive admitted slice. Eviction and Pod drain allow quota release.

### Withdraw a scale-up request

[Withdrawal at fae33ae](https://github.com/kubernetes-sigs/kueue/pull/19709/commits/fae33aeb9526a6482d134302561784908b327db4) removes the finalizer first.
A conditional delete protects a probe that gains quota between writes.
This path overlaps the cancellation change. The separate withdrawal check follows the survivor through admission and handoff.

### TLC results

| Configuration | Rule checked | Distinct states | Result |
| --- | --- | ---: | --- |
| [Scheduler](https://github.com/reruno/kueue-math-model/blob/2df475d88a302e542ff5a51eb3b117ccf8ccc3cc/tla-plus/ElasticJob/MCElasticJob.scheduler.cfg) | Preserve deactivation and prevent restart | 43 | Pass |
| [Quota release](https://github.com/reruno/kueue-math-model/blob/2df475d88a302e542ff5a51eb3b117ccf8ccc3cc/tla-plus/ElasticJob/MCElasticJob.deactivation-drains-quota.cfg) | Eventually stop the Job and release both slices’ quota | 314 | Pass |
| [Withdrawal](https://github.com/reruno/kueue-math-model/blob/2df475d88a302e542ff5a51eb3b117ccf8ccc3cc/tla-plus/ElasticJob/MCElasticJob.withdrawal.cfg) | Reject stale deletes and reach deletion or handoff | 168 | Pass |
| [Combined](https://github.com/reruno/kueue-math-model/blob/2df475d88a302e542ff5a51eb3b117ccf8ccc3cc/tla-plus/ElasticJob/MCElasticJob.combined.cfg) | Check deactivation and progress while partial preemption competes with the handoff | 2,198 | Pass |

The combined check uses the delete-first path. It covers one original, one probe, and one partial-preemption request.
The model allows a fresh reservation when the scheduler cache drops A. It assumes that the user leaves A inactive.
Progress requires that continuously enabled controller steps and Pod drain eventually succeed.
The checks omit replacement chains, forks, and later cleanup of a survivor without a finalizer.

## Go revisions

- [Original PR #19219](https://github.com/kubernetes-sigs/kueue/pull/19219) at [`3c673f1fffbaee2a58c9a0d49946987305029136`](https://github.com/kubernetes-sigs/kueue/commit/3c673f1fffbaee2a58c9a0d49946987305029136)
- [PR #19708](https://github.com/kubernetes-sigs/kueue/pull/19708) at [`dbd2075ea34a73b02acd7dab7463e0c57275d71a`](https://github.com/kubernetes-sigs/kueue/commit/dbd2075ea34a73b02acd7dab7463e0c57275d71a)
- [PR #20391](https://github.com/kubernetes-sigs/kueue/pull/20391) at [`8ca3cc8c53e8fedb4ef8ca1648ed56475c98e27b`](https://github.com/kubernetes-sigs/kueue/commit/8ca3cc8c53e8fedb4ef8ca1648ed56475c98e27b)
- [PR #19709](https://github.com/kubernetes-sigs/kueue/pull/19709) at [`fae33aeb9526a6482d134302561784908b327db4`](https://github.com/kubernetes-sigs/kueue/commit/fae33aeb9526a6482d134302561784908b327db4)

## What the experiment shows

The review history helped identify the properties. TLC chose the event order.
This retrospective experiment shows that the model can reproduce known races.
The two revised deletion paths have separate checks because the PRs change the same code.
