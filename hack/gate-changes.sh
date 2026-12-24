#!/usr/bin/env bash
# List the Kueue feature gates whose default changed between two refs, for
# example a promotion to Beta that turns a gate on.
#
# Usage: KUEUE=<Kueue repository> hack/gate-changes.sh <old> <new>
#
# The model uses the gate defaults of the pinned ref (README.md, "Feature
# gates"). The drift tool does not see a new default, because no function
# changes (docs/drift-detection.md, "Limits"). So the nightly pin bump
# stops if this script lists a gate. A new gate and a removed gate are not
# in the list: the code that reads them changes, and the drift tool sees
# that code.
#
# The script prints one line for each changed gate and exits with 1, or
# prints nothing and exits with 0. KUEUE defaults to ../kueue-main, from
# the root of this repository.
set -euo pipefail
export LC_ALL=C

if [ $# -ne 2 ]; then
	echo "usage: KUEUE=<Kueue repository> hack/gate-changes.sh <old> <new>" >&2
	exit 2
fi
cd "$(git rev-parse --show-toplevel)"
kueue=${KUEUE:-../kueue-main}

# gates <ref> prints "<gate> <default>" for each gate of
# defaultVersionedFeatureGates, sorted. The default is the one of the last
# version spec of the gate. A new spec with the same default (for example
# a lock at GA) does not change it.
gates() {
	git -C "$kueue" show "$1:pkg/features/kube_features.go" | awk '
		/^var defaultVersionedFeatureGates = / { in_map = 1; next }
		in_map && /^}/ { exit }
		in_map && /^\t[A-Za-z0-9_]+: \{$/ { gate = $1; sub(/:$/, "", gate); def = "?"; next }
		in_map && gate != "" && /^\t},?$/ { print gate, def; gate = ""; next }
		in_map && gate != "" && /Default: *true/ { def = "true" }
		in_map && gate != "" && /Default: *false/ { def = "false" }
	' | sort
}

old=$(gates "$1")
new=$(gates "$2")
if [ -z "$old" ] || [ -z "$new" ]; then
	echo "no defaultVersionedFeatureGates in pkg/features/kube_features.go" >&2
	exit 2
fi
# join prints the gates at both refs: the gate, the old default, the new
# default.
changed=$(join <(echo "$old") <(echo "$new") | awk '$2 != $3 { print $1 ": " $2 " -> " $3 }')
if [ -n "$changed" ]; then
	echo "$changed"
	exit 1
fi
