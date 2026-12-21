---
name: Errata (the model is wrong about Kueue)
about: Report one place where the TLA+ model does not match the Kueue code, with proof.
title: "[errata] tla-plus/<Spec>/<Spec>.tla: <short summary>"
labels: bug
---

<!--
Report one wrong fact in each report. The Kueue code is the truth: if a KEP,
the docs or the wiki disagree with the code, the code wins.

A wrong fact can be:
- an action that allows a step that Kueue cannot do, or forbids a step that
  Kueue can do;
- a guard, an effect or a step boundary (one write in Kueue, two actions in
  the model, or the reverse);
- a wrong "@code", "@env", "@writes" or "@not-modeled" field;
- a wrong "Origin:" of a property;
- a scope or abstraction claim in a comment.
-->

## Location

`tla-plus/<Spec>/<Spec>.tla`, operator `<Name>`, line <n>, at model commit
<commit>. Kueue ref of the model: <ref>.

## What is wrong

Quote the wrong part of the model exactly:

```tla
<the TLA+ text>
```

Tell in one or two sentences what the model says and what Kueue does.

## Proof

Show that Kueue behaves differently. Use at least one of these:

- **Code:** link the code at a fixed commit, for example
  `https://github.com/kubernetes-sigs/kueue/blob/<commit>/<path>#L<n>`, and
  quote the lines that show it.
- **Trace:** a TLC trace that the model allows and Kueue cannot do, or a
  sequence that Kueue can do and the model cannot. Give the configuration
  and the command to reproduce it.
- **Test:** a Kueue test, a merged PR, or a run that shows the behavior.

```go
<the lines of code>
```

If the code moved after the model's Kueue ref, say if the model was wrong at
its ref, or only became stale.

## Correct model

Give the change to the model: the new guard, effect, action split or
comment. If you are not sure of the correct behavior, say so.

```tla
<the corrected TLA+ text>
```

## Impact

Tell which results the error affects: the properties, the configurations
and the results table in `README.md`. Tell if a pass, a witness or a broken
configuration depended on the wrong part.

## Found during

Optional. Tell what you did when you found the error, for example a review
of a Kueue PR or the work on a feature spec.
