#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BENCH_PY="$HOME/Library/Application Support/StudioPipeline/venvs/bench/bin/python"

if [[ ! -x "$BENCH_PY" ]]; then
  echo "Bench venv not found. Run ./scripts/setup-mac.sh first." >&2
  exit 1
fi

echo "==> 1. Schema + Sculta validation"
time "$BENCH_PY" "${REPO_ROOT}/scripts/validate-schemas.py" --require-jsonschema

echo "==> 2. MLX LLM benchmarks (pass custom model IDs as args to override defaults)"
if [[ "$#" -gt 0 ]]; then
  "$BENCH_PY" "${REPO_ROOT}/benchmarks/bench_llm.py" --models "$@"
else
  "$BENCH_PY" "${REPO_ROOT}/benchmarks/bench_llm.py"
fi

cat <<'EOF'

==> 3. Record your chosen defaults in benchmarks/results.md.
For gated models (e.g. Gemma 4), log in once first:
  "$HOME/Library/Application Support/StudioPipeline/venvs/bench/bin/hf" auth login
EOF
