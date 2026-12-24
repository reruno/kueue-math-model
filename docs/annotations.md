# Annotations: the link between the model and the Kueue code

Status: in use. `Controllers` and `ElasticJob` have the fields, and
`Lifecycle` (the contract) has none.
`make check` runs `make lint` in strict mode. The drift tool reads all its
input from the fields: it has no configuration file.

## Why the model needs this

The model is a second description of what Kueue does now. TLC examines all
orders of events in this description and finds the edge cases that tests
miss. A result of TLC is true for Kueue only if the model matches the code.

The maintainer of the model works on the logic: the steps, the guards and
the rules. The maintainer does not read the Go code for each change. So the
link between the model and the code must be in a form that a tool can
check. The annotation fields are this form. Three tools use them:

| Tool | Question | When |
|---|---|---|
| `make lint` | Is each link from the model to the code correct now? | Each change of the model. |
| `make drift` | Which linked code changed in Kueue since the pinned ref? | Each week, each Kueue PR, each night. |
| `make coverage` | Which Kueue code changes the state of the model, but no step of the model covers it? | Each ref bump. |

## Only the code-level spec links to the code

The model has two levels (see `docs/roadmap.md`):

- `Lifecycle` is the contract. It tells what Kueue must guarantee.
- `Controllers` describes how the code does it. It refines the contract
  (`Contract == INSTANCE Lifecycle`), and TLC checks the refinement.

The link to the code belongs only to the level that describes the code. A
contract has no fields. So each Kueue function is named in one place only,
and no field must point from one step to another step.

The linter finds the contract by itself: a spec that another spec
instantiates is a contract. If a contract has a field, the lint fails.

## The three parts of a code-level spec, and their fields

1. **Facts (the variables).** For example `reserved[w]` is the condition
   `QuotaReserved=True` of the Workload. Field: `@writes`. It tells which
   Go calls change the fact.
2. **Steps (the actions).** For example `Reserve(w)`: the scheduler
   reserves quota. Each step has `@code` (Kueue does it) or `@env` (an
   actor outside Kueue does it).
3. **The border.** Kueue code that changes a fact of the model, but that
   the model does not have as a step on purpose. Field: `@not-modeled`,
   with the reason.

```
            @writes                      @code / @env
  Kueue code ───────────> fact <──────── step ──────────> Kueue function
                            ^                             or an actor outside Kueue
                            │ @not-modeled: this code changes
                            │ the fact, and the model leaves it out
```

## How a field names Go code

A field names a Go function by its package path and its name, as
`go doc` does:

| Go code | Name in a field |
|---|---|
| `func (s *Scheduler) admit(...)` in `pkg/scheduler` | `pkg/scheduler.Scheduler.admit` |
| `func Evict(...)` in `pkg/workload` | `pkg/workload.Evict` |
| `func patchStatus(...)` in `pkg/workload/patching` | `pkg/workload/patching.patchStatus` |

The package path is relative to the Kueue repository. A field has no file
and no line number:

- Go allows only one function with a name in a package, and only one method
  with a name on a type. So the name always points to exactly one function.
- A line number goes out of date with each change above the function, and a
  file name goes out of date when the function moves to another file. Then
  the lint fails although nothing important changed. With the package path,
  the lint fails only when the function gets a new name or moves to another
  package. Then a person must examine the step.
- When a person needs the location, the tools print the current file and
  line (for example, the drift report does this).

## The fields

All fields have the form `\* @<field>: <value>`, one field on each line,
in a line comment (`\*`). TLC ignores comments, so the fields do not change
the model. All other text stays prose. Put free text about a step in a
`Note:` line.

### `@code`: the Kueue function that does this step

```tla
\* The scheduler reserves quota and writes the admission.
\* @code: pkg/scheduler.Scheduler.admit
\* @code: pkg/scheduler.Scheduler.assumeWorkload
\* Note: cache.AddOrUpdateWorkload runs before the patch.
Reserve(w) == ...
```

- What it says: "Kueue does this step in this function".
- What the tools do: the lint makes sure that the function exists at the
  pinned ref. The drift tool watches the function and all code on its paths
  to a write. If one of them changes in Kueue, the drift report names this
  step.
- Name the declared function, not a call inside it. To point to one call,
  name the function that contains it, and write the call in a `Note:` line.
- Use one line for each function. If a step uses two functions, write two
  lines.
- A guard (for example `Fits`) can also have `@code`. The drift tool then
  watches it too.

### `@env`: a step that Kueue does not do

```tla
\* @env: user: the user writes spec.active.
Reactivate(w) == ...

\* @env: kubernetes: the Job controller creates a Pod (Controller.manageJob).
PodStart(w) == ...

\* @env: model: the run ends; TLC needs a step that stutters.
Terminate == Done /\ UNCHANGED vars
```

- What it says: "no Kueue code does this step". The model describes Kueue
  together with the world around it, and `@env` marks the world. The actor
  is one of:
  - `user`: a person or a client writes an object.
  - `kubernetes`: another part of Kubernetes: the Job controller, the
    kubelet, the garbage collector.
  - `api-server`: a behavior of the API server, for example an error or a
    timeout.
  - `model`: a step that only the model needs.
- What the tools do: the drift tool does not search Kueue code for this
  step. For a person, these fields list the assumptions of the model about
  the world. If Kubernetes changes, these are the steps to examine.

### `@writes`: the Go calls that change a fact

```tla
VARIABLES
    \* The Workload object in the API server.
    \* @writes: api kueue.x-k8s.io/Workload
    count, active, reserved,
    \* The scheduler cache.
    \* @writes: call pkg/cache/scheduler.Cache.AddOrUpdateWorkload
    \* @writes: call pkg/cache/scheduler.Cache.DeleteWorkload
    cache,
    \* @writes: none: the model tracks the patch that is in flight.
    inflight,
```

- What it says: "only these Go calls change these variables". There are
  three forms:
  - `api <group>/<Kind>`: an API write (create, update, patch, delete,
    apply, also of the status) of an object of this kind. The core group is
    `core` (`api core/Pod`).
  - `call <package path>.<Type>.<Method>`: a call of a Go method, for state
    in memory such as the scheduler cache and the queues.
  - `none: <reason>`: no Kueue code writes the variable. It is a fact of
    the model only.
- Where: in the VARIABLES block, after the comment that starts a group, and
  directly before the variables of the group. The fields apply to all
  variables until the next comment line at the indentation of the
  variables.
- What the tools do: the lint makes sure that each variable has a
  `@writes`, that the kind exists in the Kueue source (`apis/` and
  `vendor/`), and that the method exists. The drift tool uses these calls
  as the end of each path (the sinks). For `api`, the tool knows the write
  methods of the controller-runtime client. A write counts only if the
  written object is of a kind that a `@writes: api` field names, or if the
  tool cannot tell the kind (for example an unstructured object, or a
  `client.Object` that a caller gives). So a write of a Cohort status is
  not a sink.

### `@not-modeled`: Kueue code that the model leaves out on purpose

```tla
\* @not-modeled: pkg/controller/core.WorkloadReconciler.handleCreate:
\*       Init puts each Workload in the queue. The model has no step for
\*       the creation of a Workload.
\* @not-modeled: pkg/controller/tas: the model has no TAS.
```

There are two forms:

- `<package path>.<Func>` or `<package path>.<Type>.<Method>`: one
  function.
- `<package path>`: a package and its subpackages, for a feature that is
  out of the scope of the model. The drift tool does not follow calls into
  the package. A package that a `@code` field names stays in the scope:
  `pkg/controller/jobs` is out, but `pkg/controller/jobs/job` is in.

- What it says: "this Kueue function changes a fact of the model, and the
  model does not have it as a step, for this reason".
- It is not for all code that the model does not describe. Most Kueue code
  (metrics, logs, webhooks, TAS, MultiKueue) does not change a fact of the
  model, so it needs no field. `@not-modeled` is only for code that writes
  a fact of the model. Such code is a possible gap: Kueue can change the
  state in a way that TLC never examines.
- Where: in a line comment, not in the VARIABLES block and not directly
  above an operator. The best place is after the header of the spec.
- What the tools do: the lint makes sure that the function or the package
  exists. The drift report lists each writer that no step covers and no
  `@not-modeled` field names, with a ready `@not-modeled` line. The
  maintainer then adds a step, or accepts the writer as `@not-modeled`.
  The report also lists each `@not-modeled` function that no longer
  writes a fact of the model, so that the maintainer can remove it.
  `make coverage` shows all writers of each fact and what covers them.
- This is a decision of the maintainer. An agent can propose an item, but
  the maintainer accepts it.

### Text over more than one line

`@env`, `@writes: none` and `@not-modeled` can continue on the next comment
lines. A continuation line has 2 or more spaces after `\*`. `@code` has no
free text.

## The lint rules

`make lint` runs `drift lint`. Without the Kueue source, it does only the
format checks.

| Rule | Level | Checks | Needs the Kueue source |
|---|---|---|---|
| `field-format` | error | The value of the field has the correct form. The field is known. | no |
| `field-place` | error | The field is in a line comment and in the correct place. | no |
| `action-anchor` | error | Each action of a code-level spec has `@code` or `@env`. | no |
| `variable-writes` | error | Each variable of a code-level spec has `@writes`. | no |
| `contract-field` | error | A contract has no fields. | no |
| `legacy` | warning | The line is an old `Code:` comment. | no |
| `code-name` | error | The function of `@code`, `@writes: call` or `@not-modeled` exists in its package. | yes |
| `writes-api` | error | The kind of `@writes: api` exists. | yes |

An action is an operator that a next-state operator reaches and that
changes a variable: on each path of operator references from an operator
whose name ends in `Next` (`Next`, `ElasticNext`), it is the first
operator with a primed variable or `UNCHANGED`. A helper inside an action
needs no field.

The result on 2026-12-21, after the migration: `Controllers` has 34
actions and 22 variables, and all of them have fields. `make lint` reports
0 problems.

## Who does what

| Work | The maintainer | An agent | A tool |
|---|---|---|---|
| The logic: steps, guards, rules, the contract (`Lifecycle`) | decides | proposes | TLC checks |
| The scope: `@env` actors and `@not-modeled` items | decides | proposes | the lint checks the names |
| The links: `@code`, `@writes` | reviews in the PR | writes and updates them | the lint checks them |
| A change in Kueue | decides on a change of logic | does the triage of the drift report | `make drift` finds it |

## Plan

### Phase 0: the format and the linter (done)

- This document.
- `drift lint` and `make lint`, with tests.
- The drift tool reads `@code` and `@env`.

### Phase 1: reuse the contract steps (done, 2026-12-21)

A step of `Controllers` that does what the `Lifecycle` step does now
reuses it: `Contract!Step(w)`, then `MarkWrite(w)` if the step writes
the Workload, then `UNCHANGED codeVars` (the variables that `Lifecycle`
does not have, except `stale`).

| Step | Result | Reason |
|---|---|---|
| `Evict`, `Deactivate`, `Reactivate`, `DeleteWorkload`, `FailToStart` | reuses the contract step, plus `MarkWrite(w)` | The same guard and the same writes. |
| `DeactivateByTarget` | reuses `Contract!Deactivate`, plus the guards `dt[w]` and `~finished[w]` | The same write. |
| `StartJob`, `StopJob` | keep their own logic | They read the informer copy `JobCopy(w)` (finding 11). The override `JobReadsCurrent` does not reach the contract step. |
| `MarkFinished` | reuses the contract step, plus the guard `~deleting[w]` | The job reconciler takes the branch of `ReleaseDeleted` first. |
| `AdmitAfterChecks` | keeps its own logic | `broken-admit-inactive` replaces the guard `AdmitsOnlyActive`. The override does not reach the contract step. |
| `EvictInactive` | keeps its own logic | It also removes `DeactivationTarget`, and it runs again on an evicted Workload with `DeactivationTarget`. |
| `UnreserveOnQueueStop` (2026-12-24) | keeps its own logic, with `Contract!ClearReservation` | The code has no guard `CanUnreserve` for a slot of the elastic Job (open finding E7, override `UnreserveIfCovered`). |
| `ReleaseAfterEviction` | keeps its own logic | The guard is `JobInactive` (`status.active`), not `CanRelease` (the Pods). |

`make check` gives the same state counts as before the change.

### Phase 2: the migration to the fields (done, 2026-12-21)

1. The 56 `Code:` comments of `Controllers` are fields now. The free text
   is in `Note:` lines, without line numbers.
2. The 26 `Code:` comments of `Lifecycle` are removed. Their functions are
   in the fields of the matching `Controllers` steps.
3. `Terminate` has `@env: model`. The 22 variables have `@writes`.
4. The 15 items of `baseline.yaml` are `@not-modeled` fields after the
   header of `Controllers`. The maintainer confirmed the reasons.
5. Rules 3, 6 and 7 of `AGENTS.md` describe the reuse and the fields.
6. `make check` runs `make lint` in strict mode.

Changes of the links, on purpose:

- `Controllers!Deactivate` is `@env: user`. Before, it linked to
  `reconcileActive` through `see Lifecycle!Deactivate`. Kueue sets
  `spec.active=false` only for a `DeactivationTarget`, and that is the step
  `DeactivateByTarget`.
- `Pop`, `PreemptStale`, `AdmitAfterChecks` and `SchedulerFairness` do not
  repeat the functions of their guards (`HeadOfActiveCQ`, `PreemptDT`,
  `AdmitsOnlyActive`) or of other steps. The drift tool watches the guards
  too.
- `MarkFinished` links `JobReconciler.ReconcileGenericJob`, which was on
  `Lifecycle!JobNotDone`. Without it, the drift tool did not watch the
  steps of the job reconciler before the branches (for example
  `ensureMatchingWorkload`). The comparison of the drift reports found
  this gap.
- The variables of the Job are in two groups: the Job object
  (`api batch/Job`) and the Pods (`api core/Pod`).

### Phase 3: the tools use the fields (done, 2026-12-21)

1. The drift tool takes its sinks from `@writes`, and it examines the kind
   of the object of each API write. `sinks.yaml` is deleted.
2. The scope comes from the model: `@not-modeled: <package>` replaces the
   `outside` list, and the packages of the `@code` fields replace the
   `inside` list. 16 packages moved to `Controllers.tla`.
3. The reverse search uses `@not-modeled`. `baseline.yaml` is deleted. With
   the typed sinks, 7 of the 15 items wrote no fact of the model (for
   example the status of a Cohort or of a LocalQueue), so they are
   removed. 8 items stay.
4. `drift coverage` and `make coverage` write `drift-coverage.md`: for
   each group of sinks, the Kueue functions that write it, and the steps or
   the `@not-modeled` field that cover each one. At the pinned ref it shows
   no gap.
5. The parser of the old `Code:` comments is removed.
6. A fix in the report: before, each step showed only its first item
   without a function (LOW, "left the paths", "new sink"). Now it shows
   all of them, and the LOW items are in a collapsed block.

The comparison on the demo range (301 commits, `e6bf1d141` to the pinned
ref), with the same report code: the same HIGH and MEDIUM items. 5 LOW
items are gone, because `@writes` names 2 more queue methods as sinks
(`Manager.Heads`, `Manager.QueueAssociatedInadmissibleWorkloadsAfter`),
and the tool does not look inside a sink.

### Phase 4: trust the tools

1. Run `make drift` on 4 to 8 weeks of past Kueue commits. Compare the
   items with the errata reports in `errata/` (milestone 4 of
   `docs/drift-detection.md`).
2. Add the PR mode and the nightly run in CI.

Done when: no errata report shows a Kueue change that the drift report did
not flag, and the noise is a few items each week.

Status (2026-12-24): both steps are done. The validation on 8 weeks found
all 3 Kueue changes that needed a model change, and all 20 other relevant
commits. The noise target is not met: the report flags 6 to 17 commits
each week. The numbers are in "Validation before use" of
`docs/drift-detection.md`.

After phase 4, the next layer of conformance is the check of the behavior,
not only of the links: trace validation and test generation (layers 3 and 4
in `docs/conformance.md`). The links of this document tell those layers
which Go code belongs to which step.

## Decisions

1. The actors of `@env` are `user`, `kubernetes`, `api-server` and
   `model` (the maintainer approved them on 2026-12-21).
2. `@writes: api` names a kind, not a field. A field-level form is not
   necessary now.
3. `Controllers` reuses the contract steps (approved on 2026-12-21, done in
   phase 1).
