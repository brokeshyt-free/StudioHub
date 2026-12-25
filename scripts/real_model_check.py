#!/usr/bin/env python3
"""Runs the app's own writer helper (mlx_generate.py) with a small real model.

Why it exists: the unit tests swap the model for a stand-in, so they cannot notice when a new
library version breaks loading, sampling, JSON forcing or the prompt memory. This check
downloads a tiny real model (about 0.4 GB) with the app's own downloader and sends the helper
the same kind of requests the writer sends:

  1. free text, with the avoid-repeating filter, the cliché filter and prompt memory on
  2. a small JSON object, with JSON forcing on
  3. the same JSON request again in the same session (prompt memory reused from memory)
  4. the same JSON request in a fresh session (prompt memory reused from disk)

It checks that everything loads and runs, that each reply ends by itself or at its token
limit, and that the forced reply is valid JSON of the right shape. It does NOT judge writing
quality: the model is far too small for that, and a real shot list is never asked of it.

Usage:
  python scripts/real_model_check.py [--model REPO] [--lock FILE] [--work-dir DIR]
                                     [--skip-download] [--request-timeout SECONDS]

  --lock FILE   also checks that the installed libraries are the versions pinned in FILE
                (scripts/requirements/bench.lock.txt), so the check is known to have run on
                the same set the app installs.

Exit code 0 when every check passed, 1 otherwise. Needs the libraries the app installs
(mlx, mlx-lm, transformers, xgrammar, huggingface-hub); it is not a dependency-free self-test.
"""

from __future__ import annotations

import argparse
import json
import os
import pathlib
import queue
import re
import subprocess
import sys
import tempfile
import threading
import time

HERE = pathlib.Path(__file__).resolve().parent
HELPER = HERE / "mlx_generate.py"
DOWNLOADER = HERE / "hf_download.py"
DEFAULT_MODEL = "mlx-community/Qwen3-0.6B-4bit"
DOWNLOAD_PREFIX = "STUDIO_DL "

# Libraries that must be installed for the check to mean anything.
REQUIRED_LIBRARIES = ("mlx", "mlx-lm", "transformers", "tokenizers", "xgrammar", "huggingface-hub", "numpy")
# Shown in the log when present.
REPORTED_LIBRARIES = REQUIRED_LIBRARIES + ("torch", "tiktoken", "sentencepiece", "hf-xet", "safetensors", "jinja2", "protobuf")

SMALL_SCHEMA = {
    "type": "object",
    "additionalProperties": False,
    "required": ["wheels", "sky"],
    "properties": {"wheels": {"type": "integer"}, "sky": {"type": "string"}},
}


class CheckFailed(Exception):
    pass


def say(message: str) -> None:
    print(message, flush=True)


def installed_versions(names) -> dict[str, str | None]:
    from importlib import metadata

    out: dict[str, str | None] = {}
    for name in names:
        try:
            out[name] = metadata.version(name)
        except Exception:  # noqa: BLE001 - "not installed" is a result here, not an error
            out[name] = None
    return out


def lock_differences(path: pathlib.Path) -> tuple[int, list[str]]:
    """(number of libraries the lock names, installed libraries whose version differs).
    A library the lock names but this machine does not have (a Mac-only one on Linux, say) is
    not a difference: the lock is written for a Mac. Uses the same rules as lock_status.py."""
    sys.path.insert(0, str(HERE))
    import lock_status

    entries = lock_status.read_lock(path)
    return len(entries), lock_status.differences(entries, lock_status.installed_versions(), installed_only=True)


# ---------------------------------------------------------------------------
# Download (the app's own downloader)
# ---------------------------------------------------------------------------

def download_model(model: str, env: dict, timeout: float) -> dict:
    say(f"==> Downloading {model} with the app's downloader (hf_download.py)")
    started = time.time()
    proc = subprocess.run(
        [sys.executable, str(DOWNLOADER), model],
        env=env, capture_output=True, text=True, timeout=timeout,
    )
    events = []
    for line in proc.stdout.splitlines():
        if line.startswith(DOWNLOAD_PREFIX):
            try:
                events.append(json.loads(line[len(DOWNLOAD_PREFIX):]))
            except ValueError:
                pass
    last = events[-1] if events else {}
    if proc.returncode != 0 or last.get("event") != "complete":
        tail = " | ".join(proc.stderr.strip().splitlines()[-4:])
        raise CheckFailed(
            f"the downloader did not finish (exit {proc.returncode}, last event {last.get('event')!r}: "
            f"{last.get('message') or last.get('code') or ''}) {tail}"
        )
    over_100 = [e for e in events if e.get("event") == "progress" and float(e.get("percent") or 0) > 100.0]
    if over_100:
        raise CheckFailed(f"the downloader reported more than 100%: {over_100[0]}")
    say(f"    downloaded and verified in {time.time() - started:.0f}s "
        f"({len([e for e in events if e.get('event') == 'progress'])} progress events)")
    return last


# ---------------------------------------------------------------------------
# One helper session (what the writer keeps open for a run)
# ---------------------------------------------------------------------------

class Session:
    def __init__(self, env: dict, name: str) -> None:
        self.name = name
        self.stderr_lines: list[str] = []
        self.proc = subprocess.Popen(
            [sys.executable, str(HELPER), "--serve-jsonl"],
            stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
            text=True, env=env, bufsize=1,
        )
        self._lines: queue.Queue = queue.Queue()
        threading.Thread(target=self._pump_stdout, daemon=True).start()
        threading.Thread(target=self._pump_stderr, daemon=True).start()

    def _pump_stdout(self) -> None:
        assert self.proc.stdout is not None
        for line in self.proc.stdout:
            self._lines.put(line)
        self._lines.put(None)

    def _pump_stderr(self) -> None:
        assert self.proc.stderr is not None
        for line in self.proc.stderr:
            self.stderr_lines.append(line.rstrip("\n"))

    def ask(self, request: dict, timeout: float) -> tuple[dict, int, list[str], float]:
        """Sends one request. Returns (final reply, streamed chunks, helper notes, seconds)."""
        notes_from = len(self.stderr_lines)
        started = time.time()
        assert self.proc.stdin is not None
        self.proc.stdin.write(json.dumps(request) + "\n")
        self.proc.stdin.flush()
        chunks = 0
        while True:
            left = timeout - (time.time() - started)
            if left <= 0:
                raise CheckFailed(f"no reply within {timeout:.0f}s")
            try:
                line = self._lines.get(timeout=left)
            except queue.Empty:
                raise CheckFailed(f"no reply within {timeout:.0f}s") from None
            if line is None:
                tail = " | ".join(self.stderr_lines[-6:])
                raise CheckFailed(f"the helper ended without a reply (exit {self.proc.poll()}): {tail}")
            line = line.strip()
            if not line:
                continue
            try:
                obj = json.loads(line)
            except ValueError:
                raise CheckFailed(f"the helper printed a line that is not JSON: {line[:200]}") from None
            if "delta" in obj:
                chunks += 1
                continue
            time.sleep(0.2)  # let the helper's last notes arrive
            return obj, chunks, self.stderr_lines[notes_from:], time.time() - started

    def close(self) -> int | None:
        try:
            assert self.proc.stdin is not None
            self.proc.stdin.write(json.dumps({"command": "shutdown"}) + "\n")
            self.proc.stdin.flush()
        except Exception:  # noqa: BLE001 - it may already be gone
            pass
        try:
            return self.proc.wait(timeout=90)
        except subprocess.TimeoutExpired:
            self.proc.kill()
            return None


def base_request(model: str) -> dict:
    """The fields the app always sends (MLXLMSubprocessBackend.buildPayload)."""
    return {
        "model": model,
        "quantized_kv_start": 512,
        "dry_base": 1.75,
        "dry_allowed_length": 2,
        "memory_cap_gb": 36,
        "stream": True,
    }


def free_text_request(model: str, cache_dir: pathlib.Path) -> dict:
    req = base_request(model)
    req.update(
        system="You write one short, plain sentence for a narrator. No lists, no headings.",
        prompt="Say in one sentence why loose gravel stops a heavy truck.",
        temperature=0.7,
        max_tokens=48,
        max_context_tokens=4096,
        dry_multiplier=0.8,          # avoid-repeating filter on
        antislop_enabled=True,       # cliché filter on
        prompt_cache_path=str(cache_dir / "prose_real_model_check.safetensors"),
        seed=7,
    )
    return req


def json_request(model: str, cache_dir: pathlib.Path) -> dict:
    req = base_request(model)
    req.update(
        system="You answer with one small JSON object and nothing else.",
        prompt="Give the number of wheels on a car and the colour of the sky.",
        temperature=0.1,
        max_tokens=120,
        max_context_tokens=6144,
        dry_multiplier=0,
        antislop_enabled=False,
        json_schema=json.dumps(SMALL_SCHEMA),
        prompt_cache_path=str(cache_dir / "director_real_model_check.safetensors"),
    )
    return req


def check_reply_basics(reply: dict, label: str) -> str:
    if not reply.get("ok"):
        raise CheckFailed(f"{label}: the helper reported an error: {reply.get('error')}")
    text = reply.get("text")
    if not isinstance(text, str) or not text.strip():
        raise CheckFailed(f"{label}: the reply is empty")
    longest_blank = max((len(m.group(0)) for m in re.finditer(r"\s+", text)), default=0)
    if longest_blank > 40:
        raise CheckFailed(f"{label}: the reply holds a run of {longest_blank} blank characters")
    return text


def check_free_text(reply: dict, chunks: int, notes: list[str]) -> None:
    label = "free text"
    text = check_reply_basics(reply, label)
    if reply.get("finish_reason") not in ("stop", "length"):
        raise CheckFailed(f"{label}: finish_reason is {reply.get('finish_reason')!r}, expected stop or length")
    if chunks < 1:
        raise CheckFailed(f"{label}: nothing was streamed while the reply was written")
    if not any(ch.isalpha() for ch in text):
        raise CheckFailed(f"{label}: the reply has no letters: {text[:120]!r}")
    joined = "\n".join(notes)
    for marker, what in (("[sampler] DRY enabled", "the avoid-repeating filter"),
                         ("[sampler] Antislop enabled", "the cliché filter")):
        if marker not in joined:
            raise CheckFailed(f"{label}: {what} was asked for but the helper did not switch it on")
    if "[cache]" not in joined:
        raise CheckFailed(f"{label}: prompt memory was asked for but the helper did not use it")


def check_json(reply: dict, label: str) -> dict:
    text = check_reply_basics(reply, label)
    if reply.get("finish_reason") != "stop":
        raise CheckFailed(f"{label}: finish_reason is {reply.get('finish_reason')!r}; a forced JSON reply must end by itself")
    try:
        parsed = json.loads(text)
    except ValueError as exc:
        raise CheckFailed(f"{label}: the reply is not valid JSON ({exc}): {text[:200]!r}") from None
    if not isinstance(parsed, dict) or sorted(parsed) != ["sky", "wheels"]:
        raise CheckFailed(f"{label}: wrong keys: {text[:200]!r}")
    if not isinstance(parsed["wheels"], int) or isinstance(parsed["wheels"], bool) or not isinstance(parsed["sky"], str):
        raise CheckFailed(f"{label}: wrong value types: {text[:200]!r}")
    return parsed


def require_note(notes: list[str], marker: str, label: str, what: str) -> None:
    if not any(marker in line for line in notes):
        shown = " | ".join(line for line in notes if line.startswith("[")) or "(no notes)"
        raise CheckFailed(f"{label}: expected {what} ({marker!r}); the helper said: {shown}")


def main() -> int:
    parser = argparse.ArgumentParser(description="Run the writer helper with a small real model.")
    parser.add_argument("--model", default=DEFAULT_MODEL)
    parser.add_argument("--lock", help="lock file whose pinned versions the installed libraries must match")
    parser.add_argument("--work-dir", help="folder for the prompt-memory files (default: a temporary one)")
    parser.add_argument("--hf-home", help="model folder handed to the downloader and the helper (default: $HF_HOME, else ~/.cache/huggingface)")
    parser.add_argument("--skip-download", action="store_true", help="the model is already in the model folder")
    parser.add_argument("--request-timeout", type=float, default=900.0)
    parser.add_argument("--download-timeout", type=float, default=1500.0)
    args = parser.parse_args()

    results: list[tuple[str, bool, str]] = []

    def step(label: str, fn) -> bool:
        started = time.time()
        try:
            detail = fn() or ""
            results.append((label, True, f"{detail} ({time.time() - started:.0f}s)".strip()))
            say(f"    ok: {label} {detail}".rstrip())
            return True
        except CheckFailed as exc:
            results.append((label, False, str(exc)))
            say(f"    FAILED: {label}: {exc}")
            return False
        except subprocess.TimeoutExpired as exc:
            results.append((label, False, f"timed out after {exc.timeout:.0f}s"))
            say(f"    FAILED: {label}: timed out after {exc.timeout:.0f}s")
            return False

    # 0. Libraries
    say("==> Libraries")
    versions = installed_versions(REPORTED_LIBRARIES)
    say("    " + ", ".join(f"{name} {version}" for name, version in versions.items() if version))
    say(f"    python {sys.version.split()[0]} on {sys.platform}")

    def libraries() -> str:
        missing = [name for name in REQUIRED_LIBRARIES if not versions.get(name)]
        if missing:
            raise CheckFailed("not installed: " + ", ".join(missing))
        if args.lock:
            count, problems = lock_differences(pathlib.Path(args.lock))
            if not count:
                raise CheckFailed(f"no pinned versions found in {args.lock}")
            if problems:
                raise CheckFailed("not the pinned set: " + "; ".join(problems[:8]))
            return f"match {pathlib.Path(args.lock).name}"
        return ""

    if not step("libraries installed" + (" and pinned" if args.lock else ""), libraries):
        return finish(results)

    env = dict(os.environ, PYTHONUNBUFFERED="1")
    # The app hands its downloader and its writer helper the same model folder (HF_HOME).
    # Do the same here: left unset, the downloader saves to the app's own folder while the
    # helper looks in Hugging Face's default folder and finds no model.
    hf_home = args.hf_home or os.environ.get("HF_HOME") or str(pathlib.Path.home() / ".cache" / "huggingface")
    env["HF_HOME"] = hf_home
    say(f"    model folder: {hf_home}")

    # 1. Download with the app's downloader
    if not args.skip_download:
        if not step("model download", lambda: (download_model(args.model, env, args.download_timeout), "")[1]):
            return finish(results)

    # The helper must now work without the network: everything it needs is on disk.
    offline = dict(env, HF_HUB_OFFLINE="1")

    with tempfile.TemporaryDirectory(prefix="real-model-check-") as tmp_name:
        cache_dir = pathlib.Path(args.work_dir) if args.work_dir else pathlib.Path(tmp_name)
        cache_dir.mkdir(parents=True, exist_ok=True)
        for old in cache_dir.glob("*_real_model_check.*"):
            old.unlink()

        say("==> Session 1 (model loads once, three requests)")
        first = Session(offline, "session 1")
        try:
            def free_text() -> str:
                reply, chunks, notes, seconds = first.ask(free_text_request(args.model, cache_dir), args.request_timeout)
                check_free_text(reply, chunks, notes)
                return f"{reply.get('completion_tokens')} tokens, ended with {reply.get('finish_reason')}: {reply['text'].strip()[:90]!r}"

            def forced_json() -> str:
                reply, _, notes, _ = first.ask(json_request(args.model, cache_dir), args.request_timeout)
                parsed = check_json(reply, "forced JSON")
                require_note(notes, "[sampler] xgrammar JSON Schema enabled", "forced JSON", "JSON forcing to be switched on")
                require_note(notes, "[cache] Saved prompt cache", "forced JSON", "the prompt memory to be saved")
                return json.dumps(parsed)

            def forced_json_again() -> str:
                reply, _, notes, _ = first.ask(json_request(args.model, cache_dir), args.request_timeout)
                parsed = check_json(reply, "forced JSON, same session")
                require_note(notes, "[cache] Reused in-memory prefix snapshot", "forced JSON, same session",
                             "the prompt memory to be reused from memory")
                return json.dumps(parsed)

            ok = step("free text with avoid-repeating filter, cliché filter and prompt memory", free_text)
            ok = step("forced JSON ends by itself and is valid", forced_json) and ok
            ok = step("forced JSON again, prompt memory reused from memory", forced_json_again) and ok
        finally:
            code = first.close()
        step("session 1 shut down cleanly", lambda: _exit_ok(code))

        say("==> Session 2 (a fresh helper, as on the next run of the same project)")
        second = Session(offline, "session 2")
        try:
            def forced_json_from_disk() -> str:
                reply, _, notes, _ = second.ask(json_request(args.model, cache_dir), args.request_timeout)
                parsed = check_json(reply, "forced JSON, fresh session")
                require_note(notes, "[cache] Reused prompt cache", "forced JSON, fresh session",
                             "the prompt memory to be reused from disk")
                return json.dumps(parsed)

            step("forced JSON in a fresh session, prompt memory reused from disk", forced_json_from_disk)
        finally:
            code2 = second.close()
        step("session 2 shut down cleanly", lambda: _exit_ok(code2))

    return finish(results)


def _exit_ok(code: int | None) -> str:
    if code != 0:
        raise CheckFailed(f"the helper exited with {code}")
    return ""


def finish(results: list[tuple[str, bool, str]]) -> int:
    failed = [r for r in results if not r[1]]
    say("")
    say("==> Summary")
    for label, ok, detail in results:
        say(f"  {'ok    ' if ok else 'FAILED'}  {label}" + (f"  — {detail}" if detail else ""))
    if failed:
        say(f"REAL MODEL CHECK FAILED: {len(failed)} of {len(results)} checks")
        return 1
    say(f"REAL MODEL CHECK PASSED: {len(results)} checks (wiring only; this small model says nothing about writing quality)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
