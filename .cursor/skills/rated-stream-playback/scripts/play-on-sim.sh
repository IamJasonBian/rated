#!/usr/bin/env bash
# Hot-launch Rated on the booted sim with an active stream URL.
set -euo pipefail

BUNDLE="${RATED_BUNDLE_ID:-com.iamjasonbian.rated}"
HASH="${RATED_STREAM_HASH:-8b4e24d853406ec09ceaeede854777ff0c7abcf3}"
TUNNEL_URL="http://127.0.0.1:18021/files/${HASH}"
CACHE_CANDIDATES=(
  /tmp/rated-stream-serve/cra.mp4
  /tmp/cra-sample.mp4
)

BOOT="$(xcrun simctl list devices booted | awk -F'[()]' '/Booted/{print $2; exit}')"
if [[ -z "${BOOT}" ]]; then
  echo "No booted simulator" >&2
  exit 1
fi

ensure_tunnel() {
  if curl -fsS -m 2 -o /dev/null "http://127.0.0.1:18021/streams" 2>/dev/null; then
    return 0
  fi
  pkill -f 'ssh.*18021:100.83.52.15:8021' 2>/dev/null || true
  ssh -o BatchMode=yes -o ConnectTimeout=8 -o ExitOnForwardFailure=yes \
    -fN -L "18021:100.83.52.15:8021" jasonzb@coach-in-a-cave
  sleep 1
  curl -fsS -m 5 "http://127.0.0.1:18021/streams" >/dev/null
}

pick_file_url() {
  local src="" data
  for c in "${CACHE_CANDIDATES[@]}"; do
    if [[ -f "$c" ]] && [[ "$(stat -f%z "$c")" -ge 5000000 ]]; then
      src="$c"
      break
    fi
  done
  [[ -n "$src" ]] || return 1
  data="$(xcrun simctl get_app_container "$BOOT" "$BUNDLE" data)"
  mkdir -p "${data}/Documents"
  cp "$src" "${data}/Documents/cra.mp4"
  echo "file://${data}/Documents/cra.mp4"
}

MODE="${1:-file}"
URL=""
case "$MODE" in
  file|"")
    URL="$(pick_file_url)" || {
      echo "No local cache; falling back to tunnel" >&2
      ensure_tunnel
      URL="$TUNNEL_URL"
    }
    ;;
  tunnel)
    ensure_tunnel
    URL="$TUNNEL_URL"
    ;;
  http://*|https://*|file://*)
    URL="$MODE"
    ;;
  *)
    echo "Usage: $0 [file|tunnel|<url>]" >&2
    exit 2
    ;;
esac

open -a Simulator
xcrun simctl terminate "$BOOT" "$BUNDLE" 2>/dev/null || true
xcrun simctl launch "$BOOT" "$BUNDLE" -play-stream "$URL"
echo "launched ${BUNDLE} on ${BOOT}"
echo "url ${URL}"
