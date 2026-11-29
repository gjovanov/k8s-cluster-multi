#!/usr/bin/env bash
# The rotation's arithmetic and the names (files/lib.sh), on names with known dates. No cluster,
# no network, no root. Run it after changing lib.sh (the role runs it on every install):
#   bash roles/app-backups/tests/test-rotation.sh
set -euo pipefail
HERE="$(dirname "$(readlink -f "$0")")"
CFG="$(mktemp)"
trap 'rm -f "$CFG"' EXIT
fails=0
now="$(date -u -d '2026-12-31 03:00:00' +%s)" # a Thursday

load() { # load <app>: lib.sh as that app would see it
  printf 'APP=%s\nAPP_NS=%s\nAPP_DB=db\n' "$1" "$1" > "$CFG"
  export APP_CONFIG_FILE="$CFG" APP_OFFSITE_FILE=/dev/null
  # shellcheck source=../files/lib.sh
  . "$HERE/../files/lib.sh"
}
expect() { # expect <name> <keep|drop> <days> <sunday-days> <why>
  local got
  got="$(verdict "$1" "$now" "$3" "$4")"
  if [ "$got" = "$2" ]; then echo "ok    $2  $1  ($3/$4: $5)"; else echo "FAIL  $1: $got, expected $2 ($3/$4: $5)"; fails=$((fails + 1)); fi
}
name() { # name <name> <yes|no>
  local got
  if is_backup_name "$1"; then got=yes; else got=no; fi
  if [ "$got" = "$2" ]; then echo "ok    name $2  $1"; else echo "FAIL  name $1: $got, expected $2"; fails=$((fails + 1)); fi
}

load roomler
# On mars: 14 days, Sundays 35.
expect roomler-20261231T011500Z-nightly.archive.gz keep 14 35 'today'
expect roomler-20261218T011500Z-nightly.archive.gz keep 14 35 '13 days, a Friday'
expect roomler-20261217T011500Z-nightly.archive.gz drop 14 35 '14 days and an hour, a Thursday'
expect roomler-20261220T100000Z-pre-v1.2.archive.gz keep 14 35 'a dump before a deploy, 11 days'
expect roomler-20261213T011500Z-nightly.archive.gz keep 14 35 'a Sunday, 18 days'
expect roomler-20261129T011500Z-nightly.archive.gz keep 14 35 'a Sunday, 32 days'
expect roomler-20261128T192732Z-safety.archive.gz drop 14 35 'a Saturday, 33 days'
expect roomler-20261122T011500Z-nightly.archive.gz drop 14 35 'a Sunday, 39 days'
expect roomler-20261129T011500Z-nightly.manifest.json.age keep 14 35 'a manifest on the remote, a Sunday, 32 days'
# Off mars, a shorter rotation (roomler-ai's): 3 days, Sundays 14.
expect roomler-20261229T011500Z-nightly.archive.gz.age keep 3 14 'two days'
expect roomler-20261228T011500Z-nightly.archive.gz.age drop 3 14 'three days and two hours, a Monday'
expect roomler-20261227T011500Z-nightly.archive.gz.age keep 3 14 'a Sunday, four days'
expect roomler-20261220T011500Z-nightly.archive.gz.age keep 3 14 'a Sunday, eleven days'
expect roomler-20261213T011500Z-nightly.archive.gz.age drop 3 14 'a Sunday, eighteen days'

name roomler-20261128T192732Z-pre-release2.archive.gz yes
name roomler-20261128T192732Z.archive.gz yes
name roomler-20261128T192732Z-nightly.manifest.json yes
name roomler-20261128T192732Z-nightly.archive.gz.age yes
name roomler-latest.archive.gz no
name roomler-20261128T192732Z-Pre.archive.gz no
name roomler-20261128T192732Z-nightly.archive.gz.part no
# One app's names are never another's, though one name starts with the other.
name roomler-ai-20261128T192732Z-nightly.archive.gz no
name notes.txt no
[ "$(stamp_of roomler-20261128T192732Z-pre-v1.2.archive.gz.age)" = 20261128T192732Z ] || { echo "FAIL stamp_of"; fails=$((fails + 1)); }
[ "$(manifest_of roomler-20261128T192732Z-pre-v1.2.archive.gz)" = roomler-20261128T192732Z-pre-v1.2.manifest.json ] \
  || { echo "FAIL manifest_of"; fails=$((fails + 1)); }

load roomler-ai
name roomler-ai-20261128T192732Z-nightly.archive.gz yes
name roomler-20261128T192732Z-nightly.archive.gz no
[ "$(stamp_of roomler-ai-20261128T192732Z-nightly.archive.gz)" = 20261128T192732Z ] || { echo "FAIL stamp_of with a dash in the app's name"; fails=$((fails + 1)); }
expect roomler-ai-20261227T011000Z-nightly.archive.gz keep 3 14 'a Sunday, four days, an app with a dash'

if [ "$fails" -eq 0 ]; then echo "rotation: all as expected"; else echo "rotation: $fails wrong"; exit 1; fi
