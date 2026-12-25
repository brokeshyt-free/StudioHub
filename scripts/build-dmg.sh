#!/usr/bin/env bash
set -euo pipefail

# Builds ad-hoc signed StudioHub-arm64.dmg, Shakespeare-arm64.dmg, and Render-arm64.dmg into dist/.
# Requires macOS with Xcode 16+, XcodeGen (`brew install xcodegen`), and hdiutil.
# Does NOT bundle model weights, Python, or GPL-3.0 `sculta`.

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DIST="$REPO_ROOT/dist"
BUILD="$REPO_ROOT/.build-dmg"
rm -rf "$DIST" "$BUILD"
mkdir -p "$DIST" "$BUILD"

# Build stamp copied into each app (commit and build date). The apps show it at the top of a
# run report, so a pasted report says which build it came from.
BUILD_STAMP="$(git -C "$REPO_ROOT" rev-parse --short HEAD 2>/dev/null || echo unknown) $(date -u +%Y-%m-%dT%H:%MZ)"
echo "==> Build stamp: $BUILD_STAMP"

echo "==> 1/5 Building release worker binaries (arm64)"
(cd "$REPO_ROOT/workers/shakespeare-worker" && swift build -c release --arch arm64)
(cd "$REPO_ROOT/workers/video-worker" && swift build -c release --arch arm64)

SW_BIN="$(cd "$REPO_ROOT/workers/shakespeare-worker" && swift build -c release --arch arm64 --show-bin-path)/shakespeare-worker"
VW_BIN="$(cd "$REPO_ROOT/workers/video-worker" && swift build -c release --arch arm64 --show-bin-path)/video-worker"

# Strip local debug symbols to shrink worker binaries without breaking ad-hoc signing.
strip -x "$SW_BIN" || true
strip -x "$VW_BIN" || true
file "$SW_BIN" "$VW_BIN"

package_dmg() {
  local volname="$1"
  local stage="$2"
  local out="$3"
  if ! hdiutil create -volname "$volname" -srcfolder "$stage" -ov -format ULFO "$out"; then
    hdiutil create -volname "$volname" -srcfolder "$stage" -ov -format UDZO "$out"
  fi
}

build_app() {
  local app_dir="$1"
  local scheme="$2"
  local dmg_name="$3"
  shift 3
  local helpers=("$@")

  echo "==> Generating Xcode project for $scheme"
  (cd "$app_dir" && xcodegen generate)

  echo "==> Building $scheme.app (Release, arm64, ad-hoc signed)"
  local log_file="$BUILD/build-$scheme.log"
  if ! xcodebuild \
    -project "$app_dir/${scheme}App.xcodeproj" \
    -scheme "$scheme" \
    -configuration Release \
    -destination "generic/platform=macOS" \
    ARCHS=arm64 \
    ONLY_ACTIVE_ARCH=NO \
    -derivedDataPath "$BUILD/dd-$scheme" \
    CODE_SIGN_IDENTITY="-" \
    CODE_SIGNING_REQUIRED=NO \
    CODE_SIGNING_ALLOWED=YES \
    build > "$log_file" 2>&1; then
    echo "ERROR: xcodebuild failed for $scheme. Matching diagnostics:" >&2
    grep -nE "error:|fatal error:|^\*\* BUILD FAILED" "$log_file" | head -n 60 >&2 || true
    echo "--- tail of $log_file ---" >&2
    tail -n 40 "$log_file" >&2
    exit 65
  fi
  tail -n 10 "$log_file"

  local built_app="$BUILD/dd-$scheme/Build/Products/Release/$scheme.app"
  file "$built_app/Contents/MacOS/$scheme"
  if ! lipo -archs "$built_app/Contents/MacOS/$scheme" | grep -qw arm64; then
    echo "ERROR: $scheme.app binary is not arm64: $(lipo -archs "$built_app/Contents/MacOS/$scheme")" >&2
    exit 1
  fi
  mkdir -p "$built_app/Contents/Helpers"
  for item in "${helpers[@]}"; do
    if [[ -n "$item" && -f "$item" ]]; then
      cp "$item" "$built_app/Contents/Helpers/$(basename "$item")"
      chmod +x "$built_app/Contents/Helpers/$(basename "$item")"
    fi
  done
  mkdir -p "$built_app/Contents/Resources"
  printf '%s\n' "$BUILD_STAMP" > "$built_app/Contents/Resources/studio_build.txt"

  # Re-sign bundle ad-hoc after embedding helper files and verify signature & bundled assets.
  codesign --force --deep --sign - "$built_app"
  codesign --verify --deep --strict "$built_app"
  test -s "$built_app/Contents/Resources/studio_build.txt" || { echo "ERROR: build stamp missing in $built_app" >&2; exit 1; }

  echo "==> Verifying $scheme.app bundle integrity, helpers, and 4K StudioUI resources"
  for item in "${helpers[@]}"; do
    if [[ -n "$item" && -f "$item" ]]; then
      local hpath="$built_app/Contents/Helpers/$(basename "$item")"
      test -x "$hpath" || { echo "ERROR: Helper missing/non-executable: $hpath" >&2; exit 1; }
    fi
  done
  if [[ -x "$built_app/Contents/Helpers/mlx_generate.py" ]]; then
    python3 "$built_app/Contents/Helpers/mlx_generate.py" --self-test
  fi
  if [[ -x "$built_app/Contents/Helpers/mflux_texture.py" ]]; then
    python3 "$built_app/Contents/Helpers/mflux_texture.py" --self-test
  fi
  if [[ -x "$built_app/Contents/Helpers/hf_download.py" ]]; then
    python3 "$built_app/Contents/Helpers/hf_download.py" --self-test
  fi
  if [[ -x "$built_app/Contents/Helpers/ltx_video.py" ]]; then
    python3 "$built_app/Contents/Helpers/ltx_video.py" --self-test
  fi
  if [[ -x "$built_app/Contents/Helpers/lock_status.py" ]]; then
    python3 "$built_app/Contents/Helpers/lock_status.py" --self-test
  fi
  # The installer inside the app must find the exact library lists next to it.
  if [[ -f "$built_app/Contents/Helpers/install-runtime.sh" ]]; then
    for lock in bench.lock.txt mflux.lock.txt video.lock.txt; do
      test -s "$built_app/Contents/Helpers/$lock" || { echo "ERROR: $lock missing next to install-runtime.sh in $built_app" >&2; exit 1; }
    done
  fi

  local ui_bundle
  ui_bundle="$(find "$built_app" -maxdepth 4 -type d -name "StudioUI_StudioUI.bundle" | head -n 1 || true)"
  if [[ -z "$ui_bundle" ]]; then
    echo "ERROR: StudioUI_StudioUI.bundle missing inside $built_app" >&2
    exit 1
  fi
  for bg in backdrop.jpg backdrop-light.jpg; do
    local bg_path="$ui_bundle/Contents/Resources/$bg"
    [[ -f "$bg_path" ]] || bg_path="$ui_bundle/$bg"
    test -f "$bg_path" || { echo "ERROR: Missing $bg in $ui_bundle" >&2; exit 1; }
    local bw bh
    bw="$(sips -g pixelWidth "$bg_path" | awk '/pixelWidth/{print $2}')"
    bh="$(sips -g pixelHeight "$bg_path" | awk '/pixelHeight/{print $2}')"
    if [[ "$bw" != "3840" || "$bh" != "2160" ]]; then
      echo "ERROR: $bg inside $scheme.app is ${bw}x${bh}, expected 3840x2160" >&2
      exit 1
    fi
  done
  local thumb_count
  thumb_count="$(find "$ui_bundle" -name 'style-thumb-*.webp' | wc -l | tr -d ' ')"
  if [[ "$thumb_count" -ne 30 ]]; then
    echo "ERROR: Expected 30 style-thumb-*.webp files in $scheme.app, found $thumb_count" >&2
    exit 1
  fi
  local app_icon_count
  app_icon_count="$(find "$ui_bundle" -name 'app-icon-*.png' | wc -l | tr -d ' ')"
  if [[ "$app_icon_count" -ne 3 ]]; then
    echo "ERROR: Expected 3 app-icon-*.png files in $scheme.app, found $app_icon_count" >&2
    exit 1
  fi
  test -f "$built_app/Contents/Resources/AppIcon.icns" || {
    echo "ERROR: Compiled AppIcon.icns missing inside $built_app/Contents/Resources" >&2
    exit 1
  }
  local plist_icon
  plist_icon="$(/usr/libexec/PlistBuddy -c "Print :CFBundleIconFile" "$built_app/Contents/Info.plist" 2>/dev/null || true)"
  if [[ -z "$plist_icon" ]]; then
    echo "ERROR: CFBundleIconFile missing in $built_app/Contents/Info.plist" >&2
    exit 1
  fi
  echo "    OK: $scheme.app signed, AppIcon.icns ($plist_icon), helpers, 4K backdrops, 3 app icons, 30/30 style thumbs"

  local stage="$BUILD/stage-$scheme"
  mkdir -p "$stage"
  cp -R "$built_app" "$stage/"
  ln -s /Applications "$stage/Applications"

  echo "==> Packaging $dmg_name"
  package_dmg "$scheme" "$stage" "$DIST/$dmg_name"
}

echo "==> 2/5 Building StudioHub.app + DMG"
build_app \
  "$REPO_ROOT/apps/StudioHubApp" \
  "StudioHub" \
  "StudioHub-arm64.dmg" \
  "$SW_BIN" \
  "$VW_BIN" \
  "$REPO_ROOT/scripts/mlx_generate.py" \
  "$REPO_ROOT/scripts/mflux_texture.py" \
  "$REPO_ROOT/scripts/ltx_video.py" \
  "$REPO_ROOT/scripts/hf_download.py" \
  "$REPO_ROOT/scripts/lock_status.py" \
  "$REPO_ROOT/scripts/requirements/bench.lock.txt" \
  "$REPO_ROOT/scripts/requirements/mflux.lock.txt" \
  "$REPO_ROOT/scripts/requirements/video.lock.txt" \
  "$REPO_ROOT/scripts/install-runtime.sh" \
  "$REPO_ROOT/scripts/install-sculta.sh"

echo "==> 3/5 Building Shakespeare.app + DMG"
build_app \
  "$REPO_ROOT/apps/ShakespeareApp" \
  "Shakespeare" \
  "Shakespeare-arm64.dmg" \
  "$SW_BIN" \
  "$REPO_ROOT/scripts/mlx_generate.py" \
  "$REPO_ROOT/scripts/hf_download.py"

echo "==> 4/5 Building Render.app + DMG"
build_app \
  "$REPO_ROOT/apps/RenderApp" \
  "Render" \
  "Render-arm64.dmg" \
  "$VW_BIN" \
  "$REPO_ROOT/scripts/mflux_texture.py" \
  "$REPO_ROOT/scripts/ltx_video.py"

echo "==> 5/5 Checksums & sizes"
ls -lh "$DIST"/*.dmg
(cd "$DIST" && shasum -a 256 *.dmg > SHA256SUMS.txt && cat SHA256SUMS.txt)
