#!/usr/bin/env python3
"""Makes one video clip from a picture with LTX-2.3, through the ltx-2-mlx program.

The app's video worker runs this file with the Python of its video environment
(`venvs/video`, installed by "Update Runtime" from `video.lock.txt`). The clip itself is made
by ltx-2-mlx (github.com/dgrauet/ltx-2-mlx, MIT): this file only

  * finds the model files that the Models tab downloaded (it never downloads anything itself),
  * checks they are complete before a long run starts,
  * builds the command `python -m ltx_pipelines_mlx generate --distilled ...`,
  * passes the program's progress through and reports the result in one JSON line.

`generate --distilled` is the program's fastest mode and the one it lists as stable: a
half-size pass, a 2x upscale and a short refine pass, starting from the picture (`--image`).

Commands:
  --versions            what is installed in this environment, as JSON
  --import-check        load MLX and the video program without a model; one line says what loaded
  --check FILE          are the program and the model files there? (FILE: {"model": ..., "text_encoder": ...})
  --job FILE            make the clip described in FILE (JSON, see `run_job`)
  --self-test           checks this file without any model; when ltx-2-mlx is installed here it
                        also checks the built command against the program's real options

What has and has not been run: the command built here is accepted by the real program's
option parser. On Linux, without a graphics chip, this helper has started the real program on
the real model files: it loaded the text encoder and read the prompt, then stopped where the
program asks MLX for the Mac's memory size (Linux gives no answer). The program's own loaders
opened every file its fast mode uses. A full clip has not been made anywhere yet: that needs
an Apple chip and about 30 GB of model files.
"""

from __future__ import annotations

import argparse
import fnmatch
import json
import os
import pathlib
import platform
import re
import shutil
import subprocess
import sys
import tempfile
import threading
import time

RUNNER_MODULE = "ltx_pipelines_mlx"
RUNNER_NAME = "ltx-2-mlx"
DEFAULT_TEXT_ENCODER = "mlx-community/gemma-3-12b-it-4bit"

# Files of an LTX-2.3 pack that `generate --distilled` reads (the same set the Models tab downloads).
PACK_FILES = (
    "connector.safetensors",
    "vae_decoder.safetensors",
    "vae_encoder.safetensors",
    "audio_vae.safetensors",
    "vocoder.safetensors",
    "spatial_upscaler_x2_v1_1.safetensors",
    "spatial_upscaler_x2_v1_1_config.json",
)
# The fast model: the program takes the newest versioned file, else the plain one.
PACK_FAST_MODEL = ("transformer-distilled-*.safetensors", "transformer-distilled.safetensors", "transformer.safetensors")
PACK_CONFIG = ("embedded_config.json", "config.json")
# The text encoder (Gemma 3, read with mlx-lm).
TEXT_ENCODER_FILES = ("config.json",)
TEXT_ENCODER_TOKENIZER = ("tokenizer.json", "tokenizer.model")
TEXT_ENCODER_WEIGHTS = ("model*.safetensors",)

# Room kept free next to the model itself (the picture being decoded, working memory). When the
# model plus this does not fit under the memory limit, the model is read from disk block by
# block (the program's --low-ram), which the program says costs about 5% more time per step.
MODEL_HEADROOM_GB = 10.0
MIN_FRAMES = 9
MAX_ERROR_CHARS = 500
_QUIET = False


def log(message: str) -> None:
    if not _QUIET:
        print(f"[video] {message}", file=sys.stderr, flush=True)


def describe_error(exc: BaseException) -> str:
    text = " ".join(f"{type(exc).__name__}: {exc}".split())
    return text if len(text) <= MAX_ERROR_CHARS else text[: MAX_ERROR_CHARS - 1] + "…"


# ---------------------------------------------------------------------------
# Finding the downloaded files
# ---------------------------------------------------------------------------

def default_hf_home() -> pathlib.Path:
    if os.environ.get("HF_HOME"):
        return pathlib.Path(os.environ["HF_HOME"])
    return pathlib.Path.home() / "Library/Application Support/StudioPipeline/models/hf"


def hub_snapshot_dir(hf_home: pathlib.Path, repo_id: str) -> pathlib.Path | None:
    """The folder of a downloaded Hugging Face repo, or None when it is not on disk.
    Layout: hub/models--<owner>--<name>/snapshots/<commit>, with refs/main naming the commit."""
    repo_dir = hf_home / "hub" / ("models--" + repo_id.strip().replace("/", "--"))
    snapshots = repo_dir / "snapshots"
    if not snapshots.is_dir():
        return None
    ref = repo_dir / "refs" / "main"
    if ref.is_file():
        commit = ref.read_text(encoding="utf-8").strip()
        if commit and (snapshots / commit).is_dir():
            return snapshots / commit
    found = sorted(p for p in snapshots.iterdir() if p.is_dir())
    return found[-1] if len(found) == 1 else None


def resolve_folder(value: str, hf_home: pathlib.Path) -> pathlib.Path | None:
    """`value` is a folder on disk or a Hugging Face repo id that was downloaded."""
    value = (value or "").strip()
    if not value:
        return None
    as_path = pathlib.Path(value).expanduser()
    if as_path.is_dir():
        return as_path
    if value.count("/") == 1 and not value.startswith((".", "/", "~")):
        return hub_snapshot_dir(hf_home, value)
    return None


def _has_file(folder: pathlib.Path, name: str) -> bool:
    path = folder / name
    try:
        return path.is_file() and path.stat().st_size > 0
    except OSError:
        return False


def _first_match(folder: pathlib.Path, patterns) -> pathlib.Path | None:
    try:
        names = sorted(p.name for p in folder.iterdir())
    except OSError:
        return None
    for pattern in patterns:
        hits = [n for n in names if fnmatch.fnmatch(n, pattern) and _has_file(folder, n)]
        if hits:
            return folder / hits[-1]
    return None


def missing_pack_files(folder: pathlib.Path) -> list[str]:
    missing = [name for name in PACK_FILES if not _has_file(folder, name)]
    if _first_match(folder, PACK_FAST_MODEL) is None:
        missing.append("transformer-distilled (the fast model)")
    if not any(_has_file(folder, name) for name in PACK_CONFIG):
        missing.append("config.json")
    return missing


def missing_text_encoder_files(folder: pathlib.Path) -> list[str]:
    missing = [name for name in TEXT_ENCODER_FILES if not _has_file(folder, name)]
    if not any(_has_file(folder, name) for name in TEXT_ENCODER_TOKENIZER):
        missing.append("tokenizer.json")
    if _first_match(folder, TEXT_ENCODER_WEIGHTS) is None:
        missing.append("model weights (model*.safetensors)")
    return missing


def check_models(model: str, text_encoder: str, hf_home: pathlib.Path) -> dict:
    """Where the two sets of files are and what is missing, in plain words."""
    problems: list[str] = []
    model_dir = resolve_folder(model, hf_home)
    if model_dir is None:
        problems.append(f"the video model {model or '(none given)'} is not downloaded")
    else:
        gaps = missing_pack_files(model_dir)
        if gaps:
            problems.append(f"the video model {model} is incomplete (missing: {', '.join(gaps)})")
    encoder_dir = resolve_folder(text_encoder, hf_home)
    if encoder_dir is None:
        problems.append(f"the video model's text encoder {text_encoder or '(none given)'} is not downloaded")
    else:
        gaps = missing_text_encoder_files(encoder_dir)
        if gaps:
            problems.append(f"the text encoder {text_encoder} is incomplete (missing: {', '.join(gaps)})")
    return {
        "ok": not problems,
        "problems": problems,
        "model_dir": str(model_dir) if model_dir else None,
        "text_encoder_dir": str(encoder_dir) if encoder_dir else None,
    }


# ---------------------------------------------------------------------------
# The command
# ---------------------------------------------------------------------------

def frames_on_grid(frames: int) -> int:
    """LTX makes 8k+1 frames (9, 17, ... 97, 121). Anything else is lowered to the grid."""
    frames = max(MIN_FRAMES, int(frames))
    return ((frames - 1) // 8) * 8 + 1


def size_on_grid(value: int) -> int:
    """The two-pass mode works on sizes that are multiples of 64; others are lowered."""
    return max(64, (int(value) // 64) * 64)


def wants_low_ram(job: dict, model_dir: pathlib.Path | None) -> tuple[bool, str]:
    """Whether the model is read from disk block by block, and why."""
    if job.get("low_ram"):
        return True, "\"Stream from SSD to save RAM\" is switched on"
    cap = job.get("memory_cap_gb")
    fast_model = _first_match(model_dir, PACK_FAST_MODEL) if model_dir else None
    if cap and fast_model is not None:
        size_gb = fast_model.stat().st_size / 1e9
        if size_gb + MODEL_HEADROOM_GB > float(cap):
            return True, f"the model is {size_gb:.1f} GB and the memory limit is {float(cap):.0f} GB"
    return False, ""


def build_command(job: dict, model_dir: str, text_encoder_dir: str, low_ram: bool, python: str | None = None) -> list[str]:
    """The ltx-2-mlx command for one clip. Every option here exists in ltx-2-mlx 0.19
    (`generate --help`); the self-test checks them against the installed program."""
    cmd = [
        python or sys.executable, "-m", RUNNER_MODULE, "generate", "--distilled",
        "--model", model_dir,
        "--gemma", text_encoder_dir,
        "--prompt", str(job.get("prompt") or "").strip() or "slow steady camera move",
        "--image", str(job["image"]),
        "--height", str(size_on_grid(job.get("height", 512))),
        "--width", str(size_on_grid(job.get("width", 704))),
        "--frames", str(frames_on_grid(job.get("frames", 97))),
        "--frame-rate", str(int(job.get("fps", 24))),
        "--seed", str(int(job.get("seed", 42))),
        "--output", str(job["output"]),
    ]
    if not job.get("audio", False):
        cmd.append("--no-audio")
    avoid = str(job.get("negative_prompt") or "").strip()
    if job.get("nag") and avoid:
        # The fast mode has no ordinary "avoid" prompt; the program offers this experimental
        # one (--nag), and it only accepts the two options together.
        cmd += ["--nag", "--negative-prompt", avoid]
    if low_ram:
        cmd.append("--low-ram")
    return cmd


def build_environment(job: dict, hf_home: pathlib.Path, base: dict | None = None) -> dict:
    env = dict(os.environ if base is None else base)
    env["HF_HOME"] = str(hf_home)
    # The video program runs `ffmpeg` to read the picture and to write the clip, and looks for
    # it on PATH. The app's own FFmpeg is not on the PATH of an app started from the Finder,
    # so its folder is put first.
    tool = str(job.get("ffmpeg") or "").strip()
    if tool:
        folder = str(pathlib.Path(tool).expanduser().parent)
        others = [part for part in env.get("PATH", "").split(os.pathsep) if part and part != folder]
        env["PATH"] = os.pathsep.join([folder] + others)
    # A render never starts a download: everything must already be on disk.
    env["HF_HUB_OFFLINE"] = "1"
    env["PYTHONUNBUFFERED"] = "1"
    cap = job.get("memory_cap_gb")
    if cap:
        # The program gives its final decode half of all memory by default. Tie that to the
        # app's memory limit instead; a lower budget only makes it decode in more pieces.
        env.setdefault("LTX2_VAE_DECODE_BUDGET_GB", f"{max(4.0, float(cap) / 2.0):.0f}")
    return env


def run_and_tee(cmd: list[str], env: dict, tail_chars: int = 3000) -> tuple[int, str]:
    """Runs the program, passes everything it prints on to stderr as it comes, and returns
    (exit code, last part of what it printed). The program's peak memory is kept in
    `run_and_tee.peak_memory_gb` (None when the system gives no figure)."""
    run_and_tee.peak_memory_gb = None
    proc = subprocess.Popen(cmd, env=env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    watch = MemoryWatch(proc.pid).start()
    tail = b""
    assert proc.stdout is not None
    while True:
        chunk = proc.stdout.read1(4096) if hasattr(proc.stdout, "read1") else proc.stdout.read(4096)
        if not chunk:
            break
        try:
            sys.stderr.buffer.write(chunk)
            sys.stderr.buffer.flush()
        except Exception:  # noqa: BLE001 - a closed log must not stop the clip
            pass
        tail = (tail + chunk)[-tail_chars:]
    code = proc.wait()
    run_and_tee.peak_memory_gb = watch.stop()
    return code, tail.decode("utf-8", "replace")


run_and_tee.peak_memory_gb = None


_ERROR_LINE = re.compile(r"^(?:[\w.]*(?:Error|Exception|Interrupt)\b|\[metal|libc\+\+abi|Fatal|fatal|Killed|zsh: killed)")


def _macos_footprint_bytes(pid: int) -> int | None:
    """Memory footprint of a running program on macOS: the figure Activity Monitor shows. It
    includes the graphics chip's share, which the usual "resident memory" figure leaves out,
    and that share is where an MLX model lives."""
    try:
        import ctypes

        libproc = ctypes.CDLL("/usr/lib/libproc.dylib")
        # rusage_info_v0: a 16-byte id, then 64-bit counters. The footprint is the eighth
        # counter (user time, system time, two wake-up counts, page-ins, wired, resident,
        # footprint). The buffer is larger than the record and starts out as zeros.
        record = (ctypes.c_uint64 * 40)()
        if libproc.proc_pid_rusage(ctypes.c_int(pid), ctypes.c_int(0), ctypes.byref(record)) != 0:
            return None
        footprint = int(record[9])
        return footprint if footprint > 0 else None
    except Exception:  # noqa: BLE001 - a missing figure must not fail a clip
        return None


class MemoryWatch:
    """Keeps the highest memory use of a running program. On macOS it asks the system for the
    program's footprint twice a second. On Linux the system reports the peak itself once the
    program has ended. Anywhere else there is no figure, and none is made up."""

    def __init__(self, pid: int, interval: float = 0.5):
        self.pid = pid
        self.interval = interval
        self.peak_bytes = 0
        self._stop = threading.Event()
        self._thread: threading.Thread | None = None

    def start(self) -> "MemoryWatch":
        if sys.platform == "darwin":
            self._thread = threading.Thread(target=self._poll, daemon=True)
            self._thread.start()
        return self

    def _poll(self) -> None:
        while not self._stop.is_set():
            now = _macos_footprint_bytes(self.pid)
            if now and now > self.peak_bytes:
                self.peak_bytes = now
            self._stop.wait(self.interval)

    def stop(self) -> float | None:
        """Call after the program has ended. Returns the peak in GB, or None."""
        self._stop.set()
        if self._thread is not None:
            self._thread.join(timeout=2.0)
        if sys.platform.startswith("linux"):
            try:
                import resource

                # Kilobytes on Linux; the highest of this helper's ended child programs.
                self.peak_bytes = max(self.peak_bytes, int(resource.getrusage(resource.RUSAGE_CHILDREN).ru_maxrss) * 1024)
            except Exception:  # noqa: BLE001
                pass
        return round(self.peak_bytes / 1e9, 1) if self.peak_bytes > 0 else None


def last_lines(text: str, limit: int = MAX_ERROR_CHARS) -> str:
    """The end of the program's output on one line: from its last error line when it has
    one ("RuntimeError: ...", "[metal::malloc] ...", "libc++abi: ..."), else its last two
    lines. Progress-bar repaints and traceback frames are left out."""
    lines = []
    for raw in text.replace("\r", "\n").splitlines():
        line = raw.strip()
        if line and not line.startswith(("Traceback", "File \"", "^")):
            lines.append(line)
    start = None
    for index in range(len(lines) - 1, max(-1, len(lines) - 13), -1):
        if _ERROR_LINE.match(lines[index]):
            start = index
            break
    picked = lines[start:start + 3] if start is not None else lines[-2:]
    joined = " | ".join(picked)
    return joined[-limit:]


def stop_reason(code: int, tail: str) -> str:
    """One plain line for a program that did not end normally."""
    if code < 0:
        signal_number = -code
        why = {
            9: "the system ended it, which usually means the Mac ran out of memory",
            6: "it aborted",
            15: "it was asked to stop",
            11: "it crashed",
        }.get(signal_number)
        base = f"{RUNNER_NAME} was stopped by signal {signal_number}" + (f" ({why})" if why else "")
    else:
        base = f"{RUNNER_NAME} stopped with exit code {code}"
    reason = last_lines(tail)
    return base + (f": {reason}" if reason else "")


def run_job(job: dict, runner=run_and_tee) -> dict:
    """Makes one clip. `job` keys:
      model, text_encoder   folder or downloaded Hugging Face repo id
      prompt, image, output what moves, the first frame (a picture), where the .mp4 goes
      width, height, frames, fps, seed
      audio                 let the model make sound too (default: no)
      nag, negative_prompt  experimental: steer away from `negative_prompt` (both needed)
      low_ram               read the model from disk block by block
      memory_cap_gb         the app's memory limit
      hf_home               where the downloaded models are
      ffmpeg                path of the app's FFmpeg (the video program needs `ffmpeg` on PATH)
      result                file to write the result to (then nothing is printed on stdout)
    Returns {"ok", "error", "seconds", "low_ram", "peak_memory_gb", "command"}. `runner` exists
    for the self-test."""
    started = time.time()
    result: dict = {"ok": False, "error": None, "seconds": 0.0, "low_ram": False, "peak_memory_gb": None, "command": None}

    def fail(message: str) -> dict:
        result["error"] = message
        result["seconds"] = round(time.time() - started, 1)
        log(f"ERROR: {message}")
        return result

    hf_home = pathlib.Path(job.get("hf_home") or default_hf_home())
    for key in ("image", "output"):
        if not str(job.get(key) or "").strip():
            return fail(f"the job names no {key}")
    image = pathlib.Path(str(job["image"]))
    if not _has_file(image.parent, image.name):
        return fail(f"the picture to start from does not exist: {image}")

    found = check_models(str(job.get("model") or ""), str(job.get("text_encoder") or DEFAULT_TEXT_ENCODER), hf_home)
    if not found["ok"]:
        return fail("; ".join(found["problems"]) + ". Download it in Models > Video.")

    model_dir = pathlib.Path(found["model_dir"])
    low_ram, why = wants_low_ram(job, model_dir)
    result["low_ram"] = low_ram
    cmd = build_command(job, found["model_dir"], found["text_encoder_dir"], low_ram)
    result["command"] = cmd

    output = pathlib.Path(str(job["output"]))
    output.parent.mkdir(parents=True, exist_ok=True)
    if output.exists():
        output.unlink()

    width, height = size_on_grid(job.get("width", 704)), size_on_grid(job.get("height", 512))
    frames = frames_on_grid(job.get("frames", 97))
    asked = (int(job.get("width", 704)), int(job.get("height", 512)), int(job.get("frames", 97)))
    if (width, height, frames) != asked:
        log(f"Note: {asked[0]}x{asked[1]}, {asked[2]} frames is not a size LTX makes; using {width}x{height}, {frames} frames")
    fast_model = _first_match(model_dir, PACK_FAST_MODEL)
    log(f"Making a {frames}-frame clip at {width}x{height} with {RUNNER_NAME} ({fast_model.name if fast_model else 'model'})")
    if low_ram:
        log(f"Reading the model from disk block by block (--low-ram): {why}")

    env = build_environment(job, hf_home)
    if shutil.which("ffmpeg", path=env.get("PATH", "")) is None:
        # Said before anything is loaded: the program would only notice after minutes of work.
        return fail(
            "FFmpeg was not found, and the video program needs it to read the picture and write the clip. "
            "Open Studio Hub, go to Apps and click Install FFmpeg."
        )
    try:
        code, tail = runner(cmd, env)
    except FileNotFoundError as exc:
        return fail(f"the video program could not be started ({describe_error(exc)})")
    except Exception as exc:  # noqa: BLE001 - every failure becomes one plain line
        return fail(f"the video program stopped ({describe_error(exc)})")

    if runner is run_and_tee:
        result["peak_memory_gb"] = run_and_tee.peak_memory_gb
    memory_note = f", peak memory {result['peak_memory_gb']:.1f} GB" if result["peak_memory_gb"] else ""
    if code != 0:
        return fail(stop_reason(code, tail) + (f" (after {time.time() - started:.0f}s{memory_note})"))
    if not _has_file(output.parent, output.name):
        return fail(f"{RUNNER_NAME} finished without writing the clip")

    result["ok"] = True
    result["seconds"] = round(time.time() - started, 1)
    log(f"Clip made in {result['seconds']:.0f}s ({frames} frames{memory_note}): {'/'.join(output.parts[-2:])}")
    return result


# ---------------------------------------------------------------------------
# Versions and checks
# ---------------------------------------------------------------------------

def collect_versions() -> dict:
    info = {"python": platform.python_version(), "platform": platform.platform()}
    try:
        from importlib import metadata
    except ImportError:  # pragma: no cover
        metadata = None  # type: ignore
    for name in ("ltx-pipelines-mlx", "ltx-core-mlx", "mlx", "mlx-lm", "numpy", "transformers", "huggingface-hub"):
        try:
            info[name] = metadata.version(name) if metadata else "unknown"
        except Exception:  # noqa: BLE001
            info[name] = "not installed"
    return info


def real_parser():
    """The option parser of the installed ltx-2-mlx, or None when it is not installed here
    (or cannot load, as on a machine without MLX)."""
    try:
        import importlib

        cli = importlib.import_module(f"{RUNNER_MODULE}.cli")
        return cli._build_parser()
    except Exception:  # noqa: BLE001
        return None


def import_check() -> int:
    """Loads what a real clip run loads, without any model: MLX (with one tiny sum, which on a
    Mac runs on the graphics chip), the program's command line and its fast two-pass mode.
    It also asks MLX for the machine's memory size, because the program does so right after
    it has read the prompt: a Mac answers, Linux does not (a real run there stops at that
    line), so a missing answer fails this check on a Mac and is only noted elsewhere.
    Prints one line saying what loaded. The build checks use it to see that the installed
    library set really starts on the machine at hand."""
    loaded: list[str] = []
    try:
        import importlib

        import mlx.core as mx  # type: ignore

        total = mx.sum(mx.ones((8, 8)) @ mx.ones((8, 8)))
        mx.eval(total)
        loaded.append(f"mlx {getattr(mx, '__version__', '?')} on {mx.default_device()} (8x8 sum = {int(total.item())})")
        memory = mx.device_info().get("memory_size")
        if memory:
            loaded.append(f"memory size reported ({float(memory) / 1e9:.1f} GB)")
        elif sys.platform == "darwin":
            raise RuntimeError(f"MLX did not report this Mac's memory size, which {RUNNER_NAME} asks for")
        else:
            loaded.append(f"memory size not reported (expected off a Mac; {RUNNER_NAME} cannot finish a clip here)")
        importlib.import_module(f"{RUNNER_MODULE}.cli")
        loaded.append(f"{RUNNER_NAME} command line")
        importlib.import_module(f"{RUNNER_MODULE}.distilled")
        loaded.append("fast two-pass mode")
    except Exception as exc:  # noqa: BLE001 - the one line below is the whole answer
        print(f"FAILED: {type(exc).__name__}: {exc} (loaded before that: {', '.join(loaded) or 'nothing'})")
        return 1
    print("OK: " + "; ".join(loaded))
    return 0


# ---------------------------------------------------------------------------
# Self-test (no model, no MLX, no network)
# ---------------------------------------------------------------------------

def self_test() -> int:
    global _QUIET
    _QUIET = True
    try:
        return _self_test_body()
    finally:
        _QUIET = False


def _self_test_body() -> int:
    assert [frames_on_grid(n) for n in (1, 9, 49, 50, 87, 97, 121, 122)] == [9, 9, 49, 49, 81, 97, 121, 121]
    assert [size_on_grid(n) for n in (704, 512, 720, 500, 10)] == [704, 512, 704, 448, 64]

    with tempfile.TemporaryDirectory() as tmp_name:
        tmp = pathlib.Path(tmp_name)
        hf_home = tmp / "hf"

        def make_repo(repo_id: str, names, commit: str = "abc123", size: int = 8) -> pathlib.Path:
            repo = hf_home / "hub" / ("models--" + repo_id.replace("/", "--"))
            snap = repo / "snapshots" / commit
            snap.mkdir(parents=True, exist_ok=True)
            (repo / "refs").mkdir(exist_ok=True)
            (repo / "refs" / "main").write_text(commit)
            for name in names:
                (snap / name).write_bytes(b"x" * size)
            return snap

        pack_names = list(PACK_FILES) + ["transformer-distilled-1.1.safetensors", "config.json", "embedded_config.json"]
        encoder_names = ["config.json", "tokenizer.json", "model-00001-of-00002.safetensors"]

        # 1. Finding downloaded repos.
        assert hub_snapshot_dir(hf_home, "dgrauet/ltx-2.3-mlx-q4") is None
        pack = make_repo("dgrauet/ltx-2.3-mlx-q4", pack_names)
        encoder = make_repo(DEFAULT_TEXT_ENCODER, encoder_names)
        assert hub_snapshot_dir(hf_home, "dgrauet/ltx-2.3-mlx-q4") == pack
        assert resolve_folder(str(pack), hf_home) == pack, "a folder is used as it is"
        assert resolve_folder("dgrauet/ltx-2.3-mlx-q4", hf_home) == pack
        assert resolve_folder("someone/not-here", hf_home) is None
        assert resolve_folder("", hf_home) is None

        # 2. Complete and incomplete sets, named in plain words.
        ok = check_models("dgrauet/ltx-2.3-mlx-q4", DEFAULT_TEXT_ENCODER, hf_home)
        assert ok["ok"] and ok["model_dir"] == str(pack) and ok["text_encoder_dir"] == str(encoder), ok
        absent = check_models("dgrauet/ltx-2.3-mlx-q8", DEFAULT_TEXT_ENCODER, hf_home)
        assert not absent["ok"] and absent["problems"] == ["the video model dgrauet/ltx-2.3-mlx-q8 is not downloaded"], absent
        (pack / "connector.safetensors").unlink()
        (pack / "transformer-distilled-1.1.safetensors").unlink()
        gaps = check_models("dgrauet/ltx-2.3-mlx-q4", DEFAULT_TEXT_ENCODER, hf_home)
        assert not gaps["ok"] and "connector.safetensors" in gaps["problems"][0] and "the fast model" in gaps["problems"][0], gaps
        (pack / "connector.safetensors").write_bytes(b"x" * 8)
        (pack / "transformer-distilled.safetensors").write_bytes(b"x" * 8)
        assert check_models("dgrauet/ltx-2.3-mlx-q4", DEFAULT_TEXT_ENCODER, hf_home)["ok"], "the plain fast model counts too"
        (pack / "vocoder.safetensors").write_bytes(b"")
        assert "vocoder.safetensors" in check_models("dgrauet/ltx-2.3-mlx-q4", DEFAULT_TEXT_ENCODER, hf_home)["problems"][0], "an empty file is a missing file"
        (pack / "vocoder.safetensors").write_bytes(b"x" * 8)
        (encoder / "tokenizer.json").unlink()
        assert "tokenizer.json" in check_models("dgrauet/ltx-2.3-mlx-q4", DEFAULT_TEXT_ENCODER, hf_home)["problems"][0]
        (encoder / "tokenizer.json").write_bytes(b"x")

        # 3. The command.
        picture = tmp / "key.png"
        picture.write_bytes(b"png")
        job = {
            "model": "dgrauet/ltx-2.3-mlx-q4", "text_encoder": DEFAULT_TEXT_ENCODER, "hf_home": str(hf_home),
            "prompt": "truck sinks slowly into gravel", "image": str(picture), "output": str(tmp / "out" / "clip.mp4"),
            "width": 704, "height": 512, "frames": 97, "fps": 24, "seed": 7,
        }
        cmd = build_command(job, str(pack), str(encoder), low_ram=False, python="python")
        assert cmd == [
            "python", "-m", "ltx_pipelines_mlx", "generate", "--distilled",
            "--model", str(pack), "--gemma", str(encoder),
            "--prompt", "truck sinks slowly into gravel", "--image", str(picture),
            "--height", "512", "--width", "704", "--frames", "97", "--frame-rate", "24", "--seed", "7",
            "--output", str(tmp / "out" / "clip.mp4"), "--no-audio",
        ], cmd
        with_sound = build_command(dict(job, audio=True, frames=100, width=720), str(pack), str(encoder), low_ram=True, python="python")
        assert "--no-audio" not in with_sound and with_sound[-1] == "--low-ram"
        assert with_sound[with_sound.index("--frames") + 1] == "97" and with_sound[with_sound.index("--width") + 1] == "704"
        assert build_command(dict(job, prompt="  "), str(pack), str(encoder), False, "python")[10] == "slow steady camera move"
        avoiding = build_command(dict(job, nag=True, negative_prompt=" blurry, text "), str(pack), str(encoder), True, "python")
        assert avoiding[-4:] == ["--nag", "--negative-prompt", "blurry, text", "--low-ram"], avoiding
        for partial in (dict(job, nag=True), dict(job, nag=True, negative_prompt="  "), dict(job, negative_prompt="blurry")):
            built = build_command(partial, str(pack), str(encoder), False, "python")
            assert "--nag" not in built and "--negative-prompt" not in built, "the program only accepts the two together"

        env = build_environment(dict(job, memory_cap_gb=30), hf_home, base={"PATH": "/bin"})
        assert env["HF_HUB_OFFLINE"] == "1" and env["HF_HOME"] == str(hf_home) and env["LTX2_VAE_DECODE_BUDGET_GB"] == "15", env
        assert "LTX2_VAE_DECODE_BUDGET_GB" not in build_environment(job, hf_home, base={})
        assert build_environment(dict(job, memory_cap_gb=30), hf_home, base={"LTX2_VAE_DECODE_BUDGET_GB": "8"})["LTX2_VAE_DECODE_BUDGET_GB"] == "8"
        # The app's FFmpeg folder goes first on PATH (once), so the program finds `ffmpeg`.
        tools = tmp / "app bin"
        tools.mkdir()
        fake_ffmpeg = tools / "ffmpeg"
        fake_ffmpeg.write_text("#!/bin/sh\nexit 0\n")
        fake_ffmpeg.chmod(0o755)
        with_tool = build_environment(dict(job, ffmpeg=str(fake_ffmpeg)), hf_home, base={"PATH": f"/usr/bin{os.pathsep}{tools}{os.pathsep}/bin"})
        assert with_tool["PATH"] == os.pathsep.join([str(tools), "/usr/bin", "/bin"]), with_tool["PATH"]
        assert build_environment(job, hf_home, base={"PATH": "/usr/bin"})["PATH"] == "/usr/bin"
        job["ffmpeg"] = str(fake_ffmpeg)

        # 4. Reading the model block by block: asked for, or needed to stay under the limit.
        assert wants_low_ram(dict(job, low_ram=True), pack)[0]
        assert wants_low_ram(job, pack) == (False, ""), "no limit given, nothing forced"
        assert wants_low_ram(dict(job, memory_cap_gb=30), pack) == (False, ""), "an 8-byte model fits"
        big = pack / "transformer-distilled-1.1.safetensors"
        with open(big, "wb") as handle:
            handle.truncate(int(20.6e9))  # a sparse file the size of the q8 model; takes no disk space
        forced, why = wants_low_ram(dict(job, memory_cap_gb=30), pack)
        assert forced and "20.6 GB" in why and "30 GB" in why, (forced, why)
        assert wants_low_ram(dict(job, memory_cap_gb=36), pack) == (False, "")
        big.unlink()
        (pack / "transformer-distilled.safetensors").write_bytes(b"x" * 8)

        # 5. Running a job: the result of the program decides, and a clip must really exist.
        calls: list[tuple[list[str], dict]] = []

        def good_runner(cmd, env):
            calls.append((cmd, env))
            pathlib.Path(cmd[cmd.index("--output") + 1]).write_bytes(b"mp4 data")
            return 0, "Saved to: clip.mp4\nTime: 12.0s\n"

        done = run_job(dict(job, memory_cap_gb=30), runner=good_runner)
        assert done["ok"] and done["error"] is None and not done["low_ram"], done
        assert calls[0][0][:5] == [sys.executable, "-m", "ltx_pipelines_mlx", "generate", "--distilled"]
        assert calls[0][1]["HF_HUB_OFFLINE"] == "1"
        assert (tmp / "out" / "clip.mp4").read_bytes() == b"mp4 data"

        def failing_runner(cmd, env):
            return 1, "Mode: Distilled Two-Stage\nTraceback (most recent call last):\n  File \"x.py\", line 1\nRuntimeError: [metal::malloc] Unable to allocate 4 GB\n"

        failed = run_job(job, runner=failing_runner)
        assert not failed["ok"] and "exit code 1" in failed["error"] and "Unable to allocate" in failed["error"], failed
        assert failed["error"].endswith("s)") and "(after " in failed["error"], failed["error"]
        assert failed["peak_memory_gb"] is None, "no figure is made up when nothing was measured"
        assert "Traceback" not in failed["error"]
        assert not (tmp / "out" / "clip.mp4").exists(), "an older clip is removed before a new try"

        silent = run_job(job, runner=lambda cmd, env: (0, ""))
        assert not silent["ok"] and silent["error"] == "ltx-2-mlx finished without writing the clip", silent

        def missing_program(cmd, env):
            raise FileNotFoundError("python")

        assert "could not be started" in run_job(job, runner=missing_program)["error"]
        # Without FFmpeg nothing is started, and the message says where to get it.
        saved_path = os.environ.get("PATH", "")
        os.environ["PATH"] = str(tmp / "empty")
        try:
            no_tool = run_job({key: value for key, value in job.items() if key != "ffmpeg"}, runner=good_runner)
        finally:
            os.environ["PATH"] = saved_path
        assert not no_tool["ok"] and "FFmpeg was not found" in no_tool["error"] and "Install FFmpeg" in no_tool["error"], no_tool
        assert "does not exist" in run_job(dict(job, image=str(tmp / "nope.png")), runner=good_runner)["error"]
        assert "names no output" in run_job(dict(job, output=""), runner=good_runner)["error"]
        not_there = run_job(dict(job, model="dgrauet/ltx-2.3-mlx-q8"), runner=good_runner)
        assert not not_there["ok"] and not_there["error"].endswith("Download it in Models > Video."), not_there
        assert len(calls) == 1, "nothing is started when the model or the picture is missing"

        assert last_lines("a\rb\r\nstep 1/8\n\nValueError: bad size\n") == "ValueError: bad size", "the error line, not the banner before it"
        assert last_lines("Mode: fast\nstep 1/8\rstep 2/8\n") == "step 1/8 | step 2/8", "no error line: the last two lines"
        crash = "Loading\nlibc++abi: terminating due to uncaught exception of type std::runtime_error: [metal::malloc] Attempting to allocate 21 GB\n"
        assert stop_reason(-6, crash).startswith("ltx-2-mlx was stopped by signal 6 (it aborted): libc++abi: terminating"), stop_reason(-6, crash)
        assert stop_reason(-9, "Loading transformer\n") == "ltx-2-mlx was stopped by signal 9 (the system ended it, which usually means the Mac ran out of memory): Loading transformer"
        assert stop_reason(2, "") == "ltx-2-mlx stopped with exit code 2"
        traceback_text = "Traceback (most recent call last):\n  File \"a.py\", line 3, in run\n    step()\nValueError: frames must be 8k+1\n"
        assert stop_reason(1, traceback_text) == "ltx-2-mlx stopped with exit code 1: ValueError: frames must be 8k+1"

        # 6. Memory of a real child program: about 0.3 GB is held for two seconds. On macOS
        #    the figure is the footprint the system reports while it runs; on Linux the peak
        #    the system reports after it ended.
        holder = "import time; block = bytearray(b'\\x01') * 300_000_000; time.sleep(2.0); print('held', len(block))"
        saved_stderr = sys.stderr
        try:
            sys.stderr = open(os.devnull, "w")  # the child's own line is not part of the test output
            code, tail = run_and_tee([sys.executable, "-c", holder], dict(os.environ))
        finally:
            sys.stderr.close()
            sys.stderr = saved_stderr
        assert code == 0 and "held 300000000" in tail, (code, tail)
        measured = run_and_tee.peak_memory_gb
        if sys.platform == "darwin" or sys.platform.startswith("linux"):
            assert measured is not None and 0.25 <= measured <= 4.0, f"peak memory of a 0.3 GB program measured as {measured} GB"
        else:
            assert measured is None, measured

        # 7. With ltx-2-mlx installed: the command is one its real option parser accepts.
        parser = real_parser()
        checked_with_program = False
        if parser is not None:
            for low_ram, audio in ((False, False), (True, True)):
                argv = build_command(dict(job, audio=audio), str(pack), str(encoder), low_ram, python="python")[3:]
                try:
                    parsed = parser.parse_args(argv)
                except SystemExit as exc:
                    raise AssertionError(f"{RUNNER_NAME} does not accept the command: {argv}") from exc
                assert parsed.distilled and parsed.model == str(pack) and parsed.gemma == str(encoder), vars(parsed)
                assert parsed.height == 512 and parsed.width == 704 and parsed.frames == 97 and parsed.frame_rate == 24.0
                assert parsed.seed == 7 and parsed.no_audio == (not audio) and parsed.low_ram == low_ram
                assert len(parsed.images) == 1 and str(parsed.images[0].path) == str(picture), parsed.images
                assert parsed.negative_prompt is None and not parsed.nag
            argv = build_command(dict(job, nag=True, negative_prompt="blurry"), str(pack), str(encoder), False, python="python")[3:]
            try:
                parsed = parser.parse_args(argv)
            except SystemExit as exc:
                raise AssertionError(f"{RUNNER_NAME} does not accept the command: {argv}") from exc
            assert parsed.nag and parsed.negative_prompt == "blurry" and parsed.distilled, vars(parsed)
            checked_with_program = True

    versions = collect_versions()
    assert "python" in versions and "ltx-pipelines-mlx" in versions
    if os.environ.get("STUDIO_REQUIRE_VIDEO_PROGRAM_CHECK") == "1" and not checked_with_program:
        print(f"FAILED: {RUNNER_NAME} is not installed here, so the command was not checked against it.", file=sys.stderr)
        return 1
    tail = (
        f"; command accepted by {RUNNER_NAME} {versions.get('ltx-pipelines-mlx')}" if checked_with_program
        else f"; {RUNNER_NAME} not installed here, command not checked against it"
    )
    print(f"OK: ltx_video.py self-test passed (finding models, completeness, command, memory rule, job results, memory watch{tail}).")
    return 0


def main() -> int:
    parser = argparse.ArgumentParser(description="Make one video clip with LTX-2.3 through ltx-2-mlx.")
    parser.add_argument("--job", help="JSON file describing one clip")
    parser.add_argument("--check", help="JSON file: {\"model\": ..., \"text_encoder\": ..., \"hf_home\": ...}")
    parser.add_argument("--versions", action="store_true")
    parser.add_argument("--import-check", action="store_true", help="load MLX and the video program without a model; one line says what loaded")
    parser.add_argument("--self-test", action="store_true")
    args = parser.parse_args()

    if args.self_test:
        return self_test()
    if args.import_check:
        return import_check()
    if args.versions:
        print(json.dumps(collect_versions()))
        return 0
    if args.check:
        ask = json.loads(pathlib.Path(args.check).read_text(encoding="utf-8"))
        hf_home = pathlib.Path(ask.get("hf_home") or default_hf_home())
        answer = check_models(str(ask.get("model") or ""), str(ask.get("text_encoder") or DEFAULT_TEXT_ENCODER), hf_home)
        answer["versions"] = collect_versions()
        print(json.dumps(answer))
        return 0 if answer["ok"] else 1
    if args.job:
        job = json.loads(pathlib.Path(args.job).read_text(encoding="utf-8"))
        result = run_job(job)
        if job.get("result"):
            # The app reads the result from this file, so nothing but progress goes to its log.
            target = pathlib.Path(str(job["result"]))
            target.parent.mkdir(parents=True, exist_ok=True)
            target.write_text(json.dumps(result, indent=2), encoding="utf-8")
        else:
            print(json.dumps({key: result[key] for key in ("ok", "error", "seconds", "low_ram", "peak_memory_gb")}))
        return 0 if result["ok"] else 1
    parser.print_help()
    return 2


if __name__ == "__main__":
    sys.exit(main())
