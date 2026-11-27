#!/usr/bin/env bash
set -euo pipefail

# Packages universal, arm64, and x86_64 MicStay.app release ZIPs + SHA256SUMS.txt
# in a temporary staging area and only updates managed artifacts in --out-dir after verification.

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BUILD_SCRIPT="$ROOT_DIR/scripts/build.sh"
INFO_PLIST="$ROOT_DIR/Resources/Info.plist"
DIST_DIR="$ROOT_DIR/dist"
EXPECTED_VERSION=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --version)
      [[ $# -ge 2 ]] || { echo "Missing value for --version" >&2; exit 1; }
      EXPECTED_VERSION="$2"
      shift 2
      ;;
    --out-dir)
      [[ $# -ge 2 ]] || { echo "Missing value for --out-dir" >&2; exit 1; }
      DIST_DIR="$2"
      shift 2
      ;;
    *)
      echo "Unknown argument: $1" >&2
      echo "Usage: $0 [--version <x.y.z>] [--out-dir <dir>]" >&2
      exit 1
      ;;
  esac
done

plutil -lint "$INFO_PLIST" >/dev/null
VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$INFO_PLIST")"
BUILD_NUMBER="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$INFO_PLIST")"

[[ -n "$VERSION" ]] || { echo "Empty CFBundleShortVersionString in Info.plist" >&2; exit 1; }
[[ -n "$BUILD_NUMBER" ]] || { echo "Empty CFBundleVersion in Info.plist" >&2; exit 1; }

if [[ -n "$EXPECTED_VERSION" && "$VERSION" != "$EXPECTED_VERSION" ]]; then
  echo "Version mismatch: Info.plist has $VERSION, expected $EXPECTED_VERSION" >&2
  exit 1
fi

STAGING_DIR="$(mktemp -d)"
cleanup() {
  rm -rf "$STAGING_DIR"
}
trap cleanup EXIT

OUT_STAGE="$STAGING_DIR/out"
mkdir -p "$OUT_STAGE"

SLICE_X86="$STAGING_DIR/MicStay-x86_64"
SLICE_ARM="$STAGING_DIR/MicStay-arm64"
SLICE_UNI="$STAGING_DIR/MicStay-universal"

bash "$BUILD_SCRIPT" --compile-slice x86_64 "$SLICE_X86"
bash "$BUILD_SCRIPT" --compile-slice arm64 "$SLICE_ARM"
lipo -create "$SLICE_X86" "$SLICE_ARM" -output "$SLICE_UNI"

package_variant() {
  local variant="$1"
  local bin_path="$2"
  local expected_archs="$3"

  local variant_stage="$STAGING_DIR/pkg-$variant"
  local app_dir="$variant_stage/MicStay.app"
  local zip_path="$OUT_STAGE/MicStay-${VERSION}-${variant}.zip"

  mkdir -p "$variant_stage"
  bash "$BUILD_SCRIPT" --package-binary "$bin_path" "$app_dir"

  ditto -c -k --sequesterRsrc --keepParent "$app_dir" "$zip_path"

  # Unpack ZIP into a clean temp folder to verify bundle integrity, LICENSE, Mach-O slices, and code signature.
  local verify_dir="$STAGING_DIR/verify-$variant"
  mkdir -p "$verify_dir"
  ditto -x -k "$zip_path" "$verify_dir"

  local extracted_app="$verify_dir/MicStay.app"
  [[ -f "$extracted_app/Contents/Resources/AppIcon.icns" ]] || {
    echo "Missing AppIcon.icns inside extracted $variant archive" >&2
    exit 1
  }
  [[ -f "$extracted_app/Contents/Resources/LICENSE" ]] || {
    echo "Missing LICENSE inside extracted $variant archive" >&2
    exit 1
  }
  plutil -lint "$extracted_app/Contents/Info.plist" >/dev/null
  codesign --verify --strict "$extracted_app"

  local actual_archs
  actual_archs="$(lipo -archs "$extracted_app/Contents/MacOS/MicStay" | tr ' ' '\n' | sort | tr '\n' ' ' | xargs)"
  if [[ "$actual_archs" != "$expected_archs" ]]; then
    echo "Unexpected Mach-O archs in $variant ($actual_archs vs $expected_archs)" >&2
    exit 1
  fi
}

package_variant "universal" "$SLICE_UNI" "arm64 x86_64"
package_variant "arm64" "$SLICE_ARM" "arm64"
package_variant "x86_64" "$SLICE_X86" "x86_64"

(
  cd "$OUT_STAGE"
  shasum -a 256 "MicStay-${VERSION}-universal.zip" "MicStay-${VERSION}-arm64.zip" "MicStay-${VERSION}-x86_64.zip" > SHA256SUMS.txt
)

mkdir -p "$DIST_DIR"
for artifact in \
  "MicStay-${VERSION}-universal.zip" \
  "MicStay-${VERSION}-arm64.zip" \
  "MicStay-${VERSION}-x86_64.zip" \
  "SHA256SUMS.txt"
do
  mv -f "$OUT_STAGE/$artifact" "$DIST_DIR/$artifact"
done

echo "Release artifacts ready in $DIST_DIR:"
ls -lh "$DIST_DIR/MicStay-${VERSION}-"*.zip "$DIST_DIR/SHA256SUMS.txt"
cat "$DIST_DIR/SHA256SUMS.txt"
