# Set up AEVUM on another machine

This guide gets a fresh machine to the state that was verified on one hosted Supabase project: dashboard checks passing, database migrated, MCP endpoint deployed, and an MCP client connected. See the [deployment guide](deployment.md) and the [verification report](foundation.md) for limits.

## Quick start (one command)

On Linux, macOS, or WSL with Node 22.12 or later:

```bash
git clone https://github.com/Krisada-M/aevum.git && cd aevum
scripts/setup.sh
```

That checks your tools, installs dependencies, and creates `.env.local`. To also connect the dashboard and an MCP client to an existing deployment, pass its public values and your agent key:

```bash
AEVUM_MCP_KEY='wb_<uuid>_<hex>' scripts/setup.sh \
  --supabase-url https://<ref>.supabase.co \
  --publishable-key sb_publishable_... \
  --mcp-url https://<ref>.supabase.co/functions/v1/mcp-server/mcp \
  --check
```

Leave `AEVUM_MCP_KEY` out to be asked for it with hidden input. The script tests the key against the endpoint first and stops without saving it if the endpoint refuses it. A good key is saved to `~/.config/aevum/mcp.env` (mode 600) and registered with Claude Code when `claude` is installed. `--check` also runs the typecheck and unit tests. Run `scripts/setup.sh --help` for every option. The sections below explain each step and what the script does not do (database migration, function deploy, Vercel).

## 1. Tools

| Tool | Version used | Needed for |
|---|---|---|
| Git | any recent | clone |
| Node.js and npm | Node 22.12 or later (verified on 24.21), npm 12.2 | dashboard, tests |
| Deno | 2.x (verified on 2.9.6) | Edge function tests and lint |
| Supabase CLI | 3.4.0 (`npm install -g supabase@3.4.0` is available from npm; that install path was not tested) | migrations, secrets, function deploy |
| Python 3 | 3.x (verified on 3.14) | two-session MCP acceptance script |
| Vercel CLI | optional (verified on 68.0.0) | dashboard preview |
| `psql` | optional | setting the restricted database password |

## 2. Get the code and check it

```bash
git clone https://github.com/Krisada-M/aevum.git
cd aevum
npm ci --ignore-scripts
```

`--ignore-scripts` skips the `prepare` script (`lefthook install`), which needs a `.git` directory and breaks hosted builds. Run `npx lefthook install` yourself if you want the git hooks.

If npm 12 stops with `EALLOWREMOTE ... oxide-wasm32-wasi`, add `--allow-remote=all` to that one command. It is an npm 12.2 bug: the lockfile only contains `registry.npmjs.org` URLs. Do not change your npm configuration for it.

If you regenerate `package-lock.json`, finish with npm 10 (`npx npm@10.9.2 install --package-lock-only --ignore-scripts`). A lockfile written only by npm 12.2 lacked the optional `@esbuild/*` platform entries, and `npm ci` then failed on npm 10 (the version bundled with Node 22, used by GitHub Actions). Check with `npx npm@10.9.2 ci --dry-run --ignore-scripts`.

```bash
export NEXT_PUBLIC_SUPABASE_URL=https://placeholder.supabase.co NEXT_PUBLIC_SUPABASE_PUBLISHABLE_KEY=placeholder
npx tsc --noEmit
npm test
npm run lint
npm run build
npm audit --audit-level=high
npm run test:edge          # Deno unit tests for the MCP function
npm run lint:deno
```

The placeholders only satisfy the build. They are never used to reach a database.

## 3. Database gate on a local disposable stack

```bash
SUPABASE_CLI=$(command -v supabase) bash supabase/tests/run_database_checks.sh
```

It starts a throwaway PostgreSQL 17 with the native runtime, applies every migration, runs all `supabase/tests/*.sql` fixtures, runs the security advisor, and stops. It needs ports 54321 and 54322 free and refuses to run otherwise. If `/tmp` is small, set `TMPDIR` to a directory on a larger disk. It was verified on Linux only.

## 4. Hosted Supabase project

Use a project that holds no real data until you have repeated the checks on it.

```bash
supabase login                                   # you, interactively; never paste the token anywhere
supabase link --project-ref <ref>
supabase db push --dry-run --remote              # review the list
supabase db push --remote --yes
```

The CLI labels every hosted project "production". `--yes` is its consent flag for hosted changes.

**Do not run `supabase config push` from this repository without reading `supabase config diff` first.** `supabase/config.toml` describes the local stack (for example `site_url = "http://127.0.0.1:3000"`). To change only Auth, use a directory with a minimal config that declares just those keys:

```toml
project_id = "aevum-auth"
[auth]
site_url = "https://<your-dashboard-origin>"
additional_redirect_urls = ["https://<your-dashboard-origin>/**"]
enable_signup = false   # private deployment: every sign-up would otherwise create its own workspace
```

`config push` leaves undeclared properties unchanged. After the database push, run `supabase db advisors --type security --level warn --remote` and read every warning; the local gate only fails on errors.

### Restricted database login for MCP

The migrations create the role `aevum_task_reader` with `NOLOGIN` and no table grants. Every MCP tool calls a database function as this role. The MCP function does not use the service role.

1. Set a long random password and enable login. Prefer `psql` with `\password aevum_task_reader`, then `ALTER ROLE aevum_task_reader LOGIN;`.
2. Store the connection URL as an Edge secret, not in any file in this repository:
   `postgresql://aevum_task_reader:<password>@db.<ref>.supabase.co:5432/postgres`
3. Deploy the function:

```bash
supabase secrets set MCP_TASK_DATABASE_URL=... --project-ref <ref>
supabase functions deploy mcp-server --project-ref <ref> --no-verify-jwt --use-api --yes
curl https://<ref>.supabase.co/functions/v1/mcp-server/health      # expect {"status":"ok",...}
```

The function connects with certificate verification. `ALLOWED_ORIGINS` can stay empty for MCP clients that are not browsers; browser origins are then refused.

### First owner and first manager key

1. In Supabase Studio, Authentication, Users, add your user with **Auto Confirm User**. A workspace is created for it automatically.
2. A manager cannot grant itself access, so create the first manager key and its grants once as the database administrator. Generate the secret locally:

```bash
secret=$(openssl rand -hex 32); key_id=$(python3 -c 'import uuid;print(uuid.uuid4())')
hash=$(printf %s "$secret" | sha256sum | cut -d' ' -f1)
echo "wb_${key_id}_${secret}"     # the key, shown once; store it in a password manager
```

   Then run this SQL with your own values (`supabase db query --remote --yes --file bootstrap.sql`), and delete the file:

```sql
INSERT INTO public.projects(id,name,slug,workspace_id) VALUES ('<project uuid>','<Name>','<slug>','<workspace uuid>');
INSERT INTO public.agent_keys(id,name,role,key_hash,key_prefix,is_active,created_by,workspace_id)
  VALUES ('<key_id>','Owner manager','manager','<hash>','<first 8 chars of secret>',true,'<your auth user uuid>','<workspace uuid>');
INSERT INTO public.agent_permissions(agent_key_id,project_id,workspace_id,can_read,can_create,can_update,can_assign,can_comment,can_archive)
  VALUES ('<key_id>','<project uuid>','<workspace uuid>',true,true,true,true,true,true);
```

   Find the workspace and user ids with `select id, owner_id from public.workspaces;`. After this, create worker keys through the `manage_agent_keys` tool or the dashboard and give them only the scopes they need.

## 5. Connect an MCP client

Endpoint: `https://<ref>.supabase.co/functions/v1/mcp-server/mcp`, with header `Authorization: Bearer wb_<key_id>_<secret>`. Each key allows 30 requests per minute.

```bash
claude mcp add --transport http --scope user aevum "$AEVUM_MCP_URL" --header "Authorization: Bearer $AEVUM_MCP_KEY"
claude mcp list      # aevum should show Connected
```

Keep the URL and key in a file only your user can read (for example `~/.config/aevum/mcp-manager.env`, mode 600), and load it into the shell as above. OMP can mount the same URL with its HTTP MCP mount. Codex and ChatGPT were not verified against the hosted endpoint. Client configuration formats are in [mcp-config-reference.md](mcp-config-reference.md).

To check a new project end to end, run the two-session scenario. It writes synthetic rows, and `event_log` is append-only, so use a project with no real data and deactivate the synthetic keys afterwards:

```bash
supabase link --project-ref <ref>
python3 supabase/tests/mcp_memory_continuity.py --cli "$(command -v supabase)" --workdir . --remote <ref>
```

## 6. Dashboard on Vercel (Preview)

```bash
vercel link
printf %s "https://<ref>.supabase.co" | vercel env add NEXT_PUBLIC_SUPABASE_URL --environment preview
printf %s "<sb_publishable_... key>" | vercel env add NEXT_PUBLIC_SUPABASE_PUBLISHABLE_KEY --environment preview
vercel deploy            # Preview only
```

`vercel.json` already sets `npm ci --ignore-scripts` as the install command. Use only the publishable key; never put the service-role key, the secret key, or `MCP_TASK_DATABASE_URL` in a `NEXT_PUBLIC_*` variable or any Vercel public setting. Hobby plans protect Preview URLs with Vercel Authentication; probe one with `vercel curl <path> --deployment <url>`. Dashboard sign-in against a hosted project has not been exercised yet.

## 7. Never commit

`.env*` files (only `.env.example` is tracked), `.vercel/`, the Supabase access token, database passwords, `MCP_TASK_DATABASE_URL`, service-role or secret keys, and agent keys (`wb_<uuid>_<hex>`). Rotate any of them that reaches a log, a chat, or a commit.
