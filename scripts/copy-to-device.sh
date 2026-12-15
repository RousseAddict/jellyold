#!/bin/bash
# Copy the selected IPA to Filza's Documents directory; do not install it.
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
saved_device=${JELLYOLD_DEVICE_SSH_HOST-}; saved_device_set=${JELLYOLD_DEVICE_SSH_HOST+x}
saved_mode=${JELLYOLD_BUILD_MODE-}; saved_mode_set=${JELLYOLD_BUILD_MODE+x}
if [ -f "$ROOT/.env" ]; then source "$ROOT/.env"; fi
if [ "$saved_device_set" = x ]; then JELLYOLD_DEVICE_SSH_HOST=$saved_device; fi
if [ "$saved_mode_set" = x ]; then JELLYOLD_BUILD_MODE=$saved_mode; fi
HOST=${JELLYOLD_DEVICE_SSH_HOST:?Set JELLYOLD_DEVICE_SSH_HOST to an SSH host alias}
MODE=${JELLYOLD_BUILD_MODE:-dev}
case "$MODE" in
  prod) IPA_NAME=jellyold_ios8.ipa ;;
  dev) IPA_NAME=jellyold_ios8_dev.ipa ;;
  *) echo "JELLYOLD_BUILD_MODE must be prod or dev" >&2; exit 1 ;;
esac
OUTPUT=${JELLYOLD_OUTPUT_DIR:-"$ROOT/.build-local"}
[ -f "$OUTPUT/$IPA_NAME" ] || { echo "IPA not found: $OUTPUT/$IPA_NAME; run build-remote.sh first" >&2; exit 1; }
scp -O -o BatchMode=yes -o PreferredAuthentications=publickey "$OUTPUT/$IPA_NAME" "$HOST:/var/mobile/Documents/$IPA_NAME"
echo "Copied to /var/mobile/Documents/$IPA_NAME; install it in Filza."
