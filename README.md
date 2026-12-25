# Brokesh Studio Hub for Mac

Turn a story idea into a script, a storyboard and an MP4 with Studio Hub, Shakespeare and Render.

## Start here

[Download the Apple silicon preview](https://github.com/brokeshyt-free/StudioHub/releases/latest/download/Brokesh-Mac-arm64.zip) from Releases. Choose the app ZIP rather than GitHub’s source archive. If there is no published release yet, use the build instructions below.

1. Use macOS 15 or newer on an Apple silicon Mac. Extract the ZIP and move the entire **Brokesh** folder to Applications. Keep the three apps together.
2. Open **StudioHub**. The first launch opens **Apps**. Choose **Install Runtime** and wait until the checks finish. This downloads third-party software and needs an internet connection.
3. Open **Models** and download a writing model that fits the Mac. The initial memory budget uses 75% of physical memory, bounded by the app’s 16–36 GB first-run range. A cap does not guarantee a model will fit. Avoid heavy local models on Macs with less than 16 GB.
4. In **Create**, test a short prompt with zoom motion first. Try “An office worker buys a laptop to save money and discovers the bill.” Look in `~/Movies/StudioPipeline` for projects. Use Shakespeare for story edits and Render for output.

The preview is ad-hoc signed and not Apple notarized. macOS may block it. Verify your download before opening. Do not disable Gatekeeper. Model weights are separate downloads. Optional cloud services need your own credentials and may incur charges. Existing StudioPipeline installations share user settings and projects. Back up those folders first. Brokesh uses separate Keychain entries.

## Build the viewer ZIP

On Apple silicon with Swift 6 and the macOS SDK, run `bash scripts/package-viewer.sh`. Output is in `dist/`. The helper scripts, workers, icons and the SwiftUI resource bundle travel with the apps. The optional Xcode workflow in `scripts/build-dmg.sh` builds individual disk images.

For a GitHub release, push a version tag such as `v0.1.0`. The viewer workflow prepares a draft containing the ZIP and SHA-256 checksum. Verify the archive before publishing the draft.

## Current state

The pipeline is being stabilised in phases. A **Local** run does this today:

- **Script:** a local LLM through `mlx-lm` / `mlx-vlm`. If the model gives no usable reply, the app builds a plain shot list from the narration and labels it. The shot lengths are held to the clip length that was asked for.
- **Picture:** FLUX.1 Depth through `mflux` (download it under **Studio Hub → Models → Image / Style Painter**). If the tool or the model is missing, or a picture fails, the plain 3D render is used.
- **Motion:** a slow FFmpeg zoom on each picture by default. **LTX-2.3** AI video can be chosen under **Studio Hub → Models → Video** (8-bit or 4-bit pack, each with a text encoder: two downloads). It runs on the Mac through [`ltx-2-mlx`](https://github.com/dgrauet/ltx-2-mlx), which **Install Runtime** adds. Every shot then becomes a clip that starts from its picture; a shot whose clip fails gets the zoom. The app does not pick LTX by itself yet.
- **Check:** finished clips are checked as files (they play, have the right size and length, are not black, and an AI clip moves). It does not judge how the pictures look, and nothing is rewritten or re-rendered automatically.
- **Report:** after a run, **Copy report** in Studio Hub copies what each step did and where the app stepped in. The same text is saved as `diagnostics/run_report.txt` in the project folder.
- **Libraries:** **Install Runtime** installs exact, tested versions of every Python library and nothing newer (see [scripts/requirements](scripts/requirements/README.md)).


The AI video feature is experimental. Test a short clip before committing to a long render. See [the project plan](plan.md) for development notes.
