#!/usr/bin/env bash
# Set up AEVUM on a new machine: check tools, install dependencies, write .env.local, and connect an MCP client.
# Secrets are read from the environment or a silent prompt. They are never printed or stored in the repository.
set -euo pipefail

usage() {
  cat <<'EOF'
Usage: scripts/setup.sh [options]

  --supabase-url URL       NEXT_PUBLIC_SUPABASE_URL for the dashboard      (or env AEVUM_SUPABASE_URL)
  --publishable-key KEY    NEXT_PUBLIC_SUPABASE_PUBLISHABLE_KEY (public)   (or env AEVUM_PUBLISHABLE_KEY)
  --mcp-url URL            MCP endpoint, ending in /mcp                    (or env AEVUM_MCP_URL)
                           The key comes from env AEVUM_MCP_KEY or a silent prompt.
  --client claude|none     MCP client to register (default: claude when installed)
  --check                  also run the typecheck and unit tests
  -h, --help               show this help

Everything is optional: with no options it only checks tools and installs dependencies.
Example:
  AEVUM_MCP_KEY='wb_<uuid>_<hex>' scripts/setup.sh --supabase-url https://<ref>.supabase.co \
    --publishable-key sb_publishable_... --mcp-url https://<ref>.supabase.co/functions/v1/mcp-server/mcp --check
EOF
}

SUPABASE_URL=${AEVUM_SUPABASE_URL:-}; PUBLISHABLE_KEY=${AEVUM_PUBLISHABLE_KEY:-}; MCP_URL=${AEVUM_MCP_URL:-}
CLIENT=auto; CHECK=0
while [ $# -gt 0 ]; do
  case $1 in
    --supabase-url) SUPABASE_URL=${2:?missing value}; shift 2 ;;
    --publishable-key) PUBLISHABLE_KEY=${2:?missing value}; shift 2 ;;
    --mcp-url) MCP_URL=${2:?missing value}; shift 2 ;;
    --client) CLIENT=${2:?missing value}; shift 2 ;;
    --check) CHECK=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "Unknown option: $1" >&2; usage >&2; exit 2 ;;
  esac
done

say() { printf '\n== %s\n' "$1"; }
ok() { printf '   ok   %s\n' "$1"; }
warn() { printf '   WARN %s\n' "$1"; }
die() { printf '   FAIL %s\n' "$1" >&2; exit 1; }

cd "$(dirname "${BASH_SOURCE[0]}")/.."

say "Tools"
command -v node >/dev/null || die "Node.js is required (22.12 or later)."
command -v npm >/dev/null || die "npm is required."
node_version=$(node -p 'process.versions.node')
node -e 'const [a,b]=process.versions.node.split(".").map(Number); process.exit(a>22||(a===22&&b>=12)?0:1)' \
  || die "Node $node_version is too old; use 22.12 or later."
ok "node $node_version, npm $(npm --version)"
for tool in git python3 deno supabase vercel claude psql; do
  if command -v "$tool" >/dev/null; then ok "$tool found"; else warn "$tool not found (optional; see docs/setup.md for what needs it)"; fi
done

say "Dependencies"
if [ -f node_modules/.package-lock.json ] && [ node_modules/.package-lock.json -nt package-lock.json ]; then
  ok "node_modules is up to date with package-lock.json"
elif npm ci --ignore-scripts --no-fund --no-audit >/tmp/aevum-setup-npm.log 2>&1; then
  ok "npm ci"
elif grep -q EALLOWREMOTE /tmp/aevum-setup-npm.log; then
  warn "npm refused registry tarballs (EALLOWREMOTE, an npm 12.2 bug); retrying this one command with --allow-remote=all"
  npm ci --ignore-scripts --no-fund --no-audit --allow-remote=all >/tmp/aevum-setup-npm.log 2>&1 || { tail -5 /tmp/aevum-setup-npm.log; die "npm ci failed"; }
  ok "npm ci (with --allow-remote=all)"
else
  tail -5 /tmp/aevum-setup-npm.log; die "npm ci failed"
fi
rm -f /tmp/aevum-setup-npm.log

say "Dashboard environment (.env.local)"
if [ -f .env.local ]; then
  ok ".env.local already exists; left unchanged"
elif [ -n "$SUPABASE_URL" ] && [ -n "$PUBLISHABLE_KEY" ]; then
  case $PUBLISHABLE_KEY in *service_role*|sb_secret_*) die "That looks like a secret key. Use the publishable key." ;; esac
  (umask 077; printf 'NEXT_PUBLIC_SUPABASE_URL=%s\nNEXT_PUBLIC_SUPABASE_PUBLISHABLE_KEY=%s\n' "$SUPABASE_URL" "$PUBLISHABLE_KEY" > .env.local)
  ok ".env.local written (mode 600, git-ignored)"
else
  cp .env.example .env.local; chmod 600 .env.local
  warn ".env.local created from .env.example; fill in the two NEXT_PUBLIC_ values before 'npm run dev'"
fi

if [ -n "$MCP_URL" ]; then
  say "MCP client"
  case $MCP_URL in https://*/mcp) ;; *) die "--mcp-url must start with https:// and end with /mcp" ;; esac
  key=${AEVUM_MCP_KEY:-}
  if [ -z "$key" ] && [ -t 0 ]; then read -rsp "   Agent key (wb_<uuid>_<hex>, input hidden): " key; echo; fi
  [ -n "$key" ] || die "Set AEVUM_MCP_KEY or run in a terminal to be prompted."
  printf '%s' "$key" | grep -Eq '^wb_[0-9a-f-]{36}_[0-9a-f]{64}$' || die "The key does not have the wb_<uuid>_<64 hex> format."

  health=$(curl -sS --max-time 15 -o /dev/null -w '%{http_code}' "${MCP_URL%/mcp}/health" || true)
  [ "$health" = 200 ] && ok "endpoint healthy" || warn "health check returned HTTP ${health:-none}"
  probe=$(curl -sS --max-time 20 -o /dev/null -w '%{http_code}' -X POST "$MCP_URL" \
    -H 'Content-Type: application/json' -H 'Accept: application/json, text/event-stream' -H "Authorization: Bearer $key" \
    -d '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-03-26","capabilities":{},"clientInfo":{"name":"aevum-setup","version":"1"}}}' || true)
  case $probe in
    200) ok "key accepted by the endpoint" ;;
    401) die "the endpoint rejected this key (HTTP 401); nothing was saved. Check the key and that it is active." ;;
    403) die "the key is inactive or its origin is blocked (HTTP 403); nothing was saved." ;;
    429) warn "rate limited (HTTP 429); wait a minute and run again" ;;
    *) warn "unexpected answer from the endpoint (HTTP ${probe:-none})" ;;
  esac

  config_dir=${XDG_CONFIG_HOME:-$HOME/.config}/aevum
  (umask 077; mkdir -p "$config_dir"; printf 'AEVUM_MCP_URL=%s\nAEVUM_MCP_KEY=%s\n' "$MCP_URL" "$key" > "$config_dir/mcp.env")
  chmod 700 "$config_dir"; chmod 600 "$config_dir/mcp.env"
  ok "saved to $config_dir/mcp.env (mode 600)"

  if [ "$CLIENT" = auto ]; then command -v claude >/dev/null && CLIENT=claude || CLIENT=none; fi
  if [ "$CLIENT" = claude ]; then
    command -v claude >/dev/null || die "claude is not installed."
    claude mcp remove aevum --scope user >/dev/null 2>&1 || true
    claude mcp add --transport http --scope user aevum "$MCP_URL" --header "Authorization: Bearer $key" >/dev/null
    ok "registered with Claude Code as 'aevum' (check with: claude mcp list)"
  else
    ok "no client registered; see docs/mcp-config-reference.md and use the file above"
  fi
  unset key
fi

if [ "$CHECK" = 1 ]; then
  say "Checks"
  export NEXT_PUBLIC_SUPABASE_URL=${SUPABASE_URL:-https://placeholder.supabase.co}
  export NEXT_PUBLIC_SUPABASE_PUBLISHABLE_KEY=${PUBLISHABLE_KEY:-placeholder}
  npx tsc --noEmit && ok "typecheck"
  npm test --silent && ok "unit tests"
fi

say "Done"
echo "   Dashboard:  npm run dev   (http://localhost:3000)"
echo "   More:       docs/setup.md"
