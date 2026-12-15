#!/bin/bash
# Synchronize a fresh snapshot and build on the configured Monterey host.
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
# Shell environment variables override the local .env file.
saved_host=${JELLYOLD_SSH_HOST-}; saved_host_set=${JELLYOLD_SSH_HOST+x}
saved_mode=${JELLYOLD_BUILD_MODE-}; saved_mode_set=${JELLYOLD_BUILD_MODE+x}
if [ -f "$ROOT/.env" ]; then source "$ROOT/.env"; fi
if [ "$saved_host_set" = x ]; then JELLYOLD_SSH_HOST=$saved_host; fi
if [ "$saved_mode_set" = x ]; then JELLYOLD_BUILD_MODE=$saved_mode; fi
HOST=${JELLYOLD_SSH_HOST:?Set JELLYOLD_SSH_HOST to an SSH host alias}
MODE=${JELLYOLD_BUILD_MODE:-dev}
case "$MODE" in
  prod) IPA_NAME=jellyold_ios8.ipa ;;
  dev) IPA_NAME=jellyold_ios8_dev.ipa ;;
  *) echo "JELLYOLD_BUILD_MODE must be prod or dev" >&2; exit 1 ;;
esac
REMOTE="jellyold-build-snapshots/$(date +%Y%m%d-%H%M%S)-$$"
OUTPUT=${JELLYOLD_OUTPUT_DIR:-"$ROOT/.build-local"}
ssh -o BatchMode=yes "$HOST" "mkdir -p '$REMOTE'"
rsync -az --exclude=xcuserdata "$ROOT/jellyold" "$ROOT/scripts" "$HOST:$REMOTE/"
ssh -o BatchMode=yes "$HOST" "JELLYOLD_BUILD_MODE='$MODE' bash '$REMOTE/scripts/build-ios8.sh'"
mkdir -p "$OUTPUT"
scp -o BatchMode=yes "$HOST:Library/Caches/jellyold-build/$IPA_NAME" "$OUTPUT/$IPA_NAME"
echo "IPA: $OUTPUT/$IPA_NAME"
