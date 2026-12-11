#!/usr/bin/env bash
# Restore drill: loads a plain pg_dump (Supabase project, flags as in backup.sh) from stdin into a
# throwaway local Postgres and checks that every table holds exactly as many rows as the dump says.
# Usage: decrypt ... | gunzip | scripts/restore-check.sh <psql-bin-dir> <socket-dir> <port> <db-name>
# Prints counts of tables and rows only, never row contents.
set -euo pipefail
BIN=$1 SOCK=$2 PORT=$3 DB=$4
HERE=$(cd "$(dirname "$0")" && pwd)
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
psqlx() { "$BIN/psql" -h "$SOCK" -p "$PORT" -U postgres -X -q -v ON_ERROR_STOP=1 "$@"; }
cat > "$WORK/dump.sql"
python3 -I "$HERE/dump-counts.py" < "$WORK/dump.sql" > "$WORK/expected.tsv"
psqlx -d postgres -c "drop database if exists \"$DB\"" -c "create database \"$DB\""
# What a Supabase database has before any user schema: the API roles that policies name, the
# extensions schema, and a stub cron schema so COPY cron.* lands instead of derailing the load.
psqlx -d "$DB" <<'SQL'
do $$ declare r text; begin
  foreach r in array array['anon','authenticated','service_role','authenticator','supabase_auth_admin',
    'supabase_storage_admin','dashboard_user','pgbouncer','supabase_admin','supabase_realtime_admin'] loop
    if not exists (select 1 from pg_roles where rolname = r) then execute format('create role %I nologin', r); end if;
  end loop; end $$;
create schema extensions;
do $$ declare e text; begin
  foreach e in array array['pgcrypto','uuid-ossp','pg_stat_statements','pg_trgm','moddatetime','citext'] loop
    if exists (select 1 from pg_available_extensions where name = e) then
      execute format('create extension if not exists %I with schema extensions', e); end if;
  end loop; end $$;
create schema cron;
create table cron.job (jobid text, schedule text, command text, nodename text, nodeport text, database text,
  username text, active text, jobname text);
create table cron.job_run_details (jobid text, runid text, job_pid text, database text, username text,
  command text, status text, return_message text, start_time text, end_time text);
SQL
# Supabase-only objects (pg_cron, pg_net, vault, event triggers) fail here by design; the row
# counts below are the verdict, not psql's exit status.
"$BIN/psql" -h "$SOCK" -p "$PORT" -U postgres -X -q -d "$DB" -f "$WORK/dump.sql" > /dev/null 2> "$WORK/errors.log" || true
tail -n +2 "$WORK/expected.tsv" | while IFS=$'\t' read -r table rows; do
  got=$(psqlx -d "$DB" -At -c "select count(*) from $table" 2>/dev/null || echo missing)
  [ "$got" = "$rows" ] || echo "$table expected=$rows restored=$got"
done > "$WORK/mismatch.txt"
tables=$(($(wc -l < "$WORK/expected.tsv") - 1))
rows=$(tail -n +2 "$WORK/expected.tsv" | awk -F'\t' '{s+=$2} END {print s+0}')
errors=$(grep -c 'ERROR' "$WORK/errors.log" || true)
echo "restore drill: $(head -1 "$WORK/expected.tsv"); $tables tables, $rows rows; psql errors (Supabase-only objects): $errors"
if [ "$tables" -lt 5 ] || [ -s "$WORK/mismatch.txt" ]; then
  echo "::error::restore drill failed: $(wc -l < "$WORK/mismatch.txt") tables restored with the wrong row count"
  grep -o 'ERROR: .*' "$WORK/errors.log" | sed -E 's/"[^"]*"/"…"/g' | sort | uniq -c | sort -rn | head -20
  exit 1
fi
psqlx -d postgres -c "drop database \"$DB\""
echo "restore drill passed: every table restored with the row count in the dump"
