#!/usr/bin/env python3

from __future__ import annotations

import argparse
import json
import subprocess
import sys
import tempfile
from dataclasses import dataclass
from pathlib import Path

sys.path.append(str(Path(__file__).resolve().parent))
import browser_upstream as bu


@dataclass(frozen=True)
class FileSurface:
    path: str
    added: int
    deleted: int
    hooks: int
    binary: bool = False


def diff_numstat(changed: list[tuple[Path, bytes, bytes | None]]) -> dict[Path, tuple[int, int, bool]]:
    if not changed:
        return {}
    with tempfile.TemporaryDirectory(prefix="zenith-browser-surface.") as tmpdir:
        root = Path(tmpdir)
        (root / "a").mkdir()
        (root / "b").mkdir()
        for rel, pristine, local_bytes in changed:
            a_path = root / "a" / rel
            a_path.parent.mkdir(parents=True, exist_ok=True)
            a_path.write_bytes(pristine)
            if local_bytes is not None:
                b_path = root / "b" / rel
                b_path.parent.mkdir(parents=True, exist_ok=True)
                b_path.write_bytes(local_bytes)
        result = subprocess.run(
            [
                "git",
                "diff",
                "--no-index",
                "--no-ext-diff",
                "--no-renames",
                "--numstat",
                "-z",
                "--",
                "a",
                "b",
            ],
            cwd=root,
            capture_output=True,
            env=bu.clean_git_env(),
        )
    if result.returncode not in (0, 1):
        detail = result.stderr.decode(errors="replace").strip()
        raise SystemExit(f"git diff --no-index failed: {detail}")

    tokens = result.stdout.split(b"\0")
    stats: dict[Path, tuple[int, int, bool]] = {}
    i = 0
    while i < len(tokens):
        token = tokens[i]
        i += 1
        if not token:
            continue
        add_s, del_s, path_field = token.decode().split("\t", 2)
        if path_field:
            raw_path = path_field
        else:
            raw_path = tokens[i].decode()
            i += 2
        rel = Path(raw_path[2:] if raw_path.startswith("a/") else raw_path)
        if add_s == "-" or del_s == "-":
            stats[rel] = (0, 0, True)
        else:
            stats[rel] = (int(add_s), int(del_s), False)
    return stats


def measure() -> tuple[str, list[FileSurface], dict[str, bu.Hooks]]:
    base_sha = bu.read_base_sha()
    upstream = bu.load_upstream_files(base_sha)
    ledger = bu.scan_src_hooks()

    changed: list[tuple[Path, bytes, bytes | None]] = []
    for rel, pristine in sorted(upstream.items()):
        local = bu.BROWSER_DIR / rel
        local_bytes = local.read_bytes() if local.is_file() else None
        if local_bytes != pristine:
            changed.append((rel, pristine, local_bytes))

    stats = diff_numstat(changed)
    files: list[FileSurface] = []
    for rel, _, _ in changed:
        name = rel.as_posix()
        added, deleted, binary = stats[rel]
        hooks = len(ledger[name].lines) if name in ledger else 0
        files.append(FileSurface(path=name, added=added, deleted=deleted, hooks=hooks, binary=binary))
    return base_sha, files, ledger


def main() -> int:
    parser = argparse.ArgumentParser(description="Measure zenith-browser changes against upstream Lightpanda.")
    parser.add_argument("--json", action="store_true", help="output machine-readable JSON")
    args = parser.parse_args()

    base_sha, files, ledger = measure()
    added_lines = sum(item.added for item in files)
    deleted_lines = sum(item.deleted for item in files)
    hooks = bu.total_hooks(ledger)

    if args.json:
        payload = {
            "base_sha": base_sha,
            "changed_files": len(files),
            "added_lines": added_lines,
            "deleted_lines": deleted_lines,
            "hooks": hooks,
            "hook_files": len(ledger),
            "files": [
                {
                    "path": item.path,
                    "added": item.added,
                    "deleted": item.deleted,
                    "hooks": item.hooks,
                    **({"binary": True} if item.binary else {}),
                }
                for item in files
            ],
        }
        print(json.dumps(payload, indent=2))
        return 0

    print(f"Base: {base_sha}")
    print(f"Changed upstream files: {len(files)}")
    print(f"Added lines: +{added_lines}")
    print(f"Deleted lines: -{deleted_lines}")
    print(f"Hooks: {hooks} ({len(ledger)} files)")
    if files:
        print("\nadded\tdeleted\thooks\tfile")
        for item in files:
            if item.binary:
                print(f"-\t-\t{item.hooks}\t{item.path}")
            else:
                print(f"+{item.added}\t-{item.deleted}\t{item.hooks}\t{item.path}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
