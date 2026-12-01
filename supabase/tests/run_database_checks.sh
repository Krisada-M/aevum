#!/usr/bin/env bash
set -euo pipefail
umask 077

source_root=$(cd -- "$(dirname -- "$0")/.." && pwd)
cli=${SUPABASE_CLI:-$(command -v supabase)}
root=$(mktemp -d)
cd "$root"
export SUPABASE_HOME="$root/.supabase"
export SUPABASE_EXPERIMENTAL_STACK=1 SUPABASE_TELEMETRY_DISABLED=1 SUPABASE_DB_MAJOR_VERSION=17
if ss -H -ltn '( sport = :54321 or sport = :54322 )' | grep -q .; then
  echo 'Required loopback ports are occupied; refusing to use another stack.' >&2
  rmdir "$root"
  exit 1
fi
mkdir supabase
cp -R "$source_root/migrations" supabase/
cat > supabase/config.toml <<'CONFIG'
project_id = "aevum-ci"
[api]
enabled = true
port = 54321
[db]
major_version = 17
port = 54322
[db.seed]
enabled = false
[auth]
enabled = true
site_url = "http://127.0.0.1:3000"
[edge_runtime]
enabled = false
[realtime]
enabled = false
[local_smtp]
enabled = false
[storage]
enabled = false
[studio]
enabled = false
[analytics]
enabled = false
CONFIG
cleanup() {
  "$cli" stop > stop.log 2>&1 || true
  cd /
  rm -rf -- "$root"
}
trap cleanup EXIT
if ! "$cli" start --runtime native > start.log 2>&1; then
  echo 'Disposable Supabase failed to start. Startup output is withheld because it contains local credentials.' >&2
  exit 1
fi
for fixture in "$source_root"/tests/*.sql; do
  test_name=$(basename "$fixture")
  if ! "$cli" db query --file "$fixture" > fixture.log 2>&1; then
    printf 'FAIL: %s\n' "$test_name" >&2
    grep -Ei 'SQLSTATE|"message"' fixture.log >&2 || true
    exit 1
  fi
  printf 'PASS: %s\n' "$test_name"
done
"$cli" db advisors --type security --level error --fail-on error
