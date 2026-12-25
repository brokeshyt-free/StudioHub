#!/usr/bin/env bash
set -euo pipefail

# One-command bootstrap for a fresh Apple Silicon MacBook (macOS 15+).
# Assumes only this GitHub repository is cloned.
#
# Usage:
#   ./scripts/setup-mac.sh                      # install tools + python venvs (fast)
#   ./scripts/setup-mac.sh --download-defaults  # also pre-download starter LLM
#   ./scripts/setup-mac.sh --with-video         # also the video venv (LTX-2.3 through ltx-2-mlx)
#   ./scripts/setup-mac.sh --with-m5-kernels    # also install TheStageAI/qlip-mlx (the apps do not use it yet)
#   ./scripts/setup-mac.sh --with-training      # also create venv for mlx-lm-lora / FTPO

DOWNLOAD_DEFAULTS=0
WITH_VIDEO=0
WITH_M5_KERNELS=0
WITH_TRAINING=0
for arg in "$@"; do
  case "$arg" in
    --download-defaults) DOWNLOAD_DEFAULTS=1 ;;
    --with-video) WITH_VIDEO=1 ;;
    --with-m5-kernels) WITH_M5_KERNELS=1 ;;
    --with-training) WITH_TRAINING=1 ;;
    -h|--help)
      sed -n '3,12p' "$0"
      exit 0
      ;;
    *) echo "Unknown flag: $arg" >&2; exit 2 ;;
  esac
done

if [[ "$(uname -s)" != "Darwin" || "$(uname -m)" != "arm64" ]]; then
  echo "This script targets Apple Silicon macOS (arm64)." >&2
  exit 1
fi

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP_SUPPORT="$HOME/Library/Application Support/StudioPipeline"
MODELS_DIR="$APP_SUPPORT/models"
GRAMMARS_DIR="$APP_SUPPORT/grammars"
VENVS_DIR="$APP_SUPPORT/venvs"
SRC_DIR="$APP_SUPPORT/src"
PROJECTS_DIR="$HOME/Movies/StudioPipeline"

echo "==> 1/6 Checking Xcode Command Line Tools"
if ! xcode-select -p >/dev/null 2>&1; then
  echo "Installing Xcode Command Line Tools (complete the popup, then re-run this script)..."
  xcode-select --install || true
  exit 1
fi

echo "==> 2/6 Checking Homebrew"
if ! command -v brew >/dev/null 2>&1; then
  NONINTERACTIVE=1 /bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)"
fi
if [[ -x /opt/homebrew/bin/brew ]]; then
  eval "$(/opt/homebrew/bin/brew shellenv)"
fi

echo "==> 3/6 Installing CLI packages via Homebrew"
brew install ffmpeg uv jq xcodegen create-dmg

echo "==> 4/6 Installing pinned Sculta CLI (GPL-3.0, external binary)"
bash "${REPO_ROOT}/scripts/install-sculta.sh"
export PATH="$HOME/.local/bin:$PATH"

# Persist PATH and MLX allocator hygiene in ~/.zshrc if missing.
ZSHRC="$HOME/.zshrc"
touch "$ZSHRC"
if ! grep -q '/opt/homebrew/bin/brew shellenv' "$ZSHRC"; then
  echo 'eval "$(/opt/homebrew/bin/brew shellenv)"' >> "$ZSHRC"
fi
if ! grep -q '$HOME/.local/bin' "$ZSHRC"; then
  echo 'export PATH="$HOME/.local/bin:$PATH"' >> "$ZSHRC"
fi
if ! grep -q 'MLX_LM_CACHE_LIMIT' "$ZSHRC"; then
  echo 'export MLX_LM_CACHE_LIMIT=0' >> "$ZSHRC"
fi
export MLX_LM_CACHE_LIMIT=0

echo "==> 5/6 Creating shared directories, exporting Sculta GBNF, and creating Python 3.12 venvs"
mkdir -p "$MODELS_DIR" "$GRAMMARS_DIR" "$VENVS_DIR" "$SRC_DIR" "$PROJECTS_DIR"
sculta spec --gbnf > "$GRAMMARS_DIR/sculta.gbnf"

# The same exact library sets the apps install (scripts/requirements/*.lock.txt), nothing newer.
LOCKS="${REPO_ROOT}/scripts/requirements"
if [[ ! -d "$VENVS_DIR/bench" ]]; then
  uv venv --python 3.12 "$VENVS_DIR/bench"
fi
uv pip install --python "$VENVS_DIR/bench/bin/python" --requirement "$LOCKS/bench.lock.txt"

if [[ ! -d "$VENVS_DIR/mflux" ]]; then
  uv venv --python 3.12 "$VENVS_DIR/mflux"
fi
uv pip install --python "$VENVS_DIR/mflux/bin/python" --requirement "$LOCKS/mflux.lock.txt"

if [[ "$WITH_VIDEO" -eq 1 ]]; then
  if [[ ! -d "$VENVS_DIR/video" ]]; then
    uv venv --python 3.12 "$VENVS_DIR/video"
  fi
  uv pip install --python "$VENVS_DIR/video/bin/python" --requirement "$LOCKS/video.lock.txt"
  echo "Video venv ready at $VENVS_DIR/video (ltx-2-mlx; download a pack in Studio Hub > Models > Video)."
fi

if [[ "$WITH_TRAINING" -eq 1 ]]; then
  if [[ ! -d "$VENVS_DIR/train" ]]; then
    uv venv --python 3.12 "$VENVS_DIR/train"
  fi
  uv pip install --python "$VENVS_DIR/train/bin/python" --upgrade mlx-lm mlx-lm-lora
  echo "Training venv ready at $VENVS_DIR/train (for FTPO, see https://github.com/sam-paech/auto-antislop)."
fi

mkdir -p "$APP_SUPPORT/scripts"
cp "${REPO_ROOT}/scripts/mlx_generate.py" "${REPO_ROOT}/scripts/mflux_texture.py" "${REPO_ROOT}/scripts/hf_download.py" \
  "${REPO_ROOT}/scripts/ltx_video.py" "$APP_SUPPORT/scripts/"
chmod +x "$APP_SUPPORT/scripts/"*.py

if [[ "$WITH_M5_KERNELS" -eq 1 ]]; then
  MACOS_MAJOR="$(sw_vers -productVersion | cut -d. -f1)"
  if [[ "$MACOS_MAJOR" -lt 26 ]]; then
    echo "Skipping qlip-mlx: requires macOS 26+ (Metal 4) on M5+ (detected macOS $(sw_vers -productVersion))."
  else
    echo "==> Installing optional M5 Metal 4 kernels (TheStageAI/qlip-mlx, MIT). Note: the apps have no hook for it yet."
    if [[ ! -d "$SRC_DIR/qlip-mlx" ]]; then
      git clone --depth 1 https://github.com/TheStageAI/qlip-mlx.git "$SRC_DIR/qlip-mlx"
    fi
    "$VENVS_DIR/mflux/bin/python" -m ensurepip --upgrade >/dev/null 2>&1 || true
    uv pip install --python "$VENVS_DIR/mflux/bin/python" --upgrade "cmake>=3.27"
    "$VENVS_DIR/mflux/bin/python" -m pip install -e "$SRC_DIR/qlip-mlx"
  fi
fi

echo "==> 6/6 Verifying repo schemas & StudioContract package"
"$VENVS_DIR/bench/bin/python" "${REPO_ROOT}/scripts/validate-schemas.py" --require-jsonschema
(cd "${REPO_ROOT}/packages/StudioContract" && swift test)

if [[ "$DOWNLOAD_DEFAULTS" -eq 1 ]]; then
  echo "==> Downloading starter LLM into $MODELS_DIR (uses HF_HOME)"
  HF_HOME="$MODELS_DIR/hf" "$VENVS_DIR/bench/bin/hf" download mlx-community/Qwen3-30B-A3B-4bit-DWQ
fi

cat <<EOF

Done!
- Shared models dir : $MODELS_DIR
- Grammars dir      : $GRAMMARS_DIR (sculta.gbnf)
- Projects dir      : $PROJECTS_DIR
- Python venvs      : $VENVS_DIR/{bench,mflux}
- Sculta binary     : $(command -v sculta)
- MLX cache limit   : MLX_LM_CACHE_LIMIT=0 (persisted in ~/.zshrc)

Next steps:
  1. Reload shell:   source ~/.zshrc
  2. Optional (for gated HF models like Gemma 4):
                     "$VENVS_DIR/bench/bin/hf" auth login
  3. Run Stage 0 benchmark:
                     ./benchmarks/run.sh
EOF
