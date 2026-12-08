# Scheduled backups (canonical: on-prem 10.1.0.91)

Daily PostgreSQL + uploads-volume backups for the canonical prod host
**10.1.0.91** (rootless podman, user `jc`). Closes the 2026-07-07 audit gaps:
no offsite copy (CRITICAL), uploads volume never backed up (HIGH), restore
defaults pointing at the decommissioned GCP path (HIGH).

Rootless rules apply on this host: **never `sudo podman`**, user-level
systemd units only (see `~/.claude/CLAUDE.md` global rules).

## What it does

`scripts/backup-db.sh` (run by the `family-onprem-backup.timer` user unit):

1. `pg_dump`s the postgres container → `backups/scheduled/db-<ts>.sql.gz`
2. `podman volume export`s the `receipt_uploads` volume (gig proof photos,
   receipt images) → `backups/scheduled/uploads-<ts>.tar.gz` — **only when
   the volume changed** since the last archive that reached offsite, or that
   archive is older than `UPLOADS_MAX_AGE_DAYS` (default 7). The DB dump is
   taken on every run. See "Uploads archive: skipped when unchanged" below.
3. Prunes local artifacts older than `RETENTION_DAYS` (default 30)
4. If `OFFSITE_RCLONE_REMOTE` is set, `rclone copy`s both artifacts to
   `<remote>/scheduled/` and prunes remote copies older than
   `OFFSITE_RETENTION_DAYS` (default 30). **Any offsite failure exits
   non-zero**, so the unit shows as failed.

Restore with `scripts/restore-db.sh` (see below).

## Install (one-time, on 10.1.0.91, as user jc — NO sudo)

```bash
cd /home/jc/family-task-manager
chmod +x scripts/backup-db.sh scripts/restore-db.sh

mkdir -p ~/.config/systemd/user
cp scripts/systemd/family-onprem-backup.service ~/.config/systemd/user/
cp scripts/systemd/family-onprem-backup.timer   ~/.config/systemd/user/
systemctl --user daemon-reload
systemctl --user enable --now family-onprem-backup.timer

# Verify
systemctl --user list-timers family-onprem-backup.timer
systemctl --user start family-onprem-backup.service   # run once now
ls -lh backups/scheduled/
```

(`loginctl enable-linger jc` is already set on the host, so user timers fire
without an open session.)

## Offsite setup — GCS (CANONICAL on 10.1.0.91, live since 2026-08-06)

Backups push to `gs://agentia-ftm-offsite-backups/scheduled` via `gsutil` and
the service-account key already on the host at
`/etc/gcs/sa-onprem-backup-key.json` (the same one school-admin has used since
2026-07 — `gcloud`/`gsutil` are already installed, so there is nothing to
install and no new secret on the box).

Config lives in the deployed `.env`, so the systemd timer, a manual run and
`deploy-onprem.sh`'s pre-deploy backup all behave identically:

```bash
OFFSITE_GCS_BUCKET=gs://agentia-ftm-offsite-backups/scheduled
# GCS_KEY_FILE defaults to /etc/gcs/sa-onprem-backup-key.json
```

Two deliberate properties, both worth preserving:

1. **The host can write and read backups, but CANNOT delete them.** The SA holds
   only `roles/storage.objectCreator` + `roles/storage.objectViewer` on this
   bucket. A compromised or ransomwared .91 can add junk; it cannot erase
   history. Verified: `gsutil rm` returns `403 ... does not have
   storage.objects.delete access`.
2. **Retention is a bucket LIFECYCLE rule (31 days), not a delete loop in the
   script.** Server-side, free, and it cannot be silently skipped by a bug in
   the one script we least want one in. `OFFSITE_RETENTION_DAYS` applies only
   to the rclone path.

Bucket: project `icegg-school-admin` (owner `info@agent-ia.mx`, the same
project as the SA and school-admin's backup bucket), location `us-south1`,
class NEARLINE, uniform access, public access prevented. To inspect or change:

```bash
gcloud storage ls -l gs://agentia-ftm-offsite-backups/scheduled/
gcloud storage buckets describe gs://agentia-ftm-offsite-backups --format="default(lifecycle)"
```

To recreate the bucket's access (as `info@agent-ia.mx`) — create + view only,
never `objectAdmin`, or property 1 above is gone:

```bash
for R in roles/storage.objectCreator roles/storage.objectViewer; do
  gcloud storage buckets add-iam-policy-binding gs://agentia-ftm-offsite-backups \
    --member=serviceAccount:sa-onprem-backup@icegg-school-admin.iam.gserviceaccount.com --role=$R
done
```

Until 2026-10-01 the bucket was `gs://agentia-family-ftm-backups` in
`agentia-calendar-501506` — a personal project (`juan.mtz79@gmail.com`) on a
separate billing account, which is how a declined card there put the offsite
copies at risk without anyone connecting the two. That bucket is no longer
written to; its own 31-day lifecycle empties it.

### Uploads archive: skipped when unchanged

The timer used to fire every 6 h and every deploy runs the script too, but the
uploads volume changes about once a day. Re-archiving it every time produced
4–8 byte-identical ~850 MB files a day: by 2026-10-01 that was 56 GB on the
prod disk (`/home` at 93 %) and 96 GB in the bucket.

The script now hashes the `podman volume export` stream (deterministic for an
unchanged volume, ~3 s) and skips the archive when it matches the last one,
recorded in `backups/scheduled/.uploads-last-archived`. Four guards keep
"skip" from ever meaning "no copy":

- the record is written **after** the offsite push, so an archive that never
  left the host is retried on the next run;
- the record names the offsite destination, so pointing `OFFSITE_*` at a new
  bucket archives again instead of leaving the new bucket without uploads;
- the previous archive must still be on disk;
- it must be younger than `UPLOADS_MAX_AGE_DAYS` (default 7), so an untouched
  volume is still re-archived weekly — keep this well below `RETENTION_DAYS`
  and the 31-day bucket lifecycle, or both would expire the only copy.

Force an archive by hand with `UPLOADS_MAX_AGE_DAYS=0 ./scripts/backup-db.sh`.
Regression test (stubs, no containers): `bash scripts/tests/backup-uploads-skip.test.sh`.

A failed push is **fatal** here (exit non-zero, so the timer records it). That
differs on purpose from `school-admin/scripts/backup-91-to-gcs.sh`, which logs
a warning and exits 0 — an offsite that quietly stopped working is exactly the
failure mode that made the 2026-08-04 restore drill necessary.

To verify the whole chain (not just that files exist), pull a backup back down
and restore it:

```bash
D=/tmp/offsite-check && mkdir -p $D
GOOGLE_APPLICATION_CREDENTIALS=/etc/gcs/sa-onprem-backup-key.json \
  gsutil -q cp "gs://agentia-ftm-offsite-backups/scheduled/db-*" \
               "gs://agentia-ftm-offsite-backups/scheduled/globals-*" $D/
./scripts/restore-drill.sh $D/$(ls -1 $D | grep '^db-' | tail -1)
```

## Second copy on 10.1.0.99 (mirror, twice a day)

`scripts/backup-mirror-pull.sh` runs on **.99** (user `jc`, user timer
`family-backup-mirror.timer`, 00:30 and 12:30) and pulls
`backups/scheduled/` from .91 into `/mnt/nvme/backups/family-task-manager/scheduled`.
Pull, not push: .91 holds no credential for the copy, and the key .99 uses
is restricted on .91 to read-only rsync of that one directory (`rrsync -ro`).
The mirror never overwrites a file it already has, never deletes on sync, and
prunes by its own 30-day age rule — so a compromised .91 can neither reach,
alter nor erase it. A run fails (unit shows failed) when the newest dump on the
mirror is older than 13 h.

Install (one-time):

```bash
# on .99 — key for the pull, and the app host's host key
ssh-keygen -t ed25519 -N "" -C family-mirror@deb-gpu -f ~/.ssh/id_ed25519_family_mirror
ssh-keyscan -t ed25519 10.1.0.91 >> ~/.ssh/known_hosts
cat ~/.ssh/id_ed25519_family_mirror.pub

# on .91 — rrsync (ships with rsync, python) + the restricted key
mkdir -p ~/bin && cp /usr/share/doc/rsync/support/rrsync ~/bin/rrsync && chmod +x ~/bin/rrsync
echo 'restrict,from="10.1.0.99",command="/home/jc/bin/rrsync -ro /home/jc/family-task-manager/backups/scheduled" <paste the .pub line>' >> ~/.ssh/authorized_keys

# on .99 — script + user units
mkdir -p ~/bin && cp scripts/backup-mirror-pull.sh ~/bin/family-backup-mirror-pull.sh && chmod +x ~/bin/family-backup-mirror-pull.sh
cp scripts/systemd/family-backup-mirror.{service,timer} ~/.config/systemd/user/
systemctl --user daemon-reload && systemctl --user enable --now family-backup-mirror.timer
systemctl --user start family-backup-mirror.service && journalctl --user -u family-backup-mirror.service -n 5
```

(.99 has no checkout of this repo — `scp` the script and units over from a
clone. Keep the copies in sync with the repo when they change.)

Regression test (local source, no ssh): `bash scripts/tests/backup-mirror-pull.test.sh`.

## Offsite setup (rclone — alternative, e.g. Backblaze B2)

Backups on the same disk as the live DB are not backups. One-time setup:

```bash
# 1. Install rclone (the only sudo step — package install, not podman)
sudo dnf install -y rclone     # or: https://rclone.org/install/

# 2. Configure a remote AS USER jc (config lands in ~/.config/rclone/rclone.conf)
rclone config                  # e.g. name "b2-family", type b2 (or s3/r2/gcs/sftp)

# 3. Smoke-test the remote
rclone mkdir b2-family:family-backups/scheduled
rclone lsd b2-family:family-backups

# 4. Enable the push: uncomment in ~/.config/systemd/user/family-onprem-backup.service
#      Environment=OFFSITE_RCLONE_REMOTE=b2-family:family-backups
#      Environment=OFFSITE_RETENTION_DAYS=30
#    (keep the repo copy scripts/systemd/family-onprem-backup.service in sync)
systemctl --user daemon-reload
systemctl --user start family-onprem-backup.service

# 5. Verify the copy landed offsite
rclone ls b2-family:family-backups/scheduled | tail
```

Until `OFFSITE_RCLONE_REMOTE` is set, every run prints a loud
`backups exist ONLY on this host` warning to stderr. Once set, a failed push
(bad credentials, network down, missing rclone) makes the run exit non-zero:

```bash
systemctl --user status family-onprem-backup.service   # shows failed
journalctl --user -u family-onprem-backup.service -n 50
```

## Environment variables (set in the .service, all optional)

| Var | Default | Purpose |
|-----|---------|---------|
| `COMPOSE_CMD` | `podman compose` | set in the unit (also the script default) |
| `COMPOSE_FILE` | `docker-compose.onprem.yml` | set in the unit (also the script default) |
| `PG_SERVICE` | `postgres` | compose service name (`db` in local dev compose) |
| `BACKUP_DIR` | `backups/scheduled` | where artifacts land (relative to `APP_DIR`) |
| `RETENTION_DAYS` | `30` | local prune age (the unit sets the same value; the script default is what deploy-triggered and hand runs get) |
| `UPLOADS_VOLUME` | autodetect | override `<project>_receipt_uploads` detection |
| `SKIP_UPLOADS` | unset | `1` = DB dump only (docker-only GCP rollback host) |
| `UPLOADS_MAX_AGE_DAYS` | `7` | re-archive an unchanged uploads volume after this many days; `0` = every run |
| `OFFSITE_RCLONE_REMOTE` | unset | e.g. `b2-family:family-backups`; unset = no push |
| `OFFSITE_RETENTION_DAYS` | `30` | remote prune age |

## Restore

```bash
cd /home/jc/family-task-manager

# DB only (prompts for a typed 'restore' — it overwrites current data)
./scripts/restore-db.sh backups/scheduled/db-YYYYMMDD-HHMMSS.sql.gz

# Uploads volume only
./scripts/restore-db.sh --uploads backups/scheduled/uploads-YYYYMMDD-HHMMSS.tar.gz

# Both
./scripts/restore-db.sh --uploads backups/scheduled/uploads-....tar.gz backups/scheduled/db-....sql.gz

# Pull a copy back from offsite first if the host disk is gone:
rclone copy b2-family:family-backups/scheduled/db-YYYYMMDD-HHMMSS.sql.gz /tmp/
```

Defaults target the on-prem host (`podman compose` +
`docker-compose.onprem.yml`). For the decommissioned GCP rollback host only:
`COMPOSE_FILE=docker-compose.gcp.yml COMPOSE_CMD="sudo docker compose" ./scripts/restore-db.sh ...`

## RESTORE DRILL

```bash
cd /home/jc/family-task-manager
./scripts/restore-drill.sh                 # newest scheduled dump
./scripts/restore-drill.sh <dump.sql.gz>   # a specific one
```

Restores into a **throwaway** postgres container, compares table and row
counts against live, and drops the container. The live DB is only ever read
(`SELECT count(*)`), so this is safe to run on prod at any time. Exits
non-zero — and says why — if the dump does not restore or comes back short.

**Short against what:** live as it was when the dump was taken, not as it is
when the drill runs. The stamp in the dump's name (`db-YYYYMMDD-HHMMSS`, this
host's local time) gives the moment, and only live rows whose `created_at` is
not later are counted; the output shows both figures (`live=2568 (2690 now)`).
Until 2026-12-07 it counted live at drill time, so the weekly auto-shuffle
(122 `task_assignments` at 00:25 on Sundays, between the 00:00 dump and the
04:30 drill) made a healthy backup fail every week. A dump whose name has no
stamp is compared with live as it is now, and the output says so: keep the
name when copying one.

**A failed run is mailed** to `ALERT_EMAIL` through Resend, like the health
check, with the script's own FAIL lines. Nothing else watches this unit (user
units on .91 are in no monitoring), and before this the weekly failure above
went unseen for at least five weeks. `ALERT_EMAIL= ./scripts/restore-drill.sh`
runs it by hand without mailing.

Scheduled weekly by `family-onprem-restore-drill.timer` (Sun 04:30, so it
drills that night's 00:00 dump). Install it the same way as the backup units
above:

```bash
systemctl --user enable --now family-onprem-restore-drill.timer
systemctl --user start family-onprem-restore-drill.service   # run once now
journalctl --user -u family-onprem-restore-drill.service -n 40
```

**Why this is a script and a timer instead of a manual quarterly checklist:**
the manual version that used to live here hardcoded `CREATE ROLE jarvis_mcp`,
because that is the role the 2026-07-07 drill happened to hit. `pg_dump` emits
GRANTs to cluster roles but never the roles themselves, so the restore dies on
whichever role is missing — and under `--single-transaction` that rolls back
*everything*. When the monitoring stack later added `grafana_ro`, whose GRANT
sorts first, both this checklist and `restore-db.sh` walked straight past it.
From then until 2026-08-04 every backup completed cleanly and restored zero
tables. Nobody re-ran the quarterly drill, so nobody found out.

`restore-db.sh` now derives the role set from the dump being restored, and
`backup-db.sh` writes a `globals-<ts>.sql.gz` (`pg_dumpall --globals-only`)
alongside each dump so roles come back with their real attributes and
passwords instead of NOLOGIN placeholders. A dump restored *without* its
globals sidecar still works, but any role needing LOGIN (e.g. `grafana_ro`
for the metrics exporter) must have its password reset afterwards.

Record each drill (date, dump file, row counts, elapsed time) below:

| Date | Dump | Result |
|------|------|--------|
| 2026-07-07 | local-dev `db-20260707-182407.sql.gz` | PASS after adding step 3 (first attempt aborted: `role "jarvis_mcp" does not exist` — pg_dump omits cluster roles). 3 families / 6 users / 68 task_assignments restored in ~2 s. **Prod drill on 10.1.0.91 still pending.** |

## App health watchdog (canonical: on-prem 10.1.0.91)

Alert-only monitor for `family.agent-ia.mx` / `api-family.agent-ia.mx` and
the `family_onprem_*` container healthchecks. Added 2026-09-15 after the
frontend container's process died while rootless podman/crun's stored state
kept reporting `Running:true` (no OOM, no recorded exit) — `restart:
unless-stopped` in `docker-compose.onprem.yml` never fired because podman
never saw an exit event, `podman ps` looked fine, and the app was 502ing for
hours before a human noticed. This is the same failure signature school-admin
hit on this same host on 2026-07-31 (`school-admin/scripts/check-app-health-91.sh`)
— this watchdog follows that script's pattern exactly, including its
deliberate choice to alert only and never auto-recreate containers
unattended in prod.

`scripts/check-app-health-onprem.sh` (run by the
`family-onprem-health-check.timer` user unit, every 5 min):

1. Checks `https://family.agent-ia.mx/` and `https://api-family.agent-ia.mx/health` return HTTP 200
2. Checks `family_onprem_{db,redis,backend,frontend}` all report `podman health=healthy`
3. Checks `family_onprem_tunnel` is running
4. On any failure, emails `ALERT_EMAIL` via Resend (de-duped: one "down" email per outage, one "recovered" email when it clears) and logs to `logs/health-check.log`

**If the alert fires with a container stuck `unhealthy` and `podman exec`
into it errors `is not running` while `podman inspect` still says
`Running:true`**: plain `podman restart` will fail (`conmon exited
prematurely` — conmon is already gone). Fix:
```bash
podman stop -t 5 <container> && podman start <container>
```

### Install (one-time, on 10.1.0.91, as user jc — NO sudo)

```bash
cd /home/jc/family-task-manager
chmod +x scripts/check-app-health-onprem.sh

# ALERT_EMAIL must be set in .env (RESEND_API_KEY already is, for app email)
grep -q '^ALERT_EMAIL=' .env || echo 'ALERT_EMAIL=info@agent-ia.mx' >> .env

mkdir -p ~/.config/systemd/user
cp scripts/systemd/family-onprem-health-check.service ~/.config/systemd/user/
cp scripts/systemd/family-onprem-health-check.timer   ~/.config/systemd/user/
systemctl --user daemon-reload
systemctl --user enable --now family-onprem-health-check.timer

# Verify
systemctl --user list-timers family-onprem-health-check.timer
systemctl --user start family-onprem-health-check.service   # run once now
tail logs/health-check.log
```

## Legacy: GCP VM units (decommissioned 2026-07-05)

`family-backup.service` / `family-backup.timer` are the old SYSTEM-level units
for the GCP VM (`sudo docker compose`, `/etc/systemd/system/`). Kept for
rollback reference only — do not install them on 10.1.0.91. If ever used
again, run the script with
`COMPOSE_FILE=docker-compose.gcp.yml COMPOSE_CMD="sudo docker compose" SKIP_UPLOADS=1`.

## Stack unit: tunnel boot race (2026-11-15)

`family-task-manager.service` runs `compose up -d` once at boot. After an unclean
reboot cloudflared can start before the host resolver works, fail its edge SRV lookup
and exit 0; nothing retried it, so both hostnames returned 530 with a healthy backend.
The unit now waits for DNS (`ExecStartPre`, max ~2 min, never fatal) and runs
`scripts/ensure-tunnel-onprem.sh` (`ExecStartPost`), which starts the tunnel again until
it is healthy (default 10 min, never fails the unit).

Verified on a real unclean reboot on 2026-11-25: both hostnames answered 200 about
3.5 minutes after boot with nobody at the keyboard. That boot also showed the wait was
blind: it probed `argotunnel.com`, a name with no A/AAAA record, so `getent hosts` could
never succeed and `compose up` always started a full 2 minutes late. The probe is now
`region1.v2.argotunnel.com` (an edge host cloudflared dials), so the wait ends as soon as
the resolver answers. A unit change needs the re-install below to take effect.

The script ships with the next `deploy-onprem.sh`. The unit file lives outside the repo
checkout, so re-install it once on 10.1.0.91 (as jc, no sudo):

```bash
cp ~/family-task-manager/scripts/systemd/family-task-manager.service ~/.config/systemd/user/
systemctl --user daemon-reload
```
