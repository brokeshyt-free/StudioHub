#!/usr/bin/env bash
# Rebuilds the lock files (*.lock.txt) in this folder.
#
# Run this only when you mean to change the tested library set. "Update Runtime" in the app
# installs exactly what the lock files say and nothing newer, so a lock that was never run on
# a real Mac must not be shipped.
#
#   ./relock.sh            rebuild every lock
#   ./relock.sh bench      rebuild one (bench, mflux or video)
#
# bench and mflux are resolved from their short lists (bench.in, mflux.in).
# video is different: the video program is not on PyPI, so its lock is the program's own
# uv.lock at the commit named in video.source, plus the program itself from that commit.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")"

# mlx 0.33 publishes wheels for macOS 15 and later only.
export MACOSX_DEPLOYMENT_TARGET=15.0

header() {
  echo "# Exact library set for venvs/$1, built by relock.sh. Do not edit by hand."
  echo "# For Python 3.12 on macOS 15 or later, Apple chip."
  echo "# Built: $(date -u +%Y-%m-%d)"
}

relock_from_list() {
  local name="$1" tmp
  [[ -f "$name.in" ]] || { echo "No $name.in here" >&2; exit 2; }
  tmp="$(mktemp)"
  uv pip compile "$name.in" \
    --python-version 3.12 \
    --python-platform aarch64-apple-darwin \
    --no-header --quiet \
    -o "$tmp"
  {
    header "$name"
    echo "# Source: $name.in"
    echo "#"
    cat "$tmp"
  } > "$name.lock.txt"
  rm -f "$tmp"
  echo "$name.lock.txt: $(grep -c '==' "$name.lock.txt") libraries"
}

relock_video() {
  local RUNNER_REPO RUNNER_TAG RUNNER_COMMIT MLX_VERSION tmp archive
  # shellcheck disable=SC1091
  source ./video.source
  tmp="$(mktemp -d)"
  archive="https://github.com/$RUNNER_REPO/archive/$RUNNER_COMMIT"
  curl -fsSL "$archive.tar.gz" | tar -xz -C "$tmp" --strip-components=1
  # The program's own locked set (what its author installs and tests), without the program
  # itself and without the Windows-only entries.
  (cd "$tmp" && uv export --frozen --no-dev --package ltx-pipelines-mlx --no-emit-workspace \
      --no-hashes --format requirements-txt --quiet) \
    | grep -v '^#' | grep -v '^    #' | grep -v "sys_platform == 'win32'" \
    | sed -E "s/^mlx==[^ ]+/mlx==$MLX_VERSION/; s/^mlx-metal==[^ ]+/mlx-metal==$MLX_VERSION/" \
    > "$tmp/pins.txt"
  grep -q "^mlx==$MLX_VERSION" "$tmp/pins.txt" || { echo "mlx is not in the program's lock" >&2; exit 1; }
  {
    header video
    echo "# Source: video.source ($RUNNER_REPO $RUNNER_TAG, commit $RUNNER_COMMIT)"
    echo "# The program's own uv.lock at that commit, with one change: mlx $MLX_VERSION (see video.source)."
    echo "#"
    echo "ltx-core-mlx @ $archive.zip#subdirectory=packages/ltx-core-mlx"
    echo "ltx-pipelines-mlx @ $archive.zip#subdirectory=packages/ltx-pipelines-mlx"
    cat "$tmp/pins.txt"
  } > video.lock.txt
  rm -rf "$tmp"
  echo "video.lock.txt: $(grep -c '==' video.lock.txt) libraries + the video program ($RUNNER_TAG)"
}

names=("$@")
if [[ ${#names[@]} -eq 0 ]]; then
  names=(bench mflux video)
fi

for name in "${names[@]}"; do
  case "$name" in
    video) relock_video ;;
    *) relock_from_list "$name" ;;
  esac
done
