# Stage 0 Benchmark Results (M5 Pro 48 GB)

Run `./benchmarks/run.sh` on your MacBook and record the winners here.
**Target:** Peak RAM `<= 26 GB` (leaves buffer under the 30 GB ceiling).

## LLMs (Calibrated Mixed-Precision MLX: `OptiQ` / `oQ` / `DWQ`, `--kv-bits 8`, `max_kv=16384`)

| Model | Peak RAM (GB) | Prompt (tok/s) | Gen (tok/s) | Wall (s) | Pass (`<= 26 GB`) |
|---|---:|---:|---:|---:|---|
| `mlx-community/Qwen3-30B-A3B-4bit-DWQ` | — | — | — | — | — |
| `Gemma 4 26B-A4B` *(OptiQ / oQ / 4-bit)* | — | — | — | — | — |
| `Qwen4-35B-A3B` *(optional if available)* | — | — | — | — | — |
| `mlx-community/Mistral-Small-3.2-24B-Instruct-2506-4bit` | — | — | — | — | — |
| `mlx-community/Qwen3-14B-4bit` | — | — | — | — | — |

## ControlNet Keyframe (`mflux`, no step skipping)

| Model | Backend | Resolution | Peak RAM (GB) | Time / Frame (s) | Visual Parity | Pass |
|---|---|---|---:|---:|---|---|
| `FLUX.1` Depth/Canny (4-bit) | stock `mflux` | 704x512 | — | — | baseline | — |
| `FLUX.1` Depth/Canny | `qlip-mlx` W4A8 | 704x512 | — | — | — | — |
| `Z-Image-Turbo` / `FLUX.2 Klein` | `qlip-mlx` W4A8 | 704x512 | — | — | — | — |

## Video DiT (704x512, benchmark-gated for parity)

| Model | Config | Frames | Peak RAM (GB) | Wall (s) | Visual Parity | Pass |
|---|---|---|---:|---:|---|---|
| `LTX-2.3` | INT8 streamed + `--nag` | 49 / 97 | — | — | — | — |
| `LTX-2.3` | INT8 + `BlockStreamer` + `--nag` | 97 / 121 | — | — | — | — |
| `Wan 2.2 TI2V-5B` | 4-bit / Q8 | 49 / 97 | — | — | — | — |
| `Wan 2.2 A14B` | `qlip-mlx` W4A8 + single-expert LoRA + LightX2V | 49 | — | — | — | — |
| `Wan 2.2 A14B` | Dual-expert sequential swap + LightX2V *(fallback)* | 49 | — | — | — | — |

## Locked Defaults

- **Script LLM:** _TBD_
- **ControlNet:** _TBD_
- **Use `qlip-mlx` (M5 Metal 4):** _TBD (yes/no)_
- **Primary Video Engine:** _TBD_
- **Secondary / Hero Video Engine:** _TBD_
