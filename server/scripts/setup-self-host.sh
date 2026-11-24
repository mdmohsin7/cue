#!/usr/bin/env bash
set -euo pipefail
umask 077
cd "$(dirname "$0")/.."
docker compose up -d --wait backend
if [[ ! -f .env.self-host ]]; then
  tmp="$(mktemp .env.self-host.XXXXXX)"
  trap 'rm -f "$tmp"' EXIT
  printf '%s\n' 'CONVEX_SELF_HOSTED_URL=http://127.0.0.1:3210' > "$tmp"
  printf '%s' 'CONVEX_SELF_HOSTED_ADMIN_KEY=' >> "$tmp"
  docker compose exec -T backend ./generate_admin_key.sh >> "$tmp"
  mv "$tmp" .env.self-host
fi
cli=(./node_modules/.bin/convex)
vars="$("${cli[@]}" env list --names-only --env-file .env.self-host)"
if ! grep -qx BETTER_AUTH_SECRET <<< "$vars"; then
  openssl rand -base64 48 | "${cli[@]}" env set BETTER_AUTH_SECRET --env-file .env.self-host
fi
"${cli[@]}" dev --once --env-file .env.self-host
