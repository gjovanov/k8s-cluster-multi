#!/usr/bin/env bash
# Backup jobs' status files, as metrics for the host's collector (roles/app-backups). Root's cron,
# every five minutes. The collector is roles/host-hardening/tasks/host_metrics.yml's, scraped as
# job bare-metal-hosts; the alerts that read these are roles/app-backups/templates/backup-rules.yml.j2.
#
# /etc/backup-status-exporter.conf has one line per job: <app> <task> <status file> <max age, s>.
# A status file is {"result": "ok" | "warn" | "skipped" | "fail", "at": <ISO time>, ...}: app-backup's,
# TickyTack's and LGR's all are. "skipped" is LGR's for a step it is not set up to take.
#
#   backup_last_run_timestamp_seconds{app,task}  when the newest run finished; 0 without a status file
#   backup_last_run_ok{app,task}                 0 when it failed (or its result is unreadable), else 1
#   backup_last_run_warn{app,task}               1 when it finished with a warning
#   backup_max_age_seconds{app,task}             older than this, the job counts as stopped
#   backup_status_exporter_last_run_timestamp_seconds
set -uo pipefail
CONF="${BSE_CONF:-/etc/backup-status-exporter.conf}"
OUT_DIR="${BSE_OUT_DIR:-/var/lib/node_exporter/textfile_collector}"
OUTPUT="$OUT_DIR/backups.prom"
command -v jq >/dev/null || { echo "jq is not installed" >&2; exit 1; }
[ -r "$CONF" ] || { echo "no $CONF" >&2; exit 1; }
# The collector reads *.prom only: the temporary name is never picked up half-written.
tmp="$(mktemp "$OUT_DIR/.backups.XXXXXX")" || exit 1
trap 'rm -f "$tmp"' EXIT
esc() { printf '%s' "$1" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g'; }

now="$(date +%s)"
jobs=0 failed=0 warned=0 stale=0
TS="" AGE="" OK="" WARN=""
while read -r app task file max_age _; do
  case "$app" in "" | "#"*) continue ;; esac
  labels="app=\"$(esc "$app")\",task=\"$(esc "$task")\""
  jobs=$((jobs + 1))
  ts=0 ok="" warn=""
  if [ -r "$file" ]; then
    result="$(jq -r '.result // empty' "$file" 2>/dev/null || true)"
    at="$(jq -r '.at // empty' "$file" 2>/dev/null || true)"
    if [ -n "$at" ]; then ts="$(date -d "$at" +%s 2>/dev/null || echo 0)"; fi
    case "$result" in
      ok | skipped) ok=1 warn=0 ;;
      warn) ok=1 warn=1 ;;
      *) ok=0 warn=0 ;;
    esac
  fi
  TS+="backup_last_run_timestamp_seconds{$labels} $ts"$'\n'
  AGE+="backup_max_age_seconds{$labels} $max_age"$'\n'
  if [ -n "$ok" ]; then
    OK+="backup_last_run_ok{$labels} $ok"$'\n'
    WARN+="backup_last_run_warn{$labels} $warn"$'\n'
  fi
  [ "$ok" = 0 ] && failed=$((failed + 1))
  [ "$warn" = 1 ] && warned=$((warned + 1))
  [ $((now - ts)) -gt "$max_age" ] && stale=$((stale + 1))
done < "$CONF"

{
  echo "# HELP backup_last_run_timestamp_seconds When the job's newest run finished, from its status file; 0 when it has none."
  echo "# TYPE backup_last_run_timestamp_seconds gauge"
  printf '%s' "$TS"
  echo "# HELP backup_max_age_seconds How old the newest run may be before the job counts as stopped."
  echo "# TYPE backup_max_age_seconds gauge"
  printf '%s' "$AGE"
  echo "# HELP backup_last_run_ok 0 when the job's newest run failed, 1 when it went through."
  echo "# TYPE backup_last_run_ok gauge"
  printf '%s' "$OK"
  echo "# HELP backup_last_run_warn 1 when the job's newest run went through with a warning."
  echo "# TYPE backup_last_run_warn gauge"
  printf '%s' "$WARN"
  echo "# HELP backup_status_exporter_last_run_timestamp_seconds When this exporter last ran."
  echo "# TYPE backup_status_exporter_last_run_timestamp_seconds gauge"
  echo "backup_status_exporter_last_run_timestamp_seconds $now"
} > "$tmp"
chmod 0644 "$tmp"
mv "$tmp" "$OUTPUT"
echo "$(date -u +%FT%TZ) $jobs job(s): $failed failed, $warned with a warning, $stale stale"
