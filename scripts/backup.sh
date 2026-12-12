#!/usr/bin/env bash
# One database's nightly backup: dump, gzip, encrypt, size guard, restore drill, upload.
# Usage: scripts/backup.sh <name>   (name: lower-case letters/digits/dashes, e.g. grak, tempo)
# Env: DB_URL (read-only rak_backup role through the session pooler), BACKUP_PASSPHRASE,
#      UPLOAD_URL, UPLOAD_TOKEN, PGBIN (Postgres 17 bin dir), PGSOCK and PGPORT of a scratch server.
# Prints sizes and counts only. Never prints a secret or a row.
set -euo pipefail
umask 077
NAME=$1
HERE=$(cd "$(dirname "$0")" && pwd)
: "${DB_URL:?}" "${BACKUP_PASSPHRASE:?}" "${UPLOAD_URL:?}" "${UPLOAD_TOKEN:?}" "${PGBIN:?}" "${PGSOCK:?}" "${PGPORT:?}"
STAMP=$(date -u +%Y-%m-%dT%H%MZ)
MONTH=$(date -u +%Y-%m)
FILE="$NAME-db-${STAMP/:/}.sql.gz.enc"
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
OUT="$WORK/$FILE"

# Same scope as the dumps since 2026-08: everything but Supabase-managed schemas, and no sign-in
# state (sessions, refresh tokens, one-time codes: a restore signs everyone in again anyway).
"$PGBIN/pg_dump" "$DB_URL" --no-owner --no-privileges \
  --exclude-schema=extensions --exclude-schema=graphql --exclude-schema=graphql_public \
  --exclude-schema=realtime --exclude-schema=supabase_functions --exclude-schema=vault \
  --exclude-table-data=auth.sessions --exclude-table-data=auth.refresh_tokens \
  --exclude-table-data=auth.one_time_tokens --exclude-table-data=auth.flow_state \
  --exclude-table-data=auth.mfa_challenges \
  | gzip -9 | openssl enc -aes-256-cbc -pbkdf2 -iter 600000 -pass env:BACKUP_PASSPHRASE -out "$OUT"

SIZE=$(stat -c%s "$OUT" 2>/dev/null || stat -f%z "$OUT")
if [ "$SIZE" -lt 2048 ]; then echo "::error::$NAME backup implausibly small ($SIZE bytes)"; exit 1; fi
SHA=$( (sha256sum "$OUT" 2>/dev/null || shasum -a 256 "$OUT") | cut -d' ' -f1)
echo "$NAME: $FILE, $SIZE bytes"

# Restore drill on the encrypted file itself: if this passes, the passphrase opens it and a plain
# Postgres 17 loads every table with the row count the dump holds.
openssl enc -d -aes-256-cbc -pbkdf2 -iter 600000 -pass env:BACKUP_PASSPHRASE -in "$OUT" | gunzip \
  | "$HERE/restore-check.sh" "$PGBIN" "$PGSOCK" "$PGPORT" "drill_$NAME"

put() {
  local key=$1 code
  code=$(curl -sS --retry 3 --retry-all-errors -o "$WORK/put.json" -w '%{http_code}' -X PUT \
    -H "Authorization: Bearer $UPLOAD_TOKEN" -H "x-content-sha256: $SHA" \
    -H "content-type: application/octet-stream" --data-binary @"$OUT" "$UPLOAD_URL/$key")
  # 200: a retry of an upload that had already landed (same SHA-256).
  if [ "$code" != 201 ] && [ "$code" != 200 ]; then echo "::error::upload of $key failed: HTTP $code $(head -c 300 "$WORK/put.json")"; exit 1; fi
  echo "stored $key ($SIZE bytes, sha256 $SHA)"
}
put "daily/$FILE"
# The month's first good backup is also kept as its monthly one, whatever day the run lands on
# (GitHub's schedule can be hours late).
latest_monthly=$(curl -sS --retry 3 --retry-all-errors -H "Authorization: Bearer $UPLOAD_TOKEN" "$UPLOAD_URL/status" \
  | python3 -I -c 'import json,sys; print(json.load(sys.stdin).get("monthly/"+sys.argv[1], {}).get("key", ""))' "$NAME")
case "$latest_monthly" in
  "monthly/$NAME-db-$MONTH-"*) echo "monthly copy for $MONTH already stored" ;;
  *) put "monthly/$FILE" ;;
esac
