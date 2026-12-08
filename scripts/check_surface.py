#!/usr/bin/env python3
"""Verify every public GDScript SDK surface member is documented in README.md or listed in sdk-surface.json."""

from __future__ import annotations

import json
import re
import sys
from pathlib import Path

SURFACE_FILES: dict[str, str] = {
    "": "core/couch_games_sdk.gd",
    "lobby": "lobby/couch_lobby.gd",
    "experience": "experience/couch_experience.gd",
    "webrtc": "webrtc/couch_webrtc.gd",
    "game": "game/couch_game_files.gd",
}

GDSCRIPT_PATTERNS = (
    re.compile(r"^(?:static\s+)?func\s+([a-z]\w*)\s*\(", re.MULTILINE),
    re.compile(r"^signal\s+([a-z]\w*)", re.MULTILINE),
    re.compile(r"^const\s+([A-Z]\w*)", re.MULTILINE),
    re.compile(r"^var\s+([a-z]\w*)", re.MULTILINE),
)

IDENT_RE = re.compile(r"[A-Za-z_]\w*")
FENCE_RE = re.compile(r"^\s*(```+|~~~+)")
HEADING_RE = re.compile(r"^\s*#{1,6}\s+(.+)$")
CODESPAN_RE = re.compile(r"`([^`]+)`")
TABLE_ROW_RE = re.compile(r"^\s*\|(.+)\|\s*$")
TABLE_SEP_RE = re.compile(r"^\s*\|(?:\s*:?-+:?\s*\|)+\s*$")
SINGLE_IDENT_RE = re.compile(r"^[A-Za-z_]\w*(?:\.[A-Za-z_]\w*)?(?:\([^)]*\))?$")
CALL_RE = re.compile(r"\b([A-Za-z_]\w*)\s*\(")
DOT_RE = re.compile(r"\b([A-Za-z_]\w*)\.([A-Za-z_]\w*)\b")
CAMEL_OR_PASCAL_RE = re.compile(r"^(?:[a-z][a-z0-9]*[A-Z]|[A-Z][a-z0-9]+[A-Z])")


def extract_surface(root: Path) -> dict[str, set[str]]:
    surface: dict[str, set[str]] = {}
    for namespace, rel_path in SURFACE_FILES.items():
        file_path = root / rel_path
        text = file_path.read_text(encoding="utf-8") if file_path.is_file() else ""
        names: set[str] = set()
        for pattern in GDSCRIPT_PATTERNS:
            names.update(pattern.findall(text))
        surface[namespace] = names
    return surface


def _add_member_like_refs(text: str, out: set[str], allow_single: bool) -> None:
    stripped = text.strip()
    if allow_single and SINGLE_IDENT_RE.match(stripped):
        out.update(IDENT_RE.findall(stripped))
        return
    out.update(CALL_RE.findall(text))
    for left, right in DOT_RE.findall(text):
        out.add(left)
        out.add(right)
    for word in IDENT_RE.findall(text):
        if "_" in word or CAMEL_OR_PASCAL_RE.match(word):
            out.add(word)


def extract_doc_identifiers(markdown: str) -> set[str]:
    """Match identifiers in headings, fenced code blocks, inline codespans, and table code/member refs."""
    identifiers: set[str] = set()
    fence_char: str | None = None
    fence_len = 0
    in_table_header = False

    for line in markdown.splitlines():
        fence_match = FENCE_RE.match(line)
        if fence_char is not None:
            if (
                fence_match
                and fence_match.group(1)[0] == fence_char
                and len(fence_match.group(1)) >= fence_len
            ):
                fence_char = None
            else:
                identifiers.update(IDENT_RE.findall(line))
            continue

        if fence_match:
            fence_char = fence_match.group(1)[0]
            fence_len = len(fence_match.group(1))
            in_table_header = False
            continue

        heading_match = HEADING_RE.match(line)
        if heading_match:
            identifiers.update(IDENT_RE.findall(heading_match.group(1)))
            in_table_header = False
            continue

        if TABLE_SEP_RE.match(line):
            in_table_header = False
            continue

        table_match = TABLE_ROW_RE.match(line)
        if table_match:
            is_header = not in_table_header
            in_table_header = True
            for cell in table_match.group(1).split("|"):
                for code in CODESPAN_RE.findall(cell):
                    identifiers.update(IDENT_RE.findall(code))
                plain = CODESPAN_RE.sub(" ", cell)
                _add_member_like_refs(plain, identifiers, allow_single=not is_header)
            continue

        in_table_header = False
        for code in CODESPAN_RE.findall(line):
            identifiers.update(IDENT_RE.findall(code))

    return identifiers


def main() -> int:
    root = Path(__file__).resolve().parent.parent
    config_path = root / "sdk-surface.json"
    readme_path = root / "README.md"

    if not config_path.is_file():
        print(f"Missing {config_path}", file=sys.stderr)
        return 2
    if not readme_path.is_file():
        print(f"Missing {readme_path}", file=sys.stderr)
        return 2

    config = json.loads(config_path.read_text(encoding="utf-8"))
    plumbing = set(config.get("plumbing", []))
    raw_overrides = config.get("overrides", {})
    if not isinstance(raw_overrides, dict):
        print("sdk-surface.json 'overrides' must be a JSON object", file=sys.stderr)
        return 2
    surface = extract_surface(root)
    namespaces = {ns for ns in surface if ns}
    all_members = {member for members in surface.values() for member in members}
    all_qualified = {
        f"{ns}.{member}" if ns else member
        for ns, members in surface.items()
        for member in members
    }
    doc_ids = extract_doc_identifiers(readme_path.read_text(encoding="utf-8"))

    problems: list[str] = []

    for entry in sorted(plumbing):
        if entry not in all_members and entry not in all_qualified:
            problems.append(
                f"sdk-surface.json plumbing entry '{entry}' does not exist in extracted GDScript surface"
            )

    for key, target in sorted(raw_overrides.items()):
        if not isinstance(key, str) or not key or not isinstance(target, str) or not target:
            problems.append(
                f"sdk-surface.json overrides entry '{key}' must have a non-empty key and string target"
            )
            continue
        if target not in all_members and target not in all_qualified:
            problems.append(
                f"sdk-surface.json overrides maps '{key}' to '{target}', which does not exist in extracted GDScript surface"
            )

    for namespace, members in surface.items():
        for member in sorted(members):
            qualified = f"{namespace}.{member}" if namespace else member
            if member in plumbing or qualified in plumbing or member in namespaces:
                continue
            if member not in doc_ids:
                problems.append(
                    f"godot: {qualified} is public but not documented in code formatting in README.md"
                )

    if problems:
        print(f"Surface check failed ({len(problems)}):", file=sys.stderr)
        for problem in problems:
            print(f"- {problem}", file=sys.stderr)
        return 1

    total = sum(len(members) for members in surface.values())
    print(f"Surface check passed: {total} Godot public members verified ({len(plumbing)} plumbing).")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
