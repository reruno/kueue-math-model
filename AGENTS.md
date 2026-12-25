# Kueue math model: instructions for agents

This file is the main instruction file for all AI agents. `CLAUDE.md` only
imports it. The workspace `AGENTS.md` (writing style, commits, Kueue terms)
also applies when this repository is used in `kueue-workspace`.

## Purpose

The model finds logic issues in Kueue: wrong orders of events that break a
rule. It is not a proof of the Go code. Keep these two kinds of evidence
apart:

- A clean TLC run covers the reachable states of the model within the bounds
  of one `.cfg` file.
- A claim about Kueue needs a check against the pinned code and, when
  possible, a focused Go integration test.

## The main rule: upstream main is the source of truth

This is the most important rule. The model copies the code of upstream
main of Kueue (`kubernetes-sigs/kueue`) at the pinned ref. The model does
not decide what Kueue must do.

1. Model the code as it is, also its bugs. Do not fix a Kueue bug in the
   model.
2. If TLC finds a bug in the code, keep it as an open finding (rule 16).
   Fix the logic in a Kueue PR to upstream main. When the PR merges, bump
   the pin, port the logic of the fix to the model, and remove the finding.
3. If the model does not do what the code does, the model is wrong. Fix
   the model, so that it matches the code (errata).
4. If upstream says that a finding is the intended behavior, the contract
   is wrong. Fix `Lifecycle` (errata), and remove the finding.
5. Do not commit a behavior that is not in upstream main to `main`: not an
   open PR, a KEP or a design idea. Commit it to `main` only after the PR
   merges.
6. To check an open PR, a KEP or a design idea, use a design branch
   (`design/<n>-<short-name>`), not `main`. Model the design as if it
   merged: put the new code in the spec of the subsystem that it changes
   (rule 1 of "Rules for the model"). For example, if a PR changes elastic
   jobs, change `ElasticJob.tla` and `MCElasticJob.tla`. Do not make a
   separate module or folder for the PR. Mark the changed operators with
   the PR or KEP links. Never merge a design branch into `main`. When the
   PR merges, port its logic to `main` again from the merged code.

## Rules for the model

1. Follow the layout in `README.md`. Divide the model by subsystem, not by
   feature, PR or KEP. Put each subsystem in its own folder
   `tla-plus/<Subsystem>/`, for example `Lifecycle/`, `Controllers/` or
   `ElasticJob/`. The folder has the name of the spec of the subsystem
   (`<Subsystem>.tla` and `MC<Subsystem>.tla`). If new code changes the
   behavior of a subsystem (a merged PR on `main`, or a design on a design
   branch), change the spec of that subsystem. Do not make a new spec or
   folder for one feature, PR or KEP of a subsystem. Make a new folder only
   for a new subsystem.
2. Keep the protocol and its properties in `<Spec>.tla`. Put everything that
   only TLC needs in `MC<Spec>.tla`: contract overrides, broken variants,
   witnesses, the inductive start state, state constraints, symmetry.
3. Follow the three levels in `docs/roadmap.md`. `Lifecycle` is the
   contract. A lower-level or feature spec must keep the contract: check
   the refinement (`Contract == INSTANCE Lifecycle`, then
   `PROPERTY ContractSpec` with `ContractSpec == Contract!RefinementSpec`)
   and the contract invariants. `RefinementSpec` is `Spec` with
   `UNCHANGED vars` first, so that TLC checks the refinement faster
   (`docs/check-performance.md`, step 10). If a feature needs a change of
   the contract, change `Lifecycle` first, and keep all its checks
   passing. Do not give a guard that a configuration replaces the same
   name as an operator of `Lifecycle`, so that the override applies to one
   module only.
   If a step of a lower-level spec does what a contract step does, reuse
   the contract step: `Contract!Step(w)`, then the extra writes, then
   `UNCHANGED` of the other variables (see `Deactivate` in `Controllers`).
   Write the full logic of a step only where the code differs from the
   contract, so that the differences are easy to see. Do not reuse a step
   that replaces a guard with a configuration override (rule 11), because
   the override does not reach the contract step.
4. Put a module in `tla-plus/` (shared) only when a second spec uses it.
   Until then, keep the operator in the spec.
5. Model only what the current milestone needs. Generalize when a second
   feature needs it.
6. Give each variable and each constant a comment that tells which fact
   Kueue tracks. In a code-level spec, give each group of variables a
   `@writes` field: the API kinds or the Go calls that change the facts.
7. Give each action a comment that tells which Kueue event it is. In a
   code-level spec, add a `@code: <package path>.<Func>` field for each
   Kueue function of the step, or an `@env: <actor>: <text>` field for a
   step that Kueue does not do. Do not write a file or a line number: the
   tools print the location. The contract (`Lifecycle`) has no fields.
   Put Kueue code that writes a fact of the model, but has no step on
   purpose, in a `@not-modeled` field. The format is in
   `docs/annotations.md`. `make lint` checks the fields against the pinned
   ref.
8. Use one action for one status write or one controller step. If Kueue
   writes two fields in two separate API calls, use two actions. If it
   writes them in one call, use one action.
9. Derive state when you can (for example, quota usage from reservations).
   Do not keep a counter that can drift from the facts.
10. Put bounds and the checked properties in `.cfg` files. Do not hide
    scenarios with a `CONSTRAINT` that you did not document.
11. For each new property, add a variant in `MC<Spec>.tla` that breaks one
    guard, and an `MC<Spec>.broken-<name>.cfg` that uses it
    (`Op <- BrokenOp`). TLC must find a violation. Write the property that
    must fail in the first line of the configuration:
    `\* expect: <Prop>`. `make check` fails if TLC reports a different
    property. Do not put bug flags in `<Spec>.tla`. Put each guard that a
    variant replaces in its own named operator (for example `Fits`,
    `CanStart`, `CanRelease`).
12. For each important scenario, add an invariant "this never happens" in
    `MC<Spec>.tla` and an `MC<Spec>.witness-<name>.cfg`. TLC must find a
    trace. This shows that the checks are not passing only because the
    model never reaches the scenario. The first line of the configuration
    is `\* expect: <Invariant>`, as in rule 11.
13. Keep an inductive invariant `IndInv` in `<Spec>.tla` and an
    `MC<Spec>.inductive.cfg`. If a new step breaks it, add the missing lemma.
    Keep a broken configuration that shows that a lemma is necessary.
14. Give each property an `Origin:` comment: upstream intent, observed
    behavior, or a model assumption.
15. Keep TLC deadlock checking on for correct configurations. Model the
    expected terminal state as a step that stutters (see `Terminate`).
16. Model the code, also where it breaks the contract. If the code breaks
    the contract, it is an open finding:
    - Put the code behavior in a named operator in `<Spec>.tla`, and list
      the finding in the header comment. If the finding needs an event
      outside Kueue (for example, an API error), use a constant that
      enables the event.
    - Add a contract override in `MC<Spec>.tla` that turns the finding off,
      or set the constant to `FALSE`. The correct configurations do this,
      so that they check all other orders of events.
    - Add an `MC<Spec>.finding-<name>.cfg` without the override. TLC must
      find a violation. If it passes, Kueue or the model changed. The first
      line of the configuration is `\* expect: <Prop>`, as in rule 11.
    - Write a finding report (see "Reports: errata and findings").
    - Add the finding to `hack/check-findings.sh`. `make findings` checks
      that each correct configuration turns it off, and that only its own
      finding configuration keeps it on.
    - When the fix merges in upstream main, bump the pin, port the fix to
      the model, and remove the override, the finding configuration and
      the finding in `hack/check-findings.sh`.
      If upstream says that the behavior is intended, fix the contract
      instead (see "The main rule").

## Before you encode Kueue behavior

1. Read the wiki page for the area in the Kueue LLM wiki
   (<https://github.com/reruno/kueue-llm-wiki>, folder `wiki/`; in the
   workspace, `kueue-llm-wiki/wiki/`). For example:
   `elastic-jobs.md`, `admission.md`, `scheduler-internals.md`.
2. Read the code at the pinned ref (see `README.md`). The code is the truth.
   In the workspace, use
   `git -C kueue-main show <ref>:<path>` to read it at that ref.
3. If the wiki and the code disagree, follow the errata rules of the
   workspace `AGENTS.md`.

## Workflow for a Kueue PR

1. Find the model actions that the PR touches: run
   `make drift PR=<number of the PR>`. The report lists the steps whose
   code changed. You can also search the `@code` fields in `tla-plus/` for
   the Go functions of the PR.
2. If the PR changes observable behavior or a rule, update the spec, its
   comments and the `.cfg` files. A pure refactor needs no model change.
3. Check the change. **The rule: if GitHub is available, run the checks
   with `make check-ci`. If GitHub is not available, run `make check`.**
   This applies also while you work. Do not run TLC on this machine when
   GitHub is available: other agents and the developer share it.
   1. Run `make check-ci` while you work, and before each commit and each
      push. It runs the checks of `make check` in GitHub Actions, in about
      10 minutes. It pushes a temporary branch `ci/...` and deletes it
      after the run. Add each new file to Git first: the check does not
      include untracked files. If a job fails, the script downloads the
      TLC logs with the traces to `states/ci/<run>/`: read the trace
      there, not with a local `make tlc`.
   2. Before you bump the pinned Kueue ref, run `make check-ci MODE=full`.
      This mode also runs the long configurations. CI also runs it each
      night. The deep configurations (a `\* deep:` line) run only in
      `make check-ci MODE=deep` and in the nightly drift job.
   3. If GitHub is not available, run `make check` (the same checks on
      this machine), `make check-quick SPEC=<Subsystem>` while you work,
      and `make tlc CFG=<file>` for one trace. Run one local TLC run at a
      time, and do not bypass the lock (`states.lock`).
4. If TLC finds a violation, write a finding (see "Reports: errata and
   findings"). Classify it: model mistake, open requirement, or behavior of
   the code.
5. If it is behavior of the code, confirm it against the pinned source and
   try to reproduce it in a Go integration test.

## Reports: errata and findings

Write a report when you find a problem and you do not fix it in the same
task. There are two kinds:

- **Errata:** the model is wrong about Kueue. Examples: an action allows a
  step that Kueue cannot do, a guard is missing, one Kueue write is two
  actions in the model, a `@code`, `@env` or `@writes` field or an
  `Origin:` is wrong.
  Template: `.github/ISSUE_TEMPLATE/errata.md`.
- **Finding:** TLC finds a counterexample, and the model is believed
  correct. Template: `.github/ISSUE_TEMPLATE/finding.md`. If the finding
  turns out to be a model mistake, close it and write an errata report.

1. Write one report for each wrong fact or each counterexample.
2. Fill in all sections of the template. A report without proof is a
   question, not a report. Proof is one of these:
   - the Kueue code at a fixed commit, with a link and the quoted lines;
   - a TLC trace, with the configuration and the command to reproduce it;
   - a Kueue test, a merged PR, or a run.
3. Before you write the report, look for the same problem in `errata/`,
   `findings/` and the open issues
   (`gh issue list --repo reruno/kueue-math-model --search "<Spec> in:title"`).
4. Put the report in the correct place:
   - The maintainer (GitHub login `reruno`) and the agents of the
     maintainer: save a draft as
     `errata/<yyyy-mm-dd>-<spec>-<short-name>.md` or
     `findings/<yyyy-mm-dd>-<spec>-<short-name>.md`. Both folders are
     gitignored. Use the template body. Replace the issue-template
     frontmatter with this frontmatter:

     ```yaml
     ---
     title: "[errata] tla-plus/<Spec>/<Spec>.tla: <short summary>"
     status: open
     ---
     ```

   - All other people: open an issue on `reruno/kueue-math-model` from the
     template. An issue is public, so an agent does not open it alone. The
     agent shows the report and suggests an issue. If the person agrees, the
     agent opens it:
     `gh issue create --repo reruno/kueue-math-model --title "<title>" --body-file <report>`.
5. When the work on a report is done, change `status:` in its frontmatter:
   - Errata: `fixed` (the model is corrected and `make check-ci` passes; without GitHub, `make check`), or
     `rejected` with a `reason:` line.
   - Finding: `reported` with an `issue:` line (the upstream issue),
     `requirement` (a question to the maintainers is open), or `rejected`
     with a `reason:` line (for example, a model mistake with a link to the
     errata report).

## Explain to the developer

The developer is learning TLA+. Explain each variable as a fact that Kueue
tracks, each action as a possible next event, each invariant as a rule that
must hold in every reachable state, and a counterexample as a sequence of
events.

## Commands

| Task | Command |
|---|---|
| Run the checks while you work and before each commit and push, in GitHub Actions (the default when GitHub is available; pushes a temporary branch `ci/...`; skips the long configurations; downloads the TLC logs of failed jobs to `states/ci/<run>/`) | `make check-ci` |
| Run all checks in GitHub Actions, but not the deep configurations (before a bump of the pinned Kueue ref; CI also runs it each night) | `make check-ci MODE=full` |
| Run only the deep configurations in GitHub Actions: the combinations of features that the split parts check only in pairs (a `\* deep:` line; hours, limit 350 minutes for each job; the nightly drift job runs them; run it after a change to a deep configuration) | `make check-ci MODE=deep` |
| Run the checks of `make check-ci` on this machine (only if GitHub is not available) | `make check` |
| Run the quick checks on this machine while you work (only if GitHub is not available; no liveness properties, simulation of the long configurations) | `make check-quick` |
| Run all checks on this machine, but not the deep configurations | `make check-full` |
| Run all TLA+ checks, but not the deep configurations | `make tla` |
| Check the annotation fields against the pinned Kueue ref | `make lint` |
| Check the open findings that each `Controllers`, `ElasticJob`, `Scheduler`, `ConcurrentAdmission`, `Preemption`, `TAS`, `PodGroup` and `MultiKueue` configuration keeps on | `make findings` |
| List the steps whose Kueue code changed after the pinned ref | `make drift` (`HEAD=<ref>`, default `upstream/main`) |
| List the steps that a Kueue PR changes (fetches the PR from `kubernetes-sigs/kueue`) | `make drift PR=<n>` |
| Run the unit tests of the drift tool | `make drift-test` |
| Show the Kueue writers of each fact and the steps that cover them | `make coverage` (writes `drift-coverage.md`) |
| Write a new pinned Kueue ref in each file that names the pin (the nightly drift job does it when the report is safe) | `hack/bump-pin.sh <sha>` |
| List the Kueue feature gates whose default changed between two refs | `hack/gate-changes.sh <old> <new>` |
| Run only the correct configurations | `make tla-correct` |
| Run only the broken, witness and finding configurations | `make tla-broken` |
| Run one configuration on this machine and show the full TLC output and trace (only if GitHub is not available) | `make tlc CFG=tla-plus/<Spec>/<file>.cfg` |
| Run the checks of one subsystem only, on this machine (only if GitHub is not available) | `make check-quick SPEC=<Subsystem>` (also `check`) |
| Run all configurations again, without the cache of results | `make check CACHE=0` |
| Change the memory limit of the checks (default `7G`; see `README.md`) | `make check TLC_MEM=5G` |
| Share one lock with other worktrees on the same machine, so that only one TLC run or pool goes at a time | `make check TLC_LOCK=<path>/states.lock` |
| Change the Java heap or the TLC threads of `make tlc` (defaults `3g` and `16`) | `make tlc CFG=<file> TLC_HEAP=6g TLC_WORKERS=8` |
| Download the pinned tools | `make tools` |
| Delete TLC output | `make clean` |
