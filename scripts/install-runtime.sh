#!/usr/bin/env bash
set -euo pipefail

# Standalone end-user runtime installer for Apple Silicon macOS (arm64).
# Requires NO Homebrew, NO Xcode Command Line Tools, NO xcodegen, and NO create-dmg.
# Installs into ~/Library/Application Support/StudioPipeline/:
#   - Standalone `uv` (and managed Python 3.12)
#   - Pinned `sculta` CLI v0.4.7 (GPL-3.0, external SHA-256-verified binary)
#   - Static macOS `ffmpeg` + `ffprobe` (arm64/amd64, verified executable, zero Homebrew needed)
#   - Per-stage Python 3.12 venvs: `venvs/bench` (writer + model downloads), optional
#     `venvs/mflux` (pictures) and `venvs/video` (LTX-2.3 video through ltx-2-mlx)
#
# Library versions are exact. Each venv is installed from its lock file
# (bench.lock.txt, mflux.lock.txt, video.lock.txt, built by requirements/relock.sh): the set
# that ran on a real Mac, and nothing newer. If a lock cannot be installed, the step fails
# and whatever was installed before is left as it was.
#
# Usage:
#   ./install-runtime.sh               # uv + sculta + ffmpeg/ffprobe + bench venv
#   ./install-runtime.sh --with-mflux  # also the picture venv (mflux)
#   ./install-runtime.sh --with-video  # also the video venv (ltx-2-mlx)
#   ./install-runtime.sh --ffmpeg-only # install only static ffmpeg + ffprobe

WITH_MFLUX=0
WITH_VIDEO=0
FFMPEG_ONLY=0
for arg in "$@"; do
  case "$arg" in
    --with-mflux) WITH_MFLUX=1 ;;
    --with-video) WITH_VIDEO=1 ;;
    --ffmpeg-only) FFMPEG_ONLY=1 ;;
    -h|--help)
      sed -n '4,21p' "$0"
      exit 0
      ;;
    *) echo "Unknown flag: $arg" >&2; exit 2 ;;
  esac
done

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
APP_SUPPORT="$HOME/Library/Application Support/StudioPipeline"
BIN_DIR="$APP_SUPPORT/bin"
VENVS_DIR="$APP_SUPPORT/venvs"
GRAMMARS_DIR="$APP_SUPPORT/grammars"
MODELS_DIR="$APP_SUPPORT/models"
SCRIPTS_DIR="$APP_SUPPORT/scripts"
PROJECTS_DIR="$HOME/Movies/StudioPipeline"

mkdir -p "$BIN_DIR" "$VENVS_DIR" "$GRAMMARS_DIR" "$MODELS_DIR" "$SCRIPTS_DIR" "$PROJECTS_DIR"
export PATH="$BIN_DIR:$HOME/.local/bin:$HOME/.cargo/bin:/opt/homebrew/bin:/usr/local/bin:$PATH"
export MLX_LM_CACHE_LIMIT=0
export PYTHONUNBUFFERED=1

install_static_ffmpeg_from_url() {
  local tool="$1"
  local url="$2"
  local label="$3"
  local tmp_dir
  tmp_dir="$(mktemp -d)"
  echo "Downloading static macOS ${tool} from ${label}..."
  if curl -fL --retry 3 --connect-timeout 20 --max-time 240 "$url" -o "$tmp_dir/${tool}.zip"; then
    if command -v ditto >/dev/null 2>&1; then
      ditto -xk "$tmp_dir/${tool}.zip" "$tmp_dir/out"
    else
      unzip -o -q "$tmp_dir/${tool}.zip" -d "$tmp_dir/out"
    fi
    local bin_found
    bin_found="$(find "$tmp_dir/out" -type f -name "$tool" | head -n 1 || true)"
    if [[ -n "$bin_found" && -f "$bin_found" ]]; then
      install -m 0755 "$bin_found" "$BIN_DIR/$tool"
      xattr -d com.apple.quarantine "$BIN_DIR/$tool" >/dev/null 2>&1 || true
      if ! "$BIN_DIR/$tool" -version >/dev/null 2>&1; then
        codesign --force --sign - "$BIN_DIR/$tool" >/dev/null 2>&1 || true
      fi
      if "$BIN_DIR/$tool" -version >/dev/null 2>&1; then
        echo "Installed $tool -> $BIN_DIR/$tool ($("$BIN_DIR/$tool" -version | head -n 1))"
        rm -rf "$tmp_dir"
        return 0
      fi
    fi
  fi
  rm -rf "$tmp_dir"
  return 1
}

install_static_ffmpeg_tool() {
  local tool="$1"
  local arch_label="$2"
  local primary="https://ffmpeg.martin-riedl.de/redirect/latest/macos/${arch_label}/release/${tool}.zip"
  local fallback="https://evermeet.cx/ffmpeg/getrelease/${tool}/zip"

  if install_static_ffmpeg_from_url "$tool" "$primary" "ffmpeg.martin-riedl.de (${arch_label})"; then
    return 0
  fi
  echo "Primary mirror failed for ${tool}; trying evermeet.cx fallback..."
  if install_static_ffmpeg_from_url "$tool" "$fallback" "evermeet.cx"; then
    return 0
  fi
  return 1
}

ensure_ffmpeg() {
  echo "==> Checking ffmpeg & ffprobe"
  local have_ffmpeg=0
  local have_ffprobe=0
  command -v ffmpeg >/dev/null 2>&1 && have_ffmpeg=1
  command -v ffprobe >/dev/null 2>&1 && have_ffprobe=1

  if [[ "$have_ffmpeg" -eq 1 && "$have_ffprobe" -eq 1 ]]; then
    echo "Using existing ffmpeg: $(command -v ffmpeg)"
    echo "Using existing ffprobe: $(command -v ffprobe)"
    return 0
  fi

  local os_name arch_name ff_arch
  os_name="$(uname -s)"
  arch_name="$(uname -m)"
  if [[ "$os_name" == "Darwin" ]]; then
    if [[ "$arch_name" == "arm64" ]]; then
      ff_arch="arm64"
    else
      ff_arch="amd64"
    fi

    local ok=1
    if [[ "$have_ffmpeg" -eq 0 ]]; then
      install_static_ffmpeg_tool "ffmpeg" "$ff_arch" || ok=0
    fi
    if [[ "$have_ffprobe" -eq 0 ]]; then
      install_static_ffmpeg_tool "ffprobe" "$ff_arch" || ok=0
    fi

    if [[ "$ok" -eq 1 ]]; then
      return 0
    fi
  fi

  # Fallback: if Homebrew is installed, use brew install ffmpeg
  if command -v brew >/dev/null 2>&1; then
    echo "Static download failed; falling back to 'brew install ffmpeg'..."
    brew install ffmpeg
    return 0
  fi

  echo "ERROR: Could not automatically install ffmpeg/ffprobe. Check internet connection or install via 'brew install ffmpeg'." >&2
  return 1
}

if [[ "$FFMPEG_ONLY" -eq 1 ]]; then
  ensure_ffmpeg
  echo "Done! ffmpeg & ffprobe ready."
  exit 0
fi

STEP_ERRORS=0

for helper in mlx_generate.py mflux_texture.py hf_download.py ltx_video.py; do
  if [[ -f "$SCRIPT_DIR/$helper" ]]; then
    cp "$SCRIPT_DIR/$helper" "$SCRIPTS_DIR/$helper"
    chmod +x "$SCRIPTS_DIR/$helper"
  fi
done

# Prints the path of a lock file: next to this script (inside the app) or in requirements/
# (a source checkout). Prints nothing when it is not there.
find_lock() {
  local name="$1" candidate
  for candidate in "$SCRIPT_DIR/$name" "$SCRIPT_DIR/requirements/$name"; do
    if [[ -f "$candidate" ]]; then
      printf '%s\n' "$candidate"
      return 0
    fi
  done
  return 1
}

# install_locked <venv name> <lock file name> <what it is for>
# Creates the venv if needed and installs exactly the versions in the lock file.
# Returns 1 (and changes nothing more) when the lock is missing or cannot be installed.
install_locked() {
  local venv="$VENVS_DIR/$1" lock_name="$2" label="$3" lock count
  if ! lock="$(find_lock "$lock_name")"; then
    echo "ERROR: $lock_name is missing next to install-runtime.sh, so the libraries for $label cannot be installed. Extract the complete Brokesh folder again." >&2
    return 1
  fi
  if [[ ! -x "$venv/bin/python" ]]; then
    "$UV_BIN" venv --python 3.12 "$venv" || { echo "ERROR: could not create the Python environment for $label." >&2; return 1; }
  fi
  count="$(grep -cE '^[A-Za-z0-9][A-Za-z0-9._-]*(==| @ )' "$lock" || true)"
  echo "==> Installing the tested library set for $label ($count libraries, exact versions, $lock_name)"
  if "$UV_BIN" pip install --python "$venv/bin/python" --requirement "$lock"; then
    # Kept next to the venv so a run report can say which set is installed.
    "$UV_BIN" pip freeze --python "$venv/bin/python" > "$venv/installed.freeze.txt" 2>/dev/null || true
    local status="installed from $lock_name"
    if [[ -f "$SCRIPT_DIR/lock_status.py" ]]; then
      status="$("$venv/bin/python" "$SCRIPT_DIR/lock_status.py" "$lock" 2>/dev/null || true)"
      [[ -n "$status" ]] || status="installed from $lock_name (not checked)"
    fi
    printf '%s\n' "$status" > "$venv/installed.status.txt"
    echo "    $1: $status"
    return 0
  fi
  echo "ERROR: the tested library set for $label could not be installed (see the lines above). Nothing newer was installed in its place." >&2
  return 1
}

echo "==> 1/4 Checking standalone uv"
if ! command -v uv >/dev/null 2>&1; then
  curl -LsSf https://astral.sh/uv/install.sh | env UV_INSTALL_DIR="$BIN_DIR" UV_NO_MODIFY_PATH=1 sh || STEP_ERRORS=$((STEP_ERRORS + 1))
fi
UV_BIN="$(command -v uv || true)"
if [[ -z "$UV_BIN" && -x "$BIN_DIR/uv" ]]; then
  UV_BIN="$BIN_DIR/uv"
fi
if [[ -n "$UV_BIN" ]]; then
  echo "Using uv: $UV_BIN ($("$UV_BIN" --version))"
else
  echo "ERROR: uv installation did not produce an executable uv binary." >&2
  STEP_ERRORS=$((STEP_ERRORS + 1))
fi

echo "==> 2/4 Checking pinned Sculta CLI (v0.4.7, external binary)"
if ! command -v sculta >/dev/null 2>&1; then
  if [[ -f "$SCRIPT_DIR/install-sculta.sh" ]]; then
    if ! INSTALL_DIR="$BIN_DIR" bash "$SCRIPT_DIR/install-sculta.sh"; then
      echo "WARN: sculta install failed; continuing with ffmpeg & Python venvs." >&2
      STEP_ERRORS=$((STEP_ERRORS + 1))
    fi
  else
    echo "WARN: install-sculta.sh not found alongside install-runtime.sh." >&2
    STEP_ERRORS=$((STEP_ERRORS + 1))
  fi
fi
if command -v sculta >/dev/null 2>&1; then
  sculta spec --gbnf > "$GRAMMARS_DIR/sculta.gbnf" || true
  echo "Exported $GRAMMARS_DIR/sculta.gbnf"
fi

echo "==> 3/4 Installing static ffmpeg & ffprobe (no Homebrew needed)"
if ! ensure_ffmpeg; then
  echo "WARN: ffmpeg/ffprobe install failed; continuing with Python venvs." >&2
  STEP_ERRORS=$((STEP_ERRORS + 1))
fi

echo "==> 4/4 Python 3.12 environments with exact library versions"
if [[ -n "$UV_BIN" ]]; then
  install_locked bench bench.lock.txt "the writer and model downloads" || STEP_ERRORS=$((STEP_ERRORS + 1))

  if [[ "$WITH_MFLUX" -eq 1 ]]; then
    install_locked mflux mflux.lock.txt "pictures (mflux)" || STEP_ERRORS=$((STEP_ERRORS + 1))
  fi

  if [[ "$WITH_VIDEO" -eq 1 ]]; then
    # ltx-2-mlx is not on PyPI: the lock installs it from the source archive of one exact commit.
    install_locked video video.lock.txt "video (LTX-2.3 through ltx-2-mlx)" || STEP_ERRORS=$((STEP_ERRORS + 1))
  fi
fi

if [[ "$STEP_ERRORS" -gt 0 ]]; then
  echo "Finished with ${STEP_ERRORS} warning(s)/error(s). Review log above." >&2
  exit 1
fi

echo "Done! Runtime ready under $APP_SUPPORT"
