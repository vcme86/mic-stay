#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ARCH="$(uname -m)"
TEST_BIN="$(mktemp -d)/MicStayTests"
cleanup() {
  rm -rf "$(dirname "$TEST_BIN")"
}
trap cleanup EXIT

swiftc \
  -target "${ARCH}-apple-macos13.0" \
  -O \
  -warnings-as-errors \
  -import-objc-header "$ROOT_DIR/Sources/MicStayAtomics.h" \
  -framework AudioToolbox \
  -framework CoreAudio \
  "$ROOT_DIR/Sources/AudioDeviceCatalog.swift" \
  "$ROOT_DIR/Sources/Localization.swift" \
  "$ROOT_DIR/Sources/MicStreamKeeper.swift" \
  "$ROOT_DIR/Sources/PreferencesStore.swift" \
  "$ROOT_DIR/Tests/MicStayTests.swift" \
  -o "$TEST_BIN"

"$TEST_BIN"
