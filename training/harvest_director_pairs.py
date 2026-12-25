#!/usr/bin/env python3
"""Harvest verified (narration -> shotlist.v1.json) pairs from completed projects.

Scans `~/Movies/StudioPipeline/*/render_report.v1.json` for `status == "complete"`
and exports mlx-lm chat JSONL for training `director-sculta.safetensors`.
"""

from __future__ import annotations

import argparse
import json
import pathlib
import random

SYSTEM = (
    "You are a technical 3D director. Convert the approved narration into a strict "
    "Shotlist v1 JSON object with valid Z-up Sculta-Pipe, 8n+1 frame_count, and "
    "no camera terms inside controlnet.surface_prompt."
)


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--projects-root", default=str(pathlib.Path.home() / "Movies/StudioPipeline"))
    parser.add_argument("--out-dir", default="training/data/director_sft")
    parser.add_argument("--valid-frac", type=float, default=0.1)
    parser.add_argument("--seed", type=int, default=42)
    args = parser.parse_args()

    root = pathlib.Path(args.projects_root)
    rows: list[dict] = []
    if root.is_dir():
        for project_dir in sorted(root.iterdir()):
            report_p = project_dir / "render_report.v1.json"
            shotlist_p = project_dir / "shotlist.v1.json"
            script_p = project_dir / "script.txt"
            if not (report_p.is_file() and shotlist_p.is_file() and script_p.is_file()):
                continue
            try:
                report = json.loads(report_p.read_text(encoding="utf-8"))
                if report.get("status") != "complete":
                    continue
                shotlist = json.loads(shotlist_p.read_text(encoding="utf-8"))
                narration = script_p.read_text(encoding="utf-8").strip()
            except Exception:
                continue
            user = (
                f"project_id: {shotlist.get('project_id', project_dir.name)}\n"
                f"title: {shotlist.get('title', project_dir.name)}\n"
                f"Narration:\n{narration}"
            )
            rows.append({
                "messages": [
                    {"role": "system", "content": SYSTEM},
                    {"role": "user", "content": user},
                    {"role": "assistant", "content": json.dumps(shotlist, ensure_ascii=False)},
                ]
            })

    if not rows:
        print(f"No completed projects found under {root}")
        return 0

    rng = random.Random(args.seed)
    rng.shuffle(rows)
    val_count = max(1, int(round(len(rows) * args.valid_frac))) if len(rows) > 1 else 0
    out_dir = pathlib.Path(args.out_dir)
    out_dir.mkdir(parents=True, exist_ok=True)
    for name, subset in (("train.jsonl", rows[val_count:] or rows), ("valid.jsonl", rows[:val_count])):
        with (out_dir / name).open("w", encoding="utf-8") as f:
            for r in subset:
                f.write(json.dumps(r, ensure_ascii=False) + "\n")
    print(f"Harvested {len(rows)} verified director pairs -> {out_dir}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
