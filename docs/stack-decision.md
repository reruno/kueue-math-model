# Stack decision: TLA+ with TLC

Status: proposed, 2026-12-20. The developer makes the final decision.

## Decision

- **Language:** plain TLA+, action style (`Init`, `Next` as a disjunction of
  named actions, `Spec == Init /\ [][Next]_vars`).
- **Checker:** TLC from `tla2tools.jar` v1.8.0 (released 2026-12-16), pinned
  with its SHA-256 in the `Makefile`. If v1.8.0 causes problems, use v1.7.4.
- **Command:** `make check`. It runs every correct
  `tla-plus/<Spec>/MC<Spec>*.cfg` and expects a pass. Then it runs every
  `MC<Spec>.broken-*.cfg` and expects a violation.
- **Coverage:** safety invariants over all reachable states of each finite
  configuration. Temporal properties only with fairness that the comment
  justifies.

## Why TLA+ and not Quint

Quint with TLC is the closest alternative. Both languages describe the same
kind of state machine, and both can use TLC. The differences for this
project:

| Topic | TLA+ | Quint |
|---|---|---|
| Precedents for "find wrong orders in a real system" | AWS (S3, DynamoDB, EBS), MongoDB replica-set reconfiguration, Microsoft CCF. | Cosmos Interchain Security, Circle Malachite. |
| Learning material | Many books, courses and examples. The developer already started with TLA+. | Smaller, but with a syntax close to TypeScript. |
| Model-based tests against Go | Possible with custom trace export (CCF did trace validation for C++). | Built-in simulator and ITF traces. Interchain Security replays them with a Go driver. |
| Tool chain | One Java jar. | npm package; TLC and Apalache need extra set-up. |
| Readability of a trace | TLC prints states and action names. | Similar, plus a REPL. |

The main reason for TLA+: the first goal is to find wrong orders of events in
a design, which is the AWS and MongoDB use case. The developer is learning
TLA+, and one Java jar is simple to pin in CI. Quint becomes more attractive
if model-generated tests against Kueue Go code become the main goal. Then a
re-evaluation is necessary, because the Quint Go-driver precedent fits that
case best.

## Not done yet

- The handoff proposed an optional side-by-side test: the same Workload Slice
  handoff in TLA+ and in Quint, with one deliberately broken rule. It is not
  done. Do it if the decision is still open after milestone 2.
- The precedent summaries above come from the handoff document. They were not
  examined again for this record.

## Precedent links

- AWS: <https://conf.tlapl.us/2024/MarcBrooker-FifteenYearsOfTLAPlus.pdf>
- MongoDB: <https://www.mongodb.com/company/blog/technical/rapid-prototyping-safe-logless-reconfiguration-protocol-mongodb-tla-plus>
- Microsoft CCF: <https://www.usenix.org/conference/nsdi25/presentation/howard>
- Cosmos Interchain Security: <https://pkg.go.dev/github.com/cosmos/interchain-security/v7/tests/mbt>
- Circle Malachite: <https://github.com/circlefin/malachite/blob/main/specs/consensus/design.md>
- Quint model checkers: <https://quint.sh/docs/model-checkers>
