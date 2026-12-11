#!/usr/bin/env python3
"""Build, lint, and sync modular CSS sources into plugins/google-translate/manifest.json.

Usage:
  python3 plugins/google-translate/scripts/sync_css.py --write
  python3 plugins/google-translate/scripts/sync_css.py --check
"""

from __future__ import annotations

import argparse
import json
import re
import sys
from pathlib import Path

PLUGIN_DIR = Path(__file__).resolve().parents[1]
STYLES_DIR = PLUGIN_DIR / "src" / "styles"
MANIFEST_PATH = PLUGIN_DIR / "manifest.json"
MAX_INJECT_CSS_BYTES = 32 * 1024  # Contract cap in plugin-protocol.md §3.5


def strip_comments(css: str) -> str:
    """Remove /* ... */ block comments while leaving quoted strings intact."""
    out: list[str] = []
    i = 0
    n = len(css)
    quote: str | None = None
    while i < n:
        ch = css[i]
        if quote:
            out.append(ch)
            if ch == "\\" and i + 1 < n:
                out.append(css[i + 1])
                i += 2
                continue
            if ch == quote:
                quote = None
            i += 1
            continue
        if ch in ('"', "'"):
            quote = ch
            out.append(ch)
            i += 1
            continue
        if ch == "/" and i + 1 < n and css[i + 1] == "*":
            end = css.find("*/", i + 2)
            if end == -1:
                raise ValueError("Unterminated CSS block comment")
            i = end + 2
            continue
        out.append(ch)
        i += 1
    return "".join(out)


def minify_css(css: str) -> str:
    """Safely minify CSS without breaking calc(), @media, or quoted strings."""
    no_comments = strip_comments(css)
    tokens: list[tuple[bool, str]] = []
    buf: list[str] = []
    i = 0
    n = len(no_comments)
    quote: str | None = None
    while i < n:
        ch = no_comments[i]
        if quote:
            buf.append(ch)
            if ch == "\\" and i + 1 < n:
                buf.append(no_comments[i + 1])
                i += 2
                continue
            if ch == quote:
                tokens.append((True, "".join(buf)))
                buf.clear()
                quote = None
            i += 1
            continue
        if ch in ('"', "'"):
            if buf:
                tokens.append((False, "".join(buf)))
                buf.clear()
            quote = ch
            buf.append(ch)
            i += 1
            continue
        buf.append(ch)
        i += 1
    if quote:
        raise ValueError("Unterminated quoted string in CSS")
    if buf:
        tokens.append((False, "".join(buf)))

    parts: list[str] = []
    for is_str, text in tokens:
        if is_str:
            parts.append(text)
        else:
            collapsed = re.sub(r"\s+", " ", text)
            collapsed = re.sub(r"\s*([{};,])\s*", r"\1", collapsed)
            collapsed = re.sub(r":\s+", ":", collapsed)
            collapsed = re.sub(r"\s*!important", "!important", collapsed)
            collapsed = re.sub(r";}", "}", collapsed)
            parts.append(collapsed)
    return "".join(parts).strip()


def lint_css(css: str) -> list[str]:
    errors: list[str] = []
    size = len(css.encode("utf-8"))
    if size == 0:
        errors.append("Generated CSS is empty")
    if size > MAX_INJECT_CSS_BYTES:
        errors.append(f"Generated CSS exceeds 32 KiB contract cap ({size} bytes)")

    lower = css.lower()
    for forbidden in ("@import", "javascript:", "expression(", "url(", "<style", "</style"):
        if forbidden in lower:
            errors.append(f"Forbidden CSS construct found: {forbidden!r}")

    # Balance check outside quoted strings
    depth_brace = 0
    depth_paren = 0
    quote: str | None = None
    i = 0
    while i < len(css):
        ch = css[i]
        if quote:
            if ch == "\\" and i + 1 < len(css):
                i += 2
                continue
            if ch == quote:
                quote = None
            i += 1
            continue
        if ch in ('"', "'"):
            quote = ch
        elif ch == "{":
            depth_brace += 1
        elif ch == "}":
            depth_brace -= 1
            if depth_brace < 0:
                errors.append("Unmatched closing brace '}'")
                break
        elif ch == "(":
            depth_paren += 1
        elif ch == ")":
            depth_paren -= 1
            if depth_paren < 0:
                errors.append("Unmatched closing paren ')'")
                break
        i += 1
    if depth_brace != 0:
        errors.append(f"Unbalanced braces: delta={depth_brace}")
    if depth_paren != 0:
        errors.append(f"Unbalanced parentheses: delta={depth_paren}")

    # Guard against hardcoded colors (allow #000 inside mask-image gradients only)
    for m in re.finditer(r"#[0-9a-fA-F]{3,8}\b", css):
        token = m.group(0).lower()
        ctx = css[max(0, m.start() - 40) : m.end() + 20].lower()
        if token in ("#000", "#000000") and "mask-image" in ctx:
            continue
        errors.append(f"Hardcoded hex color not allowed (use --aibro-* tokens): {m.group(0)}")

    for m in re.finditer(r"rgba?\([^)]+\)", css, flags=re.IGNORECASE):
        if re.fullmatch(r"rgba\(\s*0\s*,\s*0\s*,\s*0\s*,\s*0\s*\)", m.group(0), flags=re.IGNORECASE):
            continue
        errors.append(f"Hardcoded rgb/rgba color not allowed (use --aibro-* tokens): {m.group(0)}")

    return errors


def build_combined_css() -> tuple[str, list[Path]]:
    files = sorted(STYLES_DIR.glob("*.css"))
    if not files:
        raise FileNotFoundError(f"No CSS files found under {STYLES_DIR}")
    raw = "\n".join(p.read_text(encoding="utf-8") for p in files)
    return minify_css(raw), files


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    group = parser.add_mutually_exclusive_group(required=True)
    group.add_argument("--write", action="store_true", help="minify src/styles/*.css into manifest.json")
    group.add_argument("--check", action="store_true", help="verify manifest.json matches src/styles/*.css and passes lint")
    args = parser.parse_args()

    css, files = build_combined_css()
    errors = lint_css(css)
    if errors:
        for err in errors:
            print(f"css-lint error: {err}", file=sys.stderr)
        return 1

    manifest = json.loads(MANIFEST_PATH.read_text(encoding="utf-8"))
    current = (manifest.get("webApp") or {}).get("injectCSS", "")
    size = len(css.encode("utf-8"))

    if args.check:
        if current != css:
            print(
                f"css-sync error: manifest.json injectCSS is out of sync with {STYLES_DIR} "
                f"(run: python3 plugins/google-translate/scripts/sync_css.py --write)",
                file=sys.stderr,
            )
            return 1
        print(f"css-sync ok: {len(files)} modules -> {size} bytes ({size / 1024:.2f} KiB / 32 KiB)")
        return 0

    manifest.setdefault("webApp", {})["injectCSS"] = css
    MANIFEST_PATH.write_text(json.dumps(manifest, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
    print(f"css-sync wrote {len(files)} modules -> {size} bytes ({size / 1024:.2f} KiB) into {MANIFEST_PATH}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
