#!/bin/sh
# The gateway's fingerprint: what makes a Deploy recreate Kong when its files changed.
#
#   sh utils/stamp-gateway-rev.sh           write the fingerprint into docker-compose.yml
#   sh utils/stamp-gateway-rev.sh --check   say whether it is current (exit 1 if not)
#
# Kong reads volumes/api/kong.yml and kong-entrypoint.sh when its container is CREATED.
# A deploy is `docker compose up`, and compose recreates a container only when the service's
# own definition changed -- a new image, a new variable. An edit to a mounted file is not
# that, so the deploy pulls the new kong.yml, reports success, and Kong goes on serving the
# old routes from memory. Found 2026-12-07: a change that closed a way in was deployed and
# was not in force, and nothing said so.
#
# So the kong service carries SKILLHUB_GATEWAY_REV, a hash of those two files. Change either
# file, run this, commit both: the variable differs, and the next deploy recreates Kong.
# Kong itself ignores the variable (it reads only KONG_*).
set -eu
REPO="$(cd "$(dirname "$0")/.." && pwd)"
COMPOSE="$REPO/docker-compose.yml"
want="$(cat "$REPO/volumes/api/kong.yml" "$REPO/volumes/api/kong-entrypoint.sh" | sha256sum | cut -c1-16)"
have="$(sed -n 's/^ *SKILLHUB_GATEWAY_REV: *"\{0,1\}\([0-9a-f]*\)"\{0,1\} *$/\1/p' "$COMPOSE" | head -1)"

if [ "${1:-}" = "--check" ]; then
  if [ "$have" = "$want" ]; then echo "gateway fingerprint is current ($have)"; exit 0; fi
  echo "gateway fingerprint is STALE: docker-compose.yml says '${have:-nothing}', the files give '$want'."
  echo "A deploy of this would leave Kong on its old configuration. Run: sh utils/stamp-gateway-rev.sh"
  exit 1
fi

[ -n "$have" ] || { echo "No SKILLHUB_GATEWAY_REV line in the kong service of docker-compose.yml."; exit 1; }
if [ "$have" = "$want" ]; then echo "already current ($have)"; exit 0; fi
sed -i "s/^\( *SKILLHUB_GATEWAY_REV: *\).*$/\1\"$want\"/" "$COMPOSE"
echo "stamped $want (was $have). Commit docker-compose.yml together with the gateway files."
