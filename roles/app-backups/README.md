# App backups (phase 19)

MongoDB backups of the cluster's apps, taken on mars: `make app-backups` installs them. The design
is TickyTack's backup scripts (in its private deploy repo), made per app. TickyTack and LGR keep
their own jobs; the status exporter here watches theirs as well, so every backup on mars alerts
the same way.

| App | Database | Auth | Dump (mars time) | Restore test | Off mars | Kept on mars / off mars |
|---|---|---|---|---|---|---|
| roomler-ai | `roomler2` | root, from `mongodb-secret` | 02:10 | Sun 05:10 | `gdrive:Roomler-AI/Backups` | 14 days, Sundays 35 / 3 days, Sundays 14 |
| bauleiter | `bauleiter` | root, from `mongodb-secret` | 02:20 | Sun 05:25 | `gdrive:Bauleiter/Backups` | 14 / 35, both |

The list is `app_backups_apps` in `defaults/main.yml`: add an app there and run `make app-backups`.

An app retired with its backup moves to `app_backups_retired`, its entry unchanged. The role takes
out its cron entries and the alerts stop watching it. Its settings file stays, marked
`APP_RETIRED=1` (`app-backup list` says so), so `app-backup <app> restore-test <archive>` and
`restore` still work. Its dumps stay on mars and on the remote, and nothing rotates them any more.
To back it up again, move the entry back and run `make app-backups`.

Retired: **roomler**, the legacy app, at zero replicas since 2026-11-29 (roomler-deploy's README,
"Retired"). Its last dump is the one labelled `final`. Its uploads and its app image were kept in
`~/backups/roomler/uploads/` and `image/`, and the uploads, age-encrypted, also in
`gdrive:Roomler/Backups/uploads`.

## How a dump is taken

`mongodump --db <database>` runs **on mars**, in a throwaway `mongo:7` container with memory of its
own, through `kubectl port-forward` to `mongodb-0`. Never inside `mongodb-0`: on 2026-11-28 a
mongodump there OOM-killed TickyTack's mongod (a 512Mi limit). The password goes from the cluster's
secret into a file only the user can read, never into an argument or the environment.

Each dump gets a manifest (size, sha256, every collection's count). A dump fails when the archive
is smaller than `min_bytes`, the database has no collection at all (a wrong database name, most
likely), or a `required` collection is empty. One with half the documents of the dump before, or
fewer, is kept and reported (`warn`). bauleiter's database has held 33 empty collections since
2026-05-04, so it has no `required` and no `min_bytes`.

**Rotation.** Every dump is kept `keep_days`, one taken on a Sunday (UTC) `keep_sunday_days`, and
the newest is never removed. Off mars the same rule runs with `offsite_keep_*`, which can be
shorter: one small drive holds every app's copies, and a roomler-ai dump is about 160 MB.

**Off mars.** What the remote's rotation keeps is encrypted with `age` to the recipient in
`~/.config/app-backups/offsite.env` (LGR's: its private key is not on mars), the remote's rotation
is applied (deletions bypass Drive's bin), and the rest is copied with `rclone copy`, never `sync`.
An upload that would leave less than `app_backups_offsite_min_free_bytes` free on the remote is
skipped and the run says `warn`.

**Restore test.** Sundays, the newest dump is restored into a throwaway `mongod` with no network
and **its TTL monitor off**, and every count compared with the manifest. Without that, documents
of collections with a TTL index expire during the restore: on 2026-11-29 that failed a good
roomler-ai dump by 1 to 85 documents in five collections. Then every staged copy is downloaded from
the remote and compared byte for byte.

## On mars

```bash
app-backup list
app-backup roomler-ai status                          # the last dump and restore test
app-backup roomler-ai backup --label pre-<what>       # before a deploy or a data change
app-backup roomler-ai restore-test                    # now, not on Sunday
app-backup roomler-ai restore <archive-name>          # what a restore would do (dry run)
app-backup roomler-ai restore <archive-name> --execute
```

| Where | What |
|---|---|
| `~/backups/<app>/` | the dumps and manifests; `log/`, `status/`, `offsite/` (the encrypted stage) |
| `~/backups/<app>/safety/` | the one-off dumps of 2026-11-29, taken before this role existed (whole instance). Not rotated: remove them by hand |
| `~/.config/app-backups/<app>.env` | the app's settings, rendered from `defaults/main.yml` |
| `~/.config/app-backups/offsite.env` | the age recipient (mode 600; taken once from TickyTack's file) |
| `~/.local/bin/app-backup`, `~/.local/lib/app-backups/` | the command and its scripts |
| `/etc/backup-status-exporter.conf` | every backup job the alerts know, with how old its last run may be |

## Putting a database back

`app-backup <app> restore <archive-name>` changes nothing: it lists every collection, what it holds
now and what it would hold. With `--execute` it dumps what is there first (`pre-restore`, whatever
the database holds: the way back), runs `mongorestore --drop` of the dump's database (a collection
the dump does not have is left alone), and compares the counts with the manifest.

It does not stop or restart the app. Stop its writers first and restart its pods after. Where
ArgoCD manages the app with selfHeal, a scale to 0 is undone within seconds: pause the
Application's automated sync first, and turn it on again after.

To decrypt a copy from the drive (not on mars, where the key is not):
`age -d -i <key-file> -o <name>.archive.gz <name>.archive.gz.age`.

## Alerts

Root's cron runs `/usr/local/bin/backup-status-exporter.sh` every five minutes. It reads every job's
status file and writes `/var/lib/node_exporter/textfile_collector/backups.prom`, which the host's
collector (`roles/host-hardening`) serves to Prometheus as job `bare-metal-hosts`. The rules are the
PrometheusRule `monitoring/app-backups` (`templates/backup-rules.yml.j2`, applied by this role with
kubectl; phase 13 does not render it). Each goes to the stack's `email` receiver, every four hours
while it lasts.

| Alert | When |
|---|---|
| `BackupFailed` | a job's newest run ended in `fail` |
| `BackupWarning` | it went through with a warning: offsite skipped (no room, no recipient), or the dump shrank by half |
| `BackupStale` | a job's newest run is older than it may be, or it has no status file at all: its cron entry is gone |
| `BackupCronJobStale` | a CronJob in the cluster with `backup` in its name has not succeeded for 26 hours (purestat's) |
| `BackupStatusNotReporting` | the exporter's metrics are missing or older than half an hour |

`BackupStale` is the one that matters most. roomler's old backup stopped on 2026-09-04, when its
crontab lines went missing, and nothing said so for 86 days: a job that does not run writes no
failure.

## What this replaced

- `roomler-deploy/scripts/backup-mongodb.sh` and `verify-backups.sh`: ran `mongodump` inside
  `mongodb-0`; their crontab lines went missing between 2026-09-04 and 09-05.
- `ares-migration/scripts/backup-mongodb.sh` (bauleiter): `NAMESPACE="arse"`, so every run failed
  from 2026-02-25.
- roomler-ai had none.

Not covered yet: uploaded files (roomler-ai's MinIO) and regal's and roomler-ai-promo's volumes.
roomler's `roomler-uploads` volume was copied once, when the app was retired.

## Tests

`bash roles/app-backups/tests/test-rotation.sh`: the rotation's arithmetic and the names, on names
with known dates (no cluster, no network). The role runs it on every install.
