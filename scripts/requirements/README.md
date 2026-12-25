# Exact library versions

"Install Runtime" / "Update Runtime" in Studio Hub installs three Python environments. Each one
is installed from a lock file in this folder: the exact version of every library, and nothing
newer. If a lock cannot be installed, the installer stops with an error; it does not fall back
to whatever is newest.

| Environment | Used for | Lock file | Built from |
| --- | --- | --- | --- |
| `venvs/bench` | the writer and model downloads | `bench.lock.txt` | `bench.in` |
| `venvs/mflux` | pictures (FLUX.1 through mflux) | `mflux.lock.txt` | `mflux.in` |
| `venvs/video` | AI video (LTX-2.3 through ltx-2-mlx) | `video.lock.txt` | `video.source` |

## Where the versions come from

- **bench**: the top-level versions are the ones printed in the run report of the first full
  run on a MacBook M5 Pro (build `a21ed23`, 2026-12-23): mlx 0.33.0, mlx-lm 0.32.2,
  mlx-vlm 0.8.6, transformers 5.27.1, xgrammar 0.2.9 and the rest of `bench.in`.
- **mflux**: mflux 0.25.0, which painted every picture of that run.
- **video**: ltx-2-mlx v0.19.0 at one exact commit (it is not on PyPI, so it is installed from
  the source archive of that commit), with the library set from the program's own `uv.lock`.
  One change: mlx 0.32.5 instead of the 0.32.2 its lock names, because 0.32.2 has no build for
  macOS 27. It is the same 0.32 series and the version the picture step already runs on.

## What is and is not proven

- The run report lists only the main libraries. Everything they pull in was resolved on
  2026-12-23, when the locks were built, so a few of those may differ by a patch version from
  what was on the Mac during that run.
- CI installs `bench.lock.txt` (with the CPU builds of torch and MLX) on Linux and runs the
  writer helper with a small real model: free text, forced JSON and prompt memory
  (`scripts/real_model_check.py`).
- CI installs `video.lock.txt` on Linux and checks the command the app builds against the real
  program's option parser (`scripts/ltx_video.py --self-test`).
- A trial job on GitHub's Apple-chip machine runs the installer itself and the same checks.
  It is allowed to fail (the machine is small and its graphics chip is virtual).
- After an install, each environment has `installed.status.txt` (one line: does the installed
  set match the lock) and `installed.freeze.txt` (the full list).

## Changing a version

1. Edit `bench.in`, `mflux.in` or `video.source`.
2. Run `./relock.sh` (or `./relock.sh bench`). It needs `uv`.
3. Run the CI checks, then a real run on a Mac, before shipping the new lock.

`lock_status.py LOCK_FILE` (in `scripts/`) says whether the environment it is run in matches
a lock.
