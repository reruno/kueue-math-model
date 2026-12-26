#!/usr/bin/env bash
# Run TLC on the configurations of the model, several runs at a time.
#
#   hack/tlc.sh pool <mode> <cfg>...   run the configurations in parallel
#   hack/tlc.sh run <mode> <cfg>       run one configuration (pool uses it)
#
# Modes:
#   full   run each configuration as it is, but skip the deep
#          configurations (a "\* deep:" line).
#   check  as full, but skip also the long configurations (a "\* long:"
#          line).
#   deep   run only the deep configurations, as they are. They combine
#          the features that the split parts check only in pairs, and take
#          hours (README.md, "The time of a CI job").
#   quick  the review loop (skips the deep configurations):
#          - delete the liveness properties (LIVENESS below) from each
#            correct configuration, so that TLC does only the state search;
#          - skip the long liveness configurations: the safety
#            configurations of the same extension check their state space;
#          - simulate each long safety configuration for SIM_SECONDS;
#          - run the broken, witness and finding configurations as they are.
#
# A correct configuration must pass. A broken, witness or finding
# configuration must make TLC report the property in its first line
# ("\* expect: <Prop>"), with exit code 12 or 13.
#
# The Makefile sets these variables: TLA_JAR, TLA_LIBRARY, STATES, JOBS,
# JOB_HEAP, LIVE_HEAP, JOB_WORKERS, TLC_MEM, SIM_SECONDS, CACHE.
#
# The heap of a run: a "\* heap: <size>" line in the configuration, else
# LIVE_HEAP if TLC checks liveness properties (the liveness check needs
# the most memory), else JOB_HEAP. The pool starts a run only if the heaps
# of all runs, plus JVM_EXTRA for each run, fit in TLC_MEM.
#
# The TLC threads of a run: a "\* workers: <n>" line in the
# configuration, else JOB_WORKERS.

set -u

# The liveness properties. In quick mode, TLC does not check them. If a
# new liveness property is not in this list, quick mode fails on it,
# because the state search alone cannot check it.
LIVENESS='CacheReleasesQuota|FinalizersReleased|WorkloadCreated|CacheReleasesQuotaIfFair|ContractDeactivationFreesQuota|ContractDeactivationFreesQuotaIfFair|ContractDeletionFreesQuota|ContractDeletionFreesQuotaIfFair|ContractEvictionCompletes|ContractEvictionCompletesIfFair|ContractJobCompletionFreesQuota|ContractJobCompletionFreesQuotaIfFair|ContractProgress|DeactivationFreesQuota|DeletionFreesQuota|EvictionCompletes|InadmissibleRetried|InadmissibleRetriedIfSchedulerFair|InadmissibleRetriedIfFair|JobCompletionFreesQuota|Progress|RemoteCleanup|RemoteCleanupIfStable|ContractEvictionCompletesIfStable|ContractJobCompletionFreesQuotaIfStable|ContractDeactivationFreesQuotaIfStable|BackoffEndsIfFair|SlicesConverge|ReplacementResolves|StoppedSingleFinishes|DeletedSingleFinishes|UnretriableGroupFinishes|ReclaimCompletes|ContractReclaimCompletesIfFair'

is_expect() { case $1 in *.broken-*|*.witness-*|*.finding-*) return 0;; esac; return 1; }
is_long() { grep -q '^\\\* long:' "$1"; }
is_deep() { grep -q '^\\\* deep:' "$1"; }
# The configuration checks a liveness property (a name in LIVENESS). Some
# configurations check them under Spec, with the fairness in the property
# (see MCControllers.tla), so the specification does not show it.
is_live() {
	awk '/^PROPERTIES/ { p = 1; next } /^[A-Z]/ { p = 0 } p' "$1" |
		grep -qE "^ *($LIVENESS) *$"
}

# The last measured time of a run in seconds, or nothing. The source is
# the newest result line in the cache (in the modes check and full, a line
# of a run of the same kind: not "(safety only)" and not "(simulation)"),
# else the "Finished in" line of the last TLC log of the configuration
# (also only of a run of the same kind). The cache has no line after a run
# with CACHE=0, so the log is the source then.
last_secs() {
	local mode=$1 cfg=$2 name line t
	name=$(basename "$cfg" .cfg)
	line=$(cd "$STATES/cache" 2>/dev/null && ls -t 2>/dev/null |
		grep -E "^${name//./\\.}\.[0-9a-f]{64}$" | while read -r f; do
			l=$(cat "$f")
			if [ "$mode" = quick ] || ! echo "$l" | grep -q '(safety only)\|(simulation)'; then
				echo "$l"; break
			fi
		done)
	t=$(echo "$line" | sed -n 's/^[A-Z]* *\([0-9]*\)m\([0-9]*\)s .*/\1 \2/p')
	if [ -n "$t" ]; then echo "$t" | awk '{ print $1 * 60 + $2 }'; return; fi
	# In the modes check and full, a log of quick mode does not count: a
	# simulation, or a liveness run without the liveness check.
	local log="$STATES/logs/$name.log"
	if [ "$mode" != quick ]; then
		grep -q 'Running Random Simulation' "$log" 2>/dev/null && return
		if is_live "$cfg" && ! grep -q 'Implied-temporal checking' "$log" 2>/dev/null; then
			return
		fi
	fi
	# TLC writes "Finished in 01h 02min 03s", "05min 32s" or "23s".
	t=$(sed -n 's/^Finished in \(.*\) at (.*/\1/p' "$log" 2>/dev/null | tail -1)
	[ -n "$t" ] && echo "$t" | awk '{
		s = 0
		for (i = 1; i <= NF; i++) {
			v = $i + 0
			if ($i ~ /h$/) s += v * 3600; else if ($i ~ /min$/) s += v * 60; else s += v
		}
		print s }'
}

# The order of the runs: the longest first, so that the pool ends early.
# The weight is the last measured time in seconds (last_secs). Without a
# measurement, it is an estimate: 1000 + the minutes of the "\* long:"
# line, else 500 for a liveness run, 100 for an inductive run and 1 for
# the others. So without any measurement, the order is as before.
weight() {
	local mode=$1 cfg=$2 m s
	s=$(last_secs "$mode" "$cfg")
	if [ -n "$s" ]; then echo "$s"; return; fi
	m=$(sed -n 's/^\\\* long: about \([0-9]*\) minutes.*/\1/p' "$cfg")
	if [ -n "$m" ]; then echo $((1000 + m)); return; fi
	if ! is_expect "$cfg" && is_live "$cfg"; then echo 500; return; fi
	case $cfg in *inductive*) echo 100;; *) echo 1;; esac
}

JVM_EXTRA_MB=500

to_mb() {
	case $1 in
	*[gG]) echo $(( ${1%[gG]} * 1024 ));;
	*[mM]) echo "${1%[mM]}";;
	*) echo "$1";;
	esac
}

# The heap of a configuration in a mode.
heap_for() {
	local mode=$1 cfg=$2 h
	h=$(sed -n 's/^\\\* heap: *\([0-9]*[mg]\).*/\1/p' "$cfg")
	if [ -n "$h" ]; then echo "$h"; return; fi
	if ! is_expect "$cfg" && is_live "$cfg" && [ "$mode" != quick ]; then
		echo "$LIVE_HEAP"; return
	fi
	echo "$JOB_HEAP"
}

# The TLC threads of a configuration.
workers_for() {
	local w
	w=$(sed -n 's/^\\\* workers: *\([0-9]*\).*/\1/p' "$1")
	echo "${w:-$JOB_WORKERS}"
}

fmt_time() { printf '%dm%02ds' $(($1 / 60)) $(($1 % 60)); }

# Write the configuration without the liveness properties. Delete the
# PROPERTIES keyword if no property stays.
strip_liveness() {
	awk -v live="^ *($LIVENESS) *$" '
		/^PROPERTIES/ { inprops = 1; header = $0; kept = 0; next }
		inprops && /^[A-Z]/ { inprops = 0; if (kept) print header; for (i = 1; i <= kept; i++) print buf[i] }
		inprops { if ($0 !~ live && $0 !~ /^ *$/) buf[++kept] = $0; next }
		{ print }
		END { if (inprops && kept) { print header; for (i = 1; i <= kept; i++) print buf[i] } }
	' "$1"
}

# The cache of results. A run that passed writes its result line to
# $STATES/cache/<name>.<key>, where the key is a hash of its inputs. The
# next run with the same key prints the result line and does not start
# TLC. The key is a hash of:
# - the configuration that TLC reads (in quick mode, without liveness);
# - each module that the configuration uses, through EXTENDS and INSTANCE;
# - the extra TLC arguments (for example, the simulation);
# - the TLC version and this script.
# TLC is deterministic, so the same inputs give the same result. CACHE=0
# turns the cache off. "make clean" deletes it.

# The file of a module: the folder of the configuration first, then the
# folders of TLA_LIBRARY. A standard module of TLC has no file.
module_file() {
	local dir=$1 m=$2 d
	local -a dirs
	IFS=: read -ra dirs <<< "$TLA_LIBRARY"
	for d in "$dir" "${dirs[@]}"; do
		[ -f "$d/$m.tla" ] && { echo "$d/$m.tla"; return 0; }
	done
	return 1
}

# The files of a module and of all modules that it uses, sorted.
module_deps() {
	local dir=$1 f m
	local -a todo=("$2")
	local -A seen=()
	while [ ${#todo[@]} -gt 0 ]; do
		m=${todo[0]}; todo=("${todo[@]:1}")
		f=$(module_file "$dir" "$m") || continue
		[ -n "${seen[$f]:-}" ] && continue
		seen[$f]=1
		while read -r m; do todo+=("$m"); done < <(
			{
				sed 's/\\\*.*//' "$f" | grep -E '^EXTENDS ' | sed 's/^EXTENDS //' | tr ',' '\n'
				sed 's/\\\*.*//' "$f" | grep -oE '\bINSTANCE +[A-Za-z0-9_]+' | sed 's/INSTANCE *//'
			} | tr -d ' \t' | grep -v '^$')
	done
	printf '%s\n' "${!seen[@]}" | LC_ALL=C sort
}

cache_key() {
	local dir=$1 module=$2 runcfg=$3; shift 3
	{
		echo "args: $*"
		echo "tlc: $(basename "$TLA_JAR")"
		sha256sum "$0" | cut -d' ' -f1
		sha256sum "$runcfg" | cut -d' ' -f1
		module_deps "$dir" "${module%.tla}" | while read -r f; do
			echo "$(sha256sum "$f" | cut -d' ' -f1) $(basename "$f")"
		done
	} | sha256sum | cut -d' ' -f1
}

run_one() {
	local mode=$1 cfg=$2
	local name dir module heap work log extra=() how=""
	name=$(basename "$cfg" .cfg)
	dir=$(cd "$(dirname "$cfg")" && pwd)
	module=$(basename "$cfg" | cut -d. -f1).tla
	heap=$(heap_for "$mode" "$cfg")
	work="$STATES/run/$name"
	log="$STATES/logs/$name.log"
	rm -rf "$work" && mkdir -p "$work" "$STATES/logs"
	local runcfg="$dir/$(basename "$cfg")"

	if ! is_expect "$cfg"; then
		if [ "$mode" != deep ] && is_deep "$cfg"; then
			printf 'SKIP  %-9s %s (deep)\n' "" "$cfg"
			return 0
		elif [ "$mode" != full ] && is_long "$cfg"; then
			if [ "$mode" = check ] || is_live "$cfg"; then
				printf 'SKIP  %-9s %s (long)\n' "" "$cfg"
				return 0
			fi
			extra=(-simulate -depth 100 "-Dtlc2.TLC.stopAfter=$SIM_SECONDS")
			how=" (simulation)"
		elif [ "$mode" = quick ] && is_live "$cfg"; then
			runcfg="$work/$(basename "$cfg")"
			strip_liveness "$cfg" > "$runcfg"
			how=" (safety only)"
		fi
	fi

	# If a run with the same inputs passed before, do not run it again.
	local key="" stamp=""
	if [ "${CACHE:-1}" = 1 ]; then
		key=$(cache_key "$dir" "$module" "$runcfg" "${extra[@]}")
		stamp="$STATES/cache/$name.$key"
		if [ -f "$stamp" ]; then
			printf '%s (cached)\n' "$(cat "$stamp")"
			rm -rf "$work"
			return 0
		fi
	fi

	local jvm=(java "-Xmx$heap" -XX:+UseParallelGC "-DTLA-Library=$TLA_LIBRARY")
	local tlc=(tlc2.TLC -workers "$(workers_for "$cfg")" -lncheck final -cleanup -metadir "$work/states")
	# A system property must come before the class name.
	local props=() args=()
	for a in "${extra[@]}"; do
		case $a in -D*) props+=("$a");; *) args+=("$a");; esac
	done
	is_expect "$cfg" && args+=(-noGenerateSpecTE)

	local start rc secs
	start=$(date +%s)
	(cd "$dir" && /usr/bin/time -f 'MAXRSS_KB %M' \
		"${jvm[@]}" "${props[@]}" -cp "$TLA_JAR" "${tlc[@]}" "${args[@]}" \
		-config "$runcfg" "$module") > "$log" 2>&1
	rc=$?
	secs=$(( $(date +%s) - start ))

	local states rss result=PASS why=""
	states=$(sed -n 's/^.* \([0-9]*\) distinct states found.*/\1/p' "$log" | tail -1)
	rss=$(sed -n 's/^MAXRSS_KB \([0-9]*\)/\1/p' "$log" | tail -1)
	if is_expect "$cfg"; then
		local want err got
		want=$(sed -n 's/^\\\* expect: *//p' "$cfg" | head -1)
		err=$(grep -m1 -E '^Error: (Invariant|Action property|Temporal propert)' "$log")
		got=$(echo "$err" | sed -E -e 's/^Error: (Invariant|Action property|Temporal property) (.*) (is|was) violated([.]| by the initial state:)$/\2/' -e 's/!//' -e 's/^line .* of module Lifecycle$/ContractSpec/')
		if [ $rc -ne 12 ] && [ $rc -ne 13 ]; then
			result=FAIL why="exit code $rc, want 12 or 13"
		elif [ -z "$want" ] || [ "$got" != "$want" ]; then
			result=FAIL why="violated '$got', want '$want'"
		fi
	elif [ $rc -ne 0 ]; then
		result=FAIL why="exit code $rc"
	fi

	local line
	line=$(printf '%s  %-9s %s%s  [%s states, %s MB]' "$result" "$(fmt_time $secs)" "$cfg" "$how" \
		"${states:-?}" "$(( ${rss:-0} / 1024 ))")
	echo "$line"
	if [ $result = PASS ] && [ -n "$key" ]; then
		mkdir -p "$STATES/cache"
		echo "$line" > "$stamp"
	fi
	if [ $result = FAIL ]; then
		echo "      $why. Log: $log"
		grep -E '^Error|violated|OutOfMemory|Exception' "$log" | head -5 | sed 's/^/      /'
		rm -rf "$work"
		return 1
	fi
	rm -rf "$work"
	return 0
}

pool() {
	local mode=$1; shift
	local start budget used=0 fail=0 cfg h pid rc i started
	local -a pending=()
	local -A cost=()
	start=$(date +%s)
	budget=$(to_mb "$TLC_MEM")
	# The mode deep runs only the deep configurations.
	if [ "$mode" = deep ]; then
		local -a deep=()
		for cfg in "$@"; do ! is_expect "$cfg" && is_deep "$cfg" && deep+=("$cfg"); done
		set -- "${deep[@]}"
	fi
	echo "== TLC: $# configurations, mode $mode, up to $JOBS at a time in $TLC_MEM"
	while read -r cfg; do pending+=("$cfg"); done < <(
		for cfg in "$@"; do echo "$(weight "$mode" "$cfg") $cfg"; done | sort -rn | cut -d' ' -f2)

	# Start the first pending run that fits; else wait for a run to end.
	while [ ${#pending[@]} -gt 0 ] || [ ${#cost[@]} -gt 0 ]; do
		started=0
		if [ ${#cost[@]} -lt "$JOBS" ]; then
			for i in "${!pending[@]}"; do
				cfg=${pending[$i]}
				h=$(( $(to_mb "$(heap_for "$mode" "$cfg")") + JVM_EXTRA_MB ))
				if [ $((used + h)) -le "$budget" ] || [ ${#cost[@]} -eq 0 ]; then
					run_one "$mode" "$cfg" &
					cost[$!]=$h
					used=$((used + h))
					unset 'pending[i]'
					pending=("${pending[@]}")
					started=1
					break
				fi
			done
		fi
		[ $started -eq 1 ] && continue
		wait -n -p pid
		rc=$?
		[ $rc -eq 0 ] || fail=1
		used=$((used - cost[$pid]))
		unset 'cost[$pid]'
	done
	echo "== TLC: done in $(fmt_time $(( $(date +%s) - start ))). Logs: $STATES/logs/"
	[ $fail -eq 0 ] || { echo "FAIL: at least one configuration failed (see above)"; return 1; }
}

case ${1:-} in
	run) shift; run_one "$@" ;;
	pool) shift; pool "$@" ;;
	*) echo "usage: $0 pool|run <mode> <cfg>..." >&2; exit 2 ;;
esac
