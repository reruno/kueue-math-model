# Conformance: keep the model in sync with Kueue

Status: a plan. Nothing in this file is built yet, except the finding
configurations (layer 2). The open decisions are at the end.

## The problem

A model is useful only if it describes the code that runs. Kueue changes
every day, and a large part of the new code is written with AI. A clean TLC
run says nothing about Kueue if the model describes an older or a different
behavior. So the project needs checks that tie the model to the code, and
that run without a person who remembers to do them.

## Inspiration: MongoDB

[Conformance Checking at MongoDB](https://www.mongodb.com/company/blog/engineering/conformance-checking-at-mongodb-testing-our-code-matches-our-tla-specs)
(A. Jesse Jiryu Davis, 2025, about experiments from 2020) describes two
techniques:

| Technique | Direction | MongoDB result |
|---|---|---|
| Trace checking: log the state of the running system, and check with TLC that the log is a behavior of the spec. | The code does only what the spec allows. | Failed for RaftMongo after about 10 weeks. A consistent snapshot of multithreaded internal state took about a month. The spec did one step where the code did two, and post-processing of the traces did not repair it. |
| Test generation: enumerate the behaviors of a small finite model, and generate one test for each behavior. | The code can do everything that the spec allows. | Worked for the Mobile SDK: 4,913 tests, 100% branch coverage (handwritten tests: 21%), and a real infinite-recursion bug. |

The newer work that the article lists: partial traces where TLC infers the
variables that the log does not have
([arXiv 2404.16075](http://arxiv.org/pdf/2404.16075v2), used by etcd raft
and CCF), Mocket, SandTable, and multi-grained specs.

## Why Kueue is a good case for trace checking

- The API server puts every committed write in one total order
  (`resourceVersion`). Kueue does not need a global lock or a snapshot.
- All variables of `Lifecycle` are fields of API objects (Workload, Job,
  Pod). A trace of API writes is a trace of `Lifecycle`. No change to Kueue
  is necessary.
- Rule 8 of `AGENTS.md` (one action for one API write) prevents the step
  mismatch that broke the MongoDB attempt.
- `Controllers` adds in-memory state (cache, queue). For that level, TLC can
  infer the hidden variables from a partial trace.

## The layers

Each layer costs more than the layer before it. Build them in this order.

### Layer 1: drift of the code references (daily)

Status: done (`hack/tools/drift/`). Each step has `@code` fields that name
Go functions (`docs/annotations.md`).

1. `make lint` reads all fields in `tla-plus/`. At the pinned ref, it checks
   that each function exists.
2. `make drift HEAD=<ref>` compares each function on a path from a `@code`
   entry to a `@writes` sink between the pinned ref and `<ref>`.
3. It writes a report: the model steps whose code changed, and the new
   writers that no step covers.

A ref bump follows a checklist: examine each step in the report, update
the fields, run `make check`, and change the ref in `README.md`.

The detailed design is in `docs/drift-detection.md`. It also follows the
call paths from each function to the writes that the model tracks, and it
finds new writers that no action covers.

### Layer 2: finding configurations (exists)

Each open finding has an `MC<Spec>.finding-<name>.cfg` that must fail. If
Kueue fixes the finding, the configuration passes and `make check` fails.
This is a signal to update the spec.

### Layer 3: trace validation (nightly)

1. Run selected Kueue envtest integration tests (for example
   `test/integration/singlecluster/controller/jobs/job/`) with the API
   server audit log on (`--audit-policy-file`, `--audit-log-path`, level
   `RequestResponse` for Workloads, Jobs and Pods).
2. A converter (Go, in this repository) reads the committed writes in
   `resourceVersion` order. It maps each Workload to `w1`, `w2`, ... and
   each object to the `Lifecycle` variables (`reserved`, `admission`,
   `admitted`, `evicted`, `finished`, `active`, `suspended`, `running`,
   `jobDone`). It writes one JSON line for each write.
3. `tla-plus/<Spec>/Trace<Spec>.tla` reads the JSON lines and checks that
   each write is one step of the spec, or a step that changes no variable.
4. A mismatch is an errata report (the model is wrong) or a finding (the
   code breaks a rule). Use the templates in `.github/ISSUE_TEMPLATE/`.

Limits: the check covers only the behaviors that the tests run. envtest has
no Job controller and no kubelet, so the tests simulate the Pods and the
Job status. Some findings (for example the lag of `status.active`) need
kind e2e tests with the real Job controller.

### Layer 4: test generation (weekly)

1. Enumerate the behaviors of a small configuration (1 or 2 Workloads) with
   TLC (state graph dump, or `-simulate` with trace dumps).
2. For each behavior, generate one Go envtest test. The test drives the
   steps of users and of the environment (create, deactivate, reactivate,
   preempt, Pod start, Job complete). It waits for the steps of Kueue.
3. Layer 3 checks the trace of each generated test.
4. Measure the branch coverage of the Kueue packages that the model
   covers.

This layer gives the most value for elastic jobs: the sequences of
scale-up, scale-down and preemption are many, and people do not write tests
for all of them.

### Layer 5: deductive proofs (later)

Gobra proofs for selected Go functions. Not planned in detail yet.

## Pipeline

| When | Job | Fails if |
|---|---|---|
| Each push and PR | `make check` (all configurations except the long ones) | A configuration does not give its expected result. |
| Nightly | `make check-full` (all configurations) | A configuration does not give its expected result. |
| Nightly | Layer 1 against `kubernetes-sigs/kueue` `main` | A referenced function changed after the pinned ref. |
| Nightly | Layer 3 against `main` | A trace is not a behavior of the spec. |
| Weekly | Layer 4 against `main` | A generated test fails, or its trace fails layer 3. |

The pipeline runs in GitHub Actions of `reruno/kueue-math-model`. A failure
opens nothing upstream: the maintainer reads the report and writes an
errata report or a finding.

## Manual audits

Until layers 1 and 3 exist, an audit by reviewers (people or agents) is the
check. Each reviewer gets one area of the model, reads the code at
`upstream/main`, and writes an errata report for each mismatch.

## Open decisions

1. The source of traces: envtest integration tests first (recommended), or
   kind e2e tests.
2. The recorder: the API server audit log (recommended; no change to Kueue),
   or Go hooks in Kueue behind a build tag (the etcd style).
3. The order: layer 1, then layer 3 on `Lifecycle`, then layer 4 with the
   elastic job model (recommended), or first the 5 model limits of level 2.
4. Finding 1 (deactivation frees the cache at once): change the contract,
   or treat it as a bug.
