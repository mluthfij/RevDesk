#!/usr/bin/env bash
# Deploys the RevDesk relay Worker to your free Cloudflare account (no domain needed) and writes
# ~/Library/Application Support/RevDesk/tunnel-relay.json, which RevDesk.app and `revdesk-host --tunnel`
# read: each new Quick Tunnel is then registered with the Worker, and the tablet keeps one fixed
# wss://revdesk-relay-<random>.<you>.workers.dev address.
#
#   bash cloudflare-relay/deploy.sh            deploy (or redeploy, same address and token)
#   bash cloudflare-relay/deploy.sh --new-token deploy with a fresh register token
#   bash cloudflare-relay/deploy.sh --remove   delete the Worker and the local config
#
# First time: `npx wrangler login`. The register token is never printed.
set -euo pipefail
cd "$(dirname "$0")"
CONFIG_DIR="$HOME/Library/Application Support/RevDesk"
CONFIG="$CONFIG_DIR/tunnel-relay.json"
if command -v wrangler >/dev/null; then WRANGLER=(wrangler); else WRANGLER=(npx --yes wrangler@4); fi

read_field() { [[ -f "$CONFIG" ]] && /usr/bin/plutil -extract "$1" raw -o - "$CONFIG" 2>/dev/null || true; }

NAME="$(read_field worker)"
TOKEN="$(read_field token)"

if [[ "${1:-}" == "--remove" ]]; then
  [[ -n "$NAME" ]] && "${WRANGLER[@]}" delete --name "$NAME" --force || true
  rm -f "$CONFIG"
  echo "Relay dihapus. RevDesk kembali memakai URL Quick Tunnel biasa."
  exit 0
fi

if ! "${WRANGLER[@]}" whoami 2>/dev/null | grep -q "associated with"; then
  echo "Belum login Cloudflare. Jalankan dulu: npx wrangler login" >&2
  exit 1
fi

[[ -z "$NAME" ]] && NAME="revdesk-relay-$(openssl rand -hex 4)"
if [[ -z "$TOKEN" || "${1:-}" == "--new-token" ]]; then TOKEN="$(openssl rand -hex 32)"; fi

OUT="$("${WRANGLER[@]}" deploy --name "$NAME" 2>&1)" || { echo "$OUT" >&2; exit 1; }
HTTPS_URL="$(grep -Eo "https://$NAME\.[a-z0-9-]+\.workers\.dev" <<<"$OUT" | head -n 1)"
if [[ -z "$HTTPS_URL" ]]; then
  echo "$OUT" >&2
  echo "Alamat workers.dev tidak ditemukan. Pilih subdomain workers.dev sekali di dashboard Cloudflare (Workers & Pages), lalu ulangi." >&2
  exit 1
fi
printf '%s' "$TOKEN" | "${WRANGLER[@]}" secret put REGISTER_TOKEN --name "$NAME" >/dev/null

mkdir -p "$CONFIG_DIR"
umask 077
WSS_URL="wss://${HTTPS_URL#https://}"
cat >"$CONFIG.tmp" <<EOF
{
  "url": "$WSS_URL",
  "token": "$TOKEN",
  "worker": "$NAME"
}
EOF
mv "$CONFIG.tmp" "$CONFIG"
chmod 600 "$CONFIG"

echo "Relay siap: $WSS_URL"
echo "Cek: curl $HTTPS_URL/_revdesk/health"
echo "Mulai ulang RevDesk di Mac (dengan Cloudflare Tunnel aktif), lalu scan QR WSS sekali di tablet."
