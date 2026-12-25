#!/usr/bin/env python3
"""Live MLX generation runner for shakespeare-worker.

Reads a JSON request from --request <file> (or stdin) and prints ONLY the
generated text to stdout. Diagnostics go to stderr.

Non-degrading features & memory safeguards implemented:
  - Bounded Metal inference cache (256 MB active) + wired_limit + post-request gc/clear_cache
  - In-memory prefix prompt-cache snapshots on both mlx-lm and mlx-vlm (plus optional disk cache)
  - 8-bit KV cache quantization with explicit quantized_kv_start (default 512), avoiding
    max_kv_size / RotatingKVCache quantization conflicts (including Gemma 4 sliding-window layers)
  - Text-only VLM tower stripping (lazy load + drop vision/audio towers before eval, ~1-3 GB saved)
  - Automatic / optional MoE SSD expert offloading (mlx_vlm.moe_offload) + prefill_step_size=512
  - In-place LoRA adapter hot-swapping (Writer <-> Director) without reloading base weights
  - Fast DRY & Antislop logits_processors (on-device token slicing + decoded-token memoization)
  - Cached xgrammar JSON Schema / GBNF constrained decoding with GPU bitmask application

Run `--self-test` to verify all pure-Python logic on any OS without MLX.
"""

from __future__ import annotations

import argparse
import contextlib
import gc
import hashlib
import importlib
import importlib.util
import inspect
import json
import os
import pathlib
import re
import shutil
import subprocess
import sys
import time
from typing import Any, Callable, Sequence

_AUTO_INSTALL_ATTEMPTED: set[str] = set()

MAX_MEMORY_CAP_GB = 44.0
DEFAULT_QUANTIZED_KV_START = 512
DEFAULT_PREFILL_STEP_SIZE = 512
DEFAULT_INFERENCE_CACHE_MB = 256

# Runaway-output guards. A reply that turns into blanks (or into one short unit repeated over
# and over) is stopped here instead of running to max_tokens, and is reported as a failed try.
BLANK_RUN_LIMIT_CHARS = 200
REPEAT_RUN_LIMIT_CHARS = 400
REPEAT_RUN_MAX_PERIOD = 12
# Most blank characters the JSON rule may accept between two JSON items (xgrammar max_whitespace_cnt).
XGRAMMAR_MAX_WHITESPACE = 2
# Characters that render as nothing but are not whitespace to str.isspace().
_INVISIBLE_CHARS = frozenset("\u200b\u200c\u200d\u2060\ufeff")

VLM_MODEL_MARKERS = ("qwen4-", "qwen4_", "gemma-4", "gemma_4", "gemma4", "-vl-", "_vl_")
TEXT_ONLY_MODEL_MARKERS = ("-text", "_text", "text-only", "text_only")
UNUSED_VLM_TOWER_ATTRS = (
    "vision_tower",
    "vision_model",
    "visual",
    "multi_modal_projector",
    "mm_projector",
    "vision_projector",
    "audio_tower",
    "audio_model",
    "audio_projector",
    "embed_vision",
    "embed_audio",
)


def _find_uv_binary() -> str | None:
    """Locate uv binary in StudioPipeline/bin, standard paths, or PATH."""
    home = pathlib.Path.home()
    candidates = [
        home / "Library/Application Support/StudioPipeline/bin/uv",
        home / ".local/bin/uv",
        home / ".cargo/bin/uv",
        pathlib.Path("/opt/homebrew/bin/uv"),
        pathlib.Path("/usr/local/bin/uv"),
    ]
    for path in candidates:
        if path.is_file() and os.access(path, os.X_OK):
            return str(path)
    return shutil.which("uv")


def ensure_runtime_packages(packages: Sequence[str]) -> list[str]:
    """Ensure required tokenizer/grammar packages (e.g. tiktoken, xgrammar) are installed.

    Returns the list of packages still missing after any automatic install attempt.
    """
    missing = [pkg for pkg in packages if importlib.util.find_spec(pkg) is None]
    if not missing:
        return []
    if os.environ.get("STUDIO_SKIP_AUTO_INSTALL") == "1":
        return missing

    to_install = [pkg for pkg in missing if pkg not in _AUTO_INSTALL_ATTEMPTED]
    if to_install:
        for pkg in to_install:
            _AUTO_INSTALL_ATTEMPTED.add(pkg)
        uv_bin = _find_uv_binary()
        cmd: list[str] | None = None
        if uv_bin:
            cmd = [uv_bin, "pip", "install", "--python", sys.executable, "--quiet", *to_install]
        elif importlib.util.find_spec("pip") is not None:
            cmd = [sys.executable, "-m", "pip", "install", "--quiet", *to_install]
        if cmd is not None:
            print(f"[setup] Installing missing runtime package(s): {', '.join(to_install)}...", file=sys.stderr)
            try:
                subprocess.run(cmd, check=False, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=180)
                importlib.invalidate_caches()
            except Exception:
                pass

    return [pkg for pkg in packages if importlib.util.find_spec(pkg) is None]


def format_clean_error(exc: BaseException) -> str:
    """Turn raw Python/MLX/HF exceptions into a short, human-readable message."""
    raw = str(exc).strip()
    lower = raw.lower()
    if "tiktoken" in lower and ("no module" in lower or "not available" in lower or "not found" in lower or "not installed" in lower):
        return "Missing 'tiktoken' package required by this model. Open Studio Hub → Apps and click Update Runtime."
    if "xgrammar" in lower and ("no module" in lower or "not available" in lower or "not found" in lower or "not installed" in lower):
        return "Missing 'xgrammar' package required by this model. Open Studio Hub → Apps and click Update Runtime."
    if "mlx_vlm" in lower and ("no module" in lower or "requires mlx-vlm" in lower):
        return "Missing 'mlx-vlm' package required by this model. Open Studio Hub → Apps and click Update Runtime."
    if "mlx_lm" in lower and "no module" in lower:
        return "Missing 'mlx-lm' package. Open Studio Hub → Apps and click Install Runtime."
    if "401" in lower or "403" in lower or "gated" in lower or "unauthorized" in lower:
        return "Access required for this model on Hugging Face. Save HF_TOKEN in Studio Hub → Keys."
    if "404" in lower or "repositorynotfound" in lower or "not found" in lower and "huggingface" in lower:
        return "Model not found on Hugging Face. Check the selected model name in Models."
    if "no space left on device" in lower:
        return "Not enough disk space on your Mac to load or cache this model."
    if any(k in lower for k in ("connectionerror", "readtimeout", "connecttimeout", "temporary failure in name resolution", "offline", "maxretryerror")):
        return "Could not reach Hugging Face. Download the model in the Models tab first or check your internet connection."
    if "out of memory" in lower or "metal" in lower and "memory" in lower:
        return "Not enough unified memory for this model. Choose a smaller model or increase the Memory Limit."
    first_line = next((ln.strip() for ln in raw.splitlines() if ln.strip()), type(exc).__name__)
    if len(first_line) > 220:
        first_line = first_line[:217] + "..."
    return first_line


def _reclaim_metal_memory() -> None:
    """Run Python GC and release idle Metal buffers immediately."""
    gc.collect()
    try:
        import mlx.core as mx  # type: ignore
        if hasattr(mx, "clear_cache"):
            mx.clear_cache()
        elif hasattr(mx, "metal") and hasattr(mx.metal, "clear_cache"):
            mx.metal.clear_cache()
    except Exception:
        pass


def _max_recommended_working_set_bytes(mx_module) -> int:
    """Return Apple Silicon Metal max_recommended_working_set_size in bytes (or 0 if unavailable)."""
    for fn in (
        getattr(mx_module, "device_info", None),
        getattr(getattr(mx_module, "metal", None), "device_info", None),
    ):
        if callable(fn):
            try:
                info = fn()
                if isinstance(info, dict):
                    val = int(info.get("max_recommended_working_set_size") or 0)
                    if val > 0:
                        return val
            except Exception:
                continue
    return 0


@contextlib.contextmanager
def _metal_inference_guard(cap_gb: float):
    """Configure bounded Metal cache + wired_limit during inference and reclaim after."""
    import mlx.core as mx  # type: ignore

    cap_bytes = int(clamp_memory_cap_gb(cap_gb) * (1024 ** 3))
    try:
        active_cache_mb = max(32, min(1024, int(os.environ.get("STUDIO_MLX_ACTIVE_CACHE_MB", str(DEFAULT_INFERENCE_CACHE_MB)))))
    except ValueError:
        active_cache_mb = DEFAULT_INFERENCE_CACHE_MB
    active_cache_bytes = min(cap_bytes // 8, active_cache_mb * 1024 * 1024)

    prev_wired: int | None = None
    try:
        if hasattr(mx, "set_memory_limit"):
            mx.set_memory_limit(cap_bytes)
        if hasattr(mx, "set_cache_limit"):
            mx.set_cache_limit(active_cache_bytes)
        if hasattr(mx, "set_wired_limit"):
            max_rec = _max_recommended_working_set_bytes(mx)
            wired_target = min(cap_bytes, max_rec) if max_rec > 0 else cap_bytes
            if wired_target > 0:
                prev_wired = mx.set_wired_limit(wired_target)
    except Exception:
        pass

    try:
        yield
    finally:
        try:
            if prev_wired is not None and hasattr(mx, "set_wired_limit"):
                mx.set_wired_limit(prev_wired)
        except Exception:
            pass
        _reclaim_metal_memory()


DEFAULT_ANTISLOP = [
    "delve", "tapestry", "testament", "in a world where", "moreover",
    "furthermore", "quietly", "seamlessly", "game-changer", "realm of",
    "intricate", "symphony", "unleash", "elevate", "underscore", "pivotal",
    "ever-evolving", "beacon of", "bustling", "meticulous",
    "embark on a journey", "in conclusion", "needless to say",
    "it is worth noting", "dive deep", "unlock the",
]


def load_antislop_phrases(profile_path: str | None) -> list[str]:
    phrases = set(DEFAULT_ANTISLOP)
    if profile_path and pathlib.Path(profile_path).is_file():
        raw = pathlib.Path(profile_path).read_text(encoding="utf-8")
        try:
            parsed = json.loads(raw)
            if isinstance(parsed, list):
                phrases.update(str(p).strip().lower() for p in parsed if str(p).strip())
        except json.JSONDecodeError:
            for line in raw.splitlines():
                s = line.strip().lower()
                if s and not s.startswith("#"):
                    phrases.add(s)
    return sorted(phrases)


def compute_dry_penalties(
    history: Sequence[int],
    multiplier: float,
    base: float,
    allowed_length: int,
    breakers: set[int],
    range_limit: int = 1024,
) -> dict[int, float]:
    """Return {token_id: penalty} for tokens that would extend a repeated suffix."""
    if multiplier <= 0.0 or len(history) <= allowed_length:
        return {}
    window = list(history[-range_limit:])
    n = len(window)
    last = window[-1]
    if last in breakers:
        return {}

    penalties: dict[int, float] = {}
    for i in range(n - 2, -1, -1):
        if window[i] != last:
            continue
        match_len = 1
        while (
            i - match_len >= 0
            and n - 1 - match_len >= 0
            and window[i - match_len] == window[n - 1 - match_len]
            and window[i - match_len] not in breakers
        ):
            match_len += 1
        if match_len >= allowed_length and i + 1 < n:
            nxt = window[i + 1]
            if nxt in breakers:
                continue
            pen = multiplier * (base ** (match_len - allowed_length))
            if pen > penalties.get(nxt, 0.0):
                penalties[nxt] = pen
    return penalties


def find_antislop_completions(
    tail_text: str,
    candidate_texts: dict[int, str],
    phrases: Sequence[str],
) -> list[int]:
    """Return token IDs whose appended text would complete a banned phrase."""
    if not phrases:
        return []
    tail_lower = tail_text.lower()
    max_len = max((len(p) for p in phrases), default=0)
    tail_slice = tail_lower[-max_len:] if max_len > 0 else ""
    banned_ids: list[int] = []
    for tid, piece in candidate_texts.items():
        combined = (tail_slice + piece.lower()).rstrip()
        for p in phrases:
            if combined.endswith(p):
                prefix_idx = len(combined) - len(p) - 1
                if prefix_idx < 0 or not combined[prefix_idx].isalnum():
                    banned_ids.append(tid)
                    break
    return banned_ids


def _slice_tail_tokens(tokens: Any, limit: int) -> list[int]:
    """Slice at most the last `limit` tokens on-device before converting to Python ints."""
    ndim = getattr(tokens, "ndim", 1)
    if ndim == 2:
        sliced = tokens[0, -limit:]
    else:
        sliced = tokens[-limit:]
    out = sliced.tolist()
    if out and isinstance(out[0], list):
        return out[0]
    return out


def make_dry_processor(
    tokenizer,
    multiplier: float,
    base: float,
    allowed_length: int,
    range_limit: int = 1024,
):
    import mlx.core as mx  # type: ignore

    breakers: set[int] = set()
    for ch in ("\n", ".", "!", "?", '"', "'", ":", ";", "(", ")", "[", "]"):
        ids = tokenizer.encode(ch, add_special_tokens=False)
        breakers.update(ids)

    def processor(tokens: mx.array, logits: mx.array) -> mx.array:
        hist = _slice_tail_tokens(tokens, range_limit)
        penalties = compute_dry_penalties(hist, multiplier, base, allowed_length, breakers, range_limit=range_limit)
        if not penalties:
            return logits
        idx = mx.array(list(penalties.keys()), dtype=mx.int32)
        vals = mx.array(list(penalties.values()), dtype=logits.dtype)
        # Penalize across last dimension (works for [vocab] or [1, vocab]).
        if logits.ndim == 2:
            logits = logits.at[0, idx].subtract(vals)
        else:
            logits = logits.at[idx].subtract(vals)
        return logits

    return processor


def make_antislop_processor(
    tokenizer,
    phrases: list[str],
    top_k: int = 32,
    piece_cache: dict[int, str] | None = None,
):
    import mlx.core as mx  # type: ignore

    max_phrase_chars = max((len(p) for p in phrases), default=0) + 4
    cache: dict[int, str] = piece_cache if piece_cache is not None else {}

    def _decode_piece(tid: int) -> str:
        cached = cache.get(tid)
        if cached is not None:
            return cached
        piece = tokenizer.decode([tid])
        if len(cache) < 16384:
            cache[tid] = piece
        return piece

    def processor(tokens: mx.array, logits: mx.array) -> mx.array:
        tail_ids = _slice_tail_tokens(tokens, 16)
        tail_text = tokenizer.decode(tail_ids)[-max_phrase_chars:] if tail_ids else ""
        row = logits[0] if logits.ndim == 2 else logits
        k = min(top_k, int(row.shape[-1]))
        top_ids = mx.argpartition(-row, k - 1)[:k].tolist()
        cand_texts = {int(tid): _decode_piece(int(tid)) for tid in top_ids}
        banned = find_antislop_completions(tail_text, cand_texts, phrases)
        if not banned:
            return logits
        idx = mx.array(banned, dtype=mx.int32)
        penalty = mx.full((len(banned),), 100.0, dtype=logits.dtype)
        if logits.ndim == 2:
            logits = logits.at[0, idx].subtract(penalty)
        else:
            logits = logits.at[idx].subtract(penalty)
        return logits

    return processor


def _allocate_xgrammar_bitmask(xgr_module, vocab_size: int):
    """Allocate an xgrammar token bitmask without requiring PyTorch."""
    try:
        return xgr_module.allocate_token_bitmask(1, vocab_size), False
    except Exception:
        import numpy as np  # type: ignore
        return np.zeros((1, (vocab_size + 31) // 32), dtype=np.int32), True


def _bitmask_all_allowed(mask_u32, vocab_size: int) -> bool:
    """Fast check whether every token bit in [0, vocab_size) is 1 (unconstrained)."""
    n_words = len(mask_u32)
    if n_words == 0 or vocab_size <= 0:
        return True
    rem = vocab_size % 32
    last_mask = ((1 << rem) - 1) if rem else 0xFFFFFFFF
    if n_words > 1 and not bool((mask_u32[:-1] == 0xFFFFFFFF).all()):
        return False
    return (int(mask_u32[-1]) & last_mask) == last_mask


def _bitmask_words_to_allowed_bool(mask_u32, vocab_size: int):
    """Pure-NumPy reference bitmask unpacker matching MLX GPU shift-unpack bit-for-bit."""
    import numpy as np  # type: ignore
    words = np.asarray(mask_u32, dtype=np.uint32)[:, None]
    shifts = np.arange(32, dtype=np.uint32)[None, :]
    return (((words >> shifts) & np.uint32(1)).reshape(-1)[:vocab_size]) != 0


_JSON_WHITESPACE_MODE: dict[str, str] = {}


def _json_schema_compile_kwargs(compile_fn: Callable) -> dict[str, Any]:
    """Whitespace options for xgrammar `compile_json_schema`.

    With `any_whitespace=True` and no limit, the JSON rule accepts an unlimited run of blanks
    between any two JSON items, so a model can print blanks until max_tokens. Cap the run with
    `max_whitespace_cnt` when the installed xgrammar has it; otherwise use fixed separators,
    which allow no free whitespace at all.
    """
    try:
        params = inspect.signature(compile_fn).parameters
    except (TypeError, ValueError):
        _JSON_WHITESPACE_MODE["label"] = "blank limit unknown"
        return {}
    kw: dict[str, Any] = {}
    if "max_whitespace_cnt" in params:
        if "any_whitespace" in params:
            kw["any_whitespace"] = True
        kw["max_whitespace_cnt"] = XGRAMMAR_MAX_WHITESPACE
        _JSON_WHITESPACE_MODE["label"] = f"blank limit {XGRAMMAR_MAX_WHITESPACE}"
    elif "any_whitespace" in params:
        kw["any_whitespace"] = False
        _JSON_WHITESPACE_MODE["label"] = "fixed separators, no free blanks"
    else:
        _JSON_WHITESPACE_MODE["label"] = "no blank limit in this xgrammar"
    return kw


def collect_library_versions() -> dict[str, str]:
    """Installed versions of the libraries the writer depends on, without importing them."""
    import platform

    versions: dict[str, str] = {
        "python": platform.python_version(),
        "platform": platform.platform(),
        "machine": platform.machine(),
    }
    try:
        from importlib import metadata
    except Exception:
        return versions
    for dist in (
        "mlx", "mlx-lm", "mlx-vlm", "xgrammar", "transformers", "tokenizers",
        "huggingface-hub", "tiktoken", "numpy", "torch", "sentencepiece",
    ):
        try:
            versions[dist] = metadata.version(dist)
        except Exception:
            versions[dist] = "not installed"
    return versions


def _compile_xgrammar_spec(compiler, *, json_schema: str | None = None, gbnf_grammar: str | None = None):
    """Compile either a JSON Schema or raw GBNF grammar through xgrammar.GrammarCompiler."""
    if json_schema:
        schema_str = json_schema if isinstance(json_schema, str) else json.dumps(json_schema)
        if hasattr(compiler, "compile_json_schema"):
            kw = _json_schema_compile_kwargs(compiler.compile_json_schema)
            return compiler.compile_json_schema(schema_str, **kw)
        raise RuntimeError("xgrammar GrammarCompiler does not expose compile_json_schema")
    if gbnf_grammar:
        return compiler.compile_grammar(gbnf_grammar)
    return None


def _bitmask_any_allowed(mask_u32, vocab_size: int) -> bool:
    """Fast check whether at least one token bit in [0, vocab_size) is 1."""
    n_words = len(mask_u32)
    if n_words == 0 or vocab_size <= 0:
        return False
    rem = vocab_size % 32
    last_mask = ((1 << rem) - 1) if rem else 0xFFFFFFFF
    if n_words > 1 and bool(mask_u32[:-1].any()):
        return True
    return (int(mask_u32[-1]) & last_mask) != 0


def _collect_stop_token_ids(tokenizer: Any, model_config: Any = None) -> list[int]:
    """Collect all EOS / stop token IDs from tokenizer and model config (e.g. Qwen <|im_end|> + <|endoftext|>)."""
    ids: list[int] = []
    seen_ids: set[int] = set()

    def _add(val: Any) -> None:
        if val is None:
            return
        if isinstance(val, bool):
            return
        if isinstance(val, int):
            if val >= 0 and val not in seen_ids:
                seen_ids.add(val)
                ids.append(val)
        elif isinstance(val, (list, tuple, set)):
            for item in val:
                _add(item)

    if tokenizer is not None:
        _add(getattr(tokenizer, "eos_token_ids", None))
        _add(getattr(tokenizer, "eos_token_id", None))
        inner = getattr(tokenizer, "_tokenizer", None)
        if inner is not None:
            _add(getattr(inner, "eos_token_id", None))
    if model_config is not None:
        _add(getattr(model_config, "eos_token_id", None))
        text_cfg = getattr(model_config, "text_config", None)
        if text_cfg is not None:
            _add(getattr(text_cfg, "eos_token_id", None))
    return ids


def _build_xgrammar_logits_processor(
    matcher,
    bitmask,
    use_numpy_mask: bool,
    vocab_size: int,
    mx_mod,
    np_mod,
    stop_token_ids: Sequence[int] | None = None,
):
    """Build a stateful MLX logits_processor backed by an xgrammar GrammarMatcher."""
    bit_shifts = mx_mod.arange(32, dtype=mx_mod.uint32)[None, :]
    bit_one = mx_mod.array(1, dtype=mx_mod.uint32)
    valid_stops = [int(t) for t in (stop_token_ids or []) if isinstance(t, int) and t >= 0]
    seen: dict[str, Any] = {"count": None, "desynced": False}

    def _apply_allowed_mask(allowed, logits):
        logits_vocab = int(logits.shape[-1])
        cur_len = int(allowed.shape[0])
        if logits_vocab > cur_len:
            pad = mx_mod.zeros((logits_vocab - cur_len,), dtype=mx_mod.bool_)
            allowed = mx_mod.concatenate([allowed, pad], axis=0)
        elif logits_vocab < cur_len:
            allowed = allowed[:logits_vocab]
        neg_inf = mx_mod.array(-float("inf"), dtype=logits.dtype)
        if getattr(logits, "ndim", 1) == 2:
            return mx_mod.where(allowed[None, :], logits, neg_inf)
        return mx_mod.where(allowed, logits, neg_inf)

    def processor(tokens, logits):
        if seen["desynced"]:
            return logits

        if tokens is None:
            total_len = 0
        elif getattr(tokens, "ndim", 1) == 0:
            total_len = 1
        else:
            total_len = int(tokens.shape[-1])

        if seen["count"] is None:
            seen["count"] = total_len
        elif total_len > seen["count"]:
            # Slice ONLY newly generated tokens (typically 1 token) on-device before .tolist().
            start = seen["count"]
            new_slice = tokens[0, start:] if getattr(tokens, "ndim", 1) == 2 else tokens[start:]
            new_ids = new_slice.tolist()
            if isinstance(new_ids, int):
                new_ids = [new_ids]
            for tid in new_ids:
                tid_int = int(tid)
                if 0 <= tid_int < vocab_size and not matcher.is_terminated():
                    accepted = matcher.accept_token(tid_int)
                    if accepted is False:
                        seen["desynced"] = True
                        print(
                            f"[sampler] xgrammar token desync (tid={tid_int}) — releasing mask for remainder of turn.",
                            file=sys.stderr,
                        )
                        return logits
            seen["count"] = total_len

        if matcher.is_terminated():
            # Force EOS immediately so the backend halts cleanly right after the closing brace.
            logits_vocab = int(logits.shape[-1])
            stops_in_range = [t for t in valid_stops if 0 <= t < logits_vocab]
            if stops_in_range:
                stop_mask_np = np_mod.zeros((logits_vocab,), dtype=np_mod.bool_)
                stop_mask_np[stops_in_range] = True
                stop_allowed = mx_mod.array(stop_mask_np, dtype=mx_mod.bool_)
                return _apply_allowed_mask(stop_allowed, logits)
            return logits

        matcher.fill_next_token_bitmask(bitmask)
        mask_np = bitmask[0] if use_numpy_mask else bitmask.numpy()[0]
        mask_u32 = np_mod.ascontiguousarray(mask_np).view(np_mod.uint32)
        if _bitmask_all_allowed(mask_u32, vocab_size) or not _bitmask_any_allowed(mask_u32, vocab_size):
            return logits

        # Unpack packed 32-bit bitmask directly on Metal GPU (~8 KB upload for 256K vocab).
        words = mx_mod.array(mask_u32, dtype=mx_mod.uint32)[:, None]
        allowed = (((words >> bit_shifts) & bit_one).reshape(-1)[:vocab_size]) != 0
        return _apply_allowed_mask(allowed, logits)

    return processor


_AUTO_HF_BASE = object()


def _hf_tokenizer_for_xgrammar(tokenizer: Any, hf_base: Any = _AUTO_HF_BASE) -> Any:
    """Returns the Hugging Face tokenizer that xgrammar can read.

    mlx-lm hands out its own wrapper (`TokenizerWrapper`) around the Hugging Face tokenizer.
    xgrammar refuses the wrapper ("Unsupported tokenizer type"), and that used to switch JSON
    forcing off, with only a note in the log, for every model that runs through mlx-lm.
    A Hugging Face fast tokenizer has a `_tokenizer` attribute too (its Rust core), so an
    object that already is a Hugging Face tokenizer is returned unchanged.
    """
    if hf_base is _AUTO_HF_BASE:
        try:
            from transformers import PreTrainedTokenizerBase as hf_base  # type: ignore
        except Exception:
            hf_base = None
    if hf_base is not None and isinstance(tokenizer, hf_base):
        return tokenizer
    inner = getattr(tokenizer, "_tokenizer", None)
    if inner is None:
        return tokenizer
    if hf_base is not None:
        return inner if isinstance(inner, hf_base) else tokenizer
    return inner if type(tokenizer).__name__ == "TokenizerWrapper" else tokenizer


def try_make_xgrammar_processor(
    tokenizer,
    gbnf_grammar: str | None = None,
    json_schema: str | None = None,
    session: "MLXSessionCache | None" = None,
    model_config: Any = None,
):
    if not json_schema and not gbnf_grammar:
        return None

    # Safety guard: if a caller mistakenly passes raw Sculta-Pipe GBNF without JSON schema
    # for a JSON response, do not block '{' at token 0 unless JSON schema is absent and GBNF is valid.
    ensure_runtime_packages(["xgrammar"])
    try:
        import xgrammar as xgr  # type: ignore
        import mlx.core as mx  # type: ignore
        import numpy as np  # type: ignore
    except ImportError:
        print("NOTE: xgrammar not installed; skipping structured mask (validator/repair loop still active).", file=sys.stderr)
        return None

    try:
        vocab_size = len(tokenizer)
        stop_ids = _collect_stop_token_ids(tokenizer, model_config=model_config)
        mode = "json_schema" if json_schema else "gbnf"
        raw_spec = json_schema if json_schema else (gbnf_grammar or "")
        spec_str = raw_spec if isinstance(raw_spec, str) else json.dumps(raw_spec, sort_keys=True)
        spec_digest = hashlib.sha256(f"{mode}\0{spec_str}\0{stop_ids}".encode("utf-8")).hexdigest()

        compiled = None
        if session is not None:
            compiled = session.get_compiled_grammar(id(tokenizer), spec_digest)

        if compiled is None:
            compiler = session.get_grammar_compiler(id(tokenizer)) if session is not None else None
            if compiler is None:
                if hasattr(tokenizer, "init_xgrammar"):
                    tok_res = tokenizer.init_xgrammar()
                    tokenizer_info = tok_res[0] if isinstance(tok_res, tuple) else tok_res
                else:
                    hf_tokenizer = _hf_tokenizer_for_xgrammar(tokenizer)
                    try:
                        if stop_ids:
                            tokenizer_info = xgr.TokenizerInfo.from_huggingface(
                                hf_tokenizer, vocab_size=vocab_size, stop_token_ids=stop_ids
                            )
                        else:
                            tokenizer_info = xgr.TokenizerInfo.from_huggingface(hf_tokenizer, vocab_size=vocab_size)
                    except TypeError:
                        tokenizer_info = xgr.TokenizerInfo.from_huggingface(hf_tokenizer, vocab_size=vocab_size)
                compiler = xgr.GrammarCompiler(tokenizer_info)
                if session is not None:
                    session.set_grammar_compiler(id(tokenizer), compiler)
            compiled = _compile_xgrammar_spec(
                compiler,
                json_schema=spec_str if json_schema else None,
                gbnf_grammar=spec_str if not json_schema else None,
            )
            if compiled is None:
                return None
            if session is not None:
                session.set_compiled_grammar(id(tokenizer), spec_digest, compiled)

        xgr_vocab_size = getattr(getattr(compiled, "tokenizer_info", None), "vocab_size", None) or vocab_size
        matcher = xgr.GrammarMatcher(compiled)
        bitmask, use_numpy_mask = _allocate_xgrammar_bitmask(xgr, xgr_vocab_size)
        # Dry-run verify that the installed xgrammar accepts this bitmask type before generation starts.
        matcher.fill_next_token_bitmask(bitmask)

        return _build_xgrammar_logits_processor(
            matcher,
            bitmask,
            use_numpy_mask,
            xgr_vocab_size,
            mx,
            np,
            stop_token_ids=stop_ids,
        )
    except Exception as exc:
        print(f"NOTE: xgrammar setup skipped ({format_clean_error(exc)}); relying on JSON validator/repair loop.", file=sys.stderr)
        return None


def clamp_memory_cap_gb(value: float | int | str | None, default: float = 28.0) -> float:
    try:
        parsed = float(value) if value is not None else default
    except (TypeError, ValueError):
        parsed = default
    return max(4.0, min(MAX_MEMORY_CAP_GB, parsed))


def detect_mlx_backend(model_id: str, requested: str = "auto") -> str:
    req = (requested or "auto").strip().lower()
    if req in ("mlx-lm", "mlx-vlm"):
        return req
    lower = model_id.lower()
    if any(marker in lower for marker in TEXT_ONLY_MODEL_MARKERS):
        return "mlx-lm"
    if any(marker in lower for marker in VLM_MODEL_MARKERS):
        return "mlx-vlm"
    return "mlx-lm"


def _strip_unused_vlm_towers(model: Any) -> list[str]:
    """Drop vision/audio towers from a VLM in text-only mode before evaluating weights (~1-3 GB saved)."""
    if getattr(model, "language_model", None) is None:
        return []
    stripped: list[str] = []
    for attr in UNUSED_VLM_TOWER_ATTRS:
        if hasattr(model, attr) and getattr(model, attr) is not None:
            try:
                setattr(model, attr, None)
                stripped.append(attr)
            except Exception:
                pass
    return stripped


def _model_has_rotating_kv_cache(model: Any) -> bool:
    """Detect models whose cache uses RotatingKVCache (e.g. Gemma 4 sliding-window layers).

    `mlx-lm` / `mlx-vlm` raise `NotImplementedError("RotatingKVCache Quantization NYI")`
    if `kv_bits` is enabled on a model containing a RotatingKVCache layer.
    """
    lm = getattr(model, "language_model", None) or model
    make_cache = getattr(lm, "make_cache", None)
    if callable(make_cache):
        try:
            caches = make_cache()
            for cache in (caches or []):
                cname = type(cache).__name__
                if "Rotating" in cname or "Sliding" in cname:
                    to_q = getattr(type(cache), "to_quantized", None)
                    if to_q is None:
                        return True
                    try:
                        src = inspect.getsource(to_q)
                        if "NotImplementedError" in src:
                            return True
                    except Exception:
                        return True
        except Exception:
            pass

    cfg = getattr(lm, "args", None) or getattr(lm, "config", None) or getattr(model, "config", None)
    text_cfg = getattr(cfg, "text_config", None) or cfg
    if text_cfg is not None:
        layer_types = getattr(text_cfg, "layer_types", None)
        if isinstance(layer_types, (list, tuple)) and any("sliding" in str(t).lower() for t in layer_types):
            return True
    return False


def _collect_supported_params(*callables) -> tuple[set[str], bool]:
    """Collect explicit parameter names and whether any callable accepts **kwargs."""
    names: set[str] = set()
    accepts_var_kw = False
    for fn in callables:
        if fn is None or not callable(fn):
            continue
        try:
            sig = inspect.signature(fn)
        except (TypeError, ValueError):
            continue
        for pname, param in sig.parameters.items():
            if param.kind == inspect.Parameter.VAR_KEYWORD:
                accepts_var_kw = True
            else:
                names.add(pname)
    return names, accepts_var_kw


def resolve_kv_kwargs(
    req: dict,
    supported_params: set[str],
    accepts_var_kw: bool,
    has_rotating_cache: bool = False,
) -> tuple[dict[str, Any], bool]:
    """Build mutually-safe KV cache kwargs for mlx-lm / mlx-vlm generation.

    Returns `(kwargs, kv_quant_active)`:
      - When `kv_bits` is enabled on a non-rotating model: sets `kv_bits` + explicit
        `quantized_kv_start` (default 512) and OMITS `max_kv_size` (avoiding RotatingKVCache NYI).
      - When `kv_bits` is disabled OR the model natively uses RotatingKVCache: omits `kv_bits`
        and sets `max_kv_size` to `max_context_tokens`.
    """
    out: dict[str, Any] = {}

    def _can_pass(name: str) -> bool:
        return name in supported_params or accepts_var_kw

    raw_kv_bits = req.get("kv_bits")
    kv_bits = int(raw_kv_bits) if raw_kv_bits else 0
    max_ctx = max(512, int(req.get("max_context_tokens", 16384)))
    q_start = max(128, int(req.get("quantized_kv_start") or DEFAULT_QUANTIZED_KV_START))

    if kv_bits > 0 and not has_rotating_cache and _can_pass("kv_bits"):
        out["kv_bits"] = kv_bits
        if _can_pass("quantized_kv_start"):
            out["quantized_kv_start"] = q_start
        return out, True

    if kv_bits > 0 and has_rotating_cache:
        print(
            f"[kv] Skipping kv_bits={kv_bits} on sliding-window / RotatingKVCache model to avoid quantization NYI.",
            file=sys.stderr,
        )
    if _can_pass("max_kv_size"):
        out["max_kv_size"] = max_ctx
    return out, False


def resolve_prefill_step_size(req: dict, moe_offload_active: bool = False) -> int:
    raw = req.get("prefill_step_size")
    step = int(raw) if raw else DEFAULT_PREFILL_STEP_SIZE
    step = max(128, min(2048, step))
    if moe_offload_active:
        step = min(step, 512)
    return step


def _estimate_model_param_bytes(model: Any) -> int:
    try:
        from mlx.utils import tree_flatten  # type: ignore
        total = 0
        for _, arr in tree_flatten(model.parameters()):
            nbytes = getattr(arr, "nbytes", 0)
            if isinstance(nbytes, int):
                total += nbytes
        return total
    except Exception:
        return 0


def _maybe_enable_moe_offload(model: Any, model_id: str, cap_gb: float, req: dict) -> bool:
    """Transparently enable mlx_vlm.moe_offload when available and weights approach memory cap."""
    mode = req.get("moe_offload", "auto")
    if mode is False or str(mode).lower() in ("false", "0", "off", "no"):
        return False

    explicit_on = mode is True or str(mode).lower() in ("true", "1", "on", "yes")
    model_bytes = _estimate_model_param_bytes(model)
    threshold_bytes = int(clamp_memory_cap_gb(cap_gb) * 0.78 * (1024 ** 3))
    if not explicit_on and (model_bytes <= 0 or model_bytes < threshold_bytes):
        return False

    try:
        import mlx_vlm.moe_offload as moe_mod  # type: ignore
    except ImportError:
        return False

    hf_home = pathlib.Path(os.environ.get("HF_HOME", str(pathlib.Path.home() / "Library/Application Support/StudioPipeline/models/hf")))
    safe_id = "".join(c if (c.isalnum() or c in "._-") else "_" for c in model_id)
    cache_dir = hf_home / "moe_offload" / safe_id
    cache_dir.mkdir(parents=True, exist_ok=True)
    budget_gb = max(4.0, clamp_memory_cap_gb(cap_gb) * 0.72)

    for fn_name in ("offload_model", "enable_moe_offload", "setup_moe_offload"):
        fn = getattr(moe_mod, fn_name, None)
        if not callable(fn):
            continue
        try:
            sig = inspect.signature(fn)
            kw: dict[str, Any] = {}
            if "cache_dir" in sig.parameters:
                kw["cache_dir"] = str(cache_dir)
            if "max_memory_gb" in sig.parameters:
                kw["max_memory_gb"] = budget_gb
            elif "memory_budget_gb" in sig.parameters:
                kw["memory_budget_gb"] = budget_gb
            fn(model, **kw)
            print(
                f"[moe] Enabled mlx_vlm.moe_offload.{fn_name} (model~{model_bytes / (1024**3):.1f} GB, cap={cap_gb:.1f} GB)",
                file=sys.stderr,
            )
            return True
        except Exception as exc:
            print(f"NOTE: mlx_vlm.moe_offload.{fn_name} skipped ({format_clean_error(exc)})", file=sys.stderr)
            return False
    return False


def _unwrap_lora_layers(module: Any) -> int:
    """Restore base linear layers wrapped by LoRALinear / QuantizedLoRALinear in place."""
    unwrapped = 0

    def _is_lora_wrapper(obj: Any) -> bool:
        return (
            obj is not None
            and hasattr(obj, "lora_a")
            and hasattr(obj, "lora_b")
            and (hasattr(obj, "linear") or hasattr(obj, "base_layer"))
        )

    def _base_of(obj: Any) -> Any:
        return getattr(obj, "linear", None) or getattr(obj, "base_layer", None)

    def _walk(node: Any, visited: set[int]) -> None:
        nonlocal unwrapped
        if node is None or id(node) in visited:
            return
        visited.add(id(node))

        # Prefer MLX Module `.children()` dict when available, else fallback to `__dict__`.
        children = None
        if hasattr(node, "children") and callable(node.children):
            try:
                children = node.children()
            except Exception:
                children = None
        if not isinstance(children, dict):
            children = getattr(node, "__dict__", {})

        for key, child in list(children.items()):
            if _is_lora_wrapper(child):
                base = _base_of(child)
                if base is not None:
                    try:
                        if hasattr(node, "__setitem__") and isinstance(node, dict):
                            node[key] = base
                        else:
                            setattr(node, key, base)
                        unwrapped += 1
                    except Exception:
                        pass
            elif isinstance(child, list):
                for idx, item in enumerate(child):
                    if _is_lora_wrapper(item):
                        base = _base_of(item)
                        if base is not None:
                            child[idx] = base
                            unwrapped += 1
                    else:
                        _walk(item, visited)
            elif isinstance(child, dict):
                for sub_k, sub_v in list(child.items()):
                    if _is_lora_wrapper(sub_v):
                        base = _base_of(sub_v)
                        if base is not None:
                            child[sub_k] = base
                            unwrapped += 1
                    else:
                        _walk(sub_v, visited)
            elif hasattr(child, "__dict__") or (hasattr(child, "children") and callable(child.children)):
                _walk(child, visited)

    _walk(module, set())
    return unwrapped


def _apply_lora_adapter_inplace(model: Any, adapter_path: str, backend: str) -> None:
    """Attach a LoRA adapter to an already-loaded base model without reloading base weights."""
    target = getattr(model, "language_model", None) if backend == "mlx-vlm" else None
    candidates = []
    if backend == "mlx-vlm":
        candidates.append(("mlx_vlm.tuner.utils", "load_adapters", model))
        if target is not None:
            candidates.append(("mlx_lm.tuner.utils", "load_adapters", target))
    candidates.append(("mlx_lm.tuner.utils", "load_adapters", model))

    last_exc: Exception | None = None
    for mod_name, fn_name, mod_target in candidates:
        try:
            mod = importlib.import_module(mod_name)
            fn = getattr(mod, fn_name)
            fn(mod_target, adapter_path)
            return
        except Exception as exc:
            last_exc = exc
            continue
    if last_exc is not None:
        raise last_exc
    raise RuntimeError(f"Could not hot-swap LoRA adapter '{adapter_path}'")


def _load_lm_with_compat(model_id: str, adapter_path: str | None):
    from mlx_lm import load  # type: ignore
    try:
        return load(model_id, adapter_path=adapter_path)
    except Exception as exc:
        lower = str(exc).lower()
        if "trust_remote_code" in lower or "custom code" in lower:
            return load(model_id, adapter_path=adapter_path, tokenizer_config={"trust_remote_code": True})
        raise


def _load_vlm_with_compat(model_id: str, adapter_path: str | None, text_only: bool = True):
    from mlx_vlm import load as vlm_load  # type: ignore
    import mlx.core as mx  # type: ignore

    params = inspect.signature(vlm_load).parameters
    accepts_var_kw = any(p.kind == inspect.Parameter.VAR_KEYWORD for p in params.values())
    accepts_trc = "trust_remote_code" in params or accepts_var_kw
    accepts_lazy = "lazy" in params or accepts_var_kw

    base_kw: dict[str, Any] = {"adapter_path": adapter_path}
    if text_only and accepts_lazy:
        base_kw["lazy"] = True

    try:
        model, processor = vlm_load(model_id, **base_kw)
    except Exception as exc:
        lower = str(exc).lower()
        if accepts_trc and ("trust_remote_code" in lower or "custom code" in lower):
            model, processor = vlm_load(model_id, **base_kw, trust_remote_code=True)
        elif accepts_trc and "stopping_criteria" in lower:
            model, processor = vlm_load(model_id, **base_kw, trust_remote_code=False)
        elif "lazy" in base_kw:
            base_kw.pop("lazy", None)
            model, processor = vlm_load(model_id, **base_kw)
        else:
            raise

    if text_only:
        stripped = _strip_unused_vlm_towers(model)
        if stripped:
            print(f"[vlm] Text-only mode: skipped/freed unused towers ({', '.join(stripped)})", file=sys.stderr)
        if "lazy" in base_kw:
            lm = getattr(model, "language_model", None) or model
            try:
                mx.eval(lm.parameters())
            except Exception:
                pass
        _reclaim_metal_memory()

    return model, processor


def _reset_model_position_state(model: Any) -> None:
    """Clear cached mRoPE position/delta state between independent requests (e.g. Qwen 3.5 / Qwen 4)."""
    for target in (model, getattr(model, "language_model", None)):
        if target is None:
            continue
        if hasattr(target, "_position_ids"):
            try:
                target._position_ids = None
            except Exception:
                pass
        if hasattr(target, "_rope_deltas"):
            try:
                target._rope_deltas = None
            except Exception:
                pass


def _model_supports_manual_prefix_cache(model: Any) -> bool:
    """Return True only when manual string-sliced prefix KV reuse is bit-exact.

    Models with mRoPE state (`_rope_deltas` / `_position_ids`, e.g. Qwen3.5 / Qwen4) or
    hybrid recurrent/indexer/sliding caches (`ArraysCache`, `QSAKVCache`, `RotatingKVCache`,
    `MambaCache`) compute positions from full-prompt context; suffix slicing without APC
    metadata causes rotary position collisions and degraded generations.
    """
    lm = getattr(model, "language_model", None) or model
    for target in (model, lm):
        if target is None:
            continue
        if hasattr(target, "_rope_deltas") or hasattr(target, "_position_ids"):
            return False
    make_cache = getattr(lm, "make_cache", None)
    if callable(make_cache):
        try:
            caches = make_cache()
            for cache in (caches or []):
                cname = type(cache).__name__
                if cname not in ("KVCache", "ConcatenateKVCache"):
                    return False
        except Exception:
            return False
    return True


def _snapshot_cache_layers(prompt_cache: Sequence[Any]) -> tuple[list[Any], list[Any]]:
    """Capture immutable MLX tensor snapshots of each KV cache layer's state."""
    states = [list(c.state) if isinstance(c.state, list) else c.state for c in prompt_cache]
    metas = [list(m) if isinstance((m := getattr(c, "meta_state", None)), list) else m for c in prompt_cache]
    return states, metas


def _restore_cache_from_snapshot(
    model: Any,
    make_cache_fn: Callable,
    states: Sequence[Any],
    metas: Sequence[Any],
    max_kv_size: int | None = None,
) -> list[Any]:
    """Reconstruct a fresh prompt_cache list sharing immutable prefix tensors (no cross-request mutation)."""
    if max_kv_size is not None:
        cache = make_cache_fn(model, max_kv_size=max_kv_size)
    else:
        cache = make_cache_fn(model)
    if len(cache) != len(states):
        raise ValueError(f"Prompt cache layer count mismatch ({len(cache)} vs {len(states)})")
    for layer, st, mt in zip(cache, states, metas):
        layer.state = list(st) if isinstance(st, list) else st
        if mt is not None and hasattr(layer, "meta_state"):
            layer.meta_state = list(mt) if isinstance(mt, list) else mt
    return cache


def _prefill_prompt_cache_chunked(
    model_callable: Callable,
    prompt_cache: Sequence[Any],
    sys_tokens: Sequence[int],
    step_size: int = DEFAULT_PREFILL_STEP_SIZE,
) -> None:
    """Prefill system tokens in bounded chunks to keep activation RAM flat."""
    import mlx.core as mx  # type: ignore

    _reset_model_position_state(model_callable)
    n = len(sys_tokens)
    chunk = max(128, int(step_size))
    for start in range(0, n, chunk):
        part = sys_tokens[start:start + chunk]
        model_callable(mx.array([part]), cache=prompt_cache)
        mx.eval([c.state for c in prompt_cache])


class MLXSessionCache:
    """Holds at most ONE loaded MLX base model in memory for --serve-jsonl.

    Features:
      - Hot-swaps Writer <-> Director LoRA adapters in place without reloading base weights.
      - Keeps one in-memory prefix KV cache snapshot (invalidated on model/adapter switch).
      - Caches xgrammar GrammarCompiler / compiled grammars and Antislop decoded token pieces.
      - Explicitly frees previous model + Metal cache before switching to a different base model.
    """

    def __init__(self, echo_mode: bool = False) -> None:
        self.echo_mode = echo_mode
        self.base_key: tuple[str, str, bool] | None = None  # (backend, model_id, text_only)
        self.adapter_path: str = ""
        self.model: Any = None
        self.tok_or_proc: Any = None
        self.has_rotating_cache: bool = False
        self.supports_manual_prefix_cache: bool = True
        self.moe_offload_active: bool = False

        # In-memory prefix prompt cache snapshot (keyed by sha256 digest)
        self.prefix_cache_key: str | None = None
        self.prefix_cache_states: list[Any] | None = None
        self.prefix_cache_metas: list[Any] | None = None

        # Per-tokenizer caches (xgrammar + Antislop token pieces)
        self._grammar_compilers: dict[int, Any] = {}
        self._compiled_grammars: dict[tuple[int, str], Any] = {}
        self._antislop_piece_caches: dict[int, dict[int, str]] = {}

    @property
    def key(self) -> tuple[str, str, str] | None:
        if self.base_key is None:
            return None
        return (self.base_key[0], self.base_key[1], self.adapter_path)

    def clear_prefix_cache(self) -> None:
        self.prefix_cache_key = None
        self.prefix_cache_states = None
        self.prefix_cache_metas = None

    def get_prefix_snapshot(self, digest: str) -> tuple[list[Any], list[Any]] | None:
        if self.prefix_cache_key == digest and self.prefix_cache_states is not None:
            return self.prefix_cache_states, (self.prefix_cache_metas or [])
        return None

    def set_prefix_snapshot(self, digest: str, states: list[Any], metas: list[Any]) -> None:
        self.prefix_cache_key = digest
        self.prefix_cache_states = states
        self.prefix_cache_metas = metas

    def get_grammar_compiler(self, tok_id: int) -> Any:
        return self._grammar_compilers.get(tok_id)

    def set_grammar_compiler(self, tok_id: int, compiler: Any) -> None:
        self._grammar_compilers[tok_id] = compiler

    def get_compiled_grammar(self, tok_id: int, digest: str) -> Any:
        return self._compiled_grammars.get((tok_id, digest))

    def set_compiled_grammar(self, tok_id: int, digest: str, compiled: Any) -> None:
        if len(self._compiled_grammars) > 8:
            self._compiled_grammars.clear()
        self._compiled_grammars[(tok_id, digest)] = compiled

    def get_antislop_piece_cache(self, tok_id: int) -> dict[int, str]:
        cache = self._antislop_piece_caches.get(tok_id)
        if cache is None:
            cache = {}
            self._antislop_piece_caches[tok_id] = cache
        return cache

    def release(self) -> None:
        self.base_key = None
        self.adapter_path = ""
        self.model = None
        self.tok_or_proc = None
        self.has_rotating_cache = False
        self.supports_manual_prefix_cache = True
        self.moe_offload_active = False
        self.clear_prefix_cache()
        self._grammar_compilers.clear()
        self._compiled_grammars.clear()
        self._antislop_piece_caches.clear()
        _reclaim_metal_memory()

    def _try_hotswap_adapter(
        self,
        backend: str,
        want_adapter: str,
        apply_fn: Callable[[Any, str, str], None] = _apply_lora_adapter_inplace,
    ) -> bool:
        if self.adapter_path == want_adapter:
            return True
        try:
            if self.adapter_path:
                unwrapped = _unwrap_lora_layers(self.model)
                print(f"[lora] Unwrapped previous adapter ({unwrapped} layers)", file=sys.stderr)
                self.adapter_path = ""
            if want_adapter:
                apply_fn(self.model, want_adapter, backend)
                self.adapter_path = want_adapter
                print(f"[lora] Hot-swapped adapter in place: {pathlib.Path(want_adapter).name}", file=sys.stderr)
            self.clear_prefix_cache()
            _reclaim_metal_memory()
            return True
        except Exception as exc:
            print(f"NOTE: LoRA hot-swap fallback to reload ({format_clean_error(exc)})", file=sys.stderr)
            return False

    def get_lm(self, model_id: str, adapter_path: str | None, cap_gb: float = 28.0, req: dict | None = None):
        want_base = ("mlx-lm", model_id, True)
        want_adapter = adapter_path or ""
        if self.base_key == want_base and self.model is not None:
            if self._try_hotswap_adapter("mlx-lm", want_adapter):
                return self.model, self.tok_or_proc
        if self.model is not None:
            print("[session] Switching model -> releasing previous weights", file=sys.stderr)
            self.release()
        self.model, self.tok_or_proc = _load_lm_with_compat(model_id, adapter_path)
        self.base_key = want_base
        self.adapter_path = want_adapter
        self.has_rotating_cache = _model_has_rotating_kv_cache(self.model)
        self.supports_manual_prefix_cache = _model_supports_manual_prefix_cache(self.model)
        self.moe_offload_active = False
        return self.model, self.tok_or_proc

    def get_vlm(
        self,
        model_id: str,
        adapter_path: str | None,
        text_only: bool = True,
        cap_gb: float = 28.0,
        req: dict | None = None,
    ):
        want_base = ("mlx-vlm", model_id, text_only)
        want_adapter = adapter_path or ""
        if self.base_key == want_base and self.model is not None:
            if self._try_hotswap_adapter("mlx-vlm", want_adapter):
                return self.model, self.tok_or_proc
        if self.model is not None:
            print("[session] Switching VLM -> releasing previous weights", file=sys.stderr)
            self.release()
        self.model, self.tok_or_proc = _load_vlm_with_compat(model_id, adapter_path, text_only=text_only)
        self.base_key = want_base
        self.adapter_path = want_adapter
        self.has_rotating_cache = _model_has_rotating_kv_cache(self.model)
        self.supports_manual_prefix_cache = _model_supports_manual_prefix_cache(self.model)
        self.moe_offload_active = _maybe_enable_moe_offload(self.model, model_id, cap_gb, req or {})
        return self.model, self.tok_or_proc


def build_logit_processors(
    tokenizer,
    req: dict,
    session: MLXSessionCache | None = None,
    model_config: Any = None,
) -> list:
    processors = []
    dry_mult = float(req.get("dry_multiplier", 0.0))
    if dry_mult > 0.0 and tokenizer is not None:
        processors.append(make_dry_processor(
            tokenizer,
            multiplier=dry_mult,
            base=float(req.get("dry_base", 1.75)),
            allowed_length=int(req.get("dry_allowed_length", 2)),
        ))
        print(f"[sampler] DRY enabled (mult={dry_mult})", file=sys.stderr)

    if req.get("antislop_enabled") and tokenizer is not None:
        phrases = load_antislop_phrases(req.get("antislop_profile_path"))
        piece_cache = session.get_antislop_piece_cache(id(tokenizer)) if session is not None else None
        processors.append(make_antislop_processor(tokenizer, phrases, piece_cache=piece_cache))
        print(f"[sampler] Antislop enabled ({len(phrases)} phrases)", file=sys.stderr)

    json_schema = req.get("json_schema")
    gbnf = req.get("gbnf_grammar")
    if (json_schema or gbnf) and tokenizer is not None:
        if xgr_proc := try_make_xgrammar_processor(
            tokenizer,
            gbnf_grammar=gbnf if not json_schema else None,
            json_schema=json_schema,
            session=session,
            model_config=model_config,
        ):
            processors.append(xgr_proc)
            mode_note = f" ({_JSON_WHITESPACE_MODE['label']})" if json_schema and _JSON_WHITESPACE_MODE.get("label") else ""
            print(f"[sampler] xgrammar {'JSON Schema' if json_schema else 'GBNF'} enabled{mode_note}", file=sys.stderr)
    return processors


def _resolve_make_prompt_cache(backend: str):
    """Import make_prompt_cache / load_prompt_cache / save_prompt_cache for the active backend."""
    if backend == "mlx-vlm":
        for mod_name in ("mlx_vlm.models.cache", "mlx_lm.models.cache"):
            try:
                mod = importlib.import_module(mod_name)
                return (
                    getattr(mod, "make_prompt_cache"),
                    getattr(mod, "load_prompt_cache", None),
                    getattr(mod, "save_prompt_cache", None),
                )
            except Exception:
                continue
    from mlx_lm.models.cache import load_prompt_cache, make_prompt_cache, save_prompt_cache  # type: ignore
    return make_prompt_cache, load_prompt_cache, save_prompt_cache


def _prepare_prompt_cache(
    *,
    backend: str,
    model: Any,
    tokenizer: Any,
    model_id: str,
    adapter_path: str | None,
    sys_prefix: str,
    cache_path_str: str,
    kv_quant_active: bool,
    max_context_tokens: int,
    prefill_step_size: int,
    session: MLXSessionCache | None,
):
    """Return a ready-to-use prompt_cache (from in-memory snapshot, disk cache, or fresh chunked prefill)."""
    make_prompt_cache, load_prompt_cache, save_prompt_cache = _resolve_make_prompt_cache(backend)
    lm = getattr(model, "language_model", None) if backend == "mlx-vlm" else model
    if lm is None:
        lm = model

    # Avoid RotatingKVCache when kv_bits quantization is active!
    cache_max_kv = None if kv_quant_active else max_context_tokens
    digest = hashlib.sha256(
        f"{backend}\0{model_id}\0{adapter_path or ''}\0{cache_max_kv or 0}\0{sys_prefix}".encode("utf-8")
    ).hexdigest()

    # 1. Fastest path: in-memory prefix snapshot on active MLXSessionCache (0 disk I/O).
    if session is not None:
        snap = session.get_prefix_snapshot(digest)
        if snap is not None:
            states, metas = snap
            prompt_cache = _restore_cache_from_snapshot(lm, make_prompt_cache, states, metas, max_kv_size=cache_max_kv)
            print("[cache] Reused in-memory prefix snapshot", file=sys.stderr)
            return prompt_cache

    cache_path = pathlib.Path(cache_path_str)
    meta_path = cache_path.with_suffix(".meta.json")

    # 2. Warm disk cache fallback (e.g. first request of a new worker process).
    if load_prompt_cache is not None and cache_path.is_file() and meta_path.is_file():
        try:
            meta = json.loads(meta_path.read_text(encoding="utf-8"))
            if meta.get("sha256") == digest:
                loaded = load_prompt_cache(str(cache_path))
                if session is not None:
                    st, mt = _snapshot_cache_layers(loaded)
                    session.set_prefix_snapshot(digest, st, mt)
                    loaded = _restore_cache_from_snapshot(lm, make_prompt_cache, st, mt, max_kv_size=cache_max_kv)
                print(f"[cache] Reused prompt cache {cache_path.name}", file=sys.stderr)
                return loaded
        except Exception:
            pass

    # 3. Miss: chunked prefill of system prefix only (flat activation RAM).
    sys_tokens = tokenizer.encode(sys_prefix, add_special_tokens=False)
    if not sys_tokens:
        return None
    fresh = make_prompt_cache(lm, max_kv_size=cache_max_kv) if cache_max_kv is not None else make_prompt_cache(lm)
    _prefill_prompt_cache_chunked(lm, fresh, sys_tokens, step_size=prefill_step_size)

    if session is not None:
        st, mt = _snapshot_cache_layers(fresh)
        session.set_prefix_snapshot(digest, st, mt)
        # Re-hydrate from snapshot so first request does not mutate cached tensor buffers.
        fresh = _restore_cache_from_snapshot(lm, make_prompt_cache, st, mt, max_kv_size=cache_max_kv)

    if save_prompt_cache is not None:
        try:
            cache_path.parent.mkdir(parents=True, exist_ok=True)
            save_prompt_cache(str(cache_path), fresh)
            meta_path.write_text(json.dumps({"sha256": digest, "model": model_id, "backend": backend}), encoding="utf-8")
            print(f"[cache] Saved prompt cache {cache_path.name}", file=sys.stderr)
        except Exception:
            pass
    return fresh


def build_generate_kwargs(
    *,
    req: dict,
    supported_params: set[str],
    accepts_var_kw: bool,
    processors: list | None,
    has_rotating_cache: bool,
    moe_offload_active: bool = False,
    prompt_cache: Any = None,
    base_kwargs: dict[str, Any] | None = None,
) -> tuple[dict[str, Any], bool]:
    """Assemble safe generate() kwargs (used by both mlx-lm and mlx-vlm, and unit-tested offline)."""
    kwargs: dict[str, Any] = dict(base_kwargs or {})

    def _can_pass(name: str) -> bool:
        return name in supported_params or accepts_var_kw

    kv_kwargs, kv_quant_active = resolve_kv_kwargs(
        req,
        supported_params=supported_params,
        accepts_var_kw=accepts_var_kw,
        has_rotating_cache=has_rotating_cache,
    )
    kwargs.update(kv_kwargs)

    prefill_step = resolve_prefill_step_size(req, moe_offload_active=moe_offload_active)
    if _can_pass("prefill_step_size"):
        kwargs["prefill_step_size"] = prefill_step

    if processors:
        # Both mlx_lm.generate and mlx_vlm.generate expect `logits_processors` (plural).
        if _can_pass("logits_processors"):
            kwargs["logits_processors"] = processors

    if prompt_cache is not None and _can_pass("prompt_cache"):
        kwargs["prompt_cache"] = prompt_cache

    return kwargs, kv_quant_active


class _VLMLoadError(RuntimeError):
    """Raised ONLY when importing or loading a VLM checkpoint fails (safe to consider mlx-lm fallback)."""


_THINKING_BLOCK_PATTERNS = (
    re.compile(r"<think>.*?</think>", re.IGNORECASE | re.DOTALL),
    re.compile(r"<\|channel>.*?<channel\|>", re.DOTALL),
    re.compile(r"<\|thought\|>.*?<\|thought\|>", re.IGNORECASE | re.DOTALL),
    re.compile(r"<thought>.*?</thought>", re.IGNORECASE | re.DOTALL),
)


def strip_thinking_blocks(text: str) -> str:
    """Remove model chain-of-thought tags (<think>, Gemma 4 <|channel>, <thought>) from output."""
    if not text:
        return text
    cleaned = text
    for pat in _THINKING_BLOCK_PATTERNS:
        cleaned = pat.sub("", cleaned)
    # If an unclosed <think> appeared AFTER real content, trim only that trailing fragment.
    lower = cleaned.lower()
    open_idx = lower.find("<think>")
    if open_idx > 0 and "</think>" not in lower[open_idx:]:
        cleaned = cleaned[:open_idx]
    cleaned = cleaned.strip()
    return cleaned if cleaned else text.strip()


def _close_dangling_think_prompt(formatted: Any, enable_thinking: bool) -> Any:
    """If a template still opened <think> when thinking is disabled, close it cleanly before token 0."""
    if enable_thinking or not isinstance(formatted, str):
        return formatted
    if formatted.rstrip().endswith("<think>"):
        return formatted.rstrip() + "\n</think>\n"
    return formatted


def _apply_chat_template_vlm(
    apply_chat_template_fn: Callable,
    processor: Any,
    config: Any,
    messages: list[dict[str, Any]],
    *,
    num_images: int = 0,
    add_generation_prompt: bool = True,
    enable_thinking: bool = False,
) -> Any:
    """Call mlx_vlm apply_chat_template with enable_thinking=False when supported."""
    try:
        formatted = apply_chat_template_fn(
            processor,
            config,
            messages,
            num_images=num_images,
            add_generation_prompt=add_generation_prompt,
            enable_thinking=enable_thinking,
        )
    except TypeError:
        try:
            formatted = apply_chat_template_fn(
                processor,
                config,
                messages,
                num_images=num_images,
                add_generation_prompt=add_generation_prompt,
            )
        except TypeError:
            formatted = apply_chat_template_fn(processor, config, messages, num_images=num_images)
    if add_generation_prompt:
        formatted = _close_dangling_think_prompt(formatted, enable_thinking=enable_thinking)
    return formatted


def _apply_chat_template_lm(
    tokenizer: Any,
    messages: list[dict[str, Any]],
    *,
    add_generation_prompt: bool = True,
    enable_thinking: bool = False,
) -> str:
    """Call tokenizer.apply_chat_template with enable_thinking=False when supported."""
    try:
        formatted = tokenizer.apply_chat_template(
            messages,
            tokenize=False,
            add_generation_prompt=add_generation_prompt,
            enable_thinking=enable_thinking,
        )
    except TypeError:
        formatted = tokenizer.apply_chat_template(
            messages,
            tokenize=False,
            add_generation_prompt=add_generation_prompt,
        )
    if add_generation_prompt:
        formatted = _close_dangling_think_prompt(formatted, enable_thinking=enable_thinking)
    return str(formatted)


def _match_system_prefix(
    full_prompt: Any,
    candidate: Any,
    bos_token: str | None = None,
    guard_bos: bool = False,
) -> str | None:
    """Find a token-boundary-aligned system prefix inside `full_prompt`."""
    if not isinstance(full_prompt, str) or not isinstance(candidate, str) or not candidate:
        return None
    for cand in (candidate + "\n", candidate, candidate.rstrip("\n")):
        if cand and full_prompt.startswith(cand) and len(cand) < len(full_prompt):
            if guard_bos and bos_token and cand.startswith(bos_token):
                # Avoid slicing off <bos> on backends whose tokenizer re-prepends <bos> to the suffix.
                return None
            return cand
    return None


class _ThinkingStreamFilter:
    """Suppresses reasoning tags (<think>, Gemma <|channel>, <thought>) while streaming tokens live."""

    _TAG_PAIRS = (
        ("<think>", "</think>"),
        ("<|channel>", "<channel|>"),
        ("<|thought|>", "<|thought|>"),
        ("<thought>", "</thought>"),
    )
    _MAX_OPEN_LEN = max(len(a) for a, _ in _TAG_PAIRS)

    def __init__(self, preserve_thinking: bool = False) -> None:
        self.preserve_thinking = preserve_thinking
        self._buf: str = ""
        self._active_close: str | None = None

    def feed(self, piece: str) -> str:
        if not piece:
            return ""
        if self.preserve_thinking:
            return piece
        self._buf += piece
        out: list[str] = []
        while self._buf:
            if self._active_close is not None:
                lower = self._buf.lower()
                idx = lower.find(self._active_close)
                if idx == -1:
                    keep = len(self._active_close) - 1
                    if len(self._buf) > keep:
                        self._buf = self._buf[-keep:]
                    break
                self._buf = self._buf[idx + len(self._active_close):]
                self._active_close = None
                continue

            lower = self._buf.lower()
            earliest_idx = -1
            earliest_pair = None
            for open_tag, close_tag in self._TAG_PAIRS:
                i = lower.find(open_tag)
                if i != -1 and (earliest_idx == -1 or i < earliest_idx):
                    earliest_idx = i
                    earliest_pair = (open_tag, close_tag)

            if earliest_idx != -1 and earliest_pair is not None:
                if earliest_idx > 0:
                    out.append(self._buf[:earliest_idx])
                self._buf = self._buf[earliest_idx + len(earliest_pair[0]):]
                self._active_close = earliest_pair[1]
                continue

            # Hold back only enough trailing chars to catch a partial opening tag across token boundaries.
            safe = len(self._buf) - (self._MAX_OPEN_LEN - 1)
            if safe > 0:
                out.append(self._buf[:safe])
                self._buf = self._buf[safe:]
            break
        return "".join(out)

    def flush(self) -> str:
        if self.preserve_thinking:
            rem = self._buf
            self._buf = ""
            return rem
        if self._active_close is not None:
            self._buf = ""
            self._active_close = None
            return ""
        rem = self._buf
        self._buf = ""
        return rem


class GeneratedText(str):
    """A reply plus how it ended. Behaves as a plain `str` for callers that only need the text.

    finish_reason is one of:
      "stop"       the model ended the reply itself
      "length"     the reply hit max_tokens
      "blank_run"  stopped here: the reply turned into blanks
      "repeat_run" stopped here: the reply turned into one short unit repeated over and over
      "unknown"    the library gave no information
    """

    finish_reason: str
    completion_tokens: int | None
    blank_run_chars: int

    def __new__(
        cls,
        text: str = "",
        finish_reason: str = "unknown",
        completion_tokens: int | None = None,
        blank_run_chars: int = 0,
    ):
        obj = super().__new__(cls, text)
        obj.finish_reason = finish_reason
        obj.completion_tokens = completion_tokens
        obj.blank_run_chars = blank_run_chars
        return obj


def _is_blank_char(ch: str) -> bool:
    return ch.isspace() or ch in _INVISIBLE_CHARS


def _trailing_blank_count(text: str) -> int:
    count = 0
    for ch in reversed(text):
        if not _is_blank_char(ch):
            break
        count += 1
    return count


def _longest_blank_run(text: str) -> int:
    best = 0
    run = 0
    for ch in text:
        if _is_blank_char(ch):
            run += 1
            if run > best:
                best = run
        else:
            run = 0
    return best


def _strip_trailing_blanks(text: str) -> str:
    return text[: len(text) - _trailing_blank_count(text)]


def _repeat_run_period(
    tail: str,
    limit: int = REPEAT_RUN_LIMIT_CHARS,
    max_period: int = REPEAT_RUN_MAX_PERIOD,
) -> int:
    """Return p > 0 when the last `limit` characters are one unit of p characters repeated, else 0."""
    if len(tail) < limit + max_period:
        return 0
    window = tail[-limit:]
    for period in range(1, max_period + 1):
        if window == tail[-limit - period:-period]:
            return period
    return 0


def _label_finished_text(text: str, max_tokens: int | None = None) -> GeneratedText:
    """Label a reply produced without streaming. The guards cannot stop it early, only flag it."""
    del max_tokens  # token counts are not available on this path
    longest = _longest_blank_run(text)
    if longest >= BLANK_RUN_LIMIT_CHARS:
        return GeneratedText(_strip_trailing_blanks(text), "blank_run", None, longest)
    if _repeat_run_period(text):
        return GeneratedText(text, "repeat_run", None, 0)
    return GeneratedText(text, "unknown", None, 0)


def _consume_token_stream(
    stream_iter,
    *,
    on_delta: Callable[[str], None] | None,
    preserve_thinking: bool,
    flush_interval_sec: float = 0.065,
    max_tokens: int | None = None,
) -> GeneratedText:
    """Iterate an MLX stream_generate generator, batching clean text deltas to `on_delta`.

    Runs for every request (with or without `on_delta`) so the runaway-output guards always
    apply: generation is stopped once the reply has turned into blanks or into a short repeat.
    """
    raw_parts: list[str] = []
    filt = _ThinkingStreamFilter(preserve_thinking=preserve_thinking)
    pending: list[str] = []
    pending_len = 0
    last_flush = time.monotonic()
    blank_run = 0
    repeat_tail = ""
    chars_since_repeat_check = 0
    finish_reason: str | None = None
    yielded_items = 0
    reported_tokens: int | None = None

    def _emit_pending(force: bool = False) -> None:
        nonlocal pending_len, last_flush
        if on_delta is None or not pending:
            return
        now = time.monotonic()
        if force or pending_len >= 24 or (now - last_flush) >= flush_interval_sec:
            chunk = "".join(pending)
            pending.clear()
            pending_len = 0
            last_flush = now
            if chunk:
                on_delta(chunk)

    for item in stream_iter:
        yielded_items += 1
        item_finish = getattr(item, "finish_reason", None)
        if item_finish:
            finish_reason = str(item_finish)
        gen_tokens = getattr(item, "generation_tokens", None)
        if isinstance(gen_tokens, int) and not isinstance(gen_tokens, bool) and gen_tokens > 0:
            reported_tokens = gen_tokens
        seg = item.text if hasattr(item, "text") else str(item)
        if not seg:
            continue
        raw_parts.append(seg)

        trailing = _trailing_blank_count(seg)
        blank_run = blank_run + len(seg) if trailing == len(seg) else trailing
        if blank_run >= BLANK_RUN_LIMIT_CHARS:
            finish_reason = "blank_run"
            break
        repeat_tail = (repeat_tail + seg)[-(REPEAT_RUN_LIMIT_CHARS + REPEAT_RUN_MAX_PERIOD):]
        chars_since_repeat_check += len(seg)
        if chars_since_repeat_check >= 16:
            chars_since_repeat_check = 0
            if _repeat_run_period(repeat_tail):
                finish_reason = "repeat_run"
                break

        if on_delta is not None:
            clean_seg = filt.feed(seg)
            if clean_seg:
                pending.append(clean_seg)
                pending_len += len(clean_seg)
                _emit_pending(force=False)

    stopped_by_guard = finish_reason in ("blank_run", "repeat_run")
    if stopped_by_guard:
        # Stop the model now instead of letting it run on to max_tokens.
        closer = getattr(stream_iter, "close", None)
        if callable(closer):
            try:
                closer()
            except Exception:
                pass

    if on_delta is not None:
        tail = filt.flush()
        if tail:
            pending.append(tail)
            pending_len += len(tail)
        _emit_pending(force=True)

    tokens = reported_tokens if reported_tokens is not None else (yielded_items or None)
    if finish_reason is None:
        if max_tokens and tokens is not None and tokens >= int(max_tokens):
            finish_reason = "length"
        else:
            finish_reason = "stop" if yielded_items else "unknown"

    full = "".join(raw_parts)
    stopped_blank_chars = blank_run if finish_reason == "blank_run" else 0
    if finish_reason == "blank_run":
        full = _strip_trailing_blanks(full)
        print(
            f"[guard] Stopped the reply after {stopped_blank_chars} blank characters in a row "
            f"({tokens if tokens is not None else '?'} tokens written).",
            file=sys.stderr,
        )
    elif finish_reason == "repeat_run":
        print(
            f"[guard] Stopped the reply: it was repeating the same few characters "
            f"({tokens if tokens is not None else '?'} tokens written).",
            file=sys.stderr,
        )
    cleaned = full if preserve_thinking else strip_thinking_blocks(full)
    return GeneratedText(cleaned, finish_reason, tokens, stopped_blank_chars)


def generate_text_vlm(
    req: dict,
    cap_gb: float,
    session: MLXSessionCache | None = None,
    on_delta: Callable[[str], None] | None = None,
) -> str:
    import mlx.core as mx  # type: ignore

    ensure_runtime_packages(["tiktoken", "xgrammar"])
    try:
        from mlx_vlm import generate as vlm_generate  # type: ignore
        from mlx_vlm.prompt_utils import apply_chat_template  # type: ignore
    except ImportError as exc:
        raise _VLMLoadError(
            "Model requires mlx-vlm (text-only multimodal backbone). "
            "Open Studio Hub → Apps and click Update Runtime."
        ) from exc

    # Always stream (even when nobody listens for deltas) so the runaway-output guards can stop a reply.
    vlm_stream_generate = None
    try:
        from mlx_vlm import stream_generate as _vlm_stream  # type: ignore
        vlm_stream_generate = _vlm_stream
    except Exception:
        vlm_stream_generate = None

    vlm_generate_step = None
    try:
        from mlx_vlm.generate import generate_step as _vlm_step  # type: ignore
        vlm_generate_step = _vlm_step
    except Exception:
        pass

    model_id = req["model"]
    adapter_path = req.get("lora_adapter_path") or None
    images = [p for p in (req.get("images") or []) if p and pathlib.Path(p).is_file()]
    text_only = len(images) == 0
    enable_thinking = bool(req.get("enable_thinking", False))
    preserve_thinking = bool(req.get("preserve_thinking", False))
    mode_desc = f"multimodal, {len(images)} img" if images else "text-only"
    print(f"[backend] mlx-vlm ({mode_desc}) model={model_id} cap={cap_gb:.1f}GB", file=sys.stderr)

    with _metal_inference_guard(cap_gb):
        if req.get("seed") is not None:
            mx.random.seed(int(req["seed"]))

        try:
            if session is not None:
                model, processor = session.get_vlm(model_id, adapter_path, text_only=text_only, cap_gb=cap_gb, req=req)
                has_rotating = session.has_rotating_cache
                supports_prefix_cache = session.supports_manual_prefix_cache
                moe_offload_active = session.moe_offload_active
            else:
                model, processor = _load_vlm_with_compat(model_id, adapter_path, text_only=text_only)
                has_rotating = _model_has_rotating_kv_cache(model)
                supports_prefix_cache = _model_supports_manual_prefix_cache(model)
                moe_offload_active = _maybe_enable_moe_offload(model, model_id, cap_gb, req)
        except Exception as load_exc:
            raise _VLMLoadError(str(load_exc)) from load_exc

        system = req.get("system", "")
        user_prompt = req["prompt"]
        messages = []
        if system:
            messages.append({"role": "system", "content": system})
        messages.append({"role": "user", "content": user_prompt})
        formatted = _apply_chat_template_vlm(
            apply_chat_template,
            processor,
            model.config,
            messages,
            num_images=len(images),
            add_generation_prompt=True,
            enable_thinking=enable_thinking,
        )

        supported_params, accepts_var_kw = _collect_supported_params(vlm_generate, vlm_stream_generate, vlm_generate_step)
        tok = getattr(processor, "tokenizer", processor)
        _, kv_quant_active = resolve_kv_kwargs(
            req,
            supported_params=supported_params,
            accepts_var_kw=accepts_var_kw,
            has_rotating_cache=has_rotating,
        )
        prefill_step = resolve_prefill_step_size(req, moe_offload_active=moe_offload_active)

        # In-memory (and optional disk) prompt caching for text-only VLM passes when bit-exact.
        prompt_cache = None
        cache_path_str = req.get("prompt_cache_path")
        can_prompt_cache = (
            text_only
            and supports_prefix_cache
            and bool(cache_path_str)
            and bool(system)
            and ("prompt_cache" in supported_params or accepts_var_kw)
        )
        if can_prompt_cache and tok is not None:
            try:
                sys_candidate = _apply_chat_template_vlm(
                    apply_chat_template,
                    processor,
                    model.config,
                    [{"role": "system", "content": system}],
                    num_images=0,
                    add_generation_prompt=False,
                    enable_thinking=enable_thinking,
                )
                bos_tok = getattr(tok, "bos_token", None)
                sys_prefix = _match_system_prefix(formatted, sys_candidate, bos_token=bos_tok, guard_bos=True)
                if sys_prefix is None:
                    templater = tok if (hasattr(tok, "apply_chat_template") and getattr(tok, "chat_template", None)) else (
                        processor if (hasattr(processor, "apply_chat_template") and getattr(processor, "chat_template", None)) else None
                    )
                    if templater is not None:
                        fallback_cand = _apply_chat_template_lm(
                            templater,
                            [{"role": "system", "content": system}],
                            add_generation_prompt=False,
                            enable_thinking=enable_thinking,
                        )
                        sys_prefix = _match_system_prefix(formatted, fallback_cand, bos_token=bos_tok, guard_bos=True)
                if sys_prefix:
                    prompt_cache = _prepare_prompt_cache(
                        backend="mlx-vlm",
                        model=model,
                        tokenizer=tok,
                        model_id=model_id,
                        adapter_path=adapter_path,
                        sys_prefix=sys_prefix,
                        cache_path_str=str(cache_path_str),
                        kv_quant_active=kv_quant_active,
                        max_context_tokens=int(req.get("max_context_tokens", 16384)),
                        prefill_step_size=prefill_step,
                        session=session,
                    )
                    if prompt_cache is not None:
                        formatted = formatted[len(sys_prefix):]
            except Exception as exc:
                print(f"NOTE: mlx-vlm prompt cache skipped ({format_clean_error(exc)})", file=sys.stderr)
                prompt_cache = None

        if prompt_cache is None:
            _reset_model_position_state(model)
        processors = build_logit_processors(
            tok,
            req,
            session=session,
            model_config=getattr(model, "config", None),
        )
        base_kwargs: dict[str, Any] = {
            "max_tokens": int(req.get("max_tokens", 2048)),
            "temperature": float(req.get("temperature", 0.7)),
            "verbose": False,
        }
        if images:
            base_kwargs["image"] = images

        gen_kwargs, _ = build_generate_kwargs(
            req=req,
            supported_params=supported_params,
            accepts_var_kw=accepts_var_kw,
            processors=processors,
            has_rotating_cache=has_rotating,
            moe_offload_active=moe_offload_active,
            prompt_cache=prompt_cache,
            base_kwargs=base_kwargs,
        )

        if vlm_stream_generate is not None:
            stream_kw = dict(gen_kwargs)
            stream_kw.pop("verbose", None)
            return _consume_token_stream(
                vlm_stream_generate(model, processor, formatted, **stream_kw),
                on_delta=on_delta,
                preserve_thinking=preserve_thinking,
                max_tokens=int(base_kwargs["max_tokens"]),
            )

        result = vlm_generate(model, processor, formatted, **gen_kwargs)
        text = result.text if hasattr(result, "text") else str(result)
        cleaned = text if preserve_thinking else strip_thinking_blocks(text)
        if on_delta is not None and cleaned:
            on_delta(cleaned)
        return _label_finished_text(cleaned)


_TEST_REPLY_STATE: dict[str, Any] = {"path": None, "specs": [], "used": set()}


class _ScriptedStreamItem:
    """Stand-in for an MLX stream item (same attributes the stream consumer reads)."""

    __slots__ = ("text", "finish_reason", "generation_tokens")

    def __init__(self, text: str, finish_reason: str | None, generation_tokens: int) -> None:
        self.text = text
        self.finish_reason = finish_reason
        self.generation_tokens = generation_tokens


def _scripted_test_reply(
    req: dict,
    on_delta: Callable[[str], None] | None,
) -> GeneratedText | None:
    """Test hook: replay scripted replies through the real stream consumer, guards included.

    `STUDIO_MLX_TEST_REPLIES=<json file>` holds a list of entries. Each entry is used once, in
    order, by the first request it matches (unless `"sticky": true`):
      "when"            text the prompt must contain (optional)
      "has_json_schema" only match requests with / without JSON forcing (optional)
      "text"            reply text
      "then_blanks"     number of blank characters written after the text
      "then_repeat"     ["unit", count] written after the text
      "finish_reason"   reported by the fake library when the reply runs to its end (default "stop")
      "error"           raise this message instead of replying
    This lets the whole Swift <-> Python path be tested without MLX or a model.
    """
    path = os.environ.get("STUDIO_MLX_TEST_REPLIES")
    if not path:
        return None
    state = _TEST_REPLY_STATE
    if state["path"] != path:
        state["path"] = path
        state["specs"] = json.loads(pathlib.Path(path).read_text(encoding="utf-8"))
        state["used"] = set()
    prompt = str(req.get("prompt", ""))
    for idx, spec in enumerate(state["specs"]):
        if idx in state["used"]:
            continue
        when = spec.get("when")
        if when and str(when) not in prompt:
            continue
        if "has_json_schema" in spec and bool(spec["has_json_schema"]) != bool(req.get("json_schema")):
            continue
        if not spec.get("sticky"):
            state["used"].add(idx)
        if spec.get("error"):
            raise RuntimeError(str(spec["error"]))

        def _items(spec: dict = spec):
            text = str(spec.get("text", ""))
            count = 0
            for start in range(0, len(text), 8):
                count += 1
                yield _ScriptedStreamItem(text[start:start + 8], None, count)
            for _ in range(int(spec.get("then_blanks", 0))):
                count += 1
                yield _ScriptedStreamItem(" ", None, count)
            repeat = spec.get("then_repeat")
            if repeat:
                for _ in range(int(repeat[1])):
                    count += 1
                    yield _ScriptedStreamItem(str(repeat[0]), None, count)
            yield _ScriptedStreamItem("", str(spec.get("finish_reason", "stop")), count)

        return _consume_token_stream(
            _items(),
            on_delta=on_delta,
            preserve_thinking=False,
            flush_interval_sec=0.0,
            max_tokens=int(req.get("max_tokens", 2048)),
        )
    raise RuntimeError("STUDIO_MLX_TEST_REPLIES has no reply left for this prompt")


def generate_text(
    req: dict,
    session: MLXSessionCache | None = None,
    on_delta: Callable[[str], None] | None = None,
) -> GeneratedText:
    """Generate one reply. The returned `GeneratedText` is a `str` that also says how it ended."""
    scripted = _scripted_test_reply(req, on_delta)
    if scripted is not None:
        return scripted
    if (session is not None and session.echo_mode) or os.environ.get("STUDIO_MLX_TEST_ECHO") == "1":
        payload = json.dumps({
            "echo_model": req.get("model"),
            "echo_prompt": req.get("prompt"),
            "dry_multiplier": req.get("dry_multiplier", 0.0),
            "antislop_enabled": req.get("antislop_enabled", False),
            "kv_bits": req.get("kv_bits"),
            "quantized_kv_start": req.get("quantized_kv_start", DEFAULT_QUANTIZED_KV_START),
            "has_grammar": bool(req.get("gbnf_grammar")),
            "has_json_schema": bool(req.get("json_schema")),
        })
        if on_delta is not None:
            mid = max(1, len(payload) // 2)
            on_delta(payload[:mid])
            on_delta(payload[mid:])
        return GeneratedText(payload, "stop", None, 0)

    ensure_runtime_packages(["tiktoken", "xgrammar"])
    cap_gb = clamp_memory_cap_gb(req.get("memory_cap_gb", 28.0))
    model_id = req["model"]
    backend = detect_mlx_backend(model_id, req.get("backend", "auto"))
    if backend == "mlx-vlm":
        images = [p for p in (req.get("images") or []) if p and pathlib.Path(p).is_file()]
        try:
            return generate_text_vlm(req, cap_gb, session=session, on_delta=on_delta)
        except _VLMLoadError as vlm_exc:
            # Only fall back to mlx-lm if loading the VLM itself failed (e.g. an mlx-lm-converted
            # text-only checkpoint). Generation-time errors propagate cleanly without unloading weights.
            err_l = str(vlm_exc).lower()
            is_network_or_auth = any(k in err_l for k in ("401", "403", "404", "gated", "connection", "timeout", "offline", "no space"))
            if not images and not is_network_or_auth and importlib.util.find_spec("mlx_lm") is not None:
                print(f"[backend] mlx-vlm load failed ({format_clean_error(vlm_exc)}); falling back to mlx-lm.", file=sys.stderr)
            else:
                raise

    import mlx.core as mx  # type: ignore
    from mlx_lm import generate  # type: ignore
    from mlx_lm.sample_utils import make_sampler  # type: ignore

    # Always stream (even when nobody listens for deltas) so the runaway-output guards can stop a reply.
    lm_stream_generate = None
    try:
        from mlx_lm import stream_generate as _lm_stream  # type: ignore
        lm_stream_generate = _lm_stream
    except Exception:
        lm_stream_generate = None

    lm_generate_step = None
    try:
        from mlx_lm.generate import generate_step as _lm_step  # type: ignore
        lm_generate_step = _lm_step
    except Exception:
        pass

    adapter_path = req.get("lora_adapter_path") or None
    enable_thinking = bool(req.get("enable_thinking", False))
    preserve_thinking = bool(req.get("preserve_thinking", False))

    with _metal_inference_guard(cap_gb):
        if req.get("seed") is not None:
            mx.random.seed(int(req["seed"]))

        if session is not None:
            model, tokenizer = session.get_lm(model_id, adapter_path, cap_gb=cap_gb, req=req)
            has_rotating = session.has_rotating_cache
            supports_prefix_cache = session.supports_manual_prefix_cache
        else:
            model, tokenizer = _load_lm_with_compat(model_id, adapter_path)
            has_rotating = _model_has_rotating_kv_cache(model)
            supports_prefix_cache = _model_supports_manual_prefix_cache(model)

        system = req.get("system", "")
        user_prompt = req["prompt"]
        messages = []
        if system:
            messages.append({"role": "system", "content": system})
        messages.append({"role": "user", "content": user_prompt})
        if hasattr(tokenizer, "apply_chat_template") and tokenizer.chat_template:
            full_prompt = _apply_chat_template_lm(
                tokenizer,
                messages,
                add_generation_prompt=True,
                enable_thinking=enable_thinking,
            )
        else:
            full_prompt = f"{system}\n\n{user_prompt}" if system else user_prompt

        supported_params, accepts_var_kw = _collect_supported_params(generate, lm_stream_generate, lm_generate_step)
        _, kv_quant_active = resolve_kv_kwargs(
            req,
            supported_params=supported_params,
            accepts_var_kw=accepts_var_kw,
            has_rotating_cache=has_rotating,
        )
        prefill_step = resolve_prefill_step_size(req, moe_offload_active=False)

        # In-memory (and optional disk) prompt-cache snapshot keyed by model + adapter + system prefix.
        prompt_cache = None
        cache_path_str = req.get("prompt_cache_path")
        sys_prefix = None
        if supports_prefix_cache and cache_path_str and system:
            if hasattr(tokenizer, "apply_chat_template") and tokenizer.chat_template:
                try:
                    candidate = _apply_chat_template_lm(
                        tokenizer,
                        [{"role": "system", "content": system}],
                        add_generation_prompt=False,
                        enable_thinking=enable_thinking,
                    )
                    sys_prefix = _match_system_prefix(full_prompt, candidate)
                except Exception:
                    sys_prefix = None
            else:
                candidate = f"{system}\n\n"
                if full_prompt.startswith(candidate):
                    sys_prefix = candidate

        if supports_prefix_cache and cache_path_str and sys_prefix:
            try:
                prompt_cache = _prepare_prompt_cache(
                    backend="mlx-lm",
                    model=model,
                    tokenizer=tokenizer,
                    model_id=model_id,
                    adapter_path=adapter_path,
                    sys_prefix=sys_prefix,
                    cache_path_str=str(cache_path_str),
                    kv_quant_active=kv_quant_active,
                    max_context_tokens=int(req.get("max_context_tokens", 16384)),
                    prefill_step_size=prefill_step,
                    session=session,
                )
                if prompt_cache is not None:
                    full_prompt = full_prompt[len(sys_prefix):]
            except Exception as exc:
                print(f"NOTE: prompt cache skipped ({format_clean_error(exc)})", file=sys.stderr)
                prompt_cache = None

        if prompt_cache is None:
            _reset_model_position_state(model)
        processors = build_logit_processors(
            tokenizer,
            req,
            session=session,
            model_config=getattr(model, "config", None),
        )
        sampler = make_sampler(temp=float(req.get("temperature", 0.7)), min_p=0.05)

        kwargs, _ = build_generate_kwargs(
            req=req,
            supported_params=supported_params,
            accepts_var_kw=accepts_var_kw,
            processors=processors,
            has_rotating_cache=has_rotating,
            moe_offload_active=False,
            prompt_cache=prompt_cache,
            base_kwargs={
                "prompt": full_prompt,
                "max_tokens": int(req.get("max_tokens", 2048)),
                "sampler": sampler,
                "verbose": False,
            },
        )
        if lm_stream_generate is not None:
            stream_kw = dict(kwargs)
            stream_kw.pop("verbose", None)
            return _consume_token_stream(
                lm_stream_generate(model, tokenizer, **stream_kw),
                on_delta=on_delta,
                preserve_thinking=preserve_thinking,
                max_tokens=int(req.get("max_tokens", 2048)),
            )

        text = generate(model, tokenizer, **kwargs)
        cleaned = text if preserve_thinking else strip_thinking_blocks(text)
        if on_delta is not None and cleaned:
            on_delta(cleaned)
        return _label_finished_text(cleaned)


def _finish_metadata(text: Any) -> dict[str, Any]:
    """How a reply ended, for the JSONL reply and the one-shot stderr line."""
    meta: dict[str, Any] = {"finish_reason": str(getattr(text, "finish_reason", "unknown") or "unknown")}
    tokens = getattr(text, "completion_tokens", None)
    if isinstance(tokens, int) and not isinstance(tokens, bool):
        meta["completion_tokens"] = tokens
    blanks = getattr(text, "blank_run_chars", 0)
    if isinstance(blanks, int) and blanks > 0:
        meta["blank_run_chars"] = blanks
    return meta


def run_generate(req: dict) -> int:
    try:
        text = generate_text(req, session=None)
    except Exception as exc:
        print(f"ERROR: {format_clean_error(exc)}", file=sys.stderr)
        return 31
    finally:
        _reclaim_metal_memory()
    # One-shot mode prints only the text on stdout; how it ended goes to stderr as one JSON line.
    print(f"[finish] {json.dumps(_finish_metadata(text))}", file=sys.stderr)
    sys.stdout.write(text)
    sys.stdout.flush()
    return 0


def serve_jsonl_stream(in_stream, out_stream, session: MLXSessionCache) -> int:
    """Persistent single-load JSONL server loop: one JSON request per line -> streaming delta(s) + final reply."""
    try:
        for raw_line in in_stream:
            line = raw_line.strip()
            if not line:
                continue
            try:
                req = json.loads(line)
                if req.get("command") == "shutdown":
                    out_stream.write(json.dumps({"ok": True, "text": ""}) + "\n")
                    out_stream.flush()
                    break

                wants_stream = bool(req.get("stream", False))

                def _send_delta(chunk: str) -> None:
                    out_stream.write(json.dumps({"ok": True, "delta": chunk}) + "\n")
                    out_stream.flush()

                text = generate_text(req, session=session, on_delta=_send_delta if wants_stream else None)
                reply: dict[str, Any] = {"ok": True, "text": str(text)}
                reply.update(_finish_metadata(text))
                if wants_stream:
                    reply["done"] = True
                out_stream.write(json.dumps(reply) + "\n")
                out_stream.flush()
            except BrokenPipeError:
                if out_stream is sys.stdout:
                    try:
                        devnull_fd = os.open(os.devnull, os.O_WRONLY)
                        os.dup2(devnull_fd, sys.stdout.fileno())
                        os.close(devnull_fd)
                    except OSError:
                        pass
                break
            except Exception as exc:
                try:
                    out_stream.write(json.dumps({"ok": False, "error": format_clean_error(exc)}) + "\n")
                    out_stream.flush()
                except BrokenPipeError:
                    if out_stream is sys.stdout:
                        try:
                            devnull_fd = os.open(os.devnull, os.O_WRONLY)
                            os.dup2(devnull_fd, sys.stdout.fileno())
                            os.close(devnull_fd)
                        except OSError:
                            pass
                    break
            finally:
                _reclaim_metal_memory()
    finally:
        session.release()
    return 0


def self_test() -> int:
    # 1. DRY penalty test
    hist = [10, 20, 30, 40, 10, 20, 30]
    pen = compute_dry_penalties(hist, multiplier=0.8, base=1.75, allowed_length=2, breakers={99})
    assert 40 in pen and abs(pen[40] - 0.8 * 1.75) < 1e-6, f"Unexpected DRY penalties: {pen}"
    hist_broken = [10, 99, 20, 30, 40, 10, 99, 20, 30]
    pen2 = compute_dry_penalties(hist_broken, multiplier=0.8, base=1.75, allowed_length=2, breakers={99})
    assert 40 in pen2 and abs(pen2[40] - 0.8) < 1e-6, f"Unexpected broken DRY penalties: {pen2}"

    # 2. Antislop completion test
    banned = find_antislop_completions(
        "Let us weave a ",
        {1: "tapestry", 2: "cable", 3: "rope"},
        ["tapestry", "in a world where"],
    )
    assert banned == [1], f"Unexpected banned: {banned}"
    banned2 = find_antislop_completions("over", {1: "delve"}, ["delve"])
    assert banned2 == [], f"False positive boundary match: {banned2}"

    # 3. Default phrase loader
    phrases = load_antislop_phrases(None)
    assert "delve" in phrases and "tapestry" in phrases

    # 4. Memory cap & backend dispatch (including text-only VLM conversions -> mlx-lm)
    assert clamp_memory_cap_gb(40) == 40.0
    assert clamp_memory_cap_gb(64) == 44.0
    assert clamp_memory_cap_gb(None) == 28.0
    assert detect_mlx_backend("mlx-community/Qwen4-35B-A3B-4bit") == "mlx-vlm"
    assert detect_mlx_backend("mlx-community/Qwen4-35B-A3B-4bit-text") == "mlx-lm"
    assert detect_mlx_backend("mlx-community/Qwen4-35B-A3B-oQ4e-mtp") == "mlx-vlm"
    assert detect_mlx_backend("mlx-community/Qwen4-35B-A3B-oQ6e-mtp") == "mlx-vlm"
    assert detect_mlx_backend("mlx-community/gemma-4-31b-it-8bit") == "mlx-vlm"
    assert detect_mlx_backend("mlx-community/gemma-4-26B-A4B-it-qat-OptiQ-4bit") == "mlx-vlm"
    assert detect_mlx_backend("mlx-community/gemma-4-26B-A4B-text-only-4bit") == "mlx-lm"
    assert detect_mlx_backend("mlx-community/Qwen3-30B-A3B-4bit-DWQ") == "mlx-lm"
    assert detect_mlx_backend("mlx-community/Qwen3-30B-A3B-4bit-DWQ", "mlx-vlm") == "mlx-vlm"

    # 5. KV quantization mutual exclusion with max_kv_size + quantized_kv_start + RotatingKVCache guard + logits_processors plural
    all_params = {"kv_bits", "quantized_kv_start", "max_kv_size", "prefill_step_size", "logits_processors", "prompt_cache"}
    dummy_proc = [lambda t, l: l]
    kw_quant, active_q = build_generate_kwargs(
        req={"kv_bits": 8, "max_context_tokens": 16384},
        supported_params=all_params,
        accepts_var_kw=False,
        processors=dummy_proc,
        has_rotating_cache=False,
    )
    assert active_q is True
    assert kw_quant["kv_bits"] == 8
    assert kw_quant["quantized_kv_start"] == 512
    assert "max_kv_size" not in kw_quant, f"max_kv_size must be omitted when kv_bits is active: {kw_quant}"
    assert kw_quant["prefill_step_size"] == 512
    assert "logits_processors" in kw_quant and "logit_processors" not in kw_quant

    # RotatingKVCache model (e.g. Gemma 4 sliding-window) skips kv_bits and keeps max_kv_size
    kw_rot, active_rot = build_generate_kwargs(
        req={"kv_bits": 8, "max_context_tokens": 8192},
        supported_params=all_params,
        accepts_var_kw=False,
        processors=dummy_proc,
        has_rotating_cache=True,
    )
    assert active_rot is False
    assert "kv_bits" not in kw_rot
    assert kw_rot["max_kv_size"] == 8192

    # Explicit kv_bits=None uses max_kv_size
    kw_fp16, active_fp16 = build_generate_kwargs(
        req={"kv_bits": None, "max_context_tokens": 4096},
        supported_params=all_params,
        accepts_var_kw=False,
        processors=None,
        has_rotating_cache=False,
    )
    assert active_fp16 is False and kw_fp16["max_kv_size"] == 4096 and "logits_processors" not in kw_fp16

    # 6. Text-only VLM tower stripping & RotatingKVCache detection
    class _FakeRotatingKVCache:
        def to_quantized(self, *a, **kw):
            raise NotImplementedError("RotatingKVCache Quantization NYI")

    class _FakeStandardKVCache:
        def to_quantized(self, *a, **kw):
            return self

    class _FakeLM:
        def __init__(self, rotating: bool):
            self._rotating = rotating

        def make_cache(self):
            return [_FakeRotatingKVCache() if self._rotating else _FakeStandardKVCache()]

    class _FakeVLM:
        def __init__(self, rotating: bool):
            self.language_model = _FakeLM(rotating)
            self.vision_tower = object()
            self.audio_tower = object()
            self.multi_modal_projector = object()

    vlm_rot = _FakeVLM(rotating=True)
    assert _model_has_rotating_kv_cache(vlm_rot) is True
    vlm_std = _FakeVLM(rotating=False)
    assert _model_has_rotating_kv_cache(vlm_std) is False
    stripped = _strip_unused_vlm_towers(vlm_std)
    assert set(stripped) == {"vision_tower", "audio_tower", "multi_modal_projector"}
    assert vlm_std.vision_tower is None and vlm_std.audio_tower is None and vlm_std.language_model is not None

    # 7. LoRA unwrap & in-place hot-swap without reloading base model
    class _FakeLinear:
        pass

    class _FakeLoRA:
        def __init__(self, base, tag):
            self.linear = base
            self.lora_a = tag
            self.lora_b = tag

    class _FakeBlock:
        def __init__(self):
            self.q_proj = _FakeLinear()

    class _FakeModel:
        def __init__(self):
            self.layers = [_FakeBlock()]

    base_model = _FakeModel()
    orig_proj = base_model.layers[0].q_proj
    sess = MLXSessionCache(echo_mode=True)
    sess.base_key = ("mlx-lm", "demo-model", True)
    sess.model = base_model
    sess.set_prefix_snapshot("d1", ["s"], ["m"])

    def _fake_apply(m, path, _backend):
        m.layers[0].q_proj = _FakeLoRA(m.layers[0].q_proj, path)

    assert sess._try_hotswap_adapter("mlx-lm", "/tmp/writer_lora", apply_fn=_fake_apply) is True
    assert isinstance(base_model.layers[0].q_proj, _FakeLoRA) and base_model.layers[0].q_proj.lora_a == "/tmp/writer_lora"
    assert sess.prefix_cache_key is None, "LoRA swap must invalidate prefix KV cache"
    assert sess._try_hotswap_adapter("mlx-lm", "/tmp/director_lora", apply_fn=_fake_apply) is True
    assert isinstance(base_model.layers[0].q_proj, _FakeLoRA) and base_model.layers[0].q_proj.lora_a == "/tmp/director_lora"
    assert base_model.layers[0].q_proj.linear is orig_proj, "Base projection must stay identical across LoRA hot-swaps"
    assert sess._try_hotswap_adapter("mlx-lm", "", apply_fn=_fake_apply) is True
    assert base_model.layers[0].q_proj is orig_proj, "Unwrapping LoRA must restore exact base projection"

    # 8. Bitmask GPU-unpack logic + non-callable MLX Dtype regression test
    class _FakeDtype:
        """Mirrors mlx.core.Dtype: intentionally NOT callable (calling raises TypeError)."""
        def __init__(self, name: str):
            self.name = name

    class _FakeMXArray:
        def __init__(self, data, dtype):
            self._data = data
            self.dtype = dtype

        @property
        def ndim(self) -> int:
            if isinstance(self._data, list):
                if self._data and isinstance(self._data[0], list):
                    return 2
                return 1
            return 0

        @property
        def shape(self) -> tuple[int, ...]:
            if self.ndim == 0:
                return ()
            if self.ndim == 1:
                return (len(self._data),)
            return (len(self._data), len(self._data[0]))

        def tolist(self):
            return self._data

        def __getitem__(self, key):
            if isinstance(key, tuple) and len(key) == 2:
                r, c = key
                if r is None and c == slice(None):
                    return _FakeMXArray([list(self._data)], self.dtype)
                if r == slice(None) and c is None:
                    return _FakeMXArray([[x] for x in self._data], self.dtype)
                if isinstance(r, int) and isinstance(c, slice):
                    return _FakeMXArray(self._data[r][c], self.dtype)
            if isinstance(key, slice):
                return _FakeMXArray(self._data[key], self.dtype)
            raise KeyError(key)

        def __rshift__(self, other):
            # Broadcast (N, 1) >> (1, 32)
            rows = []
            for r in self._data:
                w = int(r[0])
                rows.append([w >> int(s) for s in other._data[0]])
            return _FakeMXArray(rows, self.dtype)

        def __and__(self, other):
            mask = int(other._data)
            return _FakeMXArray([[v & mask for v in row] for row in self._data], self.dtype)

        def reshape(self, n: int):
            assert n == -1
            flat = [v for row in self._data for v in row]
            return _FakeMXArray(flat, self.dtype)

        def __ne__(self, other):
            return _FakeMXArray([bool(v != other) for v in self._data], _FakeMX.bool_)

    class _FakeMX:
        uint32 = _FakeDtype("uint32")
        bool_ = _FakeDtype("bool")
        float16 = _FakeDtype("float16")

        @staticmethod
        def arange(n: int, dtype=None):
            return _FakeMXArray(list(range(n)), dtype)

        @staticmethod
        def array(val, dtype=None):
            if hasattr(val, "tolist"):
                val = val.tolist()
            return _FakeMXArray(val, dtype)

        @staticmethod
        def zeros(shape, dtype=None):
            return _FakeMXArray([False] * shape[0], dtype)

        @staticmethod
        def concatenate(parts, axis=0):
            out = []
            for p in parts:
                out.extend(p._data)
            return _FakeMXArray(out, parts[0].dtype)

        @staticmethod
        def where(cond, x, y):
            c_rows = cond._data if cond.ndim == 2 else [cond._data]
            x_rows = x._data if x.ndim == 2 else [x._data]
            y_val = y._data
            out = [[xv if cv else y_val for cv, xv in zip(cr, xr)] for cr, xr in zip(c_rows, x_rows)]
            return _FakeMXArray(out if x.ndim == 2 else out[0], x.dtype)

    class _FakeMaskSlice:
        def __init__(self, words):
            self._words = [int(w) & 0xFFFFFFFF for w in words]

        def __len__(self):
            return len(self._words)

        def __getitem__(self, key):
            if isinstance(key, slice):
                return _FakeMaskSlice(self._words[key])
            return self._words[key]

        def __eq__(self, val):
            class _BoolVec:
                def __init__(self, bs):
                    self._bs = bs
                def all(self):
                    return all(self._bs)
            return _BoolVec([w == val for w in self._words])

        def any(self):
            return any(w != 0 for w in self._words)

        def view(self, _dtype):
            return self

        def tolist(self):
            return list(self._words)

    class _FakeNP:
        uint32 = _FakeDtype("uint32")
        bool_ = _FakeDtype("bool")

        @staticmethod
        def ascontiguousarray(arr):
            return arr

        @staticmethod
        def zeros(shape, dtype=None):
            n = shape[0] if isinstance(shape, tuple) else int(shape)
            class _BoolList(list):
                def __setitem__(self, idx, val):
                    if isinstance(idx, list):
                        for i in idx:
                            super().__setitem__(i, val)
                    else:
                        super().__setitem__(idx, val)
            return _BoolList([False] * n)

    class _FakeMatcher:
        def __init__(self):
            self.accepted: list[int] = []

        def accept_token(self, tid: int) -> bool:
            self.accepted.append(tid)
            return True

        def is_terminated(self) -> bool:
            return False

        def fill_next_token_bitmask(self, bm) -> None:
            # Allow only token IDs 0 and 2 on step 0, and token ID 3 after accepting token 2.
            bm[0] = _FakeMaskSlice([(1 << 3)] if self.accepted else [(1 << 0) | (1 << 2)])

    fake_matcher = _FakeMatcher()
    fake_bm = [_FakeMaskSlice([0])]
    xgr_proc = _build_xgrammar_logits_processor(fake_matcher, fake_bm, True, 4, _FakeMX, _FakeNP)
    # Step 0: prompt has 3 tokens -> must NOT accept prompt tokens; mask allows {0, 2}, pads vocab=6 -> {4, 5} masked.
    out0 = xgr_proc(_FakeMXArray([10, 11, 12], _FakeMX.uint32), _FakeMXArray([[1.0, 2.0, 3.0, 4.0, 5.0, 6.0]], _FakeMX.float16))
    assert fake_matcher.accepted == []
    assert out0.tolist()[0][0] == 1.0 and out0.tolist()[0][2] == 3.0
    assert out0.tolist()[0][1] == float("-inf") and out0.tolist()[0][4] == float("-inf")
    # Step 1: generated token 2 appended -> accepts token 2 and masks to allow only token 3.
    out1 = xgr_proc(_FakeMXArray([10, 11, 12, 2], _FakeMX.uint32), _FakeMXArray([[1.0, 2.0, 3.0, 4.0, 5.0, 6.0]], _FakeMX.float16))
    assert fake_matcher.accepted == [2]
    assert out1.tolist()[0][3] == 4.0 and out1.tolist()[0][2] == float("-inf")

    # 8a. Multi-EOS collection, terminated EOS forcing, desync release, and mRoPE reset
    import types
    class _FakeTokEOS:
        eos_token_id = 151645
        eos_token_ids = {151645, 151643}
    class _FakeCfgEOS:
        text_config = types.SimpleNamespace(eos_token_id=[151643, 248046])
    stop_ids = _collect_stop_token_ids(_FakeTokEOS(), model_config=_FakeCfgEOS())
    assert set(stop_ids) == {151645, 151643, 248046}, f"Unexpected stop_ids: {stop_ids}"

    class _TermMatcher:
        def __init__(self):
            self.terminated = False
        def accept_token(self, tid: int):
            if tid == 1:
                self.terminated = True
                return True
            return False
        def is_terminated(self):
            return self.terminated
        def fill_next_token_bitmask(self, bm):
            bm[0] = _FakeMaskSlice([0b0010])  # allow token 1 only

    term_bm = [_FakeMaskSlice([0])]
    term_proc = _build_xgrammar_logits_processor(
        _TermMatcher(), term_bm, True, 4, _FakeMX, _FakeNP, stop_token_ids=[2]
    )
    _ = term_proc(_FakeMXArray([9], _FakeMX.uint32), _FakeMXArray([[1.0, 2.0, 3.0, 4.0]], _FakeMX.float16))
    # After accepting token 1, matcher terminates -> processor must force EOS token 2 only!
    term_out = term_proc(_FakeMXArray([9, 1], _FakeMX.uint32), _FakeMXArray([[1.0, 2.0, 3.0, 4.0]], _FakeMX.float16))
    assert term_out.tolist()[0] == [float("-inf"), float("-inf"), 3.0, float("-inf")], f"Expected EOS-only mask: {term_out.tolist()}"

    # If accept_token returns False (desync), processor releases mask cleanly instead of corrupting logits.
    desync_proc = _build_xgrammar_logits_processor(
        _TermMatcher(), [_FakeMaskSlice([0])], True, 4, _FakeMX, _FakeNP, stop_token_ids=[2]
    )
    _ = desync_proc(_FakeMXArray([9], _FakeMX.uint32), _FakeMXArray([[1.0, 2.0, 3.0, 4.0]], _FakeMX.float16))
    desync_out = desync_proc(_FakeMXArray([9, 3], _FakeMX.uint32), _FakeMXArray([[1.0, 2.0, 3.0, 4.0]], _FakeMX.float16))
    assert desync_out.tolist()[0] == [1.0, 2.0, 3.0, 4.0], f"Expected unmasked logits after desync: {desync_out.tolist()}"

    fake_mrope = types.SimpleNamespace(language_model=types.SimpleNamespace(_position_ids=[0, 1], _rope_deltas=[0]))
    _reset_model_position_state(fake_mrope)
    assert fake_mrope.language_model._position_ids is None and fake_mrope.language_model._rope_deltas is None
    assert _model_supports_manual_prefix_cache(fake_mrope) is False

    class KVCache:
        pass
    class QSAKVCache:
        pass
    class ArraysCache:
        pass
    plain_lm = types.SimpleNamespace(make_cache=lambda: [KVCache(), KVCache()])
    hybrid_lm = types.SimpleNamespace(make_cache=lambda: [ArraysCache(), QSAKVCache()])
    assert _model_supports_manual_prefix_cache(plain_lm) is True
    assert _model_supports_manual_prefix_cache(hybrid_lm) is False

    if importlib.util.find_spec("numpy") is not None:
        import numpy as np  # type: ignore
        vocab_n = 70
        u32_all = np.array([0xFFFFFFFF, 0xFFFFFFFF, (1 << 6) - 1], dtype=np.uint32)
        assert _bitmask_all_allowed(u32_all, vocab_n) is True
        assert _bitmask_any_allowed(u32_all, vocab_n) is True
        u32_zero = np.array([0, 0, 0], dtype=np.uint32)
        assert _bitmask_any_allowed(u32_zero, vocab_n) is False
        u32_partial = np.array([0b10101, 0xFFFFFFFE, 0b100001], dtype=np.uint32)
        assert _bitmask_all_allowed(u32_partial, vocab_n) is False
        ref_bits = np.unpackbits(u32_partial.view(np.uint8), bitorder="little")[:vocab_n] != 0
        got_bits = _bitmask_words_to_allowed_bool(u32_partial, vocab_n)
        assert np.array_equal(ref_bits, got_bits), "Bitmask unpack mismatch against unpackbits!"

    # 8b. Thinking-mode disable & output stripping (Qwen4 <think> + Gemma 4 <|channel>)
    assert strip_thinking_blocks("<think>step 1\n**bold** plan</think>\nSteel hits the ramp.") == "Steel hits the ramp."
    assert strip_thinking_blocks("<|channel>thought\nplan...<channel|>\n{\"schema_version\":\"1.0\"}") == "{\"schema_version\":\"1.0\"}"
    assert _close_dangling_think_prompt("<|im_start|>assistant\n<think>", enable_thinking=False).endswith("\n</think>\n")
    assert _close_dangling_think_prompt("<|im_start|>assistant\n<think>", enable_thinking=True).endswith("<think>")

    seen_enable_thinking = []
    def _fake_vlm_tpl(_proc, _cfg, msgs, *, num_images=0, add_generation_prompt=True, enable_thinking=True):
        seen_enable_thinking.append(enable_thinking)
        base = "<|im_start|>system\n" + msgs[0]["content"] + "<|im_end|>"
        if len(msgs) > 1:
            base += "\n<|im_start|>user\n" + msgs[1]["content"] + "<|im_end|>\n<|im_start|>assistant\n"
        return base

    full_qwen = _apply_chat_template_vlm(_fake_vlm_tpl, None, {}, [{"role": "system", "content": "SYS"}, {"role": "user", "content": "USR"}], enable_thinking=False)
    sys_qwen = _apply_chat_template_vlm(_fake_vlm_tpl, None, {}, [{"role": "system", "content": "SYS"}], add_generation_prompt=False, enable_thinking=False)
    assert seen_enable_thinking == [False, False]
    assert _match_system_prefix(full_qwen, sys_qwen, bos_token=None, guard_bos=True) == "<|im_start|>system\nSYS<|im_end|>\n"
    assert _match_system_prefix("<bos>SYS\nUSR", "<bos>SYS", bos_token="<bos>", guard_bos=True) is None

    # 9. Clean error formatting & package guard (offline-safe via STUDIO_SKIP_AUTO_INSTALL)
    assert "tiktoken" in format_clean_error(ModuleNotFoundError("No module named 'tiktoken'")).lower()
    assert "Update Runtime" in format_clean_error(ImportError("xgrammar is not available"))
    assert "HF_TOKEN" in format_clean_error(RuntimeError("403 Client Error: Gated repo"))
    prev_skip = os.environ.get("STUDIO_SKIP_AUTO_INSTALL")
    os.environ["STUDIO_SKIP_AUTO_INSTALL"] = "1"
    try:
        missing = ensure_runtime_packages(["json", "__nonexistent_studio_pkg_xyz__"])
        assert missing == ["__nonexistent_studio_pkg_xyz__"], f"Unexpected missing list: {missing}"
    finally:
        if prev_skip is None:
            os.environ.pop("STUDIO_SKIP_AUTO_INSTALL", None)
        else:
            os.environ["STUDIO_SKIP_AUTO_INSTALL"] = prev_skip

    # 10. Persistent --serve-jsonl session protocol test (non-streaming + streaming delta frames)
    import io
    streamed_chunks: list[str] = []
    class _ChunkObj:
        def __init__(self, t: str):
            self.text = t
    streamed_full = _consume_token_stream(
        [_ChunkObj("<thi"), _ChunkObj("nk>secret"), _ChunkObj(" plan</th"), _ChunkObj("ink>Steel "), _ChunkObj("drops onto gravel.")],
        on_delta=lambda c: streamed_chunks.append(c),
        preserve_thinking=False,
        flush_interval_sec=0.0,
    )
    assert streamed_full == "Steel drops onto gravel.", f"Unexpected streamed_full: {streamed_full!r}"
    assert "".join(streamed_chunks) == "Steel drops onto gravel.", f"Unexpected streamed_chunks: {streamed_chunks!r}"

    session = MLXSessionCache(echo_mode=True)
    in_buf = io.StringIO(
        json.dumps({"model": "m1", "prompt": "hello", "dry_multiplier": 0.8, "kv_bits": 8, "json_schema": "{}"}) + "\n"
        + json.dumps({"model": "m1", "prompt": "world", "seed": 0, "stream": True}) + "\n"
    )
    out_buf = io.StringIO()
    rc = serve_jsonl_stream(in_buf, out_buf, session)
    assert rc == 0, f"serve_jsonl_stream failed: {rc}"
    lines = [json.loads(l) for l in out_buf.getvalue().strip().splitlines()]
    assert len(lines) == 4 and all(r.get("ok") for r in lines), f"Bad JSONL replies: {lines}"
    reply0 = json.loads(lines[0]["text"])
    assert reply0["echo_prompt"] == "hello" and reply0["has_json_schema"] is True and reply0["quantized_kv_start"] == 512
    assert lines[1].get("delta") and lines[2].get("delta")
    assert lines[3].get("done") is True and "world" in lines[3]["text"]
    assert (lines[1]["delta"] + lines[2]["delta"]) == lines[3]["text"]
    assert lines[0].get("finish_reason") == "stop" and lines[3].get("finish_reason") == "stop"

    # 11. Runaway-output guards: a reply that turns into blanks is stopped, not run to max_tokens.
    class _Tok:
        def __init__(self, t: str, finish: str | None = None, n: int = 0):
            self.text = t
            self.finish_reason = finish
            self.generation_tokens = n

    pulled = {"blanks": 0, "closed": False}

    def _blank_stream():
        try:
            yield _Tok('{"schema_version":', None, 1)
            for i in range(5000):
                pulled["blanks"] += 1
                yield _Tok(" ", None, 2 + i)
            yield _Tok("", "length", 5002)
        finally:
            pulled["closed"] = True

    blank = _consume_token_stream(_blank_stream(), on_delta=None, preserve_thinking=False, max_tokens=6144)
    assert blank.finish_reason == "blank_run", f"Expected blank_run, got {blank.finish_reason}"
    assert pulled["blanks"] == BLANK_RUN_LIMIT_CHARS, f"Guard read {pulled['blanks']} blanks, expected {BLANK_RUN_LIMIT_CHARS}"
    assert pulled["closed"] is True, "Guard must close the generator so the model stops"
    assert blank == '{"schema_version":' and blank.blank_run_chars == BLANK_RUN_LIMIT_CHARS
    assert blank.completion_tokens == BLANK_RUN_LIMIT_CHARS + 1

    # Multi-character blank tokens, tabs/newlines and zero-width characters all count as blanks.
    mixed = _consume_token_stream(
        [_Tok("ok")] + [_Tok(" \n\t\u200b") for _ in range(100)],
        on_delta=None, preserve_thinking=False,
    )
    assert mixed.finish_reason == "blank_run" and mixed == "ok"

    # Blank runs shorter than the limit are normal and never stop a reply.
    fine = _consume_token_stream(
        [_Tok("a"), _Tok(" " * 150), _Tok("b"), _Tok("\n" * 150), _Tok("c", "stop", 5)],
        on_delta=None, preserve_thinking=False,
    )
    assert fine.finish_reason == "stop" and fine.completion_tokens == 5 and fine.blank_run_chars == 0
    assert fine.startswith("a") and fine.endswith("c")

    # A reply cut off mid-content keeps the library's "length"; without one it is inferred from the count.
    cut = _consume_token_stream([_Tok('{"a":"b', None, 1), _Tok("c", "length", 2)], on_delta=None, preserve_thinking=False, max_tokens=2)
    assert cut.finish_reason == "length" and cut == '{"a":"bc'
    assert _consume_token_stream([_Tok("x"), _Tok("y")], on_delta=None, preserve_thinking=False, max_tokens=2).finish_reason == "length"
    assert _consume_token_stream([_Tok("x"), _Tok("y")], on_delta=None, preserve_thinking=False, max_tokens=50).finish_reason == "stop"
    assert _consume_token_stream([], on_delta=None, preserve_thinking=False).finish_reason == "unknown"

    # A short unit repeated over and over (here an escaped newline inside a JSON string) is stopped too.
    looped = _consume_token_stream(
        [_Tok('{"sculta_code":"a = box(1,1,1)')] + [_Tok("\\n") for _ in range(5000)],
        on_delta=None, preserve_thinking=False,
    )
    assert looped.finish_reason == "repeat_run", f"Expected repeat_run, got {looped.finish_reason}"
    assert len(looped) < 1200, f"Repeat guard let {len(looped)} characters through"

    # Ordinary prose and a real shot list never trip either guard.
    prose = (
        "At dusk a loaded rig crests the grade and the brake pedal goes soft. Heat has glazed the pads. "
        "The driver steers for the escape lane, a long bed of loose pea gravel pitched twelve degrees uphill. "
        "The front axle drops in first, then every tire behind it, and the gravel takes the speed away in "
        "about ninety meters. Concrete walls on both sides keep the trailer from sliding out sideways."
    )
    calm = _consume_token_stream([_Tok(w + " ") for w in prose.split(" ")], on_delta=None, preserve_thinking=False)
    assert calm.finish_reason == "stop" and calm.strip() == prose
    sample_json = json.dumps({"shots": [{"eye_m": [0.0, 0.0, 0.0], "target_m": [0.0, 0.0, 0.0], "n": i} for i in range(40)]})
    assert _repeat_run_period(sample_json) == 0
    assert _label_finished_text("abc" + " " * 250).finish_reason == "blank_run"
    assert _label_finished_text("abc").finish_reason == "unknown"
    assert _finish_metadata(blank) == {"finish_reason": "blank_run", "completion_tokens": 201, "blank_run_chars": 200}
    assert _finish_metadata("plain") == {"finish_reason": "unknown"}

    # 12. JSON-rule whitespace options for new, old and very old xgrammar signatures.
    def _sig_new(schema, *, any_whitespace=True, indent=None, separators=None, strict_mode=True, max_whitespace_cnt=None):
        return None

    def _sig_old(schema, *, any_whitespace=True, indent=None, separators=None, strict_mode=True):
        return None

    def _sig_oldest(schema):
        return None

    assert _json_schema_compile_kwargs(_sig_new) == {"any_whitespace": True, "max_whitespace_cnt": XGRAMMAR_MAX_WHITESPACE}
    assert _json_schema_compile_kwargs(_sig_old) == {"any_whitespace": False}
    assert _json_schema_compile_kwargs(_sig_oldest) == {}

    # 12b. xgrammar must be handed the Hugging Face tokenizer inside mlx-lm's wrapper.
    class _FakeHFBase:
        pass

    class _FakeHFTokenizer(_FakeHFBase):
        def __init__(self):
            self._tokenizer = object()  # a fast tokenizer keeps its Rust core under this name

    class TokenizerWrapper:  # same name as mlx-lm's wrapper class
        def __init__(self, inner):
            self._tokenizer = inner

    class _OtherHolder:
        def __init__(self, inner):
            self._tokenizer = inner

    fake_hf = _FakeHFTokenizer()
    assert _hf_tokenizer_for_xgrammar(TokenizerWrapper(fake_hf), hf_base=_FakeHFBase) is fake_hf
    assert _hf_tokenizer_for_xgrammar(fake_hf, hf_base=_FakeHFBase) is fake_hf, "a Hugging Face tokenizer must not be unwrapped to its core"
    odd_holder = _OtherHolder(object())
    assert _hf_tokenizer_for_xgrammar(odd_holder, hf_base=_FakeHFBase) is odd_holder
    # Without transformers to ask, only mlx-lm's wrapper (recognised by name) is unwrapped.
    assert _hf_tokenizer_for_xgrammar(TokenizerWrapper(fake_hf), hf_base=None) is fake_hf
    assert _hf_tokenizer_for_xgrammar(fake_hf, hf_base=None) is fake_hf
    assert _hf_tokenizer_for_xgrammar("plain", hf_base=None) == "plain"

    # 13. Scripted test replies run through the real consumer and JSONL loop (guards included).
    import tempfile
    prev_replies = os.environ.get("STUDIO_MLX_TEST_REPLIES")
    with tempfile.TemporaryDirectory() as tmp_dir:
        replies_path = pathlib.Path(tmp_dir) / "replies.json"
        replies_path.write_text(json.dumps([
            {"when": "shot list", "has_json_schema": True, "text": '{"shots":', "then_blanks": 5000, "finish_reason": "length"},
            {"when": "shot list", "has_json_schema": False, "text": '{"shots":[]}'},
            {"when": "broken", "error": "simulated backend failure"},
            {"text": "Plain narration.", "sticky": True},
        ]), encoding="utf-8")
        os.environ["STUDIO_MLX_TEST_REPLIES"] = str(replies_path)
        try:
            scripted_in = io.StringIO(
                json.dumps({"model": "m", "prompt": "write the shot list", "json_schema": "{}", "max_tokens": 6144, "stream": True}) + "\n"
                + json.dumps({"model": "m", "prompt": "write the shot list", "max_tokens": 6144}) + "\n"
                + json.dumps({"model": "m", "prompt": "this one is broken"}) + "\n"
                + json.dumps({"model": "m", "prompt": "narration please"}) + "\n"
            )
            scripted_out = io.StringIO()
            assert serve_jsonl_stream(scripted_in, scripted_out, MLXSessionCache(echo_mode=False)) == 0
            finals = [r for r in (json.loads(l) for l in scripted_out.getvalue().strip().splitlines()) if "delta" not in r]
            assert len(finals) == 4, f"Unexpected scripted replies: {finals}"
            assert finals[0]["finish_reason"] == "blank_run" and finals[0]["text"] == '{"shots":' and finals[0]["blank_run_chars"] == 200
            assert finals[1]["finish_reason"] == "stop" and finals[1]["text"] == '{"shots":[]}'
            assert finals[2]["ok"] is False and "simulated backend failure" in finals[2]["error"]
            assert finals[3]["ok"] is True and finals[3]["text"] == "Plain narration."
        finally:
            if prev_replies is None:
                os.environ.pop("STUDIO_MLX_TEST_REPLIES", None)
            else:
                os.environ["STUDIO_MLX_TEST_REPLIES"] = prev_replies
            _TEST_REPLY_STATE.update({"path": None, "specs": [], "used": set()})

    versions = collect_library_versions()
    assert versions.get("python") and "mlx-lm" in versions and "xgrammar" in versions

    # 14. Real xgrammar, when it is installed: the compiled JSON rule must refuse a run of blanks.
    xgr_note = "xgrammar not installed, blank-limit check on the real library skipped"
    xgr_mod = None
    if importlib.util.find_spec("xgrammar") is not None:
        try:
            import xgrammar as xgr_mod  # type: ignore
        except Exception as exc:  # e.g. a missing optional dependency of xgrammar
            xgr_note = f"xgrammar could not be imported ({exc}), blank-limit check skipped"
            xgr_mod = None
    if xgr_mod is not None:
        vocab = [chr(c) for c in range(32, 127)] + ["\n", "\t", "<eos>"]
        tok_info = xgr_mod.TokenizerInfo(vocab, stop_token_ids=[len(vocab) - 1])
        real_compiler = xgr_mod.GrammarCompiler(tok_info)
        tiny_schema = json.dumps({
            "type": "object",
            "additionalProperties": False,
            "required": ["title", "shots"],
            "properties": {
                "title": {"type": "string"},
                "shots": {"type": "array", "items": {"type": "object", "additionalProperties": False, "required": ["n"], "properties": {"n": {"type": "integer"}}}},
            },
        })
        real_compiled = _compile_xgrammar_spec(real_compiler, json_schema=tiny_schema)

        def _accepted_blanks(prefix: str) -> int:
            matcher = xgr_mod.GrammarMatcher(real_compiled)
            assert matcher.accept_string(prefix), f"JSON rule refused valid prefix {prefix!r}"
            accepted = 0
            for i in range(5000):
                if not matcher.accept_string(" \n"[i % 2]):
                    break
                accepted += 1
            return accepted

        if "max_whitespace_cnt" in inspect.signature(real_compiler.compile_json_schema).parameters:
            for prefix in ("{", '{"title":"x",', '{"title":"x","shots":['):
                got = _accepted_blanks(prefix)
                assert got == XGRAMMAR_MAX_WHITESPACE, f"JSON rule accepted {got} blanks after {prefix!r}, expected {XGRAMMAR_MAX_WHITESPACE}"
            whole = xgr_mod.GrammarMatcher(real_compiled)
            assert whole.accept_string('{"title":"x","shots":[{"n":1},{"n":2}]}'), "Capped JSON rule refused a valid compact object"
            assert whole.accept_string(" ") is False, "JSON rule accepted a blank after the closing brace"
            xgr_note = f"real xgrammar {versions.get('xgrammar', '?')}: blank limit {XGRAMMAR_MAX_WHITESPACE} enforced"
        else:
            got = _accepted_blanks("{")
            assert got <= XGRAMMAR_MAX_WHITESPACE, f"Fixed-separator JSON rule accepted {got} blanks"
            xgr_note = f"real xgrammar {versions.get('xgrammar', '?')}: fixed separators (no blank-limit option)"

        # mlx-lm hands out a wrapper around the Hugging Face tokenizer. The real xgrammar must
        # get the tokenizer inside it; given the wrapper it refuses, and JSON forcing is lost.
        try:
            from tokenizers import Tokenizer as _CoreTokenizer  # type: ignore
            from tokenizers import decoders as _tk_decoders, models as _tk_models, pre_tokenizers as _tk_pre  # type: ignore
            from transformers import PreTrainedTokenizerFast as _FastTokenizer  # type: ignore
        except Exception as exc:
            if os.environ.get("STUDIO_REQUIRE_XGRAMMAR_CHECK") == "1":
                raise AssertionError(f"STUDIO_REQUIRE_XGRAMMAR_CHECK=1 but transformers/tokenizers could not be imported ({exc})")
            xgr_note += "; tokenizer-wrapper check skipped (transformers not installed)"
        else:
            words = ["<unk>", "<eos>", "{", "}", '"', ":", ",", "a", "b", " ", "\n"]
            core = _CoreTokenizer(_tk_models.BPE(vocab={w: i for i, w in enumerate(words)}, merges=[], unk_token="<unk>"))
            core.pre_tokenizer = _tk_pre.ByteLevel(add_prefix_space=False)
            core.decoder = _tk_decoders.ByteLevel()
            real_hf = _FastTokenizer(tokenizer_object=core, eos_token="<eos>", unk_token="<unk>")
            wrapped = TokenizerWrapper(real_hf)
            assert _hf_tokenizer_for_xgrammar(real_hf) is real_hf, "a real fast tokenizer was unwrapped to its core"
            assert _hf_tokenizer_for_xgrammar(wrapped) is real_hf, "mlx-lm's wrapper was not unwrapped"
            try:
                xgr_mod.TokenizerInfo.from_huggingface(wrapped, vocab_size=len(real_hf))
                wrapper_refused = False
            except Exception:
                wrapper_refused = True
            info = xgr_mod.TokenizerInfo.from_huggingface(
                _hf_tokenizer_for_xgrammar(wrapped), vocab_size=len(real_hf), stop_token_ids=[1]
            )
            assert info.vocab_size == len(real_hf)
            xgr_note += "; tokenizer wrapper " + ("refused by xgrammar, unwrapped tokenizer accepted" if wrapper_refused else "and unwrapped tokenizer both accepted")
    elif os.environ.get("STUDIO_REQUIRE_XGRAMMAR_CHECK") == "1":
        raise AssertionError(f"STUDIO_REQUIRE_XGRAMMAR_CHECK=1 but {xgr_note}")

    print(
        "OK: mlx_generate.py self-test passed (DRY + Antislop + KV quant/start/RotatingKV guard + "
        "logits_processors + VLM tower strip + LoRA hot-swap + bitmask/xgrammar + thinking strip + stream/serve-jsonl + "
        f"blank-run/repeat guards + finish reasons). {xgr_note}."
    )
    return 0


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--request", help="Path to JSON request file (defaults to stdin)")
    parser.add_argument("--serve-jsonl", action="store_true", help="Keep model loaded across newline-delimited JSON requests on stdin")
    parser.add_argument("--self-test", action="store_true", help="Run dependency-free DRY/Antislop/session self-test")
    parser.add_argument("--versions", action="store_true", help="Print installed library versions as one JSON line and exit")
    args = parser.parse_args()

    if args.self_test:
        return self_test()

    if args.versions:
        print(json.dumps(collect_library_versions()))
        return 0

    if args.serve_jsonl:
        session = MLXSessionCache(echo_mode=(os.environ.get("STUDIO_MLX_TEST_ECHO") == "1"))
        return serve_jsonl_stream(sys.stdin, sys.stdout, session)

    raw = pathlib.Path(args.request).read_text(encoding="utf-8") if args.request else sys.stdin.read()
    req = json.loads(raw)
    return run_generate(req)


if __name__ == "__main__":
    raise SystemExit(main())
