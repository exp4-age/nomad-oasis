#!/bin/bash
# Give the members of one or more NOMAD user groups write access to this Oasis.
#
#   scripts/sync-upload-group.sh GROUP_ID...           apply changes
#   scripts/sync-upload-group.sh --check GROUP_ID...   only show what would change
#
# NOMAD cannot restrict uploads to a group, only to a list of usernames
# (auth.authorized_users). This script copies the members of all given groups into
# NOMAD_AUTH_AUTHORIZED_USERS in .env and recreates the services that use it.
# See "Restricting uploads to groups" in the README.
set -euo pipefail
cd "$(dirname "$(realpath "$0")")/.."

check=; [ "${1:-}" = --check ] && { check=1; shift; }
: "${1:?usage: $0 [--check] GROUP_ID...}"
var=NOMAD_AUTH_AUTHORIZED_USERS
failed=.env.sync-failed

log() { echo "$(date -Is) $*"; }
die() { log "ERROR: $*"; exit 1; }

exec 9< "$0"; flock -n 9 || exit 0
[ "$(grep -c "^$var=" .env)" = 1 ] || die ".env needs exactly one $var line"
grep -qi '^NOMAD_AUTH_REJECT_UNAUTHORIZED_USERS=false$' .env ||
  die ".env needs NOMAD_AUTH_REJECT_UNAUTHORIZED_USERS=false, otherwise everybody else is locked out"

# One line: the usernames as JSON, then the number of uploads/entries in processing.
# Any group or user that cannot be looked up is an error, so an outage never removes people.
out=$(docker compose exec -T app python -W ignore - "$@" 2>/dev/null <<'EOF'
import json, re, sys
from nomad import infrastructure
infrastructure.setup()
from nomad.datamodel import User
from nomad.mongo.groups import get_mongo_user_group
from nomad.processing import Entry, Upload

ids = {m.user_id for g in sys.argv[1:] for m in get_mongo_user_group(g).members_info}
names = sorted({User.get(user_id=i).username.lower() for i in ids})
assert names and all(re.fullmatch(r'[a-z0-9._@+-]+', n) for n in names)
done = ['SUCCESS', 'FAILURE', 'READY']
busy = sum(c.objects(process_status__nin=done).count() for c in (Upload, Entry))
print('SYNC', json.dumps(names, separators=(',', ':')), busy)
EOF
) || die "cannot read group $* from the app service"
read -r _ users busy <<< "$(grep '^SYNC ' <<< "$out")"
[ -n "${busy:-}" ] || die "unexpected answer from the app service"

# Services that still run with another list. Recreating north ends open Jupyter
# sessions, so it waits until there are none.
stale=()
for s in app worker north; do
  id=$(docker compose ps -q "$s"); [ -n "$id" ] || die "service $s is not running"
  [ "$(docker compose exec -T "$s" printenv $var || true)" = "$users" ] && continue
  if [ "$s" = north ] && docker ps --format '{{.Names}}' | grep -q '^nomad_oasis_north-'; then
    [ -z "$check" ] || log "north waits for open Jupyter sessions"
    continue
  fi
  # Never deploy a newly pulled image by accident.
  image=$(docker inspect -f '{{.Config.Image}}' "$id")
  [ "$(docker inspect -f '{{.Image}}' "$id")" = "$(docker image inspect -f '{{.Id}}' "$image")" ] ||
    die "a new $image was pulled but not deployed, run the update first"
  stale+=("$s")
done

if [ -n "$check" ]; then
  log "groups: $users"; log ".env:   $(sed -n "s/^$var=//p" .env)"
  log "to recreate: ${stale[*]:-nothing}, in processing: $busy"; exit 0
fi
[ ${#stale[@]} -gt 0 ] || exit 0
[ "$busy" = 0 ] || exit 0                                     # try again next time
[ "$(cat $failed 2>/dev/null)" != "$users" ] || exit 0        # this list failed before

recreate() {
  docker compose up -d --no-deps --pull never --wait --wait-timeout 300 "${stale[@]}" 9<&- &&
    docker compose exec -T proxy nginx -s reload              # nginx keeps old addresses
}

log "new list $users, recreating ${stale[*]}"
cp -p .env .env.previous
cp -p .env .env.new
sed -i "s|^$var=.*|$var=$users|" .env.new
mv .env.new .env
if recreate; then
  rm -f $failed
  log "done"
else
  echo "$users" > $failed
  cp -p .env.previous .env
  recreate || die "failed, and the old list did not start either"
  die "failed, old list restored. Delete $failed to try again"
fi
