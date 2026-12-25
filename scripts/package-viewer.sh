#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
[[ $(uname -m) == arm64 ]] || { echo "Build on an Apple silicon Mac."; exit 1; }
if [[ -z "${BROKESH_BIN:-}" ]]; then
  swift build -c release -debug-info-format none
  BROKESH_BIN="$(swift build -c release --show-bin-path)"
fi
mkdir -p dist
stage=$(mktemp -d "$PWD/dist/staging.XXXXXX")
root="$stage/Brokesh"
mkdir -p "$root"
cp START-HERE.txt "$root/"
for name in StudioHub Shakespeare Render; do
  app="$root/$name.app"
  base="$app/Contents"
  src="apps/${name}App"
  mkdir -p "$base"/{MacOS,Helpers,Resources}
  cp "$BROKESH_BIN/$name" "$base/MacOS/"
  cp -R "$BROKESH_BIN/Brokesh_StudioUI.bundle" "$base/Resources/"
  sed -e "s/\$(EXECUTABLE_NAME)/$name/g" -e "s/\$(PRODUCT_NAME)/$name/g" \
    -e "s/\$(PRODUCT_BUNDLE_IDENTIFIER)/com.brokesh.${name}App/g" \
    -e 's/$(MARKETING_VERSION)/0.1.0/g;s/$(CURRENT_PROJECT_VERSION)/1/g' "$src/Info.plist" > "$base/Info.plist"
  plutil -insert CFBundleIconFile -string AppIcon.icns "$base/Info.plist"
  plutil -insert NSHumanReadableCopyright -string 'Brokesh' "$base/Info.plist"
  plutil -lint "$base/Info.plist"
  mkdir "$stage/$name.iconset"
  cp "$src"/Assets.xcassets/AppIcon.appiconset/*.png "$stage/$name.iconset/"
  python3 scripts/app-icon.py "$stage/$name.iconset" "$base/Resources/AppIcon.icns"
  echo "Brokesh preview 0.1.0" > "$base/Resources/studio_build.txt"
  if [[ "$name" != Render ]]; then
    cp "$BROKESH_BIN/ShakespeareWorker" "$base/Helpers/shakespeare-worker"
    cp scripts/{mlx_generate,hf_download}.py "$base/Helpers/"
  fi
  if [[ "$name" != Shakespeare ]]; then
    cp "$BROKESH_BIN/VideoWorker" "$base/Helpers/video-worker"
    cp scripts/{mflux_texture,ltx_video}.py "$base/Helpers/"
  fi
  if [[ "$name" == StudioHub ]]; then
    cp scripts/{install-runtime.sh,install-sculta.sh,lock_status.py} scripts/requirements/*.lock.txt "$base/Helpers/"
  fi
  mkdir -p "$base/Resources/Scripts"
  for helper in "$base"/Helpers/*.*; do
    mv "$helper" "$base/Resources/Scripts/"
    ln -s "../Resources/Scripts/$(basename "$helper")" "$helper"
  done
  for bin in "$base/MacOS/$name" "$base"/Helpers/*-worker; do
    strip -S "$bin"
    if [[ "$bin" == *-worker ]]; then codesign -fs - "$bin"; fi
  done
  codesign --force --deep --sign - "$app"
  codesign --verify --deep --strict "$app"
done
ditto -c -k --norsrc --keepParent "$root" dist/Brokesh-Mac-arm64.zip
(cd dist && shasum -a 256 Brokesh-Mac-arm64.zip > Brokesh-Mac-arm64.sha256)
