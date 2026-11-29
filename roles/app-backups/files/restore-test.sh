#!/usr/bin/env bash
# One app's weekly restore test (cron, Sundays). Nothing in the cluster is touched. Through the
# dispatcher:
#
#   app-backup <app> restore-test                   the newest dump
#   app-backup <app> restore-test <archive-name>    another one
#   app-backup <app> restore-test --no-offsite      without the offsite check
#
# The dump is restored into a throwaway mongo:7 container, without a network and with its TTL
# monitor off, and every collection's count compared with the dump's manifest (what mongodump said
# it wrote). The TTL monitor is off because a restore of minutes is long enough for it to expire
# documents of collections with a TTL index, which then count short of the manifest: on
# 2026-11-29 that failed a good dump of roomler-ai by 1 to 85 documents in five collections.
# Then the offsite copies are downloaded and compared byte for byte with what was sent: a listing
# that shows a file says nothing about whether its bytes are there. The age key is not on mars, so
# what is compared there is the encrypted copy. Writes status/restore-test.json; exits non-zero on
# any failure.
set -euo pipefail
# shellcheck source=lib.sh
. "$(dirname "$(readlink -f "$0")")/lib.sh"

ARCHIVE=""
OFFSITE=1
while [ $# -gt 0 ]; do
  case "$1" in
    --no-offsite) OFFSITE=0; shift ;;
    -h | --help) sed -n '2,18p' "$0"; exit 0 ;;
    -*) die "unknown argument: $1 (see --help)" ;;
    *) ARCHIVE="$(basename "$1")"; shift ;;
  esac
done

require docker jq flock
take_lock 600
mkdir -p "$APP_BACKUP_DIR/log" "$APP_STATUS"
ARCHIVE="${ARCHIVE:-$(newest_archive)}"
[ -n "$ARCHIVE" ] || die "no dump in $APP_BACKUP_DIR"
[ -f "$APP_BACKUP_DIR/$ARCHIVE" ] || die "no such dump in $APP_BACKUP_DIR: $ARCHIVE"
MANIFEST="$APP_BACKUP_DIR/$(manifest_of "$ARCHIVE")"

RESULT=fail
DETAIL="$(jq -n -c --arg archive "$ARCHIVE" '{archive: $archive}')"
CONT="app-restore-test-$APP-$$"
finish() {
  # -v: the mongo image's /data/db is an anonymous volume, which a plain rm -f leaves behind.
  docker rm -f -v "$CONT" >/dev/null 2>&1 || true
  if [ "$RESULT" = fail ]; then
    DETAIL="$(jq -c --arg reason "$DIE_REASON" '. + {reason: $reason}' <<<"$DETAIL" 2>/dev/null || printf '%s' "$DETAIL")"
  fi
  write_status restore-test "$RESULT" "$DETAIL" || true
}
trap finish EXIT

START="$(date +%s)"
log "restore test ($APP): $ARCHIVE"
if [ -f "$MANIFEST" ]; then
  [ "$(sha256sum "$APP_BACKUP_DIR/$ARCHIVE" | cut -c1-64)" = "$(jq -r '.sha256' "$MANIFEST")" ] || die "$ARCHIVE does not match its manifest's sha256"
fi
docker run -d --rm --name "$CONT" --network none --memory "$APP_RESTORE_MEMORY" "$APP_MONGO_IMAGE" \
  --quiet --setParameter ttlMonitorEnabled=false >/dev/null \
  || die "docker could not start $APP_MONGO_IMAGE"
up=0
for _ in $(seq 1 60); do
  if [ "$(docker exec "$CONT" mongosh --quiet --eval 'db.runCommand({ ping: 1 }).ok' 2>/dev/null | tr -d '\r')" = 1 ]; then up=1; break; fi
  sleep 1
done
[ "$up" = 1 ] || die "the throwaway mongod did not come up within a minute"

RLOG="$APP_BACKUP_DIR/log/restore-test.mongorestore.log"
if ! docker exec -i "$CONT" mongorestore --archive --gzip < "$APP_BACKUP_DIR/$ARCHIVE" > "$RLOG" 2>&1; then
  die "mongorestore refused $ARCHIVE: THE DUMP DOES NOT RESTORE (see $RLOG)"
fi
FAILED="$(sed -n -E 's/.* ([0-9]+) document\(s\) failed to restore.*/\1/p' "$RLOG" | tail -n 1)"
[ "${FAILED:-0}" = 0 ] || die "mongorestore: $FAILED document(s) failed to restore (see $RLOG)"

GOT="$(docker exec "$CONT" mongosh --quiet --eval "
  const d = db.getSiblingDB('$APP_DB'); const o = {};
  d.getCollectionNames().sort().forEach((c) => { o[c] = d.getCollection(c).countDocuments({}) });
  print(JSON.stringify(o))" | tr -d '\r' | tail -n 1)"
jq -e 'type == "object"' >/dev/null <<<"$GOT" || die "could not count the restored collections: $GOT"
for c in $APP_REQUIRED; do
  [ "$(jq -r --arg c "$c" '.[$c] // 0' <<<"$GOT")" -gt 0 ] || die "the restored database holds no $c"
done
if [ -f "$MANIFEST" ]; then
  DIFF="$(jq -c -n --argjson want "$(jq -c '.collections' "$MANIFEST")" --argjson got "$GOT" \
    '[$want | to_entries[] | select(($got[.key] // -1) != .value) | {collection: .key, dumped: .value, restored: ($got[.key] // null)}]')"
  [ "$DIFF" = "[]" ] || die "restored counts differ from the dump's manifest: $DIFF"
  COMPARED=true
else
  log "WARN $ARCHIVE has no manifest: counts not compared"
  COMPARED=false
fi
DOCS="$(jq '[.[]] | add // 0' <<<"$GOT")"
COLLS="$(jq 'length' <<<"$GOT")"
SECS=$(( $(date +%s) - START ))
log "restored $DOCS documents in $COLLS collections in ${SECS}s; counts as the manifest says: $COMPARED"
DETAIL="$(jq -n -c --arg archive "$ARCHIVE" --argjson documents "$DOCS" --argjson collections "$COLLS" \
  --argjson compared "$COMPARED" --argjson seconds "$SECS" \
  '{archive: $archive, documents: $documents, collections: $collections, countsCompared: $compared, seconds: $seconds, offsite: "skipped"}')"

if [ "$OFFSITE" = 1 ] && [ -n "$APP_OFFSITE_REMOTE" ] && [ -n "${APP_BACKUP_AGE_RECIPIENT:-}" ]; then
  require rclone
  CLOG="$APP_BACKUP_DIR/log/restore-test.rclone-check.log"
  if rclone check "$APP_STAGE" "$APP_OFFSITE_REMOTE" --one-way --download --include "$APP-[0-9]*.age" > "$CLOG" 2>&1; then
    DETAIL="$(jq -c '.offsite = "ok"' <<<"$DETAIL")"
    log "offsite: every staged copy is on $APP_OFFSITE_REMOTE, byte for byte"
  else
    DETAIL="$(jq -c '.offsite = "fail"' <<<"$DETAIL")"
    die "offsite copies missing or different on $APP_OFFSITE_REMOTE (see $CLOG)"
  fi
fi
RESULT=ok
log "restore test passed"
