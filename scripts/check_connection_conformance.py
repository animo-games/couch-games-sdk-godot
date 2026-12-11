#!/usr/bin/env python3
"""Check connection-conformance.json against the pinned connection contract manifest.

The manifest (connection/manifest.json in couch-netcode-fixtures) is the
machine-readable side of the SDK connection contract. It is read from the
pinned offline snapshot, tests/steam/corpus.zip, after checking the archive
against tests/steam/dependency-lock.json. Fails when:

- the table's contractVersion differs from the pinned manifest's;
- a manifest rule is missing from the table, or the table lists an unknown one;
- a rule's status is unknown, a partial / not-built rule has no "today" note,
  or a not-applicable rule has no "why" or is a rule every SDK must meet;
- a built or partial rule leaves out one of the manifest's cases for it, or
  names a case its gate file doesn't print;
- a constant or a word differs from the manifest, or a manifest constant is
  neither mapped nor listed in "unmapped".

Usage: python3 scripts/check_connection_conformance.py [--manifest PATH]
"""

from __future__ import annotations

import argparse
import hashlib
import json
import re
import sys
import zipfile
from pathlib import Path

SDK = Path(__file__).resolve().parent.parent
TABLE = SDK / "connection-conformance.json"
LOCK = SDK / "tests/steam/dependency-lock.json"
MANIFEST_ENTRY = "connection/manifest.json"
STATUSES = ("built", "partial", "not-built", "not-applicable")
OPTIONAL_SCOPES = ("host-authoritative", "webrtc", "rollback")
LABEL = re.compile(r"^[A-Z]+[0-9]*$")


def load_manifest(path: Path | None) -> dict:
    if path is not None:
        return json.loads(path.read_text(encoding="utf-8"))
    pin = json.loads(LOCK.read_text(encoding="utf-8"))["fixtures"]
    snapshot = SDK / pin["snapshot"]
    if hashlib.sha256(snapshot.read_bytes()).hexdigest() != pin["sha256"]:
        raise SystemExit(f"{snapshot.relative_to(SDK)} does not match its pin in {LOCK.relative_to(SDK)}")
    with zipfile.ZipFile(snapshot) as archive:
        try:
            return json.loads(archive.read(MANIFEST_ENTRY).decode("utf-8"))
        except KeyError:
            raise SystemExit(f"The pinned corpus has no {MANIFEST_ENTRY}: refresh it with tests/steam/snapshot_fixtures.py")


def lookup(tree: dict, dotted: str):
    node = tree
    for part in dotted.split("."):
        node = node[part]
    return node


def leaf_keys(tree: dict, prefix: str = "") -> list[str]:
    """Dotted keys of the manifest's constants. Lists and scalars are leaves; words are checked apart."""
    keys = []
    for key, value in tree.items():
        dotted = f"{prefix}{key}"
        if dotted == "words":
            continue
        if isinstance(value, dict):
            keys += leaf_keys(value, dotted + ".")
        else:
            keys.append(dotted)
    return keys


def gd_literal(text: str, source: str):
    """A GDScript constant's value: an int, a string, or an array of strings or same-file constant names."""
    text = text.strip()
    if re.fullmatch(r"-?[0-9_]+", text):
        return int(text.replace("_", ""))
    if re.fullmatch(r'"[^"]*"', text):
        return text[1:-1]
    if text.startswith("[") and text.endswith("]"):
        items = [item.strip() for item in text[1:-1].split(",") if item.strip()]
        return [gd_literal(item, source) if item.startswith('"') else gd_const(source, item) for item in items]
    raise ValueError(f"can't read GDScript value {text!r}")


def gd_const(source: str, name: str):
    match = re.search(rf"^const {re.escape(name)}\s*(?::[^=]*)?:?=\s*(.+?)\s*(?:#.*)?$", source, re.MULTILINE)
    if not match:
        raise ValueError(f"no const {name}")
    return gd_literal(match.group(1), source)


def read_constant(spec: dict):
    source = (SDK / spec["file"]).read_text(encoding="utf-8")
    if "const" in spec:
        return gd_const(source, spec["const"])
    if "consts" in spec:
        return [gd_const(source, name) for name in spec["consts"]]
    matches = re.findall(spec["pattern"], code_only(source))
    if len(matches) != 1:
        raise ValueError(f"pattern {spec['pattern']!r} matches {len(matches)} times, not once")
    return gd_literal(matches[0], source)


def code_only(source: str) -> str:
    """The source without its comments, so a word or value in a comment doesn't count."""
    return "\n".join(strip_comment(line) for line in source.splitlines())


def strip_comment(line: str) -> str:
    quote = ""
    for index, char in enumerate(line):
        if quote:
            if char == "\\":
                continue
            if char == quote and line[index - 1] != "\\":
                quote = ""
        elif char in "\"'":
            quote = char
        elif char == "#":
            return line[:index]
    return line


def case_printed(gate_source: str, label: str) -> bool:
    """Whether a gate checks the case: a _check(...) message starting "C1 ", "M8: " or "S1[%d] ".

    A label ending in a digit matches that case only (C1 never matches C10). A
    group label ("M", "A") matches any numbered case of the group, never prose
    such as "A guest".
    """
    tail = r"(?![0-9])" if label[-1].isdigit() else r"[0-9]+"
    pattern = re.compile(rf'_check\(.*?"{re.escape(label)}{tail}[ :\[]')
    return any(pattern.search(line) for line in gate_source.splitlines())


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--manifest", type=Path, help="read this manifest instead of the pinned snapshot's")
    args = parser.parse_args()
    manifest = load_manifest(args.manifest)
    table = json.loads(TABLE.read_text(encoding="utf-8"))
    problems: list[str] = []

    if table.get("contractVersion") != manifest["contractVersion"]:
        problems.append(f"contractVersion is {table.get('contractVersion')}, the pinned manifest is {manifest['contractVersion']}")

    # Rules.
    gates = table.get("gates", {})
    gate_sources: dict[str, str] = {}
    rules = table.get("rules", {})
    manifest_rules = {rule["id"]: rule for rule in manifest["rules"]}
    for rule_id in manifest_rules.keys() - rules.keys():
        problems.append(f"rule {rule_id} is in the manifest but not in the table")
    for rule_id in rules.keys() - manifest_rules.keys():
        problems.append(f"rule {rule_id} is in the table but not in the manifest")
    for rule_id, entry in rules.items():
        if rule_id not in manifest_rules:
            continue
        status = entry.get("status")
        if status not in STATUSES:
            problems.append(f"rule {rule_id}: status {status!r} is not one of {', '.join(STATUSES)}")
            continue
        if status in ("partial", "not-built") and not entry.get("today"):
            problems.append(f"rule {rule_id} is {status} and needs a 'today' note")
        if status == "not-applicable":
            if manifest_rules[rule_id]["scope"] not in OPTIONAL_SCOPES:
                problems.append(f"rule {rule_id} has scope {manifest_rules[rule_id]['scope']}, which every SDK must meet")
            if not entry.get("why"):
                problems.append(f"rule {rule_id} is not-applicable and needs a 'why'")
        if status in ("not-built", "not-applicable"):
            continue
        tests = entry.get("tests", [])
        if table.get("role") == "reference":
            for case in manifest_rules[rule_id]["cases"]:
                if case not in tests:
                    problems.append(f"rule {rule_id}: the manifest's case {case} is not listed")
        for case in tests:
            gate, _, label = case.partition(".")
            if not LABEL.match(label):
                problems.append(f"rule {rule_id}: {case!r} is not a gate and a case label like G20.C1 or G13.M")
                continue
            if gate not in gates:
                problems.append(f"rule {rule_id}: no gate file for {gate}")
                continue
            if gate not in gate_sources:
                gate_sources[gate] = (SDK / gates[gate]).read_text(encoding="utf-8")
            if not case_printed(gate_sources[gate], label):
                problems.append(f"rule {rule_id}: {gates[gate]} prints no case {label}")

    # Constants.
    mapped = table.get("constants", {})
    unmapped = table.get("unmapped", {})
    for key in leaf_keys(manifest["constants"]):
        if key in unmapped:
            continue
        if key not in mapped:
            problems.append(f"constant {key} is neither mapped nor listed in 'unmapped'")
            continue
        try:
            value = read_constant(mapped[key])
        except (OSError, ValueError) as error:
            problems.append(f"constant {key}: {error}")
            continue
        if value != lookup(manifest["constants"], key):
            problems.append(f"constant {key} is {value!r} in {mapped[key]['file']}, the manifest says {lookup(manifest['constants'], key)!r}")
    for key in mapped.keys() - set(leaf_keys(manifest["constants"])):
        problems.append(f"constant {key} is mapped but not in the manifest")
    for key in unmapped.keys() - set(leaf_keys(manifest["constants"])):
        problems.append(f"constant {key} is listed as unmapped but not in the manifest")
    for key in unmapped.keys() & mapped.keys():
        problems.append(f"constant {key} is both mapped and unmapped")

    # Words.
    words = table.get("words", {})
    source = code_only((SDK / words["file"]).read_text(encoding="utf-8")) if words.get("file") else ""
    literals = words.get("literals", {})
    for key, word in manifest["constants"]["words"].items():
        literal = literals.get(key)
        if literal is None:
            problems.append(f"word {key} is not mapped")
            continue
        if literal.replace(words.get("placeholder", "%s"), "{name}") != word:
            problems.append(f"word {key} is {literal!r}, the manifest says {word!r}")
        if f'"{literal}"' not in source:
            problems.append(f"word {key}: {literal!r} does not appear in {words['file']}")

    claimed = sum(1 for entry in rules.values() if entry.get("status") == "built")
    if problems:
        print(f"Connection conformance: {len(problems)} problem(s) against contract version {manifest['contractVersion']}:")
        for problem in problems:
            print(f"  - {problem}")
        return 1
    print(f"Connection conformance OK: contract version {manifest['contractVersion']}, "
          f"{claimed} of {len(manifest_rules)} rules built, {len(rules) - claimed} with a 'today' note or not built.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
