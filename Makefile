# Checks for the Kueue math model. Run `make check` before each commit.

# Pinned TLA+ tools. Change the version, the URL and the SHA-256 together.
# The tlaplus/tlaplus release v1.8.0 is a pre-release that gets new uploads,
# so the Makefile downloads a copy from a release of this repository:
# TLC2 Version 2026.12.16.022133 (rev: 7c00e6c).
TLA_VERSION := v1.8.0
TLA_URL     := https://github.com/reruno/kueue-math-model/releases/download/tools-tla2tools-2026.12.16/tla2tools-v1.8.0.jar
TLA_SHA256  := b6cd3c359d6b9f5ee8af6699fb8e0e87606cbbff644954fbe79fd8f4b68da6f7
TLA_JAR     := $(CURDIR)/tools/tla2tools-$(TLA_VERSION).jar

# Each folder tla-plus/<Subsystem>/ holds one or more specs: <Spec>.tla,
# MC<Spec>.tla and the configurations MC<Spec>*.cfg.
TLA_SPECS := $(notdir $(patsubst %/,%,$(wildcard tla-plus/*/)))

# TLC runs in the folder of each configuration, so that it finds the spec
# modules.
# TLA-Library lets it also find the shared modules in tla-plus/ and the
# modules of the other specs (a lower level instantiates a higher level).
empty :=
space := $(empty) $(empty)
TLA_LIBRARY := $(subst $(space),:,$(CURDIR)/tla-plus $(addprefix $(CURDIR)/tla-plus/,$(TLA_SPECS)))
# "make tlc" runs one configuration. TLC_HEAP limits the Java heap, and
# TLC_WORKERS sets the threads. More threads do not use more heap. flock
# lets only one TLC run or pool at a time. "-lncheck final" checks the
# liveness properties one time, after the state search: by default, TLC
# checks them again and again during the search. TLC_LOCK is the lock
# file: give the same file to all worktrees on one machine, so that their
# runs also wait for each other.
TLC_LOCK    ?= $(CURDIR)/states.lock
TLC_HEAP    ?= 3g
TLC_WORKERS ?= 16
TLC := flock $(TLC_LOCK) java -Xmx$(TLC_HEAP) -XX:+UseParallelGC \
	-DTLA-Library=$(TLA_LIBRARY) -cp $(TLA_JAR) \
	tlc2.TLC -workers $(TLC_WORKERS) -lncheck final -cleanup \
	-metadir $(CURDIR)/states

# The checks run up to JOBS configurations at a time (hack/tlc.sh). Most
# of the time of a run is the liveness check, and TLC does it on one
# thread, so parallel runs use the CPU better. A run that checks liveness
# properties has a heap of LIVE_HEAP, the other runs JOB_HEAP (a
# "\* heap:" line in a configuration replaces both). Each run has
# JOB_WORKERS threads. The pool starts a run only if all heaps fit in
# TLC_MEM, and all runs together have a memory limit of TLC_MEM and no
# swap, if systemd-run is available. If the memory is not sufficient, a
# run stops and fails; the machine stays safe. With a larger TLC_MEM, more
# liveness runs go at the same time. SIM_SECONDS is the time of a
# simulation in "make check-quick".
JOBS        ?= 6
JOB_HEAP    ?= 1g
LIVE_HEAP   ?= 2800m
JOB_WORKERS ?= 6
TLC_MEM     ?= 7G
SIM_SECONDS ?= 120
# SPEC=<Subsystem> runs only the configurations of tla-plus/<Subsystem>/,
# for example "make check-quick SPEC=ElasticJob". CFGS=<files> runs only
# these configurations. CACHE=0 runs each configuration again, also if a
# run with the same inputs passed before (see "The cache of results" in
# hack/tlc.sh).
SPEC        ?=
CFGS        ?=
CACHE       ?= 1
TLC_CFGS    := $(or $(CFGS),$(wildcard $(addprefix tla-plus/,$(addsuffix /MC*.cfg,$(or $(SPEC),$(TLA_SPECS))))))
# A make pattern has only one %, so filter cannot match "%.broken-%".
TLC_EXPECT  := $(foreach c,$(TLC_CFGS),$(if $(or $(findstring .broken-,$(c)),$(findstring .witness-,$(c)),$(findstring .finding-,$(c))),$(c)))
TLC_CORRECT := $(filter-out $(TLC_EXPECT),$(TLC_CFGS))
# MEM_SCOPE is the memory limit of the pool. CI has no systemd session of
# the user, so it sets MEM_SCOPE to empty.
MEM_SCOPE ?= $(if $(shell command -v systemd-run),systemd-run --user --scope -q -p MemoryMax=$(TLC_MEM) -p MemorySwapMax=0 --)
TLC_POOL = flock $(TLC_LOCK) $(MEM_SCOPE) \
	env TLA_JAR=$(TLA_JAR) TLA_LIBRARY=$(TLA_LIBRARY) STATES=$(CURDIR)/states \
	JOBS=$(JOBS) JOB_HEAP=$(JOB_HEAP) LIVE_HEAP=$(LIVE_HEAP) JOB_WORKERS=$(JOB_WORKERS) \
	TLC_MEM=$(TLC_MEM) SIM_SECONDS=$(SIM_SECONDS) CACHE=$(CACHE) \
	hack/tlc.sh pool

.PHONY: check check-quick check-full check-ci findings tla tla-correct tla-broken tlc pool list-cfgs ci-matrix tools clean

# The checks. The lint runs first, because it takes a second. Each lint
# problem fails. The modes of hack/tlc.sh:
# - check-quick (about 14 minutes): the review loop. The state search of
#   each configuration without the liveness properties, all broken,
#   witness and finding configurations, and a simulation of the long
#   safety configurations.
# - check (about 17 minutes from an empty cache): before each commit and
#   each push. All configurations, but not the long ones (a "\* long:"
#   line) and not the deep ones.
# - check-full (more than 1 hour): each night in CI, and before a bump of
#   the pinned Kueue ref. All configurations, but not the deep ones.
# - deep (MODE=deep of make pool and make check-ci): only the deep
#   configurations (a "\* deep:" line). They combine the features that
#   the split parts check only in pairs, and take hours. Only the nightly
#   drift job runs them in CI (README.md, "The time of a CI job").
check-quick: LINT_FLAGS := -strict
check-quick: lint findings $(TLA_JAR)
	@$(TLC_POOL) quick $(TLC_CFGS)

check: LINT_FLAGS := -strict
check: lint findings $(TLA_JAR)
	@$(TLC_POOL) check $(TLC_CFGS)

check-full: LINT_FLAGS := -strict
check-full: lint findings tla

# Check the open findings that each Controllers, ElasticJob, Scheduler,
# ConcurrentAdmission, Preemption, TAS, PodGroup and MultiKueue
# configuration keeps on.
findings:
	@hack/check-findings.sh

# Run all TLA+ checks.
tla: $(TLA_JAR)
	@$(TLC_POOL) full $(TLC_CFGS)

# Each correct configuration must pass.
tla-correct: $(TLA_JAR)
	@$(TLC_POOL) full $(TLC_CORRECT)

# Each broken, witness and finding configuration must make TLC report a
# violation: exit code 12 (invariant or action property) or 13 (temporal
# property).
# - broken: a deliberately wrong variant breaks the property, so the
#   property can fail and a pass is not vacuous.
# - witness: the invariant says "this scenario never happens", so the trace
#   shows that the model reaches the scenario.
# - finding: the code behavior of an open finding breaks the contract. If
#   it passes, Kueue or the model changed: update the finding.
# The first line of each of these configurations is "\* expect: <Prop>".
# The property that TLC reports must be <Prop>, so that a failure of a
# different property does not count. TLC writes an action property of the
# contract as "Contract!Prop", and a failure of ContractSpec as a location
# in the module Lifecycle.
tla-broken: $(TLA_JAR)
	@$(TLC_POOL) full $(TLC_EXPECT)

# Run the configurations in one mode of hack/tlc.sh (quick, check, full
# or deep), without the lint. CI runs one configuration in each job:
#   make pool MODE=check CFGS=tla-plus/Lifecycle/MCLifecycle.cfg
MODE ?= check
pool: $(TLA_JAR)
	@$(TLC_POOL) $(MODE) $(TLC_CFGS)

# Run the checks of MODE (check, full or deep) in GitHub Actions, one job for
# each configuration (hack/check-ci.sh). The script pushes HEAD and the
# changes of the tracked files to a temporary branch ci/..., waits for the
# run, and deletes the branch. It needs gh with access to the repository.
check-ci:
	@MODE=$(MODE) hack/check-ci.sh

# Print the configurations of MODE as a JSON list (the CI matrix). The
# check mode skips the long configurations, so CI starts no job for them.
# The modes check and full skip the deep configurations, and the mode deep
# has only them.
TLC_LONG = $(shell grep -l '^\\\* long:' /dev/null $(TLC_CORRECT))
TLC_DEEP = $(shell grep -l '^\\\* deep:' /dev/null $(TLC_CORRECT))
TLC_MODE_CFGS = $(if $(filter deep,$(MODE)),$(TLC_DEEP),$(filter-out $(TLC_DEEP) $(if $(filter check,$(MODE)),$(TLC_LONG)),$(TLC_CFGS)))
list-cfgs:
	@printf '%s\n' $(TLC_MODE_CFGS) | sed 's/.*/"&"/' | paste -sd, | sed 's/.*/[&]/'

# Print the CI matrix of MODE as a JSON list of jobs {name, cfgs, jobs}.
# Each correct configuration gets its own job. The broken, witness and
# finding configurations are small (most take seconds), so they run in
# groups of about CI_GROUP, several at a time in one job ("jobs" is the
# JOBS of the pool). With one job for each configuration, a run had 104
# jobs: most of them spent more time on the setup than on TLC, and one run
# filled all 20 parallel jobs of the GitHub account. The groups take the
# configurations in turn, so the slower ones go to different groups.
# In the mode full, the long configurations come first: GitHub starts the
# jobs in the order of the list, and the account runs at most 20 jobs at
# the same time, so a long job at the end makes the run longer.
# The mode deep has one job for each deep configuration, and no groups.
CI_GROUP ?= 8
ci-matrix:
	@{ for c in $(filter $(TLC_LONG),$(TLC_MODE_CFGS)) $(filter-out $(TLC_LONG) $(TLC_EXPECT),$(TLC_MODE_CFGS)); do \
	    printf '{"name":"%s","cfgs":"%s","jobs":1}\n' "$$(basename $$c .cfg)" "$$c"; \
	  done; \
	  $(if $(filter deep,$(MODE)),,printf '%s\n' $(TLC_EXPECT) | sort | awk -v n=$(CI_GROUP) -f hack/ci-groups.awk;) \
	} | paste -sd, | sed 's/.*/[&]/'

# Run one configuration and show the full TLC output, for example
# make tlc CFG=tla-plus/Lifecycle/MCLifecycle.cfg
tlc: $(TLA_JAR)
	@test -n "$(CFG)" || { echo "Set CFG=tla-plus/<Spec>/MC<Spec>*.cfg"; exit 2; }
	cd $(dir $(CFG)) && $(TLC) -difftrace -noGenerateSpecTE -config $(notdir $(CFG)) \
	  $(firstword $(subst ., ,$(notdir $(CFG)))).tla

# Download the pinned TLA+ tools.
tools: $(TLA_JAR)

$(TLA_JAR):
	mkdir -p $(dir $@)
	curl -sSfL -o $@.tmp $(TLA_URL)
	echo "$(TLA_SHA256)  $@.tmp" | sha256sum -c -
	mv $@.tmp $@

# Delete the TLC output.
clean:
	rm -rf states tla-plus/*/*_TTrace_*

# The drift tool (docs/drift-detection.md). It compares the Kueue code at
# BASE and HEAD, and writes drift-report.md. make fails if the
# report has a HIGH item. For example:
#   make drift HEAD=upstream/main
#   make drift BASE=<old-sha> HEAD=<pinned-sha>   (a run on past data)
#   make drift PR=<n>                             (a Kueue PR)
# PR=<n> fetches main and the head of the PR from KUEUE_URL into the
# repository KUEUE (only FETCH_HEAD changes there). BASE is then the merge
# base of the PR and main, so that the report shows only the changes of the
# PR.
# The source trees stay in DRIFT_DIR, one for each commit, so that the next
# run is fast. Each step runs in DRIFT_SCOPE: a memory limit of DRIFT_MEM
# and no swap, if systemd-run is available. CI has no systemd session of
# the user, so it sets DRIFT_SCOPE to empty.
# KUEUE is next to this checkout in kueue-workspace. A worktree under
# branches/ has no ../kueue-main, so the default then comes from the
# workspace of the Git directory (<workspace>/.git/modules/kueue-math-model).
# Without a Kueue repository, make lint checks only the format.
KUEUE     ?= $(if $(wildcard ../kueue-main/.git),../kueue-main,$(abspath $(shell git rev-parse --git-common-dir 2>/dev/null)/../../../kueue-main))
KUEUE_URL ?= https://github.com/kubernetes-sigs/kueue.git
KUEUE_REF := $(shell sed -n 's|.*kubernetes-sigs/kueue/tree/\([0-9a-f]\{40\}\).*|\1|p' README.md | head -1)
BASE      ?= $(KUEUE_REF)
HEAD      ?= upstream/main
PR        ?=
DRIFT_DIR ?= $(HOME)/.cache/kueue-drift
DRIFT_MEM ?= 2500M
DRIFT     := $(CURDIR)/bin/drift
DRIFT_ENV := GOMAXPROCS=4 GOMEMLIMIT=1800MiB GOTMPDIR=$(DRIFT_DIR)/tmp
DRIFT_SCOPE ?= $(if $(shell command -v systemd-run),systemd-run --user --scope -q -p MemoryMax=$(DRIFT_MEM) -p MemorySwapMax=0 --)
DRIFT_RUN := $(DRIFT_ENV) $(DRIFT_SCOPE)

.PHONY: drift drift-test lint coverage

drift: $(DRIFT)
	@set -e; mkdir -p $(DRIFT_DIR)/tmp $(DRIFT_DIR)/trees; \
	pin=$$(git -C $(KUEUE) rev-parse $(KUEUE_REF)); \
	if [ -n "$(PR)" ]; then \
	  git -C $(KUEUE) fetch -q $(KUEUE_URL) main; main=$$(git -C $(KUEUE) rev-parse FETCH_HEAD); \
	  git -C $(KUEUE) fetch -q $(KUEUE_URL) refs/pull/$(PR)/head; head=$$(git -C $(KUEUE) rev-parse FETCH_HEAD); \
	  base=$$(git -C $(KUEUE) merge-base $$main $$head); \
	  echo "== PR $(PR): base $$base (the merge base with main), head $$head"; \
	else \
	  base=$$(git -C $(KUEUE) rev-parse $(BASE)); \
	  head=$$(git -C $(KUEUE) rev-parse $(HEAD)); \
	fi; \
	for r in $$pin $$base $$head; do \
	  t=$(DRIFT_DIR)/trees/$$r; \
	  [ -d $$t ] && continue; \
	  echo "== source tree $$r"; rm -rf $$t.tmp; mkdir -p $$t.tmp; \
	  git -C $(KUEUE) archive $$r -- . ':(exclude)site' ':(exclude)test' ':(exclude)keps' | tar -x -C $$t.tmp; \
	  mv $$t.tmp $$t; \
	done; \
	$(DRIFT_RUN) $(DRIFT) entries -model . -tree $(DRIFT_DIR)/trees/$$pin -ref $$pin -out $(DRIFT_DIR)/entries.json; \
	for r in $$base $$head; do \
	  echo "== call graph $$r"; \
	  $(DRIFT_RUN) $(DRIFT) index -graph -tree $(DRIFT_DIR)/trees/$$r -ref $$r -entries $(DRIFT_DIR)/entries.json \
	    -out $(DRIFT_DIR)/$$r.json; \
	done; \
	rc=0; $(DRIFT) report -entries $(DRIFT_DIR)/entries.json -base $(DRIFT_DIR)/$$base.json -head $(DRIFT_DIR)/$$head.json \
	  -git $(KUEUE) > drift-report.md || rc=$$?; \
	sed -n '/^| Level/,/^$$/p' drift-report.md; echo "Report: drift-report.md"; exit $$rc

# The coverage map at the pinned ref: for each fact of the model, the Kueue
# functions that write it, and the step or the @not-modeled field that
# covers each one. It writes drift-coverage.md. The lint makes the source
# tree of the pinned ref.
coverage: lint
	@set -e; t=$(DRIFT_DIR)/trees/$(KUEUE_REF); \
	$(DRIFT_RUN) $(DRIFT) entries -model . -tree $$t -ref $(KUEUE_REF) -out $(DRIFT_DIR)/entries.json; \
	$(DRIFT_RUN) $(DRIFT) index -graph -tree $$t -ref $(KUEUE_REF) -entries $(DRIFT_DIR)/entries.json -out $(DRIFT_DIR)/$(KUEUE_REF).json; \
	$(DRIFT) coverage -entries $(DRIFT_DIR)/entries.json -index $(DRIFT_DIR)/$(KUEUE_REF).json > drift-coverage.md; \
	sed -n '/^| Sinks/,/^$$/p' drift-coverage.md; echo "Map: drift-coverage.md"

# Check the annotation fields in tla-plus/ (docs/annotations.md). If the
# Kueue repository KUEUE exists, also check the names against the Kueue
# source at the pinned ref. LINT_FLAGS=-strict makes each problem fail
# ("make check" sets it). The lint needs Go to build the drift tool.
lint: $(DRIFT)
	@set -e; tree=""; \
	if git -C $(KUEUE) rev-parse -q --verify $(KUEUE_REF)^{commit} >/dev/null 2>&1; then \
	  tree=$(DRIFT_DIR)/trees/$(KUEUE_REF); \
	  if [ ! -d $$tree ]; then \
	    rm -rf $$tree.tmp; mkdir -p $$tree.tmp; \
	    git -C $(KUEUE) archive $(KUEUE_REF) -- . ':(exclude)site' ':(exclude)test' ':(exclude)keps' | tar -x -C $$tree.tmp; \
	    mv $$tree.tmp $$tree; \
	  fi; \
	fi; \
	$(DRIFT) lint -model . $${tree:+-tree $$tree} $(LINT_FLAGS)

# Test the drift tool.
drift-test:
	cd hack/tools && go test ./drift

$(DRIFT): hack/tools/go.mod $(wildcard hack/tools/drift/*.go)
	cd hack/tools && go build -o $(DRIFT) ./drift

# Layer 3 of docs/conformance.md: trace validation of Lifecycle. The
# targets run Kueue envtest integration tests with the API server audit
# log on, convert the log to traces (hack/tools/trace), and check each
# trace with TLC (tla-plus/Lifecycle/MCTraceLifecycle.tla).
# - TRACE_REF: the Kueue commit of the tests (default: the pinned ref).
#   KUEUE must have it. The nightly trace job sets it to Kueue main.
# - TRACE_TREE: a Kueue source tree at TRACE_REF. "make trace-tree" makes
#   it from KUEUE with "git archive" (default
#   $(DRIFT_DIR)/trace-trees/<sha>, so a new pin gets a new tree), applies
#   hack/conformance/kueue-audit.patch (the audit log of envtest) and
#   compiles the CRDs. If TRACE_TREE exists, trace-tree only compiles the
#   CRDs, so a Kueue worktree with the patch also works. A relative path
#   is relative to this folder.
# - TRACE_PKG, TRACE_FOCUS, TRACE_LABELS: the test package and the Ginkgo
#   filters. One package at a time: the tests and TLC share TLC_LOCK.
# - TRACE_SPEC: Lifecycle (default), PodGroup or MultiKueue.
# - TRACE_OUT: the audit logs (audit/), the traces and the results.
# - TRACE_KNOWN: the known mismatches (writes of the tests, not of Kueue).
#   They do not fail trace-check. TRACE_KNOWN= shows each one as a failure.
# For example:
#   make trace-tree trace
#   make trace TRACE_TREE=../branches/kueue-math-model-conformance
TRACE_REF    ?= $(KUEUE_REF)
TRACE_SHA     = $(shell git -C $(KUEUE) rev-parse -q --verify $(TRACE_REF)^{commit})
TRACE_TREE   ?= $(DRIFT_DIR)/trace-trees/$(or $(TRACE_SHA),$(TRACE_REF))
TRACE_DIR     = $(abspath $(TRACE_TREE))
TRACE_PKG    ?= ./test/integration/singlecluster/controller/jobs/job/
TRACE_FOCUS  ?= Interacting with scheduler
TRACE_LABELS ?= !slow
TRACE_SPEC   ?= Lifecycle
TRACE_OUT    ?= $(CURDIR)/states/trace
TRACE_KNOWN  ?= $(CURDIR)/hack/conformance/known-mismatches.txt
# GOTMPDIR keeps the temporary build files on disk, as in make drift.
TRACE_GO_ENV ?= GOMAXPROCS=4 GOFLAGS=-mod=vendor GOTMPDIR=$(DRIFT_DIR)/tmp
KUBEBUILDER_ASSETS ?= $(lastword $(sort $(wildcard $(HOME)/.local/share/kubebuilder-envtest/k8s/*-linux-amd64)))
TRACE        := $(CURDIR)/bin/trace

.PHONY: trace trace-tree trace-run trace-check trace-test testgen testgen-run

# TRACE_COVER=1 also measures the statement coverage of COVER_PKGS (Go
# coverage blocks) and writes $(TRACE_OUT)/cover.out and cover.txt.
COVER_PKGS ?= sigs.k8s.io/kueue/pkg/controller/jobframework,sigs.k8s.io/kueue/pkg/controller/jobs/job,sigs.k8s.io/kueue/pkg/controller/jobs/pod,sigs.k8s.io/kueue/pkg/controller/core,sigs.k8s.io/kueue/pkg/scheduler,sigs.k8s.io/kueue/pkg/workload
TRACE_COVER_FLAGS = $(if $(filter 1,$(TRACE_COVER)),-coverpkg=$(COVER_PKGS) -coverprofile=$(TRACE_OUT)/cover.out)

trace: trace-run trace-check

# The tree gets its own empty Git repository, so that "git apply" changes
# the files of the tree also if the tree is inside another repository.
trace-tree:
	@set -e; t=$(TRACE_DIR); \
	if [ ! -d $$t ]; then \
	  sha=$(TRACE_SHA); \
	  test -n "$$sha" || { echo "$(KUEUE) has no commit $(TRACE_REF)"; exit 2; }; \
	  echo "== Kueue tree $$sha in $$t"; rm -rf $$t.tmp; mkdir -p $$t.tmp; \
	  git -C $(KUEUE) archive $$sha | tar -x -C $$t.tmp; \
	  git -C $$t.tmp init -q; \
	  if ! git -C $$t.tmp apply $(CURDIR)/hack/conformance/kueue-audit.patch; then \
	    rm -rf $$t.tmp; \
	    echo "hack/conformance/kueue-audit.patch does not apply to Kueue $$sha. Update the patch (docs/conformance.md)."; \
	    exit 1; \
	  fi; \
	  mv $$t.tmp $$t; \
	fi; \
	mkdir -p $$t/config/components/crd/_output; \
	kubectl kustomize $$t/config/components/crd > $$t/config/components/crd/_output/crds-with-webhooks.yaml; \
	kubectl kustomize $$t/config/components/crd/alpha > $$t/config/components/crd/_output/crds-alpha.yaml

# Run the tests with the audit log on. Each API server writes one
# audit-*.log in $(TRACE_OUT)/audit.
trace-run:
	@test -d $(TRACE_DIR) || { echo "Run make trace-tree first"; exit 2; }
	@rm -rf $(TRACE_OUT)/audit; mkdir -p $(TRACE_OUT)/audit $(DRIFT_DIR)/tmp
	cd $(TRACE_DIR) && flock $(TLC_LOCK) env $(TRACE_GO_ENV) \
	  KUBEBUILDER_ASSETS=$(KUBEBUILDER_ASSETS) PROJECT_DIR=$(TRACE_DIR)/ \
	  KUEUE_AUDIT_DIR=$(TRACE_OUT)/audit KUEUE_AUDIT_POLICY=$(CURDIR)/hack/conformance/audit-policy.yaml \
	  go test -count=1 -p 1 -timeout 60m $(TRACE_COVER_FLAGS) $(TRACE_PKG) -args \
	  -ginkgo.focus="$(TRACE_FOCUS)" -ginkgo.label-filter="$(TRACE_LABELS)" -ginkgo.v

# Convert the audit logs to traces, and check each trace with TLC.
trace-check: $(TRACE) $(TLA_JAR)
	@rm -rf $(TRACE_OUT)/traces
	$(TRACE) convert -spec $(TRACE_SPEC) -audit $(TRACE_OUT)/audit -out $(TRACE_OUT)/traces
	flock $(TLC_LOCK) $(TRACE) check -traces $(TRACE_OUT)/traces -model $(CURDIR) -jar $(TLA_JAR) \
	  $(if $(TRACE_KNOWN),-known $(TRACE_KNOWN))

# Layer 4 of docs/conformance.md: test generation. TLC writes the state
# graph of TESTGEN_CFG, and hack/tools/trace gen writes one Ginkgo entry
# for each step of a test between stable states into TRACE_TREE.
# "make testgen-run" runs the generated tests with the audit log and the
# coverage on, then checks their traces (layer 3).
TESTGEN_CFG   ?= tla-plus/Lifecycle/TestgenLifecycle.cfg
TESTGEN_FILE  ?= $(TRACE_DIR)/$(TRACE_PKG)/zz_conformance_generated_test.go
TESTGEN_QUOTA := $(shell sed -n 's/^ *Quota = \([0-9]*\).*/\1/p' $(TESTGEN_CFG))

testgen: $(TRACE) $(TLA_JAR)
	@mkdir -p $(TRACE_OUT)/testgen
	cd $(dir $(TESTGEN_CFG)) && flock $(TLC_LOCK) java -Xmx1g -XX:+UseParallelGC -DTLA-Library=$(TLA_LIBRARY) \
	  -cp $(TLA_JAR) tlc2.TLC -workers 2 -cleanup -metadir $(TRACE_OUT)/testgen/states \
	  -dump dot,actionlabels $(TRACE_OUT)/testgen/states.dot \
	  -config $(notdir $(TESTGEN_CFG)) MCLifecycle.tla > $(TRACE_OUT)/testgen/tlc.out
	$(TRACE) gen -dot $(TRACE_OUT)/testgen/states.dot -quota $(TESTGEN_QUOTA) -out $(TESTGEN_FILE)

testgen-run:
	$(MAKE) trace-run TRACE_FOCUS="Conformance generated" TRACE_LABELS= TRACE_COVER=1
	cd $(TRACE_DIR) && go tool cover -func=$(TRACE_OUT)/cover.out > $(TRACE_OUT)/cover.txt; tail -1 $(TRACE_OUT)/cover.txt
	$(MAKE) trace-check

trace-test:
	cd hack/tools && go test ./trace

$(TRACE): hack/tools/go.mod $(wildcard hack/tools/trace/*.go)
	cd hack/tools && go build -o $(TRACE) ./trace
