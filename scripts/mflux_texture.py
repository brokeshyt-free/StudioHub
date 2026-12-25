#!/usr/bin/env python3
"""Picture helper for video-worker (runs inside venvs/mflux). Written for mflux 0.25.

Paints each shot's keyframe with FLUX.1 through mflux:
  - the depth image goes to mflux's depth tool (FLUX.1 Depth);
  - the outline image goes to mflux's outline tool (FLUX.1 + Canny ControlNet), but only when
    `--outline-tool` is given and that tool's two models are already on disk. Otherwise an
    outline shot is painted by the depth tool as well.

Supports:
  - Single-image CLI mode (`--prompt ... --depth ... --output ...`)
  - Single-load batch mode (`--batch-jsonl <file> [--results-json <file>]`): loads the model
    ONCE per `(tool, quantize, lora_path, lora_scale)` across all Stage B shots, clears Metal
    cache between frames, unloads cleanly before switching configs, and exits at the end of
    Stage B so 0 GB remains before Stage C (video model). One failed picture does not stop
    the others: the results file says, per picture, whether it was made and why not.
  - If mflux's Python interface is not the one this file was written for, each picture is
    made with mflux's own command instead (`mflux-generate-depth` / `mflux-generate-controlnet`).
  - Memory ceiling (`--memory-cap <gb>`, up to 44 GB) via `mx.set_memory_limit`.
  - `--use-qlip` (the "M5 speed add-on" switch) is accepted but changes nothing yet: qlip-mlx
    has no ready-made hook for mflux's FLUX.1 tools and the app has no tested one (see `apply_qlip`).
  - `--versions`: one JSON line with the installed versions (imports nothing heavy).
  - `--import-check`: loads MLX and mflux's two tools without a model; one line says what loaded.
  - Dependency-free `--self-test`.
"""

from __future__ import annotations

import argparse
import gc
import json
import os
import pathlib
import platform
import shutil
import subprocess
import sys
import tempfile
import time

MAX_MEMORY_CAP_GB = 44.0
DEFAULT_QUANTIZE = 8
DEFAULT_SEED = 42
DEFAULT_PROMPT = "a clean, evenly lit scene"
# mflux's own defaults for these two tools (its command-line tools use the same values).
DEPTH_GUIDANCE = 10.0
OUTLINE_GUIDANCE = 3.5
# The two models mflux's outline tool loads. The first one needs a licence click on Hugging Face,
# so the app never downloads them on its own.
OUTLINE_REPOS = ("black-forest-labs/FLUX.1-dev", "InstantX/FLUX.1-dev-Controlnet-Canny")
# Errors that mean "mflux's Python interface is not the one this file was written for".
API_CHANGED = (ImportError, TypeError, AttributeError)
MAX_ERROR_CHARS = 400
# The self-test switches the progress lines off so it prints one line.
_QUIET = False


def log(message: str) -> None:
    if not _QUIET:
        print(f"[mflux] {message}", file=sys.stderr, flush=True)


def clamp_memory_cap_gb(value: float | int | str | None, default: float = 28.0) -> float:
    try:
        parsed = float(value) if value is not None else default
    except (TypeError, ValueError):
        parsed = default
    return max(4.0, min(MAX_MEMORY_CAP_GB, parsed))


def describe_error(exc: BaseException) -> str:
    """One line, short enough for a log line and the report."""
    text = " ".join(f"{type(exc).__name__}: {exc}".split())
    return text if len(text) <= MAX_ERROR_CHARS else text[: MAX_ERROR_CHARS - 1] + "…"


def file_has_content(path: str | os.PathLike | None) -> bool:
    try:
        return bool(path) and os.path.isfile(path) and os.path.getsize(path) > 0
    except OSError:
        return False


# ---------------------------------------------------------------------------
# Which tool paints a picture
# ---------------------------------------------------------------------------

def hf_hub_cache() -> pathlib.Path:
    if os.environ.get("HF_HUB_CACHE"):
        return pathlib.Path(os.environ["HF_HUB_CACHE"])
    if os.environ.get("HF_HOME"):
        return pathlib.Path(os.environ["HF_HOME"]) / "hub"
    return pathlib.Path.home() / ".cache" / "huggingface" / "hub"


def repo_on_disk(repo_id: str, hub_cache: pathlib.Path | None = None) -> bool:
    """True when a snapshot of the repo with at least one weights file is in the Hugging Face cache."""
    snapshots = (hub_cache or hf_hub_cache()) / ("models--" + repo_id.replace("/", "--")) / "snapshots"
    try:
        if not snapshots.is_dir():
            return False
        return any(True for _ in snapshots.glob("*/**/*.safetensors"))
    except OSError:
        return False


def outline_tool_ready(hub_cache: pathlib.Path | None = None) -> bool:
    """True when both models of mflux's outline tool are already on disk."""
    return all(repo_on_disk(repo, hub_cache) for repo in OUTLINE_REPOS)


def choose_tool(job: dict, outline_enabled: bool) -> str:
    """`outline` for an outline-style shot when the outline tool may be used, else `depth`."""
    if (
        outline_enabled
        and str(job.get("control_pass", "depth")) == "lineart"
        and file_has_content(job.get("outline_image"))
    ):
        return "outline"
    return "depth"


def usable_lora(job: dict) -> tuple[str | None, float]:
    """The style LoRA of a job, when it is a file on disk. Anything else (a web address, a repo
    name, a missing file) is left out, so a picture never waits on a download in the middle of a
    render."""
    path = str(job.get("lora_path") or "").strip()
    try:
        scale = float(job.get("lora_scale", 0.8))
    except (TypeError, ValueError):
        scale = 0.8
    if path and os.path.isfile(os.path.expanduser(path)):
        return os.path.expanduser(path), scale
    return None, scale


def batch_group_key(job: dict, tool: str | None = None) -> tuple[str, int, str, float]:
    """Stable grouping key so shots sharing weights/LoRA render without reloading FLUX."""
    lora_path, lora_scale = usable_lora(job)
    return (
        tool or ("outline" if str(job.get("control_pass", "depth")) == "lineart" else "depth"),
        int(job.get("quantize", DEFAULT_QUANTIZE)),
        lora_path or "",
        round(lora_scale, 3) if lora_path else 0.0,
    )


def job_seed(job: dict) -> int:
    return int(job["seed"]) if job.get("seed") is not None else DEFAULT_SEED


def job_prompt(job: dict) -> str:
    return str(job.get("prompt") or "").strip() or DEFAULT_PROMPT


def outline_strength(job: dict) -> float:
    try:
        value = float(job.get("outline_strength", 0.6))
    except (TypeError, ValueError):
        value = 0.6
    return max(0.1, min(1.0, value))


def missing_input(job: dict, tool: str) -> str | None:
    """Why a job cannot be started, or None."""
    if not job.get("output"):
        return "the job names no output file"
    if tool == "outline":
        if not file_has_content(job.get("outline_image")):
            return f"the outline image is missing ({job.get('outline_image')})"
    elif not file_has_content(job.get("depth_image")):
        return f"the depth image is missing ({job.get('depth_image')})"
    return None


# ---------------------------------------------------------------------------
# Memory
# ---------------------------------------------------------------------------

def apply_memory_cap(cap_gb: float) -> None:
    try:
        import mlx.core as mx  # type: ignore
        mx.set_memory_limit(int(cap_gb * (1024 ** 3)))
        # A small bounded buffer cache: 0 would make Metal re-allocate every step.
        mx.set_cache_limit(512 * 1024 * 1024)
    except Exception:
        pass


def clear_metal_cache() -> None:
    gc.collect()
    try:
        import mlx.core as mx  # type: ignore
        if hasattr(mx, "clear_cache"):
            mx.clear_cache()
        elif hasattr(mx, "metal") and hasattr(mx.metal, "clear_cache"):
            mx.metal.clear_cache()
    except Exception:
        pass


# ---------------------------------------------------------------------------
# Route 1: mflux's Python interface (the model loads once for many pictures)
# ---------------------------------------------------------------------------

class _NoDepthEstimator:
    """Stand-in for mflux's DepthPro model, which turns a photo into a depth image. The app
    always hands mflux a finished depth image, so that model would be loaded and never used."""

    def __init__(self, *args, **kwargs) -> None:
        pass

    def create_depth_map(self, *args, **kwargs):
        raise RuntimeError("No depth image was given, and the depth estimator is not loaded.")


def skip_unused_depth_estimator() -> bool:
    """mflux's depth tool always loads Apple's DepthPro model when it starts (a 1.9 GB download
    on first use, then about 2 GB of memory). We never need it: swap it for an empty stand-in.
    Returns False when mflux has moved it, in which case mflux simply loads it as usual."""
    try:
        import mflux.models.flux.flux_initializer as initializer  # type: ignore
        if not hasattr(initializer, "DepthPro"):
            return False
        initializer.DepthPro = _NoDepthEstimator
        return True
    except Exception:
        return False


def apply_qlip(model) -> bool:
    """The "M5 speed add-on" switch. qlip-mlx (github.com/TheStageAI/qlip-mlx, not on PyPI) ships
    building blocks for M5 chips (`sage_attention`, `w8a8_linear`, `w4a8_linear`) and example
    scripts for other picture models. It has no ready-made hook for mflux's FLUX.1 tools, and
    this app has not written and tested one. So nothing is changed here and the log never
    claims a speed-up: it stays quiet when the add-on is not installed (the normal state) and
    says plainly that it is not used when it is. Returns True only when the model was changed,
    which today is never."""
    try:
        import qlip_mlx  # type: ignore  # noqa: F401
    except Exception:  # noqa: BLE001 - not installed, or it cannot load on this Mac
        return False
    log("The M5 speed add-on (qlip-mlx) is installed, but this app has no tested hook for it yet; pictures are painted the normal way")
    return False


def take_peak_memory_gb() -> float | None:
    """Most memory MLX held since this was last called, in GB, then starts counting afresh so
    each picture reports its own figure. None when MLX is not there or reports nothing."""
    try:
        import mlx.core as mx  # type: ignore
        peak = mx.get_peak_memory() if hasattr(mx, "get_peak_memory") else mx.metal.get_peak_memory()
        if hasattr(mx, "reset_peak_memory"):
            mx.reset_peak_memory()
        elif hasattr(mx, "metal") and hasattr(mx.metal, "reset_peak_memory"):
            mx.metal.reset_peak_memory()
        gb = float(peak) / (1024 ** 3)
        return round(gb, 2) if gb >= 0.05 else None
    except Exception:  # noqa: BLE001 - a missing figure must never stop a picture
        return None


def depth_tool_class():
    """mflux's depth tool (takes a finished depth image)."""
    from mflux.models.flux.variants.depth.flux_depth import Flux1Depth  # type: ignore
    return Flux1Depth


def outline_tool_classes():
    """mflux's outline tool and the model description it starts from."""
    from mflux.models.common.config import ModelConfig  # type: ignore
    from mflux.models.flux.variants.controlnet.flux_controlnet import Flux1Controlnet  # type: ignore
    return ModelConfig, Flux1Controlnet


def load_tool(tool: str, quantize: int, lora_path: str | None, lora_scale: float, use_qlip: bool):
    """Loads one mflux tool. With an explicit bit level mflux reads its pre-packed weights
    (`mflux-community/flux-1-dev-depth-mflux-q8` for the depth tool at 8-bit)."""
    kwargs: dict = {"quantize": quantize}
    if lora_path:
        # Merging a LoRA into the weights needs the full-size originals (a separate, licence-gated
        # download). Kept as a runtime layer it works with the pre-packed weights already on disk.
        kwargs.update(lora_paths=[lora_path], lora_scales=[lora_scale], bake_lora=False)
    if tool == "outline":
        ModelConfig, Flux1Controlnet = outline_tool_classes()
        model = Flux1Controlnet(model_config=ModelConfig.dev_controlnet_canny(), **kwargs)
    else:
        Flux1Depth = depth_tool_class()
        if skip_unused_depth_estimator():
            log("Skipping mflux's own depth estimator (the app supplies the depth image)")
        else:
            log("Note: mflux's own depth estimator could not be skipped; mflux loads it too (a 1.9 GB download on first use)")
        model = Flux1Depth(**kwargs)
    if use_qlip:
        apply_qlip(model)
    return model


def paint_with_api(model, tool: str, job: dict) -> None:
    common = {
        "seed": job_seed(job),
        "prompt": job_prompt(job),
        "num_inference_steps": int(job.get("steps", 20)),
        "height": int(job.get("height", 512)),
        "width": int(job.get("width", 704)),
    }
    if tool == "outline":
        image = model.generate_image(
            controlnet_image_path=str(job["outline_image"]),
            guidance=OUTLINE_GUIDANCE,
            controlnet_strength=outline_strength(job),
            **common,
        )
    else:
        image = model.generate_image(
            depth_image_path=str(job["depth_image"]),
            guidance=DEPTH_GUIDANCE,
            **common,
        )
    out_path = pathlib.Path(job["output"])
    out_path.parent.mkdir(parents=True, exist_ok=True)
    image.save(path=str(out_path), overwrite=True)


# ---------------------------------------------------------------------------
# Route 2: mflux's own commands (one picture per run; the model loads every time)
# ---------------------------------------------------------------------------

def cli_tool_name(tool: str) -> str:
    return "mflux-generate-controlnet" if tool == "outline" else "mflux-generate-depth"


def locate_cli(tool: str) -> str | None:
    name = cli_tool_name(tool)
    sibling = pathlib.Path(sys.executable).parent / name
    if sibling.is_file():
        return str(sibling)
    return shutil.which(name)


def cli_arguments(tool: str, job: dict, output: str) -> list[str]:
    """Arguments for `mflux-generate-depth` / `mflux-generate-controlnet` (mflux 0.25)."""
    args = [
        "--prompt", job_prompt(job),
        "--width", str(int(job.get("width", 704))),
        "--height", str(int(job.get("height", 512))),
        "--steps", str(int(job.get("steps", 20))),
        "--seed", str(job_seed(job)),
        "--quantize", str(int(job.get("quantize", DEFAULT_QUANTIZE))),
    ]
    if tool == "outline":
        args += [
            "--model", "dev",
            "--controlnet-image-path", str(job["outline_image"]),
            "--controlnet-strength", f"{outline_strength(job):.2f}",
            "--guidance", f"{OUTLINE_GUIDANCE:g}",
        ]
    else:
        args += [
            "--depth-image-path", str(job["depth_image"]),
            "--guidance", f"{DEPTH_GUIDANCE:g}",
        ]
    lora_path, lora_scale = usable_lora(job)
    if lora_path:
        args += ["--lora", lora_path, f"{lora_scale:.2f}", "--no-bake-lora"]
    args += ["--output", output]
    return args


def run_and_tee(cmd: list[str], tail_chars: int = 2000) -> tuple[int, str]:
    """Runs a command, passes its stderr on as it comes and returns (exit code, last part of stderr)."""
    proc = subprocess.Popen(cmd, env=os.environ.copy(), stderr=subprocess.PIPE)
    tail = b""
    assert proc.stderr is not None
    while True:
        chunk = proc.stderr.read1(4096) if hasattr(proc.stderr, "read1") else proc.stderr.read(4096)
        if not chunk:
            break
        try:
            sys.stderr.buffer.write(chunk)
            sys.stderr.buffer.flush()
        except Exception:
            pass
        tail = (tail + chunk)[-tail_chars:]
    return proc.wait(), tail.decode("utf-8", "replace")


def depth_estimator_file() -> pathlib.Path:
    """Where mflux keeps Apple's DepthPro model once it has downloaded it."""
    if os.environ.get("MFLUX_CACHE_DIR"):
        base = pathlib.Path(os.environ["MFLUX_CACHE_DIR"])
    elif sys.platform == "darwin":
        base = pathlib.Path.home() / "Library" / "Caches" / "mflux"
    else:
        base = pathlib.Path(os.environ.get("XDG_CACHE_HOME") or (pathlib.Path.home() / ".cache")) / "mflux"
    return base / "depth_pro" / "depth_pro.pt"


def paint_with_cli(tool: str, job: dict, runner=run_and_tee) -> None:
    cli = locate_cli(tool)
    if not cli:
        raise FileNotFoundError(f"{cli_tool_name(tool)} was not found next to {sys.executable}")
    out_path = pathlib.Path(job["output"])
    out_path.parent.mkdir(parents=True, exist_ok=True)
    # mflux keeps an existing file and writes next to it, so an old picture has to go first.
    if out_path.exists():
        out_path.unlink()
    # mflux treats "{" and "}" in the output name as a template, so such a path gets a detour.
    detour = None
    target = str(out_path)
    if "{" in target or "}" in target:
        detour = tempfile.mkdtemp(prefix="mflux-out-")
        target = os.path.join(detour, "picture.png")
    if tool == "depth" and not depth_estimator_file().is_file():
        log("First use of mflux's depth command: it downloads Apple's DepthPro model (1.9 GB) before it paints. This can take a few minutes and shows no progress.")
    try:
        code, tail = runner([cli] + cli_arguments(tool, job, target))
        if code != 0:
            last = " | ".join(line.strip() for line in tail.splitlines() if line.strip())[-300:]
            raise RuntimeError(f"{cli_tool_name(tool)} stopped with exit code {code}" + (f": {last}" if last else ""))
        if detour and file_has_content(target):
            shutil.move(target, str(out_path))
    finally:
        if detour:
            shutil.rmtree(detour, ignore_errors=True)


# ---------------------------------------------------------------------------
# Batch
# ---------------------------------------------------------------------------

def write_results(path: str | None, results: list[dict]) -> None:
    if not path:
        return
    target = pathlib.Path(path)
    target.parent.mkdir(parents=True, exist_ok=True)
    tmp = target.with_name(target.name + ".tmp")
    tmp.write_text(json.dumps(results, indent=2), encoding="utf-8")
    os.replace(tmp, target)


def run_batch_jobs(
    jobs: list[dict],
    use_qlip: bool,
    cap_gb: float,
    outline_enabled: bool = False,
    results_path: str | None = None,
    loader=None,
    painter=None,
    cli_painter=None,
) -> int:
    """Paints every job and returns 0 when all pictures were made, 1 otherwise. The results
    file is rewritten after every picture, so it is complete up to the last finished one even
    if this process is stopped. `loader`, `painter` and `cli_painter` exist for the self-test."""
    if not jobs:
        write_results(results_path, [])
        return 0
    loader = loader or load_tool
    painter = painter or paint_with_api
    cli_painter = cli_painter or paint_with_cli
    apply_memory_cap(cap_gb)

    outline_ok = outline_enabled and outline_tool_ready()
    if outline_enabled and not outline_ok:
        log("The outline tool's models are not on disk; outline shots are painted by the depth tool")
    planned = [(index, job, choose_tool(job, outline_ok)) for index, job in enumerate(jobs)]
    for _, job, _ in planned:
        asked = str(job.get("lora_path") or "").strip()
        if asked and usable_lora(job)[0] is None:
            log(f"Style LoRA is not a file on disk, painting without it: {asked}")
    results: list[dict | None] = [None] * len(jobs)

    current_key = None
    model = None
    load_error: str | None = None
    use_cli = False
    done = 0

    def unload() -> None:
        nonlocal model
        if model is not None:
            model = None
            clear_metal_cache()

    def process(items: list[tuple[int, dict, str]]) -> list[tuple[int, dict, str]]:
        """Paints the given jobs. Returns the outline jobs whose model could not be loaded at
        all, so the caller can hand them to the depth tool."""
        nonlocal current_key, model, load_error, use_cli, done
        hand_over: list[tuple[int, dict, str]] = []
        # Sort jobs by tool/bits/LoRA group so each FLUX configuration loads at most once.
        ordered = sorted(items, key=lambda item: (batch_group_key(item[1], item[2]), item[0]))
        for index, job, tool in ordered:
            key = batch_group_key(job, tool)
            if key != current_key:
                unload()
                current_key = key
                load_error = None
                use_cli = False
                _, quantize, lora_path, lora_scale = key
                log(f"Loading FLUX.1 ({tool} tool, {quantize}-bit, cap={cap_gb:.0f}GB)")
                started_load = time.time()
                try:
                    model = loader(tool, quantize, lora_path or None, lora_scale, use_qlip)
                    log(f"Model ready in {time.time() - started_load:.0f}s")
                except API_CHANGED as exc:
                    use_cli = True
                    log(f"mflux's Python interface is not the expected one ({describe_error(exc)}); using its own command for each picture")
                except Exception as exc:  # noqa: BLE001 - every load failure is reported per picture
                    load_error = f"the model could not be loaded ({describe_error(exc)})"
                    if tool == "outline":
                        log(f"The outline tool cannot be used: {load_error}. The depth tool paints these shots instead")
                    else:
                        log(f"ERROR: {load_error}")
                clear_metal_cache()

            if load_error is not None and tool == "outline":
                hand_over.append((index, job, "depth"))
                continue

            started = time.time()
            via = "cli" if use_cli else "api"
            error = load_error or missing_input(job, tool)
            if error is None and not use_cli:
                try:
                    painter(model, tool, job)
                except API_CHANGED as exc:
                    # The model is loaded but cannot be called the way this file expects.
                    log(f"mflux's Python interface is not the expected one ({describe_error(exc)}); using its own command for each picture")
                    use_cli = True
                    via = "cli"
                    unload()
                except Exception as exc:  # noqa: BLE001 - one failed picture must not stop the rest
                    error = describe_error(exc)
            if error is None and use_cli:
                try:
                    cli_painter(tool, job)
                except Exception as exc:  # noqa: BLE001
                    error = describe_error(exc)
            if error is None and not file_has_content(job.get("output")):
                error = "mflux finished without writing the picture"

            done += 1
            seconds = round(time.time() - started, 1)
            output = str(job.get("output") or "")
            # Only the in-process route can be measured; mflux's own command runs elsewhere.
            peak_gb = take_peak_memory_gb() if via == "api" else None
            results[index] = {
                "output": output,
                "ok": error is None,
                "tool": tool,
                "via": via,
                "error": error,
                "seconds": seconds,
                "peak_memory_gb": peak_gb,
            }
            name = "/".join(pathlib.PurePath(output).parts[-2:]) if output else f"job {index + 1}"
            if error is None:
                memory = f", peak memory {peak_gb:.1f} GB" if peak_gb is not None else ""
                log(f"Picture {done}/{len(jobs)} made in {seconds:.0f}s ({tool} tool{memory}): {name}")
            else:
                log(f"Picture {done}/{len(jobs)} FAILED ({tool} tool): {name}: {error}")
            write_results(results_path, [r for r in results if r is not None])
            clear_metal_cache()
        return hand_over

    # Outline shots first: if the outline tool cannot be loaded, those shots join the depth
    # tool's list before it starts, so the depth model still loads only once.
    handed_over = process([item for item in planned if item[2] == "outline"])
    process([item for item in planned if item[2] != "outline"] + handed_over)

    unload()
    final = [r for r in results if r is not None]
    write_results(results_path, final)
    return 0 if all(r["ok"] for r in final) else 1


# ---------------------------------------------------------------------------
# Versions
# ---------------------------------------------------------------------------

def collect_versions() -> dict:
    info = {"python": platform.python_version(), "platform": platform.platform()}
    try:
        from importlib import metadata
    except ImportError:  # pragma: no cover - Python < 3.8
        metadata = None  # type: ignore
    for name in ("mflux", "mlx", "torch", "huggingface-hub"):
        try:
            info[name] = metadata.version(name) if metadata else "unknown"
        except Exception:
            info[name] = "not installed"
    return info


def import_check() -> int:
    """Loads what a real picture run loads, without any model: MLX (with one tiny sum, which on
    a Mac runs on the graphics chip) and mflux's depth and outline tools. Prints one line
    saying what loaded. The build checks use it to see that the installed library set really
    starts on the machine at hand."""
    loaded: list[str] = []
    try:
        import mlx.core as mx  # type: ignore

        total = mx.sum(mx.ones((8, 8)) @ mx.ones((8, 8)))
        mx.eval(total)
        loaded.append(f"mlx {getattr(mx, '__version__', '?')} on {mx.default_device()} (8x8 sum = {int(total.item())})")
        depth_tool_class()
        loaded.append("mflux depth tool")
        outline_tool_classes()
        loaded.append("mflux outline tool")
        loaded.append("its depth estimator can be skipped" if skip_unused_depth_estimator() else "its depth estimator cannot be skipped (mflux moved it)")
    except Exception as exc:  # noqa: BLE001 - the one line below is the whole answer
        print(f"FAILED: {describe_error(exc)} (loaded before that: {', '.join(loaded) or 'nothing'})")
        return 1
    print("OK: " + "; ".join(loaded))
    return 0


# ---------------------------------------------------------------------------
# Self-test (no mflux, no MLX, no network)
# ---------------------------------------------------------------------------

def self_test() -> int:
    global _QUIET
    _QUIET = True
    try:
        return _self_test_body()
    finally:
        _QUIET = False


def _self_test_body() -> int:
    assert clamp_memory_cap_gb(30) == 30.0
    assert clamp_memory_cap_gb(99) == 44.0
    assert clamp_memory_cap_gb(1) == 4.0
    assert clamp_memory_cap_gb("abc") == 28.0

    # The M5 add-on switch never claims a speed-up. It changes nothing whether qlip-mlx is
    # missing or installed (the real package has no hook for mflux's FLUX.1 tools).
    import types
    had_qlip = sys.modules.get("qlip_mlx")
    try:
        sys.modules["qlip_mlx"] = types.ModuleType("qlip_mlx")
        assert apply_qlip(object()) is False
        sys.modules["qlip_mlx"] = None  # type: ignore[assignment]  # makes "import qlip_mlx" fail
        assert apply_qlip(object()) is False
    finally:
        if had_qlip is not None:
            sys.modules["qlip_mlx"] = had_qlip
        else:
            sys.modules.pop("qlip_mlx", None)
    peak = take_peak_memory_gb()
    assert peak is None or peak >= 0.05, peak

    with tempfile.TemporaryDirectory() as tmp_name:
        tmp = pathlib.Path(tmp_name)
        depth = tmp / "depth.png"
        outline = tmp / "lineart.png"
        depth.write_bytes(b"depth")
        outline.write_bytes(b"outline")

        def job(name: str, **extra) -> dict:
            base = {
                "control_pass": "depth",
                "depth_image": str(depth),
                "outline_image": str(outline),
                "prompt": "wet asphalt at dusk",
                "quantize": 8,
                "width": 704,
                "height": 512,
                "steps": 20,
                "outline_strength": 0.7,
                "output": str(tmp / "out" / name / "keyframe_0001.png"),
            }
            base.update(extra)
            return base

        # 1. Which tool paints a picture.
        assert choose_tool(job("a"), outline_enabled=True) == "depth"
        assert choose_tool(job("a", control_pass="lineart"), outline_enabled=True) == "outline"
        assert choose_tool(job("a", control_pass="lineart"), outline_enabled=False) == "depth"
        assert choose_tool(job("a", control_pass="lineart", outline_image=str(tmp / "nope.png")), outline_enabled=True) == "depth"
        no_outline = job("a", control_pass="lineart")
        del no_outline["outline_image"]
        assert choose_tool(no_outline, outline_enabled=True) == "depth"

        # 2. The outline tool counts as ready only when both of its models are on disk.
        hub = tmp / "hub"
        assert not outline_tool_ready(hub)
        for repo in OUTLINE_REPOS:
            assert not outline_tool_ready(hub)
            snap = hub / ("models--" + repo.replace("/", "--")) / "snapshots" / "abc123" / "transformer"
            snap.mkdir(parents=True)
            (snap / "0.safetensors").write_bytes(b"w")
        assert outline_tool_ready(hub)
        assert repo_on_disk(OUTLINE_REPOS[0], hub) and not repo_on_disk("someone/else", hub)

        # 3. Grouping: shots sharing weights load the model once.
        assert batch_group_key(job("a")) == batch_group_key(job("b", prompt="other"))
        assert batch_group_key(job("a")) != batch_group_key(job("a", quantize=6))
        assert batch_group_key(job("a"), "depth") != batch_group_key(job("a"), "outline")
        lora = tmp / "style.safetensors"
        lora.write_bytes(b"lora")
        assert batch_group_key(job("a", lora_path=str(lora))) != batch_group_key(job("a"))
        # A LoRA that is not a file on disk is left out (no download in the middle of a render).
        assert usable_lora(job("a", lora_path="https://example.com/x.safetensors"))[0] is None
        assert usable_lora(job("a", lora_path=str(tmp / "missing.safetensors")))[0] is None
        assert usable_lora(job("a", lora_path=str(lora), lora_scale=0.5)) == (str(lora), 0.5)
        assert batch_group_key(job("a", lora_path="org/repo")) == batch_group_key(job("a"))

        # 4. Arguments for mflux's own commands.
        d_args = cli_arguments("depth", job("a", seed=7), "/tmp/o.png")
        assert d_args[d_args.index("--depth-image-path") + 1] == str(depth)
        assert d_args[d_args.index("--quantize") + 1] == "8"
        assert d_args[d_args.index("--guidance") + 1] == "10"
        assert d_args[d_args.index("--seed") + 1] == "7"
        assert d_args[d_args.index("--steps") + 1] == "20"
        assert d_args[d_args.index("--width") + 1] == "704" and d_args[d_args.index("--height") + 1] == "512"
        assert d_args[-2:] == ["--output", "/tmp/o.png"]
        assert "--model" not in d_args and "--controlnet-image-path" not in d_args and "--lora" not in d_args
        o_args = cli_arguments("outline", job("a", control_pass="lineart", lora_path=str(lora), lora_scale=0.65), "/tmp/o.png")
        assert o_args[o_args.index("--model") + 1] == "dev"
        assert o_args[o_args.index("--controlnet-image-path") + 1] == str(outline)
        assert o_args[o_args.index("--controlnet-strength") + 1] == "0.70"
        assert o_args[o_args.index("--guidance") + 1] == "3.5"
        assert o_args[o_args.index("--seed") + 1] == str(DEFAULT_SEED)
        i = o_args.index("--lora")
        assert o_args[i:i + 4] == ["--lora", str(lora), "0.65", "--no-bake-lora"]
        assert "--depth-image-path" not in o_args
        assert cli_arguments("depth", job("a", prompt="  "), "x")[1] == DEFAULT_PROMPT
        assert outline_strength({"outline_strength": 5}) == 1.0 and outline_strength({"outline_strength": "x"}) == 0.6
        assert cli_tool_name("depth") == "mflux-generate-depth" and cli_tool_name("outline") == "mflux-generate-controlnet"

        # 5. A batch: the model loads once per group, a failed picture does not stop the rest,
        #    and the results file lists every picture in the order the jobs were given.
        loads: list[tuple] = []
        painted: list[str] = []

        def fake_loader(tool, quantize, lora_path, lora_scale, use_qlip):
            loads.append((tool, quantize, lora_path))
            return {"tool": tool}

        def fake_painter(model, tool, j):
            assert model["tool"] == tool
            if "boom" in j["output"]:
                raise RuntimeError("out of memory\n  while painting")
            out = pathlib.Path(j["output"])
            out.parent.mkdir(parents=True, exist_ok=True)
            out.write_bytes(b"png")
            painted.append(out.parent.name)

        def never_cli(tool, j):
            raise AssertionError("the command route must not be used here")

        jobs = [job("s1"), job("boom"), job("s3", quantize=6), job("s4")]
        results_file = tmp / "results.json"
        code = run_batch_jobs(jobs, use_qlip=False, cap_gb=30, results_path=str(results_file),
                              loader=fake_loader, painter=fake_painter, cli_painter=never_cli)
        results = json.loads(results_file.read_text())
        assert code == 1, code
        assert [r["output"] for r in results] == [j["output"] for j in jobs]
        assert [r["ok"] for r in results] == [True, False, True, True], results
        assert results[1]["error"] == "RuntimeError: out of memory while painting", results[1]
        assert all(r["tool"] == "depth" and r["via"] == "api" for r in results)
        assert sorted(loads) == [("depth", 6, None), ("depth", 8, None)], loads
        assert sorted(painted) == ["s1", "s3", "s4"], painted

        # 6. All pictures made -> exit code 0. Without --outline-tool an outline shot uses the depth tool.
        loads.clear()
        code = run_batch_jobs([job("t1", control_pass="lineart"), job("t2")], use_qlip=False, cap_gb=30,
                              results_path=str(results_file), loader=fake_loader, painter=fake_painter, cli_painter=never_cli)
        results = json.loads(results_file.read_text())
        assert code == 0 and [r["tool"] for r in results] == ["depth", "depth"] and len(loads) == 1, (code, results, loads)

        # 7. With --outline-tool and both models on disk an outline shot uses the outline tool.
        previous_cache = os.environ.get("HF_HUB_CACHE")
        os.environ["HF_HUB_CACHE"] = str(hub)
        try:
            loads.clear()
            code = run_batch_jobs([job("u1", control_pass="lineart"), job("u2")], use_qlip=False, cap_gb=30,
                                  outline_enabled=True, results_path=str(results_file),
                                  loader=fake_loader, painter=fake_painter, cli_painter=never_cli)
            results = json.loads(results_file.read_text())
            assert code == 0 and [r["tool"] for r in results] == ["outline", "depth"], results
            assert sorted(l[0] for l in loads) == ["depth", "outline"], loads

            # 7b. An outline tool that cannot be loaded hands its shots to the depth tool,
            #     which still loads only once.
            loads.clear()

            def outline_broken_loader(tool, quantize, lora_path, lora_scale, use_qlip):
                if tool == "outline":
                    raise OSError("Cannot find an appropriate cached snapshot folder")
                return fake_loader(tool, quantize, lora_path, lora_scale, use_qlip)

            code = run_batch_jobs([job("ub1", control_pass="lineart"), job("ub2"), job("ub3", control_pass="lineart")],
                                  use_qlip=False, cap_gb=30, outline_enabled=True, results_path=str(results_file),
                                  loader=outline_broken_loader, painter=fake_painter, cli_painter=never_cli)
            results = json.loads(results_file.read_text())
            assert code == 0 and [r["tool"] for r in results] == ["depth", "depth", "depth"], results
            assert [r["ok"] for r in results] == [True, True, True] and loads == [("depth", 8, None)], (results, loads)
        finally:
            if previous_cache is None:
                os.environ.pop("HF_HUB_CACHE", None)
            else:
                os.environ["HF_HUB_CACHE"] = previous_cache

        # 8. A model that cannot be loaded fails every picture of its group, with the reason.
        def broken_loader(tool, quantize, lora_path, lora_scale, use_qlip):
            raise FileNotFoundError("Model not found: 'mflux-community/flux-1-dev-depth-mflux-q8'")

        code = run_batch_jobs([job("v1"), job("v2")], use_qlip=False, cap_gb=30, results_path=str(results_file),
                              loader=broken_loader, painter=fake_painter, cli_painter=never_cli)
        results = json.loads(results_file.read_text())
        assert code == 1 and [r["ok"] for r in results] == [False, False]
        assert "could not be loaded" in results[0]["error"] and "Model not found" in results[0]["error"], results[0]

        # 9. A changed Python interface (at load time or at paint time) switches to mflux's own command.
        cli_calls: list[tuple] = []

        def fake_cli(tool, j):
            cli_calls.append((tool, pathlib.Path(j["output"]).parent.name))
            out = pathlib.Path(j["output"])
            out.parent.mkdir(parents=True, exist_ok=True)
            out.write_bytes(b"png")

        def moved_loader(tool, quantize, lora_path, lora_scale, use_qlip):
            raise ImportError("No module named 'mflux.models.flux.variants.depth'")

        code = run_batch_jobs([job("w1"), job("w2")], use_qlip=False, cap_gb=30, results_path=str(results_file),
                              loader=moved_loader, painter=fake_painter, cli_painter=fake_cli)
        results = json.loads(results_file.read_text())
        assert code == 0 and [r["via"] for r in results] == ["cli", "cli"] and len(cli_calls) == 2, (code, results)

        def renamed_painter(model, tool, j):
            raise TypeError("generate_image() got an unexpected keyword argument 'depth_image_path'")

        cli_calls.clear()
        code = run_batch_jobs([job("x1"), job("x2")], use_qlip=False, cap_gb=30, results_path=str(results_file),
                              loader=fake_loader, painter=renamed_painter, cli_painter=fake_cli)
        results = json.loads(results_file.read_text())
        assert code == 0 and [r["via"] for r in results] == ["cli", "cli"] and len(cli_calls) == 2, (code, results)

        # 10. A missing depth image and a tool that writes nothing are both reported, not hidden.
        def silent_painter(model, tool, j):
            return None

        code = run_batch_jobs([job("y1", depth_image=str(tmp / "nope.png")), job("y2")], use_qlip=False, cap_gb=30,
                              results_path=str(results_file), loader=fake_loader, painter=silent_painter, cli_painter=never_cli)
        results = json.loads(results_file.read_text())
        assert code == 1 and "depth image is missing" in results[0]["error"], results
        assert results[1]["error"] == "mflux finished without writing the picture", results[1]

        # 11. The command route: an old picture is removed first, a failure carries the tool's last
        #     words, and a path with braces takes a detour.
        fake_bin = tmp / "bin"
        fake_bin.mkdir()
        previous_path = os.environ.get("PATH", "")
        os.environ["PATH"] = str(fake_bin) + os.pathsep + previous_path
        try:
            if locate_cli("depth") is None:
                (fake_bin / "mflux-generate-depth").write_text("#!/bin/sh\nexit 0\n")
                (fake_bin / "mflux-generate-depth").chmod(0o755)
            seen: list[list[str]] = []

            def ok_runner(cmd):
                seen.append(cmd)
                target = cmd[cmd.index("--output") + 1]
                assert not os.path.exists(target), "an old picture must be removed before mflux runs"
                assert "{" not in target and "}" not in target
                pathlib.Path(target).write_bytes(b"new")
                return 0, ""

            old = job("z1")
            pathlib.Path(old["output"]).parent.mkdir(parents=True, exist_ok=True)
            pathlib.Path(old["output"]).write_bytes(b"old")
            paint_with_cli("depth", old, runner=ok_runner)
            assert pathlib.Path(old["output"]).read_bytes() == b"new"
            braces = job("z2", output=str(tmp / "out" / "{odd}" / "keyframe_0001.png"))
            paint_with_cli("depth", braces, runner=ok_runner)
            assert pathlib.Path(braces["output"]).read_bytes() == b"new"

            def bad_runner(cmd):
                return 3, "Traceback...\nValueError: quantize must be one of 3, 4, 5, 6, 8\n"

            try:
                paint_with_cli("depth", job("z3"), runner=bad_runner)
                raise AssertionError("a failing command must raise")
            except RuntimeError as exc:
                assert "exit code 3" in str(exc) and "quantize must be one of" in str(exc), str(exc)
        finally:
            os.environ["PATH"] = previous_path

        # 12. run_and_tee returns the exit code and the last part of stderr.
        code, tail = run_and_tee([sys.executable, "-c", "import sys; sys.stderr.write('first\\nlast words\\n'); sys.exit(4)"])
        assert code == 4 and tail.strip().endswith("last words"), (code, tail)

        # 13. An empty batch writes an empty results file.
        assert run_batch_jobs([], use_qlip=False, cap_gb=30, results_path=str(results_file)) == 0
        assert json.loads(results_file.read_text()) == []

    # 14. The depth estimator stand-in refuses to invent a depth image.
    try:
        _NoDepthEstimator().create_depth_map("x.png")
        raise AssertionError("the stand-in must not produce a depth map")
    except RuntimeError:
        pass

    # 15. Versions: plain strings, "not installed" for what is missing.
    versions = collect_versions()
    assert versions["python"] == platform.python_version()
    assert all(isinstance(v, str) for v in versions.values()) and "mflux" in versions
    json.dumps(versions)

    assert describe_error(ValueError("a\n  b")) == "ValueError: a b"
    assert len(describe_error(ValueError("x" * 2000))) == MAX_ERROR_CHARS
    print("OK: mflux_texture.py self-test passed (memory cap, tool choice, batch grouping, results file, command fallback).")
    return 0


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--self-test", action="store_true")
    parser.add_argument("--versions", action="store_true", help="Print the installed versions as one JSON line")
    parser.add_argument("--import-check", action="store_true", help="Load MLX and mflux's tools without a model; one line says what loaded")
    parser.add_argument("--batch-jsonl", default=None, help="JSONL file of Stage B texture jobs (single-load batch mode)")
    parser.add_argument("--results-json", default=None, help="Where to write what happened to each picture")
    parser.add_argument("--outline-tool", action="store_true", help="Allow mflux's outline tool for outline shots (its models must be on disk)")
    parser.add_argument("--memory-cap", type=float, default=28.0)
    parser.add_argument("--quantize", type=int, default=DEFAULT_QUANTIZE)
    parser.add_argument("--control-pass", default="depth", choices=["depth", "lineart"])
    parser.add_argument("--prompt", default="")
    parser.add_argument("--depth", default="", help="Depth image")
    parser.add_argument("--outline", default="", help="Outline image (optional)")
    parser.add_argument("--strength", type=float, default=0.6, help="How strongly the outline image steers the picture")
    parser.add_argument("--width", type=int, default=704)
    parser.add_argument("--height", type=int, default=512)
    parser.add_argument("--steps", type=int, default=20)
    parser.add_argument("--seed", type=int, default=None)
    parser.add_argument("--lora-path", default=None)
    parser.add_argument("--lora-scale", type=float, default=0.8)
    parser.add_argument("--output", default="")
    parser.add_argument("--use-qlip", action="store_true")
    args = parser.parse_args()

    if args.self_test:
        return self_test()
    if args.import_check:
        return import_check()
    if args.versions:
        print(json.dumps(collect_versions()))
        return 0

    cap_gb = clamp_memory_cap_gb(args.memory_cap)
    outline_enabled = args.outline_tool or os.environ.get("STUDIO_MFLUX_OUTLINE") == "1"
    if args.batch_jsonl:
        lines = pathlib.Path(args.batch_jsonl).read_text(encoding="utf-8").splitlines()
        jobs = [json.loads(l) for l in lines if l.strip()]
        return run_batch_jobs(jobs, use_qlip=args.use_qlip, cap_gb=cap_gb,
                              outline_enabled=outline_enabled, results_path=args.results_json)

    if not args.prompt or not args.depth or not args.output:
        print("ERROR: --prompt, --depth, and --output are required unless --batch-jsonl, --versions or --self-test is used.", file=sys.stderr)
        return 2

    job = {
        "control_pass": args.control_pass,
        "depth_image": args.depth,
        "prompt": args.prompt,
        "quantize": args.quantize,
        "width": args.width,
        "height": args.height,
        "steps": args.steps,
        "outline_strength": args.strength,
        "seed": args.seed,
        "lora_path": args.lora_path,
        "lora_scale": args.lora_scale,
        "output": args.output,
    }
    if args.outline:
        job["outline_image"] = args.outline
    return run_batch_jobs([job], use_qlip=args.use_qlip, cap_gb=cap_gb,
                          outline_enabled=outline_enabled, results_path=args.results_json)


if __name__ == "__main__":
    raise SystemExit(main())
