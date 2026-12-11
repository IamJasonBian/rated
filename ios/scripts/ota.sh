#!/bin/zsh
# Publish a Rated OTA build via taildrop (great-lakes install page).
# Usage: ./scripts/ota.sh [tailnet-device|-]
#   default device "-" = publish only; pass a phone name to Taildrop the link.
set -euo pipefail
ROOT=${0:A:h:h}
DEV=${1:--}
ACK=1 exec ~/.claude/skills/taildrop/taildrop.sh "$DEV" "$ROOT" Rated com.iamjasonbian.rated
