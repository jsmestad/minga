#!/usr/bin/env python3
"""Unit tests for scripts/check_site_links.py."""

from __future__ import annotations

import importlib.util
from pathlib import Path
import tempfile
import unittest

SCRIPT_PATH = Path(__file__).resolve().parents[2] / "scripts" / "check_site_links.py"
SPEC = importlib.util.spec_from_file_location("check_site_links", SCRIPT_PATH)
assert SPEC is not None and SPEC.loader is not None
check_site_links = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(check_site_links)


def write_valid_bundle(root: Path) -> None:
    (root / "assets").mkdir(parents=True, exist_ok=True)
    (root / "docs").mkdir(parents=True, exist_ok=True)

    (root / "assets" / "logo.svg").write_text("<svg></svg>\n", encoding="utf-8")
    (root / "index.html").write_text(
        """<!DOCTYPE html>
<html>
<head>
  <meta name="robots" content="index, follow">
</head>
<body>
  <img src="/assets/logo.svg" alt="logo">
  <a href="/docs/">Docs</a>
  <a href="/docs/getting-started.html#install">Install</a>
  <a href="https://github.com/getminga/minga">GitHub</a>
</body>
</html>
""",
        encoding="utf-8",
    )
    (root / "_headers").write_text(
        """/*
  X-Content-Type-Options: nosniff
""",
        encoding="utf-8",
    )
    (root / "_redirects").write_text(
        "/getting-started.html /docs/getting-started.html 301\n",
        encoding="utf-8",
    )
    (root / "robots.txt").write_text("User-agent: *\nAllow: /\n\nSitemap: https://mingacode.dev/sitemap.xml\n", encoding="utf-8")
    (root / "docs" / "index.html").write_text(
        "<!DOCTYPE html><html><body>Redirect</body></html>\n",
        encoding="utf-8",
    )
    (root / "docs" / "reference.html").write_text(
        '<!DOCTYPE html><html><body><a href="/" class="sidebar-projectName">Minga</a></body></html>\n',
        encoding="utf-8",
    )
    (root / "docs" / "getting-started.html").write_text(
        exdoc_extras_page('<h2 id="install">Install</h2><a href="reference.html">Reference</a>'),
        encoding="utf-8",
    )
    (root / "docs" / "getting-started.md").write_text("# Getting started\n", encoding="utf-8")


def exdoc_extras_page(body: str) -> str:
    """An ExDoc extras page: it loads the hexdocs-only docs_config.js and links to its own markdown copy."""
    return (
        '<!DOCTYPE html><html><head><script src="docs_config.js"></script></head><body>'
        f'<main class="content page-extra" id="main" data-type="extras">{body}'
        '<a href="getting-started.md">View markdown</a></main></body></html>\n'
    )


class CheckSiteLinksTest(unittest.TestCase):
    def test_valid_bundle_passes(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            write_valid_bundle(root)
            self.assertEqual(check_site_links.verify_site_bundle(root), [])

    def test_broken_docs_link_fails(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            write_valid_bundle(root)
            (root / "index.html").write_text(
                '<a href="/docs/nonexistent.html">Bad</a>',
                encoding="utf-8",
            )
            errors = check_site_links.verify_site_bundle(root)
            self.assertTrue(any("/docs/nonexistent.html" in e for e in errors), errors)

    def test_broken_anchor_fails(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            write_valid_bundle(root)
            (root / "index.html").write_text(
                '<a href="/docs/getting-started.html#missing">Bad</a>',
                encoding="utf-8",
            )
            errors = check_site_links.verify_site_bundle(root)
            self.assertTrue(any("#missing" in e for e in errors), errors)

    def test_broken_redirect_destination_fails(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            write_valid_bundle(root)
            (root / "_redirects").write_text("/old.html /docs/missing.html 301\n", encoding="utf-8")
            errors = check_site_links.verify_site_bundle(root)
            self.assertTrue(any("/docs/missing.html" in e for e in errors), errors)

    def test_malformed_headers_fails(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            write_valid_bundle(root)
            (root / "_headers").write_text("  X-Orphan: true\n", encoding="utf-8")
            errors = check_site_links.verify_site_bundle(root)
            self.assertTrue(any("before any path rule" in e for e in errors), errors)

    def test_missing_exdoc_home_link_fails(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            write_valid_bundle(root)
            (root / "docs" / "reference.html").write_text(
                '<html><body><a href="reference.html">Minga</a></body></html>',
                encoding="utf-8",
            )
            errors = check_site_links.verify_site_bundle(root)
            self.assertTrue(any("missing ExDoc home link" in e for e in errors), errors)

    def test_extensionless_html_routes_and_redirects_pass(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            write_valid_bundle(root)
            (root / "why-minga.html").write_text(
                '<!DOCTYPE html><html><head></head>'
                '<body><h2 id="the-beam">Why the BEAM</h2><a href="/">Home</a></body></html>\n',
                encoding="utf-8",
            )
            (root / "index.html").write_text(
                '<!DOCTYPE html><html><head></head>'
                '<body><a href="/why-minga">Why Minga</a><a href="/why-minga#the-beam">BEAM</a></body></html>\n',
                encoding="utf-8",
            )
            (root / "_redirects").write_text(
                "/for-ai-coders.html /why-minga 301\n/docs/for-ai-coders.html /why-minga 301\n",
                encoding="utf-8",
            )
            self.assertEqual(check_site_links.verify_site_bundle(root), [])

    def test_broken_extensionless_anchor_fails(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            write_valid_bundle(root)
            (root / "why-minga.html").write_text(
                '<!DOCTYPE html><html><head></head>'
                '<body><h2 id="the-beam">Why the BEAM</h2></body></html>\n',
                encoding="utf-8",
            )
            (root / "index.html").write_text(
                '<!DOCTYPE html><html><head></head>'
                '<body><a href="/why-minga#missing">Bad</a></body></html>\n',
                encoding="utf-8",
            )
            errors = check_site_links.verify_site_bundle(root)
            self.assertTrue(any("#missing" in e for e in errors), errors)

    def test_exdoc_extras_link_to_unpublished_markdown_fails(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            write_valid_bundle(root)
            (root / "docs" / "0006-the-spine.html").write_text(
                exdoc_extras_page('<a href="../design/keys.md">keys</a>'),
                encoding="utf-8",
            )
            errors = check_site_links.verify_site_bundle(root)
            self.assertTrue(
                any("0006-the-spine.html" in e and "unpublished markdown link '../design/keys.md'" in e for e in errors),
                errors,
            )

    def test_exdoc_extras_markdown_link_cannot_resolve_to_another_pages_copy(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            write_valid_bundle(root)
            (root / "docs" / "design.html").write_text(
                exdoc_extras_page('<a href="getting-started.md">guide</a>'),
                encoding="utf-8",
            )
            errors = check_site_links.verify_site_bundle(root)
            self.assertTrue(any("design.html" in e and "unpublished markdown link" in e for e in errors), errors)

    def test_exdoc_extras_broken_link_and_anchor_fail(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            write_valid_bundle(root)
            (root / "docs" / "design.html").write_text(
                exdoc_extras_page(
                    '<a href="design-marks/">marks</a><img src="marks/twist-head.svg">'
                    '<a href="getting-started.html#missing">install</a>'
                ),
                encoding="utf-8",
            )
            errors = check_site_links.verify_site_bundle(root)
            self.assertTrue(any("broken href target 'design-marks/'" in e for e in errors), errors)
            self.assertTrue(any("broken src target 'marks/twist-head.svg'" in e for e in errors), errors)
            self.assertTrue(any("design.html" in e and "#missing" in e for e in errors), errors)

    def test_exdoc_module_pages_are_not_checked(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            write_valid_bundle(root)
            (root / "docs" / "Minga.API.html").write_text(
                '<!DOCTYPE html><html><body><main class="content" id="main" data-type="modules">'
                '<a href="#missing/1">missing</a><a href="Minga.Gone.html">gone</a></main></body></html>\n',
                encoding="utf-8",
            )
            self.assertEqual(check_site_links.verify_site_bundle(root), [])

    def test_x_robots_tag_noindex_on_any_rule_fails(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            write_valid_bundle(root)
            (root / "_headers").write_text(
                "/*\n  X-Content-Type-Options: nosniff\n\n/learn/*\n  X-Robots-Tag: noindex, nofollow\n",
                encoding="utf-8",
            )
            errors = check_site_links.verify_site_bundle(root)
            self.assertTrue(any("'/learn/*'" in e and "X-Robots-Tag" in e for e in errors), errors)

    def test_robots_txt_disallowing_everything_for_all_agents_fails(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            write_valid_bundle(root)
            (root / "robots.txt").write_text(
                "User-agent: Googlebot\nUser-agent: *\nDisallow: /\n\nSitemap: https://mingacode.dev/sitemap.xml\n",
                encoding="utf-8",
            )
            errors = check_site_links.verify_site_bundle(root)
            self.assertTrue(any("Disallow: /" in e for e in errors), errors)

    def test_robots_txt_disallow_for_one_crawler_or_one_path_passes(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            write_valid_bundle(root)
            (root / "robots.txt").write_text(
                "User-agent: BadBot\nDisallow: /\n\nUser-agent: *\nDisallow: /private/\n\n"
                "Sitemap: https://mingacode.dev/sitemap.xml\n",
                encoding="utf-8",
            )
            self.assertEqual(check_site_links.verify_site_bundle(root), [])

    def test_robots_txt_without_sitemap_fails(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            write_valid_bundle(root)
            (root / "robots.txt").write_text(
                "User-agent: *\nAllow: /\n# Sitemap: https://mingacode.dev/sitemap.xml\n",
                encoding="utf-8",
            )
            errors = check_site_links.verify_site_bundle(root)
            self.assertTrue(any("missing 'Sitemap: https://mingacode.dev/sitemap.xml'" in e for e in errors), errors)

    def test_robots_meta_noindex_on_site_page_fails(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            write_valid_bundle(root)
            (root / "learn").mkdir()
            (root / "learn" / "index.html").write_text(
                '<!DOCTYPE html><html><head><meta name="ROBOTS" content="NoIndex, nofollow"></head>'
                '<body><a href="/">Home</a></body></html>\n',
                encoding="utf-8",
            )
            errors = check_site_links.verify_site_bundle(root)
            self.assertTrue(any(e.startswith("learn/index.html") and "noindex" in e for e in errors), errors)

    def test_robots_meta_under_docs_is_not_checked(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            write_valid_bundle(root)
            (root / "docs" / "404.html").write_text(
                '<!DOCTYPE html><html><head><meta name="robots" content="noindex"></head><body></body></html>\n',
                encoding="utf-8",
            )
            self.assertEqual(check_site_links.verify_site_bundle(root), [])


if __name__ == "__main__":
    unittest.main()
