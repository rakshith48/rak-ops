# rak-ops

The always-on work for Rak's apps that must not wait for a laptop: nightly encrypted backups of
their Supabase databases with a restore drill, and their production deploys. Public on purpose:
GitHub's standard runners are free for public repositories, so this costs nothing and can never
bill. The repository holds code only; secrets are Actions secrets and the dumps go to private R2.

## Deploys

`.github/workflows/deploy.yml`, dispatched by each app's `scripts/push-main.sh` after a push that
touches its backend, or by hand:

```sh
gh workflow run deploy.yml -R rakshith48/rak-ops -f target=grak-functions      # or grak-email-worker, tempo-backend
gh workflow run deploy.yml -R rakshith48/rak-ops -f target=tempo-backend -f functions="mcp"
```

Each run deploys the app's `main` as it is then. The app is read with a read-only deploy key
(repository secrets `GRAK_DEPLOY_KEY`, `TEMPO_DEPLOY_KEY`; the public halves are the apps' deploy
keys named "rak-ops"). The Supabase steps are rak-kit's reusable `deploy-supabase.yml`, run with
`quiet`. Its logs are public: they name the functions and the migrations, and a failure shows the
error lines (for a migration, possibly the failing statement), never a secret. A new edge function needs nothing here unless it skips JWT
verification on Reader, which has no `config.toml`: add it to `no-verify-jwt`.

## What runs

`.github/workflows/backup.yml`, every night at 17:30 UTC and on demand (`gh workflow run
backup.yml -R rakshith48/rak-ops`), once per database:

1. `pg_dump` (Postgres 17) through the session pooler as `rak_backup`, a read-only login
   (`pg_read_all_data`, `bypassrls`, `default_transaction_read_only`), with the scope the apps
   have always used: all schemas but the Supabase-managed ones, no sign-in state.
2. gzip, then `openssl enc -aes-256-cbc -pbkdf2 -iter 600000` with the backup passphrase.
3. Refuses anything under 2,048 bytes.
4. Restore drill (`scripts/restore-check.sh`): decrypts the file just written, loads it into a
   scratch Postgres 17 on the runner and fails unless every table holds the row count in the
   dump. Only totals are printed.
5. Stores it through the `rak-backup-drop` Worker (`worker/`) in the private R2 bucket
   `rak-db-backups`: `daily/<db>-db-<UTC time>.sql.gz.enc`, and the month's first one also under `monthly/`. The
   Worker only adds objects (never overwrites, never deletes, never serves one; a retry of the
   same bytes is answered as stored) and checks the SHA-256; R2's lifecycle rule deletes `daily/` objects after 35 days, `monthly/` is kept.

## Secrets (the "production" Environment, main only)

`GRAK_DB_URL`, `TEMPO_DB_URL` (`postgresql://rak_backup.<ref>:<password>@<pooler host>:5432/postgres?sslmode=require`),
`BACKUP_PASSPHRASE`, `BACKUP_UPLOAD_URL`, `BACKUP_UPLOAD_TOKEN` (the Worker keeps only its
SHA-256, var `UPLOAD_TOKEN_SHA256`), `SUPABASE_ACCESS_TOKEN`, `CLOUDFLARE_API_TOKEN`,
`CLOUDFLARE_ACCOUNT_ID`. Repository secrets: the two read-only deploy keys.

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
