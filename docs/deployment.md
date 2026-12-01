<!-- Modified by AEVUM to document protected releases and recovery constraints. -->
# Deployment Guide

**Release status:** Use this guide only for an approved isolated environment. See the [foundation audit](foundation.md) for current blockers. Do not link or deploy production until those gates pass and the owner explicitly approves.

## Prerequisites

- [Node.js](https://nodejs.org/) 22+
- [Supabase CLI](https://supabase.com/docs/guides/cli) v2+
- A [Supabase](https://supabase.com) account and project

## Supabase Cloud (Recommended)

The [Supabase Free plan](https://supabase.com/pricing) can support an isolated trial:
- 500MB database storage
- 50,000 monthly active users
- 500,000 Edge Function invocations
- Unlimited API requests
- Pauses after one week of inactivity; two active projects; no automatic backups

### 1. Create a Supabase Project

Create a new project at [supabase.com/dashboard](https://supabase.com/dashboard). Note your:
- **Project Reference ID** (Settings > General)
- **Database Password** (set during creation)
- **Project URL** (`https://<project-ref>.supabase.co`)
- **Publishable Key** (Settings > API, also called "anon key")

### 2. Install the reviewed AEVUM checkout

From the reviewed AEVUM repository, run `npm ci`. The upstream `writbase` package does not include these migrations.

### 3. Link Supabase Project

```bash
supabase link --project-ref <your-project-ref>
```

You'll need a [Supabase access token](https://supabase.com/dashboard/account/tokens).

### 4. Push Database Migrations

```bash
supabase db push --remote --skip-vault
```

This applies pending migrations to create or update the schema, policies, functions, and triggers. Some jobs are skipped when `pg_cron` is unavailable.

### 5. Deploy Edge Functions

```bash
supabase functions deploy mcp-server --no-verify-jwt
```

The `--no-verify-jwt` flag is required because the MCP endpoint uses agent key authentication, not Supabase JWT auth.

**Important**: If you see a `deno.lock` file in the repository, do NOT commit it. Deno >=2.6 generates lockfile v5 which is incompatible with the Supabase Edge Runtime (Deno 2.1.4). Delete any generated `deno.lock` and let the runtime resolve dependencies from `deno.json`.

### 6. Set Edge Function Secrets

```bash
supabase secrets set ALLOWED_ORIGINS="https://your-domain.com"
supabase secrets set ENVIRONMENT="staging"
```

Provision the database login after migrations. The migration creates `aevum_task_reader` with `NOLOGIN` and no table grants. As the database administrator, use `\password aevum_task_reader` in `psql` to set a unique password without putting it in shell history. Then enable login with `ALTER ROLE aevum_task_reader LOGIN;`. Set `MCP_TASK_DATABASE_URL` in the Edge secret store to the connection URL for that role, not the PostgreSQL administrator. Use the direct endpoint or transaction pooler and verify TLS on staging. Do not put this URL in `.env.local` or Vercel's public settings.

`NEXT_PUBLIC_SUPABASE_URL` is the public HTTPS origin for the dashboard and MCP endpoint. It is not a PostgreSQL connection URL. Every MCP data path uses the constrained database login: authentication, rate limiting, request logging, department lookup, key, grant, project, department and webhook management, agent discovery, and task, memory, context, and provenance RPCs. The MCP function does not read `SUPABASE_SERVICE_ROLE_KEY`. Disable logging of bound PostgreSQL parameters for this connection, because they include proof of the agent identity.

When `require_human_approval_for_agent_keys` is enabled, only a human workspace owner or admin can activate an inactive key. An agent manager can deactivate keys but cannot reactivate them through MCP while this setting is enabled.

An agent manager can rotate only a worker key in the same workspace whose grants are covered by the manager. Rotation does not activate an inactive key. Store the replacement credential securely when MCP returns it; the list action does not return secrets.

### 7. Verify MCP Endpoint

```bash
curl -fsS "${NEXT_PUBLIC_SUPABASE_URL%/}/functions/v1/mcp-server/health"
```

Expected response: `{"status":"ok","service":"writbase-mcp-server","request_id":"..."}`

Health is public and contains no workspace data. Verify that an unauthenticated call to `/mcp` returns 401 before connecting clients. Browser origins must be explicitly allowlisted outside local development.

### 8. Deploy Next.js Dashboard

**Option A: Vercel (Recommended)**

Connect the dashboard to a non-production Vercel environment first. Do not set up automatic production deployment from `main`. Use Hobby only when the deployment qualifies under the [Vercel terms](https://vercel.com/legal/terms#fair-use).

Set these environment variables in Vercel:
- `NEXT_PUBLIC_SUPABASE_URL` = `https://<project-ref>.supabase.co`
- `NEXT_PUBLIC_SUPABASE_PUBLISHABLE_KEY` = your Supabase anon/publishable key

`vercel.json` sets the install command to `npm ci --ignore-scripts`. The default `npm install` runs the `prepare` script (`lefthook install`), which fails on Vercel because the CLI upload contains no `.git` directory. Deploy with `vercel deploy` for a Preview, and set the variables for the Preview environment only until the staging checks pass. The Hobby plan protects Preview URLs with Vercel Authentication. Use `vercel curl <path> --deployment <url>` to probe one. Supabase Auth must list the dashboard origin as its Site URL and an allowed redirect before email links work.

**Production.** After the Preview checks pass, set the same two variables for the Production environment and run `vercel deploy --prod`. On Hobby the project's generated `*.vercel.app` production URL is public, while the team-named alias stays behind Vercel Authentication, so set the Supabase Site URL to the public one and list both as redirects. Production auto-deploy from git stays off: do not connect the repository.

**Close sign-up.** The dashboard creates a workspace for every new Auth user, so leaving sign-up open on a public URL lets anyone consume the project's quota. For a private deployment declare `enable_signup = false` under `[auth]` in a minimal config directory and run `supabase config push`. The login page still shows its "Sign up" link, which now fails with `signup_disabled`. Add people from Supabase Studio instead (Authentication, Users).

**Before every release** run `supabase db advisors --type security --level warn --remote` and read each warning. The local gate only fails on errors, and it did not report 8 inherited maintenance functions that the Data API could call.

**Option B: Self-hosted**

```bash
# Create .env.local
echo "NEXT_PUBLIC_SUPABASE_URL=https://<project-ref>.supabase.co" > .env.local
echo "NEXT_PUBLIC_SUPABASE_PUBLISHABLE_KEY=<your-anon-key>" >> .env.local

# Build and start
npm run build
npm start
```

### 9. Sign Up

Visit your dashboard URL, sign up with email and password. A workspace is automatically created for you.

## CI/CD Pipeline

The repository includes GitHub Actions workflows:

- **CI** (`.github/workflows/ci.yml`): npm audit, format, lint, build, unit tests, Deno lint/typecheck/tests, and a disposable PostgreSQL migration and ACL gate. Run the database gate locally with `bash supabase/tests/run_database_checks.sh` and Supabase CLI 3.4.0.
- **Deploy** (`.github/workflows/deploy.yml`): Manual dispatch on `main` only. Supply the exact staging-verified commit and an HTTPS evidence URL. An account owner must approve the protected production environment and set its `AEVUM_STAGING_VERIFIED_SHA` variable to that exact commit. Missing configuration or a mismatched commit fails closed.

### Staging evidence required for promotion

- Record the candidate commit, isolated Supabase project ref, and Vercel preview URL. Set the dashboard's public environment at build time; keep privileged secrets in the target's secret store.
- With synthetic data, run the [continuity scenario](../supabase/tests/mcp_memory_continuity.py) on a local stack. Then run it against the approved staging project from a directory linked with `supabase link`: `python3 supabase/tests/mcp_memory_continuity.py --cli <supabase> --workdir <linked-dir> --remote <project-ref>`. It writes synthetic rows through the CLI and leaves them: `event_log` is append-only, so deactivate the synthetic keys (`@example.invalid` owner) afterwards. Use a project with no real data.
- Verify browser sign-in, final task state, memory revision history, private and cross-project denial, and audit history in the staging dashboard. Check the actual machine and browser origins against the MCP policy.
- Attach the exact release checks, client versions and outcomes, approved backup and restoration proof, and unresolved restrictions to the evidence URL. The URL is an operator attestation, not a machine-verified test result.

Roll out the MCP migrations and matching Edge artifact in one maintenance window. Pause MCP traffic, apply the migrations, deploy the matching Edge function, and verify authentication, throttle boundaries, and blocker rollback before restoring traffic. Do not roll back to an Edge artifact that depends on revoked task, memory, or rate-counter RPCs.

### Required GitHub Secrets

| Secret | Description |
|--------|-------------|
| `SUPABASE_ACCESS_TOKEN` | Supabase CLI access token |
| `SUPABASE_PROJECT_REF` | Your project reference ID |
| `SUPABASE_DB_PASSWORD` | Database password |

Deploy the dashboard separately through the protected Vercel production environment. Keep development, staging, and production credentials separate.

## Backup and rollback

Before a release, take an encrypted logical database backup and restore it into a disposable target. Verify migration versions, workspace isolation, representative task rows, and audit history. Record recovery time and the newest restored event. On Free, schedule encrypted offsite exports because automatic backups are not included. See the [Supabase backup guide](https://supabase.com/docs/guides/platform/backups) for export and restore instructions.

Restore into a separate staging instance, never the backup source. Verify independent reader credentials, the latest shared revision and its predecessor, a deleted record's absence, and both denied and authorized retrieval. Include `aevum_private` in the encrypted backup; a dashboard JSON export is not a database backup.

A local drill used `supabase db dump --data-only --schema aevum_private`, encrypted the synthetic export with GPG AES-256, and verified its digest after decryption. It restored selected inserts to a separately migrated PostgreSQL 17 instance and verified two revisions, denial for an unrelated identity, and both audit events. This selective drill is not evidence for a complete Supabase or hosted restore.

If a release fails, stop promotion and restore the previous compatible Edge and dashboard artifacts. Leave additive migrations in place. Restore a database only through an approved incident plan, after accounting for writes since the last backup. This runbook has not been exercised on staging.

## Self-Hosted Supabase

### Minimal Profile (5 containers)

WritBase only uses 5 of Supabase's ~13 services. You can run a minimal deployment on a 2GB VPS:

| Service | Container | Role |
|---------|-----------|------|
| `db` | Postgres 17 | Database (tasks, permissions, audit log) |
| `auth` | GoTrue | User signup/login for the dashboard |
| `rest` | PostgREST | Auto-generated REST API from Postgres schema |
| `kong` | Kong | API gateway — routes all traffic through `:8000` |
| `edge_runtime` | Deno Edge Runtime | Hosts the MCP server Edge Function |

**Not required by WritBase** (safe to omit):
- `realtime` — WritBase uses webhooks, not Realtime subscriptions
- `storage` — No file uploads
- `studio` — Database admin UI (use `psql` or any Postgres client instead)
- `imgproxy` — Image transformation (depends on Storage)
- `analytics` / `logflare` / `vector` — WritBase has its own `request_log` table
- `supavisor` — Connection pooler (disabled in WritBase config)
- `postgres-meta` — Metadata API for Studio
- `inbucket` — Fake SMTP for local email testing

### Setup

1. **Clone the official Supabase Docker setup**:

   ```bash
   git clone --depth 1 https://github.com/supabase/supabase
   cd supabase/docker
   cp .env.example .env
   ```

2. **Generate secrets** and edit `.env`:
   - `POSTGRES_PASSWORD` — strong random password
   - `JWT_SECRET` — 32+ character secret for JWT signing
   - `ANON_KEY` / `SERVICE_ROLE_KEY` — generate with `supabase init` or the [JWT generator](https://supabase.com/docs/guides/self-hosting/docker#generate-api-keys)

3. **Start only required services**:

   ```bash
   docker compose up db auth rest kong edge_runtime -d
   ```

4. **Apply WritBase schema**: From your WritBase directory:

   ```bash
   # Point to your self-hosted instance
   supabase db push --db-url postgresql://postgres:<password>@<host>:5432/postgres
   ```

5. **Deploy the MCP Edge Function**: Copy the function to the Edge Runtime's functions directory, or use the Supabase CLI:

   ```bash
   supabase functions deploy mcp-server --no-verify-jwt --project-ref <self-hosted-ref>
   ```

6. **Deploy the Next.js dashboard**:

   ```bash
   cp .env.example .env.local
   # Edit .env.local:
   #   NEXT_PUBLIC_SUPABASE_URL=http://<host>:8000
   #   NEXT_PUBLIC_SUPABASE_PUBLISHABLE_KEY=<your-anon-key>
   npm run build && npm start
   ```

### Kong Routing

Kong exposes all services through a single port (`:8000`):
- `:8000/auth/v1/*` → GoTrue (authentication)
- `:8000/rest/v1/*` → PostgREST (database API)
- `:8000/functions/v1/*` → Edge Runtime (MCP server)

### Caveats

- **pg_cron**: Not included in Docker setup. Migrations 00012, 00015, 00016 are skipped automatically (conditional `DO` blocks).
- **Edge Runtime**: Uses Deno 2.1.4. Ensure `deno.lock` is not present (see note in Cloud section above).
- **DNS/TLS**: Configure HTTPS for MCP clients that require secure transport. Use a reverse proxy (nginx, Caddy) in front of Kong.
- **Email confirmation**: GoTrue defaults to requiring email confirmation. For testing, set `GOTRUE_MAILER_AUTOCONFIRM=true` in the GoTrue environment.
- **No Studio UI**: Without Studio, manage the database via `psql`, pgAdmin, or any Postgres client.

## Environment Variables Reference

| Variable | Where | Required | Description |
|----------|-------|----------|-------------|
| `NEXT_PUBLIC_SUPABASE_URL` | Next.js | Yes | Supabase project URL |
| `NEXT_PUBLIC_SUPABASE_PUBLISHABLE_KEY` | Next.js | Yes | Supabase anon/publishable key |
| `SUPABASE_SERVICE_ROLE_KEY` | Webhook delivery function | Auto | Set automatically by Supabase. The MCP function does not use it. |
| `MCP_TASK_DATABASE_URL` | MCP Edge secret store | Required for authenticated MCP requests | PostgreSQL URL for the restricted `aevum_task_reader` login; never browser-visible |
| `ALLOWED_ORIGINS` | Edge Functions | Production | Comma-separated allowed CORS origins |
| `ENVIRONMENT` | Edge Functions | No | Set to "production" for production |
| `SENTRY_DSN` | Edge Functions | No | Sentry DSN for error tracking |
