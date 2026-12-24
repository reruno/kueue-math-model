#!/usr/bin/env bash
# Write a new pinned Kueue ref in all the places that name the pin.
#
# Usage: KUEUE=<Kueue repository> hack/bump-pin.sh <sha>
#
# <sha> is the full commit of kubernetes-sigs/kueue. KUEUE is a Git
# repository that has the commit (default ../kueue-main, from the root of
# this repository). The script reads the commit date there, and checks
# that each path that a link names at the pin also exists at <sha>.
#
# The pin is the first kubernetes-sigs/kueue/tree/<sha> link in README.md
# (the Makefile reads it from there). The script replaces the old sha in
# each file that Git tracks, and the old date in "(main, <date>)" and
# "(`main`, <date>)" in these files: the "Kueue ref" lines in README.md
# and in the header of each spec, and the links to the code at the pin. A
# short sha in prose (for example "the pin bump to `e79c27d2`") is history
# and does not change.
#
# The script only edits files: it does not commit. If the pin already is
# <sha>, it changes nothing and prints "unchanged".
set -euo pipefail

new=${1:-}
if ! [[ $new =~ ^[0-9a-f]{40}$ ]]; then
	echo "usage: KUEUE=<Kueue repository> hack/bump-pin.sh <40-character sha>" >&2
	exit 2
fi
cd "$(git rev-parse --show-toplevel)"
kueue=${KUEUE:-../kueue-main}

old=$(sed -n 's|.*kubernetes-sigs/kueue/tree/\([0-9a-f]\{40\}\).*|\1|p' README.md | head -1)
if [ -z "$old" ]; then
	echo "README.md has no kubernetes-sigs/kueue/tree/<sha> link" >&2
	exit 1
fi
if [ "$old" = "$new" ]; then
	echo "unchanged: the pin already is $new"
	exit 0
fi

date=$(git -C "$kueue" show -s --format=%cs "$new^{commit}")
# The old date is on the "(`main`, <date>)" line after the pin in README.md.
old_date=$(sed -n "/$old/,/(\`main\`, /s/.*(\`main\`, \([0-9-]\{10\}\)).*/\1/p" README.md | head -1)
if [ -z "$old_date" ]; then
	echo "README.md has no (\`main\`, <date>) after the pin" >&2
	exit 1
fi

# A link to a file or a folder at the pin must not break.
missing=0
for p in $(git grep -ho "kubernetes-sigs/kueue/\(tree\|blob\)/$old/[^)>#\` ]*" | sed "s|.*/$old/||" | sort -u); do
	if ! git -C "$kueue" cat-file -e "$new:${p%/}" 2>/dev/null; then
		echo "a link names $p, which is not at $new" >&2
		missing=1
	fi
done
if [ "$missing" -ne 0 ]; then
	exit 1
fi

mapfile -t files < <(git grep -l "$old")
for f in "${files[@]}"; do
	sed -i -e "s/$old/$new/g" \
		-e "s/(main, $old_date)/(main, $date)/g" \
		-e "s/(\`main\`, $old_date)/(\`main\`, $date)/g" "$f"
done
echo "pinned $new ($date), was $old ($old_date), in:"
printf '  %s\n' "${files[@]}"
