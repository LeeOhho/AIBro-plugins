#!/usr/bin/env python3
"""Validate theme packages in themes/ and community/themes/ and emit themes-registry.json & community-themes-registry.json.

Enforces Contracts/theme-spec.md (schemaVersion 1):
- Strict ID regex, SemVer, minHostVersion <= pinned contracts/host-contract.json hostVersion
- Pure #RRGGBB hex colors, safe relative texture paths (<= 2 MiB, no symlinks/traversal)
- WCAG 2.1 contrast check (text/canvas >= 4.5, text/surface >= 4.5, onPrimary/accent >= 3.0)
- Deterministic SHA-256 & byte size for direct raw JSON or packaged .tar.gz downloads
"""
from __future__ import annotations

import hashlib
import json
import math
import os
import re
import sys
from datetime import datetime, timezone
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
CONTRACT_PATH = ROOT / "contracts" / "host-contract.json"
REPO_RAW_BASE = "https://raw.githubusercontent.com/LeeOhho/AIBro-plugins/main"

ID_RE = re.compile(r"^[a-z0-9]+([.-][a-z0-9]+)+$")
SEMVER_RE = re.compile(r"^(\d+)\.(\d+)\.(\d+)$")
HEX_RE = re.compile(r"^#[0-9A-Fa-f]{6}$")
BUILT_IN_IDS = {
    "com.aibro.theme.warm-light",
    "com.aibro.theme.warm-dark",
    "com.aibro.theme.pure-light",
}
ALLOWED_MATERIALS = {"matte", "vibrancyGlass", "grain", "texture"}
ALLOWED_TEXTURE_EXTS = {".png", ".jpg", ".jpeg", ".webp"}
MAX_MANIFEST_BYTES = 64 * 1024
MAX_TEXTURE_BYTES = 2 * 1024 * 1024


def parse_semver(v: str) -> tuple[int, int, int]:
    m = SEMVER_RE.match(v.strip())
    if not m:
        raise ValueError(f"invalid semver: {v}")
    return (int(m.group(1)), int(m.group(2)), int(m.group(3)))


def luminance(hex_str: str) -> float:
    raw = int(hex_str.lstrip("#"), 16)
    def lin(c: int) -> float:
        s = c / 255.0
        return s / 12.92 if s <= 0.03928 else ((s + 0.055) / 1.055) ** 2.4
    return 0.2126 * lin((raw >> 16) & 0xFF) + 0.7152 * lin((raw >> 8) & 0xFF) + 0.0722 * lin(raw & 0xFF)


def contrast_ratio(a: str, b: str) -> float:
    l1, l2 = luminance(a), luminance(b)
    hi, lo = max(l1, l2), min(l1, l2)
    return (hi + 0.05) / (lo + 0.05)


def suggested_on_primary(accent: str) -> str:
    return "#FFFFFF" if contrast_ratio(accent, "#FFFFFF") >= contrast_ratio(accent, "#141210") else "#141210"


def validate_hex(value: object, field: str) -> str:
    if not isinstance(value, str) or not HEX_RE.match(value):
        raise ValueError(f"invalid hex color for {field}: {value!r}")
    return value.upper()


def validate_theme_dir(theme_dir: Path, pinned_host_version: tuple[int, int, int], rel_prefix: str) -> dict:
    manifest_path = theme_dir / "theme.json"
    if not manifest_path.is_file() or manifest_path.is_symlink():
        raise ValueError(f"{theme_dir}: missing regular theme.json")
    raw_bytes = manifest_path.read_bytes()
    if len(raw_bytes) > MAX_MANIFEST_BYTES:
        raise ValueError(f"{manifest_path}: exceeds 64 KiB limit ({len(raw_bytes)} bytes)")
    data = json.loads(raw_bytes.decode("utf-8"))

    if data.get("schemaVersion") != 1:
        raise ValueError(f"{manifest_path}: schemaVersion must be 1")
    theme_id = data.get("id", "")
    if not isinstance(theme_id, str) or not ID_RE.match(theme_id) or len(theme_id) > 96:
        raise ValueError(f"{manifest_path}: invalid id {theme_id!r}")
    if theme_id in BUILT_IN_IDS:
        raise ValueError(f"{manifest_path}: built-in host baseline id {theme_id} cannot be published in market")
    name = data.get("name", "")
    if not isinstance(name, str) or not name.strip() or len(name) > 48:
        raise ValueError(f"{manifest_path}: invalid name")
    version = data.get("version", "")
    parse_semver(version)
    min_host = data.get("minHostVersion", "2.2.0")
    if parse_semver(min_host) > pinned_host_version:
        raise ValueError(f"{manifest_path}: minHostVersion {min_host} exceeds pinned host contract")
    polarity = data.get("polarity")
    if polarity not in ("light", "dark"):
        raise ValueError(f"{manifest_path}: polarity must be 'light' or 'dark'")

    colors = data.get("colors") or {}
    canvas = validate_hex(colors.get("canvas"), "colors.canvas")
    sidebar = validate_hex(colors.get("sidebar"), "colors.sidebar")
    surface = validate_hex(colors.get("surface"), "colors.surface")
    _ = validate_hex(colors.get("well"), "colors.well")
    text = validate_hex(colors.get("text"), "colors.text")
    _ = validate_hex(colors.get("secondaryText"), "colors.secondaryText")
    accent = validate_hex(colors.get("accent"), "colors.accent")
    border = validate_hex(colors.get("border"), "colors.border")
    overrides = colors.get("overrides") or {}
    on_primary = validate_hex(overrides["onPrimary"], "overrides.onPrimary") if overrides.get("onPrimary") else suggested_on_primary(accent)

    rc = contrast_ratio(text, canvas)
    rs = contrast_ratio(text, surface)
    ra = contrast_ratio(on_primary, accent)
    if rc < 4.5:
        raise ValueError(f"{theme_id}: text/canvas contrast {rc:.2f}:1 < 4.5:1 (WCAG AA)")
    if rs < 4.5:
        raise ValueError(f"{theme_id}: text/surface contrast {rs:.2f}:1 < 4.5:1 (WCAG AA)")
    if ra < 3.0:
        raise ValueError(f"{theme_id}: onPrimary/accent contrast {ra:.2f}:1 < 3.0:1")

    material = data.get("material") or {}
    primary_material = "matte"
    for key in ("window", "sidebar", "popover"):
        kind = material.get(key, "matte")
        if kind not in ALLOWED_MATERIALS:
            raise ValueError(f"{theme_id}: invalid material.{key} = {kind!r}")
        if kind == "texture":
            primary_material = "texture"
        elif kind == "vibrancyGlass" and primary_material != "texture":
            primary_material = "vibrancyGlass"
        elif kind == "grain" and primary_material == "matte":
            primary_material = "grain"

    tex = material.get("texture")
    if tex is not None:
        tex_rel = tex.get("path", "")
        if not isinstance(tex_rel, str) or tex_rel.startswith("/") or ".." in Path(tex_rel).parts:
            raise ValueError(f"{theme_id}: unsafe texture path {tex_rel!r}")
        tex_file = theme_dir / tex_rel
        if not tex_file.is_file() or tex_file.is_symlink():
            raise ValueError(f"{theme_id}: missing regular texture file {tex_rel}")
        if tex_file.suffix.lower() not in ALLOWED_TEXTURE_EXTS:
            raise ValueError(f"{theme_id}: unsupported texture format {tex_file.suffix}")
        if tex_file.stat().st_size > MAX_TEXTURE_BYTES:
            raise ValueError(f"{theme_id}: texture exceeds 2 MiB")

    sha256 = hashlib.sha256(raw_bytes).hexdigest()
    return {
        "id": theme_id,
        "name": name,
        "nameEn": data.get("nameEn"),
        "version": version,
        "author": data.get("author"),
        "summary": data.get("summary", ""),
        "summaryEn": data.get("summaryEn"),
        "minHostVersion": min_host,
        "polarity": polarity,
        "material": primary_material,
        "previewColors": {
            "canvas": canvas,
            "sidebar": sidebar,
            "surface": surface,
            "accent": accent,
            "border": border,
        },
        "downloadURL": f"{REPO_RAW_BASE}/{rel_prefix}/{theme_dir.name}/theme.json",
        "sha256": sha256,
        "sizeBytes": len(raw_bytes),
    }


def collect_registry(base_dir: Path, pinned_host_version: tuple[int, int, int], rel_prefix: str) -> list[dict]:
    if not base_dir.is_dir():
        return []
    entries = []
    seen_ids = set()
    for child in sorted(base_dir.iterdir()):
        if not child.is_dir() or child.name.startswith("."):
            continue
        entry = validate_theme_dir(child, pinned_host_version, rel_prefix)
        if entry["id"] in seen_ids:
            raise ValueError(f"duplicate theme id: {entry['id']}")
        seen_ids.add(entry["id"])
        entries.append(entry)
    return entries


def main() -> int:
    check_only = "--check" in sys.argv[1:]
    contract = json.loads(CONTRACT_PATH.read_text(encoding="utf-8"))
    pinned_host_version = parse_semver(contract["hostVersion"])

    official = collect_registry(ROOT / "themes", pinned_host_version, "themes")
    community = collect_registry(ROOT / "community" / "themes", pinned_host_version, "community/themes")

    now = datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    for filename, entries in [
        ("themes-registry.json", official),
        ("community-themes-registry.json", community),
    ]:
        target = ROOT / filename
        if check_only:
            if not target.is_file():
                raise SystemExit(f"themes: missing {filename}; run scripts/build-themes-registry.py")
            existing = json.loads(target.read_text(encoding="utf-8"))
            if existing.get("themes") != entries:
                raise SystemExit(f"themes: {filename} is stale against theme manifests; run scripts/build-themes-registry.py")
        else:
            existing_updated = None
            if target.is_file():
                try:
                    prev = json.loads(target.read_text(encoding="utf-8"))
                    if prev.get("themes") == entries:
                        existing_updated = prev.get("updatedAt")
                except Exception:
                    pass
            payload = {
                "schemaVersion": 1,
                "updatedAt": existing_updated or now,
                "themes": entries,
            }
            target.write_text(json.dumps(payload, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")

    print(f"themes: {'verified' if check_only else 'built'} {len(official)} official, {len(community)} community themes (host <= {contract['hostVersion']})")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
