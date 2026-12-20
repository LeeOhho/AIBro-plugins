"""Local, standalone development boundaries shared by tests and distribution builds."""
from __future__ import annotations

import argparse
import hashlib
import json
from pathlib import Path
import re
import sys

import registry_tool

ROOT = Path(__file__).resolve().parents[2]
SLUG = re.compile(r"[a-z0-9][a-z0-9-]*")
# Only production code. Fixture strings describing a forbidden operation must
# remain testable. Real authorization is still enforced by the host.
FORBIDDEN = re.compile(
    r"\b(?:SecItem\w+|CLLocationManager|UNUserNotificationCenter|WKWebView|NWListener|SCStream|SCScreenshotManager|CGRequestScreenCaptureAccess|CGDisplayCreateImage|CGWindowListCreateImage|RegisterEventHotKey|NSPasteboard)\b"
    r"|(?:^|\s)import\s+(?:CoreLocation|UserNotifications|WebKit)\b"
    r"|/usr/bin/(?:security|sudo)\b|[\"']sudo[\"']|\bwith\s+administrator\s+privileges\b"
    r"|\b(?:net\.Listen(?:TCP|UDP)?|(?:http\.)?ListenAndServe(?:TLS)?)\s*\("
    r"|(?:^|[/\"'])AIBro/(?:Host|Contracts)/|(?:\.\./)+(?:Host|Contracts|plugins)/"
    r"|(?:\.\./)+[a-z0-9-]+/(?:Sources|internal)/"
)


def read_json(path: Path):
    return json.loads(path.read_text(encoding="utf-8"))


def check_catalog(root: Path, slugs: list[str]) -> None:
    """Count directories and the published IDs independently of manifest discovery."""
    directories = {p.name for p in (root / "plugins").iterdir() if p.is_dir() and not p.name.startswith(".")}
    if not slugs or directories != set(slugs) or len(set(slugs)) != len(slugs):
        raise ValueError(f"active plugin discovery is incomplete: {sorted(directories ^ set(slugs))}")
    catalog = read_json(root / "registry.json")
    registry_tool.validate_catalog(catalog)
    published = {entry["id"] for entry in catalog["plugins"]}
    missing = published - {"com.aibro.plugin." + slug for slug in slugs}
    if missing:
        raise ValueError(f"published plugin missing from active sources: {sorted(missing)}")


def source_files(directory: Path):
    if directory.is_symlink() or not directory.is_dir():
        raise ValueError(f"missing or redirected source directory: {directory.name}")
    for path in sorted(directory.rglob("*")):
        if set(path.relative_to(directory).parts) & {".build", ".cache", "__pycache__", ".DS_Store"}:
            continue
        if path.is_symlink():
            raise ValueError(f"redirected source: {path.relative_to(directory)}")
        if path.is_file() and path.suffix != ".pyc":
            yield path


def fingerprint(root: Path, slugs: list[str]) -> str:
    digest = hashlib.sha256()
    for folder in ["contracts", "scripts", *("plugins/" + slug for slug in sorted(slugs))]:
        for path in source_files(root / folder):
            digest.update(path.relative_to(root).as_posix().encode() + b"\0")
            digest.update(hashlib.sha256(path.read_bytes()).digest())
    for slug in sorted(slugs):
        document = root / "docs" / f"{slug}.md"
        if document.is_file():
            digest.update(document.name.encode() + b"\0")
            digest.update(hashlib.sha256(document.read_bytes()).digest())
    for name in ("AGENTS.md", "registry.json"):
        digest.update(hashlib.sha256((root / name).read_bytes()).digest())
    return digest.hexdigest()


def check_inputs(root: Path, slugs: list[str], expected: str) -> None:
    if fingerprint(root, slugs) != expected:
        raise ValueError("inputs changed during verification. Discard the result and rerun")


def check_rules(text: str, manifest: dict) -> set[str]:
    entries = {"权限": set(), "选项": set(), "回归": set()}
    defaults = {}
    for line in text.splitlines():
        if not re.match(r"^\s*-\s*(权限|选项|回归)", line):
            continue
        match = re.fullmatch(r"- (权限|选项|回归) `([\w./-]+)` (.+)", line)
        if not match or not match[3].strip():
            raise ValueError("invalid AGENTS.md rule. Include an identifier and a reason")
        kind, key, reason = match.groups()
        if key in entries[kind]:
            raise ValueError(f"duplicate {kind} rule for {key}")
        entries[kind].add(key)
        if kind == "选项":
            default = re.fullmatch(r"默认 `([^`]+)` \S.*", reason)
            if not default:
                raise ValueError(f"document the JSON default and reason for {key}")
            defaults[key] = json.loads(default[1])
    for kind, field, key in (("权限", "permissions", "kind"), ("选项", "optionsSchema", "key")):
        items = manifest.get(field, [])
        keys = [item[key] for item in items]
        if len(set(keys)) != len(keys):
            raise ValueError(f"duplicate manifest {field}")
        if set(keys) != entries[kind]:
            raise ValueError(f"AGENTS.md {field} drift: {sorted(set(keys) ^ entries[kind])}")
        if kind == "选项":
            for item in items:
                if "defaultValue" not in item or json.dumps(defaults[item[key]], sort_keys=True) != json.dumps(
                        item["defaultValue"], sort_keys=True):
                    raise ValueError(f"unreviewed defaultValue for {item[key]}")
    if not entries["回归"]:
        raise ValueError("no required regressions in plugin AGENTS.md")
    return entries["回归"]


def check_source(path: Path, source: str) -> None:
    if path.name in {"Package.swift", "go.mod"} and re.search(r'(?:path:\s*"|=>\s*"?)(?:/|\.\./)', source):
        raise ValueError(f"{path} declares an external local dependency")
    for number, line in enumerate(source.splitlines(), 1):
        if line.lstrip().startswith(("//", "/*", "*")):
            continue
        match = FORBIDDEN.search(line)
        if match:
            raise ValueError(f"{path}:{number} crosses a host or plugin boundary ({match[0]})")


def documented_go_tests(directory: Path, markdown: str) -> set[str]:
    """A named test in a provider's developer guide is a claim about executed coverage."""
    required = set()
    for name, link in re.findall(r"\[(Test\w+)\]\((\.\./plugins/[^)]+)\)", markdown):
        prefix = f"../plugins/{directory.name}/"
        target = link.split("#", 1)[0]
        relative = target[len(prefix):]
        if not target.startswith(prefix) or not re.fullmatch(r"(?:[\w-]+/)+[\w-]+_test\.go", relative):
            raise ValueError(f"invalid test link for {name}")
        file = directory / relative
        if not file.is_file() or not re.search(rf"(?m)^\s*func\s+{name}\s*\(", file.read_text(encoding="utf-8")):
            raise ValueError(f"stale test link for {name} in {relative}")
        required.add(f"{Path(relative).parent.as_posix()}.{name}")
    return required


def inspect_plugin(directory: Path) -> set[str]:
    manifest = read_json(directory / "manifest.json")
    if manifest["id"] != "com.aibro.plugin." + directory.name:
        raise ValueError("directory and manifest id disagree")
    for label in ("nameEn", "summaryEn"):
        if not (manifest.get(label) or "").strip():
            raise ValueError(f"missing {label}")
    sidebar = manifest.get("slots", {}).get("sidebarPage")
    if sidebar is not None and not (sidebar.get("titleEn") or "").strip():
        raise ValueError("missing sidebar titleEn")
    required = check_rules((directory / "AGENTS.md").read_text(encoding="utf-8"), manifest)
    guide = directory.parents[1] / "docs" / f"{directory.name}.md"
    if (directory / "go.mod").is_file() and guide.is_file():
        required.update(documented_go_tests(directory, guide.read_text(encoding="utf-8")))
    for path in source_files(directory):
        relative = path.relative_to(directory)
        if "Tests" in relative.parts or path.name.endswith("_test.go"):
            continue
        if path.suffix in {".swift", ".go", ".m", ".mm", ".h", ".c"} or path.name == "go.mod":
            check_source(relative, path.read_text(encoding="utf-8"))
    return required


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("action", choices=["catalog", "fingerprint", "check"])
    parser.add_argument("slugs", nargs="+")
    parser.add_argument("--expected")
    args = parser.parse_args()
    if not all(SLUG.fullmatch(slug) for slug in args.slugs):
        parser.error("invalid plugin slug")
    if args.action == "catalog":
        check_catalog(ROOT, args.slugs)
    elif args.action == "fingerprint":
        print(fingerprint(ROOT, args.slugs))
    else:
        check_inputs(ROOT, args.slugs, args.expected)


if __name__ == "__main__":
    try:
        main()
    except (ValueError, OSError, registry_tool.ValidationError) as exc:
        sys.exit(f"quality: {exc}")
