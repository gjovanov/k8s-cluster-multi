#!/usr/bin/env bash
# Put one app's database back from one of its dumps. A dry run unless given --execute. Through the
# dispatcher:
#
#   app-backup <app> restore <archive-name>             what a restore would do; changes nothing
#   app-backup <app> restore <archive-name> --execute   do it
#
# The dump is named in full: there is no "newest" here. With --execute:
#   1. a dump of what is there now, whatever it holds, labelled pre-restore: the way back;
#   2. mongorestore --drop of the dump's database. Each collection in the dump replaces the live
#      one; a collection the dump does not have is left as it is;
#   3. every collection's count compared with the dump's manifest.
# It does not stop or restart the app: that is the app's business (stop its writers first, restart
# its pods after). Where ArgoCD manages the app with selfHeal, a scale to 0 is reverted within
# seconds: pause the Application's automated sync first, and turn it on again after.
set -euo pipefail
HERE="$(dirname "$(readlink -f "$0")")"
# shellcheck source=lib.sh
. "$HERE/lib.sh"

ARCHIVE=""
EXECUTE=0
while [ $# -gt 0 ]; do
  case "$1" in
    --execute) EXECUTE=1; shift ;;
    -h | --help) sed -n '2,16p' "$0"; exit 0 ;;
    -*) die "unknown argument: $1 (see --help)" ;;
    *) ARCHIVE="$(basename "$1")"; shift ;;
  esac
done
[ -n "$ARCHIVE" ] || die "name the dump to restore (they are in $APP_BACKUP_DIR)"
{ is_backup_name "$ARCHIVE" && [[ "$ARCHIVE" == *.archive.gz ]]; } || die "not a dump of $APP: $ARCHIVE"
[ -f "$APP_BACKUP_DIR/$ARCHIVE" ] || die "no such dump in $APP_BACKUP_DIR: $ARCHIVE"
MANIFEST="$APP_BACKUP_DIR/$(manifest_of "$ARCHIVE")"
[ -f "$MANIFEST" ] || die "$ARCHIVE has no manifest, so a restore of it could not be checked"
[ "$(sha256sum "$APP_BACKUP_DIR/$ARCHIVE" | cut -c1-64)" = "$(jq -r '.sha256' "$MANIFEST")" ] || die "$ARCHIVE does not match its manifest's sha256"
[ "$(jq -r '.database // empty' "$MANIFEST")" = "$APP_DB" ] || die "$ARCHIVE holds database $(jq -r '.database // "?"' "$MANIFEST"), not $APP_DB"

require kubectl docker jq flock
take_lock 600
trap close_mongo EXIT

count_live() {
  mongo_eval "const d = m.getDB('$APP_DB'); const o = {};
    d.getCollectionNames().sort().forEach((c) => { o[c] = d.getCollection(c).countDocuments({}) });
    print(JSON.stringify(o));" | tail -n 1
}

open_mongo || die "$APP_MONGO_ERROR"
LIVE="$(count_live)"
jq -e 'type == "object"' >/dev/null <<<"$LIVE" || die "could not count the live collections: $LIVE"
WANT="$(jq -c '.collections' "$MANIFEST")"
log "restore of $APP ($APP_NS/$APP_MONGO_POD, database $APP_DB) from $ARCHIVE, taken $(jq -r '.taken' "$MANIFEST")"
jq -r -n --argjson want "$WANT" --argjson live "$LIVE" '
  ([$want | keys[]] + [$live | keys[]] | unique)[] as $c
  | "  \($c): \($live[$c] // "none") now, \(if $want[$c] != null then "\($want[$c]) after" else "left as it is (not in the dump)" end)"'
log "now: $(jq '[.[]] | add // 0' <<<"$LIVE") documents in $(jq 'length' <<<"$LIVE") collections; the dump: $(jq '.documents' "$MANIFEST") in $(jq '.collections | length' "$MANIFEST")"
if [ "$EXECUTE" != 1 ]; then
  log "dry run: nothing changed. To restore: app-backup $APP restore $ARCHIVE --execute"
  exit 0
fi
close_mongo

log "1/3 a dump of what is there now"
APP_BACKUP_LOCK_HELD=1 bash "$HERE/backup.sh" --label pre-restore --no-offsite --as-is \
  || die "the dump of what is there now failed, so nothing was restored"

log "2/3 mongorestore --drop of $APP_DB"
open_mongo || die "$APP_MONGO_ERROR"
RLOG="$APP_BACKUP_DIR/log/restore-$(date -u +%Y%m%dT%H%M%SZ).mongorestore.log"
if ! mongo_tool_stdin mongorestore --drop --nsInclude "$APP_DB.*" --archive --gzip < "$APP_BACKUP_DIR/$ARCHIVE" > "$RLOG" 2>&1; then
  die "mongorestore failed (see $RLOG). The database may be part restored: the pre-restore dump from step 1 is the way back"
fi
FAILED="$(sed -n -E 's/.* ([0-9]+) document\(s\) failed to restore.*/\1/p' "$RLOG" | tail -n 1)"
[ "${FAILED:-0}" = 0 ] || die "mongorestore: $FAILED document(s) failed to restore (see $RLOG)"

log "3/3 the counts"
GOT="$(count_live)"
jq -e 'type == "object"' >/dev/null <<<"$GOT" || die "could not count the restored collections: $GOT"
DIFF="$(jq -c -n --argjson want "$WANT" --argjson got "$GOT" \
  '[$want | to_entries[] | select(($got[.key] // -1) != .value) | {collection: .key, dumped: .value, restored: ($got[.key] // null)}]')"
if [ "$DIFF" = "[]" ]; then
  log "every collection holds what the dump does"
else
  log "WARN counts differ from the dump's manifest: $DIFF. An app writing during the restore, or a TTL index expiring documents, does this"
fi
log "restored. The app may need its pods restarted to see it: kubectl -n $APP_NS rollout restart deployment/<name>"
