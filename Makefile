# Checks for the Kueue math model. Run `make check` before each commit.

# Pinned TLA+ tools. Change the version and the SHA-256 together.
TLA_VERSION := v1.8.0
TLA_SHA256  := b6cd3c359d6b9f5ee8af6699fb8e0e87606cbbff644954fbe79fd8f4b68da6f7
TLA_JAR     := $(CURDIR)/tools/tla2tools-$(TLA_VERSION).jar

# Each folder tla-plus/<Spec>/ holds <Spec>.tla, MC<Spec>.tla and the
# configurations MC<Spec>*.cfg.
TLA_SPECS := $(notdir $(patsubst %/,%,$(wildcard tla-plus/*/)))

# TLC runs in the folder of each spec, so that it finds the spec modules.
# TLA-Library lets it also find the shared modules in tla-plus/ and the
# modules of the other specs (a lower level instantiates a higher level).
empty :=
space := $(empty) $(empty)
TLA_LIBRARY := $(subst $(space),:,$(CURDIR)/tla-plus $(addprefix $(CURDIR)/tla-plus/,$(TLA_SPECS)))
# TLC_HEAP limits the Java heap, so that TLC fits on a small machine.
# TLC_WORKERS sets the threads. More threads do not use more heap. flock
# lets only one TLC run at a time, because all runs share the states
# folder and the memory. "-lncheck final" checks the liveness properties
# one time, after the state search: by default, TLC checks them again
# and again during the search, and that takes most of the time.
TLC_HEAP    ?= 3g
TLC_WORKERS ?= 16
TLC := flock $(CURDIR)/states.lock java -Xmx$(TLC_HEAP) -XX:+UseParallelGC \
	-DTLA-Library=$(TLA_LIBRARY) -cp $(TLA_JAR) \
	tlc2.TLC -workers $(TLC_WORKERS) -lncheck final -cleanup \
	-metadir $(CURDIR)/states

.PHONY: check check-full findings tla tla-correct tla-broken tlc tools clean

# Run the checks for each change. The lint runs first, because it takes a
# second. Each lint problem fails. "make check" skips the long
# configurations: a correct configuration with a "\* long:" line.
check: LINT_FLAGS := -strict
check: SKIP_LONG := 1
check: lint findings tla

# Run all checks, also the long configurations. Run it before each push.
check-full: LINT_FLAGS := -strict
check-full: lint findings tla

# Check the open findings that each Controllers configuration keeps on.
findings:
	@hack/check-findings.sh

# Run all TLA+ checks.
tla: tla-correct tla-broken

# Each correct configuration must pass. Configurations named .broken-*,
# .witness-* or .finding-* are not correct configurations.
tla-correct: $(TLA_JAR)
	@set -e; for s in $(TLA_SPECS); do \
	  for cfg in tla-plus/$$s/MC$$s*.cfg; do \
	    case $$cfg in *.broken-*|*.witness-*|*.finding-*) continue;; esac; \
	    if [ -n "$(SKIP_LONG)" ] && grep -q '^\\\* long:' $$cfg; then echo "== $$cfg (long: skipped, run make check-full)"; continue; fi; \
	    echo "== $$cfg (expect: no error)"; \
	    out=$$(cd tla-plus/$$s && $(TLC) -config $$(basename $$cfg) MC$$s.tla 2>&1) || { echo "$$out"; echo "FAIL: $$cfg"; exit 1; }; \
	    echo "$$out" | grep -E '^Model checking completed|distinct states found, 0 states left|^Finished in' | tail -3; \
	  done; \
	done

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
	@for s in $(TLA_SPECS); do \
	  for cfg in tla-plus/$$s/MC$$s.broken-*.cfg tla-plus/$$s/MC$$s.witness-*.cfg tla-plus/$$s/MC$$s.finding-*.cfg; do \
	    [ -e $$cfg ] || continue; \
	    echo "== $$cfg (expect: violation)"; \
	    out=$$(cd tla-plus/$$s && $(TLC) -noGenerateSpecTE -config $$(basename $$cfg) MC$$s.tla 2>&1); rc=$$?; \
	    if [ $$rc -ne 12 ] && [ $$rc -ne 13 ]; then echo "$$out"; echo "FAIL: $$cfg: exit code $$rc, want 12 or 13"; exit 1; fi; \
	    want=$$(sed -n 's/^\\\* expect: *//p' $$cfg | head -1); \
	    err=$$(echo "$$out" | grep -m1 -E '^Error: (Invariant|Action property|Temporal propert)'); \
	    got=$$(echo "$$err" | sed -E -e 's/^Error: (Invariant|Action property|Temporal property) (.*) (is|was) violated[.]$$/\2/' -e 's/!//' -e 's/^line .* of module Lifecycle$$/ContractSpec/'); \
	    echo "$$err"; \
	    if [ -z "$$want" ] || [ "$$got" != "$$want" ]; then echo "FAIL: $$cfg: violated '$$got', want '$$want'"; exit 1; fi; \
	  done; \
	done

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
# BASE and HEAD, and writes drift-report.md. The exit code is 1 if the
# report has a HIGH item. For example:
#   make drift HEAD=upstream/main
#   make drift BASE=<old-sha> HEAD=<pinned-sha>   (a run on past data)
# The source trees stay in DRIFT_DIR, one for each commit, so that the next
# run is fast. If systemd-run is available, each step runs with a memory
# limit of DRIFT_MEM and no swap.
KUEUE     ?= ../kueue-main
KUEUE_REF := $(shell sed -n 's|.*kubernetes-sigs/kueue/tree/\([0-9a-f]\{40\}\).*|\1|p' README.md | head -1)
BASE      ?= $(KUEUE_REF)
HEAD      ?= upstream/main
DRIFT_DIR ?= $(HOME)/.cache/kueue-drift
DRIFT_MEM ?= 2500M
DRIFT     := $(CURDIR)/bin/drift
DRIFT_ENV := GOMAXPROCS=4 GOMEMLIMIT=1800MiB GOTMPDIR=$(DRIFT_DIR)/tmp
DRIFT_RUN := $(DRIFT_ENV) $(if $(shell command -v systemd-run),systemd-run --user --scope -q -p MemoryMax=$(DRIFT_MEM) -p MemorySwapMax=0 --)

.PHONY: drift drift-test lint coverage

drift: $(DRIFT)
	@set -e; mkdir -p $(DRIFT_DIR)/tmp $(DRIFT_DIR)/trees; \
	pin=$$(git -C $(KUEUE) rev-parse $(KUEUE_REF)); \
	base=$$(git -C $(KUEUE) rev-parse $(BASE)); \
	head=$$(git -C $(KUEUE) rev-parse $(HEAD)); \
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
