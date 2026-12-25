#!/usr/bin/env python3
"""Stage 0 MLX LLM benchmark runner.

Runs each candidate model in its own subprocess so macOS reclaims 100% of
Metal unified memory between runs. Parses peak memory and tok/s from
`python -m mlx_lm generate --verbose true`.
"""

from __future__ import annotations

import argparse
import json
import os
import pathlib
import re
import subprocess
import sys
import time

DEFAULT_MODELS = [
    "mlx-community/Qwen3-30B-A3B-4bit-DWQ",
    "mlx-community/Mistral-Small-3.2-24B-Instruct-2506-4bit",
    "mlx-community/Qwen3-14B-4bit",
]

PROMPT = (
    "Write a tight, human-sounding 45-word documentary narration explaining why "
    "runaway truck ramps use loose pea gravel instead of flat concrete. "
    "No cliches, no rhetorical questions, concrete physical details only."
)

RE_PROMPT = re.compile(r"Prompt:\s+\d+\s+tokens,\s+([\d.]+)\s+tokens-per-sec")
RE_GEN = re.compile(r"Generation:\s+\d+\s+tokens,\s+([\d.]+)\s+tokens-per-sec")
RE_PEAK = re.compile(r"Peak memory:\s+([\d.]+)\s+GB")


def bench_one(
    python_bin: str,
    model: str,
    max_tokens: int,
    kv_bits: int,
    max_kv_size: int,
    env: dict[str, str],
    quantized_kv_start: int = 512,
) -> dict:
    cmd = [
        python_bin,
        "-m",
        "mlx_lm",
        "generate",
        "--model",
        model,
        "--prompt",
        PROMPT,
        "--max-tokens",
        str(max_tokens),
        "--temp",
        "0.6",
    ]
    if kv_bits > 0:
        # Omit --max-kv-size when kv_bits is active to avoid RotatingKVCache Quantization NYI.
        cmd.extend(["--kv-bits", str(kv_bits), "--quantized-kv-start", str(max(128, quantized_kv_start))])
    elif max_kv_size > 0:
        cmd.extend(["--max-kv-size", str(max_kv_size)])
    t0 = time.monotonic()
    proc = subprocess.run(cmd, env=env, text=True, capture_output=True, check=False)
    wall = round(time.monotonic() - t0, 2)
    combined = proc.stdout + "\n" + proc.stderr

    prompt_tps = float(m.group(1)) if (m := RE_PROMPT.search(combined)) else None
    gen_tps = float(m.group(1)) if (m := RE_GEN.search(combined)) else None
    peak_gb = float(m.group(1)) if (m := RE_PEAK.search(combined)) else None

    return {
        "model": model,
        "kv_bits": kv_bits if kv_bits > 0 else None,
        "quantized_kv_start": quantized_kv_start if kv_bits > 0 else None,
        "max_kv_size": max_kv_size if (kv_bits <= 0 and max_kv_size > 0) else None,
        "exit_code": proc.returncode,
        "wall_sec": wall,
        "prompt_tok_s": prompt_tps,
        "gen_tok_s": gen_tps,
        "peak_ram_gb": peak_gb,
        "within_26gb_cap": (peak_gb is not None and peak_gb <= 26.0),
        "error": None if proc.returncode == 0 else combined.strip()[-400:],
    }


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--models", nargs="+", default=DEFAULT_MODELS)
    parser.add_argument("--max-tokens", type=int, default=160)
    parser.add_argument("--kv-bits", type=int, default=8, help="KV cache quantization bits (0 to disable)")
    parser.add_argument("--quantized-kv-start", type=int, default=512, help="Token offset to enable KV quantization")
    parser.add_argument("--max-kv-size", type=int, default=16384, help="Max KV cache tokens (used only when kv-bits=0)")
    parser.add_argument("--out", default="benchmarks/results.local.json")
    args = parser.parse_args()

    models_dir = pathlib.Path.home() / "Library/Application Support/StudioPipeline/models/hf"
    env = os.environ.copy()
    env.setdefault("HF_HOME", str(models_dir))
    env.setdefault("MLX_LM_CACHE_LIMIT", "0")

    results = []
    for model in args.models:
        kv_desc = f"kv_bits={args.kv_bits}@start={args.quantized_kv_start}" if args.kv_bits > 0 else f"max_kv={args.max_kv_size}"
        print(
            f"\n==> Benchmarking {model} ({kv_desc}, isolated)...",
            flush=True,
        )
        res = bench_one(
            sys.executable,
            model,
            args.max_tokens,
            args.kv_bits,
            args.max_kv_size,
            env,
            quantized_kv_start=args.quantized_kv_start,
        )
        results.append(res)
        if res["exit_code"] == 0:
            status = "PASS" if res["within_26gb_cap"] else "OVER CAP"
            print(
                f"    [{status}] peak={res['peak_ram_gb']} GB | "
                f"gen={res['gen_tok_s']} tok/s | prompt={res['prompt_tok_s']} tok/s | "
                f"wall={res['wall_sec']} s"
            )
        else:
            print(f"    [FAIL] exit={res['exit_code']}: {res['error']}")

    out_path = pathlib.Path(args.out)
    out_path.parent.mkdir(parents=True, exist_ok=True)
    out_path.write_text(json.dumps(results, indent=2) + "\n", encoding="utf-8")
    print(f"\nSaved raw results to {out_path}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
