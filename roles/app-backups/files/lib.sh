# shellcheck shell=bash
# App backups on mars: what backup.sh and restore-test.sh share. Sourced, not run; started through
# `app-backup <app> <job>`, which names the app's config in APP_CONFIG_FILE.
#
# The app's config, ~/.config/app-backups/<app>.env (rendered by roles/app-backups):
#   APP                       the app's name: its dumps are <APP>-<UTC stamp>-<label>.archive.gz
#   APP_NS, APP_MONGO_POD     where mongod runs
#   APP_DB                    the database dumped (mongodump --db)
#   APP_AUTH                  secret: root credentials from APP_MONGO_SECRET; none: no authentication
#   APP_REQUIRED              collections that must hold documents, or the dump counts as failed
#   APP_MIN_BYTES             a smaller archive counts as failed
#   APP_KEEP_DAYS, APP_KEEP_SUNDAY_DAYS                           the rotation on mars
#   APP_OFFSITE_REMOTE, APP_OFFSITE_KEEP_DAYS, _KEEP_SUNDAY_DAYS  the copy off mars, its rotation
#   APP_OFFSITE_MIN_FREE      bytes a remote must still have free after an upload
#   APP_RESTORE_MEMORY        the throwaway mongod's memory in the restore test
# and ~/.config/app-backups/offsite.env (mode 600):
#   APP_BACKUP_AGE_RECIPIENT  the age public key every copy leaving mars is encrypted to. Its
#                             private key is NOT on mars, and must never be: an encrypted backup
#                             whose key dies with the host is not a backup.

: "${APP_CONFIG_FILE:?start this through app-backup <app> <job>}"
# shellcheck disable=SC1090
. "$APP_CONFIG_FILE"
APP_OFFSITE_FILE="${APP_OFFSITE_FILE:-$(dirname "$APP_CONFIG_FILE")/offsite.env}"
# shellcheck disable=SC1090
if [ -r "$APP_OFFSITE_FILE" ]; then . "$APP_OFFSITE_FILE"; fi
: "${APP:?no APP in $APP_CONFIG_FILE}" "${APP_NS:?no APP_NS in $APP_CONFIG_FILE}" "${APP_DB:?no APP_DB in $APP_CONFIG_FILE}"
[[ "$APP" =~ ^[a-z0-9][a-z0-9-]*$ ]] || { echo "not an app name: $APP" >&2; exit 1; }
APP_MONGO_POD="${APP_MONGO_POD:-mongodb-0}"
APP_MONGO_SECRET="${APP_MONGO_SECRET:-mongodb-secret}"
APP_AUTH="${APP_AUTH:-secret}"
APP_REQUIRED="${APP_REQUIRED:-}"
APP_MIN_BYTES="${APP_MIN_BYTES:-10240}"
APP_KEEP_DAYS="${APP_KEEP_DAYS:-14}"
APP_KEEP_SUNDAY_DAYS="${APP_KEEP_SUNDAY_DAYS:-35}"
APP_OFFSITE_REMOTE="${APP_OFFSITE_REMOTE:-}"
APP_OFFSITE_KEEP_DAYS="${APP_OFFSITE_KEEP_DAYS:-$APP_KEEP_DAYS}"
APP_OFFSITE_KEEP_SUNDAY_DAYS="${APP_OFFSITE_KEEP_SUNDAY_DAYS:-$APP_KEEP_SUNDAY_DAYS}"
APP_OFFSITE_MIN_FREE="${APP_OFFSITE_MIN_FREE:-1073741824}"
APP_RESTORE_MEMORY="${APP_RESTORE_MEMORY:-1g}"
APP_MONGO_IMAGE="${APP_MONGO_IMAGE:-mongo:7}"
APP_BACKUP_DIR="${APP_BACKUP_DIR:-$HOME/backups/$APP}"
APP_STAGE="$APP_BACKUP_DIR/offsite"
APP_STATUS="$APP_BACKUP_DIR/status"

log() { printf '%s %s\n' "$(date -u +%FT%TZ)" "$*"; }
DIE_REASON=""
die() { DIE_REASON="$*"; log "FAIL $*"; exit 1; }
require() { local c; for c in "$@"; do command -v "$c" >/dev/null || die "$c is not installed (or not on PATH)"; done; }
in_list() { local x="$1" y; shift; for y in "$@"; do [ "$x" = "$y" ] && return 0; done; return 1; }

# Names: <app>-<UTC stamp>-<label>.archive.gz, its <...>.manifest.json, and either with .age in the
# offsite stage and on the remote. The stamp orders them: a plain sort is oldest first. Globs use
# "<app>-[0-9]*", so app "roomler" never picks up "roomler-ai-..." should two share a folder.
APP_NAME_RE='^'"$APP"'-[0-9]{8}T[0-9]{6}Z(-[a-z0-9][a-z0-9.-]*)?\.(archive\.gz|manifest\.json)(\.age)?$'
is_backup_name() { [[ "$1" =~ $APP_NAME_RE ]]; }
stamp_of() { local b="${1##*/}"; b="${b#"$APP"-}"; printf '%s' "${b:0:16}"; }
epoch_of() {
  local s; s="$(stamp_of "$1")"
  date -u -d "${s:0:4}-${s:4:2}-${s:6:2} ${s:9:2}:${s:11:2}:${s:13:2}" +%s
}

# verdict <name> <now-epoch> <keep-days> <keep-sunday-days>: keep or drop. Every dump is kept
# <keep-days>, one taken on a Sunday (UTC) <keep-sunday-days>. The newest is the caller's to keep:
# when dumps fail for weeks, the last good one is all there is.
verdict() {
  local e age
  e="$(epoch_of "$1")"
  age=$(( $2 - e ))
  if [ "$age" -lt $(( $3 * 86400 )) ]; then
    echo keep
  elif [ "$(date -u -d "@$e" +%u)" = 7 ] && [ "$age" -lt $(( $4 * 86400 )) ]; then
    echo keep
  else
    echo drop
  fi
}

# The archives here, oldest first, and the newest one.
local_archives() { find "$APP_BACKUP_DIR" -maxdepth 1 -type f -name "$APP-[0-9]*.archive.gz" -printf '%f\n' | sort; }
newest_archive() { local_archives | tail -n 1; }
manifest_of() { printf '%s.manifest.json' "${1%.archive.gz}"; }

# One status file per job, the newest run's, written whole: what the status exporter reads.
write_status() {
  mkdir -p "$APP_STATUS"
  printf '{"job":"%s","app":"%s","result":"%s","at":"%s","detail":%s}\n' "$1" "$APP" "$2" "$(date -u +%FT%TZ)" "${3:-null}" > "$APP_STATUS/$1.json.tmp"
  mv "$APP_STATUS/$1.json.tmp" "$APP_STATUS/$1.json"
}

# One job per app at a time. A job started by one holding the lock goes on under it
# (APP_BACKUP_LOCK_HELD=1): flock is per open file, and the child would wait on its own parent.
take_lock() {
  if [ "${APP_BACKUP_LOCK_HELD:-0}" = 1 ]; then return 0; fi
  mkdir -p "$APP_BACKUP_DIR"
  exec 9>"$APP_BACKUP_DIR/.lock"
  flock -w "${1:-0}" 9 || die "another backup job holds $APP_BACKUP_DIR/.lock: try again when it has finished"
  export APP_BACKUP_LOCK_HELD=1
}

# ⚠ Nothing but mongod runs in mongodb-0. On 2026-11-28 a mongodump run there OOM-killed
# TickyTack's mongod (512Mi), after seven that had gone through the same day. The tools run here
# on mars instead, in a throwaway mongo:7 container with memory of its own, reaching mongod through
# a port-forward. The password is read from the cluster's secret into a file only this user can
# read, never into an argument or the environment.
#
#   open_mongo                        before the first tool; returns 1 with APP_MONGO_ERROR on failure
#   close_mongo                       after the last (and in the caller's EXIT trap)
#   mongo_tool <tool> <args...>       mongodump, mongoexport ...: stdout passes through
#   mongo_tool_stdin <tool> <args...> the same with stdin passed in (mongorestore --archive)
#   mongo_eval <javascript>           mongosh, connected as `m` (a Mongo); prints what it prints
APP_TOOLS_DIR=""
APP_TUNNEL_PID=""
APP_MONGO_PORT=""
APP_MONGO_ERROR=""
APP_MONGO_AUTH_ARGS=()
APP_MONGO_URI_AUTH=""
open_mongo() {
  local user pw pflog _ q="'"
  require kubectl docker base64 jq
  APP_TOOLS_DIR="$(mktemp -d)"
  chmod 700 "$APP_TOOLS_DIR"
  APP_MONGO_AUTH_ARGS=()
  case "$APP_AUTH" in
    secret)
      user="$(kubectl -n "$APP_NS" get secret "$APP_MONGO_SECRET" -o jsonpath='{.data.MONGO_INITDB_ROOT_USERNAME}' | base64 -d || true)"
      pw="$(kubectl -n "$APP_NS" get secret "$APP_MONGO_SECRET" -o jsonpath='{.data.MONGO_INITDB_ROOT_PASSWORD}' | base64 -d || true)"
      if [ -z "$user" ] || [ -z "$pw" ]; then
        APP_MONGO_ERROR="could not read the database credentials from secret $APP_NS/$APP_MONGO_SECRET"
        return 1
      fi
      # YAML single quotes: a quote inside is written twice.
      ( umask 077; printf "password: '%s'\n" "${pw//$q/$q$q}" > "$APP_TOOLS_DIR/tools.yaml" )
      # For mongosh, which has no password file: the connection string goes into a script of
      # this user's alone, inside the same directory (mongo_eval).
      APP_MONGO_URI_AUTH="$(jq -rn --arg u "$user" --arg p "$pw" '"\($u | @uri):\($p | @uri)@"')"
      pw=""
      APP_MONGO_AUTH_ARGS=(--username "$user" --config /cfg/tools.yaml --authenticationDatabase admin)
      ;;
    none) ;;
    *) APP_MONGO_ERROR="APP_AUTH is secret or none, not '$APP_AUTH'"; return 1 ;;
  esac
  pflog="$APP_TOOLS_DIR/port-forward.log"
  kubectl -n "$APP_NS" port-forward --address 127.0.0.1 "pod/$APP_MONGO_POD" :27017 > "$pflog" 2>&1 &
  APP_TUNNEL_PID=$!
  for _ in $(seq 1 40); do
    APP_MONGO_PORT="$(sed -n -E 's/^Forwarding from 127\.0\.0\.1:([0-9]+) .*/\1/p' "$pflog" | head -n 1)"
    if [ -n "$APP_MONGO_PORT" ]; then
      ( umask 077; printf 'const m = new Mongo("mongodb://%s127.0.0.1:%s/admin?directConnection=true");\n' "$APP_MONGO_URI_AUTH" "$APP_MONGO_PORT" > "$APP_TOOLS_DIR/connect.js" )
      APP_MONGO_URI_AUTH=""
      return 0
    fi
    kill -0 "$APP_TUNNEL_PID" 2>/dev/null || break
    sleep 0.25
  done
  APP_MONGO_ERROR="no port-forward to $APP_NS/$APP_MONGO_POD: $(tr '\n' ' ' < "$pflog" | cut -c1-200)"
  return 1
}
close_mongo() {
  if [ -n "$APP_TUNNEL_PID" ]; then kill "$APP_TUNNEL_PID" 2>/dev/null || true; wait "$APP_TUNNEL_PID" 2>/dev/null || true; fi
  APP_TUNNEL_PID=""
  if [ -n "$APP_TOOLS_DIR" ]; then rm -rf "$APP_TOOLS_DIR"; fi
  APP_TOOLS_DIR=""
}
_mongo_tool() {
  local stdin="$1" tool="$2"
  shift 2
  [ -n "$APP_MONGO_PORT" ] || die "$tool before open_mongo"
  # As this user: the password file is this user's alone, and the container's root is not.
  # shellcheck disable=SC2086
  docker run --rm $stdin --user "$(id -u):$(id -g)" -e HOME=/tmp --network host --memory 1g -v "$APP_TOOLS_DIR:/cfg:ro" "$APP_MONGO_IMAGE" \
    "$tool" --host 127.0.0.1 --port "$APP_MONGO_PORT" ${APP_MONGO_AUTH_ARGS[@]+"${APP_MONGO_AUTH_ARGS[@]}"} "$@"
}
mongo_tool() { _mongo_tool "" "$@"; }
mongo_tool_stdin() { _mongo_tool -i "$@"; }
mongo_eval() {
  [ -n "$APP_MONGO_PORT" ] || die "mongo_eval before open_mongo"
  ( umask 077; { cat "$APP_TOOLS_DIR/connect.js"; printf '%s\n' "$1"; } > "$APP_TOOLS_DIR/eval.js" )
  # The mask: an error that quotes the connection string must not print the password.
  docker run --rm --user "$(id -u):$(id -g)" -e HOME=/tmp --network host --memory 512m -v "$APP_TOOLS_DIR:/cfg:ro" "$APP_MONGO_IMAGE" \
    mongosh --nodb --quiet /cfg/eval.js 2>&1 | tr -d '\r' | sed -E 's#://[^/@ ]+@#://***@#g'
}
