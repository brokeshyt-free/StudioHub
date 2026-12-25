#!/usr/bin/env python3
"""Prepare mlx-lm chat JSONL (train.jsonl / valid.jsonl) from real human scripts.

Supports mixing general-purpose JSONL records alongside creative scripts to
prevent narrative-logic regression when fine-tuning a small dataset.
"""

from __future__ import annotations

import argparse
import json
import pathlib
import random

SYSTEM = (
    "You are a sharp documentary scriptwriter. Short, concrete sentences. "
    "Physical facts first. Zero cliches or rhetorical questions. "
    "Write plain spoken narration only."
)


def make_record(title: str, text: str) -> dict:
    return {
        "messages": [
            {"role": "system", "content": SYSTEM},
            {"role": "user", "content": f"Write tight spoken narration for: {title}"},
            {"role": "assistant", "content": text.strip()},
        ]
    }


def load_jsonl(path: pathlib.Path) -> list[dict]:
    rows = []
    with path.open("r", encoding="utf-8") as f:
        for line in f:
            s = line.strip()
            if s:
                rows.append(json.loads(s))
    return rows


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--scripts-dir", required=True, help="Directory containing real human .txt scripts")
    parser.add_argument("--general-jsonl", help="Optional general-purpose chat JSONL for stabilization")
    parser.add_argument("--general-ratio", type=float, default=6.0, help="General samples per script sample")
    parser.add_argument("--valid-frac", type=float, default=0.1, help="Validation split fraction")
    parser.add_argument("--seed", type=int, default=42)
    parser.add_argument("--out-dir", required=True)
    args = parser.parse_args()

    rng = random.Random(args.seed)
    scripts_dir = pathlib.Path(args.scripts_dir)
    script_rows = []
    for txt in sorted(scripts_dir.glob("*.txt")):
        content = txt.read_text(encoding="utf-8").strip()
        if len(content.split()) < 15:
            continue
        title = txt.stem.replace("_", " ").replace("-", " ").title()
        script_rows.append(make_record(title, content))

    if not script_rows:
        print(f"No valid .txt scripts (>=15 words) found in {scripts_dir}")
        return 1

    all_rows = list(script_rows)
    if args.general_jsonl and pathlib.Path(args.general_jsonl).is_file():
        general = load_jsonl(pathlib.Path(args.general_jsonl))
        rng.shuffle(general)
        take = min(len(general), int(round(len(script_rows) * args.general_ratio)))
        all_rows.extend(general[:take])
        print(f"Mixed {len(script_rows)} scripts + {take} general samples (ratio {take/len(script_rows):.1f}:1)")
    else:
        print(f"Prepared {len(script_rows)} scripts (no general-jsonl provided; consider adding --general-jsonl)")

    rng.shuffle(all_rows)
    val_count = max(1, int(round(len(all_rows) * args.valid_frac))) if len(all_rows) > 1 else 0
    valid_rows = all_rows[:val_count]
    train_rows = all_rows[val_count:] or all_rows

    out_dir = pathlib.Path(args.out_dir)
    out_dir.mkdir(parents=True, exist_ok=True)
    for name, rows in (("train.jsonl", train_rows), ("valid.jsonl", valid_rows)):
        with (out_dir / name).open("w", encoding="utf-8") as f:
            for r in rows:
                f.write(json.dumps(r, ensure_ascii=False) + "\n")

    print(f"Wrote {len(train_rows)} train, {len(valid_rows)} valid -> {out_dir}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
