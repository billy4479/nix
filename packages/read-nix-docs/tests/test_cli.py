from __future__ import annotations

import io
import json
import sys
import tempfile
import unittest
from contextlib import redirect_stderr
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "src"))

import read_nix_docs
from read_nix_docs import (
    build_arg_parser,
    load_manual,
    parse_sections,
    run,
    search_sections,
)


class ReadNixDocsTests(unittest.TestCase):
    def setUp(self) -> None:
        self.tempdir = tempfile.TemporaryDirectory()
        self.docs_root = Path(self.tempdir.name)
        self.original_nixpkgs_docs_root = read_nix_docs.NIXPKGS_DOCS_ROOT
        read_nix_docs.NIXPKGS_DOCS_ROOT = self.docs_root
        (self.docs_root / "chapters").mkdir()
        (self.docs_root / "sections").mkdir()
        (self.docs_root / "manual.md.in").write_text(
            "# Manual {#manual}\n"
            "## Version @MANUAL_VERSION@\n"
            "\n"
            "```{=include=} chapters\n"
            "chapters/intro.md\n"
            "```\n",
            encoding="utf-8",
        )
        (self.docs_root / "chapters" / "intro.md").write_text(
            "# Intro {#intro}\n"
            "Intro text about packages.\n"
            "\n"
            "```{=include=} sections\n"
            "../sections/rust.md\n"
            "```\n"
            "\n"
            "## After Rust {#after-rust}\n"
            "Trailing text.\n",
            encoding="utf-8",
        )
        (self.docs_root / "sections" / "rust.md").write_text(
            "## Rust {#rust}\n"
            "Rust build helpers.\n"
            "<!-- source-only comment -->\n"
            "@generated-table@\n"
            "\n"
            "### Cargo hash {#cargo-hash}\n"
            "Use cargoHash for vendored dependencies.\n"
            "\n"
            "```nix\n"
            "# Not a heading {#not-heading}\n"
            "<!-- keep comments in code fences -->\n"
            "@keep-placeholder-in-code@\n"
            "```\n",
            encoding="utf-8",
        )
        (self.docs_root / "generated.md.in").write_text(
            "# Generated Stub {#generated-stub}\nGenerated source fallback.\n",
            encoding="utf-8",
        )

    def tearDown(self) -> None:
        read_nix_docs.NIXPKGS_DOCS_ROOT = self.original_nixpkgs_docs_root
        self.tempdir.cleanup()

    def test_load_manual_expands_local_includes_and_substitutes_version(self) -> None:
        text = "".join(line.text for line in load_manual(self.docs_root))

        self.assertIn("## Version unknown", text)
        self.assertIn("## Rust {#rust}", text)
        self.assertIn("### Cargo hash {#cargo-hash}", text)

    def test_load_manual_falls_back_to_md_in_for_generated_sources(self) -> None:
        (self.docs_root / "manual.md.in").write_text(
            "# Manual {#manual}\n\n```{=include=} chapters\ngenerated.md\n```\n",
            encoding="utf-8",
        )

        text = "".join(line.text for line in load_manual(self.docs_root))

        self.assertIn("# Generated Stub {#generated-stub}", text)

    def test_default_docs_root_prefers_nix_patched_docs_root(self) -> None:
        self.assertEqual(read_nix_docs.default_docs_root(), self.docs_root)

    def test_manual_parser_rejects_docs_root_override(self) -> None:
        with redirect_stderr(io.StringIO()), self.assertRaises(SystemExit):
            build_arg_parser().parse_args(
                ["nixpkgs-manual", "--docs-root", str(self.docs_root), "index"]
            )

    def test_parse_sections_extracts_ids_and_boundaries(self) -> None:
        lines = load_manual(self.docs_root)
        sections = parse_sections(lines)
        ids = [section.id for section in sections]

        self.assertEqual(
            ids,
            ["manual", "version-unknown", "intro", "rust", "cargo-hash", "after-rust"],
        )
        cargo = next(section for section in sections if section.id == "cargo-hash")
        cargo_text = "".join(line.text for line in lines[cargo.start : cargo.end])
        self.assertIn("Use cargoHash", cargo_text)
        self.assertIn("# Not a heading", cargo_text)
        self.assertNotIn("Trailing text", cargo_text)

    def test_search_prefers_matching_sections(self) -> None:
        lines = load_manual(self.docs_root)
        sections = parse_sections(lines)
        results = search_sections(sections, lines, "cargoHash", 5)

        self.assertGreaterEqual(len(results), 1)
        self.assertEqual(results[0][1].id, "cargo-hash")

    def test_search_command_prints_readable_result_blocks(self) -> None:
        stdout = io.StringIO()
        status = run(
            [
                "nixpkgs-manual",
                "search",
                "cargoHash",
                "--limit",
                "1",
            ],
            stdout=stdout,
            stderr=io.StringIO(),
        )

        self.assertEqual(status, 0)
        output = stdout.getvalue()
        self.assertIn("1. Cargo hash", output)
        self.assertIn("   id:     cargo-hash", output)
        self.assertIn("   source: sections/rust.md:6", output)
        self.assertIn("   path:   Intro > Rust > Cargo hash", output)

    def test_index_command_lists_section_ids(self) -> None:
        stdout = io.StringIO()
        status = run(
            ["nixpkgs-manual", "index"],
            stdout=stdout,
            stderr=io.StringIO(),
        )

        self.assertEqual(status, 0)
        self.assertIn("###\tcargo-hash\n", stdout.getvalue())

    def test_index_command_can_list_subsections(self) -> None:
        stdout = io.StringIO()
        status = run(
            [
                "nixpkgs-manual",
                "index",
                "rust",
                "--titles",
            ],
            stdout=stdout,
            stderr=io.StringIO(),
        )

        self.assertEqual(status, 0)
        output = stdout.getvalue()
        self.assertIn("###\tcargo-hash\tCargo hash\n", output)
        self.assertNotIn("after-rust", output)

    def test_index_command_reports_missing_section(self) -> None:
        stderr = io.StringIO()
        status = run(
            [
                "nixpkgs-manual",
                "index",
                "missing-section",
            ],
            stdout=io.StringIO(),
            stderr=stderr,
        )

        self.assertEqual(status, 1)
        self.assertIn("error: section not found: missing-section", stderr.getvalue())

    def test_get_command_prints_section_markdown(self) -> None:
        stdout = io.StringIO()
        status = run(
            [
                "nixpkgs-manual",
                "get",
                "cargo-hash",
            ],
            stdout=stdout,
            stderr=io.StringIO(),
        )

        self.assertEqual(status, 0)
        self.assertIn("### Cargo hash {#cargo-hash}", stdout.getvalue())
        self.assertNotIn("## After Rust", stdout.getvalue())

    def test_get_command_removes_comments_and_unresolved_placeholders(self) -> None:
        stdout = io.StringIO()
        status = run(
            [
                "nixpkgs-manual",
                "get",
                "rust",
            ],
            stdout=stdout,
            stderr=io.StringIO(),
        )

        self.assertEqual(status, 0)
        output = stdout.getvalue()
        self.assertNotIn("source-only comment", output)
        self.assertNotIn("@generated-table@", output)
        self.assertIn("<!-- keep comments in code fences -->", output)
        self.assertIn("@keep-placeholder-in-code@", output)

    def test_load_manual_reads_nav_json_hierarchy_and_release_notes(self) -> None:
        (self.docs_root / "languages-frameworks").mkdir()
        (self.docs_root / "languages-frameworks" / "index.md").write_text(
            "# Languages and frameworks {#chap-language-support}\n\nOverview.\n",
            encoding="utf-8",
        )
        (self.docs_root / "languages-frameworks" / "dart.section.md").write_text(
            "# Dart {#sec-language-dart}\n\n"
            "## Flutter applications {#ssec-dart-flutter}\n\n"
            "Use `buildFlutterApplication` for desktop apps.\n",
            encoding="utf-8",
        )
        (self.docs_root / "release-notes.md").write_text(
            "# Release Notes {#chap-release-notes}\n\n"
            "## Backward Incompatibilities {#sec-incompat}\n\n"
            "flutter note\n",
            encoding="utf-8",
        )
        (self.docs_root / "manual.md.in").write_text(
            "# Nixpkgs Manual {#nixpkgs-manual}\n\n"
            "```{=include=} appendix\n"
            "release-notes.md\n"
            "```\n",
            encoding="utf-8",
        )
        (self.docs_root / "nav.json").write_text(
            json.dumps(
                {
                    "open": [],
                    "items": [
                        {
                            "id": "guides",
                            "label": "Guides",
                            "children": [
                                {
                                    "id": "languages",
                                    "label": "Languages and frameworks",
                                    "children": [
                                        {
                                            "id": "index",
                                            "file": "languages-frameworks/index.md",
                                        },
                                        {
                                            "id": "dart",
                                            "file": "languages-frameworks/dart.section.md",
                                        },
                                    ],
                                }
                            ],
                        },
                        {"collection": "lib-functions.json", "type": "nixdoc"},
                    ],
                }
            ),
            encoding="utf-8",
        )

        lines = load_manual(self.docs_root)
        sections = parse_sections(lines)
        by_id = {section.id: section for section in sections}

        self.assertIn("chap-language-support", by_id)
        self.assertIn("ssec-dart-flutter", by_id)
        self.assertIn("chap-release-notes", by_id)
        self.assertEqual(
            by_id["ssec-dart-flutter"].ancestry,
            ("Guides", "Languages and frameworks", "Dart"),
        )

        stdout = io.StringIO()
        status = run(
            ["nixpkgs-manual", "index", "chap-language-support", "--titles"],
            stdout=stdout,
            stderr=io.StringIO(),
        )
        self.assertEqual(status, 0)
        self.assertIn("sec-language-dart\tDart", stdout.getvalue())
        self.assertIn("ssec-dart-flutter\tFlutter applications", stdout.getvalue())

        get_out = io.StringIO()
        status = run(
            ["nixpkgs-manual", "get", "ssec-dart-flutter"],
            stdout=get_out,
            stderr=io.StringIO(),
        )
        self.assertEqual(status, 0)
        self.assertTrue(
            get_out.getvalue().startswith(
                "## Flutter applications {#ssec-dart-flutter}"
            )
        )

    def test_missing_section_prints_suggestions(self) -> None:
        (self.docs_root / "languages-frameworks").mkdir()
        (self.docs_root / "languages-frameworks" / "index.md").write_text(
            "# Languages and frameworks {#chap-language-support}\n",
            encoding="utf-8",
        )
        (self.docs_root / "nav.json").write_text(
            json.dumps(
                {
                    "items": [
                        {
                            "id": "languages",
                            "file": "languages-frameworks/index.md",
                        }
                    ]
                }
            ),
            encoding="utf-8",
        )

        stderr = io.StringIO()
        status = run(
            ["nixpkgs-manual", "index", "languages-frameworks"],
            stdout=io.StringIO(),
            stderr=stderr,
        )

        self.assertEqual(status, 1)
        self.assertIn("Did you mean:", stderr.getvalue())
        self.assertIn("chap-language-support", stderr.getvalue())

    def test_multi_term_search_prefers_section_matching_all_terms(self) -> None:
        (self.docs_root / "chapters" / "intro.md").write_text(
            "# Long section {#long-section}\n"
            + ("application " * 20)
            + "\n# Specific section {#specific-section}\n"
            "flutter desktop application\n",
            encoding="utf-8",
        )

        lines = load_manual(self.docs_root)
        sections = parse_sections(lines)
        results = search_sections(sections, lines, "flutter application", 5)

        self.assertGreaterEqual(len(results), 1)
        self.assertEqual(results[0][1].id, "specific-section")


if __name__ == "__main__":
    unittest.main()
