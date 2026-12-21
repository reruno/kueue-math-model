---
name: Finding (a counterexample from the model)
about: Report one TLC counterexample that can show a logic issue in Kueue, with the trace and its mapping to the code.
title: "[finding] <Spec>: <short summary>"
labels: question
---

<!--
Report one counterexample in each report. A finding is a trace that breaks a
rule while the model is believed correct. If the trace shows that the model
is wrong about Kueue, write an errata report instead (errata.md).
-->

## Rule

`<invariant or property>` in `tla-plus/<Spec>/<Spec>.tla`, at model commit
<commit>. Kueue ref of the model: <ref>. Feature gates: <gates>.

Tell what the rule says, and its origin: upstream intent (KEP, docs, test,
issue), observed behavior, or a model assumption.

## What happens

Write the shortest trace as numbered events. Give the state that matters
after each event.

1. Initial state: ...
2. `<Action>` (`<component>`): ...

## Reproduce

The configuration (bounds and the checked properties) and the command:

```text
<the content of the .cfg file>
```

```sh
make check
```

## Proof

Map each action of the trace to the Kueue code at a fixed commit, for
example `https://github.com/kubernetes-sigs/kueue/blob/<commit>/<path>#L<n>`,
and quote the lines that allow the step.

```go
<the lines of code>
```

## Classification

Select one:

- [ ] Model mistake: the model allows a step that Kueue cannot do. Write an
  errata report.
- [ ] Open requirement: the expected rule is not clear upstream.
- [ ] Code behavior: the pinned code can do this sequence.

## Next step

For code behavior: a focused Go integration test that fails at the pinned
ref, then an issue on `kubernetes-sigs/kueue`. For an open requirement: a
question to the maintainers.
