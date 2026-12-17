#!/usr/bin/env python3
import argparse
import json
import os
import sys
import urllib.error
import urllib.parse
import urllib.request

BASE_URL_ENV = "SEARXNG_BASE_URL"
SAFE_SEARCH_ENV = "SEARXNG_SAFE_SEARCH"
DEFAULT_LIMIT = 10
MAX_LIMIT = 20
MAX_CONTENT_CHARS = 200
REQUEST_TIMEOUT_SECONDS = 30


def positive_int(value: str) -> int:
    try:
        parsed = int(value)
    except ValueError as exc:
        raise argparse.ArgumentTypeError(f"invalid integer: {value!r}") from exc
    if parsed < 1:
        raise argparse.ArgumentTypeError("must be >= 1")
    return parsed


def limit_value(value: str) -> int:
    parsed = positive_int(value)
    if parsed > MAX_LIMIT:
        raise argparse.ArgumentTypeError(f"must be between 1 and {MAX_LIMIT}")
    return parsed


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        prog="searxng",
        description="Search a SearXNG instance.",
    )
    parser.add_argument("query", nargs="+", help="Search query")
    parser.add_argument(
        "-c", "--categories", help="Categories (e.g. general,images,videos)"
    )
    parser.add_argument("-e", "--engines", help="Selected engines (e.g. google,bing)")
    parser.add_argument("-l", "--language", help="Search language (e.g. en, it)")
    parser.add_argument("-p", "--page", type=positive_int, help="Page number")
    parser.add_argument(
        "-t",
        "--time-range",
        choices=("day", "week", "month", "year"),
        help="Time range",
    )
    parser.add_argument(
        "-s",
        "--safe-search",
        type=int,
        choices=(0, 1, 2),
        help="Safe search level (0, 1, 2)",
    )
    parser.add_argument(
        "-n",
        "--limit",
        type=limit_value,
        default=DEFAULT_LIMIT,
        help=f"Maximum number of results to show, 1..{MAX_LIMIT} (default: {DEFAULT_LIMIT})",
    )
    parser.add_argument(
        "-j",
        "--json",
        action="store_true",
        help="Print the JSON response instead of compact text output",
    )
    return parser


def load_config(env: dict[str, str] | None = None) -> tuple[str, int | None]:
    source = os.environ if env is None else env
    base_url = source.get(BASE_URL_ENV, "").strip()
    if not base_url:
        raise ValueError(f"{BASE_URL_ENV} is not set")

    safe_search_raw = source.get(SAFE_SEARCH_ENV, "").strip()
    if not safe_search_raw:
        return base_url, None

    try:
        safe_search = int(safe_search_raw)
    except ValueError as exc:
        raise ValueError(f"{SAFE_SEARCH_ENV} must be 0, 1 or 2") from exc
    if safe_search not in (0, 1, 2):
        raise ValueError(f"{SAFE_SEARCH_ENV} must be 0, 1 or 2")

    return base_url, safe_search


def build_search_url(
    base_url: str,
    args: argparse.Namespace,
    default_safe_search: int | None,
) -> str:
    params: list[tuple[str, str]] = [
        ("q", " ".join(args.query)),
        ("format", "json"),
    ]
    if args.categories:
        params.append(("categories", args.categories))
    if args.engines:
        params.append(("engines", args.engines))
    if args.language:
        params.append(("language", args.language))
    if args.page is not None:
        params.append(("pageno", str(args.page)))
    if args.time_range:
        params.append(("time_range", args.time_range))

    safe_search = (
        args.safe_search if args.safe_search is not None else default_safe_search
    )
    if safe_search is not None:
        params.append(("safesearch", str(safe_search)))

    return f"{base_url.rstrip('/')}/search?{urllib.parse.urlencode(params)}"


def fetch_json(url: str) -> dict:
    request = urllib.request.Request(
        url,
        headers={
            "Accept": "application/json",
            "User-Agent": "searxng-cli",
        },
    )
    with urllib.request.urlopen(request, timeout=REQUEST_TIMEOUT_SECONDS) as response:
        return json.loads(response.read().decode("utf-8"))


def format_compact(data: dict) -> str:
    lines: list[str] = []
    for index, result in enumerate(data.get("results") or [], start=1):
        title = str(result.get("title") or "").strip()
        url = str(result.get("url") or "").strip()
        lines.append(f"{index}. {title}")
        lines.append(f"   {url}")

        score = result.get("score")
        if isinstance(score, (int, float)):
            lines.append(f"   Score: {score:.2f}")

        content = " ".join(str(result.get("content") or "").split())
        if content:
            if len(content) > MAX_CONTENT_CHARS:
                content = f"{content[:MAX_CONTENT_CHARS]}..."
            lines.append(f"   {content}")
        lines.append("")

    suggestions = [str(s) for s in (data.get("suggestions") or []) if s]
    if suggestions:
        lines.append(f"Suggestions: {', '.join(suggestions)}")

    corrections = [str(c) for c in (data.get("corrections") or []) if c]
    if corrections:
        lines.append(f"Corrections: {', '.join(corrections)}")

    return "\n".join(lines).rstrip("\n")


def main(argv: list[str] | None = None) -> int:
    args = build_parser().parse_args(argv)
    try:
        base_url, default_safe_search = load_config()
        url = build_search_url(base_url, args, default_safe_search)
        data = fetch_json(url)
    except urllib.error.HTTPError as exc:
        print(f"Error: HTTP {exc.code} {exc.reason}", file=sys.stderr)
        return 1
    except (ValueError, urllib.error.URLError, json.JSONDecodeError, OSError) as exc:
        print(f"Error: {exc}", file=sys.stderr)
        return 1

    if isinstance(data.get("results"), list):
        data["results"] = data["results"][: args.limit]

    if args.json:
        print(json.dumps(data, indent=2, ensure_ascii=False))
    else:
        output = format_compact(data)
        if output:
            print(output)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
