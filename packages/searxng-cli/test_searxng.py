import io
import json
import unittest
from contextlib import redirect_stderr, redirect_stdout
from unittest import mock

import searxng


class SearxngCliTest(unittest.TestCase):
    def test_load_config_valid(self) -> None:
        self.assertEqual(
            searxng.load_config(
                {
                    "SEARXNG_BASE_URL": "https://searxng.example.com/",
                    "SEARXNG_SAFE_SEARCH": "0",
                }
            ),
            ("https://searxng.example.com/", 0),
        )
        self.assertEqual(
            searxng.load_config({"SEARXNG_BASE_URL": "https://searxng.example.com"}),
            ("https://searxng.example.com", None),
        )

    def test_load_config_errors(self) -> None:
        with self.assertRaises(ValueError):
            searxng.load_config({})
        with self.assertRaises(ValueError):
            searxng.load_config(
                {
                    "SEARXNG_BASE_URL": "https://searxng.example.com",
                    "SEARXNG_SAFE_SEARCH": "3",
                }
            )
        with self.assertRaises(ValueError):
            searxng.load_config(
                {
                    "SEARXNG_BASE_URL": "https://searxng.example.com",
                    "SEARXNG_SAFE_SEARCH": "off",
                }
            )

    def test_build_search_url(self) -> None:
        args = searxng.build_parser().parse_args(
            [
                "-c",
                "general,it",
                "-e",
                "duckduckgo",
                "-l",
                "en",
                "-p",
                "2",
                "-t",
                "week",
                "nixos",
                "flakes",
            ]
        )
        url = searxng.build_search_url("https://searxng.example.com/", args, 1)
        self.assertEqual(
            url,
            "https://searxng.example.com/search?"
            "q=nixos+flakes&format=json&categories=general%2Cit"
            "&engines=duckduckgo&language=en&pageno=2&time_range=week&safesearch=1",
        )

    def test_cli_safe_search_overrides_env(self) -> None:
        args = searxng.build_parser().parse_args(["-s", "2", "nixos"])
        url = searxng.build_search_url("https://searxng.example.com", args, 0)
        self.assertIn("safesearch=2", url)

    def test_limit_validation(self) -> None:
        for bad in ("0", "21", "-1", "abc"):
            with self.assertRaises(SystemExit), redirect_stderr(io.StringIO()):
                searxng.build_parser().parse_args(["-n", bad, "nixos"])

    def test_format_compact_truncates_content(self) -> None:
        long_content = "word " * 60
        output = searxng.format_compact(
            {
                "results": [
                    {
                        "title": "NixOS",
                        "url": "https://nixos.org/",
                        "score": 1.5,
                        "content": f"  {long_content}\n  ",
                    }
                ],
                "suggestions": ["nix", "nixos"],
                "corrections": ["nix os"],
            }
        )
        lines = output.splitlines()
        self.assertEqual(lines[0], "1. NixOS")
        self.assertEqual(lines[1], "   https://nixos.org/")
        self.assertEqual(lines[2], "   Score: 1.50")
        self.assertTrue(lines[3].startswith("   word "))
        self.assertTrue(lines[3].endswith("..."))
        self.assertEqual(len(lines[3]), 3 + searxng.MAX_CONTENT_CHARS + 3)
        self.assertIn("Suggestions: nix, nixos", lines)
        self.assertIn("Corrections: nix os", lines)

    def test_main_limits_json_results(self) -> None:
        sample = {
            "query": "nixos",
            "results": [
                {"title": "One", "url": "https://one.example", "score": 2.0},
                {"title": "Two", "url": "https://two.example", "score": 1.0},
            ],
        }
        stdout = io.StringIO()
        with (
            mock.patch.dict(
                searxng.os.environ,
                {"SEARXNG_BASE_URL": "https://searxng.example.com"},
                clear=True,
            ),
            mock.patch.object(searxng, "fetch_json", return_value=sample),
            redirect_stdout(stdout),
        ):
            code = searxng.main(["-n", "1", "--json", "nixos"])

        self.assertEqual(code, 0)
        parsed = json.loads(stdout.getvalue())
        self.assertEqual(len(parsed["results"]), 1)
        self.assertEqual(parsed["results"][0]["title"], "One")


if __name__ == "__main__":
    unittest.main()
