#!/bin/sh
# Check which open findings of Controllers each configuration keeps on
# (the header of tla-plus/Controllers/Controllers.tla lists the findings):
#   - a correct or witness configuration turns all findings off;
#   - a finding configuration keeps exactly one finding on;
#   - a broken configuration keeps at most one finding on.
# Two findings can break the same property, so the "expect:" line alone
# does not show that a configuration fails for the correct finding.
# When a finding is fixed (AGENTS.md, rule 16), remove it here too.
set -e
cd "$(dirname "$0")/../tla-plus/Controllers"
rc=0
for cfg in MCControllers*.cfg; do
  on=$(awk '
    $2 == "<-" { ov[$1] = $3 }
    $2 == "="  { c[$1] = $3 }
    /^INVARIANTS/ { inv = 1; next }
    /^[A-Z]/ { inv = 0 }
    inv && $1 == "PodCapacitySafety" { podcap = 1 }
    END {
      # 1 and 6: DropFromCache. The override of 6 also needs
      # RequeueOnPatchFailAlways. Another variant of DropFromCache is a
      # broken variant: it turns 1 off.
      d = ov["DropFromCache"]
      if (d == "" || d == "DropFromCacheKeepAssumed") f = f " 1"
      if (d == "" || d == "DropFromCacheKeepReserved" ||
          ov["RequeueOnPatchFail"] != "RequeueOnPatchFailAlways") f = f " 6"
      if (ov["PatchApplies"] != "PatchAppliesIfActive") f = f " 2"
      if (c["AmbiguousErrors"] != "FALSE") f = f " 3"
      if (c["JobStatusLag"] != "FALSE") f = f " 4"
      if (c["EvictInFlight"] != "FALSE") f = f " 5"
      if (c["TerminatingPods"] != "FALSE" && podcap) f = f " 7"
      if (c["WorkloadDeletion"] != "FALSE" && ov["FinalizerRemovable"] != "FinalizerRemovableIfDrained") f = f " 8"
      if (c["CQDeletion"] != "FALSE" && ov["CQAcceptsAssume"] != "CQAcceptsAssumeIfActive") f = f " 9"
      if (c["WaitForPodsReady"] != "FALSE" && ov["PreemptDT"] != "PreemptKeepsDT") f = f " 10"
      if (ov["JobCopy"] != "JobReadsCurrent") f = f " 11"
      if (ov["PreemptApplies"] != "PreemptAppliesIfNotFinished") f = f " 12"
      if (ov["PreemptAdmitted"] != "PreemptKeepsAdmitted") f = f " 13"
      print f
    }' "$cfg")
  n=$(echo $on | wc -w)
  case $cfg in
    *.finding-*) ok=$([ "$n" -eq 1 ] && echo y || echo n); want="exactly one" ;;
    *.broken-*)  ok=$([ "$n" -le 1 ] && echo y || echo n); want="at most one" ;;
    *)           ok=$([ "$n" -eq 0 ] && echo y || echo n); want="no" ;;
  esac
  if [ "$ok" = n ]; then
    echo "FAIL: tla-plus/Controllers/$cfg: open findings on:${on:- none}; want $want"
    rc=1
  fi
done
[ $rc -eq 0 ] && echo "findings: each configuration keeps the expected open findings on"
exit $rc
