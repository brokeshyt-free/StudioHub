#!/usr/bin/env python3
"""Evaluate shakespeare-worker across the 20-brief benchmark.

Measures:
  - Success rate (valid Shotlist v1 + sculta strict lint)
  - Mean slop score & clean-script rate (score <= 3)
  - Wall-clock latency per brief
"""

from __future__ import annotations

import argparse
import json
import pathlib
import subprocess
import sys
import tempfile
import time


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--worker", required=True, help="Path to shakespeare-worker binary")
    parser.add_argument("--briefs", default="training/eval_briefs.json")
    parser.add_argument("--backend", default="mock", choices=["mock", "mlx", "cloud", "server"])
    parser.add_argument("--provider", default="", help="Cloud provider (openrouter|anthropic|openai|gemini)")
    parser.add_argument("--server-url", default="", help="Local server URL for --backend server")
    parser.add_argument("--model", default="mlx-community/Qwen3-30B-A3B-4bit-DWQ")
    parser.add_argument("--voice-speed", type=float, default=1.0)
    parser.add_argument("--writer-lora", default="")
    parser.add_argument("--director-lora", default="")
    parser.add_argument("--antislop-profile", default="")
    parser.add_argument("--limit", type=int, default=0, help="Run only first N briefs (0 = all)")
    parser.add_argument("--out", default="training/eval_results.json")
    args = parser.parse_args()

    briefs = json.loads(pathlib.Path(args.briefs).read_text(encoding="utf-8"))
    if args.limit > 0:
        briefs = briefs[: args.limit]

    results = []
    with tempfile.TemporaryDirectory(prefix="shakespeare-eval-") as tmp:
        tmp_p = pathlib.Path(tmp)
        app_support = tmp_p / "support"
        projects = tmp_p / "projects"

        for b in briefs:
            pid = b["project_id"]
            cmd = [
                args.worker,
                "generate",
                "--project", pid,
                "--title", b["title"],
                "--topic", b["topic"],
                "--duration", str(b.get("duration_sec", 10)),
                "--backend", args.backend,
                "--model", args.model,
                "--voice-speed", f"{args.voice_speed:.2f}",
                "--app-support", str(app_support),
                "--projects-root", str(projects),
            ]
            if args.provider:
                cmd.extend(["--provider", args.provider])
            if args.server_url:
                cmd.extend(["--server-url", args.server_url])
            if args.writer_lora:
                cmd.extend(["--writer-lora", args.writer_lora])
            if args.director_lora:
                cmd.extend(["--director-lora", args.director_lora])
            if args.antislop_profile:
                cmd.extend(["--antislop-profile", args.antislop_profile])

            t0 = time.monotonic()
            proc = subprocess.run(cmd, text=True, capture_output=True, check=False)
            wall = round(time.monotonic() - t0, 2)
            slop_p = projects / pid / "slop_report.json"
            slop_score = None
            tts_hazards = 0
            if slop_p.is_file():
                try:
                    slop_doc = json.loads(slop_p.read_text(encoding="utf-8"))
                    slop_score = slop_doc.get("score")
                    tts_hazards = sum(
                        1 for i in slop_doc.get("issues", [])
                        if i.get("category") == "tts_format"
                    )
                except Exception:
                    pass
            ok = proc.returncode == 0 and (projects / pid / "shotlist.v1.json").is_file()
            results.append({
                "project_id": pid,
                "ok": ok,
                "slop_score": slop_score,
                "tts_hazards": tts_hazards,
                "wall_sec": wall,
                "error": None if ok else proc.stderr.strip()[-300:],
            })
            print(f"  {pid}: {'OK' if ok else 'FAIL'} | slop={slop_score} | tts_hazards={tts_hazards} | {wall}s", flush=True)

    passed = sum(1 for r in results if r["ok"])
    scores = [r["slop_score"] for r in results if r["slop_score"] is not None]
    clean = sum(1 for s in scores if s <= 3)
    tts_clean = sum(1 for r in results if r["ok"] and r["tts_hazards"] == 0)
    mean_slop = round(sum(scores) / len(scores), 2) if scores else None

    summary = {
        "backend": args.backend,
        "model": args.model,
        "voice_speed": args.voice_speed,
        "total": len(results),
        "valid_shotlists": passed,
        "valid_rate": round(passed / max(1, len(results)), 3),
        "clean_scripts": clean,
        "tts_clean_scripts": tts_clean,
        "mean_slop_score": mean_slop,
        "results": results,
    }
    out_p = pathlib.Path(args.out)
    out_p.parent.mkdir(parents=True, exist_ok=True)
    out_p.write_text(json.dumps(summary, indent=2) + "\n", encoding="utf-8")
    print(f"\nSummary: valid={passed}/{len(results)} | clean={clean}/{len(scores)} | tts_clean={tts_clean}/{passed} | mean_slop={mean_slop} -> {out_p}")
    return 0 if passed == len(results) else 1


if __name__ == "__main__":
    raise SystemExit(main())
