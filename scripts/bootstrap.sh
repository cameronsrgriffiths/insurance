#!/usr/bin/env bash
# Take a fresh clone to a live Cloudflare Worker, non-interactively.
# Idempotent: safe to run repeatedly. Requires CLOUDFLARE_API_TOKEN in the env.
#
#   export CLOUDFLARE_API_TOKEN=...           # required
#   export WORKERS_SUBDOMAIN=my-subdomain     # only on a brand-new account
#   ./scripts/bootstrap.sh                    # deploy production
#   ./scripts/bootstrap.sh --canary           # deploy <name>-canary (development)
#
# Canary mode deploys the same working tree as a separate worker named
# <name>-canary — with its own <name>-canary D1 database when the site uses
# D1 — by temporarily rewriting wrangler.jsonc and restoring it afterwards.
# Production data and the committed config are never touched.
#
# Works on sites with or without D1: the d1_databases block in wrangler.jsonc
# is optional, and the migrate steps are skipped when it's absent.
set -euo pipefail

API=https://api.cloudflare.com/client/v4
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

die() { echo "ERROR: $*" >&2; exit 1; }

CANARY=0
for arg in "$@"; do
  case "$arg" in
    --canary) CANARY=1 ;;
    *) die "unknown argument: $arg (supported: --canary)" ;;
  esac
done

[ -n "${CLOUDFLARE_API_TOKEN:-}" ] || die "CLOUDFLARE_API_TOKEN is not set. Create a token at
  https://dash.cloudflare.com/profile/api-tokens
  (Workers Scripts: Edit, D1: Edit, Account Settings: Read) and export it.
  In GitHub Actions, add it as the CLOUDFLARE_API_TOKEN repo secret."

# --- read project + database name from wrangler.jsonc (tolerant of // comments) ---
read_cfg() {
  node -e '
    const fs=require("fs");
    let s=fs.readFileSync("wrangler.jsonc","utf8")
      .replace(/\/\*[\s\S]*?\*\//g,"")
      .replace(/(^|[^:])\/\/.*$/gm,"$1");
    const c=JSON.parse(s);
    process.stdout.write(process.argv[1]==="name"?c.name:(c.d1_databases?.[0]?.database_name ?? ""));
  ' "$1"
}
APP_NAME="$(read_cfg name)"
DB_NAME="$(read_cfg db)"
echo "▸ project: $APP_NAME   database: ${DB_NAME:-<none>}"

# Refuse to CI-deploy a site branch that still carries the template identity —
# deploying it would overwrite the shared `my-app` starter worker.
if [ "${GITHUB_ACTIONS:-}" = "true" ] && [ "$APP_NAME" = "my-app" ]; then
  case "${GITHUB_REF_NAME:-}" in
    site/*) die "wrangler.jsonc still names the worker 'my-app' on branch '$GITHUB_REF_NAME'.
  Rename my-app -> your site name in wrangler.jsonc and package.json (see CLAUDE.md), then push again." ;;
  esac
fi

# --- canary mode: rewrite wrangler.jsonc to the canary identity, restore on exit ---
if [ "$CANARY" = 1 ]; then
  if [ "$APP_NAME" = "my-app" ]; then
    echo "⚠ name is still 'my-app' — this deploys the SHARED template canary (my-app-canary)." >&2
    echo "  If you are building a site, rename my-app in wrangler.jsonc first (see CLAUDE.md)." >&2
  fi
  cp wrangler.jsonc wrangler.jsonc.bak
  trap 'mv wrangler.jsonc.bak wrangler.jsonc' EXIT
  node -e '
    const fs=require("fs"), f="wrangler.jsonc";
    let s=fs.readFileSync(f,"utf8");
    s=s.replace(/^(\s*"name":\s*")([^"]*)(")/m, (_,a,b,c)=>a+b+"-canary"+c);
    s=s.replace(/^(\s*"database_name":\s*")([^"]*)(")/m, (_,a,b,c)=>a+b+"-canary"+c);
    fs.writeFileSync(f,s);
  '
  APP_NAME="$APP_NAME-canary"
  if [ -n "$DB_NAME" ]; then DB_NAME="$DB_NAME-canary"; fi
  echo "▸ canary mode: deploying as '$APP_NAME'"
fi

# --- resolve account id (env override, else first account on the token) ---
cf() { curl -s -H "Authorization: Bearer $CLOUDFLARE_API_TOKEN" -H "Content-Type: application/json" "$@"; }
json() { node -e 'let d="";process.stdin.on("data",c=>d+=c).on("end",()=>{const j=JSON.parse(d);let v=j;for(const k of process.argv[1].split("."))v=v?.[k];process.stdout.write(v==null?"":String(v));})' "$1"; }

ACCOUNT_ID="${CLOUDFLARE_ACCOUNT_ID:-}"
if [ -z "$ACCOUNT_ID" ]; then
  ACCOUNT_ID="$(cf "$API/accounts?per_page=1" | json 'result.0.id')"
  [ -n "$ACCOUNT_ID" ] || die "Could not resolve an account id from the token. Set CLOUDFLARE_ACCOUNT_ID."
fi
export CLOUDFLARE_ACCOUNT_ID="$ACCOUNT_ID"
echo "▸ account: $ACCOUNT_ID"

# Refuse to deploy into the wrong Cloudflare account. These sites belong to the
# personal account; a stale wrangler login or a token for another account would
# otherwise silently create a duplicate copy of the site somewhere else. Put the
# expected account id in scripts/.expected-account to arm this.
EXPECTED_FILE="$ROOT/scripts/.expected-account"
if [ -f "$EXPECTED_FILE" ]; then
  EXPECTED="$(grep -vE '^[[:space:]]*(#|$)' "$EXPECTED_FILE" | head -1 | tr -d '[:space:]')"
  if [ -n "$EXPECTED" ] && [ "$EXPECTED" != "$ACCOUNT_ID" ]; then
    die "wrong Cloudflare account.
  expected: $EXPECTED   (scripts/.expected-account)
  got:      $ACCOUNT_ID
  Nothing was deployed. Set CLOUDFLARE_ACCOUNT_ID / CLOUDFLARE_API_TOKEN to the
  right account, or re-authenticate (npx wrangler logout && npx wrangler login).
  If the account genuinely changed, update scripts/.expected-account."
  fi
fi

if [ -n "$DB_NAME" ]; then
  # --- create the D1 database if it doesn't exist, then fetch its id ---
  DB_ID="$(cf "$API/accounts/$ACCOUNT_ID/d1/database?name=$DB_NAME" | json 'result.0.uuid')"
  if [ -z "$DB_ID" ]; then
    echo "▸ creating D1 database '$DB_NAME'..."
    npx wrangler d1 create "$DB_NAME" >/dev/null
    DB_ID="$(cf "$API/accounts/$ACCOUNT_ID/d1/database?name=$DB_NAME" | json 'result.0.uuid')"
  fi
  [ -n "$DB_ID" ] || die "Failed to create or find D1 database '$DB_NAME'."
  echo "▸ database_id: $DB_ID"

  # --- write the id into wrangler.jsonc (the canary copy in canary mode) ---
  node -e '
    const fs=require("fs"), f="wrangler.jsonc";
    let s=fs.readFileSync(f,"utf8");
    s=s.replace(/("database_id":\s*")[^"]*(")/, `$1${process.argv[1]}$2`);
    fs.writeFileSync(f,s);
  ' "$DB_ID"
  echo "▸ wrangler.jsonc updated"

  # --- apply migrations to the remote database ---
  echo "▸ applying migrations..."
  npx wrangler d1 migrations apply "$DB_NAME" --remote
else
  echo "▸ no D1 database configured — skipping database setup"
fi

# --- deploy (register a workers.dev subdomain first if needed) ---
deploy() { npm run deploy 2>&1 | tee /tmp/bootstrap-deploy.log; }
echo "▸ deploying..."
if ! deploy; then
  if grep -q "workers.dev subdomain" /tmp/bootstrap-deploy.log; then
    [ -n "${WORKERS_SUBDOMAIN:-}" ] || die "This account has no workers.dev subdomain.
  Set one (globally unique, account-wide) and re-run:
    export WORKERS_SUBDOMAIN=your-subdomain"
    echo "▸ registering workers.dev subdomain '$WORKERS_SUBDOMAIN'..."
    cf -X PUT "$API/accounts/$ACCOUNT_ID/workers/subdomain" \
      --data "{\"subdomain\":\"$WORKERS_SUBDOMAIN\"}" >/dev/null
    echo "▸ redeploying..."
    deploy
  else
    die "Deploy failed. See output above."
  fi
fi

URL="$(grep -oE 'https://[a-zA-Z0-9.-]+\.workers\.dev' /tmp/bootstrap-deploy.log | head -1 || true)"
echo
echo "✅ Live: ${URL:-check the deploy output above for the URL}"
