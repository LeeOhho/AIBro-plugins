"""Offline regressions for the checks themselves. No app, network or real credentials."""
from __future__ import annotations

import copy
import io
import json
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest
from contextlib import redirect_stderr, redirect_stdout
from unittest.mock import Mock

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts/lib"))
import plugin_quality as quality
import plugin_tests as runner
import registry_tool as registry
import review_fixtures as fixtures
import verify_runtime as runtime


class Boundaries(unittest.TestCase):
    def test_signed_process_must_match_and_reject_unknown_actions(self):
        manifest = {"id": "demo", "version": "1.2.3"}
        handshake = {"pluginID": "demo", "pluginVersion": "1.2.3", "protocolVersion": 1}
        runtime.verify_reply("plugin.handshake", {"result": handshake}, manifest, 1)
        for key in handshake:
            with self.assertRaisesRegex(ValueError, "disagrees"):
                runtime.verify_reply("plugin.handshake", {"result": {**handshake, key: "stale"}}, manifest, 1)
        rejected = {"error": {"code": -32602, "message": "Invalid action"}}
        runtime.verify_reply("page.action", rejected, manifest, 1)
        for reply in ({}, {"result": {"blocks": [1]}}, {**rejected, "result": None},
                      {"error": {"code": -32602, "message": "audit.unsupported"}}):
            with self.assertRaises(ValueError):
                runtime.verify_reply("page.action", reply, manifest, 1)
        with self.assertRaises(ValueError):
            runtime.verify_reply("popover.render", {"result": {"blocks": []}}, manifest, 1)


    def test_review_export_rejects_stale_or_incomplete_documents(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            folder = root / "wire"
            fixtures.prepare(folder)
            for slug in fixtures.SCENARIOS:
                path = root / "plugins" / slug
                path.mkdir(parents=True)
                manifest = {"id": "com.aibro.plugin." + slug, "runtime": {"kind": "executable"}}
                (path / "manifest.json").write_text(json.dumps(manifest))
            old = folder / "usage.json"
            old.write_text('{"blocks":[1]}')
            with self.assertRaisesRegex(ValueError, "fresh"):
                fixtures.prepare(folder)
            with self.assertRaisesRegex(ValueError, "usage-mini.json"):
                fixtures.finish(root, folder, "unverified", list(fixtures.SCENARIOS))
            self.assertFalse((folder / "review.json").exists())
            self.assertEqual(old.read_text(), '{"blocks":[1]}')

    def test_permissions_options_and_defaults_need_corresponding_reasons(self):
        rules = '- 权限 `read` 读取时间。\n- 选项 `quiet` 默认 `false` 由用户选择。\n- 回归 `time` 保留真实时刻。'
        config = {"permissions": [{"kind": "read"}], "optionsSchema": [{"key": "quiet", "defaultValue": False}]}
        self.assertEqual(quality.check_rules(rules, config), {"time"})
        for broken in [rules.replace("`read`", "`write`"), rules.replace("quiet", "old"),
                       rules.replace("false", "true"), rules.replace("false", "0"),
                       rules.replace(" 读取时间。", ""), rules + "\n" + rules, rules.split("- 回归")[0]]:
            with self.assertRaises(ValueError):
                quality.check_rules(broken, config)
        with self.assertRaisesRegex(ValueError, "duplicate"):
            quality.check_rules(rules, dict(config, permissions=config["permissions"] * 2))

    def test_host_owned_actions_and_cross_repository_imports(self):
        quality.check_source(Path("runner.swift"), '// /usr/bin/security\nlet command = "/usr/bin/osascript"')
        for bad in ["SecItemCopyMatching(query)", 'run("/usr/bin/security")', 'run("sudo")',
                    "with administrator privileges", "import CoreLocation", "UNUserNotificationCenter.current()",
                    "WKWebView()", "net.Listen(", "http.ListenAndServe(", "NWListener(",
                    '.package(path: "../other")', 'let url = "/AIBro/Host/Sources"']:
            with self.subTest(source=bad), self.assertRaises(ValueError):
                quality.check_source(Path("Package.swift"), bad)
        with self.assertRaises(ValueError):
            quality.check_source(Path("go.mod"), "replace x => ../other")

    def test_ignore_build_constraints_cannot_hide_quota_windows(self):
        runner.check_go_files("keychain_other.go\n")
        with self.assertRaisesRegex(ValueError, "claude_windows_test"):
            runner.check_go_files("keychain_other.go\nclaude_windows_test.go\n")

    def test_only_successful_scoped_go_events_count(self):
        lines = [json.dumps({"Action": action, "Package": "demo/internal/service", "Test": name})
                 for action, name in [("skip", "TestOne"), ("pass", "TestTwo"), ("fail", "TestThree"), ("pass", "")]]
        with redirect_stderr(io.StringIO()):
            passed = runner.go_cases(lines, "demo")
        self.assertEqual(passed, {"internal/service.TestTwo"})
        with self.assertRaisesRegex(ValueError, "TestOne"):
            runner.require_passed({"internal/service.TestOne"}, passed)

    def test_unlisted_web_destinations_fail_in_either_language(self):
        base = "https://translate.example.com"
        web = {"url": base, "allowedOrigins": [base], "textQueryTemplate": base + "/?text={{text}}"}
        registry.validate_web_destinations(web)
        for key in ("url", "urlEn", "textQueryTemplate", "textQueryTemplateEn"):
            for other in ("https://elsewhere.invalid", base + ".invalid", "https://user@translate.example.com",
                          base + ":8443", "http://translate.example.com"):
                url = other + ("/?text={{text}}" if "Template" in key else "/")
                with self.subTest(key=key, other=other), self.assertRaises(registry.ValidationError):
                    registry.validate_web_destinations(dict(web, **{key: url}))
        for address in ("localhost", "127.0.0.1", "[::1]", "192.168.0.1", "translate.example.com/path"):
            with self.assertRaises(registry.ValidationError):
                registry.validate_web_destinations({"url": "https://" + address, "allowedOrigins": ["https://" + address]})
        for template in (base, base + "/{{text}}?text={{text}}"):
            with self.assertRaises(registry.ValidationError):
                registry.validate_web_destinations(dict(web, textQueryTemplateEn=template))

    def test_web_declarations_match_native_limits_and_local_host_rules(self):
        manifest = quality.read_json(ROOT / "plugins/google-translate/manifest.json")
        for attr, value in (("urlEn", "https://translate.google.com/?" + "a" * 2048),
                            ("popoverWidth", 359), ("popoverHeight", 821), ("popoverWidth", True),
                            ("injectCSS", "文" * 11000), ("injectCSS", "a\0b"), ("examples", [])):
            with self.subTest(attr=attr), self.assertRaises(registry.ValidationError):
                registry.validate_manifest(dict(manifest, webApp=dict(manifest["webApp"], **{attr: value})))
        for host in ("machine.internal", "host.home.arpa", "test.lan"):
            with self.assertRaises(registry.ValidationError):
                registry.web_origin("https://" + host)
        for invalid in ("https://", "https://user@example.org/release", "https://host.local/path",
                        "https://github.com:3000/o/r/releases/download/1/pkg", "https://github.com/o/r/releases/download/1/pkg#bad"):
            with self.assertRaises(registry.ValidationError):
                registry.validate_download_url(invalid)

    def test_public_index_checks_exact_target_and_tolerates_unrelated_releases(self):
        catalog = quality.read_json(ROOT / "registry.json")
        expected = catalog["plugins"][0]
        stale = copy.deepcopy(catalog)
        stale["plugins"][0]["sha256"] = "0" * 64
        other = copy.deepcopy(catalog)
        other["updatedAt"] = "later"
        if len(other["plugins"]) > 1:
            other["plugins"][1]["sha256"] = "1" * 64
        fetch = Mock(side_effect=[OSError(), stale, other, stale, other, other])
        registry.wait_for_public_entry("offline", expected, fetch=fetch, sleep=lambda _: None, attempts=4)
        self.assertEqual(fetch.call_count, 6)
        self.assertEqual(fetch.call_args_list[-2].args[0], "offline")
        self.assertRegex(fetch.call_args_list[-1].args[0], r"^offline\?t=\d+$")
        with self.assertRaisesRegex(registry.ValidationError, "not verified"):
            registry.wait_for_public_entry("offline", expected, fetch=lambda _: stale, attempts=1)


class IsolatedEntrypoints(unittest.TestCase):
    def setUp(self):
        cache = ROOT / ".cache"
        cache.mkdir(exist_ok=True)
        work = tempfile.TemporaryDirectory(dir=cache, prefix="test-quality.")
        self.addCleanup(work.cleanup)
        self.root = Path(work.name)
        for folder in ("contracts", "scripts"):
            shutil.copytree(ROOT / folder, self.root / folder, ignore=shutil.ignore_patterns("__pycache__"))
        for filename in ("AGENTS.md", "registry.json"):
            shutil.copyfile(ROOT / filename, self.root / filename)
        self.plugin = self.root / "plugins/fixture"
        (self.plugin / "Sources").mkdir(parents=True)
        (self.plugin / "Tests").mkdir()
        (self.plugin / "Package.swift").touch()
        (self.plugin / "AGENTS.md").write_text("- 回归 `testReal` 保留用户数据。")
        version = quality.read_json(ROOT / "contracts/host-contract.json")["pluginProtocol"]["version"]
        (self.plugin / "Sources/Hand.swift").write_text(f'let protocolVersion = {version}\nlet pluginVersion = "1.0.0"')
        self.manifest = dict(schemaVersion=1, id="com.aibro.plugin.fixture", name="插件", nameEn="Plugin",
                             version="1.0.0", minHostVersion="1.0.0", summary="说明", summaryEn="Tool",
                             runtime={"kind": "executable", "entry": "bin/aibro-plugin-fixture"}, capabilities=["ui.page"])
        self.save_manifest()
        self.swift = self.root / "swift"
        self.fake_swift("exit 0")
        # No developer credentials, shell hooks or caller's build caches are inherited.
        self.env = {"HOME": str(self.root), "PATH": f"{self.root}:{Path(sys.executable).parent}:/usr/bin:/bin:/usr/sbin:/sbin",
                    "PYTHONDONTWRITEBYTECODE": "1"}

    def fake_swift(self, body):
        self.swift.write_text("#!/bin/bash\n" + body + "\n")
        self.swift.chmod(0o700)

    def save_manifest(self):
        (self.plugin / "manifest.json").write_text(json.dumps(self.manifest))

    def call(self, script, *args, failure=None):
        proc = subprocess.run([self.root / "scripts" / script, *args], cwd=self.root,
                              capture_output=True, text=True, env=self.env, timeout=30)
        if failure:
            self.assertNotEqual(proc.returncode, 0)
            self.assertIn(failure, proc.stderr + proc.stdout)
        else:
            self.assertEqual(proc.returncode, 0, proc.stderr)
        return proc

    def test_retry_of_identical_verified_entry_does_not_rewrite_registry(self):
        index = self.root / "registry.json"
        before = index.read_bytes()
        entry = self.root / "verified.json"
        entry.write_text(json.dumps(json.loads(before)["plugins"][0]))
        with redirect_stdout(io.StringIO()):
            self.assertEqual(registry.main(["merge-entry", "--registry", str(index), "--entry", str(entry)]), 0)
        self.assertEqual(index.read_bytes(), before)

    def test_documented_go_test_must_exist_in_the_linked_file_and_pass(self):
        test = self.plugin / "internal/quote/times_test.go"
        test.parent.mkdir(parents=True)
        test.write_text("func TestWeekly(t *testing.T) {}")
        link = "[TestWeekly](../plugins/fixture/internal/quote/times_test.go)"
        required = quality.documented_go_tests(self.plugin, link)
        self.assertEqual(required, {"internal/quote.TestWeekly"})
        with self.assertRaisesRegex(ValueError, "TestWeekly"):
            runner.require_passed(required, {"other/package.TestWeekly"})
        test.write_text("func TestRenamed(t *testing.T) {}")
        with self.assertRaisesRegex(ValueError, "stale test link"):
            quality.documented_go_tests(self.plugin, link)

    def test_mismatched_handshake_versions_are_rejected_before_build(self):
        path = self.plugin / "Sources/Hand.swift"
        for declaration in ('let pluginVersion = "1.0.1"', '// let pluginVersion = "1.0.0"',
                            'let pluginVersion = "1.0.0"\nlet pluginVersion = "2.0.0"'):
            with self.subTest(declaration=declaration):
                path.write_text(f'let protocolVersion = 1\n{declaration}\n')
                self.call("test-plugin.sh", "fixture", failure="pluginVersion")

    def test_empty_or_missing_swift_tests_are_never_a_build_only_pass(self):
        self.call("test-plugin.sh", "fixture", failure="no test cases passed")
        (self.plugin / "Tests").rmdir()
        self.call("test-plugin.sh", "fixture", failure="missing Tests directory")

    def test_mixed_swift_results_do_not_reuse_old_xml_or_count_skips(self):
        (self.root / "report.xml").write_text(
            '<testsuite><testcase name="other()"/><testcase name="testReal()"><skipped/></testcase></testsuite>')
        with redirect_stdout(io.StringIO()):
            passed = runner.swift_cases(["Test Case '-[Tests.Name testOne]' passed (0.1 seconds)."], self.root)
        self.assertEqual(passed, {"other", "testOne"})
        with self.assertRaisesRegex(ValueError, "testReal"):
            runner.require_passed({"testReal"}, passed)
        (self.root / "report.xml").write_text('<testsuite><testcase name="testReal()"/></testsuite>')
        self.call("test-plugin.sh", "fixture", failure="no test cases passed")

    def test_nonzero_status_and_late_changes_invalidate_real_passes(self):
        passed = """echo "Test Case '-[Tests.Name testReal]' passed (0.1 seconds)." """
        self.fake_swift(passed)
        self.call("test-plugin.sh", "fixture")
        self.fake_swift(passed + "\nexit 17")
        self.call("test-plugin.sh", "fixture", failure="exited with 17")
        self.fake_swift(passed + "\necho changed >> Sources/Hand.swift")
        self.call("test-plugin.sh", "fixture", failure="inputs changed")

    def test_incomplete_catalog_missing_contract_and_unreviewed_changes_block_tests(self):
        self.call("test-plugin.sh", "--all", "fixture", failure="Usage:")
        self.call("test-plugin.sh", "../plugins/fixture", failure="unknown plugin")
        self.call("test-plugin.sh", "--all", failure="published plugin missing")
        (self.root / "plugins/invisible").mkdir()
        self.call("test-plugin.sh", "--all", failure="discovery is incomplete")
        self.manifest["permissions"] = [{"kind": "storage.pluginKV", "reason": "temporary"}]
        self.save_manifest()
        self.call("test-plugin.sh", "fixture", failure="permissions drift")
        contract = self.root / "contracts/host-contract.json"
        data = quality.read_json(contract)
        data["documents"].pop("host-changelog.md")
        contract.write_text(json.dumps(data))
        self.call("test-plugin.sh", "fixture", failure="document list")

    def test_webapp_contract_rejects_unlisted_english_template_before_tests(self):
        self.manifest.update(runtime={"kind": "webApp"}, permissions=[{"kind": "ui.webView", "reason": "web"}],
                             slots={"popoverCard": {}}, webApp={"url": "https://translate.google.com/",
                             "allowedOrigins": ["https://translate.google.com"],
                             "textQueryTemplateEn": "https://elsewhere.invalid/?text={{text}}"})
        self.save_manifest()
        self.call("test-plugin.sh", "fixture", failure="outside allowedOrigins")

    def test_package_rejects_skips_and_never_returns_stale_binary_after_failed_build(self):
        self.call("build-and-package.sh", "fixture", "--skip-tests", failure="forbidden")
        self.call("build-and-package.sh", "fixture", "--tag", "..", failure="invalid release tag")
        # Isolate the release compiler from the unit test runner. A cached binary path
        # is available if the script ignores the failed release compilation.
        (self.root / "scripts/test-plugin.sh").write_text("#!/bin/bash\nexit 0\n")
        self.fake_swift('if [[ "$*" == *--show-bin-path* ]]; then touch "$HOME/path-requested"; echo "$HOME"; exit 0; fi\n'
                        'echo "injected compiler failure" >&2\nexit 19')
        self.call("build-and-package.sh", "fixture", failure="injected compiler failure")
        self.assertFalse((self.root / "path-requested").exists())
        self.assertFalse((self.root / "dist").exists())


if __name__ == "__main__":
    if len(sys.argv) > 1:
        unittest.main(verbosity=2)
    suite = unittest.defaultTestLoader.discover(str(Path(__file__).resolve().parent))
    result = unittest.TextTestRunner(verbosity=2).run(suite)
    if not result.wasSuccessful() or result.testsRun == 0 or result.skipped:
        sys.exit("shared checks must run and pass without skips")
