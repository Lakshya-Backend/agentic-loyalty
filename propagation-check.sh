#!/usr/bin/env bash
# propagation-check — did fix X actually reach every release branch?
#
# THE PROBLEM
#
# On a fleet of per-customer release branches, fixes propagate by cherry-pick, not
# merge. `git branch --contains <sha>` therefore reports FALSE for branches that
# genuinely have the fix, because the cherry-picked copy is a different commit
# object with a different SHA. On a fleet where nothing is ever merged, that
# command is wrong for every single branch — it looks authoritative and tells you
# the opposite of the truth.
#
# THE FIX
#
# Compare by PATCH-ID, not SHA. A patch-id is a hash of the diff itself, so a
# cherry-pick of the same change has the same patch-id on every branch. `git cherry`
# does exactly this comparison. Subject matching is kept as a secondary signal,
# because a cherry-pick that was hand-resolved through a conflict produces a
# DIFFERENT diff — and therefore a different patch-id — while still being the same
# fix. Patch-id alone under-reports those; subject alone over-reports unrelated
# commits. Reporting both, separately, is the honest answer.
#
# USAGE
#   ./propagation-check.sh <commit-ish> [branch-glob ...]
#   ./propagation-check.sh a1b2c3d 'release/*' 'customer-*/release-*'
#
# Exits 1 if any branch is missing the fix, so it works in CI.

set -uo pipefail

COMMIT="${1:-}"
if [ -z "$COMMIT" ]; then
  sed -n '3,30p' "$0" | sed 's/^# \?//'
  exit 2
fi
shift
GLOBS=("$@")
[ ${#GLOBS[@]} -eq 0 ] && GLOBS=('release/*')

git rev-parse --verify --quiet "$COMMIT^{commit}" >/dev/null || {
  echo "not a commit: $COMMIT" >&2; exit 2; }

SHA=$(git rev-parse --short "$COMMIT")
SUBJECT=$(git log -1 --format=%s "$COMMIT")
# Patch-id is stable across cherry-picks; --stable keeps it stable across git versions.
TARGET_PID=$(git show "$COMMIT" | git patch-id --stable | awk '{print $1}')

printf 'fix     %s  %s\n' "$SHA" "$SUBJECT"
printf 'patch   %s\n\n' "${TARGET_PID:0:16}"

BRANCHES=()
for g in "${GLOBS[@]}"; do
  while IFS= read -r b; do [ -n "$b" ] && BRANCHES+=("$b"); done \
    < <(git for-each-ref --format='%(refname:short)' "refs/remotes/origin/$g" 2>/dev/null)
done
[ ${#BRANCHES[@]} -eq 0 ] && { echo "no branches matched: ${GLOBS[*]}" >&2; exit 2; }

printf '%-46s %-10s %s\n' "BRANCH" "VERDICT" "EVIDENCE"
printf '%-46s %-10s %s\n' "$(printf '%.0s-' {1..46})" "----------" "--------"

missing=0
for b in "${BRANCHES[@]}"; do
  verdict="MISSING"; evidence="no matching patch-id or subject"

  # Ancestor: the literal commit is in this branch's history.
  if git merge-base --is-ancestor "$COMMIT" "$b" 2>/dev/null; then
    verdict="PRESENT"; evidence="ancestor (direct)"
  else
    # git cherry marks '-' for commits whose patch-id already exists upstream.
    # Ask it about OUR commit relative to the branch: '-' means the branch has it.
    if git cherry "$b" "$COMMIT" "$COMMIT~1" 2>/dev/null | grep -q '^-'; then
      verdict="PRESENT"; evidence="patch-id match (cherry-picked)"
    else
      # Conflict-resolved pick: same intent, different diff. Subject is the signal.
      hit=$(git log "$b" --format='%h' --fixed-strings --grep="$SUBJECT" -1 2>/dev/null)
      if [ -n "$hit" ]; then
        verdict="LIKELY"; evidence="subject match at $hit (diff differs — verify by hand)"
      fi
    fi
  fi

  [ "$verdict" = "MISSING" ] && missing=$((missing+1))
  printf '%-46s %-10s %s\n' "${b#origin/}" "$verdict" "$evidence"
done

echo
if [ "$missing" -gt 0 ]; then
  echo "$missing branch(es) missing this fix."
  exit 1
fi
echo "all matched branches carry this fix."
