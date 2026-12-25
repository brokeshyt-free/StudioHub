#!/usr/bin/env python3
"""Validate schemas, example fixtures, and optional Sculta-Pipe snippets."""

from __future__ import annotations

import argparse
import json
import pathlib
import shutil
import subprocess
import sys

ROOT = pathlib.Path(__file__).resolve().parent.parent
SCHEMAS = ROOT / "schemas"
EXAMPLES = SCHEMAS / "examples"

VALID_FRAMES = {49, 73, 97, 121}
VALID_MODES = {"still_parallax", "keyframe_i2v", "depth_video"}


def load_json(path: pathlib.Path) -> dict:
    with path.open("r", encoding="utf-8") as f:
        return json.load(f)


def basic_shotlist_checks(data: dict, path: pathlib.Path) -> list[str]:
    errs: list[str] = []
    if data.get("schema_version") != "1.0":
        errs.append(f"{path.name}: schema_version must be '1.0'")
    for req in ("project_id", "title", "fps", "resolution", "shots"):
        if req not in data:
            errs.append(f"{path.name}: missing required field '{req}'")
    for shot in data.get("shots", []):
        sid = shot.get("shot_id", "<unknown>")
        if shot.get("frame_count") not in VALID_FRAMES:
            errs.append(f"{path.name}:{sid}: frame_count must be in {sorted(VALID_FRAMES)}")
        if shot.get("motion_mode") not in VALID_MODES:
            errs.append(f"{path.name}:{sid}: invalid motion_mode '{shot.get('motion_mode')}'")
        blk = shot.get("blockout", {})
        if blk.get("unit") != "m":
            errs.append(f"{path.name}:{sid}: blockout.unit must be 'm'")
        if "sculta_code" not in blk and "assets" not in blk:
            errs.append(f"{path.name}:{sid}: blockout requires sculta_code or assets")
        cam = blk.get("camera", {})
        for k in ("lens_mm", "eye_m", "target_m"):
            if k not in cam:
                errs.append(f"{path.name}:{sid}: camera missing '{k}'")
        if not blk.get("render_passes"):
            errs.append(f"{path.name}:{sid}: render_passes must be non-empty")
        cn = shot.get("controlnet", {})
        if not cn.get("surface_prompt"):
            errs.append(f"{path.name}:{sid}: controlnet.surface_prompt required")
    return errs


def run_sculta(sculta_bin: str, shot_id: str, code: str) -> str | None:
    proc = subprocess.run(
        [sculta_bin, "eval", "--scene", "--strict", "--critique", "--json", "-"],
        input=code,
        text=True,
        capture_output=True,
        check=False,
    )
    if proc.returncode != 0:
        return f"sculta failed for {shot_id} (exit {proc.returncode}): {proc.stderr.strip() or proc.stdout.strip()}"
    try:
        obs = json.loads(proc.stdout)
    except json.JSONDecodeError as exc:
        return f"sculta emitted non-JSON for {shot_id}: {exc}"
    if obs.get("boolean_approximate"):
        return f"sculta reported boolean_approximate for {shot_id}"
    return None


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--sculta", default=shutil.which("sculta"), help="Path to sculta CLI binary")
    parser.add_argument("--require-jsonschema", action="store_true", help="Fail if python jsonschema is not installed")
    args = parser.parse_args()

    errors: list[str] = []

    # 1. Ensure every schema file is valid JSON.
    schemas: dict[str, dict] = {}
    for schema_path in sorted(SCHEMAS.glob("*.json")):
        try:
            schemas[schema_path.name] = load_json(schema_path)
        except Exception as exc:
            errors.append(f"Invalid JSON in {schema_path}: {exc}")

    # 2. Load optional jsonschema validator.
    try:
        import jsonschema  # type: ignore
        has_jsonschema = True
    except ImportError:
        has_jsonschema = False
        if args.require_jsonschema:
            print("ERROR: jsonschema package is required (--require-jsonschema)", file=sys.stderr)
            return 1
        print("NOTE: python 'jsonschema' not installed; running built-in structural checks only.")

    mapping = [
        (EXAMPLES / "shotlist_ramp.v1.json", "shotlist.v1.json"),
        (EXAMPLES / "shotlist_product.v1.json", "shotlist.v1.json"),
        (EXAMPLES / "feedback_sample.v1.json", "feedback.v1.json"),
        (EXAMPLES / "render_report_sample.v1.json", "render_report.v1.json"),
        (EXAMPLES / "settings_sample.v1.json", "settings.v1.json"),
        (EXAMPLES / "style_sample.v1.json", "style.v1.json"),
        (EXAMPLES / "review_report_sample.v1.json", "review_report.v1.json"),
        (ROOT / "catalog" / "latest_models.v1.json", "model_catalog.v1.json"),
    ]

    for example_path, schema_name in mapping:
        example_name = example_path.name
        data = load_json(example_path)
        if has_jsonschema and schema_name in schemas:
            try:
                jsonschema.validate(instance=data, schema=schemas[schema_name])
            except Exception as exc:
                errors.append(f"{example_name} failed {schema_name}: {exc}")
        if schema_name == "shotlist.v1.json":
            errors.extend(basic_shotlist_checks(data, example_path))
            if args.sculta:
                for shot in data.get("shots", []):
                    code = shot.get("blockout", {}).get("sculta_code")
                    if code:
                        err = run_sculta(args.sculta, f"{example_name}:{shot['shot_id']}", code)
                        if err:
                            errors.append(err)

    if errors:
        for err in errors:
            print(f"FAIL: {err}", file=sys.stderr)
        return 1

    sculta_note = f" + sculta ({args.sculta})" if args.sculta else " (sculta skipped)"
    mode_note = "jsonschema" if has_jsonschema else "basic"
    print(f"OK: validated {len(mapping)} fixtures ({mode_note}){sculta_note}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
