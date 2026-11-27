#!/usr/bin/env bash
set -euo pipefail

# Build build/MicStay.app as a universal binary (x86_64 + arm64) by default.
# Pass --arch host to build only for the current machine architecture.
# Also supports --compile-slice <x86_64|arm64> <out_bin> and --package-binary <bin> <out_app>
# so scripts/release.sh shares the exact same build pipeline without duplicating flags.
# Pass --disable-bridging-pch to compile against the original bridging header.

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BUILD_DIR="$ROOT_DIR/build"
APP_DIR="$BUILD_DIR/MicStay.app"
BUNDLE_ID="io.github.vcme86.mic-stay"

MIN_MACOS="13.0"
ARCH_MODE="universal"
SLICE_ARCH=""
SLICE_OUT=""
PACKAGE_BIN=""
PACKAGE_OUT=""
DISABLE_BRIDGING_PCH=false

while [[ $# -gt 0 ]]; do
  case "$1" in
    --arch)
      [[ $# -ge 2 ]] || { echo "Missing value for --arch" >&2; exit 1; }
      ARCH_MODE="$2"
      shift 2
      ;;
    --compile-slice)
      [[ $# -ge 3 ]] || { echo "Usage: $0 --compile-slice <x86_64|arm64> <out_bin>" >&2; exit 1; }
      SLICE_ARCH="$2"
      SLICE_OUT="$3"
      shift 3
      ;;
    --package-binary)
      [[ $# -ge 3 ]] || { echo "Usage: $0 --package-binary <bin_path> <out_app>" >&2; exit 1; }
      PACKAGE_BIN="$2"
      PACKAGE_OUT="$3"
      shift 3
      ;;
    --disable-bridging-pch)
      DISABLE_BRIDGING_PCH=true
      shift
      ;;
    *)
      echo "Unknown argument: $1" >&2
      echo "Usage: $0 [--arch universal|host]" >&2
      exit 1
      ;;
  esac
done

case "$ARCH_MODE" in
  universal|host) ;;
  *)
    echo "Invalid --arch mode: $ARCH_MODE (expected universal or host)" >&2
    exit 1
    ;;
esac

SOURCES=(
  "$ROOT_DIR/Sources/AudioDeviceCatalog.swift"
  "$ROOT_DIR/Sources/Localization.swift"
  "$ROOT_DIR/Sources/MicStreamKeeper.swift"
  "$ROOT_DIR/Sources/PreferencesStore.swift"
  "$ROOT_DIR/Sources/StatusBarController.swift"
  "$ROOT_DIR/Sources/main.swift"
)

BRIDGING_HEADER="$ROOT_DIR/Sources/MicStayAtomics.h"
ICON_PATH="$ROOT_DIR/Resources/AppIcon.icns"
INFO_PLIST="$ROOT_DIR/Resources/Info.plist"
LICENSE_PATH="$ROOT_DIR/LICENSE"

COMMON_FLAGS=(
  -O
  -warnings-as-errors
  -import-objc-header "$BRIDGING_HEADER"
  -framework AppKit
  -framework AudioToolbox
  -framework AVFoundation
  -framework CoreAudio
  -framework ServiceManagement
)
if [[ "$DISABLE_BRIDGING_PCH" == true ]]; then
  COMMON_FLAGS+=(-disable-bridging-pch)
fi

compile_slice() {
  local arch="$1"
  local out_bin="$2"
  mkdir -p "$(dirname "$out_bin")"
  swiftc -target "${arch}-apple-macos${MIN_MACOS}" "${COMMON_FLAGS[@]}" "${SOURCES[@]}" -o "$out_bin"
}

validate_app_destination() {
  local dest_app="$1"
  [[ "$dest_app" == *.app ]] || {
    echo "Refusing app path without .app suffix: $dest_app" >&2
    exit 1
  }
  if [[ -e "$dest_app" ]]; then
    local existing_plist="$dest_app/Contents/Info.plist"
    [[ -d "$dest_app" && -f "$existing_plist" ]] || {
      echo "Refusing to overwrite existing non-MicStay path: $dest_app" >&2
      exit 1
    }
    local existing_id=""
    existing_id="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$existing_plist" 2>/dev/null || true)"
    [[ "$existing_id" == "$BUNDLE_ID" ]] || {
      echo "Refusing to overwrite existing app with different bundle identifier ($existing_id): $dest_app" >&2
      exit 1
    }
  fi
}

package_app_bundle() {
  local src_bin="$1"
  local dest_app="$2"

  validate_app_destination "$dest_app"

  [[ -f "$src_bin" ]] || { echo "Missing compiled binary: $src_bin" >&2; exit 1; }
  [[ -f "$ICON_PATH" ]] || { echo "Missing AppIcon.icns: $ICON_PATH" >&2; exit 1; }
  [[ -f "$INFO_PLIST" ]] || { echo "Missing Info.plist: $INFO_PLIST" >&2; exit 1; }
  [[ -f "$LICENSE_PATH" ]] || { echo "Missing LICENSE: $LICENSE_PATH" >&2; exit 1; }

  local dest_parent
  dest_parent="$(dirname "$dest_app")"
  mkdir -p "$dest_parent"

  local stage_dir
  stage_dir="$(mktemp -d)"
  local staged_app="$stage_dir/MicStay.app"
  local contents_dir="$staged_app/Contents"
  local macos_dir="$contents_dir/MacOS"
  local resources_dir="$contents_dir/Resources"
  local dest_bin="$macos_dir/MicStay"

  cleanup_stage() {
    rm -rf "$stage_dir"
  }
  trap cleanup_stage RETURN

  mkdir -p "$macos_dir" "$resources_dir"

  cp "$src_bin" "$dest_bin"
  chmod +x "$dest_bin"
  cp "$INFO_PLIST" "$contents_dir/Info.plist"
  cp "$ICON_PATH" "$resources_dir/AppIcon.icns"
  cp "$LICENSE_PATH" "$resources_dir/LICENSE"

  # Ad-hoc signature provides a local code signature (rebuilding rotates CDHash).
  codesign --force --sign - "$staged_app"

  plutil -lint "$contents_dir/Info.plist" >/dev/null
  codesign --verify --strict "$staged_app"

  rm -rf "$dest_app"
  mv "$staged_app" "$dest_app"
}

if [[ -n "$SLICE_ARCH" ]]; then
  compile_slice "$SLICE_ARCH" "$SLICE_OUT"
  exit 0
fi

if [[ -n "$PACKAGE_BIN" ]]; then
  package_app_bundle "$PACKAGE_BIN" "$PACKAGE_OUT"
  exit 0
fi

validate_app_destination "$APP_DIR"
mkdir -p "$BUILD_DIR"

WORK_BIN_DIR="$(mktemp -d)"
trap 'rm -rf "$WORK_BIN_DIR"' EXIT

if [[ "$ARCH_MODE" == "universal" ]]; then
  BIN_X86="$WORK_BIN_DIR/MicStay-x86_64"
  BIN_ARM="$WORK_BIN_DIR/MicStay-arm64"
  BIN_UNI="$WORK_BIN_DIR/MicStay-universal"

  compile_slice "x86_64" "$BIN_X86"
  compile_slice "arm64" "$BIN_ARM"
  lipo -create "$BIN_X86" "$BIN_ARM" -output "$BIN_UNI"
  package_app_bundle "$BIN_UNI" "$APP_DIR"
else
  HOST_ARCH="$(uname -m)"
  BIN_HOST="$WORK_BIN_DIR/MicStay-${HOST_ARCH}"
  compile_slice "$HOST_ARCH" "$BIN_HOST"
  package_app_bundle "$BIN_HOST" "$APP_DIR"
fi

echo "Built: $APP_DIR"
lipo -info "$APP_DIR/Contents/MacOS/MicStay"
