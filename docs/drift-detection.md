# Drift detection: find the Kueue changes that the model must follow

Status: a prototype. `hack/tools/drift/` has steps 1 to 9 of the
algorithm. Since 2026-12-21, the tool reads all its input from the
annotation fields of the model (`docs/annotations.md`): `@code`, `@env`,
`@writes` and `@not-modeled` replace the `Code:` lines, `sinks.yaml` and
`baseline.yaml`. The sections below keep the first design for its
reasons; where they name those files, read the fields. All six milestones
are done: the annotation fields are the strict format, `make check` runs
`make lint` in strict mode, the validation on past data is in
"Validation before use", and `make drift PR=<n>` and the nightly job are
in "Modes". The automatic bump of the pin did not run on GitHub yet.
See "The prototype". This is the detailed design of layer 1 in
`docs/conformance.md`.

## The problem

The model describes Kueue at one pinned ref (see `README.md`). Kueue changes
every day. When a change touches code that the model describes, the model
can become wrong, and a clean TLC run then says nothing about Kueue.

A person or an agent cannot read all upstream PRs. The tool in this file
finds the few changes that need attention. It is a deterministic program,
not an AI agent: it gives the same report for the same input. An agent or a
person reads the report and decides what each change means (see "Triage").

## The idea in one paragraph

Each model action has a `Code:` comment that names Go functions. These
functions are the entries. The tool finds all Kueue functions on a call
path from an entry to a write of the state that the model tracks (a sink).
It compares these functions between two refs. If a function on such a path
changed, the action needs attention. The tool also searches in the reverse
direction: it finds code that writes the tracked state but is not on a
path from any entry. That code is a new path that the model does not know.

## Terms

| Term | Meaning |
|---|---|
| Entry | A Go function that a `Code:` line names. |
| Sink | A call that changes the state that the model tracks: an API write, a change of the scheduler cache, or a change of the queues. |
| Path | A chain of calls from an entry to a sink. Calls through interfaces, closures and `go` statements count. |
| Watched set | All Kueue functions on a path from one entry to a sink. |
| Base ref | The ref that the model pins. |
| Head ref | The ref to compare: `upstream/main`, or the head of a Kueue PR. |
| Function key | The full name of a function: `sigs.k8s.io/kueue/pkg/scheduler.(*Scheduler).admit`. A move to another file or line keeps the key. |

## Inputs

1. The `@code` and `@env` fields in `tla-plus/`.
2. The sinks: the `@writes` fields.
3. The known writers and the packages out of scope: the `@not-modeled`
   fields (see "Reverse search").
4. Two Kueue source trees: the base ref and the head ref.

### The format of `Code:` lines

`docs/annotations.md` replaces this section: it defines the fields
`@code`, `@env`, `@writes` and `@not-modeled`, and `make lint`
checks them. The text below is the first proposal.

The tool can read a `Code:` line only in a strict format. Today the lines
mix function names, free text and notes in brackets. For example:

- `tla-plus/Lifecycle/Lifecycle.tla:119`: free text instead of a function.
- `tla-plus/Lifecycle/Lifecycle.tla:254`: a note in brackets after the
  path.
- `tla-plus/Controllers/Controllers.tla:551`: two line numbers in one line.

The proposed format allows one reference in each line:

```
\* Code: Scheduler.admit, pkg/scheduler/scheduler.go:1300
\* Code: workload.SetQuotaReservation, pkg/workload/workload.go:1068
\* Code: see Lifecycle!CanAdmit
\* Code: none
\* Note: reconcileDeletedWorkload runs first.
```

- `<Name>, <path>:<line>`: `<Name>` is `<Receiver>.<Method>` or
  `<package>.<Func>`. The tool finds the function in the file at `<path>`.
  The function name is the anchor. The line only helps a person.
- `see <Module>!<Operator>`: the action has the same code as another
  action. The tool follows the link.
- `none`: the step has no Kueue code (a step of the user or of the
  environment, or a model helper).
- Free text goes in a `Note:` line. The tool ignores it.

This needs a change of rule 7 in `AGENTS.md` (see "Open decisions"). When
the format is in force, `make check` fails on a `Code:` line that does not
match it.

### The list of sinks

The first version of `hack/tools/drift/sinks.yaml` has these sinks. The
names are from the pinned ref.

```yaml
# API writes. The tool matches the static callee of the call, also when the
# call goes through the interface. So a call through any client counts.
api:
  - sigs.k8s.io/controller-runtime/pkg/client.Writer: [Create, Update, Patch, Delete, DeleteAllOf, Apply]
  - sigs.k8s.io/controller-runtime/pkg/client.SubResourceWriter: [Create, Update, Patch, Apply]
# The scheduler cache: the quota that the scheduler charges.
cache:
  - sigs.k8s.io/kueue/pkg/cache/scheduler.(*Cache): [AddOrUpdateWorkload, UpdateWorkloadIfUnchanged, DeleteWorkload, ForgetWorkload, DeleteWorkloadIfUnchanged]
# The queues: the Workloads that the scheduler can pop.
queue:
  - sigs.k8s.io/kueue/pkg/cache/queue.(*Manager): [AddOrUpdateWorkload, AddOrUpdateWorkloadWithoutLock, RequeueWorkload, DeleteWorkload, DeleteAndForgetWorkload, UpdateUnadmittedWorkload, RemoveUnadmittedWorkload]
```

When the model gets a new variable, add the sinks that change it. When
Kueue renames a sink, the tool reports the sink as missing at the head ref.

## The algorithm

The tool runs these steps for each run.

1. **Read the entries.** Parse all `Code:` lines. Follow the `see` links.
   Make a list of (model action, function key).
2. **Check the entries at the base ref.** For each entry, the file exists,
   the function exists in the file, and the line is inside the function.
   An error here is an errata in the model. The tool reports it and stops.
3. **Load the code.** Load the Kueue packages at the base ref and at the
   head ref with `golang.org/x/tools/go/packages`. Load full syntax only for
   the packages of `sigs.k8s.io/kueue`. Load only the types of the other
   packages. Leave out the test files.
4. **Build the call graph.** Build SSA for the Kueue packages with
   `go/ssa`. Build the call graph with
   `golang.org/x/tools/go/callgraph/vta`, so that calls through interfaces
   (for example `GenericJob`) resolve to the Kueue types. A call into a
   package outside Kueue is a leaf. A closure belongs to the function that
   contains it.
5. **Find the watched set.** For each entry, find all Kueue functions that
   the entry reaches and that reach a sink. These functions are on a path.
   Keep one shortest path for each function, for the report.
6. **Make a hash of each function.** Take the AST of the function
   declaration. Remove the comments. Print it with `go/printer`. Make a
   SHA-256 of the result. A change of a comment or of the formatting does
   not change the hash. The hash of a function includes its closures.
7. **Compare.** For each function in the watched sets of both refs, compare
   the hashes. Also compare the sets: a function can join or leave a
   watched set, and a sink can join or leave a path.
8. **Reverse search.** At the head ref, find all Kueue functions that call
   a sink directly. Remove the functions in a watched set. Remove the
   functions in the baseline. The rest are new writers that no model
   action covers.
9. **Write the report** (see the next section). The exit code is 1 if the
   report has an item at the high level. Else it is 0.

### Levels

| Level | Condition | Action |
|---|---|---|
| Error | A `Code:` line is wrong at the base ref. | Fix the model first. |
| High | An entry changed, is missing, or moved to another package. A new sink joined a path. A new writer appeared (reverse search). | Attention required. |
| Medium | A function on a path changed, or joined or left a path. | Attention suggested. The report shows the path. |
| Low | A function that an entry reaches but that does not reach a sink changed. | Log only. |

### The report

The tool writes Markdown. Each item names the model action, the level, the
path, and the commits between the refs that changed the function
(`git log --format=%h\ %s <base>..<head> -L :<func>:<file>`). An example:

```
## Reserve (tla-plus/Lifecycle/Lifecycle.tla:218)

MEDIUM  workload.SetQuotaReservation changed
  path: Scheduler.admit -> Scheduler.prepareWorkload
        -> workload.SetQuotaReservation -> [api] SubResourceWriter.Apply
  commits: abc1234 Use SSA for the admission patch

## New writers

HIGH  sigs.k8s.io/kueue/pkg/controller/foo.(*Reconciler).Reconcile
  calls [api] SubResourceWriter.Patch
  no model action covers it. Add a model action, or add it to the baseline.
```

## Modes

| Mode | Base | Head | When | Use | Command |
|---|---|---|---|---|---|
| Ref bump | The pinned ref | `upstream/main` | Weekly, or before a planned bump | Make the list of model changes for a bump. | `make drift` |
| PR | The merge base of the PR | The head of the PR | When a Kueue PR opens or changes | Before a review: which model actions the PR touches. | `make drift PR=<n>` |
| Nightly | The pinned ref | `main` | Each night in CI | Show how far the model is behind Kueue. Bump the pin if the report is safe. | `.github/workflows/drift.yml` |

The PR mode uses the same program with other refs. The first design also
gave the reviewer a list of the model rules that the PR can break. That
part is not built: the report names the steps, and the rules of a step
are in its spec.

### The PR mode

`make drift PR=<n>` does these steps:

1. Fetch `main` and `refs/pull/<n>/head` from `KUEUE_URL` (default
   `https://github.com/kubernetes-sigs/kueue.git`) into the repository
   `KUEUE`. The fetch writes only `FETCH_HEAD`: it adds no branch and no
   tag.
2. Use the merge base of the PR and `main` as the base, and the head of
   the PR as the head. So the report shows only the changes of the PR, also
   when `main` moved after the pinned ref.
3. Resolve the `@code` fields at the pinned ref, as in the other modes.

A PR that is based on an old commit of `main` also shows the changes of
`main` between that commit and the pinned ref. Rebase the PR, or read the
commits of each item. `make drift` fails if the report has a HIGH item.

### The nightly job

`.github/workflows/drift.yml` runs each night at 04:00 UTC, and on a
manual run (`workflow_dispatch`). A manual run takes two optional inputs:
a PR number (then it runs the PR mode, without a bump) and `dry-run`.
The job `drift`:

1. Clones `main` of `kubernetes-sigs/kueue` (a bare clone with the full
   history, about 140 MB), because the report lists the commits of each
   change.
2. Runs `make drift` with `DRIFT_SCOPE=` (the runner has no systemd
   session of the user).
3. Adds `drift-report.md` to the job summary, and uploads it as the
   artifact `drift-report`.

A HIGH item gives a warning, not a failure. The reason: the nightly job
compares `main` with the pinned ref, so a HIGH item stays until a person
bumps the pin. A failure would repeat each night, and a person stops
reading a check that always fails. The job fails only if the tool cannot
make the report, for example if the build of the Kueue source fails. The
job opens no issue and writes nothing to `kubernetes-sigs/kueue`.

A manual run of the report passed on 2026-12-24, before the bump steps
existed
(<https://github.com/reruno/kueue-math-model/actions/runs/51547205566>).
The bump steps did not run on GitHub yet.

### The automatic bump of the pin

If the report is safe, the same workflow bumps the pin to Kueue `main`.
Safe means all of these:

- The report has no HIGH and no ERROR item. A MEDIUM or a LOW item does
  not stop the bump: the function on the path changed, but the step
  that calls it did not.
- No default of a feature gate changed between the two refs
  (`hack/gate-changes.sh`). The model uses the gate defaults of the pin
  (`README.md`, "Feature gates"), and the drift tool does not see a new
  default (see "Limits"). The script compares the `Default` of the last
  version spec of each gate. A new spec with the same default, for
  example a lock at GA, does not count. A new or a removed gate does not
  count, because the drift tool sees the code that reads it. In the 8
  weeks of "Validation before use", 4 gates changed their default, in 3
  of the 8 windows.
- `make lint LINT_FLAGS=-strict` passes at the new pin: each `@code`
  field resolves.
- `make findings` passes.
- The full mode of TLC passes with the new pin: all configurations,
  also the long ones, as `make check-ci MODE=full` before a bump by hand.
  The deep configurations are not a condition (see "The deep mode of
  TLC").

The steps:

1. The job `drift` writes the new pin with `hack/bump-pin.sh <sha>`, and
   runs the lint and the findings check. If all pass, it gives the change
   to the next jobs as a patch (the output `patch`).
2. The jobs `configurations` and `tlc` run the full mode of TLC with the
   matrix of `.github/workflows/check.yml` (`make ci-matrix`): one job for
   each correct configuration, and the small configurations in groups.
   The two workflows run TLC with the same composite action
   (`.github/actions/tlc`). Each job applies the patch first.
3. The job `bump` applies the patch and commits it as
   `github-actions[bot]`, with the title "Pin Kueue <short sha>". It
   pushes the commit to `main` with `GITHUB_TOKEN`. Only this job has
   `permissions: contents: write`.

Why the TLC checks run in a matrix, not in one job: the full mode on a
runner with 4 CPUs is the sum of all runs, and the liveness runs take
long. In one job, the sum can pass the limit of 6 hours for one job. In
the matrix, the time is the time of the longest configuration, as in the
check workflow. The matrix has about 66 jobs, and GitHub runs 20 jobs of
the account at a time, so the run can wait for other runs. The bump changes only comments and links, so a TLC failure
means that `main` fails also without the bump.

### The deep mode of TLC

Each night, the workflow also runs the deep mode of TLC on `main`
(`README.md`, "The time of a CI job"). The deep configurations combine
the features that the split parts check only in pairs, for example the
deactivation by the user together with three Workloads at quota 3. Each
of them takes hours.

1. The job `deep-configurations` lists them (`make ci-matrix MODE=deep`).
   Only the nightly run (`schedule`) starts it.
2. The jobs `deep` run one deep configuration each, on
   `ubuntu-24.04-arm`, with a limit of 350 minutes. The TLC step has a
   limit of 340 minutes: a step that reaches its limit fails, and the job
   then uploads the TLC log. A job that reaches its own limit is
   cancelled and uploads nothing.

The jobs `deep` do not wait for the drift report, and the job `bump` does
not wait for them. So a deep configuration never stops or delays the bump:
the full mode stays the check of the bump. A failed deep configuration
fails its own job, and the job uploads the TLC log as the artifact
`tlc-deep-log-<n>`. The run of the workflow then shows a failure, also
when the bump passed. The concurrency group `drift` keeps the next run
in the queue until the deep jobs end. To check a change to a deep
configuration, run `make check-ci MODE=deep` (`check.yml` with the mode
`deep`).

Why the workflow runs the checks itself: a push with `GITHUB_TOKEN`
starts no other workflow, so the check workflow does not run on the bump
commit.

If a condition is false, the job writes a warning and the reason to the
job summary, and does not bump. A failed TLC configuration fails its own
job, as in the check workflow, and the job `bump` then only writes the
warning.

Idempotence and races:

- If the pin already is Kueue `main`, the job writes "Nothing to do" and
  stops.
- All jobs check out the same commit of this repository (`github.sha`).
  The job `bump` pushes `HEAD:main`. If a person pushed to `main` during
  the run, the push is not a fast-forward and fails. The job then writes
  a warning, and the next night tries again from the new `main`. If the
  push fails for another reason, the job fails.
- The workflow has a concurrency group, so two runs do not bump at the
  same time.
- A manual run with `dry-run`, or a manual run from a branch other than
  `main`, makes the commit but does not push it.

To bump the pin by hand, run `hack/gate-changes.sh <old> <new>` and
`make drift HEAD=<new>`, triage the report, then run
`hack/bump-pin.sh <new>` and `make check-full`. `hack/bump-pin.sh`
replaces the old sha in each file that Git tracks, and the date in
"(main, <date>)". It stops if a link at the pin names a file or a folder
that is not at the new sha (for example the folder of KEP-10076). Both
scripts read the Kueue repository `KUEUE` (default `../kueue-main`).

## Reverse search and the baseline

On the first run, the reverse search finds many writers that the model does
not cover, because the model covers only a part of Kueue (for example, no
MultiKueue and no TAS). Put each such writer in
`hack/tools/drift/baseline.yaml` with a reason:

```yaml
- func: sigs.k8s.io/kueue/pkg/controller/admissionchecks/multikueue.(*wlReconciler).Reconcile
  reason: MultiKueue is outside the model (see docs/roadmap.md).
```

After that, the reverse search reports only new writers. When the model
grows to cover a feature, remove its writers from the baseline.

## Triage

The tool says what changed. A person or an agent decides what the change
means. For each item in the report:

1. Read the diff of the function.
2. Put the change in one class:
   - **No change of behavior**, for example a refactor or a log line. Update
     the `Code:` line if the function moved or got a new name.
   - **A change of behavior inside the model.** Update the spec, its
     comments and the `.cfg` files. Run `make check`. Write an errata
     report or a finding if necessary.
   - **Outside the model.** Add a writer to the baseline, or write a note
     in the report.
3. When all items are done, change the pinned ref in `README.md` and run
   `make check`.

Count the items of each class for each bump. If the class "a change of
behavior" is often empty, the sinks are too wide. If an errata report later
shows a change that the tool did not report, the sinks or the entries are
too narrow.

## Where the code lives

The layout follows the convention of Kueue for helper programs. Kueue keeps
them in `hack/tools/<name>/` (for example `hack/tools/metricsdoc/main.go`
and `main_test.go`). They are in a separate Go module
(`hack/tools/go.mod`), so that their dependencies stay out of the main
module. A `make` target builds each program into `bin/`.

- `hack/tools/go.mod`: the module
  `github.com/reruno/kueue-math-model/hack/tools`. Its only large
  dependency is `golang.org/x/tools`.
- `hack/tools/drift/main.go`, `main_test.go`, `sinks.yaml`,
  `baseline.yaml`: the program, its tests and its data. The program does
  not import Kueue. It loads Kueue from a source tree with `go/packages`.
- Do not use `tools/`: it is gitignored, because `make tools` downloads the
  TLA+ jar there.
- `make drift KUEUE=<kueue-repo> HEAD=<ref>`: the target extracts the
  Kueue source at each ref with `git archive` into
  `~/.cache/kueue-drift/trees/<sha>` (no Git worktrees, no change in the
  Kueue repository). It keeps the trees for the next run. It runs the tool
  and writes `drift-report.md` (gitignored). The base is the ref in
  `README.md`.
- The CI of `reruno/kueue-math-model` runs the nightly mode. It opens
  nothing upstream.

## The prototype

Run it from the root of this repository:

```sh
make drift                      # the pinned ref against upstream/main
make drift BASE=<sha> HEAD=<sha> # any two refs, for example past data
make drift-test                 # the unit tests of the tool
```

The prototype differs from the design in these points:

1. It reads the `Code:` blocks in the current format. It finds each
   `<Name>, <path>[:<line>]` in a block, also on the continuation lines. A
   short path (`scheduler.go:1432`) uses an earlier full path in the block,
   or the only file in the tree with that name. If the name is not declared
   in the file, but the line is inside a function, the tool watches that
   function (status `callsite`). A block that starts with `none` can name
   code outside Kueue (status `external`).
2. A closure is a node of its own in the graph. The tool follows a call
   into a closure only after it reaches the function that creates the
   closure. Without this rule, a helper that runs closures (for example
   `routine.Wrapper.Run`) connects all its callers, and each watched set
   has about 540 functions.
3. If Kueue gives a function to code outside Kueue (for example
   `wait.UntilWithContext(ctx, s.schedule)`), the tool counts the function
   as called.
4. `sinks.yaml` also has the scope of the model: `outside` lists the
   packages that the model does not cover, and `inside` lists the
   exceptions.
5. The hash ignores empty lines and indentation, because `go/printer`
   prints a removed comment line as an empty line. It also ignores the
   statements that only log, record a metric or send an event (`quiet` in
   `hack/tools/drift/source.go`): a call of `Info` or `Error` on a
   logger, the assignment of a logger, a call into the `metrics` package,
   and `Eventf` of a recorder. These statements change no fact of the
   model. The check uses names only, because the tool hashes the source
   without types. The hash also uses the package path in place of the
   import name (`importNames`), so a rename of an import alias does not
   change the hash.
6. An ERROR item does not stop the tool, and it does not change the exit
   code.
7. The report starts with the list of the commits behind the HIGH and
   MEDIUM items, with the number of steps of each commit. A person triages
   each commit one time. A commit is in the list only if it changed the
   hash of the function: `git log -L` also finds the commits that changed
   only a comment or a log line of the function, and the tool removes
   them.
8. A `@code` function that exists at neither ref is not compared, and the
   header counts it. This happens on past data: the links resolve at the
   pinned ref, and a function that moved to another package after the
   range exists at neither ref of the range.

The first run on past data: base `e6bf1d141` (2026-12-06), head the
pinned ref, 301 commits.

| Level | Distinct functions |
|---|---|
| ERROR | 1: the reference `syncJob, job_controller.go:1199` in `Controllers!JobInactive` names the Kubernetes Job controller, but the block does not start with `none`. |
| HIGH | 15 entries changed. New writers: 0. |
| MEDIUM | 16 functions on a path changed or joined a path. |
| LOW | 13 |

Examples:

- HIGH: `workload.IsAdmissible` changed in kubernetes-sigs/kueue#21023. The
  model already follows this change (`Controllers.tla`, `Admissible`).
- MEDIUM: the refactor kubernetes-sigs/kueue#20429 split
  `JobReconciler.ensureOneWorkload` into smaller functions. The tool
  reports each new function as "joined a path". This is the class "no
  change of behavior" of the triage.

Gaps that the first run shows:

- The queue sinks are only the methods of `queue.Manager`. The entries
  inside the queue (for example `ClusterQueue.PushOrUpdate`) have no path
  to a sink, so the tool watches only the entry itself.
- The reverse search found 15 writers that no action covers.
  `hack/tools/drift/baseline.yaml` lists them with a draft reason. One of
  them is `WorkloadReconciler.handleCreate`: the model starts with each
  Workload in the queue and has no action for the creation.
- The validation on past data is in "Validation before use".

## Memory and time

The tool loads one ref at a time (`drift index`) and writes the hashes and
the watched sets to a JSON file. `drift report` compares two files. The
measurements on a laptop (2026-12-21, Kueue at the pinned ref):

| Step | Time | Memory |
|---|---|---|
| `drift entries`, `drift index` without `-graph` | 0.2 s | 20 MB |
| `drift index -graph`, first run for a ref | 35 to 95 s | 2.2 GB peak for the scope (`go list -export` compiles the dependencies) |
| `drift index -graph`, the build cache is warm | 2 to 3 s | 600 MB |
| `drift report` | under 1 s | small |

To keep the cost low:

- Load full syntax only for the Kueue packages (step 3). The dependencies
  come from export data.
- `make drift` runs each step with `GOMEMLIMIT=1800MiB`, `GOMAXPROCS=4`,
  `go build -p=2`, and in a `systemd-run` scope with `MemoryMax=2500M` and
  no swap. If the step needs more, the kernel stops only that step.
- Set `GOTMPDIR` to a folder on disk. On a machine where `/tmp` is a tmpfs,
  the temporary build files of `go list -export` (about 2 GB) use RAM.

## Limits

1. **The call graph is not exact.** VTA can add calls that cannot happen,
   which adds noise. It misses calls through `reflect` and through
   functions that Kueue keeps in maps, which leaves gaps.
2. **Code outside Kueue is a leaf.** A change in `controller-runtime` or in
   the API server (for example, a change of the cache or of the patch
   semantics) is not seen.
3. **A change of data is not seen.** A new default in the API, a changed
   constant, or a new feature gate state can change the behavior without a
   change in a watched function. Layer 3 (traces) catches these.
4. **A changed hash does not mean a changed behavior.** A rename of a local
   variable changes the hash. The triage removes this noise.
5. **The tool does not say if the model is correct.** It only says which
   part of the model to examine again.

## Validation before use

The first plan compared the report with the errata reports in `errata/`.
That does not work: the 35 errata reports are mistakes of the model at
one pin, not changes of Kueue. Only one of them names a commit in the
range below (#18397). So the validation (2026-12-24) uses the
Kueue history and the history of the model as the reference.

Method:

1. Take the first-parent commits of Kueue main from 2026-10-27 to the
   pin of 2026-12-21 (`1c6106b6`): 1245 commits in 8 windows of one
   week. Also take the window of the pin bump to `e79c27d2` (43 commits).
2. Run `make drift BASE=<start> HEAD=<end>` for each window, with the
   model at the pin `1c6106b6`.
3. Read the titles and the diffs of the 226 commits that change Go code
   (not tests) in the modeled packages. Put each commit in one class:
   - M: the model must change. There are 3:
     kubernetes-sigs/kueue#18397, #19219 and #21023.
   - A: a refactor that changes the `@code` fields or the paths, for
     example #19384, #20175, #20251 and #20429. There are 10.
   - R: a change in a modeled step that keeps the modeled behavior, for
     example #20069, #20914 and #21325. There are 10.
   - Noise: the rest. Most are TAS, DRA, MultiKueue, Fair Sharing,
     preemption limits, partial preemption, metrics and logs.
4. Compare the classes with the "Commits" table of each report.

Results with the tuning below:

| Window (start) | Commits | Flagged commits | HIGH functions | MEDIUM functions | M caught |
|---|---|---|---|---|---|
| 2026-10-27 | 137 | 9 | 13 | 8 | - |
| 2026-11-03 | 108 | 6 | 12 | 28 | - |
| 2026-11-10 | 161 | 9 | 13 | 6 | #18397 |
| 2026-11-17 | 213 | 16 | 20 | 31 | - |
| 2026-11-24 | 225 | 17 | 28 | 31 | #19219 |
| 2026-12-01 | 169 | 8 | 17 | 27 | - |
| 2026-12-08 | 146 | 7 | 6 | 3 | - |
| 2026-12-15 | 86 | 7 | 9 | 4 | #21023 |
| Pin bump, 2026-12-21 | 43 | 3 | 3 | 1 | - |

- Recall: the reports flag all 3 commits of class M, and all 20 commits
  of the classes A and R. The tool missed no relevant commit.
- Noise: the reports flag 79 commits. 23 of them are relevant (M, A or
  R), and 56 are noise. That is 6 to 17 flagged commits each week, with
  a median of 8.5.
- The target "at most a few actions each week" is not met. The unit of
  the triage is the commit, not the action: a person reads 6 to 17
  commit titles each week, and most of them are clearly out of scope.

Tuning:

1. The tool skips a `@code` function that is at neither ref, and counts
   it in the header. Before, a function that moved to a new package gave
   a HIGH item "entry missing" in each old window: the first window had
   40 HIGH functions, not 13.
2. The hash leaves out the statements that only log, record an event or
   change a metric. This removed 5 HIGH and 2 MEDIUM functions in the
   window of 2026-11-17, and 1 HIGH and 2 MEDIUM functions in the first
   window.
3. The "Commits" table keeps only the commits that change the hash of
   the function. Before, `git log -L` also gave the commits that changed
   only a log line or a comment.
4. A `@not-modeled` function counts as a writer if it writes through a
   helper. Before, two functions were always reported as stale.

5. The hash uses the package path in place of the import name: the
   alias, or the last element of the path for an import without an
   alias. Before, a change of an import alias (#20590, for example
   `"k8s.io/apimachinery/pkg/api/meta"` to `apimeta`) changed the hash of
   each function that used the alias. The tool has no types, so it does
   not find the name of a package whose package clause differs from the
   last element of its path. Such a selector keeps its name, as before.

The effect of step 5 (2026-12-24). The runs used the model at the pin
`e79c27d2`, so the numbers differ from the table above, which used the
model at `1c6106b6`. Each window ran with the tool before and after the
change:

| Window (start) | Flagged commits | HIGH functions | MEDIUM functions | LOW functions |
|---|---|---|---|---|
| 2026-12-01 | 8 to 7 | 17 to 17 | 27 to 26 | 73 to 68 |
| The 8 other windows | no change | no change | no change | no change |

In the window of 2026-12-01, #20590 left the "Commits" table, and
`ClusterQueueReconciler.updateCqStatusIfChanged` left the MEDIUM items.
The tool flagged no other commit, so the recall did not change.

## Milestones

1. Change rule 7 and all `Code:` lines to the strict format. Add the
   format check to `make check`.
2. Build steps 1, 2, 6 and 7 for the entries only (no call graph). This is
   the simple version of layer 1. It already finds changed and missing
   entries.
3. Add the call graph, the sinks and the medium and low levels (steps 3 to
   5).
4. Run the validation on past data. Change the sinks until the noise is
   low.
5. Add the reverse search and the baseline (step 8).
6. Add the PR mode and the nightly CI job.

## Open decisions

1. Accept the strict format of `Code:` lines, and change rule 7 of
   `AGENTS.md`.
2. The depth of the paths: no limit (recommended, because the sinks already
   limit the set), or a fixed depth.
3. The sinks for the Job side: the model tracks `suspended`, `running` and
   `jobDone`. The Job writes go through the same client, so the API sinks
   cover them. Decide if the tool must also look at the type of the
   written object, to tell a Workload write from a Job write.
4. The PR mode: run it only on PRs that the developer reviews, or on all
   open Kueue PRs.
