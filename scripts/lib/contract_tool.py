#!/usr/bin/env python3
"""Verify that plugins are compatible with the AI Bro host contract they pinned.

contracts/ holds a snapshot published by the host repository (`node scripts/contracts.mjs
publish ../AIBro-plugins` in AIBro). Plugins never compile host sources and never compare against
an unreleased host checkout: they build against this snapshot, which is adopted explicitly when a
plugin needs a newer host. Builds fail closed when the snapshot is corrupt or a plugin targets a
host the snapshot does not describe.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
SNAPSHOT_DIR = ROOT / "contracts"
SNAPSHOT_CONTRACT = SNAPSHOT_DIR / "host-contract.json"
SOURCE_SUFFIXES = {".swift", ".go"}
SKIPPED_DIRS = {".build", ".cache", "gen", "Tests", "dist", "node_modules"}
PROTOCOL_PATTERNS = [
    re.compile(r"\bprotocolVersion\s*[=:]\s*(\d+)"),
    re.compile(r'"protocolVersion"\s*:\s*(\d+)'),
]


def sha256(path: Path) -> str:
    return hashlib.sha256(path.read_bytes()).hexdigest()


def semver(value: str) -> tuple[int, int, int] | None:
    match = re.fullmatch(r"v?(\d+)\.(\d+)\.(\d+)", value.strip())
    return tuple(int(part) for part in match.groups()) if match else None  # type: ignore[return-value]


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
    if not SNAPSHOT_CONTRACT.is_file():
        return ["contracts/host-contract.json is missing; publish one from the AIBro host repo (node scripts/contracts.mjs publish ../AIBro-plugins)"]
    contract = json.loads(SNAPSHOT_CONTRACT.read_text(encoding="utf-8"))
    errors: list[str] = []

    for relative, digest in contract.get("documents", {}).items():
        file = SNAPSHOT_DIR / relative
        if not file.is_file() or sha256(file) != digest:
            errors.append(f"contracts/{relative} does not match host-contract.json; republish the snapshot instead of editing it")

    host_version = semver(contract["hostVersion"])
    protocol_version = contract["pluginProtocol"]["version"]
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
            errors.append(
                f"{slug}: minHostVersion {manifest['minHostVersion']} is newer than the pinned host contract "
                f"{contract['hostVersion']}; publish a newer snapshot from a released host"
            )

        runtime_kind = (manifest.get("runtime") or {}).get("kind", "executable")
        if runtime_kind == "webApp":
            caps = set(contract.get("pluginProtocol", {}).get("hostCapabilities") or [])
            for req in ("manifest.webApp", "ui.webView"):
                if req not in caps:
                    errors.append(f"{slug}: requires host capability '{req}' missing from pinned contract")
            web_app = manifest.get("webApp")
            if not isinstance(web_app, dict) or not str(web_app.get("url", "")).startswith("https://"):
                errors.append(f"{slug}: webApp runtime requires a valid HTTPS manifest.webApp.url")
            origins = web_app.get("allowedOrigins") if isinstance(web_app, dict) else None
            if not isinstance(origins, list) or not origins or not all(isinstance(o, str) and o.startswith("https://") for o in origins):
                errors.append(f"{slug}: webApp runtime requires non-empty HTTPS manifest.webApp.allowedOrigins")
            perms = {p.get("kind") for p in (manifest.get("permissions") or []) if isinstance(p, dict)}
            if "ui.webView" not in perms:
                errors.append(f"{slug}: webApp runtime must declare 'ui.webView' permission")
            continue

        versions = declared_protocol_versions(directory / "Sources" if (directory / "Sources").is_dir() else directory)
        if not versions:
            errors.append(f"{slug}: no plugin.handshake protocolVersion literal found")
        elif versions != {protocol_version}:
            errors.append(f"{slug}: declares protocolVersion {sorted(versions)}, pinned host speaks v{protocol_version}")
    return errors


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest="command", required=True)
    p_check = sub.add_parser("check", help="verify plugins against the pinned host contract")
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
        f"contract: {', '.join(slugs)} compatible with pinned host {contract['hostVersion']} "
        f"(plugin protocol v{contract['pluginProtocol']['version']})"
    )
    return 0


if __name__ == "__main__":
    sys.exit(main())
