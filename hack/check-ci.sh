#!/usr/bin/env bash
# Runs the checks of the model in GitHub Actions, not on this machine
# ("make check-ci"). CI runs each TLC configuration in its own job, so a
# check takes about as long as the longest configuration.
#
# 1. Make a commit of HEAD and the changes of the tracked files. The
#    working tree, the index and the branch do not change. Untracked files
#    are not in the commit: the repository is public, so the script does
#    not push files that nobody added to Git.
# 2. Push the commit to a temporary branch ci/<branch>-<time>.
# 3. Start the workflow check.yml on that branch with the mode MODE.
# 4. Wait for the run, and print the result and the failed jobs. If a job
#    failed, download the TLC logs of the failed jobs to states/ci/<run>.
# 5. Delete the temporary branch, also when the script stops early.
#
# Variables: MODE (check, full or deep, default check), CI_REMOTE (default
# origin). The exit code is 0 only if the run passed. The mode deep runs
# for hours (README.md, "The time of a CI job"), and the script waits for
# it.

set -euo pipefail

mode=${MODE:-check}
remote=${CI_REMOTE:-origin}
case $mode in check|full|deep) ;; *) echo "MODE must be check, full or deep" >&2; exit 2;; esac

url=$(git remote get-url "$remote")
repo=$(printf '%s\n' "$url" | sed -E 's#^(git@github.com:|https://github.com/)##; s#\.git$##')

untracked=$(git ls-files --others --exclude-standard)
if [ -n "$untracked" ]; then
	echo "== These untracked files are not in the check (git add them to include them):"
	printf '   %s\n' $untracked
fi

# The commit of the working tree, made with a temporary index.
index=$(mktemp)
trap 'rm -f "$index"' EXIT
cp "$(git rev-parse --git-path index)" "$index"
GIT_INDEX_FILE=$index git add -u
tree=$(GIT_INDEX_FILE=$index git write-tree)
commit=$(git commit-tree "$tree" -p HEAD -m "CI check of $(git rev-parse --short HEAD) and the changes of the tracked files")

name=$(git rev-parse --abbrev-ref HEAD | tr '/' '-')
branch="ci/$name-$(date +%Y%m%d-%H%M%S)"
# grep hides the hint of GitHub to open a pull request for the branch.
git push -q "$remote" "$commit:refs/heads/$branch" 2>&1 | { grep -v '^remote:' || true; }
trap 'rm -f "$index"; git push -q "$remote" --delete "$branch" >/dev/null 2>&1 || true' EXIT
echo "== Pushed $commit to $branch"

gh workflow run check.yml --repo "$repo" --ref "$branch" -f mode="$mode" >/dev/null

# The run appears in the list a few seconds after the start.
id=
for _ in $(seq 30); do
	id=$(gh run list --repo "$repo" --workflow check.yml --branch "$branch" \
		--event workflow_dispatch --limit 1 --json databaseId -q '.[0].databaseId')
	[ -n "$id" ] && break
	sleep 2
done
[ -n "$id" ] || { echo "The run did not start." >&2; exit 1; }
echo "== Mode $mode: https://github.com/$repo/actions/runs/$id"

start=$(date +%s)
rc=0
gh run watch "$id" --repo "$repo" --exit-status --interval 30 >/dev/null 2>&1 || rc=$?

gh run view "$id" --repo "$repo" --json conclusion,jobs -q '
	"== Result: \(.conclusion) (\([.jobs[] | select(.conclusion == "success")] | length) of \(.jobs | length) jobs passed)",
	(.jobs[] | select(.conclusion != "success" and .conclusion != "skipped") | "FAIL  \(.name)  \(.url)")'
echo "== Time: $(( ($(date +%s) - start) / 60 )) min"

# The TLC logs of the failed jobs, with the traces, so that a failure needs
# no local TLC run.
if [ "$rc" -ne 0 ]; then
	logs="states/ci/$id"
	if gh run download "$id" --repo "$repo" -p 'tlc-log-*' -D "$logs" >/dev/null 2>&1; then
		echo "== TLC logs of the failed jobs: $logs"
	fi
fi
exit "$rc"
