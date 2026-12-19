"""Finish a fresh, offline document set produced by --all. Never open real plugin data."""
from __future__ import annotations

import argparse
import hashlib
import json
from pathlib import Path
import re
import sys

from plugin_quality import ROOT, check_inputs, read_json


# The native renderer has scenarios attached to these names, in this order.
SCENARIOS = {
    "local-usage": "usage", "ai-subscriptions": "quota", "mac-monitor": "env",
    "ai-tasks": "tasks", "attendance": "work", "market-trends": "market",
    "google-translate": "trans", "custom-triggers": "trigger",
}


def prepare(folder: Path) -> None:
    if not folder.is_absolute() or folder.is_symlink():
        raise ValueError("AIBRO_REVIEW_DIR must be an absolute, empty test directory")
    folder.mkdir(mode=0o700, parents=True, exist_ok=True)
    if any(folder.iterdir()):
        raise ValueError("use a fresh AIBRO_REVIEW_DIR for --all, existing files were left untouched")


def finish(root: Path, folder: Path, expected: str, slugs: list[str]) -> None:
    if set(SCENARIOS) != set(slugs):
        raise ValueError("update the native rendering scenarios for the current plugin set")
    manifests = [read_json(root / "plugins" / slug / "manifest.json") for slug in SCENARIOS]
    files = {}
    for item in folder.glob("*.json"):
        if item.is_symlink() or not item.is_file():
            raise ValueError("invalid fixture path")
        if item.stem.split("-")[0] in SCENARIOS.values():
            files[item.name] = item.read_bytes()
    for manifest, (slug, key) in zip(manifests, SCENARIOS.items()):
        if manifest["id"] != "com.aibro.plugin." + slug:
            raise ValueError(f"{slug}: wrong plugin for scenario")
        if manifest["runtime"].get("kind") == "webApp":
            continue
        for variant in ("", "-mini", "-en", "-mini-en"):
            name = key + variant + ".json"
            if name not in files or not json.loads(files[name]).get("blocks"):
                raise ValueError(f"missing native review document: {name}")

    files["manifests.json"] = json.dumps(manifests, ensure_ascii=False).encode()
    files["themeCatalog.json"] = (root / "themes-registry.json").read_bytes()
    for entry in json.loads(files["themeCatalog.json"])["themes"]:
        slug = entry["id"].split(".")[-1]
        digest = entry["sha256"]
        if not re.fullmatch(r"[a-z0-9-]+", slug):
            raise ValueError("invalid theme id")
        for theme in (root / "themes" / slug).glob("*.json"):
            if not theme.is_file() or theme.is_symlink():
                continue
            data = theme.read_bytes()
            if hashlib.sha256(data).hexdigest() == digest and len(data) == entry["sizeBytes"]:
                files["themes/" + digest + ".json"] = data
                break
        else:
            raise ValueError(f"{slug}: missing verified theme fixture")

    check_inputs(root, slugs, expected)
    (folder / "themes").mkdir(mode=0o700)
    for name, data in files.items():
        if name in {"manifests.json", "themeCatalog.json"} or name.startswith("themes/"):
            with (folder / name).open("xb") as output:
                output.write(data)
    receipt = {"inputs": expected, "files": {k: hashlib.sha256(v).hexdigest() for k, v in files.items()}}
    with (folder / "review.json").open("x", encoding="utf-8") as output:
        json.dump(receipt, output, sort_keys=True)
    print(f"review: {len(manifests)} manifests, {len(files)} checked files, inputs {expected}")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("folder", type=Path)
    parser.add_argument("slugs", nargs="*")
    parser.add_argument("--expected")
    args = parser.parse_args()
    try:
        if args.expected:
            finish(ROOT, args.folder, args.expected, args.slugs)
        else:
            prepare(args.folder)
    except (ValueError, OSError, KeyError) as exc:
        sys.exit(f"review: {exc}")
