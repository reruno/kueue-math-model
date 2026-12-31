# After reruno’s review

The revised PRs contain two different orders for deletion. Each check follows one implementation.

## Cancel a pending probe and preserve deactivation

[Cancellation at dbd2075](https://github.com/kubernetes-sigs/kueue/pull/19708/commits/dbd2075ea34a73b02acd7dab7463e0c57275d71a) requests deletion before finalizer removal.
The delete checks the UID and resource version. The scheduler also checks the probe version when it reserves quota.
If either write wins, the other write must use fresh state.

[Transfer at 8ca3cc8](https://github.com/kubernetes-sigs/kueue/pull/20391/commits/8ca3cc8c53e8fedb4ef8ca1648ed56475c98e27b) copies deactivation to the replacement before the controller finishes A.
The Job reconciler blocks a start on an inactive admitted slice. Eviction and Pod drain allow quota release.

## Withdraw a scale-up request

[Withdrawal at fae33ae](https://github.com/kubernetes-sigs/kueue/pull/19709/commits/fae33aeb9526a6482d134302561784908b327db4) removes the finalizer first.
A conditional delete protects a probe that gains quota between writes.
This path overlaps the cancellation change. The separate withdrawal check follows the survivor through admission and handoff.

## TLC results

| Configuration | Rule checked | Distinct states | Result |
| --- | --- | ---: | --- |
| [Scheduler](tla-plus/ElasticJob/MCElasticJob.scheduler.cfg) | Preserve deactivation and prevent restart | 43 | Pass |
| [Quota release](tla-plus/ElasticJob/MCElasticJob.deactivation-drains-quota.cfg) | Eventually stop the Job and release both slices’ quota | 314 | Pass |
| [Withdrawal](tla-plus/ElasticJob/MCElasticJob.withdrawal.cfg) | Reject stale deletes and reach deletion or handoff | 168 | Pass |
| [Combined](tla-plus/ElasticJob/MCElasticJob.combined.cfg) | Check deactivation and progress while partial preemption competes with the handoff | 2,198 | Pass |

The combined check uses the delete-first path. It covers one original, one probe, and one partial-preemption request.
The model allows a fresh reservation when the scheduler cache drops A. It assumes that the user leaves A inactive.
Progress requires that continuously enabled controller steps and Pod drain eventually succeed.
The checks omit replacement chains, forks, and later cleanup of a survivor without a finalizer.

## Source revisions

The full focused suite uses [model e409729](https://github.com/reruno/kueue-math-model/commit/e40972949a123d23ee307eff142fd96b68a866c7) and [Kueue e79c27d](https://github.com/kubernetes-sigs/kueue/tree/e79c27d20973ccf21853e6f220e5789a8e42dab4).
The Elastic Job demo uses the following Go revisions.

- [PR #19708](https://github.com/kubernetes-sigs/kueue/pull/19708) at [`dbd2075ea34a73b02acd7dab7463e0c57275d71a`](https://github.com/kubernetes-sigs/kueue/commit/dbd2075ea34a73b02acd7dab7463e0c57275d71a)
- [PR #20391](https://github.com/kubernetes-sigs/kueue/pull/20391) at [`8ca3cc8c53e8fedb4ef8ca1648ed56475c98e27b`](https://github.com/kubernetes-sigs/kueue/commit/8ca3cc8c53e8fedb4ef8ca1648ed56475c98e27b)
- [PR #19709](https://github.com/kubernetes-sigs/kueue/pull/19709) at [`fae33aeb9526a6482d134302561784908b327db4`](https://github.com/kubernetes-sigs/kueue/commit/fae33aeb9526a6482d134302561784908b327db4)
