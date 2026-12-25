#!/usr/bin/env python3
"""Clean, resumable Hugging Face model downloader for Studio Hub & Shakespeare.

Emits structured single-line JSON progress events prefixed with `STUDIO_DL ` so the
native SwiftUI apps can render a simple human-readable progress bar and clean error
messages without terminal/tqdm clutter.

Also maintains `<repo_cache>/.studio_download_state.json` so incomplete or interrupted
downloads are NEVER shown as cached and can be resumed seamlessly.

How Pause / Resume works:
  * Large files are fetched by this script into `blobs/<etag>.studio-part`, a file that is
    only ever appended to. Pausing, quitting the app, a crash or a dropped connection leaves
    that file in place, and the next run continues from the bytes already on disk.
  * Each large file is checked against the checksum Hugging Face publishes for it before it
    counts as downloaded.
  * Everything else (small files, the snapshot links, the cache layout) is left to
    `huggingface_hub.snapshot_download`, which simply links the blobs that are already there.
  * A model counts as downloaded only when every expected file is present with its exact size.

Run `--self-test` to verify filtering, error mapping, progress tracking, cache
verification, resume and pause handling offline with zero external dependencies.
"""

from __future__ import annotations

import argparse
from collections import deque
from concurrent.futures import ThreadPoolExecutor, as_completed
from dataclasses import dataclass
from datetime import datetime, timezone
import errno
import fnmatch
import hashlib
import inspect
import io
import json
import logging
import os
import pathlib
import re
import select
import signal
import subprocess
import sys
import tempfile
import threading
import time
import types
import warnings
from typing import Iterable, Sequence
from urllib.parse import urlparse

try:  # POSIX only (macOS / Linux). Without it the cross-process safety checks are skipped.
    import fcntl
except ImportError:  # pragma: no cover
    fcntl = None  # type: ignore[assignment]

# Silence noisy third-party progress/warning clutter before importing huggingface_hub.
warnings.filterwarnings("ignore")
os.environ.setdefault("HF_HUB_DISABLE_TELEMETRY", "1")
os.environ.setdefault("HF_HUB_DISABLE_SYMLINKS_WARNING", "1")
os.environ.setdefault("HF_HUB_DISABLE_UPDATE_CHECK", "1")
os.environ.setdefault("HF_HUB_VERBOSITY", "error")

EVENT_PREFIX = "STUDIO_DL "
STATE_FILENAME = ".studio_download_state.json"
LOCK_FILENAME = ".studio_download.lock"
IGNORE_PATTERNS: tuple[str, ...] = (
    "*.bin",
    "*.pt",
    "*.msgpack",
    "*.h5",
    "*.onnx",
)

# Model packs of which the app loads only a part. An LTX-2.3 pack holds three copies of the big
# model (the slow guided one, an older fast one, the current fast one), two add-on files and
# extra upscalers. The video step uses the current fast model with the 2x upscaler, so the rest
# is never read: skipping it takes the q4 pack from 59.7 GB to 20.5 GB and the q8 pack from
# 87.5 GB to 29.8 GB. Names are the file names in the repo; keys are lower-case repo ids.
_LTX23_PARTS_NOT_USED: tuple[str, ...] = (
    "transformer-dev.safetensors",
    "ltx-2.3-22b-distilled-lora-384*.safetensors",
    "spatial_upscaler_x1_5_*",
    "temporal_upscaler_x2_*",
)
REPO_PARTS_NOT_USED: dict[str, tuple[str, ...]] = {
    "dgrauet/ltx-2.3-mlx-q4": _LTX23_PARTS_NOT_USED,
    "dgrauet/ltx-2.3-mlx-q8": _LTX23_PARTS_NOT_USED,
}
# The video program loads the newest "transformer-distilled-<version>" file when the pack has
# one and the plain "transformer-distilled" otherwise. The plain one is skipped only when a
# versioned one is there, so a pack always keeps one fast model.
_LTX23_OLDER_FAST_MODEL = "transformer-distilled.safetensors"
_LTX23_NEWER_FAST_MODEL = "transformer-distilled-*.safetensors"

# Our own partial files: stable name, append-only, so an interrupted transfer continues
# from the bytes already on disk.
PART_SUFFIX = ".studio-part"
# huggingface_hub's own temp files. Recent versions give every attempt a unique name and
# never reuse it, so one left behind by a killed download is dead weight.
HF_TEMP_SUFFIX = ".incomplete"
# Files at least this large use the resumable path; smaller ones are quick to refetch.
RESUMABLE_MIN_BYTES = 8 * 1024 * 1024
# Same number of files in flight as huggingface_hub uses by default. Because every file can
# continue from where it stopped, having many in flight costs nothing when a download is paused.
RESUMABLE_WORKERS = 8
# How long a file keeps retrying on its own when the connection drops and no new bytes arrive.
RETRY_DELAYS_SEC: tuple[float, ...] = (2.0, 4.0, 8.0, 15.0, 30.0, 30.0)
# The first request ("which files does this model have?") gets a time limit and two more tries.
# Without a limit, a connection that is accepted but never answered (captive Wi-Fi portal,
# dead VPN) left the app showing "Checking model files…" forever.
PREPARE_TIMEOUT_SEC = 15.0
PREPARE_RETRY_DELAYS_SEC: tuple[float, ...] = (2.0, 4.0)

STILL_TRYING_MESSAGE = "Still trying to reach Hugging Face…"
PAUSED_MESSAGE = "Download not completed. Click Resume to continue."
NOT_COMPLETED_MESSAGE = "Download not completed. Click Resume to try again."
NETWORK_MESSAGE = "Download not completed — internet connection was interrupted. Click Resume to continue."
MISSING_FILES_MESSAGE = "Download not completed — some files are missing. Click Resume to finish."


class RepoBusyError(RuntimeError):
    """Another downloader process is already working on this model."""


class DamagedFileError(RuntimeError):
    """A finished file did not match its published checksum."""


class ResumableUnavailable(RuntimeError):
    """The installed huggingface_hub does not offer what the resumable path needs."""


@dataclass(frozen=True)
class RepoFileSpec:
    rfilename: str
    size: int
    sha256: str | None = None
    blob_id: str | None = None

    @property
    def keys(self) -> tuple[str, ...]:
        """Names this file's blob can have inside `blobs/` (LFS sha256 or git blob id)."""
        return tuple(k for k in (self.sha256, self.blob_id) if k)


def should_ignore_file(rfilename: str, ignore_patterns: Sequence[str] = IGNORE_PATTERNS) -> bool:
    """Return True if a repo file matches any excluded pattern."""
    base = rfilename.rsplit("/", 1)[-1]
    for pat in ignore_patterns:
        if fnmatch.fnmatch(rfilename, pat) or fnmatch.fnmatch(base, pat):
            return True
    return False


def repo_cache_dir(hf_home: pathlib.Path, repo_id: str) -> pathlib.Path:
    folder = "models--" + repo_id.strip().replace("/", "--")
    return hf_home / "hub" / folder


def _utc_now_iso() -> str:
    return datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


# Serialises state-file writes between the progress threads and the thread that stops the download.
_STATE_LOCK = threading.RLock()


def write_state_atomic(repo_dir: pathlib.Path, state: dict) -> None:
    """Atomically write `.studio_download_state.json` inside the repo cache directory."""
    with _STATE_LOCK:
        repo_dir.mkdir(parents=True, exist_ok=True)
        target = repo_dir / STATE_FILENAME
        tmp = repo_dir / f"{STATE_FILENAME}.tmp.{os.getpid()}"
        payload = dict(state)
        payload["schema_version"] = 1
        payload["updated_at"] = _utc_now_iso()
        tmp.write_text(json.dumps(payload, indent=2, sort_keys=True), encoding="utf-8")
        os.replace(tmp, target)


def build_state(
    repo_id: str,
    commit_hash: str,
    files: Sequence[RepoFileSpec],
    status: str,
    saved_bytes: int,
    completed_files: int,
    error_message: str | None,
) -> dict:
    """Build the persisted state. `downloaded_bytes` is always what Resume can really continue from."""
    total_bytes = sum(f.size for f in files)
    total_files = len(files)
    if status == "complete":
        saved_bytes, completed_files, percent = total_bytes, total_files, 100.0
    else:
        percent = percent_of(saved_bytes, total_bytes, completed_files, total_files, allow_100=False)
    return {
        "repo_id": repo_id,
        "commit_hash": commit_hash,
        "status": status,
        "downloaded_bytes": saved_bytes,
        "total_bytes": total_bytes,
        "percent": percent,
        "completed_files": completed_files,
        "total_files": total_files,
        "expected_files": [f.rfilename for f in files],
        "error_message": error_message,
    }


def percent_of(downloaded: int, total_bytes: int, completed_files: int, total_files: int, allow_100: bool) -> float:
    if total_bytes > 0:
        pct = (downloaded / total_bytes) * 100.0
    elif total_files > 0:
        pct = (completed_files / total_files) * 100.0
    else:
        pct = 0.0
    cap = 100.0 if allow_100 else 99.9
    return round(max(0.0, min(cap, pct)), 1)


_EMIT_LOCK = threading.Lock()
# Set when the app that started us closed its end of the pipe (it quit or crashed).
_STDOUT_BROKEN = threading.Event()


def emit_event(payload: dict, stream=None) -> None:
    """Emit a single structured JSON event line to stdout atomically."""
    line = EVENT_PREFIX + json.dumps(payload, separators=(",", ":")) + "\n"
    target = stream if stream is not None else sys.stdout
    with _EMIT_LOCK:
        try:
            target.write(line)
            target.flush()
        except (OSError, ValueError):
            _STDOUT_BROKEN.set()


def finish_and_exit(payload: dict, code: int, stream=None) -> None:
    """Emit one last event and end the process at once, without waiting for download threads.

    Download threads cannot be cancelled mid-file, so a normal exit would keep running until
    every multi-GB transfer finished. Nothing may be printed after the final event either,
    which is why the emit lock is taken and never released.
    """
    line = EVENT_PREFIX + json.dumps(payload, separators=(",", ":")) + "\n"
    target = stream if stream is not None else sys.stdout
    _EMIT_LOCK.acquire(timeout=2.0)
    try:
        target.write(line)
        target.flush()
    except (OSError, ValueError):
        pass
    os._exit(code)


def _exception_chain(exc: BaseException) -> list[BaseException]:
    chain: list[BaseException] = []
    seen: set[int] = set()
    cur: BaseException | None = exc
    while cur is not None and id(cur) not in seen and len(chain) < 12:
        seen.add(id(cur))
        chain.append(cur)
        cur = cur.__cause__ or cur.__context__
    return chain


def _class_names(chain: Iterable[BaseException]) -> set[str]:
    names: set[str] = set()
    for err in chain:
        for cls in type(err).__mro__:
            names.add(cls.__name__.lower())
    return names


def _http_status(chain: Iterable[BaseException]) -> int | None:
    for err in chain:
        code = getattr(getattr(err, "response", None), "status_code", None)
        if isinstance(code, int):
            return code
    return None


def _has_code(raw: str, code: str) -> bool:
    """True if `code` appears as a standalone number (not inside a byte count or request id)."""
    return re.search(r"(?<![0-9a-z])" + re.escape(code) + r"(?![0-9a-z])", raw) is not None


_OFFLINE_CLASSES = {"localentrynotfounderror", "offlinemodeisenabled"}
_NOT_FOUND_CLASSES = {
    "repositorynotfounderror",
    "revisionnotfounderror",
    "entrynotfounderror",
    "remoteentrynotfounderror",
}
_NETWORK_CLASSES = {
    "connecterror",
    "connecttimeout",
    "readtimeout",
    "writetimeout",
    "pooltimeout",
    "timeoutexception",
    "networkerror",
    "readerror",
    "writeerror",
    "remoteprotocolerror",
    "protocolerror",
    "proxyerror",
    "transporterror",
    "connectionerror",
    "timeouterror",
    "gaierror",
    "sslerror",
    "chunkedencodingerror",
    "maxretryerror",
    "incompleteread",
}
_NETWORK_TOKENS = (
    "connectionerror",
    "connectionreset",
    "connectionaborted",
    "connecterror",
    "connecttimeout",
    "readtimeout",
    "timeout",
    "timed out",
    "temporary failure in name resolution",
    "nodename nor servname",
    "name or service not known",
    "nameresolutionerror",
    "getaddrinfo",
    "maxretryerror",
    "remotedisconnected",
    "server disconnected",
    "peer closed connection",
    "chunkedencodingerror",
    "protocolerror",
    "offline",
    "localentrynotfound",
    "network is unreachable",
    "network is down",
    "no route to host",
    "connection refused",
    "connection reset",
    "connection aborted",
    "connection attempts failed",
    "broken pipe",
    "sslerror",
    "eof occurred",
    "incomplete read",
    "consistency check failed",
    "dns",
    "failed to resolve",
)


def classify_error(exc: BaseException) -> tuple[str, str]:
    """Map any exception to a (code, simple human-readable error message) pair."""
    if isinstance(exc, KeyboardInterrupt):
        return ("paused", PAUSED_MESSAGE)
    if isinstance(exc, RepoBusyError):
        return (
            "busy",
            "This model is already downloading in another Studio window. Pause it there first, or wait for it to finish.",
        )
    if isinstance(exc, DamagedFileError):
        return ("damaged", "A downloaded file was damaged, so it was removed. Click Resume to download it again.")

    gated = ("gated", "Access required for this model. Accept its terms on Hugging Face and save HF_TOKEN in Keys.")
    auth = ("auth", "Hugging Face token was rejected. Check HF_TOKEN in the Keys tab.")
    not_found = (
        "not_found",
        "Model not found on Hugging Face. Check the model name. Private models also need HF_TOKEN in Keys.",
    )
    rate_limit = ("rate_limit", "Hugging Face rate limit reached. Wait a moment and click Resume.")
    disk_full = ("disk_full", "Not enough disk space on your Mac to finish this download.")
    permission = ("permission", "Permission denied while saving model files.")
    network = ("network", NETWORK_MESSAGE)
    server = ("server", "Hugging Face is having problems right now. Wait a few minutes and click Resume.")

    chain = _exception_chain(exc)
    for err in chain:
        if isinstance(err, OSError):
            if err.errno == errno.ENOSPC:
                return disk_full
            if err.errno in (errno.EACCES, errno.EPERM, errno.EROFS):
                return permission

    names = _class_names(chain)
    raw = " | ".join(f"{type(err).__name__}: {err}" for err in chain).lower()

    if "modulenotfounderror" in names or "no module named" in raw:
        return ("missing_runtime", "Downloader runtime is not installed yet. Open Apps and click Install Runtime.")

    # 1. Exception types and HTTP status are exact; trust them before reading any message text.
    #    (Hugging Face's "not found" help text mentions gated repos, so text matching alone
    #    used to report a misspelled model name as "Access required".)
    if names & _OFFLINE_CLASSES:
        return network
    if "gatedrepoerror" in names:
        return gated
    if names & _NOT_FOUND_CLASSES:
        return not_found
    status = _http_status(chain)
    if status == 401:
        return auth
    if status == 403:
        return gated
    if status == 404:
        return not_found
    if status == 429:
        return rate_limit
    if status is not None and status >= 500:
        return server
    if names & _NETWORK_CLASSES:
        return network

    # 2. Fall back to the message text for wrapped or unknown exception types.
    if (
        "repositorynotfound" in raw
        or "repository not found" in raw
        or "entrynotfound" in raw
        or "revisionnotfound" in raw
        or _has_code(raw, "404")
    ):
        return not_found

    if (
        "gatedrepo" in raw
        or "gated" in raw
        or _has_code(raw, "403")
        or "access to model" in raw
        or "restricted" in raw
    ):
        return gated

    if _has_code(raw, "401") or "unauthorized" in raw or "invalid token" in raw or "bad credentials" in raw:
        return auth

    if _has_code(raw, "429") or "too many requests" in raw or "rate limit" in raw:
        return rate_limit

    if "no space left on device" in raw or "disk full" in raw or "enospc" in raw:
        return disk_full

    if "permission denied" in raw:
        return permission

    if any(tok in raw for tok in _NETWORK_TOKENS):
        return network

    if (
        "internal server error" in raw
        or "bad gateway" in raw
        or "service unavailable" in raw
        or "gateway time" in raw
        or any(_has_code(raw, c) for c in ("500", "502", "503", "504"))
    ):
        return server

    return ("not_completed", NOT_COMPLETED_MESSAGE)


def _file_size_safe(path: pathlib.Path) -> int:
    try:
        return path.stat().st_size
    except OSError:
        return 0


def _size_matches(actual: int, expected: int) -> bool:
    """Large files must match byte-for-byte; tiny text files only need to be present."""
    if expected >= 1024:
        return actual == expected
    return actual > 0 or expected == 0


def _part_sizes(blobs_dir: pathlib.Path) -> dict[str, int]:
    """Sizes of our own partial files, keyed by the blob name they will become."""
    sizes: dict[str, int] = {}
    try:
        entries = list(blobs_dir.iterdir())
    except OSError:
        return sizes
    for entry in entries:
        if entry.name.endswith(PART_SUFFIX):
            sizes[entry.name[: -len(PART_SUFFIX)]] = _file_size_safe(entry)
    return sizes


def scan_repo_progress(
    repo_dir: pathlib.Path,
    commit_hash: str,
    files: Sequence[RepoFileSpec],
) -> tuple[int, int, bool]:
    """Inspect on-disk Hugging Face cache for exact downloaded bytes & completed files.

    Returns `(downloaded_bytes, completed_files, has_any_partial_or_cached)`.

    Only bytes that Resume can really continue from are counted: finished files, finished
    blobs that still need linking, and our own `.studio-part` files. huggingface_hub's
    `.incomplete` temp files are never counted, because it throws them away.
    """
    snapshot_dir = repo_dir / "snapshots" / commit_hash
    blobs_dir = repo_dir / "blobs"
    parts = _part_sizes(blobs_dir)

    downloaded_bytes = 0
    completed_files = 0
    has_any = False
    claimed_parts: set[str] = set()

    for spec in files:
        snap_file = snapshot_dir / spec.rfilename
        if snap_file.exists():
            actual = _file_size_safe(snap_file)
            if _size_matches(actual, spec.size):
                downloaded_bytes += spec.size if spec.size > 0 else actual
                completed_files += 1
                has_any = True
                continue

        # A finished blob that only needs its snapshot link.
        matched = False
        for key in spec.keys:
            full_blob = blobs_dir / key
            if full_blob.is_file():
                actual = _file_size_safe(full_blob)
                if actual > 0 and _size_matches(actual, spec.size):
                    downloaded_bytes += spec.size if spec.size > 0 else actual
                    completed_files += 1
                    has_any = True
                    matched = True
                    break
        if matched:
            continue

        # A partial file that the next run continues.
        for key in spec.keys:
            if key in parts and key not in claimed_parts:
                claimed_parts.add(key)
                actual = parts[key]
                if actual > 0:
                    has_any = True
                    downloaded_bytes += min(actual, spec.size) if spec.size > 0 else actual
                break

    total_bytes = sum(f.size for f in files)
    if total_bytes > 0:
        downloaded_bytes = min(downloaded_bytes, total_bytes)
    return downloaded_bytes, completed_files, has_any


def verify_snapshot_complete(
    repo_dir: pathlib.Path,
    commit_hash: str,
    files: Sequence[RepoFileSpec],
) -> tuple[bool, list[str]]:
    """Verify every expected file exists in the snapshot with its complete size.

    Leftover temp files do not matter here: a download is complete exactly when all the
    files a model needs are present and whole.
    """
    if not files:
        return False, ["No model files found"]

    snapshot_dir = repo_dir / "snapshots" / commit_hash
    missing: list[str] = []

    if not snapshot_dir.is_dir():
        return False, ["Snapshot directory missing"]

    for spec in files:
        target = snapshot_dir / spec.rfilename
        if not target.exists():
            missing.append(spec.rfilename)
            continue
        if not _size_matches(_file_size_safe(target), spec.size):
            missing.append(spec.rfilename)

    return (len(missing) == 0), missing


def acquire_repo_lock(repo_dir: pathlib.Path) -> int | None:
    """Make sure only one downloader works on a model at a time.

    Two apps appending to the same partial file would corrupt it. The lock belongs to this
    process and the system releases it when the process ends, however it ends.
    Returns the open descriptor (keep it open), or None where locking is unavailable.
    """
    repo_dir.mkdir(parents=True, exist_ok=True)
    if fcntl is None:
        return None
    fd = os.open(str(repo_dir / LOCK_FILENAME), os.O_RDWR | os.O_CREAT, 0o644)
    try:
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except OSError as exc:
        os.close(fd)
        if exc.errno in (errno.EWOULDBLOCK, errno.EAGAIN, errno.EACCES):
            raise RepoBusyError(str(repo_dir)) from None
        return None  # Filesystem without lock support: carry on unlocked.
    return fd


def _hf_lock_is_held(lock_path: pathlib.Path) -> bool:
    """True when a live process holds huggingface_hub's per-file download lock.

    When in doubt the answer is True, so a file that might be in use is never deleted.
    """
    if os.path.exists(str(lock_path) + ".soft"):
        return True
    if not os.path.exists(lock_path):
        return False
    if fcntl is None:
        return True
    try:
        fd = os.open(str(lock_path), os.O_RDWR)
    except FileNotFoundError:
        return False
    except OSError:
        return True
    try:
        try:
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except OSError:
            return True
        fcntl.flock(fd, fcntl.LOCK_UN)
        return False
    finally:
        os.close(fd)


_UNIQUE_TEMP_RE = re.compile(r"^(?P<etag>.+)\.[0-9a-f]{8}$")


def remove_orphan_temp_files(hub_dir: pathlib.Path, repo_dir: pathlib.Path) -> int:
    """Delete huggingface_hub temp files (`*.incomplete`) left behind by a download that was killed.

    They can never be reused, they waste disk space, and older versions of this script and of
    the apps treated them as proof that a model was unfinished. A temp file that a running
    download still owns (its lock is held) is left alone. Returns the bytes freed.
    """
    blobs_dir = repo_dir / "blobs"
    locks_dir = hub_dir / ".locks" / repo_dir.name
    freed = 0
    try:
        entries = list(blobs_dir.iterdir())
    except OSError:
        return 0
    for entry in entries:
        if not entry.name.endswith(HF_TEMP_SUFFIX):
            continue
        etag = entry.name[: -len(HF_TEMP_SUFFIX)]
        unique = _UNIQUE_TEMP_RE.match(etag)
        if unique:
            etag = unique.group("etag")
        if _hf_lock_is_held(locks_dir / f"{etag}.lock"):
            continue
        size = _file_size_safe(entry)
        try:
            entry.unlink()
            freed += size
        except OSError:
            pass
    return freed


def remove_stale_part_files(repo_dir: pathlib.Path, files: Sequence[RepoFileSpec]) -> int:
    """Delete our own partial files that no longer belong to any expected file.

    That happens when the model was updated on Hugging Face between two attempts, or when a
    partial file is larger than the file it should become. Returns the bytes freed.
    """
    expected: dict[str, int] = {}
    for spec in files:
        for key in spec.keys:
            expected[key] = spec.size
    blobs_dir = repo_dir / "blobs"
    freed = 0
    for key, size in _part_sizes(blobs_dir).items():
        if key in expected and (expected[key] <= 0 or size <= expected[key]):
            continue
        try:
            (blobs_dir / (key + PART_SUFFIX)).unlink()
            freed += size
        except OSError:
            pass
    return freed


def write_ref_main(repo_dir: pathlib.Path, commit_hash: str) -> None:
    """Record which snapshot `main` points to, exactly like huggingface_hub does.

    Without it a finished model can only be found while online, because loaders ask for
    "main" and need the network to learn which snapshot that is.
    """
    ref_path = repo_dir / "refs" / "main"
    try:
        if ref_path.exists() and ref_path.read_text(encoding="utf-8") == commit_hash:
            return
        ref_path.parent.mkdir(parents=True, exist_ok=True)
        tmp_path = ref_path.with_name(f"main.{os.getpid()}.tmp")
        tmp_path.write_text(commit_hash, encoding="utf-8")
        os.replace(tmp_path, ref_path)
    except OSError:
        pass


class ProgressTracker:
    """Thread-safe monotonic progress aggregator combining tqdm deltas + disk ground truth.

    Two numbers are tracked on purpose:
      * live bytes  - what the progress bar shows while downloading (never goes backwards);
      * saved bytes - what is on disk in a form Resume can continue from.
    They are equal for files fetched by the resumable path. They differ only for files that
    huggingface_hub fetches itself, whose in-flight bytes are lost when the download stops.
    """

    def __init__(
        self,
        repo_id: str,
        repo_dir: pathlib.Path,
        commit_hash: str,
        files: Sequence[RepoFileSpec],
        initial_bytes: int,
        initial_files: int,
        resuming: bool,
        emit_fn=emit_event,
        persist_state: bool = True,
    ) -> None:
        self.repo_id = repo_id
        self.repo_dir = repo_dir
        self.commit_hash = commit_hash
        self.files = list(files)
        self.total_bytes = sum(f.size for f in files)
        self.total_files = len(files)
        self.initial_bytes = min(initial_bytes, self.total_bytes) if self.total_bytes > 0 else initial_bytes
        self.completed_files = initial_files
        self.resuming = resuming
        self._emit = emit_fn
        self._persist_state = persist_state

        self._lock = threading.Lock()
        self._closed = False
        # huggingface_hub's snapshot_download updates two aggregate bars for every chunk:
        # "Downloading bytes" (transfer) and "Reconstructing" (flush to disk). Keep them
        # separate and take max() instead of summing so progress never doubles to 100% at 50%.
        self._has_transfer = False
        self._has_reconstruct = False
        self._transfer_delta = 0
        self._reconstruct_delta = 0
        self._file_delta = 0
        # Bytes on disk when huggingface_hub's own transfer started; its tqdm deltas add to this.
        self._hub_base_bytes = self.initial_bytes
        self._saved_bytes = self.initial_bytes
        self._high_water_bytes = self.initial_bytes
        self._verifying_count = 0
        self._status_message: str | None = None
        self._last_emit_time = 0.0
        self._last_emit_percent = -1.0
        self._last_emit_message: str | None = None
        self._last_persist_time = 0.0
        self._samples: deque[tuple[float, int]] = deque(maxlen=64)
        self._samples.append((time.monotonic(), self.initial_bytes))

    def _compute_percent_locked(self, downloaded: int, completed_files: int, allow_100: bool) -> float:
        return percent_of(downloaded, self.total_bytes, completed_files, self.total_files, allow_100)

    def _compute_speed_eta_locked(self, now: float, downloaded: int) -> tuple[int, int | None]:
        self._samples.append((now, downloaded))
        while len(self._samples) > 2 and (now - self._samples[0][0]) > 8.0:
            self._samples.popleft()
        t0, b0 = self._samples[0]
        dt = now - t0
        db = downloaded - b0
        if dt < 0.35 or db <= 0:
            return 0, None
        speed = int(db / dt)
        if speed < 1024 or self.total_bytes <= downloaded:
            return speed, None
        eta = int((self.total_bytes - downloaded) / speed)
        return speed, eta

    def _active_message_locked(self) -> str | None:
        if self._status_message:
            return self._status_message
        if self._verifying_count > 0:
            # Show "Verifying" once the large weight files are already on disk (the tail pause).
            tail_floor = max(0, self.total_bytes - RESUMABLE_MIN_BYTES)
            if self.total_bytes == 0 or self._high_water_bytes >= tail_floor:
                return "Verifying downloaded files…"
        return None

    def _progress_event_locked(self, now: float, pct: float, *, reset: bool = False) -> dict:
        speed, eta = self._compute_speed_eta_locked(now, self._high_water_bytes)
        msg = self._active_message_locked()
        self._last_emit_time = now
        self._last_emit_percent = pct
        self._last_emit_message = msg
        payload: dict = {
            "event": "progress",
            "repo": self.repo_id,
            "percent": pct,
            "downloaded_bytes": self._high_water_bytes,
            "total_bytes": self.total_bytes,
            "completed_files": self.completed_files,
            "total_files": self.total_files,
            "speed_bps": speed,
            "eta_sec": eta,
            "resuming": self.resuming,
        }
        if msg:
            payload["message"] = msg
        if reset:
            payload["reset"] = True
        return payload

    def set_verifying(self, active: bool) -> None:
        """Track how many worker threads are currently hashing a finished file."""
        with self._lock:
            self._verifying_count = max(0, self._verifying_count + (1 if active else -1))

    def on_file_retrying(self, message: str = "Re-downloading a damaged file…") -> None:
        """Drop progress back to what remains on disk after deleting a corrupt or oversized part."""
        disk_bytes, done_files, _ = scan_repo_progress(self.repo_dir, self.commit_hash, self.files)
        now = time.monotonic()
        with self._lock:
            self._saved_bytes = disk_bytes
            self.completed_files = min(self.completed_files, done_files)
            capped_disk = min(disk_bytes, max(0, self.total_bytes - 1)) if self.total_bytes > 0 else disk_bytes
            self._high_water_bytes = capped_disk
            self._status_message = message
            self._samples.clear()
            self._samples.append((now, capped_disk))
            pct = self._compute_percent_locked(self._high_water_bytes, self.completed_files, allow_100=False)
            event_payload = self._progress_event_locked(now, pct, reset=True)
            state_payload = self._make_state_dict_locked("in_progress", None) if self._persist_state else None
            if state_payload is not None:
                self._last_persist_time = now
        self._publish(state_payload, event_payload)

    def begin_hub_transfer(self, message: str | None = None) -> None:
        """Call right before huggingface_hub starts transferring files itself."""
        disk_bytes, done_files, _ = scan_repo_progress(self.repo_dir, self.commit_hash, self.files)
        now = time.monotonic()
        event_payload = None
        with self._lock:
            self._saved_bytes = disk_bytes
            self._hub_base_bytes = disk_bytes
            self._has_transfer = False
            self._has_reconstruct = False
            self._transfer_delta = 0
            self._reconstruct_delta = 0
            self._file_delta = 0
            self._status_message = message
            if done_files > self.completed_files:
                self.completed_files = done_files
            if message and message != self._last_emit_message:
                pct = self._compute_percent_locked(self._high_water_bytes, self.completed_files, allow_100=False)
                event_payload = self._progress_event_locked(now, pct)
        self._publish(None, event_payload)

    def on_tqdm_delta(
        self,
        delta: int,
        is_aggregate: bool = False,
        is_bytes: bool = True,
        kind: str | None = None,
    ) -> None:
        if not is_bytes or delta == 0:
            return
        bucket = kind if kind is not None else ("transfer" if is_aggregate else "file")
        now = time.monotonic()
        event_payload = None
        state_payload = None

        with self._lock:
            if bucket == "transfer":
                self._has_transfer = True
                self._transfer_delta = max(0, self._transfer_delta + delta)
            elif bucket == "reconstruct":
                self._has_reconstruct = True
                self._reconstruct_delta = max(0, self._reconstruct_delta + delta)
            else:
                self._file_delta = max(0, self._file_delta + delta)
            if self._has_transfer or self._has_reconstruct:
                session_delta = max(self._transfer_delta, self._reconstruct_delta)
            else:
                session_delta = self._file_delta
            est = self._hub_base_bytes + session_delta
            if self.total_bytes > 0:
                est = min(est, max(0, self.total_bytes - 1))
            rolled_back = False
            if delta < 0 and est < self._high_water_bytes:
                # huggingface_hub rolls back the bar when a server ignores Range and restarts from 0.
                self._high_water_bytes = est
                self._samples.clear()
                self._samples.append((now, est))
                rolled_back = True
            elif est > self._high_water_bytes:
                self._high_water_bytes = est
            pct = self._compute_percent_locked(self._high_water_bytes, self.completed_files, allow_100=False)
            if rolled_back or (now - self._last_emit_time) >= 0.25 or (pct - self._last_emit_percent) >= 0.5:
                event_payload = self._progress_event_locked(now, pct, reset=rolled_back)
                if self._persist_state and (now - self._last_persist_time) >= 2.0:
                    self._last_persist_time = now
                    state_payload = self._make_state_dict_locked("in_progress", None)

        self._publish(state_payload, event_payload)

    def poll_disk(self, force_emit: bool = False) -> None:
        disk_bytes, done_files, _ = scan_repo_progress(self.repo_dir, self.commit_hash, self.files)
        now = time.monotonic()
        event_payload = None
        state_payload = None

        with self._lock:
            self._saved_bytes = disk_bytes
            if done_files > self.completed_files:
                self.completed_files = done_files
                if self._status_message and self._status_message.startswith(("Re-downloading", "Restarting")):
                    self._status_message = None
            capped_disk = min(disk_bytes, max(0, self.total_bytes - 1)) if self.total_bytes > 0 else disk_bytes
            if capped_disk > self._high_water_bytes:
                self._high_water_bytes = capped_disk
            pct = self._compute_percent_locked(self._high_water_bytes, self.completed_files, allow_100=False)
            msg = self._active_message_locked()
            msg_changed = msg != self._last_emit_message
            if force_emit or msg_changed or (now - self._last_emit_time) >= 0.25 or (pct - self._last_emit_percent) >= 0.5:
                event_payload = self._progress_event_locked(now, pct)
                if self._persist_state and (force_emit or (now - self._last_persist_time) >= 2.0):
                    self._last_persist_time = now
                    state_payload = self._make_state_dict_locked("in_progress", None)

        self._publish(state_payload, event_payload)

    def _publish(self, state_payload: dict | None, event_payload: dict | None) -> None:
        if state_payload is not None:
            with _STATE_LOCK:
                if not self._closed:
                    try:
                        write_state_atomic(self.repo_dir, state_payload)
                    except OSError:
                        pass
        if event_payload is not None and not self._closed:
            self._emit(event_payload)

    def close(self) -> None:
        """Stop writing "in progress" updates, so the final state written next is the one that stays."""
        with _STATE_LOCK:
            self._closed = True

    def _make_state_dict_locked(self, status: str, error_message: str | None) -> dict:
        return build_state(
            self.repo_id,
            self.commit_hash,
            self.files,
            status,
            self._saved_bytes,
            self.completed_files,
            error_message,
        )

    def snapshot_status(self) -> tuple[int, int, float]:
        """What is really saved right now: `(saved_bytes, completed_files, percent)`."""
        return saved_status(self.repo_dir, self.commit_hash, self.files)


def saved_status(
    repo_dir: pathlib.Path,
    commit_hash: str,
    files: Sequence[RepoFileSpec],
) -> tuple[int, int, float]:
    """Read from disk what Resume would start from: `(saved_bytes, completed_files, percent)`."""
    saved, done_files, _ = scan_repo_progress(repo_dir, commit_hash, files)
    total_bytes = sum(f.size for f in files)
    if total_bytes > 0:
        saved = min(saved, max(0, total_bytes - 1))
    pct = percent_of(saved, total_bytes, done_files, len(files), allow_100=False)
    return saved, done_files, pct


def record_stopped(
    repo_id: str,
    repo_dir: pathlib.Path,
    commit_hash: str,
    files: Sequence[RepoFileSpec],
    event: str,
    code: str,
    message: str,
) -> dict:
    """Persist "not finished" with the honest saved amount and return the matching event payload."""
    saved_bytes, done_files, pct = saved_status(repo_dir, commit_hash, files)
    try:
        write_state_atomic(
            repo_dir,
            build_state(repo_id, commit_hash, files, "incomplete", saved_bytes, done_files, message),
        )
    except OSError:
        pass
    payload = {
        "event": event,
        "repo": repo_id,
        "percent": pct,
        "downloaded_bytes": saved_bytes,
        "total_bytes": sum(f.size for f in files),
        "completed_files": done_files,
        "total_files": len(files),
        "message": message,
    }
    if event == "error":
        payload["code"] = code
    return payload


class StopController:
    """Turns Pause (SIGTERM), Ctrl-C, or the app quitting into one clean, immediate stop.

    A dedicated thread does the work so that it never has to wait for the main thread or for
    download threads that are busy inside multi-GB transfers.
    """

    def __init__(self, on_stop, watch_parent: bool, parent_pid: int | None = None) -> None:
        self._on_stop = on_stop
        self._watch_parent = watch_parent
        # The caller passes the parent it had when it started, so an app that quit while the
        # file list was still being fetched is noticed as well.
        self._parent_pid = os.getppid() if parent_pid is None else parent_pid
        self._done = threading.Event()
        self._prev_handlers: dict[int, object] = {}
        self._prev_wakeup_fd: int | None = None
        self._read_fd, self._write_fd = os.pipe()
        os.set_blocking(self._write_fd, False)
        self._thread = threading.Thread(target=self._loop, name="studio-dl-stop", daemon=True)

    def _handle_signal(self, signum, frame) -> None:
        # The wakeup descriptor already carries the signal; this is only a fallback.
        try:
            os.write(self._write_fd, bytes([signum & 0xFF]))
        except OSError:
            pass

    def install(self) -> None:
        """Must be called from the main thread."""
        for name in ("SIGTERM", "SIGINT", "SIGHUP"):
            signum = getattr(signal, name, None)
            if signum is None:
                continue
            try:
                self._prev_handlers[signum] = signal.signal(signum, self._handle_signal)
            except (OSError, ValueError):
                pass
        try:
            # Written by the interpreter the instant a signal arrives, even while the main
            # thread is blocked, so the stop thread wakes up without delay.
            self._prev_wakeup_fd = signal.set_wakeup_fd(self._write_fd, warn_on_full_buffer=False)
        except (OSError, ValueError):
            self._prev_wakeup_fd = None
        self._thread.start()

    def uninstall(self) -> None:
        self._done.set()
        if self._prev_wakeup_fd is not None:
            try:
                signal.set_wakeup_fd(self._prev_wakeup_fd)
            except (OSError, ValueError):
                pass
        for signum, previous in self._prev_handlers.items():
            try:
                signal.signal(signum, previous)  # type: ignore[arg-type]
            except (OSError, ValueError, TypeError):
                pass
        try:
            os.write(self._write_fd, b"\x00")
        except OSError:
            pass
        if self._thread.is_alive():
            self._thread.join(timeout=2.0)
        for fd in (self._read_fd, self._write_fd):
            try:
                os.close(fd)
            except OSError:
                pass

    def _loop(self) -> None:
        while True:
            try:
                ready, _, _ = select.select([self._read_fd], [], [], 1.0)
            except (OSError, ValueError):
                return
            if self._done.is_set():
                return
            reason = None
            if ready:
                try:
                    data = os.read(self._read_fd, 64)
                except OSError:
                    return
                if self._done.is_set() or not data:
                    return
                reason = "signal"
            elif self._watch_parent and os.getppid() != self._parent_pid:
                reason = "parent_gone"  # The app quit or crashed: stop instead of running unseen.
            elif _STDOUT_BROKEN.is_set():
                reason = "pipe_closed"
            if reason is not None:
                try:
                    self._on_stop(reason)
                finally:
                    os._exit(130)


def _classify_tqdm_bar(name: str, desc: str) -> str:
    """Distinguish huggingface_hub's aggregate transfer bar, reconstruction bar, and per-file bars."""
    name_l = name.lower()
    desc_l = desc.lower()
    if "transfer" in name_l or "downloading bytes" in desc_l:
        return "transfer"
    if "reconstructing" in desc_l or name_l == "huggingface_hub.snapshot_download":
        return "reconstruct"
    return "file"


def make_silent_tqdm_class(tracker: ProgressTracker | None):
    """Build a tqdm-compatible class that feeds bytes to `tracker` with zero terminal output.

    With `tracker=None` the class only swallows output (used where progress is read from disk).
    """
    try:
        from tqdm import tqdm as BaseTqdm  # type: ignore
    except ImportError:
        BaseTqdm = None

    def report(delta: int, kind: str, is_bytes: bool) -> None:
        if tracker is not None:
            tracker.on_tqdm_delta(delta, is_aggregate=(kind != "file"), is_bytes=is_bytes, kind=kind)

    if BaseTqdm is not None:
        _base_params = inspect.signature(BaseTqdm.__init__).parameters
        _accepts_var_kw = any(p.kind == inspect.Parameter.VAR_KEYWORD for p in _base_params.values())

        class _StudioTqdm(BaseTqdm):  # type: ignore[misc]
            def __init__(self, *args, **kwargs):
                self._studio_name = str(kwargs.pop("name", "") or "")
                kwargs.pop("log_level", None)
                kwargs["file"] = io.StringIO()
                kwargs["disable"] = False
                kwargs["leave"] = False
                kwargs["mininterval"] = 0.05
                if not _accepts_var_kw:
                    kwargs = {k: v for k, v in kwargs.items() if k in _base_params}
                super().__init__(*args, **kwargs)
                desc = str(getattr(self, "desc", "") or "")
                desc_l = desc.lower()
                unit = str(getattr(self, "unit", "") or "")
                unit_scale = bool(getattr(self, "unit_scale", False))
                self._studio_is_bytes = (unit.upper() == "B" or unit_scale) and ("fetching" not in desc_l)
                self._studio_bar_kind = _classify_tqdm_bar(self._studio_name, desc)

            def display(self, *args, **kwargs):
                return None

            def refresh(self, *args, **kwargs):
                return True

            def update(self, n=1):
                res = super().update(n)
                try:
                    delta = int(n or 0)
                except (TypeError, ValueError):
                    delta = 0
                if delta != 0:
                    report(delta, self._studio_bar_kind, self._studio_is_bytes)
                return res

        return _StudioTqdm

    # Fallback minimal duck-typed tqdm (never prints).
    class _FallbackTqdm:
        _lock = threading.RLock()

        def __init__(self, iterable=None, *args, **kwargs):
            self.iterable = iterable
            self.n = int(kwargs.get("initial") or 0)
            self.total = kwargs.get("total")
            self.desc = str(kwargs.get("desc") or "")
            self.unit = str(kwargs.get("unit") or "")
            self.unit_scale = bool(kwargs.get("unit_scale", False))
            self.disable = False
            name = str(kwargs.get("name") or "")
            desc_l = self.desc.lower()
            self._studio_is_bytes = (self.unit.upper() == "B" or self.unit_scale) and ("fetching" not in desc_l)
            self._studio_bar_kind = _classify_tqdm_bar(name, self.desc)

        @classmethod
        def get_lock(cls):
            return cls._lock

        @classmethod
        def set_lock(cls, lock):
            cls._lock = lock

        def update(self, n=1):
            delta = int(n or 0)
            self.n += delta
            if delta != 0:
                report(delta, self._studio_bar_kind, self._studio_is_bytes)

        def set_description(self, desc=None, refresh=True):
            if desc is not None:
                self.desc = str(desc)

        def set_postfix(self, *args, **kwargs):
            pass

        def refresh(self, *args, **kwargs):
            pass

        def display(self, *args, **kwargs):
            pass

        def clear(self, *args, **kwargs):
            pass

        def reset(self, total=None):
            self.n = 0
            if total is not None:
                self.total = total

        def close(self):
            pass

        def __enter__(self):
            return self

        def __exit__(self, *args):
            self.close()

        def __iter__(self):
            if self.iterable is None:
                return iter(())
            for item in self.iterable:
                yield item
                self.update(1)

    return _FallbackTqdm


def _silence_loggers() -> None:
    for name in ("huggingface_hub", "urllib3", "httpx", "httpx2", "httpcore", "requests", "filelock", "hf_xet"):
        logger = logging.getLogger(name)
        logger.setLevel(logging.CRITICAL)
        logger.propagate = False


def load_resumable_api():
    """Collect the few huggingface_hub helpers the resumable path builds on.

    Raises `ResumableUnavailable` when the installed version does not offer them; the caller
    then lets huggingface_hub download everything by itself (finished files are still kept).
    """
    try:
        from huggingface_hub import constants, get_hf_file_metadata, hf_hub_url  # type: ignore
        from huggingface_hub.file_download import http_get  # type: ignore
        from huggingface_hub.utils import build_hf_headers  # type: ignore
    except Exception as exc:  # ImportError or anything a partial install throws
        raise ResumableUnavailable(str(exc)) from None

    try:
        params = set(inspect.signature(http_get).parameters)
    except (TypeError, ValueError) as exc:
        raise ResumableUnavailable(str(exc)) from None
    if not {"resume_size", "headers", "expected_size"} <= params:
        raise ResumableUnavailable("http_get cannot resume")

    try:
        # Write (and report) in 1 MB steps instead of 10 MB so progress stays smooth on slow links.
        if int(getattr(constants, "DOWNLOAD_CHUNK_SIZE", 0)) > 1024 * 1024:
            constants.DOWNLOAD_CHUNK_SIZE = 1024 * 1024
    except Exception:
        pass

    extra: dict = {}
    if "tqdm_class" in params:
        extra["tqdm_class"] = make_silent_tqdm_class(None)

    def shared_store_has(meta, hub_dir: pathlib.Path, size: int) -> bool:
        """True when huggingface_hub already holds this exact content for another model."""
        try:
            from huggingface_hub.utils._shared_blobs import has_shared_blob  # type: ignore

            file_hash = getattr(getattr(meta, "xet_file_data", None), "file_hash", None)
            if not file_hash:
                return False
            return bool(has_shared_blob(xet_hash=file_hash, cache_dir=str(hub_dir), expected_size=size))
        except Exception:
            return False

    return types.SimpleNamespace(
        hf_hub_url=hf_hub_url,
        get_hf_file_metadata=get_hf_file_metadata,
        http_get=http_get,
        build_hf_headers=build_hf_headers,
        http_get_extra=extra,
        pass_filename="displayed_filename" in params,
        max_http_size=int(getattr(constants, "MAX_HTTP_DOWNLOAD_SIZE", 50 * 1000 * 1000 * 1000)),
        shared_store_has=shared_store_has,
    )


def _digest_of(path: pathlib.Path, digest) -> str:
    with open(path, "rb") as handle:
        while True:
            block = handle.read(8 * 1024 * 1024)
            if not block:
                break
            digest.update(block)
    return digest.hexdigest()


def file_matches_checksum(path: pathlib.Path, spec: RepoFileSpec) -> bool:
    """Check a finished file against the checksum Hugging Face publishes for it.

    Large (LFS) files publish a sha256; plain git files are identified by their git blob id,
    which is a sha1 over a short header plus the content. True when there is nothing to check.
    """
    if spec.sha256:
        return _digest_of(path, hashlib.sha256()) == spec.sha256.lower()
    if spec.blob_id and len(spec.blob_id) == 40:
        header = b"blob " + str(_file_size_safe(path)).encode("ascii") + b"\0"
        return _digest_of(path, hashlib.sha1(header)) == spec.blob_id.lower()
    return True


_RETRYABLE_CODES = {"network", "rate_limit", "server", "not_completed"}


def _normalize_etag(raw: object) -> str | None:
    """Strip optional HTTP weak/quote wrappers (e.g. `W/"abc"` -> `abc`) from a metadata ETag."""
    if not isinstance(raw, str):
        return None
    etag = raw.strip()
    if etag.startswith(("W/", "w/")):
        etag = etag[2:].strip()
    if len(etag) >= 2 and etag[0] == etag[-1] == '"':
        etag = etag[1:-1].strip()
    return etag or None


def fetch_file_resumable(
    api,
    repo_id: str,
    commit_hash: str,
    repo_dir: pathlib.Path,
    hub_dir: pathlib.Path,
    spec: RepoFileSpec,
    token: str | None,
    sleep_fn=time.sleep,
    tracker: ProgressTracker | None = None,
) -> str:
    """Fetch one large file so that an interrupted transfer continues where it stopped.

    The bytes go to `blobs/<etag>.studio-part` (append-only). When the file is whole and
    matches its published checksum it is renamed to `blobs/<etag>`, which is exactly where
    huggingface_hub expects a finished blob, so it only has to link it afterwards.

    Returns "done" (fetched), "present" (already there) or "skipped" (left to huggingface_hub).
    """
    blobs_dir = repo_dir / "blobs"
    blobs_dir.mkdir(parents=True, exist_ok=True)
    url = api.hf_hub_url(repo_id=repo_id, filename=spec.rfilename, revision=commit_hash)

    def parts_total() -> int:
        return sum(_file_size_safe(blobs_dir / (key + PART_SUFFIX)) for key in spec.keys)

    stalled_attempts = 0
    link_refreshes = 0
    refetched_after_damage = False

    while True:
        before = parts_total()
        transferring = False
        try:
            meta = api.get_hf_file_metadata(url=url, token=token)
            etag = _normalize_etag(getattr(meta, "etag", None))
            size = getattr(meta, "size", None)
            if not etag or etag not in spec.keys or not isinstance(size, int) or size <= 0:
                return "skipped"
            if spec.size > 0 and size != spec.size:
                return "skipped"

            blob = blobs_dir / etag
            if blob.exists() and _file_size_safe(blob) == size:
                return "present"
            if api.shared_store_has(meta, hub_dir, size):
                return "present"

            part = blobs_dir / (etag + PART_SUFFIX)
            have = _file_size_safe(part)
            if have > size:
                part.unlink()
                have = 0
                if tracker is not None:
                    tracker.on_file_retrying("Restarting an incomplete file…")

            if have < size:
                headers = dict(api.build_hf_headers(token=token))
                target = url
                location = getattr(meta, "location", None)
                if getattr(meta, "xet_file_data", None) is None and location and location != url:
                    # Same rule as huggingface_hub: fetch straight from the CDN it pointed to,
                    # and never send the account token to a different host.
                    target = location
                    if urlparse(location).netloc != urlparse(url).netloc:
                        headers = {k: v for k, v in headers.items() if k.lower() != "authorization"}
                extra = dict(api.http_get_extra)
                if api.pass_filename:
                    extra["displayed_filename"] = spec.rfilename
                transferring = True
                with open(part, "ab") as handle:
                    api.http_get(target, handle, resume_size=have, headers=headers, expected_size=size, **extra)
                transferring = False

            final = _file_size_safe(part)
            if final != size:
                raise OSError(f"Consistency check failed: {spec.rfilename} has {final} of {size} bytes")

            # Every large file is checked against its published checksum before it counts as
            # downloaded, whether it arrived in one go or was stitched together over several
            # attempts. One that does not match is useless: throw it away and fetch it once
            # more from the start before giving up.
            if tracker is not None:
                tracker.set_verifying(True)
            try:
                checksum_ok = file_matches_checksum(part, spec)
            finally:
                if tracker is not None:
                    tracker.set_verifying(False)
            if not checksum_ok:
                part.unlink()
                if refetched_after_damage:
                    raise DamagedFileError(spec.rfilename)
                refetched_after_damage = True
                if tracker is not None:
                    tracker.on_file_retrying("Re-downloading a damaged file…")
                continue

            os.replace(part, blob)
            return "done"
        except DamagedFileError:
            raise
        except Exception as exc:
            code = classify_error(exc)[0]
            if parts_total() > before:
                stalled_attempts = 0  # New bytes arrived, so the connection is alive: keep going.
                link_refreshes = 0
            if code in ("gated", "auth", "not_found") and transferring and link_refreshes < 3:
                # Access was just confirmed for this attempt, so this is an expired download
                # link (they are only valid for a while). Ask for a fresh one and continue.
                link_refreshes += 1
                continue
            if code not in _RETRYABLE_CODES:
                raise
            limit = 2 if code == "not_completed" else len(RETRY_DELAYS_SEC)
            if stalled_attempts >= limit:
                raise
            sleep_fn(RETRY_DELAYS_SEC[min(stalled_attempts, len(RETRY_DELAYS_SEC) - 1)])
            stalled_attempts += 1


def run_resumable_phase(
    api,
    repo_id: str,
    commit_hash: str,
    repo_dir: pathlib.Path,
    hub_dir: pathlib.Path,
    files: Sequence[RepoFileSpec],
    token: str | None,
    workers: int = RESUMABLE_WORKERS,
    sleep_fn=time.sleep,
    tracker: ProgressTracker | None = None,
) -> dict[str, str]:
    """Fetch every large unfinished file through the resumable path, a few at a time.

    Raises the first error. The caller then has to end the process, because the other
    transfers cannot be cancelled mid-file.
    """
    snapshot_dir = repo_dir / "snapshots" / commit_hash
    targets = [
        spec
        for spec in files
        if RESUMABLE_MIN_BYTES <= spec.size <= api.max_http_size
        and spec.keys
        and not (
            (snapshot_dir / spec.rfilename).exists()
            and _size_matches(_file_size_safe(snapshot_dir / spec.rfilename), spec.size)
        )
    ]
    results: dict[str, str] = {}
    if not targets:
        return results

    pool = ThreadPoolExecutor(max_workers=max(1, min(workers, len(targets))), thread_name_prefix="studio-dl")
    try:
        futures = {
            pool.submit(
                fetch_file_resumable, api, repo_id, commit_hash, repo_dir, hub_dir, spec, token, sleep_fn, tracker
            ): spec
            for spec in targets
        }
        for future in as_completed(futures):
            results[futures[future].rfilename] = future.result()
    except BaseException:
        pool.shutdown(wait=False, cancel_futures=True)
        raise
    pool.shutdown(wait=True)
    return results


def parts_not_used(repo_id: str | None, names: Sequence[str]) -> set[str]:
    """The files of this repo that the app never loads (empty for an ordinary repo)."""
    patterns = REPO_PARTS_NOT_USED.get((repo_id or "").strip().lower())
    if not patterns:
        return set()
    skipped = {name for name in names if any(fnmatch.fnmatch(name, pat) for pat in patterns)}
    if any(fnmatch.fnmatch(name, _LTX23_NEWER_FAST_MODEL) for name in names):
        skipped |= {name for name in names if name == _LTX23_OLDER_FAST_MODEL}
    return skipped


def _list_repo_files(info, repo_id: str | None = None) -> list[RepoFileSpec]:
    """The files to download: everything in the repo except formats the app cannot use and,
    for a pack the app uses only part of, the parts it never loads."""
    names = [getattr(sib, "rfilename", None) for sib in getattr(info, "siblings", None) or []]
    unused = parts_not_used(repo_id, [name for name in names if name])
    files: list[RepoFileSpec] = []
    for sib in getattr(info, "siblings", None) or []:
        rfilename = getattr(sib, "rfilename", None)
        if not rfilename or should_ignore_file(rfilename) or rfilename in unused:
            continue
        lfs = getattr(sib, "lfs", None)
        lfs_size = getattr(lfs, "size", None) if lfs is not None else None
        raw_size = getattr(sib, "size", None)
        size = int(lfs_size if lfs_size is not None else (raw_size or 0))
        sha256 = getattr(lfs, "sha256", None) if lfs is not None else None
        blob_id = getattr(sib, "blob_id", None)
        files.append(RepoFileSpec(rfilename=rfilename, size=size, sha256=sha256, blob_id=blob_id))
    return files


def fetch_repo_info(api, repo_id: str, emit, sleep_fn=time.sleep):
    """Ask Hugging Face which files the model has, with a time limit and two more tries.

    Only connection trouble is retried; "not found", "access required" and similar answers
    are final and are raised at once.
    """
    attempt = 0
    while True:
        try:
            return api.repo_info(repo_id=repo_id, files_metadata=True, timeout=PREPARE_TIMEOUT_SEC)
        except Exception as exc:
            chain = _exception_chain(exc)
            retryable = classify_error(exc)[0] in ("network", "server") and not (
                _class_names(chain) & _OFFLINE_CLASSES  # offline mode was asked for: do not wait
            )
            if not retryable or attempt >= len(PREPARE_RETRY_DELAYS_SEC):
                raise
            emit({"event": "preparing", "repo": repo_id, "message": STILL_TRYING_MESSAGE})
            sleep_fn(PREPARE_RETRY_DELAYS_SEC[attempt])
            attempt += 1


def download_repo(repo_id: str, hf_home: pathlib.Path) -> int:
    """Download a Hugging Face model repo with clean progress events and strict verification."""
    parent_pid_at_start = os.getppid()
    _silence_loggers()
    os.environ["HF_HOME"] = str(hf_home)
    hub_dir = hf_home / "hub"
    hub_dir.mkdir(parents=True, exist_ok=True)
    token = (os.environ.get("HF_TOKEN") or "").strip() or None
    real_stdout = sys.stdout
    real_stderr = sys.stderr

    def emit(payload: dict) -> None:
        emit_event(payload, stream=real_stdout)

    emit({"event": "preparing", "repo": repo_id, "message": "Checking model files…"})

    try:
        from huggingface_hub import HfApi, snapshot_download  # type: ignore
    except ImportError as exc:
        code, msg = classify_error(exc)
        emit({"event": "error", "repo": repo_id, "code": code, "message": msg})
        return 1

    # 1. Inspect repository metadata to get exact file list, commit SHA, and total byte size.
    try:
        api = HfApi(token=token)
        info = fetch_repo_info(api, repo_id, emit)
    except Exception as exc:
        code, msg = classify_error(exc)
        emit({"event": "error", "repo": repo_id, "code": code, "message": msg})
        return 1

    commit_hash = getattr(info, "sha", None) or "main"
    files = _list_repo_files(info, repo_id)

    if not files:
        emit({
            "event": "error",
            "repo": repo_id,
            "code": "not_found",
            "message": "No downloadable model files were found in this repository.",
        })
        return 1

    rdir = repo_cache_dir(hf_home, repo_id)
    total_bytes = sum(f.size for f in files)

    # 2. One downloader per model, then clear out what earlier interrupted attempts left behind.
    try:
        lock_fd = acquire_repo_lock(rdir)  # noqa: F841 - held until the process ends
    except Exception as exc:
        code, msg = classify_error(exc)
        emit({"event": "error", "repo": repo_id, "code": code, "message": msg})
        return 3 if code == "busy" else 1

    remove_orphan_temp_files(hub_dir, rdir)
    remove_stale_part_files(rdir, files)

    initial_bytes, initial_files, has_existing = scan_repo_progress(rdir, commit_hash, files)

    def announce_complete() -> int:
        remove_orphan_temp_files(hub_dir, rdir)
        write_ref_main(rdir, commit_hash)
        write_state_atomic(rdir, build_state(repo_id, commit_hash, files, "complete", total_bytes, len(files), None))
        emit({
            "event": "complete",
            "repo": repo_id,
            "total_bytes": total_bytes,
            "total_files": len(files),
        })
        return 0

    # Check if already completely cached before touching the network.
    already_ok, _ = verify_snapshot_complete(rdir, commit_hash, files)
    if already_ok:
        return announce_complete()

    tracker = ProgressTracker(
        repo_id=repo_id,
        repo_dir=rdir,
        commit_hash=commit_hash,
        files=files,
        initial_bytes=initial_bytes,
        initial_files=initial_files,
        resuming=has_existing,
        emit_fn=emit,
    )

    # Mark in-progress BEFORE starting transfer so partial files are never mistaken for complete.
    write_state_atomic(
        rdir, build_state(repo_id, commit_hash, files, "in_progress", initial_bytes, initial_files, None)
    )
    tracker.poll_disk(force_emit=True)

    stop_watcher = threading.Event()

    def stop_now(reason: str) -> None:
        """Pause: save the honest position, tell the app, and leave immediately."""
        stop_watcher.set()
        tracker.close()
        payload = record_stopped(repo_id, rdir, commit_hash, files, "paused", "paused", PAUSED_MESSAGE)
        finish_and_exit(payload, 130, real_stdout)

    def fail_now(exc: BaseException) -> None:
        stop_watcher.set()
        tracker.close()
        code, msg = classify_error(exc)
        payload = record_stopped(repo_id, rdir, commit_hash, files, "error", code, msg)
        finish_and_exit(payload, 1, real_stdout)

    keep_alive = (os.environ.get("STUDIO_DL_KEEP_ALIVE") or "").strip() == "1"
    stopper = StopController(
        stop_now,
        watch_parent=not keep_alive and not real_stdout.isatty(),
        parent_pid=parent_pid_at_start,
    )
    stopper.install()

    def _watcher_loop():
        while not stop_watcher.wait(0.3):
            try:
                tracker.poll_disk(force_emit=False)
            except Exception:
                pass  # One failed look at the disk must not freeze the progress bar for good.

    watcher = threading.Thread(target=_watcher_loop, daemon=True)
    watcher.start()

    try:
        # Redirect any stray prints inside huggingface_hub/hf_xet away from our JSON stdout stream.
        with open(os.devnull, "w") as devnull:
            try:
                sys.stdout = devnull
                sys.stderr = devnull

                # 3a. Large files: resumable, byte-accurate.
                resumable = True
                resumable_results: dict[str, str] = {}
                try:
                    resumable_api = load_resumable_api()
                except ResumableUnavailable:
                    resumable = False
                if resumable:
                    resumable_results = run_resumable_phase(
                        resumable_api, repo_id, commit_hash, rdir, hub_dir, files, token, tracker=tracker
                    )

                # 3b. huggingface_hub links the finished blobs and fetches the small files.
                large_files = [f for f in files if f.size >= RESUMABLE_MIN_BYTES]
                only_finishing = (
                    resumable
                    and bool(large_files)
                    and all(f.size <= resumable_api.max_http_size and bool(f.keys) for f in large_files)
                    and "skipped" not in resumable_results.values()
                )
                tracker.begin_hub_transfer(message="Finishing up…" if only_finishing else None)
                hub_kwargs = {
                    "repo_id": repo_id,
                    "revision": commit_hash,
                    "cache_dir": str(hub_dir),
                    "ignore_patterns": list(IGNORE_PATTERNS),
                    "token": token,
                    "tqdm_class": make_silent_tqdm_class(tracker),
                }
                if repo_id.strip().lower() in REPO_PARTS_NOT_USED:
                    # Only the files listed above: the rest of this pack is never loaded.
                    hub_kwargs["allow_patterns"] = [f.rfilename for f in files]
                if not resumable:
                    # Whole files restart after an interruption here, so keep few in flight.
                    hub_kwargs["max_workers"] = 2
                snapshot_download(**hub_kwargs)
            finally:
                sys.stdout = real_stdout
                sys.stderr = real_stderr
    except KeyboardInterrupt:
        stop_now("interrupt")
    except Exception as exc:
        fail_now(exc)
    finally:
        stop_watcher.set()
        watcher.join(timeout=1.0)
        tracker.close()
        stopper.uninstall()

    # 4. Strict post-download verification before marking complete!
    ok, _missing = verify_snapshot_complete(rdir, commit_hash, files)
    if not ok:
        payload = record_stopped(
            repo_id, rdir, commit_hash, files, "error", "not_completed", MISSING_FILES_MESSAGE
        )
        emit(payload)
        return 2

    return announce_complete()


def _selftest_pause_child(workdir: str) -> int:
    """(internal) Pretend to download so the self-test can exercise Pause and app-quit for real."""
    hf_home = pathlib.Path(workdir)
    repo_id = "selftest/pause-model"
    commit = "c0ffee"
    rdir = repo_cache_dir(hf_home, repo_id)
    files = [
        RepoFileSpec("config.json", size=120, blob_id="blob_cfg"),
        RepoFileSpec("model.safetensors", size=50_000_000, sha256="sha_weights"),
    ]
    snap = rdir / "snapshots" / commit
    blobs = rdir / "blobs"
    snap.mkdir(parents=True, exist_ok=True)
    blobs.mkdir(parents=True, exist_ok=True)
    (snap / "config.json").write_bytes(b"{" + b" " * 118 + b"}")
    part = blobs / ("sha_weights" + PART_SUFFIX)
    acquire_repo_lock(rdir)

    out = sys.stdout
    initial_bytes, initial_files, has_existing = scan_repo_progress(rdir, commit, files)
    tracker = ProgressTracker(
        repo_id, rdir, commit, files, initial_bytes, initial_files, has_existing,
        emit_fn=lambda payload: emit_event(payload, stream=out),
    )

    def stop_now(reason: str) -> None:
        tracker.close()
        payload = record_stopped(repo_id, rdir, commit, files, "paused", "paused", PAUSED_MESSAGE)
        finish_and_exit(payload, 130, out)

    stopper = StopController(stop_now, watch_parent=True)
    stopper.install()
    (hf_home / "ready").write_text("1", encoding="utf-8")
    deadline = time.monotonic() + 30.0
    while time.monotonic() < deadline:
        with open(part, "ab") as handle:
            handle.write(b"\x07" * 4096)
        tracker.poll_disk(force_emit=True)
        time.sleep(0.05)
    stopper.uninstall()
    return 0


def _selftest_events(output: str) -> list[dict]:
    events = []
    for line in output.splitlines():
        if line.startswith(EVENT_PREFIX):
            events.append(json.loads(line[len(EVENT_PREFIX):]))
    return events


def _selftest_pause_and_quit(script: str) -> str:
    """Run the real stop machinery in a child process: Pause (SIGTERM), then the app vanishing."""
    if fcntl is None or not hasattr(signal, "SIGTERM"):
        return "skipped (no POSIX signals)"

    # A. Pause button: SIGTERM must end the process at once with a `paused` event and honest state.
    with tempfile.TemporaryDirectory() as tmp:
        try:
            proc = subprocess.Popen(
                [sys.executable, "-u", script, "--selftest-pause-child", tmp],
                stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True,
            )
        except OSError as exc:
            return f"skipped (cannot start a child process: {exc})"
        first = proc.stdout.readline()
        assert first.startswith(EVENT_PREFIX), f"child did not start: {first!r}"
        time.sleep(0.3)
        started = time.monotonic()
        proc.send_signal(signal.SIGTERM)
        try:
            rest, _ = proc.communicate(timeout=10)
        except subprocess.TimeoutExpired:
            proc.kill()
            raise AssertionError("Pause did not stop the downloader within 10 seconds")
        took = time.monotonic() - started
        assert proc.returncode == 130, f"Pause exit code {proc.returncode}, output: {rest[-400:]!r}"
        assert took < 5.0, f"Pause took {took:.1f}s"
        events = _selftest_events(first + rest)
        assert events and events[-1]["event"] == "paused", f"last event was {events[-1] if events else None}"
        rdir = repo_cache_dir(pathlib.Path(tmp), "selftest/pause-model")
        state = json.loads((rdir / STATE_FILENAME).read_text(encoding="utf-8"))
        assert state["status"] == "incomplete", state
        on_disk = _file_size_safe(rdir / "blobs" / ("sha_weights" + PART_SUFFIX))
        assert on_disk > 0
        # The reported "saved" amount is what is really on disk (the child may write one more block).
        assert abs((120 + on_disk) - events[-1]["downloaded_bytes"]) <= 8192, (on_disk, events[-1])
        assert events[-1]["downloaded_bytes"] == state["downloaded_bytes"]
        # A second downloader for the same model is refused while one is running, allowed afterwards.
        fd = acquire_repo_lock(rdir)
        assert fd is not None
        try:
            acquire_repo_lock(rdir)
            raise AssertionError("second downloader was not refused")
        except RepoBusyError:
            pass
        os.close(fd)

    # B. App quits or crashes: the downloader must notice its parent is gone and stop by itself.
    with tempfile.TemporaryDirectory() as tmp:
        # The launcher plays the app: it starts the downloader, waits until it is up, then vanishes.
        launcher = (
            "import os, subprocess, sys, time\n"
            "subprocess.Popen([sys.executable, '-u', sys.argv[1], '--selftest-pause-child', sys.argv[2]])\n"
            "deadline = time.time() + 15\n"
            "while not os.path.exists(os.path.join(sys.argv[2], 'ready')) and time.time() < deadline:\n"
            "    time.sleep(0.05)\n"
        )
        middle = subprocess.Popen(
            [sys.executable, "-c", launcher, script, tmp],
            stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True,
        )
        try:
            output, _ = middle.communicate(timeout=20)
        except subprocess.TimeoutExpired:
            middle.kill()
            raise AssertionError("downloader kept running after the app that started it went away")
        events = _selftest_events(output)
        assert events and events[-1]["event"] == "paused", f"last event was {events[-1] if events else None}"
        rdir = repo_cache_dir(pathlib.Path(tmp), "selftest/pause-model")
        state = json.loads((rdir / STATE_FILENAME).read_text(encoding="utf-8"))
        assert state["status"] == "incomplete", state

    return "ok"


class _FakeHub:
    """Offline stand-in for the huggingface_hub calls the resumable path uses."""

    def __init__(self, payloads: dict[str, bytes], commit: str) -> None:
        self.payloads = payloads
        self.commit = commit
        self.requests: list[tuple[str, int]] = []
        self.drop_after: dict[str, list[int]] = {}
        self.http_errors: dict[str, list[tuple[int, Exception]]] = {}
        self.head_errors: dict[str, Exception] = {}
        self.etag_override: str | None = None
        self.http_get_extra: dict = {}
        self.pass_filename = True
        self.max_http_size = 50 * 1000 * 1000 * 1000

    def _name(self, url: str) -> str:
        return url.rsplit("/resolve/" + self.commit + "/", 1)[-1]

    def hf_hub_url(self, repo_id: str, filename: str, revision: str | None = None) -> str:
        return f"https://hub.test/{repo_id}/resolve/{revision}/{filename}"

    def get_hf_file_metadata(self, url: str, token=None):
        if self._name(url) in self.head_errors:
            raise self.head_errors[self._name(url)]
        data = self.payloads[self._name(url)]
        etag = self.etag_override or hashlib.sha256(data).hexdigest()
        return types.SimpleNamespace(etag=etag, size=len(data), location=url, xet_file_data=None)

    def build_hf_headers(self, token=None) -> dict:
        return {"authorization": f"Bearer {token}"} if token else {}

    def shared_store_has(self, meta, hub_dir, size) -> bool:
        return False

    def http_get(self, url, temp_file, *, resume_size=0, headers=None, expected_size=None, displayed_filename=None):
        name = self._name(url)
        data = self.payloads[name]
        self.requests.append((name, resume_size))
        errors = self.http_errors.get(name)
        if errors:
            count, error = errors.pop(0)
            temp_file.write(data[resume_size:resume_size + count])
            raise error
        plan = self.drop_after.get(name)
        if plan:
            count = plan.pop(0)
            temp_file.write(data[resume_size:resume_size + count])
            raise ConnectionError("simulated connection drop")
        temp_file.write(data[resume_size:])


def self_test() -> int:
    # 1. File pattern filtering
    assert should_ignore_file("pytorch_model.bin")
    assert should_ignore_file("weights/model.pt")
    assert should_ignore_file("model.onnx")
    assert not should_ignore_file("model-00001-of-00004.safetensors")
    assert not should_ignore_file("config.json")
    assert not should_ignore_file("tokenizer.json")

    # 1b. A pack the app uses only part of: the parts it never loads are left out.
    ltx_pack = [
        ("transformer-dev.safetensors", 11_322), ("transformer-distilled.safetensors", 11_322),
        ("transformer-distilled-1.1.safetensors", 11_322),
        ("ltx-2.3-22b-distilled-lora-384.safetensors", 7_606), ("ltx-2.3-22b-distilled-lora-384-1.1.safetensors", 7_606),
        ("connector.safetensors", 6_344), ("spatial_upscaler_x1_5_v1_0.safetensors", 1_090),
        ("spatial_upscaler_x1_5_v1_0_config.json", 1), ("spatial_upscaler_x2_v1_1.safetensors", 996),
        ("spatial_upscaler_x2_v1_1_config.json", 1), ("temporal_upscaler_x2_v1_0.safetensors", 262),
        ("temporal_upscaler_x2_v1_0_config.json", 1), ("vae_decoder.safetensors", 814), ("vae_encoder.safetensors", 638),
        ("vocoder.safetensors", 258), ("audio_vae.safetensors", 107), ("config.json", 1), ("embedded_config.json", 1),
        ("quantize_config.json", 1), ("split_model.json", 1), ("LICENSE", 1), ("README.md", 1),
    ]

    def fake_info(entries):
        return types.SimpleNamespace(sha="c0ffee", siblings=[
            types.SimpleNamespace(rfilename=name, size=size, lfs=None, blob_id=f"b{i}") for i, (name, size) in enumerate(entries)
        ])

    kept = {f.rfilename: f.size for f in _list_repo_files(fake_info(ltx_pack), "dgrauet/LTX-2.3-mlx-q4")}
    assert set(kept) == {
        "transformer-distilled-1.1.safetensors", "connector.safetensors", "spatial_upscaler_x2_v1_1.safetensors",
        "spatial_upscaler_x2_v1_1_config.json", "vae_decoder.safetensors", "vae_encoder.safetensors", "vocoder.safetensors",
        "audio_vae.safetensors", "config.json", "embedded_config.json", "quantize_config.json", "split_model.json",
        "LICENSE", "README.md",
    }, sorted(kept)
    assert sum(kept.values()) == 11_322 + 6_344 + 996 + 814 + 638 + 258 + 107 + 7, sum(kept.values())
    # Without a versioned fast model the plain one stays, so the pack always has one to load.
    older_only = [entry for entry in ltx_pack if entry[0] != "transformer-distilled-1.1.safetensors"]
    assert "transformer-distilled.safetensors" in {f.rfilename for f in _list_repo_files(fake_info(older_only), "dgrauet/ltx-2.3-mlx-q8")}
    # Any other repo is downloaded whole, as before.
    assert len(_list_repo_files(fake_info(ltx_pack), "someone/other-pack")) == len(ltx_pack)
    assert len(_list_repo_files(fake_info(ltx_pack))) == len(ltx_pack)
    assert parts_not_used("mlx-community/Qwen3-30B-A3B-4bit-DWQ", ["model.safetensors", "transformer-dev.safetensors"]) == set()

    # 2. Clean error classification (never tracebacks)
    c1, m1 = classify_error(RuntimeError("403 Client Error: Access to model is restricted (gated)"))
    assert c1 == "gated" and "HF_TOKEN" in m1
    c2, m2 = classify_error(RuntimeError("404 Client Error: RepositoryNotFoundError"))
    assert c2 == "not_found" and "not found" in m2.lower()
    c3, m3 = classify_error(ConnectionError("MaxRetryError: Temporary failure in name resolution"))
    assert c3 == "network" and "not completed" in m3.lower() and "Resume" in m3
    c4, m4 = classify_error(OSError(errno.ENOSPC, "No space left on device"))
    assert c4 == "disk_full" and "disk space" in m4.lower()
    c5, m5 = classify_error(RuntimeError("Some weird internal library traceback\n  File foo.py"))
    assert c5 == "not_completed" and "\n" not in m5 and "Traceback" not in m5

    # A misspelled model name must say "not found", even though Hugging Face's help text for
    # that error talks about gated repos. Real gated repos must still say "access required".
    class HfHubHTTPError(OSError):
        pass

    class RepositoryNotFoundError(HfHubHTTPError):
        pass

    class GatedRepoError(RepositoryNotFoundError):
        pass

    class ConnectError(Exception):
        pass

    not_found_text = (
        "401 Client Error. Repository Not Found for url: https://huggingface.co/api/models/x/y. "
        "If you are trying to access a private or gated repo, make sure you are authenticated."
    )
    assert classify_error(RepositoryNotFoundError(not_found_text))[0] == "not_found"
    assert classify_error(RuntimeError(not_found_text))[0] == "not_found"
    assert classify_error(GatedRepoError("401 Client Error. Access to model x/y is restricted."))[0] == "gated"
    assert classify_error(ConnectError("[Errno 61] Connection refused"))[0] == "network"
    assert classify_error(RuntimeError("[Errno 111] Connection refused"))[0] == "network"
    assert classify_error(RuntimeError("All connection attempts failed"))[0] == "network"
    wrapped = RuntimeError("download failed")
    wrapped.__cause__ = ConnectError("boom")
    assert classify_error(wrapped)[0] == "network"
    size_error = OSError("Consistency check failed: file should be of size 4040404 but has size 1404")
    assert classify_error(size_error)[0] == "network"
    assert classify_error(RepoBusyError("x"))[0] == "busy"
    assert classify_error(DamagedFileError("x"))[0] == "damaged"

    # The first request has a time limit and is retried on connection trouble only.
    class ReadTimeout(Exception):
        pass

    class OfflineModeIsEnabled(ConnectionError):
        pass

    class _FakeInfoApi:
        def __init__(self, outcomes):
            self.outcomes = list(outcomes)
            self.timeouts: list[float] = []

        def repo_info(self, repo_id, files_metadata=False, timeout=None):
            self.timeouts.append(timeout)
            outcome = self.outcomes.pop(0)
            if isinstance(outcome, BaseException):
                raise outcome
            return outcome

    notes: list[dict] = []
    waits: list[float] = []
    flaky = _FakeInfoApi([ReadTimeout("timed out"), ConnectError("refused"), "INFO"])
    assert fetch_repo_info(flaky, "a/b", notes.append, sleep_fn=waits.append) == "INFO"
    assert flaky.timeouts == [PREPARE_TIMEOUT_SEC] * 3 and waits == list(PREPARE_RETRY_DELAYS_SEC)
    assert [n["event"] for n in notes] == ["preparing", "preparing"] and notes[0]["message"] == STILL_TRYING_MESSAGE
    for final_answer in (RepositoryNotFoundError(not_found_text), OfflineModeIsEnabled("offline mode")):
        once = _FakeInfoApi([final_answer, "INFO"])
        try:
            fetch_repo_info(once, "a/b", notes.append, sleep_fn=waits.append)
            raise AssertionError("expected the answer to be final")
        except type(final_answer):
            pass
        assert len(once.timeouts) == 1, "a final answer must not be retried"
    dead = _FakeInfoApi([ReadTimeout("timed out")] * 5)
    try:
        fetch_repo_info(dead, "a/b", notes.append, sleep_fn=waits.append)
        raise AssertionError("expected the request to give up")
    except ReadTimeout as exc:
        assert classify_error(exc)[0] == "network"
    assert len(dead.timeouts) == 1 + len(PREPARE_RETRY_DELAYS_SEC)

    # 3. Disk progress & strict completion verification
    with tempfile.TemporaryDirectory() as tmp:
        hf_home = pathlib.Path(tmp)
        repo_id = "mlx-community/Test-Model-4bit"
        rdir = repo_cache_dir(hf_home, repo_id)
        commit = "deadbeef1234"
        snap = rdir / "snapshots" / commit
        blobs = rdir / "blobs"
        snap.mkdir(parents=True)
        blobs.mkdir(parents=True)

        files = [
            RepoFileSpec("config.json", size=120, blob_id="blob_cfg"),
            RepoFileSpec("model-00001.safetensors", size=4096, sha256="sha_shard1"),
            RepoFileSpec("model-00002.safetensors", size=4096, sha256="sha_shard2"),
        ]

        # Partial state: config done, shard1 half-downloaded by us (.studio-part), shard2 missing.
        # A huggingface_hub temp file (.incomplete) from a killed attempt is lying around too.
        (snap / "config.json").write_bytes(b"{" + b" " * 118 + b"}")
        (blobs / ("sha_shard1" + PART_SUFFIX)).write_bytes(b"\x00" * 2048)
        (blobs / "sha_shard2.1a2b3c4d.incomplete").write_bytes(b"\x00" * 3000)

        dl_bytes, done_files, has_any = scan_repo_progress(rdir, commit, files)
        assert has_any is True
        assert done_files == 1, f"Expected 1 done file, got {done_files}"
        # Only resumable bytes count: the abandoned .incomplete file is NOT progress.
        assert dl_bytes == 120 + 2048, f"Expected 2168 bytes, got {dl_bytes}"
        ok, missing = verify_snapshot_complete(rdir, commit, files)
        assert ok is False and len(missing) >= 2

        # Progress tracker monotonicity & non-double-counting (aggregate bar overrides per-file bars)
        events: list[dict] = []
        tracker = ProgressTracker(
            repo_id=repo_id,
            repo_dir=rdir,
            commit_hash=commit,
            files=files,
            initial_bytes=dl_bytes,
            initial_files=done_files,
            resuming=True,
            emit_fn=events.append,
            persist_state=False,
        )
        tracker.poll_disk(force_emit=True)
        assert events and 20.0 <= events[-1]["percent"] <= 35.0
        tracker.on_tqdm_delta(1024, is_aggregate=True, is_bytes=True)
        tracker.on_tqdm_delta(1024, is_aggregate=False, is_bytes=True)  # Must NOT double-count once aggregate exists
        assert tracker._high_water_bytes == dl_bytes + 1024

        # Dual aggregate bars from huggingface_hub.snapshot_download ("Downloading bytes" +
        # "Reconstructing") must NOT double-count 50% + 50% into 99.9%, and negative rollbacks
        # must drop the bar back honestly with reset=True.
        dual_events: list[dict] = []
        dual_dir = hf_home / "hub" / "models--selftest--dual"
        dual_dir.mkdir(parents=True, exist_ok=True)
        dual_files = [RepoFileSpec("big.safetensors", size=1000, sha256="deadbeef")]
        dual_tr = ProgressTracker(
            "selftest/dual", dual_dir, "sha", dual_files, 0, 0, False,
            emit_fn=dual_events.append, persist_state=False,
        )
        dual_tr.begin_hub_transfer()
        tqdm_cls = make_silent_tqdm_class(dual_tr)
        t_bar = tqdm_cls(name="huggingface_hub.snapshot_download.transfer", desc="Downloading bytes", total=1000, unit="B", unit_scale=True)
        r_bar = tqdm_cls(name="huggingface_hub.snapshot_download", desc="Reconstructing (incomplete total...)", total=1000, unit="B", unit_scale=True)
        t_bar.update(500)
        r_bar.update(500)
        assert dual_tr._high_water_bytes == 500, f"Dual bars double-counted: {dual_tr._high_water_bytes}"
        assert dual_events and dual_events[-1]["percent"] == 50.0, dual_events[-1]
        r_bar.update(-500)
        t_bar.update(-500)
        assert dual_tr._high_water_bytes == 0, f"Rollback ignored: {dual_tr._high_water_bytes}"
        assert dual_events[-1].get("reset") is True and dual_events[-1]["percent"] == 0.0, dual_events[-1]

        # Verifying label appears near completion; deleting a damaged part drops the bar back.
        dual_blobs = dual_dir / "blobs"
        dual_blobs.mkdir(parents=True, exist_ok=True)
        dual_part = dual_blobs / ("deadbeef" + PART_SUFFIX)
        dual_part.write_bytes(b"\x00" * 1000)
        dual_tr.set_verifying(True)
        dual_tr.poll_disk(force_emit=True)
        assert dual_events[-1].get("message") == "Verifying downloaded files…", dual_events[-1]
        dual_tr.set_verifying(False)
        dual_part.unlink()
        dual_tr.on_file_retrying("Re-downloading a damaged file…")
        assert dual_tr._high_water_bytes == 0
        assert dual_events[-1].get("reset") is True and dual_events[-1].get("message") == "Re-downloading a damaged file…", dual_events[-1]

        # Pausing reports what is really saved (2168 bytes), not the live bar position (3192).
        paused = record_stopped(repo_id, rdir, commit, files, "paused", "paused", PAUSED_MESSAGE)
        assert paused["event"] == "paused" and paused["downloaded_bytes"] == 120 + 2048, paused
        state = json.loads((rdir / STATE_FILENAME).read_text(encoding="utf-8"))
        assert state["status"] == "incomplete" and state["downloaded_bytes"] == 120 + 2048
        assert state["percent"] == paused["percent"] < 100.0
        assert tracker.snapshot_status()[0] == 120 + 2048

        # Housekeeping: the abandoned temp file goes, our resumable partial stays. A partial
        # that no longer matches any expected file (model was updated) goes too.
        (blobs / ("sha_old_revision" + PART_SUFFIX)).write_bytes(b"\x00" * 999)
        assert remove_orphan_temp_files(hf_home / "hub", rdir) == 3000
        assert remove_stale_part_files(rdir, files) == 999
        assert sorted(p.name for p in blobs.iterdir()) == ["sha_shard1" + PART_SUFFIX]

        # A temp file whose download lock is held by a live process is NOT touched.
        if fcntl is not None:
            locks = hf_home / "hub" / ".locks" / rdir.name
            locks.mkdir(parents=True)
            (blobs / "sha_shard2.9f8e7d6c.incomplete").write_bytes(b"\x00" * 10)
            holder = os.open(str(locks / "sha_shard2.lock"), os.O_RDWR | os.O_CREAT, 0o644)
            fcntl.flock(holder, fcntl.LOCK_EX | fcntl.LOCK_NB)
            assert remove_orphan_temp_files(hf_home / "hub", rdir) == 0
            fcntl.flock(holder, fcntl.LOCK_UN)
            os.close(holder)
            assert remove_orphan_temp_files(hf_home / "hub", rdir) == 10

        # Finish remaining files -> verification passes, even if a stray temp file reappears
        # (that used to block a fully downloaded model forever).
        (blobs / ("sha_shard1" + PART_SUFFIX)).unlink()
        (snap / "model-00001.safetensors").write_bytes(b"\x01" * 4096)
        (snap / "model-00002.safetensors").write_bytes(b"\x02" * 4096)
        (blobs / "sha_shard2.5e6f7a8b.incomplete").write_bytes(b"\x00" * 64)
        ok2, missing2 = verify_snapshot_complete(rdir, commit, files)
        assert ok2 is True and missing2 == [], f"Expected complete snapshot, missing={missing2}"
        assert scan_repo_progress(rdir, commit, files)[:2] == (120 + 4096 + 4096, 3)

        write_ref_main(rdir, commit)
        assert (rdir / "refs" / "main").read_text(encoding="utf-8") == commit

    # 4. Resumable fetch: continue after a dropped connection, after a restart, and recover from damage.
    with tempfile.TemporaryDirectory() as tmp:
        hf_home = pathlib.Path(tmp)
        repo_id = "mlx-community/Resume-Model"
        commit = "feedface"
        rdir = repo_cache_dir(hf_home, repo_id)
        hub_dir = hf_home / "hub"
        big = bytes(range(256)) * 40_000  # 10.24 MB, above the resumable threshold
        big2 = bytes(reversed(range(256))) * 36_000
        payloads = {"model-00001.safetensors": big, "model-00002.safetensors": big2, "config.json": b"{}"}
        fake = _FakeHub(payloads, commit)
        specs = [
            RepoFileSpec("config.json", size=2, blob_id="cfg"),
            RepoFileSpec("model-00001.safetensors", size=len(big), sha256=hashlib.sha256(big).hexdigest()),
            RepoFileSpec("model-00002.safetensors", size=len(big2), sha256=hashlib.sha256(big2).hexdigest()),
        ]
        no_sleep = lambda seconds: None  # noqa: E731

        # The connection drops twice mid-file; each retry continues from the bytes on disk.
        fake.drop_after["model-00001.safetensors"] = [1_000_000, 2_500_000]
        results = run_resumable_phase(fake, repo_id, commit, rdir, hub_dir, specs, None, sleep_fn=no_sleep)
        assert results == {"model-00001.safetensors": "done", "model-00002.safetensors": "done"}, results
        first = [r for r in fake.requests if r[0] == "model-00001.safetensors"]
        assert first == [
            ("model-00001.safetensors", 0),
            ("model-00001.safetensors", 1_000_000),
            ("model-00001.safetensors", 3_500_000),
        ], first
        for spec in specs[1:]:
            assert (rdir / "blobs" / spec.sha256).read_bytes() == payloads[spec.rfilename]
        assert _part_sizes(rdir / "blobs") == {}
        # Finished blobs count as saved even before huggingface_hub links them into the snapshot.
        assert scan_repo_progress(rdir, commit, specs)[0] == len(big) + len(big2)

        # A new run (after Pause or a crash) continues an existing partial file instead of restarting.
        blob1 = rdir / "blobs" / specs[1].sha256
        blob1.unlink()
        (rdir / "blobs" / (specs[1].sha256 + PART_SUFFIX)).write_bytes(big[:7_000_000])
        fake.requests.clear()
        assert fetch_file_resumable(fake, repo_id, commit, rdir, hub_dir, specs[1], "tok", no_sleep) == "done"
        assert fake.requests == [("model-00001.safetensors", 7_000_000)], fake.requests
        assert blob1.read_bytes() == big

        # A partial file with wrong content is caught by the checksum and fetched again from zero.
        blob1.unlink()
        (rdir / "blobs" / (specs[1].sha256 + PART_SUFFIX)).write_bytes(b"\xff" * 5_000_000)
        fake.requests.clear()
        assert fetch_file_resumable(fake, repo_id, commit, rdir, hub_dir, specs[1], None, no_sleep) == "done"
        assert fake.requests == [("model-00001.safetensors", 5_000_000), ("model-00001.safetensors", 0)]
        assert blob1.read_bytes() == big

        # A file that arrives damaged in one go (never resumed) is caught as well: fetched twice,
        # then reported as damaged instead of being accepted.
        blob1.unlink()
        fake.requests.clear()
        fake.payloads["model-00001.safetensors"] = b"\x00" * len(big)
        wrong_sha = RepoFileSpec("model-00001.safetensors", size=len(big), sha256=hashlib.sha256(big).hexdigest())
        fake.etag_override = wrong_sha.sha256
        try:
            fetch_file_resumable(fake, repo_id, commit, rdir, hub_dir, wrong_sha, None, no_sleep)
            raise AssertionError("expected the damaged file to be rejected")
        except DamagedFileError as exc:
            assert classify_error(exc)[0] == "damaged"
        assert fake.requests == [("model-00001.safetensors", 0), ("model-00001.safetensors", 0)]
        assert not blob1.exists() and _part_sizes(rdir / "blobs") == {}
        fake.payloads["model-00001.safetensors"] = big
        fake.etag_override = None
        assert fetch_file_resumable(fake, repo_id, commit, rdir, hub_dir, specs[1], None, no_sleep) == "done"

        # Already present -> nothing is fetched. Unknown blob name -> left to huggingface_hub.
        fake.requests.clear()
        assert fetch_file_resumable(fake, repo_id, commit, rdir, hub_dir, specs[1], None, no_sleep) == "present"
        # Quoted/weak ETags from older or proxied metadata responses still hit the resumable path.
        assert _normalize_etag('"abc"') == "abc"
        assert _normalize_etag('W/"abc"') == "abc"
        assert _normalize_etag("w/\"abc\"") == "abc"
        assert _normalize_etag("") is None and _normalize_etag(None) is None
        fake.etag_override = f'"{specs[1].sha256}"'
        assert fetch_file_resumable(fake, repo_id, commit, rdir, hub_dir, specs[1], None, no_sleep) == "present"
        fake.etag_override = None

        odd = RepoFileSpec("model-00002.safetensors", size=len(big2), sha256="0" * 64)
        assert fetch_file_resumable(fake, repo_id, commit, rdir, hub_dir, odd, None, no_sleep) == "skipped"
        assert fake.requests == []

        # A connection that stays down gives up with a network error and keeps the partial file.
        blob1.unlink()
        fake.drop_after["model-00001.safetensors"] = [4_000_000] + [0] * 20
        try:
            fetch_file_resumable(fake, repo_id, commit, rdir, hub_dir, specs[1], None, no_sleep)
            raise AssertionError("expected the fetch to give up")
        except ConnectionError as exc:
            assert classify_error(exc)[0] == "network"
        assert _part_sizes(rdir / "blobs") == {specs[1].sha256: 4_000_000}
        assert scan_repo_progress(rdir, commit, specs)[0] == 4_000_000 + len(big2)

        # A download link that expires in the middle of a file (403) is refreshed and the file
        # continues; it is not reported as "access required" ...
        class _Forbidden(Exception):
            response = types.SimpleNamespace(status_code=403)

        (rdir / "blobs" / (specs[1].sha256 + PART_SUFFIX)).unlink()
        fake.drop_after.clear()
        fake.requests.clear()
        fake.http_errors["model-00001.safetensors"] = [(2_000_000, _Forbidden("Request has expired"))]
        assert fetch_file_resumable(fake, repo_id, commit, rdir, hub_dir, specs[1], None, no_sleep) == "done"
        assert fake.requests == [("model-00001.safetensors", 0), ("model-00001.safetensors", 2_000_000)]
        assert blob1.read_bytes() == big
        # ... while a 403 on the access check itself still is.
        blob1.unlink()
        fake.head_errors["model-00001.safetensors"] = _Forbidden("Forbidden")
        try:
            fetch_file_resumable(fake, repo_id, commit, rdir, hub_dir, specs[1], None, no_sleep)
            raise AssertionError("expected an access error")
        except _Forbidden as exc:
            assert classify_error(exc)[0] == "gated"
        fake.head_errors.clear()

        # Checksums: sha256 for large files, the git blob id for plain files.
        sample = rdir / "blobs" / "sample.txt"
        sample.write_bytes(b"hello\n")
        git_id = "ce013625030ba8dba906f756967f9e9ca394464a"  # `echo hello | git hash-object --stdin`
        assert file_matches_checksum(sample, RepoFileSpec("sample.txt", size=6, blob_id=git_id))
        assert file_matches_checksum(sample, RepoFileSpec("sample.txt", size=6, sha256=hashlib.sha256(b"hello\n").hexdigest()))
        sample.write_bytes(b"hellp\n")
        assert not file_matches_checksum(sample, RepoFileSpec("sample.txt", size=6, blob_id=git_id))
        assert not file_matches_checksum(sample, RepoFileSpec("sample.txt", size=6, sha256=hashlib.sha256(b"hello\n").hexdigest()))

    # 5. Pause and app-quit handling, run for real in a child process.
    stop_result = _selftest_pause_and_quit(os.path.abspath(__file__))

    print(
        "OK: hf_download.py self-test passed (filter + clean errors + partial/complete verification "
        f"+ monotonic progress + resume + pause/quit: {stop_result})."
    )
    return 0


def main() -> int:
    parser = argparse.ArgumentParser(description="Clean resumable Hugging Face model downloader.")
    parser.add_argument("repo_id", nargs="?", help="Hugging Face repo ID (owner/name)")
    parser.add_argument("--cache-dir", help="Override HF_HOME directory")
    parser.add_argument("--self-test", action="store_true", help="Run offline self-test")
    parser.add_argument("--selftest-pause-child", metavar="DIR", help=argparse.SUPPRESS)
    args = parser.parse_args()

    if args.selftest_pause_child:
        return _selftest_pause_child(args.selftest_pause_child)

    if args.self_test:
        return self_test()

    if not args.repo_id or "/" not in args.repo_id.strip():
        emit_event({
            "event": "error",
            "repo": args.repo_id or "",
            "code": "invalid_repo",
            "message": "Enter a valid Hugging Face model ID (for example: mlx-community/Qwen4-35B-A3B-4bit).",
        })
        return 2

    hf_home = pathlib.Path(
        args.cache_dir
        or os.environ.get("HF_HOME")
        or (pathlib.Path.home() / "Library/Application Support/StudioPipeline/models/hf")
    )
    repo_id = args.repo_id.strip()
    try:
        return download_repo(repo_id, hf_home)
    except KeyboardInterrupt:
        emit_event({"event": "paused", "repo": repo_id, "message": PAUSED_MESSAGE})
        return 130
    except Exception as exc:
        # Last resort: whatever went wrong, the app gets one plain sentence, never a traceback.
        code, msg = classify_error(exc)
        emit_event({"event": "error", "repo": repo_id, "code": code, "message": msg})
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
