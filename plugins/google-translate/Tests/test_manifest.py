
"""Exercise both language variants of the packaged declaration without a network."""
import json
import runpy
from pathlib import Path
import subprocess
import sys
import unittest
from urllib.parse import parse_qs, quote, urlsplit


ROOT = Path(__file__).resolve().parents[1]
MANIFEST = json.loads((ROOT / "manifest.json").read_text(encoding="utf-8"))
WEB = MANIFEST["webApp"]
LANGUAGES = (("", "en", "zh-CN"), ("En", "zh-CN", "en"))


class TranslationTests(unittest.TestCase):
    def test_draft_and_destinations(self):
        self.assertCountEqual(WEB["allowedOrigins"], ["https://translate.google.com", "https://translate.google.com.hk"])
        for suffix, source, target in LANGUAGES:
            url = urlsplit(WEB["url" + suffix])
            self.assertEqual((url.scheme, url.netloc, url.path, url.fragment), ("https", "translate.google.com", "/", ""))
            self.assertEqual(parse_qs(url.query, keep_blank_values=True, strict_parsing=True),
                             {"sl": [source], "tl": [target], "hl": [target], "op": ["translate"]})

    def test_explicit_text_round_trip(self):
        for suffix, _, _ in LANGUAGES:
            initial = urlsplit(WEB["url" + suffix])
            template = WEB["textQueryTemplate" + suffix]
            self.assertEqual(template.count("{{text}}"), 1)
            for text in ("多行\nx?y&sl=attacker#p%2B+ =/📝", "文" * 4000):
                request = urlsplit(template.replace("{{text}}", quote(text, safe="")))
                self.assertEqual(request._replace(query=""), initial._replace(query=""))
                expected = dict(parse_qs(initial.query), text=[text])
                self.assertEqual(parse_qs(request.query, keep_blank_values=True, strict_parsing=True), expected)

    def test_result_can_be_selected_without_an_extra_source_or_clipboard_prompt(self):
        self.assertEqual(MANIFEST["acceptsContent"], ["text"])
        css = WEB["injectCSS"]
        for phrase in ("⌘⇧V", "翻译剪贴板", "for clipboard"):
            self.assertNotIn(phrase, css)
        self.assertIn("user-select:text", css)
        self.assertIn("c-wiz.rm1UF", css)
        for suffix, _, _ in LANGUAGES:
            template = WEB["textQueryTemplate" + suffix]
            limit = 65536
            def url_size(sample):
                url = template.replace("{{text}}", quote(sample, safe=""))
                return len(url.encode("ascii"))
            self.assertLessEqual(url_size("文" * 4000), limit)
            self.assertGreater(url_size("👨‍👩‍👧‍👦" * 1500), limit)

    def test_translation_result_selectors_and_two_directions(self):
        css = WEB["injectCSS"]
        for result in ("ryNqvb", "lRu31"):
            self.assertIn(f"c-wiz.sciAJc .{result}", css)
        for suffix, source, target in LANGUAGES:
            url = urlsplit(WEB["textQueryTemplate" + suffix])
            self.assertEqual((url.scheme, url.netloc, url.path, url.fragment),
                             ("https", "translate.google.com", "/", ""))
            self.assertEqual(parse_qs(url.query, strict_parsing=True),
                             {"sl": [source], "tl": [target], "hl": [target], "op": ["translate"], "text": ["{{text}}"]})

    def test_manifest_only(self):
        self.assertEqual(MANIFEST["runtime"], {"kind": "webApp"})
        self.assertEqual(MANIFEST["capabilities"], ["ui.webView"])
        self.assertEqual([p["kind"] for p in MANIFEST["permissions"]], ["ui.webView"])
        self.assertEqual(WEB["popoverWidth"], 380)
        self.assertEqual(WEB["popoverHeight"], 367)

    def test_css_is_current(self):
        subprocess.run([sys.executable, str(ROOT / "scripts/sync_css.py"), "--check"], check=True)

    def test_styles_reject_external_resources_and_invalid_structure(self):
        css = runpy.run_path(str(ROOT / "scripts/sync_css.py"))
        for text in (".x{a:\0}", ".x{a:(})", ".x[role{color:inherit}", ".x{background:image-set('https://example.com/1.png' 1x)}",
                     ".x{cursor:URL (https://example.com/1.png)}"):
            with self.subTest(text=text):
                self.assertTrue(css["lint_css"](text))
        self.assertEqual(css["lint_css"]('[role="menuitem"]{content:"[)";margin:calc(1px + 2px)}'), [])
