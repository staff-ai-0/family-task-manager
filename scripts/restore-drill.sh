#!/usr/bin/env bash
#
# Restore drill — prove the newest backup can actually be restored.
#
# Restores the newest scheduled dump into a THROWAWAY postgres container and
# compares it against the live database as it was when the dump was taken. The
# live DB is only ever read (SELECT count(*)); nothing here can write to it.
# Safe to run on prod, and meant to be: a backup nobody has restored is not a
# backup.
#
#   ./scripts/restore-drill.sh                 # newest dump in backups/scheduled
#   ./scripts/restore-drill.sh <dump.sql.gz>   # a specific one
#
# Exits non-zero if the restore errors, if the schema comes back smaller than
# live, or if any compared table is short by more than DRIFT_TOLERANCE rows.
# A failed run is mailed (Resend, RESEND_API_KEY and ALERT_EMAIL from .env, as
# check-app-health-onprem.sh does); `ALERT_EMAIL= ./scripts/restore-drill.sh`
# runs it without mailing.
#
# Why this exists: restore-db.sh pre-created a hardcoded `jarvis_mcp` role
# because the 2026-07-07 drill hit it. The monitoring stack later added
# `grafana_ro`, whose GRANT sorts first, and nothing re-ran that drill — so
# from then until 2026-08-04 every nightly backup looked healthy while
# restoring exactly zero tables (--single-transaction rolled the whole thing
# back on the missing role). This script is what makes that regression loud.
#
# Env overrides: APP_DIR, COMPOSE_FILE, COMPOSE_CMD, PG_SERVICE, PG_IMAGE,
#                LIVE_DB_CONTAINER, DRIFT_TOLERANCE, KEEP_CONTAINER=1,
#                RESEND_API_KEY, ALERT_EMAIL
#
set -uo pipefail

SELF="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/$(basename "${BASH_SOURCE[0]}")"

APP_DIR="${APP_DIR:-/home/jc/family-task-manager}"
PG_IMAGE="${PG_IMAGE:-docker.io/library/postgres:15-alpine}"
LIVE_DB_CONTAINER="${LIVE_DB_CONTAINER:-family_onprem_db}"
DRILL_CONTAINER="${DRILL_CONTAINER:-family_restore_drill}"
# The restored copy is compared with live AS IT WAS WHEN THE DUMP WAS TAKEN:
# only the live rows whose created_at is not later than the stamp in the dump's
# name are counted. Counting live as it is at drill time made rows added since
# the dump look like a shortfall: the weekly auto-shuffle creates a hundred-odd
# task_assignments 25 minutes after the midnight dump, and the 04:30 drill
# failed every Sunday on a healthy backup ("short by 122 rows").
# What the tolerance is left for: a row committed after the dump by a
# transaction that began before it. A table that had rows then and comes back
# empty is always a failure.
DRIFT_TOLERANCE="${DRIFT_TOLERANCE:-25}"

cd "$APP_DIR" || { echo "[drill] cannot cd to $APP_DIR" >&2; exit 1; }

env_get() {
    local v
    v="$(sed -n "s/^${1}=//p" .env | tail -1)"
    v="${v%\"}"; v="${v#\"}"
    echo "$v"
}

# ── Tell someone when it fails ──────────────────────────────────────
# The drill runs from a weekly timer and nothing watches that unit: it failed
# every Sunday for at least five weeks (to 2026-12-06) and the journal was the
# only record. So the script runs itself once more as a child, keeps what the
# child printed, and on a non-zero exit mails the child's own FAIL lines. Only
# lines this script wrote go in the mail, never psql's (they can quote a row).
if [[ -z "${DRILL_CHILD:-}" ]]; then
    RUN_LOG="$(mktemp)"
    DRILL_CHILD=1 bash "$SELF" ${1+"$@"} 2>&1 | tee "$RUN_LOG"
    RC=${PIPESTATUS[0]}
    if (( RC != 0 )); then
        # `-` and not `:-`: an empty value in the environment means "do not mail".
        RESEND_API_KEY="${RESEND_API_KEY-$(env_get RESEND_API_KEY)}"
        ALERT_EMAIL="${ALERT_EMAIL-$(env_get ALERT_EMAIL)}"
        if [[ -z "$RESEND_API_KEY" || -z "$ALERT_EMAIL" ]]; then
            echo "[drill] alert not sent (RESEND_API_KEY or ALERT_EMAIL is not set)" >&2
        else
            json_str() {
                local s="$1"
                s="${s//\\/\\\\}"; s="${s//\"/\\\"}"; s="${s//$'\n'/\\n}"; s="${s//$'\t'/ }"
                printf '%s' "$s"
            }
            WHY="$(grep -E '^\[drill\].*(FAIL|dump +:|taken +:)' "$RUN_LOG" | head -14)"
            TEXT="The backup restore drill failed on $(hostname).

${WHY:-It stopped before it could say why.}

Run it again:  cd ${APP_DIR} && ./scripts/restore-drill.sh
Full output:   journalctl --user -u family-onprem-restore-drill.service -n 60"
            if curl -s -o /dev/null --max-time 20 -X POST "https://api.resend.com/emails" \
                    -H "Authorization: Bearer ${RESEND_API_KEY}" \
                    -H "Content-Type: application/json" \
                    -d "{\"from\":\"Family Task Manager Health <alerts@agent-ia.mx>\",\"to\":[\"$(json_str "$ALERT_EMAIL")\"],\"subject\":\"[ALERT] family-task-manager restore drill FAILED\",\"text\":\"$(json_str "$TEXT")\"}"; then
                echo "[drill] alert mailed to ALERT_EMAIL"
            else
                echo "[drill] WARN: the alert could not be sent" >&2
            fi
        fi
    fi
    rm -f "$RUN_LOG"
    exit "$RC"
fi

POSTGRES_USER="${POSTGRES_USER:-$(env_get POSTGRES_USER)}"
POSTGRES_DB="${POSTGRES_DB:-$(env_get POSTGRES_DB)}"

DUMP="${1:-$(ls -t backups/scheduled/db-*.sql.gz 2>/dev/null | head -1)}"
if [[ -z "$DUMP" || ! -f "$DUMP" ]]; then
    echo "[drill] FAIL: no dump found (looked in backups/scheduled/db-*.sql.gz)" >&2
    exit 1
fi
# Basename-only substitution: `${DUMP/db-/globals-}` would rewrite the first
# match anywhere in the path, so a directory containing "db-" silently yields a
# nonexistent path and the sidecar is skipped without a word.
GLOBALS=""
_dir="$(dirname "$DUMP")"
_base="$(basename "$DUMP")"
if [[ "$_base" == db-* ]]; then
    _stem="globals-${_base#db-}"
    _stem="${_stem%.gz}"
    for _try in "${_dir}/${_stem}.gz" "${_dir}/${_stem}"; do
        [[ -f "$_try" ]] && { GLOBALS="$_try"; break; }
    done
fi

# The moment the dump was taken: backup-db.sh puts it in the name, in this
# host's local time, before it starts pg_dump. GNU date first, then BSD date.
DUMP_EPOCH=""; DUMP_TAKEN=""
_stamp='^db-([0-9]{4})([0-9]{2})([0-9]{2})-([0-9]{2})([0-9]{2})([0-9]{2})\.'
if [[ "$_base" =~ $_stamp ]]; then
    DUMP_TAKEN="${BASH_REMATCH[1]}-${BASH_REMATCH[2]}-${BASH_REMATCH[3]} ${BASH_REMATCH[4]}:${BASH_REMATCH[5]}:${BASH_REMATCH[6]}"
    DUMP_EPOCH="$(date -d "$DUMP_TAKEN" +%s 2>/dev/null || date -j -f '%Y-%m-%d %H:%M:%S' "$DUMP_TAKEN" +%s 2>/dev/null || true)"
    [[ "$DUMP_EPOCH" =~ ^[0-9]+$ ]] || DUMP_EPOCH=""
fi

echo "[drill] dump    : $DUMP ($(du -h "$DUMP" | cut -f1))"
if [[ -n "$DUMP_EPOCH" ]]; then
    echo "[drill] taken   : $DUMP_TAKEN (live is counted as it was then)"
else
    echo "[drill] taken   : unknown, the name has no db-YYYYMMDD-HHMMSS stamp: live is counted as it is now"
fi
echo "[drill] globals : ${GLOBALS:-<none — pre-2026-08-04 backup, roles will be derived>}"

cleanup() {
    if [[ "${KEEP_CONTAINER:-0}" != "1" ]]; then
        podman rm -f "$DRILL_CONTAINER" >/dev/null 2>&1
    fi
}
trap cleanup EXIT

podman rm -f "$DRILL_CONTAINER" >/dev/null 2>&1
if ! podman run -d --name "$DRILL_CONTAINER" \
        -e POSTGRES_PASSWORD=drill-throwaway \
        -e POSTGRES_USER="$POSTGRES_USER" \
        -e POSTGRES_DB="$POSTGRES_DB" \
        "$PG_IMAGE" >/dev/null; then
    echo "[drill] FAIL: could not start the scratch container" >&2
    exit 1
fi

# Readiness is NOT just pg_isready: the postgres image runs a TEMPORARY server
# on the unix socket while initdb runs, then shuts it down and starts the real
# one. Polling pg_isready alone catches that temp server, breaks the wait, and
# the next command then fails against a server that is mid-restart. So wait for
# the entrypoint's init-complete marker FIRST, and only then poll pg_isready.
#
# The marker is matched against a CAPTURED string, not `podman logs | grep -q`:
# under `set -o pipefail`, grep -q exits at the first match and SIGPIPEs the
# writer, so the pipeline reports failure even though the pattern WAS found.
# That made this wait fail roughly one run in two.
READY=0
for _ in $(seq 1 90); do
    LOGS="$(podman logs "$DRILL_CONTAINER" 2>&1 || true)"
    if [[ "$LOGS" == *"PostgreSQL init process complete"* ]]; then
        READY=1
        break
    fi
    if [[ "$(podman inspect "$DRILL_CONTAINER" --format '{{.State.Running}}' 2>/dev/null)" != "true" ]]; then
        echo "[drill] FAIL: scratch container exited during init" >&2
        podman logs "$DRILL_CONTAINER" 2>&1 | tail -15 >&2
        exit 1
    fi
    sleep 1
done
if (( ! READY )); then
    echo "[drill] FAIL: scratch postgres never finished initdb" >&2
    podman logs "$DRILL_CONTAINER" 2>&1 | tail -15 >&2
    exit 1
fi
for _ in $(seq 1 30); do
    podman exec "$DRILL_CONTAINER" pg_isready -U "$POSTGRES_USER" -d "$POSTGRES_DB" >/dev/null 2>&1 && break
    sleep 1
done
if ! podman exec "$DRILL_CONTAINER" pg_isready -U "$POSTGRES_USER" -d "$POSTGRES_DB" >/dev/null 2>&1; then
    echo "[drill] FAIL: scratch postgres never became ready after initdb" >&2
    podman logs "$DRILL_CONTAINER" 2>&1 | tail -15 >&2
    exit 1
fi

# *_psql pass stdin through (the restore pipes a dump into drill_psql).
drill_psql() { podman exec -i "$DRILL_CONTAINER" psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" "$@"; }
live_psql()  { podman exec -i "$LIVE_DB_CONTAINER" psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" "$@"; }
# *_q are for -c/-tAc queries and must NOT inherit stdin: `podman exec -i`
# drains it, which inside a `while read` loop eats the list being iterated.
drill_q() { drill_psql "$@" </dev/null; }
live_q()  { live_psql  "$@" </dev/null; }

# ── Roles ───────────────────────────────────────────────────────────────────
if [[ -n "$GLOBALS" ]]; then
    echo "[drill] applying globals (roles)"
    gunzip -c "$GLOBALS" | drill_psql -q >/dev/null 2>&1
else
    # Mirror restore-db.sh's fallback so the drill exercises the same path an
    # operator would actually take with a backup of this vintage.
    echo "[drill] deriving roles from the dump (no globals file)"
    gunzip -c "$DUMP" | awk '
        /^COPY .* FROM stdin;$/ { in_copy = 1; next }
        in_copy                 { if ($0 == "\\.") in_copy = 0; next }
        /^GRANT /   { if (match($0, / TO [^;]+;/))   emit(substr($0, RSTART + 4,  RLENGTH - 5)) }
        /^REVOKE /  { if (match($0, / FROM [^;]+;/)) emit(substr($0, RSTART + 6,  RLENGTH - 7)) }
                    { if (match($0, / OWNER TO [^;]+;/)) emit(substr($0, RSTART + 10, RLENGTH - 11)) }
        function emit(s,   n, parts, i, r) {
            sub(/ WITH GRANT OPTION$/, "", s)
            n = split(s, parts, ",")
            for (i = 1; i <= n; i++) {
                r = parts[i]; gsub(/^[ \t]+|[ \t]+$/, "", r); gsub(/^"|"$/, "", r)
                if (r != "") print r
            }
        }' | sort -u | while IFS= read -r role; do
            case "$role" in
                PUBLIC|public|CURRENT_USER|SESSION_USER|CURRENT_ROLE|pg_*|"$POSTGRES_USER") continue ;;
            esac
            drill_q -qc "CREATE ROLE \"${role//\"/\"\"}\" NOLOGIN" >/dev/null 2>&1
        done
fi

# ── Restore ─────────────────────────────────────────────────────────────────
echo "[drill] restoring (--single-transaction, ON_ERROR_STOP=1) ..."
RESTORE_LOG="$(mktemp)"
gunzip -c "$DUMP" | drill_psql --single-transaction -v ON_ERROR_STOP=1 -q >"$RESTORE_LOG" 2>&1
RC=$?
if [[ $RC -ne 0 ]] || grep -qi '^ERROR' "$RESTORE_LOG"; then
    echo "[drill] FAIL: restore did not complete cleanly (rc=$RC)" >&2
    grep -i '^ERROR\|^psql:' "$RESTORE_LOG" | head -10 >&2
    rm -f "$RESTORE_LOG"
    exit 1
fi
rm -f "$RESTORE_LOG"

# ── Compare ─────────────────────────────────────────────────────────────────
TABLE_Q="SELECT count(*) FROM information_schema.tables WHERE table_schema='public'"
R_TABLES="$(drill_q -tAc "$TABLE_Q" 2>/dev/null | tr -d '[:space:]')"
L_TABLES="$(live_q  -tAc "$TABLE_Q" 2>/dev/null | tr -d '[:space:]')"
echo "[drill] tables: restored=${R_TABLES} live=${L_TABLES}"
if [[ -z "$R_TABLES" || "$R_TABLES" == "0" ]]; then
    echo "[drill] FAIL: restored schema is EMPTY — this backup recovers nothing" >&2
    exit 1
fi
if [[ -n "$L_TABLES" ]] && (( R_TABLES < L_TABLES )); then
    echo "[drill] FAIL: restored schema has fewer tables than live" >&2
    exit 1
fi

FAILED=0
for t in users families task_assignments budget_transactions cash_transactions subscription_plans; do
    R="$(drill_q -tAc "SELECT count(*) FROM ${t}" 2>/dev/null | tr -d '[:space:]')"
    L_NOW="$(live_q -tAc "SELECT count(*) FROM ${t}" 2>/dev/null | tr -d '[:space:]')"
    # Live as it was when the dump was taken. A table with no created_at (the
    # query fails) keeps the count of now.
    L="$L_NOW"
    if [[ -n "$DUMP_EPOCH" && -n "$L_NOW" ]]; then
        L_THEN="$(live_q -tAc "SELECT count(*) FROM ${t} WHERE created_at <= to_timestamp(${DUMP_EPOCH})" 2>/dev/null | tr -d '[:space:]')"
        [[ -n "$L_THEN" ]] && L="$L_THEN"
    fi
    [[ -z "$R" ]] && R=missing
    [[ -z "$L" ]] && L=missing
    if [[ "$L" != "$L_NOW" ]]; then
        printf '[drill] %-22s restored=%-8s live=%-8s (%s now)\n' "$t" "$R" "$L" "$L_NOW"
    else
        printf '[drill] %-22s restored=%-8s live=%s\n' "$t" "$R" "$L"
    fi
    if [[ "$R" == "missing" ]]; then
        echo "[drill]   ^ FAIL: table absent from the restored copy" >&2; FAILED=1; continue
    fi
    if [[ "$L" != "missing" ]]; then
        if (( L > 0 && R == 0 )); then
            echo "[drill]   ^ FAIL: empty in the restored copy but populated live" >&2; FAILED=1
        elif (( L - R > DRIFT_TOLERANCE )); then
            echo "[drill]   ^ FAIL: short by $((L - R)) rows (tolerance ${DRIFT_TOLERANCE})" >&2; FAILED=1
        fi
    fi
done

V_R="$(drill_q -tAc 'SELECT version_num FROM alembic_version' 2>/dev/null | tr -d '[:space:]')"
V_L="$(live_q  -tAc 'SELECT version_num FROM alembic_version' 2>/dev/null | tr -d '[:space:]')"
echo "[drill] alembic: restored=${V_R:-missing} live=${V_L:-missing}"
if [[ -z "$V_R" ]]; then
    echo "[drill] FAIL: no alembic_version in the restored copy" >&2; FAILED=1
fi

if (( FAILED )); then
    echo "[drill] RESULT: FAIL — this backup does not restore correctly" >&2
    exit 1
fi
echo "[drill] RESULT: PASS — ${DUMP} restores clean and matches live"
