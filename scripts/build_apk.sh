#!/usr/bin/env bash
# Build Pocket with all build-time configs from build_keys.env.
#
# Usage: ./scripts/build_apk.sh         (release — for sharing)
#        ./scripts/build_apk.sh debug   (debug   — for adb install -r)
#
# Reads build_keys.env at the repo root. If that file is missing,
# stop and tell the user to copy build_keys.env.example to
# build_keys.env first.

set -euo pipefail

# Repo root = parent of the directory this script lives in.
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
ENV_FILE="$ROOT/build_keys.env"
EXAMPLE_FILE="$ROOT/build_keys.env.example"

if [[ ! -f "$ENV_FILE" ]]; then
  echo "build_keys.env not found at $ENV_FILE" >&2
  echo "Run:  cp \"$EXAMPLE_FILE\" \"$ENV_FILE\"  and edit values, then try again." >&2
  exit 1
fi

MODE="${1:-release}"

case "$MODE" in
  release) FLAVOR=--release ;;
  debug)   FLAVOR=--debug ;;
  profile) FLAVOR=--profile ;;
  *)
    echo "unknown mode: $MODE (expected: release | debug | profile)" >&2
    exit 1
    ;;
esac

cd "$ROOT"
echo "→ flutter build apk $FLAVOR --dart-define-from-file=build_keys.env"
flutter build apk "$FLAVOR" --dart-define-from-file=build_keys.env
echo "✓ built build/app/outputs/flutter-apk/app-$MODE.apk"
