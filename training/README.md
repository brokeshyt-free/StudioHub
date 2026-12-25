# Stage 5 — Anti-Slop & Director Fine-Tuning (Dev-Side)

Not shipped inside either `.dmg`. Run only **after** Stages 0–3 work end-to-end and you have tested Tier 1–2 zero-training optimizations.

## Policy
- **Use FTPO, not plain DPO**, for anti-slop (`https://github.com/sam-paech/auto-antislop`, MIT). Plain DPO degrades writing quality and lexical diversity.
- **Mix general-purpose data** alongside your real human scripts during SFT/LoRA training (e.g., `--general-ratio 4` to `12`) so narrative logic does not regress.
- **Train two tiny LoRAs** (+100–200 MB each) on your single locked base model:
  1. `writer-ftpo.safetensors` — voice & anti-slop prose
  2. `director-sculta.safetensors` — `narration -> shotlist.v1.json + valid Sculta-Pipe`

## Quick Workflow (on M5 Pro)

1. **Create training venv:**
   ```bash
   ./scripts/setup-mac.sh --with-training
   ```
2. **Collect 50–200 real human scripts** as plain `.txt` files inside `training/data/raw_scripts/` (no synthetic LLM output).
3. **Prepare train/valid JSONL (mixed with general data):**
   ```bash
   python3 training/prepare_dataset.py \
     --scripts-dir training/data/raw_scripts \
     --general-jsonl training/data/general_sample.jsonl \
     --general-ratio 6 \
     --out-dir training/data/writer_sft
   ```
4. **Profile your locked base model & run FTPO** using `sam-paech/auto-antislop` against `training/data/raw_scripts/` to export:
   - `training/data/antislop_profile.json` (pass to `Shakespeare.app` -> Adapters & Anti-Slop)
   - `writer-ftpo.safetensors`
5. **Harvest verified `director-sculta` pairs** from completed projects:
   ```bash
   python3 training/harvest_director_pairs.py --out-dir training/data/director_sft
   ```
6. **Train LoRA with `mlx-lm`:**
   ```bash
   TRAIN_PY="$HOME/Library/Application Support/StudioPipeline/venvs/train/bin/python"
   "$TRAIN_PY" -m mlx_lm lora \
     --model mlx-community/Qwen3-30B-A3B-4bit-DWQ \
     --train --data training/data/director_sft \
     --iters 400 --batch-size 1 --grad-checkpoint \
     --adapter-path training/adapters/director-sculta
   ```
7. **Evaluate against the 20-brief benchmark:**
   ```bash
   python3 training/eval_harness.py \
     --worker workers/shakespeare-worker/.build/release/shakespeare-worker \
     --backend mlx \
     --writer-lora training/adapters/writer-ftpo \
     --director-lora training/adapters/director-sculta
   ```
