#!/usr/bin/env python3
"""Says whether the libraries in this Python environment are the ones a lock file names.

"Update Runtime" installs each environment from a lock file (bench.lock.txt, mflux.lock.txt,
video.lock.txt). This file is run with that environment's Python right after, and by the
checks in CI, to state in one line whether the installed set is the tested set:

  matches bench.lock.txt (84 libraries)
  differs from bench.lock.txt: mlx installed 0.33.1, the lock says 0.33.0; ...

Usage:
  python lock_status.py LOCK_FILE                   every library in the lock must be installed
  python lock_status.py LOCK_FILE --installed-only  compare only what is installed (a Mac lock
                                                    checked on Linux, where some entries do not exist)
  python lock_status.py --self-test

Exit code 0 when the set matches, 1 when it differs, 2 when the lock cannot be read.
No dependencies beyond the standard library.
"""

from __future__ import annotations

import pathlib
import re
import sys
import tempfile

_PIN = re.compile(r"^\s*([A-Za-z0-9][A-Za-z0-9._-]*)\s*==\s*([^\s;#]+)\s*(;.*)?$")
_URL = re.compile(r"^\s*([A-Za-z0-9][A-Za-z0-9._-]*)\s*@\s*(\S+)\s*(;.*)?$")


def normalized(name: str) -> str:
    return re.sub(r"[-_.]+", "-", name).lower()


def read_lock(path: pathlib.Path) -> dict[str, dict]:
    """Entries of a lock file keyed by normalized name: {"name", "version" (None for an entry
    installed from a URL), "conditional" (True when the line only applies on some machines)}."""
    entries: dict[str, dict] = {}
    for line in path.read_text(encoding="utf-8").splitlines():
        if not line.strip() or line.lstrip().startswith("#"):
            continue
        pin = _PIN.match(line)
        if pin:
            entries[normalized(pin.group(1))] = {
                "name": pin.group(1), "version": pin.group(2), "conditional": bool(pin.group(3)),
            }
            continue
        url = _URL.match(line)
        if url:
            entries[normalized(url.group(1))] = {"name": url.group(1), "version": None, "conditional": bool(url.group(3))}
    return entries


def installed_versions() -> dict[str, str]:
    from importlib import metadata

    found: dict[str, str] = {}
    for dist in metadata.distributions():
        name = dist.metadata.get("Name") if dist.metadata else None
        if name:
            found[normalized(name)] = dist.version or ""
    return found


def same_release(installed: str, pinned: str) -> bool:
    """"2.16.0+cpu" is release 2.16.0 built for another target."""
    return installed.split("+", 1)[0] == pinned.split("+", 1)[0]


def differences(entries: dict[str, dict], installed: dict[str, str], installed_only: bool = False) -> list[str]:
    problems: list[str] = []
    for key in sorted(entries):
        entry = entries[key]
        have = installed.get(key)
        if have is None:
            if not installed_only and not entry["conditional"]:
                problems.append(f"{entry['name']} is not installed")
            continue
        if entry["version"] is not None and not same_release(have, entry["version"]):
            problems.append(f"{entry['name']} installed {have}, the lock says {entry['version']}")
    return problems


def status_line(lock_name: str, entries: dict[str, dict], problems: list[str]) -> str:
    if not problems:
        return f"matches {lock_name} ({len(entries)} libraries)"
    shown = "; ".join(problems[:6])
    more = f"; and {len(problems) - 6} more" if len(problems) > 6 else ""
    return f"differs from {lock_name}: {shown}{more}"


def self_test() -> int:
    with tempfile.TemporaryDirectory() as tmp_name:
        lock = pathlib.Path(tmp_name) / "demo.lock.txt"
        lock.write_text(
            "# a comment\n"
            "mlx==0.33.0\n"
            "    # via mlx-lm\n"
            "Mlx_LM==0.32.2\n"
            "mlx-metal==0.33.0 ; sys_platform == 'darwin'\n"
            "torch==2.16.0\n"
            "ltx-core-mlx @ https://example.test/archive/abc.zip#subdirectory=packages/ltx-core-mlx\n"
            "\n",
            encoding="utf-8",
        )
        entries = read_lock(lock)
        assert sorted(entries) == ["ltx-core-mlx", "mlx", "mlx-lm", "mlx-metal", "torch"], sorted(entries)
        assert entries["mlx-lm"]["version"] == "0.32.2" and entries["ltx-core-mlx"]["version"] is None
        assert entries["mlx-metal"]["conditional"] and not entries["mlx"]["conditional"]

        full = {"mlx": "0.33.0", "mlx-lm": "0.32.2", "mlx-metal": "0.33.0", "torch": "2.16.0+cpu", "ltx-core-mlx": "0.19.0", "extra": "1"}
        assert differences(entries, full) == [], "a +cpu build is the same release; extra libraries are fine"
        assert status_line("demo.lock.txt", entries, []) == "matches demo.lock.txt (5 libraries)"

        without_metal = dict(full)
        del without_metal["mlx-metal"]
        assert differences(entries, without_metal) == [], "an entry for other machines may be absent"

        newer = dict(full, mlx="0.33.1")
        problems = differences(entries, newer)
        assert problems == ["mlx installed 0.33.1, the lock says 0.33.0"], problems
        assert status_line("demo.lock.txt", entries, problems) == "differs from demo.lock.txt: mlx installed 0.33.1, the lock says 0.33.0"

        sparse = {"mlx": "0.33.0"}
        assert differences(entries, sparse) == ["ltx-core-mlx is not installed", "Mlx_LM is not installed", "torch is not installed"]
        assert differences(entries, sparse, installed_only=True) == []
        many = [f"lib{i} is not installed" for i in range(9)]
        assert status_line("x", entries, many).endswith("; and 3 more")
    print("OK: lock_status.py self-test passed (reading a lock, version compare, conditional entries, status line).")
    return 0


def main() -> int:
    args = [a for a in sys.argv[1:]]
    if "--self-test" in args:
        return self_test()
    installed_only = "--installed-only" in args
    paths = [a for a in args if not a.startswith("--")]
    if len(paths) != 1:
        print(__doc__.strip().splitlines()[0], file=sys.stderr)
        print("Usage: lock_status.py LOCK_FILE [--installed-only]", file=sys.stderr)
        return 2
    lock = pathlib.Path(paths[0])
    try:
        entries = read_lock(lock)
    except OSError as exc:
        print(f"cannot read {lock.name}: {exc}")
        return 2
    if not entries:
        print(f"{lock.name} names no libraries")
        return 2
    problems = differences(entries, installed_versions(), installed_only=installed_only)
    print(status_line(lock.name, entries, problems))
    return 0 if not problems else 1


if __name__ == "__main__":
    sys.exit(main())
