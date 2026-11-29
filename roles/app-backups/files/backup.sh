#!/usr/bin/env bash
# Dump one app's database, keep the rotation, copy it off mars encrypted. Through the dispatcher:
#
#   app-backup <app> backup                       the nightly dump (cron), labelled "nightly"
#   app-backup <app> backup --label pre-<what>    before a deploy or a data change: same rotation
#   app-backup <app> backup --no-offsite          this run copies nothing off mars
#   app-backup <app> backup --as-is               whatever the database holds, even nothing: no
#                                                 size or required-collection check (restore.sh's
#                                                 dump of what is there before it restores)
#
# Each dump gets a manifest: its size, sha256, and every collection's count as mongodump reported
# it, which the weekly restore test holds a restore to. A database with no collection at all is a
# failed dump: a wrong database name, most likely. Then the rotation here, and the offsite
# copy: what the remote's (possibly shorter) rotation keeps is encrypted with age, the remote's
# rotation is applied, and the rest is copied with rclone, never synced (a file lost here must not
# take the copy there with it), and only while the remote keeps APP_OFFSITE_MIN_FREE free.
# Writes status/backup.json; exits non-zero when the dump or the offsite copy failed.
set -euo pipefail
# shellcheck source=lib.sh
. "$(dirname "$(readlink -f "$0")")/lib.sh"

LABEL=nightly
OFFSITE=1
ASIS=0
while [ $# -gt 0 ]; do
  case "$1" in
    --label) LABEL="${2:-}"; shift 2 ;;
    --no-offsite) OFFSITE=0; shift ;;
    --as-is) ASIS=1; shift ;;
    -h | --help) sed -n '2,16p' "$0"; exit 0 ;;
    *) die "unknown argument: $1 (see --help)" ;;
  esac
done
[[ "$LABEL" =~ ^[a-z0-9][a-z0-9.-]{0,40}$ ]] || die "a label is lowercase letters, digits, dots and dashes: '$LABEL'"

require kubectl docker gzip jq sha256sum flock
umask 077
take_lock 600
mkdir -p "$APP_BACKUP_DIR/log" "$APP_STAGE" "$APP_STATUS"

DUMP=fail DUMP_REASON="" ARCHIVE="" OFFSITE_RESULT=skipped ROTATED=0 SHRUNK=false DOCS=0 COLLS=0 BYTES=0
finish() {
  local result=ok
  close_mongo
  if [ "$DUMP" != ok ] || [ "$OFFSITE_RESULT" = fail ] || [ -n "$DIE_REASON" ]; then
    result=fail
  elif [ "$SHRUNK" = true ] || [ "$OFFSITE_RESULT" = unconfigured ] || [ "$OFFSITE_RESULT" = nospace ]; then
    result=warn
  fi
  write_status backup "$result" "$(jq -n -c \
    --arg label "$LABEL" --arg archive "$ARCHIVE" --arg dump "$DUMP" --arg reason "${DIE_REASON:-$DUMP_REASON}" \
    --arg offsite "$OFFSITE_RESULT" --argjson bytes "$BYTES" --argjson documents "$DOCS" --argjson collections "$COLLS" \
    --argjson shrunk "$SHRUNK" --argjson rotatedOut "$ROTATED" --argjson kept "$(local_archives | wc -l)" \
    '{label: $label, archive: $archive, dump: $dump, reason: $reason, bytes: $bytes, documents: $documents,
      collections: $collections, shrunk: $shrunk, kept: $kept, rotatedOut: $rotatedOut, offsite: $offsite}')" || true
}
trap finish EXIT

# Each step checked here, not by set -e: a failed dump still lets the rotation and the copy run.
take_dump() {
  local stamp name part err counts colls c prev prevdocs sha
  stamp="$(date -u +%Y%m%dT%H%M%SZ)"
  name="$APP-$stamp-$LABEL.archive.gz"
  part="$APP_BACKUP_DIR/.$name.part"
  err="$APP_BACKUP_DIR/.$name.err"
  if ! open_mongo; then
    DUMP_REASON="$APP_MONGO_ERROR"
    close_mongo
    return 1
  fi
  # mongodump's progress goes to stderr: "done dumping <db>.users (5 documents)", the counts. One
  # collection at a time: the database is live, and the dump is not in a hurry.
  if ! mongo_tool mongodump --db "$APP_DB" --numParallelCollections=1 --archive --gzip > "$part" 2> "$err"; then
    DUMP_REASON="mongodump failed: $(tail -n 3 "$err" | tr '\n' ' ' | cut -c1-300)"
    close_mongo
    rm -f "$part" "$err"
    return 1
  fi
  close_mongo
  if ! gzip -t "$part" 2>/dev/null; then DUMP_REASON="the archive is not valid gzip"; rm -f "$part" "$err"; return 1; fi
  BYTES="$(stat -c %s "$part")"
  if [ "$ASIS" != 1 ] && [ "$BYTES" -lt "$APP_MIN_BYTES" ]; then DUMP_REASON="the archive is only $BYTES bytes"; rm -f "$part" "$err"; return 1; fi
  counts="$(sed -n -E "s/.*done dumping $APP_DB\\.([^ ]+) \\(([0-9]+) documents?\\).*/\\1 \\2/p" "$err" | sort -u)"
  rm -f "$err"
  if [ -z "$counts" ] && [ "$ASIS" != 1 ]; then DUMP_REASON="mongodump reported no collection of $APP_DB"; rm -f "$part"; return 1; fi
  colls="$(printf '%s\n' "$counts" | jq -R -s -c 'split("\n") | map(select(length > 0) | split(" ") | {(.[0]): (.[1] | tonumber)}) | add // {}')"
  if [ "$ASIS" != 1 ]; then
    for c in $APP_REQUIRED; do
      if [ "$(jq -r --arg c "$c" '.[$c] // 0' <<<"$colls")" -eq 0 ]; then DUMP_REASON="the dump holds no $c"; rm -f "$part"; return 1; fi
    done
  fi
  DOCS="$(jq '[.[]] | add // 0' <<<"$colls")"
  COLLS="$(jq 'length' <<<"$colls")"
  # Half the documents of the dump before, or fewer: kept, and reported (status "warn").
  prev="$(find "$APP_BACKUP_DIR" -maxdepth 1 -type f -name "$APP-[0-9]*.manifest.json" -printf '%f\n' | sort | tail -n 1)"
  if [ -n "$prev" ]; then
    prevdocs="$(jq '.documents // 0' "$APP_BACKUP_DIR/$prev")"
    if [ "$prevdocs" -gt 0 ] && [ "$DOCS" -lt $(( prevdocs / 2 )) ]; then
      SHRUNK=true
      log "WARN $DOCS documents, against $prevdocs in $prev: kept, but look at what was deleted"
    fi
  fi
  sha="$(sha256sum "$part" | cut -c1-64)"
  mv "$part" "$APP_BACKUP_DIR/$name"
  jq -n --arg name "$name" --arg app "$APP" --arg database "$APP_DB" --arg label "$LABEL" \
    --arg taken "$(date -u -d "@$(epoch_of "$name")" +%FT%TZ)" \
    --argjson bytes "$BYTES" --arg sha256 "$sha" --argjson documents "$DOCS" --argjson collections "$colls" \
    '{name: $name, app: $app, database: $database, label: $label, taken: $taken, bytes: $bytes, sha256: $sha256,
      documents: $documents, collections: $collections}' \
    > "$APP_BACKUP_DIR/$(manifest_of "$name")"
  ARCHIVE="$name"
}

rotate_local() {
  local now newest f
  now="$(date -u +%s)"
  newest="$(newest_archive)"
  while IFS= read -r f; do
    [ -n "$f" ] || continue
    if ! is_backup_name "$f"; then log "WARN left alone, not a name the rotation knows: $f"; continue; fi
    [ "$f" = "$newest" ] && continue
    if [ "$(verdict "$f" "$now" "$APP_KEEP_DAYS" "$APP_KEEP_SUNDAY_DAYS")" = drop ]; then
      rm -f "${APP_BACKUP_DIR:?}/$f" "$APP_BACKUP_DIR/$(manifest_of "$f")"
      ROTATED=$((ROTATED + 1))
      log "rotated out $f"
    fi
  done < <(local_archives)
  while IFS= read -r f; do
    [ -f "$APP_BACKUP_DIR/${f%.manifest.json}.archive.gz" ] || { rm -f "${APP_BACKUP_DIR:?}/$f"; log "removed $f: its dump is gone"; }
  done < <(find "$APP_BACKUP_DIR" -maxdepth 1 -type f -name "$APP-[0-9]*.manifest.json" -printf '%f\n')
}

# The remote's rotation, by the names there and the remote's own keep_* days. Deleted for good
# (--drive-use-trash=false): Drive's bin would hold a copy 30 days past what the rotation says,
# and count it against the drive's room.
rotate_remote() {
  local names now newest f
  names="$(rclone lsf "$APP_OFFSITE_REMOTE" --files-only --include "$APP-[0-9]*.age")" || { log "FAIL rclone lsf $APP_OFFSITE_REMOTE"; return 1; }
  now="$(date -u +%s)"
  newest="$(printf '%s\n' "$names" | grep -E '\.archive\.gz\.age$' | sort | tail -n 1 || true)"
  while IFS= read -r f; do
    [ -n "$f" ] || continue
    if ! is_backup_name "$f"; then log "WARN left alone on the remote, not a name the rotation knows: $f"; continue; fi
    [ -n "$newest" ] && [ "${f%%.*}" = "${newest%%.*}" ] && continue
    if [ "$(verdict "$f" "$now" "$APP_OFFSITE_KEEP_DAYS" "$APP_OFFSITE_KEEP_SUNDAY_DAYS")" = drop ]; then
      rclone deletefile --drive-use-trash=false "$APP_OFFSITE_REMOTE/$f" || { log "FAIL could not delete $f on the remote"; return 1; }
      log "rotated out on the remote: $f"
    fi
  done <<<"$names"
}

offsite() {
  if [ -z "$APP_OFFSITE_REMOTE" ]; then
    OFFSITE_RESULT=off
    log "no offsite copy for $APP: APP_OFFSITE_REMOTE is empty"
    return 0
  fi
  if [ -z "${APP_BACKUP_AGE_RECIPIENT:-}" ]; then
    OFFSITE_RESULT=unconfigured
    log "WARN no offsite copy: APP_BACKUP_AGE_RECIPIENT belongs in $APP_OFFSITE_FILE"
    return 0
  fi
  require age rclone
  local now newest f staged new=0 names need=0 free
  local -a want=()
  now="$(date -u +%s)"
  newest="$(newest_archive)"
  # What the remote's rotation keeps (the newest always) is staged, encrypted; nothing else is.
  while IFS= read -r f; do
    [ -n "$f" ] || continue
    if [ "$f" = "$newest" ] || [ "$(verdict "$f" "$now" "$APP_OFFSITE_KEEP_DAYS" "$APP_OFFSITE_KEEP_SUNDAY_DAYS")" = keep ]; then
      want+=("$f")
      if [ -f "$APP_BACKUP_DIR/$(manifest_of "$f")" ]; then want+=("$(manifest_of "$f")"); fi
    fi
  done < <(local_archives)
  for f in ${want[@]+"${want[@]}"}; do
    [ -f "$APP_STAGE/$f.age" ] && continue
    if ! age -r "$APP_BACKUP_AGE_RECIPIENT" -o "$APP_STAGE/$f.age.tmp" "$APP_BACKUP_DIR/$f"; then
      rm -f "$APP_STAGE/$f.age.tmp"
      OFFSITE_RESULT=fail
      log "FAIL age could not encrypt $f"
      return 1
    fi
    mv "$APP_STAGE/$f.age.tmp" "$APP_STAGE/$f.age"
    new=$((new + 1))
  done
  while IFS= read -r staged; do
    in_list "${staged%.age}" ${want[@]+"${want[@]}"} || { rm -f "${APP_STAGE:?}/$staged"; log "unstaged $staged"; }
  done < <(find "$APP_STAGE" -maxdepth 1 -type f -name "$APP-[0-9]*.age" -printf '%f\n')

  rclone mkdir "$APP_OFFSITE_REMOTE" || { OFFSITE_RESULT=fail; log "FAIL rclone mkdir $APP_OFFSITE_REMOTE"; return 1; }
  # The remote's rotation first: what it frees counts toward the room the upload needs.
  if ! rotate_remote; then OFFSITE_RESULT=fail; return 1; fi
  names="$(rclone lsf "$APP_OFFSITE_REMOTE" --files-only --include "$APP-[0-9]*.age")" || { OFFSITE_RESULT=fail; log "FAIL rclone lsf $APP_OFFSITE_REMOTE"; return 1; }
  while IFS= read -r staged; do
    printf '%s\n' "$names" | grep -x -F "$staged" >/dev/null || need=$(( need + $(stat -c %s "$APP_STAGE/$staged") ))
  done < <(find "$APP_STAGE" -maxdepth 1 -type f -name "$APP-[0-9]*.age" -printf '%f\n')
  # Never fill the drive: it holds the other apps' copies too. (A remote without quotas has no "free".)
  free="$(rclone about "$APP_OFFSITE_REMOTE" --json 2>/dev/null | jq -r '.free // empty' 2>/dev/null || true)"
  if [ -n "$free" ] && [ "$need" -gt 0 ] && [ $(( free - need )) -lt "$APP_OFFSITE_MIN_FREE" ]; then
    OFFSITE_RESULT=nospace
    log "WARN offsite copy skipped: $need bytes to send, $free free on $APP_OFFSITE_REMOTE, $APP_OFFSITE_MIN_FREE must stay free"
    return 0
  fi
  if ! rclone copy "$APP_STAGE" "$APP_OFFSITE_REMOTE" --include "$APP-[0-9]*.age" -q; then
    OFFSITE_RESULT=fail
    log "FAIL rclone copy to $APP_OFFSITE_REMOTE"
    return 1
  fi
  OFFSITE_RESULT=ok
  log "offsite: $new file(s) encrypted, $need bytes sent to $APP_OFFSITE_REMOTE"
}

log "backup ($APP, $LABEL)"
if take_dump; then
  DUMP=ok
  log "dumped $ARCHIVE: $BYTES bytes, $DOCS documents in $COLLS collections"
else
  log "FAIL $DUMP_REASON"
fi
rotate_local
if [ "$OFFSITE" = 1 ]; then offsite || true; fi
log "kept here: $(local_archives | wc -l) dump(s); offsite: $OFFSITE_RESULT"
[ "$DUMP" = ok ] && [ "$OFFSITE_RESULT" != fail ]
