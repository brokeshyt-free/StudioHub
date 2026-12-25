#!/usr/bin/env bash
set -euo pipefail

# End-to-end mock pipeline test:
#   shakespeare-worker generate -> video-worker render -> feedback round-trip -> revise -> re-render
# Uses real `sculta`, real `LeaseManager`, and real `ffmpeg` (if installed).

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

APP_SUPPORT="$TMP/support"
PROJECTS="$TMP/projects"
PID="e2e_demo"

echo "==> Building shakespeare-worker & video-worker (debug)"
(cd "$REPO_ROOT/workers/shakespeare-worker" && swift build)
(cd "$REPO_ROOT/workers/video-worker" && swift build)

SW="$REPO_ROOT/workers/shakespeare-worker/.build/debug/shakespeare-worker"
VW="$REPO_ROOT/workers/video-worker/.build/debug/video-worker"

echo "==> 1. Generate script & shotlist (mock LLM + real sculta)"
"$SW" generate \
  --project "$PID" \
  --title "Runaway Ramp E2E" \
  --topic "Pea gravel arrestor bed" \
  --backend mock \
  --app-support "$APP_SUPPORT" \
  --projects-root "$PROJECTS"

test -f "$PROJECTS/$PID/shotlist.v1.json"
test ! -f "$APP_SUPPORT/gpu.lease.json"
# The writing report is saved on every run, also when nothing went wrong.
grep -q '"status" : "ok' "$PROJECTS/$PID/diagnostics/writer_report.json"

echo "==> 2. Render project (real sculta + Metal/placeholder + mock AI + ffmpeg)"
"$VW" render \
  --project "$PID" \
  --backend mock \
  --app-support "$APP_SUPPORT" \
  --projects-root "$PROJECTS"

test -f "$PROJECTS/$PID/render_report.v1.json"
test -f "$PROJECTS/$PID/review_report.v1.json"
test -s "$PROJECTS/$PID/renders/final.mp4"
test ! -f "$APP_SUPPORT/gpu.lease.json"
# Every render saves which route each step took (a mock render has no fallbacks).
grep -q '"status" : "complete"' "$PROJECTS/$PID/diagnostics/render_routes.json"
if grep -q '"is_fallback" : true' "$PROJECTS/$PID/diagnostics/render_routes.json"; then
  echo "ERROR: a mock render must not report fallback routes" >&2
  exit 1
fi

echo "==> 2b. Verify per-shot hash cache skips unchanged shots on re-render"
CACHE_OUT="$("$VW" render --project "$PID" --backend mock --app-support "$APP_SUPPORT" --projects-root "$PROJECTS")"
echo "$CACHE_OUT" | grep -q "cached"
test ! -f "$APP_SUPPORT/gpu.lease.json"

if command -v ffmpeg >/dev/null 2>&1 && command -v ffprobe >/dev/null 2>&1; then
  echo "==> 2c. End-to-end ElevenLabs voiceover TTS + independent voice/visual caching"
  ffmpeg -y -f lavfi -i "sine=frequency=440:sample_rate=44100:duration=0.8" -c:a libmp3lame "$TMP/mock_voice.mp3" >/dev/null 2>&1
  EL_COUNT_FILE="$TMP/el_requests.txt"
  EL_PORT_FILE="$TMP/el_port.txt"
  python3 - "$TMP/mock_voice.mp3" "$EL_COUNT_FILE" "$EL_PORT_FILE" <<'PY' &
import http.server, os, pathlib, socketserver, sys
mp3 = pathlib.Path(sys.argv[1]).read_bytes()
count_file = pathlib.Path(sys.argv[2])
port_file = pathlib.Path(sys.argv[3])
count_file.write_text("0")

class FastThreadingHTTPServer(http.server.ThreadingHTTPServer):
    def server_bind(self):
        # Avoid socket.getfqdn("127.0.0.1"), which can stall >4s on macOS runners.
        socketserver.TCPServer.server_bind(self)
        self.server_name = "127.0.0.1"
        self.server_port = self.server_address[1]

class Handler(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        length = int(self.headers.get("Content-Length", "0"))
        _ = self.rfile.read(length)
        assert self.headers.get("xi-api-key") == "test_el_key"
        n = int(count_file.read_text()) + 1
        count_file.write_text(str(n))
        self.send_response(200)
        self.send_header("Content-Type", "audio/mpeg")
        self.send_header("Content-Length", str(len(mp3)))
        self.end_headers()
        self.wfile.write(mp3)
    def log_message(self, *args):
        pass

srv = FastThreadingHTTPServer(("127.0.0.1", 0), Handler)
tmp_port = port_file.with_suffix(".tmp")
tmp_port.write_text(str(srv.server_address[1]))
os.replace(tmp_port, port_file)
srv.serve_forever()
PY
  EL_PID=$!
  trap 'kill "$EL_PID" >/dev/null 2>&1 || true; rm -rf "$TMP"' EXIT
  for _ in $(seq 1 100); do
    test -s "$EL_PORT_FILE" && break
    sleep 0.1
  done
  test -s "$EL_PORT_FILE" || { echo "ERROR: Mock ElevenLabs server failed to bind port" >&2; exit 1; }
  EL_PORT="$(cat "$EL_PORT_FILE")"

  # First voiced render: synthesizes voiceover for each narrated shot and muxes into final.mp4.
  ELEVENLABS_BASE_URL="http://127.0.0.1:$EL_PORT" ELEVENLABS_API_KEY="test_el_key" \
    "$VW" render --project "$PID" --backend mock --audio-provider elevenlabs --elevenlabs-voice "test_voice" \
    --app-support "$APP_SUPPORT" --projects-root "$PROJECTS"

  test -s "$PROJECTS/$PID/renders/sc01_sh01/voice.mp3"
  test -f "$PROJECTS/$PID/renders/sc01_sh01/voice_hash.txt"
  AUDIO_CODEC="$(ffprobe -v error -select_streams a:0 -show_entries stream=codec_name -of default=nw=1:nk=1 "$PROJECTS/$PID/renders/final.mp4")"
  echo "    final.mp4 audio codec: $AUDIO_CODEC"
  test "$AUDIO_CODEC" = "aac"
  FIRST_CALLS="$(cat "$EL_COUNT_FILE")"
  test "$FIRST_CALLS" -ge 1

  # Second voiced render without changes: BOTH visual and voice caches hit (0 new HTTP calls!).
  ELEVENLABS_BASE_URL="http://127.0.0.1:$EL_PORT" ELEVENLABS_API_KEY="test_el_key" \
    "$VW" render --project "$PID" --backend mock --audio-provider elevenlabs --elevenlabs-voice "test_voice" \
    --app-support "$APP_SUPPORT" --projects-root "$PROJECTS"
  SECOND_CALLS="$(cat "$EL_COUNT_FILE")"
  test "$SECOND_CALLS" = "$FIRST_CALLS"

  # Mutate ONLY narration of shot 1: visual clip stays cached while ONLY voice re-synthesizes!
  python3 - "$PROJECTS/$PID/shotlist.v1.json" <<'PY'
import json, pathlib, sys
p = pathlib.Path(sys.argv[1])
doc = json.loads(p.read_text())
doc["shots"][0]["narration"] = "Updated narration tests independent voice caching."
p.write_text(json.dumps(doc, indent=2))
PY
  VOICE_ONLY_OUT="$(ELEVENLABS_BASE_URL="http://127.0.0.1:$EL_PORT" ELEVENLABS_API_KEY="test_el_key" \
    "$VW" render --project "$PID" --backend mock --audio-provider elevenlabs --elevenlabs-voice "test_voice" \
    --app-support "$APP_SUPPORT" --projects-root "$PROJECTS")"
  echo "$VOICE_ONLY_OUT" | grep -q "sc01_sh01 cached (unchanged)"
  THIRD_CALLS="$(cat "$EL_COUNT_FILE")"
  test "$THIRD_CALLS" -gt "$SECOND_CALLS"

  kill "$EL_PID" >/dev/null 2>&1 || true
  wait "$EL_PID" 2>/dev/null || true
fi

echo "==> 3. Simulate feedback.v1.json round-trip -> revise single shot"
cat > "$PROJECTS/$PID/feedback.v1.json" <<'EOF'
{
  "schema_version": "1.0",
  "project_id": "e2e_demo",
  "shot_id": "sc01_sh01",
  "reason": "intersecting",
  "details": "truck overlaps ramp",
  "suggested_fix": "raise truck Z to 2.5",
  "created_at": "2026-12-16T00:00:00Z"
}
EOF

"$SW" revise \
  --project "$PID" \
  --backend mock \
  --app-support "$APP_SUPPORT" \
  --projects-root "$PROJECTS"

test ! -f "$PROJECTS/$PID/feedback.v1.json"
grep -q "2.5" "$PROJECTS/$PID/shotlist.v1.json"
test ! -f "$APP_SUPPORT/gpu.lease.json"

echo "==> 3b. Simulate failing review_report.v1.json -> revise-all batch fix"
cat > "$PROJECTS/$PID/review_report.v1.json" <<'EOF'
{
  "schema_version": "1.0",
  "project_id": "e2e_demo",
  "round": 1,
  "passed": false,
  "average_score": 4.0,
  "min_score_threshold": 7,
  "vlm_used": false,
  "shots": [
    {
      "shot_id": "sc01_sh01",
      "passed": false,
      "score": 4,
      "source": "deterministic",
      "reason": "black_frame",
      "details": "70% of clip is near-black.",
      "suggested_fix": "brighten lighting mood",
      "checks": ["file_ok", "probe_ok", "black_frame"]
    }
  ],
  "created_at": "2026-12-17T00:00:00Z"
}
EOF

REV_ALL_OUT="$("$SW" revise-all --project "$PID" --backend mock --app-support "$APP_SUPPORT" --projects-root "$PROJECTS")"
echo "$REV_ALL_OUT" | grep -q "REVISED_ALL"
test ! -f "$APP_SUPPORT/gpu.lease.json"

echo "==> 4. Render golden ramp fixture (verifies depth_video depth_seq + 2x upscale)"
mkdir -p "$PROJECTS/ramp_golden"
cp "$REPO_ROOT/schemas/examples/shotlist_ramp.v1.json" "$PROJECTS/ramp_golden/shotlist.v1.json"
"$VW" render \
  --project "ramp_golden" \
  --backend mock \
  --app-support "$APP_SUPPORT" \
  --projects-root "$PROJECTS"

test -f "$PROJECTS/ramp_golden/renders/sc01_sh02/depth_seq/frame_0000.png"
test -f "$PROJECTS/ramp_golden/renders/sc01_sh02/depth_seq/frame_0007.png"
if command -v ffprobe >/dev/null 2>&1; then
  DIMS="$(ffprobe -v error -select_streams v:0 -show_entries stream=width,height -of csv=s=x:p=0 "$PROJECTS/ramp_golden/renders/final.mp4")"
  echo "    final.mp4 resolution: $DIMS"
  test "$DIMS" = "1408x1024"
fi

echo "==> 5. Python runner self-tests (mlx_generate + serve-jsonl + mflux_texture + hf_download) & eval harness"
python3 "$REPO_ROOT/scripts/mlx_generate.py" --self-test
python3 "$REPO_ROOT/scripts/mflux_texture.py" --self-test
python3 "$REPO_ROOT/scripts/ltx_video.py" --self-test
python3 "$REPO_ROOT/scripts/lock_status.py" --self-test
python3 "$REPO_ROOT/scripts/hf_download.py" --self-test
printf '{"model":"m1","prompt":"ping"}\n{"command":"shutdown"}\n' | STUDIO_MLX_TEST_ECHO=1 python3 "$REPO_ROOT/scripts/mlx_generate.py" --serve-jsonl | grep -q '"ok": true'
python3 "$REPO_ROOT/training/eval_harness.py" --worker "$SW" --briefs "$REPO_ROOT/training/eval_briefs.json" --backend mock --limit 3 --out "$TMP/eval.json"

echo "==> 6. Extended CLI feature matrix (10-min long-form, runtime flags, custom drop-in style, selective --shot/--no-upscale, stale GPU lease recovery)"
# 6a. Plant a stale dead-PID gpu.lease.json and verify shakespeare-worker recovers cleanly
mkdir -p "$APP_SUPPORT/styles"
cat > "$APP_SUPPORT/gpu.lease.json" <<'EOF'
{
  "owner": "video-worker",
  "pid": 999999,
  "project_id": "crashed_job",
  "memory_cap_gb": 30,
  "stage": "C:crashed",
  "started_at": "2020-01-01T00:00:00Z",
  "heartbeat_at": "2020-01-01T00:00:00Z"
}
EOF

# 6b. Drop a custom style.v1.json with default_fps=30 and verify propagation through shakespeare-worker
cat > "$APP_SUPPORT/styles/qa_custom.json" <<'EOF'
{
  "schema_version": "style.v1",
  "id": "qa_custom",
  "name": "QA Custom Style",
  "writing_tone": "Crisp mechanical cadence.",
  "director_rules": "High contrast technical lighting.",
  "surface_template": "{prompt}, brushed tungsten finish",
  "preferred_pass": "lineart",
  "default_fps": 30
}
EOF

"$SW" generate \
  --project "long_qa" \
  --title "Long Form QA" \
  --topic "Ten-minute technical documentary on suspension bridge anchorages." \
  --style "qa_custom" \
  --duration 600 \
  --voice-speed 1.15 \
  --voice-enabled \
  --no-dry --no-antislop --no-prompt-cache --no-kv8 --no-xgrammar \
  --backend mock \
  --app-support "$APP_SUPPORT" \
  --projects-root "$PROJECTS"

test ! -f "$APP_SUPPORT/gpu.lease.json"
python3 - "$PROJECTS/long_qa/shotlist.v1.json" "$PROJECTS/long_qa/slop_report.json" <<'PY'
import json, pathlib, sys
sl = json.loads(pathlib.Path(sys.argv[1]).read_text())
sr = json.loads(pathlib.Path(sys.argv[2]).read_text())
assert len(sl["shots"]) >= 6, f"Expected multi-chunk shotlist (>=6 shots across 3 chunks), got {len(sl['shots'])}"
assert sl.get("style_preset") == "qa_custom", f"Expected style_preset qa_custom, got {sl.get('style_preset')}"
ids = [s["shot_id"] for s in sl["shots"]]
assert len(ids) == len(set(ids)), "Duplicate shot_ids in multi-chunk shotlist!"
tts_issues = [i for i in sr.get("issues", []) if i.get("category") == "tts_format"]
assert len(tts_issues) == 0, f"Unexpected TTS hazards in generated script: {tts_issues}"
print(f"    OK 10-min long-form: {len(ids)} unique shots across chunks, style={sl.get('style_preset')}, 0 TTS hazards, stale lease recovered")
PY

# 6c. Selective single-shot render with --shot + --no-upscale + --no-review + --force + --local-texture-model
"$VW" render \
  --project "$PID" \
  --backend mock \
  --local-texture-model "flux1-depth-canny-8bit" \
  --shot "sc01_sh01" \
  --force \
  --no-upscale \
  --no-review \
  --app-support "$APP_SUPPORT" \
  --projects-root "$PROJECTS"

test ! -f "$APP_SUPPORT/gpu.lease.json"
HASH_BEFORE="$(cat "$PROJECTS/$PID/renders/sc01_sh01/shot_hash.txt")"

# Switching --local-texture-model to a newly refreshed model must produce a new cache hash (no stale clip reuse)
"$VW" render \
  --project "$PID" \
  --backend mock \
  --local-texture-model "z-image-turbo-controlnet-8bit" \
  --shot "sc01_sh01" \
  --no-upscale \
  --no-review \
  --app-support "$APP_SUPPORT" \
  --projects-root "$PROJECTS"

test ! -f "$APP_SUPPORT/gpu.lease.json"
HASH_AFTER="$(cat "$PROJECTS/$PID/renders/sc01_sh01/shot_hash.txt")"
test "$HASH_BEFORE" != "$HASH_AFTER"

python3 - "$PROJECTS/$PID/render_report.v1.json" <<'PY'
import json, pathlib, sys
rep = json.loads(pathlib.Path(sys.argv[1]).read_text())
statuses = {s["shot_id"]: s["status"] for s in rep["shots"]}
assert statuses.get("sc01_sh01") == "ok", f"Expected sc01_sh01 ok, got {statuses}"
assert any(v == "skipped" for v in statuses.values()), f"Expected skipped shots with --shot, got {statuses}"
print(f"    OK selective render + local-texture-model cache salt: {statuses}")
PY
if command -v ffprobe >/dev/null 2>&1; then
  DIMS_NO_UP="$(ffprobe -v error -select_streams v:0 -show_entries stream=width,height -of csv=s=x:p=0 "$PROJECTS/$PID/renders/sc01_sh01/clip.mp4")"
  echo "    --no-upscale clip resolution: $DIMS_NO_UP"
  test "$DIMS_NO_UP" = "704x512"
fi

echo "==> 7. Writer safety net: scripted model replies through the real mlx_generate.py helper"
WR_SUPPORT="$TMP/support_writer"
mkdir -p "$WR_SUPPORT/venvs/bench/bin" "$WR_SUPPORT/scripts"
cat > "$WR_SUPPORT/venvs/bench/bin/python" <<'EOF'
#!/usr/bin/env bash
exec python3 "$@"
EOF
chmod +x "$WR_SUPPORT/venvs/bench/bin/python"
cp "$REPO_ROOT/scripts/mlx_generate.py" "$WR_SUPPORT/scripts/"

# A valid 5-second shot list, played back below as the model's second reply.
"$SW" generate --project "wr_seed" --title "Runaway Ramp" --topic "Pea gravel arrestor bed" --duration 5 --backend mock \
  --app-support "$APP_SUPPORT" --projects-root "$PROJECTS" >/dev/null

python3 - "$PROJECTS/wr_seed/shotlist.v1.json" "$TMP/replies_retry.json" "$TMP/replies_blank.json" <<'PY'
import json, pathlib, sys
shotlist = pathlib.Path(sys.argv[1]).read_text()
narration = {"when": "Write the spoken narration", "text": "Loose pea gravel stops a runaway truck fast. Each tire sinks deep."}
blank = {"has_json_schema": True, "text": "{\"schema_version\":\"1.0\",", "then_blanks": 5000, "finish_reason": "length"}
# 7a: the first shot-list reply turns into blanks; the second one (asked without JSON forcing) is fine.
pathlib.Path(sys.argv[2]).write_text(json.dumps([narration, blank, {"has_json_schema": False, "text": shotlist}]))
# 7b: every shot-list reply turns into blanks.
pathlib.Path(sys.argv[3]).write_text(json.dumps([
    narration,
    dict(blank, sticky=True),
    {"has_json_schema": False, "text": "{\"shots\":[", "then_blanks": 5000, "finish_reason": "length", "sticky": True},
]))
PY

# 7a. Blank reply -> stopped early -> one retry without JSON forcing -> the model's own shot list is used.
WR_OUT="$(STUDIO_MLX_TEST_REPLIES="$TMP/replies_retry.json" "$SW" generate --project "wr_retry" --title "Runaway Ramp" \
  --topic "Pea gravel arrestor bed" --duration 5 --backend mlx --app-support "$WR_SUPPORT" --projects-root "$PROJECTS")"
echo "$WR_OUT" | grep -q "Writing report saved: 1 failed try"
test ! -f "$WR_SUPPORT/gpu.lease.json"
python3 - "$PROJECTS/wr_retry" <<'PY'
import json, pathlib, sys
project = pathlib.Path(sys.argv[1])
rep = json.loads((project / "diagnostics" / "writer_report.json").read_text())
sl = json.loads((project / "shotlist.v1.json").read_text())
assert rep["status"] in ("ok", "ok_with_fallbacks"), rep["status"]
assert rep["used_short_path"] is True and rep["llm_calls"] == 3, (rep["used_short_path"], rep["llm_calls"])
tries = rep["failed_attempts"]
assert len(tries) == 1, [t["outcome"] for t in tries]
t = tries[0]
assert t["step"] == "shotlist" and t["outcome"] == "blank_run" and t["finish_reason"] == "blank_run", t
assert t["json_forcing"] is True and t["blank_run_chars"] >= 200, (t["json_forcing"], t["blank_run_chars"])
assert t["raw_reply_chars"] < 1000, f"the blank reply was not stopped early ({t['raw_reply_chars']} chars)"
assert not any(f["kind"] == "app_built_shotlist" for f in rep["fallbacks"]), rep["fallbacks"]
assert sl["project_id"] == "wr_retry" and len(sl["shots"]) >= 1
assert "python" in rep["library_versions"], rep["library_versions"]
print(f"    OK blank reply stopped after {t['raw_reply_chars']} chars; the retry without JSON forcing gave {len(sl['shots'])} shot(s)")
PY

# 7b. Blank replies on every try -> the app builds a plain shot list from the narration (exit 0, labelled).
STUDIO_MLX_TEST_REPLIES="$TMP/replies_blank.json" "$SW" generate --project "wr_blank" --title "Runaway Ramp" \
  --topic "Pea gravel arrestor bed" --duration 5 --backend mlx --app-support "$WR_SUPPORT" --projects-root "$PROJECTS" >/dev/null
test ! -f "$WR_SUPPORT/gpu.lease.json"
python3 - "$PROJECTS/wr_blank" <<'PY'
import json, pathlib, sys
project = pathlib.Path(sys.argv[1])
rep = json.loads((project / "diagnostics" / "writer_report.json").read_text())
sl = json.loads((project / "shotlist.v1.json").read_text())
assert rep["status"] == "ok_with_fallbacks", rep["status"]
kinds = [f["kind"] for f in rep["fallbacks"]]
assert "app_built_shotlist" in kinds, kinds
tries = rep["failed_attempts"]
assert [t["outcome"] for t in tries] == ["blank_run", "blank_run"], [t["outcome"] for t in tries]
assert [t["json_forcing"] for t in tries] == [True, False], "the second try must drop JSON forcing"
assert tries[0]["max_tokens"] == tries[1]["max_tokens"], "the token limit must not grow after a blank reply"
assert len(sl["shots"]) >= 1 and all(s["blockout"]["sculta_code"].strip() for s in sl["shots"])
total = sum(s["duration_sec"] for s in sl["shots"])
assert 4.0 <= total <= 6.5, f"the shots add up to {total}s for a 5s clip"
assert "gravel" in " ".join(s["narration"] for s in sl["shots"]), "the narration must be kept"
print(f"    OK app-built shot list: {len(sl['shots'])} shot(s), {total:g}s, narration kept")
PY

if command -v ffmpeg >/dev/null 2>&1 && command -v ffprobe >/dev/null 2>&1; then
  echo "==> 8. Live render with no AI tools installed: plain 3D pictures + slow zoom still give a video"
  LIVE_SUPPORT="$TMP/support_live"
  mkdir -p "$LIVE_SUPPORT"
  LIVE_OUT="$("$VW" render --project "wr_blank" --backend live --texture-mode local --video-mode local --engine still-zoom \
    --app-support "$LIVE_SUPPORT" --projects-root "$PROJECTS")"
  test ! -f "$LIVE_SUPPORT/gpu.lease.json"
  test -s "$PROJECTS/wr_blank/renders/final.mp4"
  echo "$LIVE_OUT" | grep -q "^\[route\] picture: FALLBACK - the picture tool (mflux) is not installed"
  echo "$LIVE_OUT" | grep -q "^\[route\] motion: slow zoom on each picture (FFmpeg); no video AI is used"
  python3 - "$PROJECTS/wr_blank" <<'PY'
import json, pathlib, subprocess, sys
project = pathlib.Path(sys.argv[1])
rep = json.loads((project / "diagnostics" / "render_routes.json").read_text())
shots = json.loads((project / "shotlist.v1.json").read_text())["shots"]
planned = {r["step"]: r for r in rep["planned"]}
assert rep["status"] == "complete" and rep["final_video"] == "renders/final.mp4", rep
assert planned["picture"]["route"] == "plain-3d-render" and planned["picture"]["is_fallback"] is True, planned["picture"]
assert planned["motion"]["route"] == "ffmpeg-zoom" and planned["motion"]["is_fallback"] is False, planned["motion"]
assert planned["scene"]["route"] == "sculta" and planned["final"]["route"] == "ffmpeg"
assert [s["shot_id"] for s in rep["shots"]] == [s["shot_id"] for s in shots]
for s in rep["shots"]:
    assert s["status"] == "ok" and s["scene"] == "sculta" and s["picture"] == "plain-3d-render" and s["motion"] == "ffmpeg-zoom", s
final = project / "renders" / "final.mp4"
probe = json.loads(subprocess.check_output([
    "ffprobe", "-v", "error", "-select_streams", "v:0", "-show_entries", "stream=width,height:format=duration", "-of", "json", str(final)]))
want = sum(float(s["duration_sec"]) for s in shots)
got = float(probe["format"]["duration"])
assert abs(got - want) <= 0.25 * len(shots) + 0.1, f"final.mp4 is {got:.2f}s but the shots add up to {want:.2f}s"
size = (probe["streams"][0]["width"], probe["streams"][0]["height"])
assert size == (1408, 1024), size
review = json.loads((project / "review_report.v1.json").read_text())
flagged = [(s["shot_id"], s.get("reason"), s["details"]) for s in review["shots"] if not s["passed"]]
assert not flagged, f"a zoom clip of the plain render must pass the technical checks: {flagged}"
for s in shots:
    assert (project / "renders" / s["shot_id"] / "plain_render.png").stat().st_size > 0, "the plain picture is sculta's own render"
print(f"    OK live render without AI tools: {len(shots)} shot(s), final.mp4 {got:.2f}s at {size[0]}x{size[1]}, review passed")
PY

  echo "==> 8b. Picture step through the real mflux_texture.py helper (stand-in mflux): a failed picture falls back, the rest are painted"
  MF_SUPPORT="$TMP/support_mflux"
  MF_SITE="$TMP/fake_mflux_site"
  MF_REPO="$MF_SUPPORT/models/hf/hub/models--mflux-community--flux-1-dev-depth-mflux-q8"
  mkdir -p "$MF_SUPPORT/venvs/mflux/bin" "$MF_SUPPORT/scripts" "$MF_REPO/snapshots/abc123/transformer" \
    "$MF_SITE/mflux/models/flux/variants/depth" "$MF_SITE/mflux-0.25.0.dist-info"
  cp "$REPO_ROOT/scripts/mflux_texture.py" "$MF_SUPPORT/scripts/"
  # The weights count as downloaded the same way the app's own downloader marks them.
  echo "weights" > "$MF_REPO/snapshots/abc123/transformer/0.safetensors"
  cat > "$MF_REPO/.studio_download_state.json" <<'EOF'
{"repo_id": "mflux-community/flux-1-dev-depth-mflux-q8", "commit_hash": "abc123", "status": "complete", "expected_files": ["transformer/0.safetensors"]}
EOF
  printf 'Metadata-Version: 2.1\nName: mflux\nVersion: 0.25.0\n' > "$MF_SITE/mflux-0.25.0.dist-info/METADATA"
  touch "$MF_SITE/mflux/__init__.py" "$MF_SITE/mflux/models/__init__.py" "$MF_SITE/mflux/models/flux/__init__.py" \
    "$MF_SITE/mflux/models/flux/variants/__init__.py" "$MF_SITE/mflux/models/flux/variants/depth/__init__.py"
  cat > "$MF_SITE/mflux/models/flux/flux_initializer.py" <<'EOF'
class DepthPro:
    """Stand-in for the 1.9 GB model the real mflux loads here. The helper must swap it out."""
EOF
  cat > "$MF_SITE/mflux/models/flux/variants/depth/flux_depth.py" <<'EOF'
"""Stand-in for mflux 0.25's depth tool: same names and arguments; it copies the depth image."""
import os
import shutil

from mflux.models.flux import flux_initializer


class _Image:
    def __init__(self, source):
        self.source = source

    def save(self, path, export_json_metadata=False, overwrite=False):
        assert overwrite is True
        shutil.copyfile(self.source, path)


class Flux1Depth:
    def __init__(self, quantize=None, model_path=None, lora_paths=None, lora_scales=None, bake_lora=True, model_config=None):
        assert quantize == 8, quantize
        assert os.environ.get("HF_HUB_OFFLINE") == "1", "the picture tool must not download during a render"
        assert os.path.isdir(os.path.join(os.environ["HF_HOME"], "hub")), os.environ["HF_HOME"]
        self.depth_pro = flux_initializer.DepthPro()
        assert type(self.depth_pro).__name__ == "_NoDepthEstimator", "the unused depth estimator was loaded"

    def generate_image(self, seed, prompt, num_inference_steps=4, height=1024, width=1024, guidance=4.0,
                       image_path=None, image_strength=None, depth_image_path=None, scheduler="linear"):
        assert prompt and num_inference_steps == 20 and guidance == 10.0, (prompt, num_inference_steps, guidance)
        assert (width, height) == (704, 512), (width, height)
        assert depth_image_path and os.path.isfile(depth_image_path), depth_image_path
        fail = os.environ.get("FAKE_MFLUX_FAIL_SHOT")
        if fail and ("/" + fail + "/") in str(depth_image_path):
            raise RuntimeError("[metal::malloc] out of memory (stand-in failure)")
        return _Image(depth_image_path)
EOF
  cat > "$MF_SUPPORT/venvs/mflux/bin/python" <<EOF
#!/usr/bin/env bash
export PYTHONPATH="$MF_SITE"
exec python3 "\$@"
EOF
  chmod +x "$MF_SUPPORT/venvs/mflux/bin/python"

  FAIL_SHOT="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["shots"][-1]["shot_id"])' "$PROJECTS/$PID/shotlist.v1.json")"
  MF_OUT="$(FAKE_MFLUX_FAIL_SHOT="$FAIL_SHOT" "$VW" render --project "$PID" --backend live --texture-mode local --video-mode local \
    --engine still-zoom --force --no-review --no-upscale --app-support "$MF_SUPPORT" --projects-root "$PROJECTS")"
  test ! -f "$MF_SUPPORT/gpu.lease.json"
  test -s "$PROJECTS/$PID/renders/final.mp4"
  echo "$MF_OUT" | grep -q "^\[route\] picture: painted by FLUX.1 through mflux 0.25.0 (depth tool, 8-bit)"
  echo "$MF_OUT" | grep -q "^\[fallback\] picture ($FAIL_SHOT): mflux did not make this picture (RuntimeError: \[metal::malloc\] out of memory"
  python3 - "$PROJECTS/$PID" "$FAIL_SHOT" <<'PY'
import json, pathlib, sys
project, fail = pathlib.Path(sys.argv[1]), sys.argv[2]
rep = json.loads((project / "diagnostics" / "render_routes.json").read_text())
planned = {r["step"]: r for r in rep["planned"]}
assert planned["picture"]["route"] == "mflux" and planned["picture"]["is_fallback"] is False, planned["picture"]
assert rep["environment"]["mflux_version"] == "0.25.0" and rep["environment"]["picture_model_downloaded"] is True, rep["environment"]
routes = {s["shot_id"]: s for s in rep["shots"]}
assert routes[fail]["picture"] == "plain-3d-render" and routes[fail]["status"] == "ok", routes[fail]
painted = [sid for sid, s in routes.items() if s["picture"] == "mflux-depth"]
assert len(painted) == len(routes) - 1, routes
picture_fallbacks = [f for f in rep["fallbacks"] if f["step"] == "picture"]
assert len(picture_fallbacks) == 1 and picture_fallbacks[0]["shot_id"] == fail, rep["fallbacks"]
assert "out of memory" in picture_fallbacks[0]["detail"] and "plain 3D render" in picture_fallbacks[0]["detail"], picture_fallbacks[0]
# A shot that fell back is not cached, so the next render tries the real route again.
assert not (project / "renders" / fail / "shot_hash.txt").exists()
other = [f for f in rep["fallbacks"] if f["step"] != "picture"]
if other:
    print(f"    NOTE other steps fell back on this machine: {other}")
else:
    for sid in painted:
        assert (project / "renders" / sid / "shot_hash.txt").exists(), sid
print(f"    OK {len(painted)} picture(s) painted through the helper; {fail} fell back to the plain render")
PY

  # Rendering again (the picture tool works this time) repaints only the shot that had fallen back.
  "$VW" render --project "$PID" --backend live --texture-mode local --video-mode local \
    --engine still-zoom --no-review --no-upscale --app-support "$MF_SUPPORT" --projects-root "$PROJECTS" >/dev/null
  python3 - "$PROJECTS/$PID" "$FAIL_SHOT" <<'PY'
import json, pathlib, sys
project, fail = pathlib.Path(sys.argv[1]), sys.argv[2]
rep = json.loads((project / "diagnostics" / "render_routes.json").read_text())
routes = {s["shot_id"]: s for s in rep["shots"]}
assert routes[fail]["picture"] == "mflux-depth", routes[fail]
assert not [f for f in rep["fallbacks"] if f["step"] == "picture"], rep["fallbacks"]
if rep["fallbacks"]:
    print(f"    NOTE other steps fell back on this machine: {rep['fallbacks']}")
else:
    assert all(s["picture"] == "cached" for sid, s in routes.items() if sid != fail), routes
    assert (project / "renders" / fail / "shot_hash.txt").exists()
print(f"    OK second render repainted {fail} through the helper; unchanged shots are reused")
PY

  echo "==> 8c. Video step through the real ltx_video.py helper (stand-in ltx-2-mlx): AI clips, one failed clip falls back to the zoom"
  LTX_SUPPORT="$TMP/support_ltx"
  LTX_SITE="$TMP/fake_ltx_site"
  LTX_HUB="$LTX_SUPPORT/models/hf/hub"
  LTX_PACK="$LTX_HUB/models--dgrauet--ltx-2.3-mlx-q4"
  LTX_GEMMA="$LTX_HUB/models--mlx-community--gemma-3-12b-it-4bit"
  mkdir -p "$LTX_SUPPORT/venvs/video/bin" "$LTX_SUPPORT/scripts" "$LTX_SITE/ltx_pipelines_mlx" \
    "$LTX_SITE/ltx_pipelines_mlx-0.19.0.dist-info" "$LTX_PACK/snapshots/abc123" "$LTX_PACK/refs" \
    "$LTX_GEMMA/snapshots/def456" "$LTX_GEMMA/refs"
  cp "$REPO_ROOT/scripts/ltx_video.py" "$LTX_SUPPORT/scripts/"
  # The model files count as downloaded the same way the app's own downloader marks them.
  PACK_FILES="connector.safetensors vae_decoder.safetensors vae_encoder.safetensors audio_vae.safetensors vocoder.safetensors spatial_upscaler_x2_v1_1.safetensors spatial_upscaler_x2_v1_1_config.json transformer-distilled-1.1.safetensors config.json embedded_config.json"
  for f in $PACK_FILES; do echo "weights" > "$LTX_PACK/snapshots/abc123/$f"; done
  printf 'abc123' > "$LTX_PACK/refs/main"
  python3 - "$LTX_PACK" "dgrauet/ltx-2.3-mlx-q4" "abc123" $PACK_FILES <<'PY'
import json, pathlib, sys
repo, repo_id, commit, files = pathlib.Path(sys.argv[1]), sys.argv[2], sys.argv[3], sys.argv[4:]
(repo / ".studio_download_state.json").write_text(json.dumps(
    {"repo_id": repo_id, "commit_hash": commit, "status": "complete", "expected_files": files}))
PY
  GEMMA_FILES="config.json tokenizer.json model-00001-of-00002.safetensors"
  for f in $GEMMA_FILES; do echo "weights" > "$LTX_GEMMA/snapshots/def456/$f"; done
  printf 'def456' > "$LTX_GEMMA/refs/main"
  python3 - "$LTX_GEMMA" "mlx-community/gemma-3-12b-it-4bit" "def456" $GEMMA_FILES <<'PY'
import json, pathlib, sys
repo, repo_id, commit, files = pathlib.Path(sys.argv[1]), sys.argv[2], sys.argv[3], sys.argv[4:]
(repo / ".studio_download_state.json").write_text(json.dumps(
    {"repo_id": repo_id, "commit_hash": commit, "status": "complete", "expected_files": files}))
PY
  printf 'Metadata-Version: 2.1\nName: ltx-pipelines-mlx\nVersion: 0.19.0\n' > "$LTX_SITE/ltx_pipelines_mlx-0.19.0.dist-info/METADATA"
  touch "$LTX_SITE/ltx_pipelines_mlx/__init__.py"
  cat > "$LTX_SITE/ltx_pipelines_mlx/__main__.py" <<'EOF'
"""Stand-in for ltx-2-mlx 0.19's `generate --distilled`: it takes the same command, checks what
the app's helper promises, and writes a short moving clip with ffmpeg instead of running a model."""
import argparse
import os
import shutil
import subprocess
import sys

parser = argparse.ArgumentParser()
parser.add_argument("command")
parser.add_argument("--distilled", action="store_true")
parser.add_argument("--model", required=True)
parser.add_argument("--gemma", required=True)
parser.add_argument("--prompt", required=True)
parser.add_argument("--image", required=True)
parser.add_argument("--height", type=int, required=True)
parser.add_argument("--width", type=int, required=True)
parser.add_argument("--frames", type=int, required=True)
parser.add_argument("--frame-rate", type=float, required=True)
parser.add_argument("--seed", type=int, default=42)
parser.add_argument("--output", required=True)
parser.add_argument("--no-audio", action="store_true")
parser.add_argument("--low-ram", action="store_true")
args = parser.parse_args()

assert args.command == "generate" and args.distilled, sys.argv
assert os.environ.get("HF_HUB_OFFLINE") == "1", "the video program must not download during a render"
assert os.path.isfile(os.path.join(args.model, "transformer-distilled-1.1.safetensors")), args.model
assert os.path.isfile(os.path.join(args.gemma, "config.json")), args.gemma
assert os.path.isfile(args.image), args.image
assert (args.width, args.height) == (704, 512), (args.width, args.height)
assert (args.frames - 1) % 8 == 0 and 9 <= args.frames <= 121, args.frames
assert args.no_audio, "the model's own sound is off unless asked for"
assert args.prompt.strip(), "a clip needs a motion prompt"
ffmpeg = shutil.which("ffmpeg")
assert ffmpeg, "the app's FFmpeg must be on PATH for the video program"

print("Mode: Distilled Two-Stage (stand-in)")
fail = os.environ.get("FAKE_LTX_FAIL_SHOT")
if os.environ.get("FAKE_LTX_FAIL_ALL") == "1" or (fail and ("/" + fail + "/") in args.image):
    print("RuntimeError: [metal::malloc] Unable to allocate 4 GB (stand-in failure)", file=sys.stderr)
    sys.exit(1)
subprocess.run([
    ffmpeg, "-loglevel", "error", "-y", "-f", "lavfi",
    "-i", f"testsrc2=s={args.width}x{args.height}:r={args.frame_rate:g}",
    "-frames:v", str(args.frames), "-c:v", "libx264", "-pix_fmt", "yuv420p", args.output,
], check=True)
print(f"Saved to: {args.output}")
EOF
  cat > "$LTX_SUPPORT/venvs/video/bin/python" <<EOF
#!/usr/bin/env bash
export PYTHONPATH="$LTX_SITE"
exec python3 "\$@"
EOF
  chmod +x "$LTX_SUPPORT/venvs/video/bin/python"

  FAIL_SHOT="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["shots"][-1]["shot_id"])' "$PROJECTS/$PID/shotlist.v1.json")"
  LTX_OUT="$(FAKE_LTX_FAIL_SHOT="$FAIL_SHOT" "$VW" render --project "$PID" --backend live --texture-mode local --video-mode local \
    --engine ltx2.3-q4 --force --app-support "$LTX_SUPPORT" --projects-root "$PROJECTS" 2>&1)"
  test ! -f "$LTX_SUPPORT/gpu.lease.json"
  test -s "$PROJECTS/$PID/renders/final.mp4"
  echo "$LTX_OUT" | grep -q "video program (ltx-2-mlx) 0.19.0: found · video model: downloaded"
  echo "$LTX_OUT" | grep -q "^\[route\] motion: LTX-2.3 fast (4-bit, smaller) through ltx-2-mlx 0.19.0: one AI clip per shot"
  echo "$LTX_OUT" | grep -q "^\[fallback\] motion ($FAIL_SHOT): ltx-2-mlx did not make this clip (ltx-2-mlx stopped with exit code 1: .*Unable to allocate 4 GB"
  python3 - "$PROJECTS/$PID" "$FAIL_SHOT" <<'PY'
import json, pathlib, subprocess, sys
project, fail = pathlib.Path(sys.argv[1]), sys.argv[2]
rep = json.loads((project / "diagnostics" / "render_routes.json").read_text())
shots = json.loads((project / "shotlist.v1.json").read_text())["shots"]
planned = {r["step"]: r for r in rep["planned"]}
assert planned["motion"]["route"] == "video-ai" and planned["motion"]["is_fallback"] is False, planned["motion"]
env = rep["environment"]
assert env["video_program_version"] == "0.19.0" and env["video_model_downloaded"] is True and env.get("video_helper"), env
routes = {s["shot_id"]: s for s in rep["shots"]}
assert routes[fail]["motion"] == "ffmpeg-zoom" and routes[fail]["status"] == "ok", routes[fail]
animated = [sid for sid, s in routes.items() if s["motion"] == "video-ai"]
assert len(animated) == len(routes) - 1 and len(animated) >= 1, routes
motion_fallbacks = [f for f in rep["fallbacks"] if f["step"] == "motion"]
assert len(motion_fallbacks) == 1 and motion_fallbacks[0]["shot_id"] == fail, rep["fallbacks"]
assert "slow zoom" in motion_fallbacks[0]["detail"], motion_fallbacks[0]
# A shot that fell back is not cached, so the next render tries the video model again.
assert not (project / "renders" / fail / "shot_hash.txt").exists()
# Every clip, AI or zoom, is as long as its shot: the final video has the length that was asked.
final = project / "renders" / "final.mp4"
probe = json.loads(subprocess.check_output([
    "ffprobe", "-v", "error", "-select_streams", "v:0", "-show_entries", "stream=width,height:format=duration", "-of", "json", str(final)]))
want = sum(float(s["duration_sec"]) for s in shots)
got = float(probe["format"]["duration"])
assert abs(got - want) <= 0.25 * len(shots) + 0.1, f"final.mp4 is {got:.2f}s but the shots add up to {want:.2f}s"
assert (probe["streams"][0]["width"], probe["streams"][0]["height"]) == (1408, 1024), probe["streams"][0]
# The file check passes the AI clips too (right size, right length, and they move).
review = json.loads((project / "review_report.v1.json").read_text())
flagged = [(s["shot_id"], s.get("reason"), s["details"]) for s in review["shots"] if not s["passed"]]
assert not flagged, f"clips from the video step must pass the file check: {flagged}"
for sid in animated:
    assert not (project / "renders" / sid / "clip_model.mp4").exists(), "the model's own clip is removed once fitted"
print(f"    OK {len(animated)} AI clip(s) through the helper; {fail} fell back to the zoom; final.mp4 {got:.2f}s, file check passed")
PY

  # A model that fails on every shot is tried twice, then the remaining shots take the zoom at once.
  # (The long-form project from step 6 has enough shots to show it.)
  LTX_ALL_OUT="$(FAKE_LTX_FAIL_ALL=1 "$VW" render --project "long_qa" --backend live --texture-mode local --video-mode local \
    --engine ltx2.3-q4 --force --no-review --no-upscale --app-support "$LTX_SUPPORT" --projects-root "$PROJECTS" 2>&1)"
  test -s "$PROJECTS/long_qa/renders/final.mp4"
  echo "$LTX_ALL_OUT" | grep -q "so it was not tried again; the slow zoom on the picture is used instead"
  python3 - "$PROJECTS/long_qa" <<'PY'
import json, pathlib, sys
project = pathlib.Path(sys.argv[1])
rep = json.loads((project / "diagnostics" / "render_routes.json").read_text())
assert rep["status"] == "complete", rep["status"]
assert len(rep["shots"]) >= 3, "this check needs a project with at least three shots"
assert all(s["motion"] == "ffmpeg-zoom" and s["status"] == "ok" for s in rep["shots"]), rep["shots"]
details = [f["detail"] for f in rep["fallbacks"] if f["step"] == "motion"]
tried = [d for d in details if "did not make this clip" in d]
skipped = [d for d in details if "was not tried again" in d]
assert len(details) == len(rep["shots"]), details
assert len(tried) == 2 and len(skipped) == len(rep["shots"]) - 2, details
print(f"    OK a video model that keeps failing: {len(tried)} tries, {len(skipped)} shot(s) straight to the zoom, video still made")
PY

  # Nothing installed for the video step: the plan says what is missing before any work starts.
  NOVID_OUT="$("$VW" render --project "$PID" --backend live --texture-mode local --video-mode local \
    --engine ltx2.3 --force --no-review --no-upscale --app-support "$LIVE_SUPPORT" --projects-root "$PROJECTS" 2>&1)"
  echo "$NOVID_OUT" | grep -q "video program (ltx-2-mlx): missing · video model: not downloaded"
  echo "$NOVID_OUT" | grep -q "^\[route\] motion: FALLBACK - the video program (ltx-2-mlx) is not installed, so every shot gets the slow zoom"
  # The program is there but the other pack (8-bit) was never downloaded.
  NOPACK_OUT="$("$VW" render --project "$PID" --backend live --texture-mode local --video-mode local \
    --engine ltx2.3 --force --no-review --no-upscale --app-support "$LTX_SUPPORT" --projects-root "$PROJECTS" 2>&1)"
  echo "$NOPACK_OUT" | grep -q "^\[route\] motion: FALLBACK - the video model dgrauet/ltx-2.3-mlx-q8 is not downloaded, so every shot gets the slow zoom"
  test -s "$PROJECTS/$PID/renders/final.mp4"
  echo "    OK missing video program and missing video model are named in the plan; the zoom still gives a video"
fi

echo "OK: E2E mock pipeline + cache + ElevenLabs TTS + auto-review + revise-all + depth_seq + 2x upscale + 10-min/flags/custom-style/stale-lease + local-texture-model + eval harness + writer safety net + always-finishing live render + local AI video route passed!"
