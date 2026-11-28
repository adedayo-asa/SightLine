#!/usr/bin/env bash
# Starts the SightLine server plus a Cloudflare quick tunnel, so the phone can reach it
# from any network (cellular, venue Wi-Fi) without sharing a hotspot with the laptop.
# Usage: ./start.sh          (Ctrl+C stops both)
#        ./start.sh --local  (no tunnel; same-network only)
set -euo pipefail
cd "$(dirname "$0")"

[ -f .env ] || { echo "Missing server/.env (copy .env.example and add your keys)"; exit 1; }

# Create an access token once and keep it in .env, so the app only needs it pasted one time.
if ! grep -q '^SIGHTLINE_TOKEN=' .env; then
  [ -n "$(tail -c1 .env)" ] && echo >> .env  # don't glue the token onto a last line with no newline
  echo "SIGHTLINE_TOKEN=$(python3 -c 'import secrets; print(secrets.token_urlsafe(18))')" >> .env
fi

set -a; source .env; set +a
unset ANTHROPIC_BASE_URL  # other tools set this; it would send requests away from Anthropic's API

LOG_DIR="${TMPDIR:-/tmp}/sightline"; mkdir -p "$LOG_DIR"
.venv/bin/uvicorn main:app --host 0.0.0.0 --port "${PORT:-8000}" &
SERVER_PID=$!
TUNNEL_PID=""
trap 'kill $SERVER_PID $TUNNEL_PID 2>/dev/null' EXIT

if [ "${1:-}" = "--local" ]; then
  echo; echo "Local only: http://$(ipconfig getifaddr en0 2>/dev/null || echo '<laptop-ip>'):${PORT:-8000}"
else
  command -v cloudflared >/dev/null || { echo "Install the tunnel first: brew install cloudflared"; exit 1; }
  : > "$LOG_DIR/tunnel.log"
  cloudflared tunnel --no-autoupdate --url "http://localhost:${PORT:-8000}" > "$LOG_DIR/tunnel.log" 2>&1 &
  TUNNEL_PID=$!
  URL=""
  for _ in $(seq 1 30); do
    URL=$(grep -oE 'https://[a-z0-9-]+\.trycloudflare\.com' "$LOG_DIR/tunnel.log" | head -1 || true)
    [ -n "$URL" ] && break
    sleep 1
  done
  [ -n "$URL" ] || { echo "Tunnel didn't start; see $LOG_DIR/tunnel.log"; exit 1; }
  echo
  echo "=============================================="
  echo " Server URL:   $URL"
  echo " Access token: $SIGHTLINE_TOKEN"
  echo " Paste both into the app's Settings (gear icon)."
  echo " The URL changes every time you run this script."
  echo "=============================================="
fi
echo
wait $SERVER_PID
