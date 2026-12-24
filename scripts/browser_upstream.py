from __future__ import annotations

import os
import re
import subprocess
from collections.abc import Iterator
from dataclasses import dataclass, field
from pathlib import Path

BROWSER_DIR = Path(__file__).resolve().parents[1]
SRC_DIR = BROWSER_DIR / "src"
ZENITH_DIR = SRC_DIR / "zenith"
UPSTREAM_DOC = BROWSER_DIR / "UPSTREAM.md"
UPSTREAM_CACHE = Path.home() / ".cache/zenith-browser-upstream/lightpanda.git"

MARKER = re.compile(rb"zenith-hook:\s*(\w+(?:\s*,\s*\w+)*)")
BASE_COMMIT_RE = re.compile(r"迁入基线\s*Commit[：:]\s*`([0-9a-fA-F]{40})`")
GIT_LOCAL_ENV_VARS = frozenset({
    "GIT_ALTERNATE_OBJECT_DIRECTORIES",
    "GIT_COMMON_DIR",
    "GIT_DIR",
    "GIT_INDEX_FILE",
    "GIT_OBJECT_DIRECTORY",
    "GIT_WORK_TREE",
})


@dataclass
class Hooks:
    modules: set[str] = field(default_factory=set)
    lines: list[int] = field(default_factory=list)


def clean_git_env() -> dict[str, str]:
    return {k: v for k, v in os.environ.items() if k not in GIT_LOCAL_ENV_VARS}


def read_base_sha(doc: str | None = None) -> str:
    text = UPSTREAM_DOC.read_text(encoding="utf-8") if doc is None else doc
    match = BASE_COMMIT_RE.search(text)
    if not match:
        raise SystemExit(f"Cannot locate base commit SHA in {UPSTREAM_DOC}")
    return match[1].lower()


def load_upstream_files(base_sha: str, subtree: str | None = None) -> dict[Path, bytes]:
    if not (UPSTREAM_CACHE / "HEAD").is_file():
        raise SystemExit(
            f"Missing upstream git cache: {UPSTREAM_CACHE} "
            f"(run scripts/browser-upstream-sync.sh --dry-run {base_sha} to populate it)"
        )
    env = clean_git_env()
    tree = f"{base_sha}:{subtree}" if subtree else base_sha
    listing = subprocess.run(
        ["git", "--git-dir", str(UPSTREAM_CACHE), "ls-tree", "-r", "-z", tree],
        capture_output=True,
        env=env,
    )
    if listing.returncode != 0:
        detail = listing.stderr.decode(errors="replace").strip()
        raise SystemExit(f"Upstream tree {tree} unavailable in {UPSTREAM_CACHE}: {detail}")

    entries: list[tuple[Path, str]] = []
    for item in listing.stdout.split(b"\0"):
        if not item:
            continue
        meta, raw_path = item.split(b"\t", 1)
        _, kind, oid = meta.decode().split()
        if kind == "blob":
            entries.append((Path(raw_path.decode()), oid))
    if not entries:
        return {}

    request = "".join(f"{oid}\n" for _, oid in entries).encode()
    batch = subprocess.run(
        ["git", "--git-dir", str(UPSTREAM_CACHE), "cat-file", "--batch"],
        input=request,
        capture_output=True,
        env=env,
    )
    if batch.returncode != 0:
        detail = batch.stderr.decode(errors="replace").strip()
        raise SystemExit(f"Failed to read upstream blobs from {UPSTREAM_CACHE}: {detail}")

    raw = batch.stdout
    pos = 0
    blobs: dict[Path, bytes] = {}
    for path, oid in entries:
        nl = raw.index(b"\n", pos)
        header = raw[pos:nl].decode()
        parts = header.split()
        if len(parts) != 3 or parts[1] != "blob":
            raise SystemExit(
                f"Missing or invalid upstream blob for {path.as_posix()} ({oid}) in {UPSTREAM_CACHE}: {header}"
            )
        size = int(parts[2])
        pos = nl + 1
        blobs[path] = raw[pos : pos + size]
        pos += size + 1
    return blobs


def source_files(root: Path) -> Iterator[Path]:
    excluded_dirs = {root / "zenith", root / "rust/target"}
    for directory, dirs, files in os.walk(root):
        folder = Path(directory)
        dirs[:] = [d for d in dirs if folder / d not in excluded_dirs]
        for name in files:
            path = folder / name
            if path != root / "snapshot.bin":
                yield path.relative_to(root)


def scan_hooks(data: bytes) -> Hooks:
    row = Hooks()
    for number, line in enumerate(data.split(b"\n"), 1):
        match = MARKER.search(line)
        if match:
            row.lines.append(number)
            row.modules.update(m.strip() for m in match[1].decode().split(","))
    return row


def scan_src_hooks() -> dict[str, Hooks]:
    ledger: dict[str, Hooks] = {}
    for relative in sorted(source_files(SRC_DIR)):
        row = scan_hooks((SRC_DIR / relative).read_bytes())
        if row.lines:
            ledger[f"src/{relative.as_posix()}"] = row
    return ledger


def total_hooks(ledger: dict[str, Hooks]) -> int:
    return sum(len(row.lines) for row in ledger.values())
