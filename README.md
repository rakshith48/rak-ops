# rak-backup

Nightly encrypted backups of the Supabase databases behind Rak's apps, with a restore drill on
every run. Public on purpose: GitHub's standard runners are free for public repositories, so
this costs nothing and can never bill. The repository holds code only.

## What runs

`.github/workflows/backup.yml`, every night at 17:30 UTC and on demand (`gh workflow run
backup.yml -R rakshith48/rak-backup`), once per database:

1. `pg_dump` (Postgres 17) through the session pooler as `rak_backup`, a read-only login
   (`pg_read_all_data`, `bypassrls`, `default_transaction_read_only`), with the scope the apps
   have always used: all schemas but the Supabase-managed ones, no sign-in state.
2. gzip, then `openssl enc -aes-256-cbc -pbkdf2 -iter 600000` with the backup passphrase.
3. Refuses anything under 2,048 bytes.
4. Restore drill (`scripts/restore-check.sh`): decrypts the file just written, loads it into a
   scratch Postgres 17 on the runner and fails unless every table holds the row count in the
   dump. Only totals are printed.
5. Stores it through the `rak-backup-drop` Worker (`worker/`) in the private R2 bucket
   `rak-db-backups`: `daily/<db>-db-<UTC time>.sql.gz.enc`, plus `monthly/` on the 1st. The
   Worker only adds objects (never overwrites, never deletes, never serves one) and checks the
   SHA-256; R2's lifecycle rule deletes `daily/` objects after 35 days, `monthly/` is kept.

## Secrets (Actions, this repository)

`GRAK_DB_URL`, `TEMPO_DB_URL` (`postgresql://rak_backup.<ref>:<password>@<pooler host>:5432/postgres?sslmode=require`),
`BACKUP_PASSPHRASE`, `BACKUP_UPLOAD_URL`, `BACKUP_UPLOAD_TOKEN`. The Worker keeps only the
SHA-256 of the token (var `UPLOAD_TOKEN_SHA256`).

## Restore

Download the object from R2 (dashboard, or `wrangler r2 object get rak-db-backups/<key>`), then:

```sh
openssl enc -d -aes-256-cbc -pbkdf2 -iter 600000 -pass env:BACKUP_PASSPHRASE -in <file> \
  | gunzip | psql <database url>
```

Into a fresh Supabase project the Supabase-managed objects already exist and the load goes
through. Into plain Postgres, create the `extensions` schema, the API roles and a stub `cron`
schema first, as `scripts/restore-check.sh` does; the remaining errors (pg_cron, pg_net, vault,
event triggers, Supabase's `pg_attver` column option, and the one foreign key to the
deliberately empty `auth.sessions`) are expected.

## Rotating

- Database role: `alter role rak_backup password '<new>'` in the project, then update its
  `*_DB_URL` secret.
- Upload token: new random token into `BACKUP_UPLOAD_TOKEN`, its SHA-256 into the Worker's
  `UPLOAD_TOKEN_SHA256` var.
