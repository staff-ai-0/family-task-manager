#!/usr/bin/env bash
#
# Regression test for scripts/restore-drill.sh: what the restored copy is
# compared with, and that a failed drill reaches a person.
#
# Runs the real script. A throwaway local Postgres plays both sides: the fake
# `podman` maps the live container onto database `live` and the scratch
# container onto database `scratch`, so the dump, the restore and the counting
# SQL are real. `curl` is a stub that records the alert it is asked to send.
#
#   bash scripts/tests/restore-drill.test.sh
#
# Needs initdb, pg_ctl, psql and pg_dump (looked for on PATH and under
# /usr/lib/postgresql/*/bin). Without them it says so and exits 0, or exits 1
# when REQUIRE_POSTGRES=1 (CI sets it, so the test cannot go quiet there).
#
# Why this exists: the weekly drill failed every Sunday on a healthy backup,
# for at least five weeks up to 2026-12-06. It restored the 00:00 dump and
# counted live at 04:30, and at 00:25 the weekly auto-shuffle had added 122
# task_assignments: "short by 122 rows (tolerance 25)". Nothing watches that
# unit, so nobody was told either.
#
set -uo pipefail

SCRIPT="$(cd "$(dirname "$0")/.." && pwd)/restore-drill.sh"
for d in /usr/lib/postgresql/*/bin; do [ -d "$d" ] && PATH="$PATH:$d"; done
for tool in initdb pg_ctl psql pg_dump; do
    if ! command -v "$tool" >/dev/null; then
        echo "skipped: $tool not found (needs a local Postgres)"
        [ "${REQUIRE_POSTGRES:-0}" = 1 ] && exit 1
        exit 0
    fi
done

WORK="$(mktemp -d)"
BIN="$WORK/bin"; APP="$WORK/app"; CURL_LOG="$WORK/curl.log"
mkdir -p "$BIN" "$APP/backups/scheduled"
PORT=$((20000 + RANDOM % 20000))
stop() { pg_ctl -D "$WORK/pg" -m immediate stop >/dev/null 2>&1; rm -rf "$WORK"; }
trap stop EXIT

initdb -D "$WORK/pg" -U app --auth=trust -E UTF8 >/dev/null 2>&1 || { echo "initdb failed"; exit 1; }
# No unix socket: the temporary path is too long for one on macOS.
pg_ctl -D "$WORK/pg" -w -l "$WORK/pg.log" \
    -o "-p $PORT -c listen_addresses=127.0.0.1 -c unix_socket_directories=''" start >/dev/null 2>&1 \
    || { echo "postgres did not start:"; tail -5 "$WORK/pg.log"; exit 1; }
sql() { psql -h 127.0.0.1 -p "$PORT" -U app -X -q -v ON_ERROR_STOP=1 "$@"; }
sql -d postgres -c 'create database live' || exit 1

# podman: the scratch container is database "scratch", the live one "live".
cat > "$BIN/podman" <<FAKE
#!/usr/bin/env bash
pg() { psql -h 127.0.0.1 -p $PORT -U app -X "\$@"; }
case "\$1" in
    rm)      pg -q -d postgres -c 'drop database if exists scratch' >/dev/null 2>&1; exit 0 ;;
    run)     pg -q -d postgres -c 'drop database if exists scratch' -c 'create database scratch' >/dev/null 2>&1 || exit 125
             echo fake-container-id ;;
    logs)    echo 'PostgreSQL init process complete; ready for start up.' ;;
    inspect) echo true ;;
    exec)    shift; [ "\$1" = -i ] && shift
             case "\$1" in
                 family_restore_drill) db=scratch ;;
                 family_onprem_db)     db=live ;;
                 *) echo "podman stub: unknown container \$1" >&2; exit 125 ;;
             esac
             shift
             case "\$1" in
                 pg_isready) exit 0 ;;
                 psql)       shift 5; pg -d "\$db" "\$@" ;;   # drops: psql -U <user> -d <db>
                 *) echo "podman stub: unexpected exec: \$*" >&2; exit 64 ;;
             esac ;;
    *) echo "podman stub: unexpected: \$*" >&2; exit 64 ;;
esac
FAKE

# curl: one line per call, "<url> TAB <request body>".
cat > "$BIN/curl" <<'FAKE'
#!/usr/bin/env bash
url=""; data=""
while [ $# -gt 0 ]; do
    case "$1" in
        -d|--data) data="$2"; shift 2 ;;
        -H|-X|-o|-w|--max-time) shift 2 ;;
        -*) shift ;;
        *) url="$1"; shift ;;
    esac
done
printf '%s\t%s\n' "$url" "${data//$'\n'/ }" >> "$CURL_LOG"
FAKE
chmod +x "$BIN/podman" "$BIN/curl"

write_env() {  # write_env [line to leave out]
    { echo 'POSTGRES_USER=app'; echo 'POSTGRES_DB=appdb'
      echo 'RESEND_API_KEY=not-a-real-key'; echo 'ALERT_EMAIL=ops@example.test'; } | grep -v "^${1:-NONE}=" > "$APP/.env"
}
write_env

# The six tables the drill counts, with the one column it reads.
TABLES="users families task_assignments budget_transactions cash_transactions subscription_plans"
for t in $TABLES; do
    sql -d live -c "create table $t (id serial primary key, created_at timestamptz not null default now())" || exit 1
done
sql -d live -c "create table alembic_version (version_num varchar(32) primary key)" \
            -c "insert into alembic_version values ('0f1e2d3c4b5a')" || exit 1
add() {  # add <table> <rows> [created_at expression, default now()]
    sql -d live -c "insert into $1 (created_at) select ${3:-now()} from generate_series(1, $2)" || exit 1
}
OLD="now() - interval '2 days'"
add users 3 "$OLD"; add families 1 "$OLD"; add task_assignments 100 "$OLD"
add budget_transactions 10 "$OLD"; add subscription_plans 2 "$OLD"      # cash_transactions stays empty

fails=0
check() {  # check <label> <actual> <expected>
    if [ "$2" = "$3" ]; then echo "ok   $1"; else
        echo "FAIL $1"; echo "       expected: $3"; echo "       actual:   $2"; fails=$((fails + 1)); fi
}
has() {    # has <label> <text>   (in $out)
    if printf '%s\n' "$out" | grep -q -F -- "$2"; then echo "ok   $1"; else
        echo "FAIL $1"; echo "       not found: $2"; printf '%s\n' "$out" | sed 's/^/       | /'; fails=$((fails + 1)); fi
}
lacks() {  # lacks <label> <text>   (in $out)
    if printf '%s\n' "$out" | grep -q -F -- "$2"; then
        echo "FAIL $1"; echo "       found: $2"; fails=$((fails + 1)); else echo "ok   $1"; fi
}
run() {    # run [dump]  -> $out, $code, $mails (alerts sent), $mail (the last one)
    : > "$CURL_LOG"
    out="$(APP_DIR="$APP" CURL_LOG="$CURL_LOG" PATH="$BIN:$PATH" bash "$SCRIPT" "$@" 2>&1)"; code=$?
    mails="$(wc -l < "$CURL_LOG" | tr -d ' ')"; mail="$(tail -1 "$CURL_LOG")"
}

# Like backup-db.sh: the stamp in the name is taken first, then the dump.
DUMP="backups/scheduled/db-$(date +%Y%m%d-%H%M%S).sql.gz"
pg_dump --clean --if-exists -h 127.0.0.1 -p "$PORT" -U app live | gzip > "$APP/$DUMP" || exit 1

run
check "a dump of an unchanged database passes: exit 0" "$code" 0
has   "  and says so" "RESULT: PASS"
check "  no alert" "$mails" 0

# What every Sunday looked like: the week's assignments are created after the
# dump, and a table that was empty then gets its first rows.
add task_assignments 122
add cash_transactions 3
run
check "rows added to live after the dump are not a shortfall: exit 0" "$code" 0
has   "  it passes" "RESULT: PASS"
lacks "  no table is reported short or empty" "FAIL"
has   "  the line shows live as it was at the dump and as it is now" "restored=100      live=100      (222 now)"
check "  no alert" "$mails" 0

# A copy whose name lost the stamp cannot be dated: it is compared with live
# as it is now, and the output says so.
cp "$APP/$DUMP" "$APP/backups/copy-of-a-dump.sql.gz"
run backups/copy-of-a-dump.sql.gz
check "a dump with no stamp in its name is compared with live as it is now: exit 1" "$code" 1
has   "  the output says why" "no db-YYYYMMDD-HHMMSS stamp"
has   "  so the rows added since count as missing" "short by 122 rows (tolerance 25)"

# A backup that really is short: rows that existed when the dump was taken
# (their created_at says so) and are not in it.
add task_assignments 40 "now() - interval '1 day'"
run
check "rows that existed at the dump's moment and are not in it: exit 1" "$code" 1
has   "  short by exactly those rows" "short by 40 rows (tolerance 25)"
has   "  it fails" "RESULT: FAIL"
check "  one alert is sent" "$mails" 1
out="$mail"
has   "  to the mail API"              "https://api.resend.com/emails"
has   "  to the address in .env"       '"to":["ops@example.test"]'
has   "  naming the dump"              "$(basename "$DUMP")"
has   "  and the reason"               "short by 40 rows (tolerance 25)"
if command -v python3 >/dev/null; then
    check "  the request body is valid JSON" \
          "$(printf '%s' "$mail" | cut -f2- | python3 -c 'import json,sys; d=json.load(sys.stdin); print(sorted(d))' 2>&1)" \
          "['from', 'subject', 'text', 'to']"
fi

# Under the tolerance in rows, but the whole table: always a failure.
add cash_transactions 2 "now() - interval '1 day'"
run
check "a table that had rows at the dump's moment and restores empty: exit 1" "$code" 1
has   "  reported as empty" "empty in the restored copy but populated live"

write_env RESEND_API_KEY
run
check "without the mail key it still fails: exit 1" "$code" 1
check "  and sends nothing" "$mails" 0
has   "  and says the alert was not sent" "alert not sent"
write_env

ALERT_EMAIL='' run
check "an empty ALERT_EMAIL in the environment runs it without mailing" "$code|$mails" "1|0"

echo
if [ "$fails" = 0 ]; then echo "all passed"; else echo "$fails failed"; exit 1; fi
