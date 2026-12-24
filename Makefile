# Checks for the Kueue math model. Run `make check` before each commit.

# Pinned TLA+ tools. Change the version and the SHA-256 together.
TLA_VERSION := v1.8.0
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
TLC_EXPECT  := $(filter %.broken-% %.witness-% %.finding-%,$(TLC_CFGS))
TLC_CORRECT := $(filter-out $(TLC_EXPECT),$(TLC_CFGS))
# MEM_SCOPE is the memory limit of the pool. CI has no systemd session of
# the user, so it sets MEM_SCOPE to empty.
MEM_SCOPE ?= $(if $(shell command -v systemd-run),systemd-run --user --scope -q -p MemoryMax=$(TLC_MEM) -p MemorySwapMax=0 --)
TLC_POOL = flock $(TLC_LOCK) $(MEM_SCOPE) \
	env TLA_JAR=$(TLA_JAR) TLA_LIBRARY=$(TLA_LIBRARY) STATES=$(CURDIR)/states \
	JOBS=$(JOBS) JOB_HEAP=$(JOB_HEAP) LIVE_HEAP=$(LIVE_HEAP) JOB_WORKERS=$(JOB_WORKERS) \
	TLC_MEM=$(TLC_MEM) SIM_SECONDS=$(SIM_SECONDS) CACHE=$(CACHE) \
	hack/tlc.sh pool

.PHONY: check check-quick check-full findings tla tla-correct tla-broken tlc pool list-cfgs tools clean

# The checks. The lint runs first, because it takes a second. Each lint
# problem fails. The modes of hack/tlc.sh:
# - check-quick (about 6 minutes): the review loop. The state search of
#   each configuration without the liveness properties, all broken,
#   witness and finding configurations, and a simulation of the long
#   safety configurations.
# - check (about 25 minutes): each change. All configurations, but not the
#   long ones (a "\* long:" line).
# - check-full (about 2 hours): before each push. All configurations.
check-quick: LINT_FLAGS := -strict
check-quick: lint findings $(TLA_JAR)
	@$(TLC_POOL) quick $(TLC_CFGS)

check: LINT_FLAGS := -strict
check: lint findings $(TLA_JAR)
	@$(TLC_POOL) check $(TLC_CFGS)

check-full: LINT_FLAGS := -strict
check-full: lint findings tla

# Check the open findings that each Controllers configuration keeps on.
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

# Run the configurations in one mode of hack/tlc.sh (quick, check or
# full), without the lint. CI runs one configuration in each job:
#   make pool MODE=check CFGS=tla-plus/Lifecycle/MCLifecycle.cfg
MODE ?= check
pool: $(TLA_JAR)
	@$(TLC_POOL) $(MODE) $(TLC_CFGS)

# Print the configurations of MODE as a JSON list (the CI matrix). The
# check mode skips the long configurations, so CI starts no job for them.
TLC_LONG = $(shell grep -l '^\\\* long:' /dev/null $(TLC_CORRECT))
list-cfgs:
	@printf '%s\n' $(if $(filter check,$(MODE)),$(filter-out $(TLC_LONG),$(TLC_CFGS)),$(TLC_CFGS)) \
	  | sed 's/.*/"&"/' | paste -sd, | sed 's/.*/[&]/'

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
	curl -sSfL -o $@.tmp https://github.com/tlaplus/tlaplus/releases/download/$(TLA_VERSION)/tla2tools.jar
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
KUEUE     ?= ../kueue-main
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
