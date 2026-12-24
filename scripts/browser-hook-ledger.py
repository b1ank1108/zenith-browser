#!/usr/bin/env python3

from __future__ import annotations

import argparse
import re
import sys
from pathlib import Path

sys.path.append(str(Path(__file__).resolve().parent))
import browser_upstream as bu


def scan(base_sha: str) -> tuple[dict[str, bu.Hooks], list[str]]:
    upstream = bu.load_upstream_files(base_sha, subtree="src")
    ledger = bu.scan_src_hooks()
    unmarked: list[str] = []
    for relative, pristine in sorted(upstream.items()):
        name = f"src/{relative.as_posix()}"
        if name in ledger:
            continue
        local = bu.SRC_DIR / relative
        data = local.read_bytes() if local.is_file() else None
        if data != pristine:
            unmarked.append(name)
    return ledger, unmarked


def format_lines(lines: list[int]) -> str:
    return ", ".join(f"L{n}" for n in lines)


def print_ledger(ledger: dict[str, bu.Hooks], unmarked: list[str]) -> None:
    print(f"## 上游挂载点清单（共 {len(ledger)} 个上游文件、{bu.total_hooks(ledger)} 处标注）\n")
    print("| 文件 | 钩子模块 | 行号 | 说明 |")
    print("| --- | --- | --- | --- |")
    for name, row in ledger.items():
        modules = ", ".join(f"`{m}`" for m in sorted(row.modules))
        print(f"| `{name}` | {modules} | {format_lines(row.lines)} | {len(row.lines)} 处 |")
    print(f"\n## 已改动但没有挂载点标记的上游文件（{len(unmarked)} 个）\n")
    for name in unmarked:
        print(f"- `{name}`")


def check_row(name: str, row: bu.Hooks, modules: str, positions: str, count: int) -> list[str]:
    errors = []
    if set(re.findall(r"\w+", modules)) != row.modules:
        errors.append(f"{name} 模块，文档 {modules.strip()}，源码 {', '.join(sorted(row.modules))}")
    lines = [int(n) for n in re.findall(r"L(\d+)", positions)]
    if re.search(r"L\d+\s*[–-]\s*L", positions):
        actual = [row.lines[0], row.lines[-1]]
        location = f"L{actual[0]}–L{actual[-1]}"
    else:
        actual = row.lines
        location = format_lines(actual)
    if lines != actual or count != len(row.lines):
        errors.append(f"{name} 行号，文档 {positions.strip()}，源码 {location}（{len(row.lines)} 处）")
    return errors


def check_table(doc: str, ledger: dict[str, bu.Hooks]) -> list[str]:
    errors = []
    documented = set()
    total = 0
    for name, modules, positions in re.findall(
        r"^\|\s*`(src/[^`\n]+)`\s*\|([^|\n]*)\|([^|\n]*)\|", doc, re.M
    ):
        if name in documented:
            errors.append(f"{name} 重复登记")
        documented.add(name)
        stated = re.search(r"(\d+)\s*处", positions)
        count = int(stated[1]) if stated else len(re.findall(r"L\d+", positions))
        total += count
        if name in ledger:
            errors.extend(check_row(name, ledger[name], modules, positions, count))
        else:
            errors.append(f"{name} 仅在文档中登记")
    for name in sorted(ledger.keys() - documented):
        errors.append(f"{name} 未在文档中登记")
    if len(documented) != len(ledger):
        errors.append(f"表内文件合计 {len(documented)} 个，源码 {len(ledger)} 个")
    hooks = bu.total_hooks(ledger)
    if total != hooks:
        errors.append(f"表内标注合计 {total} 处，源码 {hooks} 处")
    return errors


def check_summary(doc: str, ledger: dict[str, bu.Hooks]) -> list[str]:
    errors = []
    modules = {p.name for p in bu.ZENITH_DIR.glob("*.zig")}
    listed = set(re.findall(r"`src/zenith/([^/`]+\.zig)`", doc))
    for name in sorted(modules - listed):
        errors.append(f"正文漏列 {name}")
    for name in sorted(listed - modules):
        errors.append(f"正文多列 {name}")

    script = (bu.ZENITH_DIR / "agent_script.zig").read_text(encoding="utf-8")
    page = re.search(r"const page = Object\.freeze\(\{\{(.*?)^\s*\\\\\s*\}\}\);", script, re.M | re.S)
    if not page:
        raise SystemExit("Cannot locate the page API in agent_script.zig")
    methods = re.findall(r"\\\\\s*(\w+):\s*\(", page[1])
    for label, actual in [
        ("上游文件", len(ledger)),
        ("标注", bu.total_hooks(ledger)),
        ("Zig 模块", len(modules)),
        ("`page.*` API", len(methods)),
    ]:
        match = re.search(r"(\d+)\s*[个处]\s*" + re.escape(label), doc)
        if not match or int(match[1]) != actual:
            expected = match[1] if match else "未注明"
            errors.append(f"{label}数量，文档 {expected}，源码 {actual}")
    return errors


def main() -> int:
    parser = argparse.ArgumentParser(description="Generate the browser hook ledger.")
    parser.add_argument("--check", action="store_true", help="compare with UPSTREAM.md")
    args = parser.parse_args()
    doc = bu.UPSTREAM_DOC.read_text(encoding="utf-8")
    ledger, unmarked = scan(bu.read_base_sha(doc))
    print_ledger(ledger, unmarked)
    if not args.check:
        return 0

    errors = check_table(doc, ledger) + check_summary(doc, ledger)
    for error in errors:
        print(error, file=sys.stderr)
    return int(bool(errors))


if __name__ == "__main__":
    sys.exit(main())
