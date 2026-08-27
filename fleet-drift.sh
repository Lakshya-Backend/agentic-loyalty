#!/usr/bin/env bash
# fleet-drift — is what's RUNNING what you think you shipped?
#
# THE PROBLEM
#
# A build pipeline that pushes an image is not a deploy. On a fleet of stacks whose
# compose files are live-edited on the host rather than held in git, three states
# drift apart silently:
#
#   1. the branch tip you believe is live
#   2. the image tag pinned in the host's compose file
#   3. the image the container is ACTUALLY running
#
# Every one of these has bitten in practice:
#   - a green build against the wrong branch (bare `actions/checkout` with no `ref:`
#     builds whatever branch it is dispatched on)
#   - a pull that silently no-ops because the pin still points at the old tag
#   - a pin bumped to a tag that was never pushed, so the pull 404s and the old
#     container keeps serving
#   - a container running an image whose tag was later re-pushed to different content
#
# The failure mode they share: the deploy LOOKS successful. Nothing errors. You find
# out when a fix you shipped days ago turns out never to have been running.
#
# So compare all three, per stack, and alert on divergence rather than on failure.
#
# USAGE
#   ./fleet-drift.sh fleet.conf
#
# fleet.conf — one stack per line, '#' comments allowed:
#   <label> <ssh-host> <container> <compose-path> <expected-branch>
#   web-a   deploy@10.0.0.4  app-web    /opt/web-a/docker-compose.yml   release/main
#
# Exits 1 on any drift, so it works from cron or CI.

set -uo pipefail

CONF="${1:-}"
[ -z "$CONF" ] || [ ! -f "$CONF" ] && { sed -n '3,32p' "$0" | sed 's/^# \?//'; exit 2; }

printf '%-12s %-22s %-22s %-22s %s\n' "STACK" "GIT TIP" "COMPOSE PIN" "RUNNING" "VERDICT"
printf '%-12s %-22s %-22s %-22s %s\n' "-----" "-------" "-----------" "-------" "-------"

drift=0
while read -r label host container compose branch; do
  case "${label:-}" in ''|\#*) continue ;; esac

  # (1) what git says the branch tip is
  tip=$(git rev-parse --short "origin/$branch" 2>/dev/null || echo "unknown")

  # (2) what the host's compose file pins. Live-edited, not in git — the whole reason
  #     this check exists. Take the last path segment as the tag.
  pin=$(ssh -o ConnectTimeout=10 -o BatchMode=yes "$host" \
          "grep -oE 'image:[[:space:]]*[^[:space:]]+' '$compose' 2>/dev/null | head -1" \
        2>/dev/null | sed 's/.*://' | tr -d ' ')
  [ -z "$pin" ] && pin="unreachable"

  # (3) what the container is genuinely running, which is the only ground truth
  run=$(ssh -o ConnectTimeout=10 -o BatchMode=yes "$host" \
          "docker inspect '$container' --format '{{.Config.Image}}' 2>/dev/null" \
        2>/dev/null | sed 's/.*://' | tr -d ' ')
  [ -z "$run" ] && run="not running"

  verdict="OK"
  if [ "$pin" = "unreachable" ] || [ "$run" = "not running" ]; then
    verdict="UNREACHABLE"
  elif [ "$pin" != "$run" ]; then
    # The dangerous one: someone bumped the pin but never restarted, or the pull
    # failed. A reboot would then start a container nobody has tested.
    verdict="PIN!=RUNNING"
  elif [ "$tip" != "unknown" ] && [[ "$run" != *"$tip"* ]]; then
    verdict="BEHIND-GIT"
  fi

  [ "$verdict" != "OK" ] && drift=$((drift+1))
  printf '%-12s %-22s %-22s %-22s %s\n' "$label" "$tip" "$pin" "$run" "$verdict"
done < "$CONF"

echo
if [ "$drift" -gt 0 ]; then
  echo "$drift stack(s) drifting."
  echo
  echo "PIN!=RUNNING is the one to act on first: the container is serving something"
  echo "other than what the host is configured to start, so the next restart or reboot"
  echo "silently changes what is in production."
  exit 1
fi
echo "fleet consistent: git tip == compose pin == running image, everywhere."
