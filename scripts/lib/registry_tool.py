#!/usr/bin/env python3
"""Shared validation, packaging metadata, atomic merge, and live verification tool for AIBro-plugins."""

from __future__ import annotations

import argparse
import copy
import datetime
import hashlib
import ipaddress
import json
import os
import re
import shutil
import stat
import subprocess
import sys
import tarfile
import tempfile
import time
import urllib.parse
from pathlib import Path
from typing import Any

MAX_ARCHIVE_BYTES = 128 * 1024 * 1024  # 128 MiB, matching PluginInstaller.maximumArchiveBytes
REPOSITORY_ROOT = Path(__file__).resolve().parents[2]


def _discover_slug_ids() -> dict[str, str]:
    ids: dict[str, str] = {}
    for manifest in sorted([*REPOSITORY_ROOT.glob("plugins/*/manifest.json"), *REPOSITORY_ROOT.glob("_archive/*/manifest.json")]):
        try:
            plugin_id = json.loads(manifest.read_text(encoding="utf-8")).get("id")
        except (OSError, ValueError):
            continue
        if isinstance(plugin_id, str):
            ids.setdefault(manifest.parent.name, plugin_id)
    return ids


SLUG_TO_ID = _discover_slug_ids()

RE_IDENTIFIER = re.compile(r"^[a-z0-9][a-z0-9._-]{2,63}$")
RE_VERSION = re.compile(r"^[A-Za-z0-9.+-]{1,32}$")
RE_SHA256 = re.compile(r"^[0-9a-f]{64}$")


class ValidationError(Exception):
    pass


def contains_control(value: str) -> bool:
    return any(ord(ch) < 0x20 or ord(ch) == 0x7F for ch in value)


def is_valid_identifier(value: Any) -> bool:
    return isinstance(value, str) and bool(RE_IDENTIFIER.match(value))


def is_valid_version(value: Any) -> bool:
    return isinstance(value, str) and bool(RE_VERSION.match(value)) and ".." not in value


def is_valid_sha256(value: Any) -> bool:
    return isinstance(value, str) and bool(RE_SHA256.match(value))


def is_valid_relative_path(value: Any) -> bool:
    if not isinstance(value, str) or not value or len(value.encode("utf-8")) > 512:
        return False
    if value.startswith("/") or value.endswith("/") or "\\" in value or contains_control(value):
        return False
    segments = value.split("/")
    return bool(segments) and all(seg and seg not in (".", "..") for seg in segments)


def web_origin(value: str, *, origin_only: bool = False) -> tuple[str, int]:
    """Check literal destinations offline. The host still enforces navigation at runtime."""
    if (not isinstance(value, str) or not value.startswith("https://")
            or "\\" in value or any(c.isspace() for c in value) or contains_control(value)):
        raise ValidationError("webApp requires an HTTPS destination")
    try:
        url = urllib.parse.urlsplit(value)
        host, port = url.hostname or "", url.port
    except ValueError as exc:
        raise ValidationError("webApp destination has an invalid host or port") from exc
    if (not host or url.username is not None or port == 0 or url.netloc.endswith(":")
            or (origin_only and value != "https://" + url.netloc)):
        raise ValidationError("webApp requires a bare HTTPS origin without credentials")
    try:
        address = ipaddress.ip_address(host)
    except ValueError:
        if ("." not in host or host.endswith((".localhost", ".local", ".internal", ".home.arpa", ".lan")) or not host[-1].isalpha()
                or not all(re.fullmatch(r"[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?", part)
                           for part in host.split("."))):
            raise ValidationError("webApp requires a public host")
    else:
        if not address.is_global or address.is_multicast or "%" in host:
            raise ValidationError("webApp cannot navigate to a local or private address")
    return host, port or 443


def validate_web_destinations(web: dict[str, Any]) -> None:
    origins = web.get("allowedOrigins")
    if not isinstance(origins, list) or not 1 <= len(origins) <= 16:
        raise ValidationError("webApp.allowedOrigins must contain 1..16 HTTPS origins")
    allowed = {web_origin(value, origin_only=True) for value in origins}
    if any(len(value.encode("utf-8")) > 512 for value in origins):
        raise ValidationError("webApp origin exceeds 512 bytes")
    for field, lower, upper in (("popoverWidth", 360, 760), ("popoverHeight", 280, 820)):
        n = web.get(field)
        if n is not None and (type(n) is not int or not lower <= n <= upper):
            raise ValidationError(f"webApp.{field} must be an integer in {lower}..{upper}")
    css = web.get("injectCSS")
    if css is not None and (not isinstance(css, str) or "\0" in css or len(css.encode("utf-8")) > 32 * 1024):
        raise ValidationError("webApp.injectCSS must be at most 32 KiB and NUL-free")
    examples = web.get("examples")
    if examples is not None:
        if (not isinstance(examples, list) or not 1 <= len(examples) <= 12
                or not web.get("textQueryTemplate") or not web.get("textQueryTemplateEn")):
            raise ValidationError("webApp.examples requires 1..12 examples and both templates")
        for pair in examples:
            for field in ("zh", "en"):
                phrase = pair.get(field) if isinstance(pair, dict) else None
                if (not isinstance(phrase, str) or not phrase.strip() or contains_control(phrase)
                        or len(phrase) > 200 or len(phrase.encode("utf-8")) > 800):
                    raise ValidationError("webApp.examples requires short single-line bilingual phrases")
    for key in ("url", "urlEn", "textQueryTemplate", "textQueryTemplateEn"):
        if key != "url" and key not in web:
            continue
        value = web.get(key)
        if web_origin(value) not in allowed or len(value.encode("utf-8")) > 2048:
            raise ValidationError(f"webApp.{key} is outside allowedOrigins")
        count = 1 if key.startswith("textQueryTemplate") else 0
        if value.count("{{text}}") != count or "{{text}}" in urllib.parse.urlsplit(value).netloc:
            raise ValidationError(f"webApp.{key} has an invalid text placeholder")


def validate_manifest(manifest: dict[str, Any]) -> None:
    if manifest.get("schemaVersion") != 1:
        raise ValidationError(f"Unsupported manifest schemaVersion: {manifest.get('schemaVersion')!r}")
    plugin_id = manifest.get("id")
    if not is_valid_identifier(plugin_id):
        raise ValidationError(f"Invalid manifest id: {plugin_id!r}")
    name = manifest.get("name")
    if not isinstance(name, str) or not name.strip() or len(name.strip().encode("utf-8")) > 120 or contains_control(name):
        raise ValidationError(f"Invalid manifest name: {name!r}")
    version = manifest.get("version")
    if not is_valid_version(version):
        raise ValidationError(f"Invalid manifest version: {version!r}")
    min_host = manifest.get("minHostVersion")
    if not is_valid_version(min_host):
        raise ValidationError(f"Invalid manifest minHostVersion: {min_host!r}")
    summary = manifest.get("summary")
    if not isinstance(summary, str) or not summary.strip() or contains_control(summary):
        raise ValidationError("Invalid or empty manifest summary")
    icon = manifest.get("icon")
    if icon is not None:
        if not isinstance(icon, str) or len(icon.strip().encode("utf-8")) > 80 or contains_control(icon):
            raise ValidationError(f"Invalid manifest icon: {icon!r}")
    replaces = manifest.get("replaces") or []
    if not isinstance(replaces, list) or len(replaces) > 16:
        raise ValidationError("Invalid manifest replaces list")
    for rep in replaces:
        if not is_valid_identifier(rep) or rep == plugin_id:
            raise ValidationError(f"Invalid manifest replaces entry: {rep!r}")
    runtime = manifest.get("runtime")
    if not isinstance(runtime, dict):
        raise ValidationError(f"Invalid manifest runtime: {runtime!r}")
    runtime_kind = runtime.get("kind", "executable")
    if runtime_kind == "webApp":
        entry = runtime.get("entry") or ""
        if entry and not is_valid_relative_path(entry):
            raise ValidationError(f"Invalid manifest runtime.entry: {runtime!r}")
    elif not is_valid_relative_path(runtime.get("entry")):
        raise ValidationError(f"Invalid manifest runtime.entry: {runtime!r}")
    capabilities = manifest.get("capabilities")
    if not isinstance(capabilities, list) or not capabilities or not all(isinstance(c, str) and c for c in capabilities):
        raise ValidationError("Manifest capabilities must be a non-empty list of strings")
    permissions = manifest.get("permissions") or []
    if not isinstance(permissions, list):
        raise ValidationError("Manifest permissions must be a list")
    for perm in permissions:
        if not isinstance(perm, dict):
            raise ValidationError("Each permission must be an object")
        kind = perm.get("kind", "")
        reason = perm.get("reason", "")
        if (
            not isinstance(kind, str)
            or not isinstance(reason, str)
            or not kind.strip()
            or not reason.strip()
            or len(kind.strip().encode("utf-8")) > 128
            or len(reason.strip().encode("utf-8")) > 512
            or contains_control(kind)
            or contains_control(reason)
        ):
            raise ValidationError(f"Invalid permission entry: {perm!r}")
    slots = manifest.get("slots") or {}
    if not isinstance(slots, dict):
        raise ValidationError("Manifest slots must be an object")
    sidebar = slots.get("sidebarPage")
    if sidebar is not None:
        if not isinstance(sidebar, dict):
            raise ValidationError("Manifest slots.sidebarPage must be an object")
        sid = sidebar.get("id")
        stitle = sidebar.get("title")
        simg = sidebar.get("systemImage")
        if (
            not is_valid_identifier(sid)
            or not isinstance(stitle, str)
            or not stitle.strip()
            or len(stitle.strip().encode("utf-8")) > 40
            or not isinstance(simg, str)
            or not simg.strip()
        ):
            raise ValidationError(f"Invalid manifest slots.sidebarPage: {sidebar!r}")

    if runtime_kind == "webApp":
        web_app = manifest.get("webApp")
        if not isinstance(web_app, dict):
            raise ValidationError("webApp runtime requires manifest.webApp object")
        validate_web_destinations(web_app)
        perm_kinds = {p.get("kind") for p in permissions if isinstance(p, dict)}
        if "ui.webView" not in perm_kinds:
            raise ValidationError("webApp runtime requires 'ui.webView' permission")
        if not slots.get("popoverCard") and sidebar is None:
            raise ValidationError("webApp runtime requires slots.popoverCard or slots.sidebarPage")


def validate_download_url(url: Any) -> tuple[str, str, str, str] | None:
    """Validate HTTPS download URL; return (owner, repo, tag, filename) for GitHub release URLs."""
    if not isinstance(url, str) or not url:
        raise ValidationError("downloadURL must be a non-empty string")
    host, port = web_origin(url)
    parsed = urllib.parse.urlsplit(url)
    if parsed.fragment or not parsed.path:
        raise ValidationError("downloadURL must identify an artifact without a fragment")
    if host == "github.com":
        if port != 443 or parsed.query:
            raise ValidationError("expected a canonical public GitHub release URL")
        parts = parsed.path.removeprefix("/").split("/")
        if any(not p or urllib.parse.unquote(p) in (".", "..") or "/" in urllib.parse.unquote(p) for p in parts):
            raise ValidationError("invalid GitHub release path")
        # Host AppUpdater.resolveGitHubAPIAssetURL requires exact 6 path segments:
        # [owner, repo, "releases", "download", tag, filename]
        if len(parts) != 6 or parts[2] != "releases" or parts[3] != "download":
            raise ValidationError(
                f"GitHub downloadURL must match https://github.com/<owner>/<repo>/releases/download/<tag>/<file> "
                "(tag must not contain '/')"
            )
        return parts[0], parts[1], parts[4], parts[5]
    return None


def validate_registry_entry(entry: dict[str, Any]) -> None:
    if not isinstance(entry, dict):
        raise ValidationError("Registry entry must be an object")
    if not is_valid_identifier(entry.get("id")):
        raise ValidationError(f"Invalid entry id: {entry.get('id')!r}")
    if not isinstance(entry.get("name"), str) or not entry["name"].strip():
        raise ValidationError(f"Invalid entry name for {entry.get('id')}")
    if not is_valid_version(entry.get("version")):
        raise ValidationError(f"Invalid entry version for {entry.get('id')}: {entry.get('version')!r}")
    if not is_valid_version(entry.get("minHostVersion")):
        raise ValidationError(f"Invalid entry minHostVersion for {entry.get('id')}: {entry.get('minHostVersion')!r}")
    if not isinstance(entry.get("summary"), str) or not entry["summary"].strip():
        raise ValidationError(f"Invalid entry summary for {entry.get('id')}")
    if not isinstance(entry.get("platform"), str) or not entry["platform"].strip():
        raise ValidationError(f"Invalid entry platform for {entry.get('id')}")
    validate_download_url(entry.get("downloadURL"))
    if not is_valid_sha256(entry.get("sha256")):
        raise ValidationError(f"Invalid entry sha256 for {entry.get('id')}: {entry.get('sha256')!r}")
    size_bytes = entry.get("sizeBytes")
    if size_bytes is not None:
        if not isinstance(size_bytes, int) or isinstance(size_bytes, bool) or size_bytes <= 0 or size_bytes > MAX_ARCHIVE_BYTES:
            raise ValidationError(f"Invalid entry sizeBytes for {entry.get('id')}: {size_bytes!r}")
    caps = entry.get("capabilities")
    if not isinstance(caps, list) or not caps or not all(isinstance(c, str) and c for c in caps):
        raise ValidationError(f"Entry capabilities must be non-empty list for {entry.get('id')}")
    if not isinstance(entry.get("slots"), dict):
        raise ValidationError(f"Entry slots must be an object for {entry.get('id')}")
    if not isinstance(entry.get("permissions"), list):
        raise ValidationError(f"Entry permissions must be a list for {entry.get('id')}")


def validate_catalog(catalog: dict[str, Any]) -> None:
    if not isinstance(catalog, dict):
        raise ValidationError("Catalog root must be a JSON object")
    if catalog.get("schemaVersion") != 1:
        raise ValidationError(f"Catalog schemaVersion must be 1, got {catalog.get('schemaVersion')!r}")
    plugins = catalog.get("plugins")
    if not isinstance(plugins, list) or not plugins:
        raise ValidationError("Catalog plugins must be a non-empty list")
    seen_ids: set[str] = set()
    for entry in plugins:
        validate_registry_entry(entry)
        pid = entry["id"]
        if pid in seen_ids:
            raise ValidationError(f"Duplicate plugin id in catalog: {pid}")
        seen_ids.add(pid)


def sha256_file(path: Path) -> tuple[str, int]:
    digest = hashlib.sha256()
    total = 0
    with path.open("rb") as f:
        for chunk in iter(lambda: f.read(1024 * 1024), b""):
            digest.update(chunk)
            total += len(chunk)
    return digest.hexdigest(), total


def inspect_archive(
    archive_path: Path,
    *,
    expected_id: str | None = None,
    expected_version: str | None = None,
    expected_sha256: str | None = None,
    expected_size: int | None = None,
    verify_codesign: bool = True,
) -> dict[str, Any]:
    """Run host-equivalent archive security, manifest, checksum, and codesign verification."""
    if not archive_path.is_file():
        raise ValidationError(f"Archive does not exist or is not a regular file: {archive_path}")

    actual_sha256, actual_size = sha256_file(archive_path)
    if actual_size <= 0 or actual_size > MAX_ARCHIVE_BYTES:
        raise ValidationError(f"Archive size out of bounds (1..{MAX_ARCHIVE_BYTES}): {actual_size}")
    if expected_size is not None and actual_size != expected_size:
        raise ValidationError(f"Archive size mismatch: expected {expected_size}, got {actual_size}")
    if expected_sha256 is not None and actual_sha256 != expected_sha256.lower():
        raise ValidationError(f"Archive SHA-256 mismatch: expected {expected_sha256.lower()}, got {actual_sha256}")

    # 1. Inspect via /usr/bin/tar -tvzf (exact host command in PluginInstaller.inspectArchiveEntries)
    verbose = subprocess.run(
        ["/usr/bin/tar", "-tvzf", str(archive_path)],
        capture_output=True,
        text=True,
        check=False,
    )
    if verbose.returncode != 0:
        raise ValidationError(f"/usr/bin/tar -tvzf failed: {verbose.stderr.strip()}")
    lines = [line for line in verbose.stdout.splitlines() if line.strip()]
    if not lines:
        raise ValidationError("Archive is empty")
    for line in lines:
        if line[0] not in ("-", "d"):
            raise ValidationError(f"Unsafe archive member type (host rejects non-file/dir): {line}")

    # 2. Inspect member names and types via Python tarfile (guards against symlinks, hardlinks, traversal, AppleDouble)
    with tarfile.open(archive_path, "r:gz") as tf:
        members = tf.getmembers()
        if not members:
            raise ValidationError("Archive contains no tar members")
        for member in members:
            if not (member.isreg() or member.isdir()):
                raise ValidationError(f"Unsafe tar member type for {member.name!r} (type={member.type!r})")
            name = member.name
            if name.startswith("/") or "\\" in name:
                raise ValidationError(f"Unsafe tar member path: {name!r}")
            segments = [s for s in name.split("/") if s]
            if ".." in segments:
                raise ValidationError(f"Path traversal in tar member: {name!r}")
            if any(seg.startswith("._") for seg in segments):
                raise ValidationError(f"AppleDouble metadata file found in archive (use COPYFILE_DISABLE=1): {name!r}")

    # 3. Extract using exact host tar flags and verify extracted tree + manifest + entry binary
    with tempfile.TemporaryDirectory(prefix="aibro-inspect-") as tmp:
        extracted = Path(tmp) / "extracted"
        extracted.mkdir(mode=0o700)
        res = subprocess.run(
            ["/usr/bin/tar", "-xzf", str(archive_path), "-C", str(extracted), "--no-same-owner", "--no-same-permissions"],
            capture_output=True,
            text=True,
            check=False,
        )
        if res.returncode != 0:
            raise ValidationError(f"/usr/bin/tar -xzf failed: {res.stderr.strip()}")

        # Locate package root (matching PluginInstaller.locatePackageRoot)
        if (extracted / "manifest.json").exists():
            package_root = extracted
        else:
            children = [p for p in extracted.iterdir() if not p.name.startswith(".")]
            if len(children) == 1 and children[0].is_dir() and (children[0] / "manifest.json").exists():
                package_root = children[0]
            else:
                raise ValidationError("Archive missing top-level manifest.json")

        # Verify zero symlinks or special files in extracted tree
        for root_dir, dirnames, filenames in os.walk(package_root, followlinks=False):
            for item_name in dirnames + filenames:
                item_path = Path(root_dir) / item_name
                st = os.lstat(item_path)
                if not (stat.S_ISREG(st.st_mode) or stat.S_ISDIR(st.st_mode)):
                    raise ValidationError(f"Extracted archive contains non-regular file: {item_path}")

        manifest = json.loads((package_root / "manifest.json").read_text(encoding="utf-8"))
        validate_manifest(manifest)

        if expected_id is not None and manifest["id"] != expected_id:
            raise ValidationError(f"Archive manifest id mismatch: expected {expected_id}, got {manifest['id']}")
        if expected_version is not None and manifest["version"] != expected_version:
            raise ValidationError(
                f"Archive manifest version mismatch: expected {expected_version}, got {manifest['version']}"
            )

        runtime_kind = manifest["runtime"].get("kind", "executable")
        if runtime_kind != "webApp":
            entry_rel = manifest["runtime"]["entry"]
            entry_path = package_root / entry_rel
            try:
                entry_stat = os.lstat(entry_path)
            except FileNotFoundError as exc:
                raise ValidationError(f"Archive missing runtime.entry: {entry_rel}") from exc
            if not stat.S_ISREG(entry_stat.st_mode):
                raise ValidationError(f"Archive runtime.entry is not a regular file: {entry_rel}")

            resolved_root = package_root.resolve()
            resolved_entry = entry_path.resolve()
            try:
                resolved_entry.relative_to(resolved_root)
            except ValueError as exc:
                raise ValidationError(f"Archive runtime.entry escapes package root: {entry_rel}") from exc

            if verify_codesign and runtime_kind == "executable":
                cs = subprocess.run(
                    ["/usr/bin/codesign", "--verify", "--strict", str(entry_path)],
                    capture_output=True,
                    text=True,
                    check=False,
                )
                if cs.returncode != 0:
                    raise ValidationError(f"codesign --verify --strict failed for {entry_rel}: {cs.stderr.strip()}")

    return {
        "manifest": manifest,
        "sha256": actual_sha256,
        "sizeBytes": actual_size,
    }


def build_entry_dict(
    manifest: dict[str, Any],
    *,
    archive_name: str,
    sha256: str,
    size_bytes: int,
    tag: str,
    owner: str,
    repo: str,
    existing_entry: dict[str, Any] | None = None,
) -> tuple[dict[str, Any], list[str]]:
    """Build a registry entry from manifest.json, preserving English metadata fallback if absent in manifest."""
    warnings: list[str] = []
    if "/" in tag:
        raise ValidationError(f"Release tag must not contain '/': {tag!r}")

    entry: dict[str, Any] = {
        "id": manifest["id"],
        "name": manifest["name"],
    }

    name_en = manifest.get("nameEn")
    if not name_en and existing_entry and existing_entry.get("nameEn"):
        name_en = existing_entry["nameEn"]
        warnings.append(f"{manifest['id']}: preserved nameEn from existing registry.json (consider adding to manifest.json)")
    if name_en:
        entry["nameEn"] = name_en

    entry["version"] = manifest["version"]
    entry["minHostVersion"] = manifest["minHostVersion"]
    entry["summary"] = manifest["summary"]

    summary_en = manifest.get("summaryEn")
    if not summary_en and existing_entry and existing_entry.get("summaryEn"):
        summary_en = existing_entry["summaryEn"]
        warnings.append(f"{manifest['id']}: preserved summaryEn from existing registry.json (consider adding to manifest.json)")
    if summary_en:
        entry["summaryEn"] = summary_en

    if manifest.get("icon"):
        entry["icon"] = manifest["icon"]
    if manifest.get("replaces"):
        entry["replaces"] = manifest["replaces"]

    slots = copy.deepcopy(manifest.get("slots") or {})
    if isinstance(slots.get("sidebarPage"), dict) and not slots["sidebarPage"].get("titleEn"):
        existing_sidebar = (existing_entry or {}).get("slots", {}).get("sidebarPage")
        if isinstance(existing_sidebar, dict) and existing_sidebar.get("titleEn"):
            slots["sidebarPage"]["titleEn"] = existing_sidebar["titleEn"]
            warnings.append(
                f"{manifest['id']}: preserved slots.sidebarPage.titleEn from existing registry.json "
                "(consider adding to manifest.json)"
            )

    entry.update(
        {
            "platform": "darwin-arm64",
            "downloadURL": f"https://github.com/{owner}/{repo}/releases/download/{tag}/{archive_name}",
            "sha256": sha256,
            "sizeBytes": size_bytes,
            "capabilities": manifest["capabilities"],
            "slots": slots,
            "permissions": manifest.get("permissions") or [],
        }
    )
    validate_registry_entry(entry)
    return entry, warnings


def load_existing_entry(registry_path: Path | None, plugin_id: str) -> dict[str, Any] | None:
    if not registry_path or not registry_path.is_file():
        return None
    try:
        catalog = json.loads(registry_path.read_text(encoding="utf-8"))
    except Exception:
        return None
    for item in catalog.get("plugins", []):
        if isinstance(item, dict) and item.get("id") == plugin_id:
            return item
    return None


def cmd_build_entry(args: argparse.Namespace) -> int:
    manifest_path = Path(args.manifest)
    archive_path = Path(args.archive)
    manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
    validate_manifest(manifest)

    inspected = inspect_archive(
        archive_path,
        expected_id=manifest["id"],
        expected_version=manifest["version"],
        verify_codesign=not args.skip_codesign_verify,
    )

    if inspected["manifest"] != manifest:
        raise ValidationError("archive manifest differs from the tested source")
    existing = load_existing_entry(Path(args.existing_registry) if args.existing_registry else None, manifest["id"])
    entry, warnings = build_entry_dict(
        manifest,
        archive_name=archive_path.name,
        sha256=inspected["sha256"],
        size_bytes=inspected["sizeBytes"],
        tag=args.tag,
        owner=args.owner,
        repo=args.repo,
        existing_entry=existing,
    )
    for w in warnings:
        print(f"[warn] {w}", file=sys.stderr)

    output_path = Path(args.output)
    output_path.parent.mkdir(parents=True, exist_ok=True)
    write_json_atomic(output_path, entry)

    sha_path = Path(f"{archive_path}.sha256")
    sha_path.write_text(f"{inspected['sha256']}  {archive_path.name}\n", encoding="utf-8")

    print(f"Verified archive & wrote entry metadata: {output_path}")
    print(f"  id={entry['id']} version={entry['version']} size={entry['sizeBytes']} sha256={entry['sha256']}")
    print(f"  downloadURL={entry['downloadURL']}")
    return 0


def cmd_inspect_archive(args: argparse.Namespace) -> int:
    inspected = inspect_archive(
        Path(args.archive),
        expected_id=args.expected_id,
        expected_version=args.expected_version,
        expected_sha256=args.expected_sha256,
        expected_size=args.expected_size,
        verify_codesign=not args.skip_codesign_verify,
    )
    m = inspected["manifest"]
    print(f"OK: {args.archive} (id={m['id']} version={m['version']} size={inspected['sizeBytes']} sha256={inspected['sha256']})")
    return 0


def write_json_atomic(path: Path, payload: Any) -> None:
    tmp_fd, tmp_name = tempfile.mkstemp(prefix=f".{path.name}.", suffix=".tmp", dir=str(path.parent))
    try:
        with os.fdopen(tmp_fd, "w", encoding="utf-8") as f:
            json.dump(payload, f, ensure_ascii=False, indent=2)
            f.write("\n")
            f.flush()
            os.fsync(f.fileno())
        os.chmod(tmp_name, 0o644)
        os.replace(tmp_name, path)
    except Exception:
        try:
            os.unlink(tmp_name)
        except OSError:
            pass
        raise


def cmd_merge_entry(args: argparse.Namespace) -> int:
    registry_path = Path(args.registry)
    entry_path = Path(args.entry)
    catalog = json.loads(registry_path.read_text(encoding="utf-8"))
    validate_catalog(catalog)

    new_entry = json.loads(entry_path.read_text(encoding="utf-8"))
    validate_registry_entry(new_entry)

    # Re-apply fallback English preservation against the target registry (e.g., latest origin/main)
    existing = next((p for p in catalog["plugins"] if p["id"] == new_entry["id"]), None)
    merged_entry = copy.deepcopy(new_entry)
    if existing:
        if not merged_entry.get("nameEn") and existing.get("nameEn"):
            merged_entry["nameEn"] = existing["nameEn"]
        if not merged_entry.get("summaryEn") and existing.get("summaryEn"):
            merged_entry["summaryEn"] = existing["summaryEn"]
        sidebar = merged_entry.get("slots", {}).get("sidebarPage")
        existing_sidebar = existing.get("slots", {}).get("sidebarPage")
        if isinstance(sidebar, dict) and not sidebar.get("titleEn") and isinstance(existing_sidebar, dict) and existing_sidebar.get("titleEn"):
            sidebar["titleEn"] = existing_sidebar["titleEn"]

    validate_registry_entry(merged_entry)

    updated_plugins = []
    replaced = False
    for item in catalog["plugins"]:
        if item["id"] == merged_entry["id"]:
            updated_plugins.append(merged_entry)
            replaced = True
        else:
            updated_plugins.append(item)
    if not replaced:
        updated_plugins.append(merged_entry)

    new_catalog = {
        "schemaVersion": 1,
        "updatedAt": datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
        "plugins": updated_plugins,
    }
    validate_catalog(new_catalog)

    if args.dry_run:
        prev_ver = existing.get("version") if existing else "<new>"
        prev_url = existing.get("downloadURL") if existing else "<none>"
        print(f"[dry-run] Would update {merged_entry['id']}:")
        print(f"  version:     {prev_ver} -> {merged_entry['version']}")
        print(f"  downloadURL: {prev_url}")
        print(f"            -> {merged_entry['downloadURL']}")
        print(f"  sha256:      {merged_entry['sha256']}")
        print(f"  sizeBytes:   {merged_entry['sizeBytes']}")
        print(f"  other plugins untouched: {[p['id'] + '@' + p['version'] for p in updated_plugins if p['id'] != merged_entry['id']]}")
        return 0

    output_path = Path(args.output) if args.output else registry_path
    if existing == merged_entry:
        # Preserve the old timestamp and bytes. A recovery must still check CDN
        # visibility without creating a second commit for an identical entry.
        if output_path != registry_path:
            shutil.copyfile(registry_path, output_path)
        print(f"Already current: {merged_entry['id']} v{merged_entry['version']}")
        return 0
    write_json_atomic(output_path, new_catalog)
    print(f"Merged {merged_entry['id']} v{merged_entry['version']} into {output_path} ({len(updated_plugins)} plugins total)")
    return 0


def curl_with_retries(cmd: list[str], retries: int) -> subprocess.CompletedProcess[str]:
    last: subprocess.CompletedProcess[str] | None = None
    for attempt in range(1, max(1, retries) + 1):
        res = subprocess.run(cmd, capture_output=True, text=True, check=False)
        if res.returncode == 0:
            return res
        last = res
        if attempt < retries:
            delay = min(2 * attempt, 8)
            print(f"  [retry {attempt}/{retries}] curl failed (exit {res.returncode}), retrying in {delay}s...", file=sys.stderr)
            time.sleep(delay)
    assert last is not None
    return last


def check_github_release_api(owner: str, repo: str, tag: str, filename: str) -> None:
    """Verify the GitHub Releases API tag endpoint (used as host fallback) lists the exact asset."""
    endpoint = f"repos/{owner}/{repo}/releases/tags/{tag}"
    gh_bin = shutil.which("gh")
    if gh_bin:
        res = subprocess.run([gh_bin, "api", endpoint], capture_output=True, text=True, check=False)
        if res.returncode == 0:
            payload = json.loads(res.stdout)
            assets = payload.get("assets") or []
            if not any(a.get("name") == filename for a in assets):
                raise ValidationError(f"GitHub Release '{tag}' exists but asset '{filename}' is missing from release assets")
            return
        stderr = (res.stderr or "").strip()
        if "404" in stderr or "Not Found" in stderr:
            raise ValidationError(f"GitHub Release tag '{tag}' not found via gh api ({endpoint})")
        # If gh is unauthenticated, fall back to curl below.

    url = f"https://api.github.com/{endpoint}"
    res = subprocess.run(
        ["/usr/bin/curl", "-sS", "-H", "Accept: application/vnd.github+json", "-w", "\n%{http_code}", url],
        capture_output=True,
        text=True,
        check=False,
    )
    if res.returncode != 0:
        raise ValidationError(f"Failed to query GitHub Release API {url}: {res.stderr.strip()}")
    body, _, code_str = res.stdout.rpartition("\n")
    code = int(code_str.strip() or "0")
    if code == 200:
        payload = json.loads(body)
        assets = payload.get("assets") or []
        if not any(a.get("name") == filename for a in assets):
            raise ValidationError(f"GitHub Release '{tag}' exists but asset '{filename}' is missing from release assets")
    elif code == 404:
        raise ValidationError(f"GitHub Release tag '{tag}' returned HTTP 404 at {url}")
    elif code == 403:
        print(f"  [warn] GitHub API rate-limited (HTTP 403) checking {endpoint}; relying on direct asset download verification", file=sys.stderr)
    else:
        raise ValidationError(f"Unexpected HTTP {code} from GitHub Release API {url}")


def verify_entry_online(entry: dict[str, Any], *, mode: str, retries: int) -> None:
    url = entry["downloadURL"]
    gh_parts = validate_download_url(url)
    if gh_parts:
        owner, repo, tag, filename = gh_parts
        check_github_release_api(owner, repo, tag, filename)

    if mode == "head":
        # Use GET with Range: bytes=0-0 because GitHub Release S3 redirects behave reliably with ranged GET + follow redirects.
        res = curl_with_retries(
            [
                "/usr/bin/curl",
                "-fsSL",
                "--range",
                "0-0",
                "-o",
                "/dev/null",
                "-w",
                "%{http_code}",
                "--connect-timeout",
                "15",
                "--max-time",
                "30",
                url,
            ],
            retries=retries,
        )
        if res.returncode != 0:
            raise ValidationError(f"Online reachability check failed for {entry['id']} ({url}): {res.stderr.strip()}")
        status = res.stdout.strip()
        if status not in ("200", "206"):
            raise ValidationError(f"Unexpected HTTP status {status} for {entry['id']} ({url})")
        return

    if mode == "full":
        with tempfile.TemporaryDirectory(prefix="aibro-verify-dl-") as tmp:
            dl_path = Path(tmp) / Path(urllib.parse.urlparse(url).path).name
            res = curl_with_retries(
                [
                    "/usr/bin/curl",
                    "-fsSL",
                    "--connect-timeout",
                    "15",
                    "--max-time",
                    "120",
                    "-o",
                    str(dl_path),
                    url,
                ],
                retries=retries,
            )
            if res.returncode != 0:
                raise ValidationError(f"Failed to download {entry['id']} from {url}: {res.stderr.strip()}")
            inspect_archive(
                dl_path,
                expected_id=entry["id"],
                expected_version=entry["version"],
                expected_sha256=entry["sha256"],
                expected_size=entry.get("sizeBytes"),
                verify_codesign=True,
            )


def resolve_plugin_filter(value: str | None) -> str | None:
    if not value:
        return None
    return SLUG_TO_ID.get(value, value)


def cmd_verify_registry(args: argparse.Namespace) -> int:
    registry_path = Path(args.registry)
    catalog = json.loads(registry_path.read_text(encoding="utf-8"))
    validate_catalog(catalog)

    target_id = resolve_plugin_filter(args.plugin)
    selected = [p for p in catalog["plugins"] if target_id is None or p["id"] == target_id]
    if not selected:
        raise ValidationError(f"Plugin filter {args.plugin!r} did not match any entry in {registry_path}")

    print(f"Schema OK: {registry_path} ({len(catalog['plugins'])} plugins, updatedAt={catalog.get('updatedAt')})")
    if args.mode == "offline":
        for entry in selected:
            print(f"  [offline ok] {entry['id']} v{entry['version']} -> {entry['downloadURL']}")
        return 0

    for entry in selected:
        print(f"Verifying ({args.mode}): {entry['id']} v{entry['version']} ...")
        verify_entry_online(entry, mode=args.mode, retries=args.retries)
        print(f"  [ok] {entry['id']} v{entry['version']} (sha256={entry['sha256'][:12]}..., size={entry.get('sizeBytes')})")
    return 0


def fetch_public_catalog(url: str) -> dict:
    # Use the same unauthenticated URL as installed clients, independent of git and the gh login.
    response = subprocess.run(
        ["/usr/bin/curl", "-q", "-fsS", "--proto", "=https", "--max-time", "15",
         "--max-filesize", str(4 * 1024 * 1024), url],
        capture_output=True, check=True,
    )
    return json.loads(response.stdout)


def wait_for_public_entry(url: str, expected: dict, *, fetch=fetch_public_catalog, sleep=time.sleep,
                          attempts: int = 30) -> None:
    """An accepted push and a client-visible entry are separate observations."""
    validate_registry_entry(expected)
    reason = "no result"
    for attempt in range(attempts):
        try:
            for address in (url, f"{url}?t={int(time.time())}"):
                catalog = fetch(address)
                validate_catalog(catalog)
                current = next((p for p in catalog["plugins"] if p["id"] == expected["id"]), None)
                if current != expected:
                    reason = "entry missing" if current is None else "entry differs from verified publication"
                    break
            else:
                return
        except (ValidationError, ValueError, OSError, subprocess.CalledProcessError) as exc:
            reason = type(exc).__name__
        if attempt + 1 < attempts:
            sleep(10)
    raise ValidationError(f"{expected['id']} public index not verified ({reason}). Check CDN before retrying")


def cmd_verify_public_entry(args: argparse.Namespace) -> int:
    merged = json.loads(Path(args.registry).read_text(encoding="utf-8"))
    validate_catalog(merged)
    expected = next((p for p in merged["plugins"] if p["id"] == args.id), None)
    if expected is None:
        raise ValidationError("merged catalog is missing the target plugin")
    url = f"https://raw.githubusercontent.com/{args.owner}/{args.repo}/main/registry.json"
    wait_for_public_entry(url, expected)
    print(f"Public index verified: {expected['id']} v{expected['version']} {expected['sha256']}")
    return 0


def cmd_verify_live_entry(args: argparse.Namespace) -> int:
    entry = json.loads(Path(args.entry).read_text(encoding="utf-8"))
    validate_registry_entry(entry)
    print(f"Verifying live GitHub Release asset for {entry['id']} v{entry['version']} ...")
    verify_entry_online(entry, mode="full", retries=args.retries)
    print(
        f"LIVE VERIFIED: {entry['id']} v{entry['version']} "
        f"(size={entry['sizeBytes']}, sha256={entry['sha256']})"
    )
    return 0


def cmd_sync_entry_from_live(args: argparse.Namespace) -> int:
    """Download an already-published release asset and generate a verified entry.json from it."""
    manifest = json.loads(Path(args.manifest).read_text(encoding="utf-8"))
    validate_manifest(manifest)
    archive_name = f"{args.slug}-{manifest['version']}-darwin-arm64.tar.gz"
    url = f"https://github.com/{args.owner}/{args.repo}/releases/download/{args.tag}/{archive_name}"
    validate_download_url(url)
    check_github_release_api(args.owner, args.repo, args.tag, archive_name)

    with tempfile.TemporaryDirectory(prefix="aibro-sync-live-") as tmp:
        dl_path = Path(tmp) / archive_name
        res = curl_with_retries(
            [
                "/usr/bin/curl",
                "-fsSL",
                "--connect-timeout",
                "15",
                "--max-time",
                "120",
                "-o",
                str(dl_path),
                url,
            ],
            retries=args.retries,
        )
        if res.returncode != 0:
            raise ValidationError(f"Failed to download live release asset {url}: {res.stderr.strip()}")
        inspected = inspect_archive(
            dl_path,
            expected_id=manifest["id"],
            expected_version=manifest["version"],
            verify_codesign=True,
        )

    existing = load_existing_entry(Path(args.existing_registry) if args.existing_registry else None, manifest["id"])
    # Use the manifest INSIDE the verified live archive as authoritative so registry.json always matches the tarball.
    entry, warnings = build_entry_dict(
        inspected["manifest"],
        archive_name=archive_name,
        sha256=inspected["sha256"],
        size_bytes=inspected["sizeBytes"],
        tag=args.tag,
        owner=args.owner,
        repo=args.repo,
        existing_entry=existing,
    )
    for w in warnings:
        print(f"[warn] {w}", file=sys.stderr)

    output_path = Path(args.output)
    output_path.parent.mkdir(parents=True, exist_ok=True)
    write_json_atomic(output_path, entry)
    print(f"Synced verified live entry -> {output_path} ({entry['id']} v{entry['version']}, sha256={entry['sha256']})")
    return 0


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description="AIBro-plugins registry and archive verification helper")
    sub = parser.add_subparsers(dest="command", required=True)

    p_build = sub.add_parser("build-entry", help="Verify archive and write staged entry.json + .sha256")
    p_build.add_argument("--manifest", required=True)
    p_build.add_argument("--archive", required=True)
    p_build.add_argument("--tag", required=True)
    p_build.add_argument("--owner", required=True)
    p_build.add_argument("--repo", required=True)
    p_build.add_argument("--existing-registry")
    p_build.add_argument("--output", required=True)
    p_build.add_argument("--skip-codesign-verify", action="store_true")
    p_build.set_defaults(func=cmd_build_entry)

    p_inspect = sub.add_parser("inspect-archive", help="Run host-compatible archive verification")
    p_inspect.add_argument("--archive", required=True)
    p_inspect.add_argument("--expected-id")
    p_inspect.add_argument("--expected-version")
    p_inspect.add_argument("--expected-sha256")
    p_inspect.add_argument("--expected-size", type=int)
    p_inspect.add_argument("--skip-codesign-verify", action="store_true")
    p_inspect.set_defaults(func=cmd_inspect_archive)

    p_merge = sub.add_parser("merge-entry", help="Atomically merge a single plugin entry into registry.json")
    p_merge.add_argument("--registry", required=True)
    p_merge.add_argument("--entry", required=True)
    p_merge.add_argument("--output")
    p_merge.add_argument("--dry-run", action="store_true")
    p_merge.set_defaults(func=cmd_merge_entry)

    p_verify = sub.add_parser("verify-registry", help="Validate registry.json schema and live release assets")
    p_verify.add_argument("--registry", required=True)
    p_verify.add_argument("--plugin")
    p_verify.add_argument("--mode", choices=("offline", "head", "full"), default="head")
    p_verify.add_argument("--retries", type=int, default=3)
    p_verify.set_defaults(func=cmd_verify_registry)

    p_public = sub.add_parser("verify-public-entry", help="Read the exact published entry through the client URL")
    for field in ("registry", "id", "owner", "repo"):
        p_public.add_argument("--" + field, required=True)
    p_public.set_defaults(func=cmd_verify_public_entry)

    p_live = sub.add_parser("verify-live-entry", help="Download and fully verify a staged entry.json against live GitHub")
    p_live.add_argument("--entry", required=True)
    p_live.add_argument("--retries", type=int, default=5)
    p_live.set_defaults(func=cmd_verify_live_entry)

    p_sync = sub.add_parser("sync-entry-from-live", help="Build entry.json directly from an already-live GitHub Release asset")
    p_sync.add_argument("--slug", required=True)
    p_sync.add_argument("--manifest", required=True)
    p_sync.add_argument("--tag", required=True)
    p_sync.add_argument("--owner", required=True)
    p_sync.add_argument("--repo", required=True)
    p_sync.add_argument("--existing-registry")
    p_sync.add_argument("--output", required=True)
    p_sync.add_argument("--retries", type=int, default=5)
    p_sync.set_defaults(func=cmd_sync_entry_from_live)

    return parser


def main(argv: list[str] | None = None) -> int:
    parser = build_parser()
    args = parser.parse_args(argv)
    try:
        return args.func(args)
    except ValidationError as exc:
        print(f"ERROR: {exc}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
