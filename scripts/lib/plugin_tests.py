"""Run one plugin in its existing native toolchain and check this run's passing cases."""
from __future__ import annotations

import argparse
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import unittest
from xml.etree import ElementTree

import contract_tool
from plugin_quality import ROOT, SLUG, check_inputs, fingerprint, inspect_plugin, read_json
from registry_tool import ValidationError


def require_passed(required: set[str], passed: set[str]) -> None:
    if not passed:
        raise ValueError("no test cases passed")
    missing = sorted(required - passed)
    if missing:
        raise ValueError("missing or skipped regressions: " + ", ".join(missing))


def swift_cases(lines, reports: Path) -> set[str]:
    # Mixed XCTest and Swift Testing packages do not put both results in xUnit.
    passed = set()
    for line in lines:
        print(line, end="")
        case = re.match(r"^Test Case '-\[[\w.]+ (\w+)\]' passed \(", line)
        if case:
            passed.add(case[1])
    for xml in reports.glob("*.xml"):
        doc = ElementTree.parse(xml)
        for case in doc.iter("testcase"):
            if any(child.tag in {"failure", "error", "skipped"} for child in case):
                continue
            passed.add(case.attrib["name"].split("(")[0])
    return passed


def go_cases(lines, module: str) -> set[str]:
    passed = set()
    for line in lines:
        event = json.loads(line)
        package = event.get("Package", "")
        if event.get("Action") == "output":
            output = event.get("Output", "")
            if not output.lstrip().startswith(("=== ", "--- PASS:")):
                print(output, end="")
        if event.get("Action") == "fail":
            print("Go failure:", package, event.get("Test", ""), file=sys.stderr)
        if event.get("Action") == "pass" and event.get("Test") and package.startswith(module + "/"):
            passed.add(package[len(module) + 1:] + "." + event["Test"])
    return passed


def run_native(command, directory, parse, *, combined=False, **environment):
    with subprocess.Popen(command, cwd=directory, stdout=subprocess.PIPE, text=True,
                          stderr=subprocess.STDOUT if combined else None, env={**os.environ, **environment}) as child:
        passed = parse(child.stdout)
        if child.wait():
            raise ValueError(f"{Path(command[0]).name} exited with {child.returncode}")
        return passed


def check_go_files(ignored: str) -> None:
    # Even a correct test can be silently OS-specific (e.g. claude_windows_test.go).
    tests = [name for name in ignored.splitlines() if name.endswith("_test.go")]
    if tests:
        raise ValueError("Go excluded test files for this platform: " + ", ".join(tests))


class WebResult(unittest.TextTestResult):
    def __init__(self, *args, **kwargs):
        super().__init__(*args, **kwargs)
        self.passed = set()

    def addSuccess(self, test):
        self.passed.add(test.id().rsplit(".", 1)[-1])
        super().addSuccess(test)


def run_tests(directory: Path, cache: Path, go: str, race: bool) -> set[str]:
    web = read_json(directory / "manifest.json")["runtime"].get("kind") == "webApp"
    swift = (directory / "Package.swift").is_file()
    gomod = directory / "go.mod"
    if sum((web, swift, gomod.is_file())) != 1:
        raise ValueError("expected exactly one of Package.swift, go.mod or webApp")
    if gomod.is_file():
        module = re.search(r"^module\s+(\S+)", gomod.read_text(), re.MULTILINE)[1]
        args = [go, "test", "-count=1", "-json", *(["-race"] if race else []), "./..."]
        environment = dict(GOCACHE=str(cache / "go-build"), CGO_ENABLED="1")
        ignored = subprocess.check_output([go, "list", "-f", '{{join .IgnoredGoFiles "\\n"}}', "./..."],
                                          cwd=directory, text=True, env={**os.environ, **environment})
        check_go_files(ignored)
        return run_native(args, directory, lambda lines: go_cases(lines, module), **environment)

    tests = directory / "Tests"
    if not tests.is_dir():
        raise ValueError("missing Tests directory")
    if web:
        suite = unittest.defaultTestLoader.discover(str(tests))
        result = unittest.TextTestRunner(resultclass=WebResult, verbosity=2).run(suite)
        if not result.wasSuccessful():
            raise ValueError("webApp tests failed")
        return result.passed

    paths = ["--package-path", str(directory), "--scratch-path", str(cache / "swift")]
    with tempfile.TemporaryDirectory(dir=cache, prefix="results.") as fresh:
        cmd = ["swift", "test", *paths, "--xunit-output", str(Path(fresh) / "test.xml")]
        # Keep native XCTest output on the same pipe as Swift Testing.
        passed = run_native(cmd, directory, lambda lines: swift_cases(lines, Path(fresh)), combined=True,
                            AIBRO_TEST_SCRATCH_ROOT=str(cache / "test-scratch"))
    if directory.name == "attendance":
        # The optional reader also needs an ordinary executable outside SwiftPM's test runner.
        binaries = subprocess.check_output(["swift", "build", *paths, "--show-bin-path"], text=True).strip()
        subprocess.run([str(Path(binaries) / "AttendanceArchiveTestProbe")], check=True, timeout=60)
    return passed


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("slug")
    parser.add_argument("--cache", type=Path, required=True)
    parser.add_argument("--go", default="go")
    parser.add_argument("--race", action="store_true")
    args = parser.parse_args()
    if not SLUG.fullmatch(args.slug):
        parser.error("invalid plugin slug")
    slug = args.slug
    directory = ROOT / "plugins" / slug
    before = fingerprint(ROOT, [slug])
    errors = contract_tool.check([slug])
    if errors:
        raise ValueError("\n".join(errors))
    required = inspect_plugin(directory)
    passed = run_tests(directory, args.cache, args.go, args.race)
    require_passed(required, passed)
    check_inputs(ROOT, [slug], before)
    print(f"verified {slug}: {len(passed)} distinct cases passed, {len(required)} required")


if __name__ == "__main__":
    try:
        main()
    except (OSError, KeyError, ValueError, ValidationError, ElementTree.ParseError, subprocess.SubprocessError) as exc:
        sys.exit(f"plugin tests: {exc}")
