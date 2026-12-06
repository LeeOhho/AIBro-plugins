#!/usr/bin/env python3
"""Verify that plugins build against the latest AI Bro host contract.

The host workspace (AIBro/Contracts) owns the contract; this repository keeps a
byte-identical snapshot in contracts/. Builds fail closed when the snapshot is
missing, stale, or when a plugin targets a protocol the host does not speak.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
SNAPSHOT_DIR = ROOT / "contracts"
SNAPSHOT_CONTRACT = SNAPSHOT_DIR / "host-contract.json"
SOURCE_SUFFIXES = {".swift", ".go"}
SKIPPED_DIRS = {".build", "gen", "Tests", "dist", "node_modules"}
PROTOCOL_PATTERNS = [
    re.compile(r"\bprotocolVersion\s*[=:]\s*(\d+)"),
    re.compile(r'"protocolVersion"\s*:\s*(\d+)'),
]


def sha256(path: Path) -> str:
    return hashlib.sha256(path.read_bytes()).hexdigest()


def semver(value: str) -> tuple[int, int, int] | None:
    match = re.fullmatch(r"v?(\d+)\.(\d+)\.(\d+)", value.strip())
    return tuple(int(part) for part in match.groups()) if match else None  # type: ignore[return-value]


def host_contracts_dir() -> Path:
    explicit = os.environ.get("AIBRO_HOST_CONTRACTS_DIR")
    return Path(explicit).resolve() if explicit else (ROOT.parent / "Contracts")


def plugin_dir(slug: str) -> Path:
    return ROOT / "plugins" / slug


def declared_protocol_versions(directory: Path) -> set[int]:
    versions: set[int] = set()
    for path in directory.rglob("*"):
        if path.suffix not in SOURCE_SUFFIXES or path.name.endswith("_test.go"):
            continue
        if any(part in SKIPPED_DIRS for part in path.relative_to(directory).parts):
            continue
        text = path.read_text(encoding="utf-8", errors="replace")
        for pattern in PROTOCOL_PATTERNS:
            versions.update(int(match) for match in pattern.findall(text))
    return versions


def check(slugs: list[str]) -> list[str]:
    errors: list[str] = []
    if not SNAPSHOT_CONTRACT.is_file():
        return ["contracts/host-contract.json is missing; run scripts/workspace.sh contracts sync in the AIBro workspace"]
    contract = json.loads(SNAPSHOT_CONTRACT.read_text(encoding="utf-8"))

    host_dir = host_contracts_dir()
    host_contract = host_dir / "host-contract.json"
    if host_contract.is_file():
        snapshot_files = ["host-contract.json", *contract.get("documents", {}).keys()]
        for relative in snapshot_files:
            host_file, snapshot_file = host_dir / relative, SNAPSHOT_DIR / relative
            if not snapshot_file.is_file() or host_file.read_bytes() != snapshot_file.read_bytes():
                errors.append(f"contracts/{relative} is older than the host workspace; run scripts/workspace.sh contracts sync")
    elif os.environ.get("AIBRO_ALLOW_SNAPSHOT_CONTRACT") != "1":
        errors.append(
            f"host contract not found at {host_contract}; build inside the AIBro workspace (Plugins/ submodule) "
            "so plugins compile against the latest host, or set AIBRO_ALLOW_SNAPSHOT_CONTRACT=1 to use the vendored snapshot"
        )

    for relative, digest in contract.get("documents", {}).items():
        file = SNAPSHOT_DIR / relative
        if not file.is_file() or sha256(file) != digest:
            errors.append(f"contracts/{relative} does not match host-contract.json")

    host_version = semver(contract["hostVersion"])
    protocol_version = contract["pluginProtocol"]["version"]
    pinned = [*contract.get("sharedSources", []), *contract.get("generatedSources", [])]
    for slug in slugs:
        directory = plugin_dir(slug)
        manifest_path = directory / "manifest.json"
        if not manifest_path.is_file():
            errors.append(f"{slug}: plugins/{slug}/manifest.json is missing")
            continue
        manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
        minimum = semver(str(manifest.get("minHostVersion", "")))
        # Pre-1.0 date-based minHostVersion values are satisfied by every SemVer host, matching the host check.
        if minimum and host_version and minimum > host_version:
            errors.append(f"{slug}: minHostVersion {manifest['minHostVersion']} is newer than host {contract['hostVersion']}")

        versions = declared_protocol_versions(directory / "Sources" if (directory / "Sources").is_dir() else directory)
        if not versions:
            errors.append(f"{slug}: no plugin.handshake protocolVersion literal found")
        elif versions != {protocol_version}:
            errors.append(f"{slug}: declares protocolVersion {sorted(versions)}, host speaks v{protocol_version}")

        for entry in (item for item in pinned if item["plugin"] == slug):
            file = ROOT / entry["path"]
            if not file.is_file() or sha256(file) != entry["sha256"]:
                errors.append(f"{slug}: {entry['path']} diverges from the host contract; run scripts/workspace.sh contracts sync")
    return errors


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest="command", required=True)
    p_check = sub.add_parser("check", help="verify plugins against the host contract")
    p_check.add_argument("slugs", nargs="*", help="plugin slugs under plugins/ (default: all)")
    args = parser.parse_args()

    slugs = args.slugs or sorted(p.name for p in (ROOT / "plugins").iterdir() if (p / "manifest.json").is_file())
    errors = check(slugs)
    if errors:
        for line in errors:
            print(f"contract: {line}", file=sys.stderr)
        return 1
    contract = json.loads(SNAPSHOT_CONTRACT.read_text(encoding="utf-8"))
    print(
        f"contract: {', '.join(slugs)} target host {contract['hostVersion']} "
        f"(plugin protocol v{contract['pluginProtocol']['version']}, gateway v{contract['gatewayProtocol']['version']})"
    )
    return 0


if __name__ == "__main__":
    sys.exit(main())
