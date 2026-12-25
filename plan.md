# Plan: Shakespeare & Render (macOS Local MLX Pipeline)

Two native, lightweight macOS (`arm64`) `.dmg` apps sharing one repo and one GPU lease so **only one AI worker runs at a time**.

- **Target machine:** MacBook Pro M5 Pro, 48 GB unified memory (307 GB/s)
- **RAM ceiling:** 30 GB hard cap (enforce `<= 28 GB` inside workers; exit worker processes to force immediate Metal memory reclamation)
- **Apps:** `Shakespeare.app` (anti-slop script & shotlist agent) and `Render.app` (Sculta 3D blockout + ControlNet + video generation agent)
- **App footprint:** ~30–60 MB RAM idle per app, ~20–50 MB per `.dmg` (no bundled weights, no Python, no Blender)

---

## Architecture

```mermaid
flowchart TD
    SA["Shakespeare.app (~50 MB UI)"]
    RA["Render.app (~50 MB UI)"]
    LEASE["gpu.lease.json (atomic lock + PID + heartbeat)"]
    FS["Shared Project Folder (shotlist / feedback / report)"]
    SW["shakespeare-worker (<= 28 GB, exits on done/idle)"]
    VW["video-worker (sequential stages, <= 28 GB each)"]

    SA <-->|"acquire/release"| LEASE
    RA <-->|"acquire/release"| LEASE
    SA <-->|"spawn/kill"| SW
    RA <-->|"spawn/kill"| VW
    SA -->|"shotlist.v1.json"| FS
    FS -->|"shotlist.v1.json"| RA
    RA -->|"render_report / feedback"| FS
    FS -->|"feedback.v1.json"| SA
```

### Worker Pipeline & Handoff

```mermaid
sequenceDiagram
    participant SApp as Shakespeare.app
    participant SWork as shakespeare-worker
    participant Lease as gpu.lease.json
    participant RApp as Render.app
    participant Geo as Sculta + Metal Pass
    participant CN as ControlNet (mflux)
    participant Vid as Video DiT

    SApp->>Lease: Acquire lease
    SApp->>SWork: Brief -> Beats -> Draft -> Lint/Critic -> Rewrite -> JSON
    SWork-->>SApp: shotlist.v1.json (passes sculta lint)
    SApp->>SWork: Stop & waitpid (RAM -> 0 GB)
    SApp->>Lease: Release lease
    SApp-->>RApp: Wake (URL scheme / DistributedNotificationCenter)

    RApp->>Lease: Acquire lease (recover if stale PID)
    RApp->>Geo: Build scene.glb + rasterize depth/lineart/normal/mask -> exit
    RApp->>CN: Texture 1-2 keyframes (surface_prompt) -> exit
    RApp->>Vid: Animate clip (480p-512p, 8n+1 frames) -> exit
    RApp->>Lease: Release lease
    RApp-->>SApp: render_report.v1.json (or feedback.v1.json for failed shots)
```

### 3-Mode Video Shot Routing

```mermaid
flowchart LR
    IN["shotlist.v1.json"] --> SC["Sculta CLI (1.7 MB CPU) -> scene.glb"]
    SC --> MT["Native Metal Rasterizer -> depth/lineart/normal/mask"]
    MT --> M{"motion_mode"}
    M -->|"still_parallax"| P["ControlNet 1 frame -> FFmpeg pan"]
    M -->|"keyframe_i2v (~75%)"| K["ControlNet 1-2 frames -> LTX-2.3 / Wan 2.2 I2V"]
    M -->|"depth_video (~20%)"| D["ControlNet frame 1 -> LTX-2.3 IC-LoRA / Wan 2.2 Fun-Control"]
    K --> UP["VAE decode -> exit -> 2x upscale -> exit"]
    D --> UP
    P --> OUT["FFmpeg assemble -> final.mp4"]
    UP --> OUT
```

---

## Model & Engine Stack

| Stage | Primary Choice | Alternative | Quant / Mode | Target Peak RAM | License |
|---|---|---|---|---:|---|
| **Script LLM** | `Qwen3-30B-A3B` (MoE, 3B active) or `Gemma 4 26B-A4B` | `Qwen4-35B-A3B` / `Mistral Small 3.2 24B` / `Qwen3 14B` | Calibrated mixed-precision MLX (`OptiQ` / `oQ` / `DWQ`) | 18–22 GB | Apache 2.0 / Gemma |
| **Script Tuning** | Dual tiny LoRAs on 1 base model (`writer-ftpo` + `director-sculta`) | `mlx-lm-lora` SFT + general-data mix | FTPO (`auto-antislop`) + 4-bit QLoRA | +0.2 GB | MIT (tool) |
| **3D Blockout** | `sculta` CLI (`wrong-nebula/sculta`, pinned `v0.4.7`) | Pre-made `.glb` for organic rigs | External CLI binary (not linked) | 6–14 MB (CPU) | GPL-3.0-or-later |
| **Pass Renderer** | Native Swift/Metal offscreen rasterizer | `wrong-nebula/jolteon` (MIT) | Built into `video-worker` | ~50 MB | Project / MIT |
| **Keyframe Texture** | `mflux` FLUX.1 Depth/Canny ControlNet | `Z-Image-Turbo` (6B) / `FLUX.2 Klein` (4B) | 4-bit MLX + optional `qlip-mlx` (M5 Metal 4) | 6–16 GB | Check per model |
| **Video Motion** | `LTX-2.3` (22B distilled, `ltx-2-mlx-swift`, `--nag`, `BlockStreamer`) | `Wan 2.2 TI2V-5B` / `A14B` (`qlip-mlx` W4A8 + single-expert LoRA + LightX2V) | INT8 streamed / W4A8 | 9–24 GB | Free <$10M/yr (Wan: Apache 2.0) |
| **Assembly** | FFmpeg + lightweight 2x upscaler | — | External / CLI | <2 GB | — |

### Non-Degrading Optimizations Policy

- **Included by default (lossless / quality-preserving):**
  - `MLX_LM_CACHE_LIMIT=0` and explicit MLX memory limit `<= 28 GB` (allocator hygiene only).
  - **Prompt-cache snapshots** (reuse KV state for Style Bible + system prompt + Sculta spec across passes/scenes; mathematically exact).
  - **8-bit KV cache quantization** with `8K–16K` context cap (halves KV RAM with no perceptible loss; prefer 8-bit over 4-bit when headroom allows).
  - **Calibrated mixed-precision MLX (`OptiQ` / `oQ` / `DWQ`)** using standard `config.json` per-module overrides (8-bit attention/routing, 4-bit expert MLPs; strictly higher quality than uniform 4-bit).
  - **DRY sampler** (suffix-extension penalty with sequence breakers; prose pass only).
  - **Antislop backtracking sampler** (`sam-paech/auto-antislop`, MIT; prose pass only, profiled against human baselines).
  - **`sculta spec --gbnf` + `xgrammar`** constrained decoding (**Shot-Compiler JSON/Sculta-Pipe pass only**, never during prose drafting).
  - **`TheStageAI/qlip-mlx`** (`sage_attention` INT8 `QK^T` + `w4a8_linear`, MIT, M5 + macOS 26+ / Metal 4) — keeps softmax and `P·V` in FP16, bitwise-deterministic (~39.7 dB PSNR on Wan 2.2), and skips modulation/embedding/output-projection layers.
  - **LTX-2 `NAG` (`--nag --negative-prompt`)** (negative prompting on distilled CFG=1 runs without doubling steps).
  - **LTX-2 `BlockStreamer`** (streams transformer blocks from SSD to cap peak RAM flat; mathematically identical output).
- **Benchmark-gated (verify visually in Stage 0 before making default):**
  - `Wan 2.2 A14B` **single-expert `low-to-high` LoRA** (loads low-noise expert only, ~9–11 GB vs ~40 GB dual-expert; keep sequential dual-expert swap as fallback).
  - `LightX2V` 4-step distillation LoRA for Wan 2.2.
- **Explicitly excluded (lossy / degradation risk):**
  - `mlx-teacache` and `qlip_mlx.caching` (step skipping), `qlip_mlx.progressive` (downscaled early latents), aggressive `XTC` sampling, greedy self-drafting `MTP` during creative prose drafting, plain `DPO` (degrades lexical diversity vs `FTPO`), and custom quant formats (e.g., `JANG`).

### Non-Negotiable Constraints

1. **Process isolation:** Every AI stage and worker runs as a separate OS process and exits before the next begins. Never hold weights inside the SwiftUI apps.
2. **LLM memory:** Cap context at `8K–16K` tokens, default to 8-bit KV cache quantization, set `MLX_LM_CACHE_LIMIT=0` and MLX memory limit `<= 28 GB`, and auto-unload after 2–3 min idle.
3. **Two-stage script output:** Never force JSON or GBNF while drafting prose. Draft/lint/rewrite free text first (with DRY + Antislop), then compile one scene at a time to JSON + Sculta-Pipe (with `xgrammar` / GBNF).
4. **Video memory:** Generate at `480p–512p` (`704x512` or `832x480`) and upscale 2x after VAE decode. Evict the text encoder before denoising. For `Wan 2.2 A14B`, never load both 14B experts at once (use single-expert `low-to-high` LoRA if Stage 0 quality passes, else swap sequentially).
5. **Frame count:** Snap `frame_count` to `8n + 1` (`49`, `73`, `97`, `121` at 24 fps) so shots work on both LTX-2 (`8n + 1`) and Wan 2.2 (`4n + 1`).
6. **Prompt separation:** Keep `surface_prompt` (materials/lighting/textures for ControlNet) separate from `motion_prompt` (action/camera motion for LTX/Wan). Never mix camera-angle overrides into `surface_prompt`.
7. **Sculta:** Pin release `v0.4.7` (verify SHA-256). Invoke strictly as an external CLI binary (do not statically link GPL-3.0 code into a closed-source `.app`). Hard-surface only; load `.glb` proxies for organic characters.
8. **Shared paths:**
   - Models: `~/Library/Application Support/StudioPipeline/models/`
   - Grammars: `~/Library/Application Support/StudioPipeline/grammars/`
   - Lease: `~/Library/Application Support/StudioPipeline/gpu.lease.json`
   - Projects: `~/Movies/StudioPipeline/<project>/`

---

## Contracts (Atomic Write via `.tmp` + `rename`)

- **`gpu.lease.json`:** `owner`, `pid`, `project_id`, `started_at`, `heartbeat_at`. Recover stale lock if `kill(pid, 0) != 0` or heartbeat expired.
- **`shotlist.v1.json`:** Project metadata + array of shots (`shot_id`, `beat_id`, `narration`, `duration_sec`, `fps`, `frame_count`, `motion_mode`, `blockout` [Sculta-Pipe / `.glb` asset refs, dimensions in meters, transforms, `camera.lens_mm`, framing, key light, `render_passes`], `controlnet` [`surface_prompt`, `negative_prompt`, `weights`, `seed`], `motion_prompt`).
- **`feedback.v1.json`:** `project_id`, `shot_id`, `reason` (`intersecting`, `disjoint`, `out_of_frame`, `low_quality`, `user_edit`), `details`, `suggested_fix`.
- **`render_report.v1.json`:** Per-shot status, output paths (`depth`, `lineart`, `keyframe`, `clip`), peak RAM, wall time, and final `final.mp4` path.

---

## Repository Layout

```text
Shakespeare/
  plan.md
  benchmarks/                 # Stage 0 RAM + speed scripts & results.md
  schemas/                    # shotlist.v1.json, feedback.v1.json, gpu.lease.json, render_report.v1.json
  packages/
    StudioContract/           # Shared Swift Codable models, atomic I/O, LeaseManager, notifications
    ShakespeareCore/          # Deterministic slop linter, schema/spatial validator, agent loop
  workers/
    shakespeare-worker/       # Headless Swift CLI (mlx-swift-lm)
    video-worker/             # Sequential runner: sculta -> metal pass -> controlnet -> video -> ffmpeg
  apps/
    ShakespeareApp/           # Thin SwiftUI app -> Shakespeare-arm64.dmg
    RenderApp/                # Thin SwiftUI app -> Render-arm64.dmg
  training/                   # Dev-only Python mlx-lm LoRA / FTPO scripts (not shipped)
  scripts/                    # setup-mac.sh, install-sculta.sh, validate-schemas.py, build-dmg.sh
```

---

## Implementation Checklist

> Do not advance to the next stage until the current stage's exit gate is checked off.
> **Start at Stage 0** when on your Mac (while waiting for the Mac, Stages 1–4 + 6 are built against `--backend mock` and compiled/tested via `macos-15` CI). Do not build SwiftUI screens, fine-tune LoRAs, or build `.dmg`s first.

### Stage 0 — Benchmark & Lock Models (M5 Pro)
- [ ] Run `./scripts/setup-mac.sh` to install and pin `sculta` CLI (`v0.4.7`), export `sculta.gbnf`, and verify `sculta eval --strict`.
- [ ] Benchmark 3–4 calibrated mixed-precision MLX LLMs (`OptiQ` / `oQ` / `DWQ`: `Qwen3-30B-A3B`, `Gemma 4 26B-A4B`, optional `Qwen4-35B-A3B`, `Mistral Small 3.2 24B`, `Qwen3 14B`) with `MLX_LM_CACHE_LIMIT=0`, `--kv-bits 8`, `--max-kv-size 16384`. Record peak RAM, prompt tok/s, and gen tok/s.
- [ ] Benchmark `mflux` ControlNet (`FLUX.1` Depth/Canny 4-bit vs `Z-Image-Turbo` / `FLUX.2 Klein`) on 1 sample depth+lineart map, baseline vs `qlip-mlx` (`sage_attention` + `w4a8_linear`, no step skipping).
- [ ] Benchmark video models (`LTX-2.3` INT8 streamed via `ltx-2-mlx-swift` with `--nag` vs `Wan 2.2 TI2V-5B` / `A14B` with `qlip-mlx` W4A8 + single-expert `low-to-high` LoRA + `LightX2V`) at `704x512` (49f and 97f). Record peak RAM, wall time, and visual parity.
- [ ] Write `benchmarks/results.md` locking defaults.
- [ ] **Exit gate:** All selected defaults stay `<= 26 GB` peak RAM, show no unacceptable visual degradation, and hit acceptable generation times.

### Stage 1 — Shared Contract & GPU Lease
- [x] Create JSON Schemas in `schemas/` (`shotlist.v1.json`, `feedback.v1.json`, `gpu.lease.json`, `render_report.v1.json`).
- [x] Add 2 golden sample shotlists covering `still_parallax`, `keyframe_i2v`, and `depth_video`, plus sample `feedback.v1.json` and `render_report.v1.json`.
- [x] Create `packages/StudioContract` with `Codable` models, atomic file I/O (`.tmp` + `rename`), backend protocols (`GenerationOptions`, `TextureRenderOptions`, `VideoRenderOptions`), and `LeaseManager` (`flock`/atomic lock, PID liveness, heartbeat, stale-lock recovery).
- [x] Add cross-app wake helper (URL scheme + `DistributedNotificationCenter`).
- [x] Write overlap & crash-recovery test with two dummy CLI processes (`lease-probe`).
- [x] **Exit gate:** 20 consecutive handoffs with zero overlap; stale lock recovers in `< 2 s` after `kill -9` (verified on `macos-15` CI).

### Stage 2 — Script Worker & Anti-Slop Engine
- [x] Build `packages/ShakespeareCore` deterministic slop linter (cliché terms, `"not just X, but Y"`, sentence-length burstiness, passive voice ratio, rhetorical-question density, WPM-vs-duration check).
- [x] Build schema & spatial validator (required `dimensions_m`, `lens_mm`, `frame_count` in `{49, 73, 97, 121}`, reject camera/angle words inside `surface_prompt`).
- [x] Integrate `sculta lint` (CPU, ~15 ms) into validation to catch `INTERSECTING` / `DISJOINT` blockout errors during drafting.
- [x] Build `workers/shakespeare-worker` with 2-stage pipeline (`Brief -> Beats -> Draft -> Lint/Critic -> Rewrite`, then per-scene JSON + `Sculta-Pipe` with repair loop & single-shot `revise`).
- [x] Wire **DRY sampler**, **Antislop phrase-suppression sampler**, **prompt-cache snapshots**, **8-bit KV cache**, **`xgrammar` GBNF** (`sculta.gbnf`), `MLX_LM_CACHE_LIMIT=0`, and `<= 28 GB` MLX limit in `scripts/mlx_generate.py` (invoked by `MLXLMSubprocessBackend`, isolated subprocess exits on completion).
- [ ] **Exit gate *(needs Mac)*:** 5 briefs from Terminal with `--backend mlx` produce valid, `sculta lint`-passing `shotlist.v1.json`; peak RAM `<= 28 GB`; drops to `0 GB` after exit.

### Stage 3 — Video Worker & Two-Way Loop
- [x] Implement Stage A1: run `sculta` CLI (`--strict`) on shot blockout -> `scene.obj` / `scene.glb` / `preview.png`; emit `feedback.v1.json` on failure.
- [x] Implement Stage A2: native Swift/Metal offscreen rasterizer (`MetalPassRenderer`) with `lens_mm`, `rollDeg`, `depth`/`lineart`/`normal`/`mask` PNGs, last-keyframe rendering (`_last`), and multi-frame `depth_seq/` for `depth_video`.
- [x] Implement Stage B: `MFluxTextureBackend` + `scripts/mflux_texture.py` (1–2 keyframes, optional `qlip-mlx` `sage_attention` + `w4a8_linear`, no step skipping / no progressive resolution) -> exit.
- [x] Implement Stage C: `motion_mode` router (`still_parallax` -> FFmpeg `zoompan`; `keyframe_i2v` / `depth_video` -> `LTX-2.3` with `--nag` + `BlockStreamer`, or `Wan 2.2` with text-encoder eviction + `qlip-mlx` + single-expert `low-to-high` LoRA / `LightX2V` hooks) -> exit.
- [x] Implement Stage D: 2x spatial upscale (FFmpeg Lanczos or `STUDIO_UPSCALER_CMD`) -> FFmpeg assembly -> `render_report.v1.json` / `feedback.v1.json` (verified in `scripts/e2e-mock.sh` with `1408x1024` output + feedback round-trip).
- [ ] **Exit gate *(needs Mac)*:** Stage 2 live output renders end-to-end to `final.mp4` on M5 Pro + 1 verified feedback round-trip, never exceeding `30 GB` total RAM.

### Stage 4 — Thin SwiftUI Apps
- [x] Build `apps/ShakespeareApp` (script editor, inline slop highlights, shot inspector, Style Bible sheet, dual-LoRA & antislop profile pickers, shared HF Model Downloader sheet, live lease badge, "Send to Render", `brokesh-shakespeare://` URL scheme).
- [x] Build `apps/RenderApp` (shot queue, Sculta/Depth/Lineart/Keyframe previews, per-shot feedback form + "Send Revision to Shakespeare", live lease badge, engine picker & non-degrading toggles, `brokesh-renderagent://` URL scheme).
- [ ] **Exit gate *(needs Mac)*:** Both apps open together use `< 150 MB` RAM idle; handoff works smoothly with zero worker overlap.

### Stage 5 — Anti-Slop Fine-Tuning (Dev-Side)
- [ ] Collect 50–200 real human scripts in target format (no synthetic LLM output) + run `auto-antislop` profiler against 100 sample outputs of the locked base model *(needs you + Mac)*.
- [x] Add `training/` scaffold (`README.md`, `antislop_default.json`, `prepare_dataset.py` with general-data mixing, `harvest_director_pairs.py`, `eval_briefs.json` [20 briefs], `eval_harness.py`) + `--with-training` flag in `setup-mac.sh`.
- [x] Add dual-LoRA hot-swap pickers to `shakespeare-worker` and `ShakespeareApp`.
- [ ] Train `writer-ftpo.safetensors` & `director-sculta.safetensors` on M5 Pro and run `training/eval_harness.py` *(needs Mac)*.
- [ ] **Exit gate *(needs Mac)*:** Lower slop score vs base model without lexical-diversity loss, `>= 95%` first-try JSON validity, improved blind read.

### Stage 6 — `.dmg` Packaging
- [x] Add `scripts/build-dmg.sh` (`xcodebuild` + `hdiutil`) bundling helpers (`shakespeare-worker`/`mlx_generate.py`, `video-worker`/`mflux_texture.py`) into `Shakespeare-arm64.dmg` and `Render-arm64.dmg`.
- [x] Verify no weights, no `training/`, and no statically linked `sculta` inside either `.app` (keep `sculta` as external binary; ad-hoc signed).
- [x] Automate `macos-15` CI builds & `.dmg` artifact uploads in `.github/workflows/ci.yml`.
- [ ] **Exit gate *(needs Mac)*:** Mount, clear quarantine, and pass one full end-to-end live run on M5 Pro.

### Stage 7 — Studio Hub, 44 GB Cap & Arcane Ink Liquid Glass
- [x] Add `schemas/settings.v1.json` + sample fixture, `StudioSettings`, `StudioModelCatalog` (up to 40 GB tier: `Qwen4-35B-A3B`, `Qwen3.6-35B-A3B`, `Qwen3.8-27B`, `Gemma 4 31B`/`26B-A4B`, `FLUX.1` 8-bit, `FLUX 3 Image Klein`, `Qwen Image 2.1 Turbo`, `LTX-2.5 + Audio Q8`, `Wan 2.2 A14B`, `HunyuanVideo 1.5`), and macOS Keychain-backed `StudioKeychain`.
- [x] Raise unified memory cap to `44 GB` across `schemas/gpu.lease.json`, `LeaseManager`, `mlx_generate.py`, `MLXLMSubprocessBackend`, and both workers (with `sudo sysctl iogpu.wired_limit_mb=40960|45056` guidance above `36 GB`).
- [x] Add `mlx-vlm` auto-dispatch in `scripts/mlx_generate.py` (for text-only multimodal backbones like `Qwen4-35B-A3B` and `Gemma 4`) and include `mlx-vlm` in `scripts/setup-mac.sh` & `scripts/install-runtime.sh`.
- [x] Refactor `workers/video-worker` to stage-batched execution (all Stage A → all Stage B → all Stage C → all Stage D) and add `ltx2.5` + `hunyuan1.5` routing.
- [x] Create shared `packages/StudioUI` with 6 sharpened native `1344×756` `.webp` **Arcane Ink** Dark/Light wallpapers (pixel-aligned for `Studio Hub`, `Shakespeare`, `Render`), `StudioBackdropView` (with `Pause background art during AI runs`), `.studioGlass` (`Balanced | Clear | Smoke`), and synced `StudioThemeToggle` (`Light | Dark`).
- [x] Build `apps/StudioHubApp` (`Create` 1-prompt Auto-Pilot with optional pause-for-review & 2× Sculta auto-fix, `Apps` standalone runtime installer + quarantine clear, `Models` per-stage `Local | Cloud | Server` + 16–44 GB cap, `Test` smoke benchmark + lease-clear check, `Settings`, and Keychain `Keys`) and apply `StudioUI` to `ShakespeareApp` and `RenderApp`.
- [x] Add `scripts/install-runtime.sh` (no Homebrew/Xcode CLT required), `strip -x` + `ULFO` DMG compression, and `StudioHub-arm64.dmg` in `scripts/build-dmg.sh` & `.github/workflows/ci.yml`.
- [x] Wire pure-Swift `URLSession` cloud/server backends (`OpenAICompatibleLLMBackend` for OpenRouter/OpenAI/Gemini/Anthropic/custom server + `FalTextureBackend`/`FalVideoBackend` via `fal.ai` Queue API with automatic `depth_video` routing & `ffmpeg` clip conforming), Keychain secret injection, smart GPU-lease skipping (`0 GB` local GPU), and 1-click **`Local | Hybrid | Cloud`** preset switcher (`Hybrid` = Cloud Script + Local `mflux` Texture + Cloud Video; `sculta`, Metal passes, `still_parallax`, upscale, and concat stay local).
- [x] Add `schemas/style.v1.json`, `StudioStyleCatalog` with 30 deduplicated FLUX-tuned built-in styles (6 categories × 5, incl. `Stickman Colored`), drop-in custom loader (`style.v1.json` + community `sdxl_prompt_styler`/Fooocus JSON arrays in `styles/`), end-to-end injection in `ScriptAgent` & `video-worker` (auto `depth` vs. `lineart`/`canny` routing + optional style LoRA), 30 tiny `.webp` thumbnails (`238 KB` total), and `StudioStylePicker` with searchable grid + persisted `★ Favorites` (`favorite_styles` in `settings.v1.json`).
- [ ] **Exit gate *(needs Mac)*:** Run `StudioHub.app` Auto-Pilot live end-to-end (Hybrid and/or Local at `40 GB` cap with `iogpu.wired_limit_mb=40960`), verify `Light | Dark` cross-sync across all 3 apps, and record `Qwen4-35B-A3B` / `LTX-2.5` metrics in `benchmarks/results.md`.

## Stage E Auto-Review & Per-Shot Caching (20-Iteration Audit)
- **Per-shot FNV-1a cache (`shot_hash.txt`):** `video-worker` skips unchanged passing shots when fixing failed shots (preserves original shotlist order in `final.mp4`; bypass with `--force`).
- **Stage E deterministic QA (`ClipQualityChecker`):** CPU-only (`$0`) `ffprobe`/`ffmpeg` check verifying file integrity, resolution, duration drift (`<= 0.65s`), `blackdetect` (`< 60%`), and `freezedetect` (`< 85%` on dynamic shots), plus extracting `review_first/mid/last.png`.
- **Optional VLM visual QA (`VisualReviewer`):** Opt-in (`--vlm-review`, off by default in `settings.v1.json`) multimodal review via OpenRouter/OpenAI/Gemini/Anthropic/local server. Gracefully falls back to deterministic verdicts on network/key errors.
- **Batch revision (`shakespeare-worker revise-all`):** Fixes all failed shots from `review_report.v1.json` in one worker session (loads local MLX weights once), preserving `shot_id` and validating each shot with `sculta --strict`.
- **Bounded loop in `StudioHub`:** Configurable `max_rounds` (`1–10`, default `3`), `min_score` (`1–10`, default `7`), zero-progress early stop (`failureSignature`), live **Stop** button, and live **Auto-Review Scorecard** card in the `Create` tab.

## ElevenLabs Voiceover & Muted Video-Model Audio
- **No duplicate work by default:** `VideoRenderOptions.generateAudio` and `AudioSettings.video_model_audio` default to `false`, and `effectiveVideoModelAudio` is strictly forced `false` whenever ElevenLabs is enabled. Cloud `fal.ai` receives `generate_audio: false` and local LTX-2.3/2.5 receives `--no-audio` plus `STUDIO_VIDEO_GENERATE_AUDIO=0`.
- **ElevenLabs TTS (`ElevenLabsBackend.swift`):** Uses `ELEVENLABS_API_KEY` stored in macOS Keychain (**Studio Hub → Keys**), calls `POST /v1/text-to-speech/{voice_id}` (`0 GB` local GPU, skips GPU lease), passes `previous_text`/`next_text` for cross-shot prosody, and retries on `429`/`5xx` (with `Retry-After`).
- **Independent caching & muxing:** Visual clip hashes (`shot_hash.txt`) exclude `narration`, and audio tracks are cached separately (`voice_hash.txt`), so editing narration never re-renders video and editing visuals never re-spends ElevenLabs credits. Stage D+ muxes voiceover onto silent clips (`-c:v copy`, `apad`, `-shortest`, 44.1 kHz stereo AAC) and pads silent shots with matching silent AAC before `final.mp4` concat.
