#!/usr/bin/env python3
import argparse
import json
import os
import re
import sys
import time
import urllib.error
import urllib.parse
import urllib.request

from bs4 import BeautifulSoup

BYPARR_URL_ENV = "BYPARR_URL"
DOMAIN_ENV = "AMAZON_DOMAIN"
DEFAULT_DOMAIN = "amazon.it"
BYPARR_MAX_TIMEOUT_SECONDS = 120
BYPARR_REQUEST_TIMEOUT_SECONDS = 130
SEARCH_ATTEMPTS = 10
PRODUCT_ATTEMPTS = 5
RETRY_DELAY_SECONDS = 1.0
DEFAULT_LIMIT = 10
MAX_LIMIT = 50
ASIN_RE = re.compile(r"^[A-Za-z0-9]{10}$")
DOMAIN_RE = re.compile(r"^amazon(?:\.[a-z]{2,3}){1,2}$")
RATING_RE = re.compile(r"(\d+(?:[.,]\d+)?)\s*(?:out of|su)\s*5", re.IGNORECASE)
ASIN_URL_PATTERNS = (
    re.compile(r"/dp/([A-Za-z0-9]{10})(?:[/?#]|$)"),
    re.compile(r"/gp/product/([A-Za-z0-9]{10})(?:[/?#]|$)"),
    re.compile(r"/gp/aw/d/([A-Za-z0-9]{10})(?:[/?#]|$)"),
    re.compile(r"[?&]asin=([A-Za-z0-9]{10})(?:&|$)"),
)
BLOCK_MARKERS = (
    "/errors/validatecaptcha",
    "/errors_page/validatecaptcha",
    "enter the characters you see below",
    "digita i caratteri",
    "sorry! something went wrong",
    "ci dispiace",
)


class AmazonError(Exception):
    """Raised when Amazon or Byparr fails in a way the user should see."""


class RetryableFetchError(Exception):
    """Raised when talking to Byparr fails temporarily."""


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


def clean_text(value: str) -> str:
    return " ".join(value.split())


def normalize_domain(domain: str) -> str:
    value = domain.strip().lower()
    value = re.sub(r"^https?://", "", value).rstrip("/")
    value = value.removeprefix("www.")
    if not DOMAIN_RE.fullmatch(value):
        raise ValueError(
            f"invalid Amazon domain {domain!r}; expected something like amazon.it or amazon.com"
        )
    return value


def resolve_domain(value: str | None = None, inferred: str | None = None) -> str:
    domain = value or inferred or os.environ.get(DOMAIN_ENV) or DEFAULT_DOMAIN
    return normalize_domain(domain)


def resolve_byparr_url() -> str:
    value = (os.environ.get(BYPARR_URL_ENV) or "").strip().rstrip("/")
    if not value:
        raise ValueError(f"{BYPARR_URL_ENV} is not set")
    return value


def build_search_url(domain: str, query: str, page: int = 1) -> str:
    params: list[tuple[str, str]] = [("k", query)]
    if page > 1:
        params.append(("page", str(page)))
    return (
        f"https://www.{normalize_domain(domain)}/gp/aw/s?"
        f"{urllib.parse.urlencode(params)}"
    )


def build_product_url(domain: str, asin: str) -> str:
    return f"https://www.{normalize_domain(domain)}/gp/aw/d/{asin}"


def parse_product_target(target: str) -> tuple[str, str | None]:
    value = target.strip()
    if ASIN_RE.fullmatch(value):
        return value.upper(), None

    asin = None
    for pattern in ASIN_URL_PATTERNS:
        match = pattern.search(value)
        if match:
            asin = match.group(1).upper()
            break
    if asin is None:
        raise ValueError(f"could not find an ASIN in {target!r}")

    inferred_domain = None
    parsed = urllib.parse.urlsplit(value)
    host = (parsed.hostname or "").lower().removeprefix("www.")
    if host:
        try:
            inferred_domain = normalize_domain(host)
        except ValueError:
            inferred_domain = None
    return asin, inferred_domain


def is_blocked_page(html: str) -> bool:
    lowered = html.lower()
    if any(marker in lowered for marker in BLOCK_MARKERS[:2]):
        return True
    if len(html) < 30_000 and any(marker in lowered for marker in BLOCK_MARKERS[2:]):
        return True
    return bool(
        len(html) < 30_000 and "to discuss automated access to amazon data" in lowered
    )


def fetch_via_byparr(url: str, byparr_url: str) -> dict:
    payload = json.dumps(
        {
            "cmd": "request.get",
            "url": url,
            "max_timeout": BYPARR_MAX_TIMEOUT_SECONDS,
            "block_media": True,
        }
    ).encode("utf-8")
    request = urllib.request.Request(
        f"{byparr_url.rstrip('/')}/v1",
        data=payload,
        headers={
            "Content-Type": "application/json",
            "Accept": "application/json",
        },
        method="POST",
    )
    try:
        with urllib.request.urlopen(
            request, timeout=BYPARR_REQUEST_TIMEOUT_SECONDS
        ) as response:
            data = json.loads(response.read().decode("utf-8"))
    except urllib.error.HTTPError as exc:
        detail = exc.read().decode("utf-8", "replace").strip()
        if len(detail) > 300:
            detail = detail[:300] + "..."
        message = f"Byparr returned HTTP {exc.code}: {detail or exc.reason}"
        if exc.code in (408, 429, 500, 502, 503, 504):
            raise RetryableFetchError(message) from exc
        raise AmazonError(message) from exc
    except (urllib.error.URLError, TimeoutError, OSError) as exc:
        raise RetryableFetchError(f"could not reach Byparr: {exc}") from exc
    except json.JSONDecodeError as exc:
        raise AmazonError(f"Byparr returned invalid JSON: {exc}") from exc

    if not isinstance(data, dict) or data.get("status") != "ok":
        message = data.get("message") if isinstance(data, dict) else None
        raise AmazonError(f"Byparr error: {message or 'unknown error'}")

    solution = data.get("solution")
    if not isinstance(solution, dict):
        raise AmazonError("Byparr returned no solution")
    status = solution.get("status")
    response = solution.get("response")
    if not isinstance(status, int) or not isinstance(response, str):
        raise AmazonError("Byparr returned an incomplete solution")
    return solution


def fetch_page(
    url: str,
    *,
    byparr_url: str,
    attempts: int,
    retry_delay: float = RETRY_DELAY_SECONDS,
) -> tuple[str, str]:
    last_reason = "no request was made"
    consecutive_fetch_errors = 0

    for attempt in range(1, attempts + 1):
        try:
            solution = fetch_via_byparr(url, byparr_url)
        except RetryableFetchError as exc:
            consecutive_fetch_errors += 1
            last_reason = str(exc)
            if consecutive_fetch_errors >= 2:
                raise AmazonError(last_reason) from exc
        else:
            consecutive_fetch_errors = 0
            status = solution["status"]
            html = solution["response"]
            if is_blocked_page(html):
                last_reason = "Amazon returned an anti-bot block page"
            elif status == 429 or status >= 500:
                last_reason = f"Amazon returned HTTP {status}"
            elif status >= 400:
                raise AmazonError(f"Amazon returned HTTP {status} for {url}")
            else:
                final_url = solution.get("url") or url
                return html, str(final_url)

        if attempt < attempts:
            time.sleep(retry_delay)

    raise AmazonError(f"failed after {attempts} attempts: {last_reason}")


def extract_rating(text: str | None) -> str | None:
    if not text:
        return None
    match = RATING_RE.search(text)
    if not match:
        match = re.search(r"\d+[.,]\d+", text)
    if not match:
        return None
    value = match.group(1) if match.re is RATING_RE else match.group(0)
    return value.replace(",", ".")


def extract_parenthesized_number(text: str | None) -> str | None:
    if not text:
        return None
    match = re.search(r"\(([^()]+)\)", text)
    if match:
        return clean_text(match.group(1)) or None
    value = clean_text(text.strip("()"))
    return value or None


def first_text(node, selectors: tuple[str, ...]) -> str | None:
    for selector in selectors:
        element = node.select_one(selector)
        if element:
            text = clean_text(element.get_text(" ", strip=True))
            if text:
                return text
    return None


def parse_search_results(html: str, domain: str) -> list[dict]:
    soup = BeautifulSoup(html, "html.parser")
    results: list[dict] = []
    seen_asins: set[str] = set()

    for card in soup.select('[data-component-type="s-search-result"]'):
        asin = clean_text(str(card.get("data-asin") or "")).upper()
        if not ASIN_RE.fullmatch(asin) or asin in seen_asins:
            continue
        title = first_text(card, ("h2", '[data-cy="title-recipe"]'))
        if not title:
            continue
        seen_asins.add(asin)

        price = first_text(card, (".a-price .a-offscreen",))
        rating_text = first_text(card, ("span.a-icon-alt",))
        if not rating_text:
            aria = card.select_one('[aria-label*="out of 5"]')
            rating_text = str(aria.get("aria-label") or "") if aria else None
        rating = extract_rating(rating_text)

        reviews = None
        for row in card.select(".a-row.a-size-small, .s-underline-text"):
            reviews = extract_parenthesized_number(
                clean_text(row.get_text(" ", strip=True))
            )
            if reviews:
                break

        image_el = card.select_one("img.s-image")
        image = str(image_el.get("src") or "") if image_el else ""

        results.append(
            {
                "position": len(results) + 1,
                "asin": asin,
                "title": title,
                "url": f"https://www.{normalize_domain(domain)}/dp/{asin}",
                "price": price,
                "rating": rating,
                "reviews": reviews,
                "image": image or None,
            }
        )

    return results


def parse_details(soup: BeautifulSoup) -> dict[str, str]:
    details: dict[str, str] = {}

    for row in soup.select("#productOverview_feature_div tr"):
        cells = [clean_text(td.get_text(" ", strip=True)) for td in row.find_all("td")]
        if len(cells) >= 2 and cells[0] and cells[1]:
            details.setdefault(cells[0].rstrip(":"), cells[1])

    for row in soup.select(
        "#productDetails_techSpec_section_1 tr, "
        "#productDetails_detailBullets_sections1 tr, "
        "#prodDetails tr"
    ):
        th = row.find("th")
        td = row.find("td")
        if th and td:
            key = clean_text(th.get_text(" ", strip=True)).rstrip(":")
            value = clean_text(td.get_text(" ", strip=True))
            if key and value:
                details.setdefault(key, value)

    for item in soup.select(
        "#detailBullets_feature_div li, #detailBulletsWrapper_feature_div li"
    ):
        text = clean_text(
            item.get_text(" ", strip=True).replace("\u200e", "").replace("\u200f", "")
        )
        if not text:
            continue
        match = re.match(r"^([^:：]{1,80})\s*[:：]\s*(.+)$", text)
        if match:
            key = clean_text(match.group(1)).rstrip(":")
            value = clean_text(match.group(2))
            if key and value:
                details.setdefault(key, value)

    return details


GALLERY_RE = re.compile(
    r"""['"]colorImages['"]\s*:\s*\{\s*['"]initial['"]\s*:\s*"""
    r"""A\.\$\.parseJSON\(\s*(['"])(.*?)\1\s*\)""",
    re.DOTALL,
)


def parse_images(soup: BeautifulSoup) -> list[str]:
    images: list[str] = []

    def add(value: object) -> None:
        if not isinstance(value, str):
            return
        url = value.strip()
        if url and url not in images:
            images.append(url)

    for script in soup.find_all("script"):
        text = script.string or ""
        if "colorImages" not in text:
            continue
        match = GALLERY_RE.search(text)
        if not match:
            continue
        try:
            gallery = json.loads(match.group(2))
        except json.JSONDecodeError:
            continue
        if isinstance(gallery, list):
            for item in gallery:
                if isinstance(item, dict):
                    add(item.get("hiRes") or item.get("large"))

    has_gallery = bool(images)
    landing = soup.select_one("#landingImage") or soup.select_one(
        "#main-image-container img"
    )
    if landing:
        hires = landing.get("data-old-hires")
        if hires:
            add(hires)
        elif not has_gallery:
            add(landing.get("src") or landing.get("data-src"))

    if not has_gallery:
        for figure in soup.select("#altImages img"):
            src = figure.get("src") or figure.get("data-old-hires")
            if src and "play-icon-overlay" not in str(src):
                add(src)

    return images


def parse_product(html: str, asin: str, domain: str) -> dict:
    soup = BeautifulSoup(html, "html.parser")
    title = first_text(soup, ("#productTitle", "#title span"))
    if not title:
        if is_blocked_page(html):
            raise AmazonError("Amazon returned an anti-bot block page")
        raise AmazonError(f"could not find product details for {asin}")

    brand = first_text(soup, ("#bylineInfo",))
    if brand:
        brand = re.sub(r"^Visit the\s+", "", brand)
        brand = re.sub(r"\s+Store$", "", brand)

    price = first_text(
        soup,
        (
            "#corePrice_feature_div .a-price .a-offscreen",
            "#corePriceDisplay_desktop_feature_div .a-price .a-offscreen",
            "#apex_desktop .a-price .a-offscreen",
            "#price_inside_buybox",
            "#priceblock_ourprice",
            "#priceblock_dealprice",
            "#priceblock_saleprice",
            "#price .a-offscreen",
            ".a-price .a-offscreen",
        ),
    )

    rating_container = soup.select_one("#acrPopover")
    rating_attr = str(rating_container.get("title") or "") if rating_container else ""
    rating = extract_rating(
        rating_attr or first_text(soup, ("#acrPopover", "#averageCustomerReviews"))
    )

    reviews_element = soup.select_one("#acrCustomerReviewText")
    reviews = extract_parenthesized_number(
        reviews_element.get_text(" ", strip=True) if reviews_element else None
    )

    availability = first_text(soup, ("#availability", "#availability_feature_div"))
    seller = first_text(soup, ("#sellerProfileTriggerId", "#merchant-info"))

    features: list[str] = []
    for item in soup.select("#feature-bullets li"):
        text = clean_text(item.get_text(" ", strip=True))
        if not text:
            continue
        if text.lower() in ("show more", "mostra altro"):
            continue
        features.append(text)

    description_node = soup.select_one(
        "#productDescription, #productDescription_feature_div"
    )
    description = (
        clean_text(description_node.get_text(" ", strip=True))
        if description_node
        else None
    )

    images = parse_images(soup)
    image = images[0] if images else None

    return {
        "asin": asin.upper(),
        "domain": normalize_domain(domain),
        "url": f"https://www.{normalize_domain(domain)}/dp/{asin.upper()}",
        "title": title,
        "brand": brand,
        "price": price,
        "rating": rating,
        "reviews": reviews,
        "availability": availability,
        "seller": seller,
        "details": parse_details(soup),
        "features": features,
        "description": description,
        "image": image,
        "images": images,
    }


def select_product_fields(
    product: dict,
    *,
    include_features: bool = False,
    include_description: bool = False,
    include_images: bool = False,
) -> dict:
    keys = (
        "asin",
        "domain",
        "url",
        "title",
        "brand",
        "price",
        "rating",
        "reviews",
        "availability",
        "seller",
        "details",
    )
    selected = {key: product.get(key) for key in keys}
    if include_features:
        selected["features"] = product.get("features") or []
    if include_description:
        selected["description"] = product.get("description")
    selected["image"] = product.get("image")
    if include_images:
        selected["images"] = product.get("images") or []
    return selected


def format_search(payload: dict) -> str:
    results = payload.get("results") or []
    if not results:
        return "No results."

    lines: list[str] = []
    for result in results:
        lines.append(f"{result['position']}. {result['title']}")
        meta = [f"ASIN {result['asin']}"]
        if result.get("price"):
            meta.append(str(result["price"]))
        if result.get("rating"):
            rating = f"{result['rating']}/5"
            if result.get("reviews"):
                rating += f" ({result['reviews']} reviews)"
            meta.append(rating)
        elif result.get("reviews"):
            meta.append(f"({result['reviews']} reviews)")
        lines.append("   " + " | ".join(meta))
        lines.append(f"   {result['url']}")
        lines.append("")
    return "\n".join(lines).rstrip("\n")


def format_product(product: dict) -> str:
    lines = [
        f"Title: {product['title']}",
        f"ASIN: {product['asin']}",
        f"URL: {product['url']}",
    ]
    for key, label in (
        ("brand", "Brand"),
        ("price", "Price"),
        ("availability", "Availability"),
        ("seller", "Seller"),
    ):
        if product.get(key):
            lines.append(f"{label}: {product[key]}")
    if product.get("rating"):
        lines.append(f"Rating: {product['rating']}/5")
    if product.get("reviews"):
        lines.append(f"Reviews: {product['reviews']}")
    if product.get("details"):
        lines.append("Details:")
        for key, value in product["details"].items():
            lines.append(f"  {key}: {value}")
    if product.get("features"):
        lines.append("Features:")
        for feature in product["features"]:
            lines.append(f"  - {feature}")
    if product.get("description"):
        lines.append(f"Description: {product['description']}")
    if product.get("images"):
        lines.append("Images:")
        for image in product["images"]:
            lines.append(f"  {image}")
    elif product.get("image"):
        lines.append(f"Image: {product['image']}")
    return "\n".join(lines)


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        prog="amazon-cli",
        description="Search Amazon and read product pages through Byparr.",
    )
    subcommands = parser.add_subparsers(dest="command", required=True)

    search = subcommands.add_parser("search", help="Search Amazon for products")
    search.add_argument("query", nargs="+", help="Search query")
    search.add_argument(
        "-d",
        "--domain",
        help=f"Amazon domain (default: ${DOMAIN_ENV} or {DEFAULT_DOMAIN})",
    )
    search.add_argument(
        "-n",
        "--limit",
        type=limit_value,
        default=DEFAULT_LIMIT,
        help=f"Maximum number of results to show, 1..{MAX_LIMIT} (default: {DEFAULT_LIMIT})",
    )
    search.add_argument(
        "-p", "--page", type=positive_int, default=1, help="Result page number"
    )
    search.add_argument(
        "-j",
        "--json",
        action="store_true",
        help="Print JSON instead of compact text output",
    )

    product = subcommands.add_parser(
        "product", help="Show details for an Amazon product"
    )
    product.add_argument("target", help="ASIN or Amazon product URL")
    product.add_argument(
        "-d",
        "--domain",
        help=f"Amazon domain (default: from URL, ${DOMAIN_ENV} or {DEFAULT_DOMAIN})",
    )
    product.add_argument(
        "--features",
        action="store_true",
        help="Include long product features/bullet points",
    )
    product.add_argument(
        "--description",
        action="store_true",
        help="Include long product description",
    )
    product.add_argument(
        "--images",
        action="store_true",
        help="Include all product image URLs",
    )
    product.add_argument(
        "-j",
        "--json",
        action="store_true",
        help="Print JSON instead of compact text output",
    )

    return parser


def main(argv: list[str] | None = None) -> int:
    args = build_parser().parse_args(argv)
    try:
        byparr_url = resolve_byparr_url()
        if args.command == "search":
            domain = resolve_domain(args.domain)
            query = " ".join(args.query)
            url = build_search_url(domain, query, args.page)
            html, _ = fetch_page(url, byparr_url=byparr_url, attempts=SEARCH_ATTEMPTS)
            results = parse_search_results(html, domain)[: args.limit]
            payload = {
                "query": query,
                "domain": domain,
                "page": args.page,
                "count": len(results),
                "results": results,
            }
            if args.json:
                print(json.dumps(payload, indent=2, ensure_ascii=False))
            else:
                print(format_search(payload))
            return 0

        if args.command == "product":
            asin, inferred_domain = parse_product_target(args.target)
            domain = (
                normalize_domain(args.domain)
                if args.domain
                else resolve_domain(inferred=inferred_domain)
            )
            url = build_product_url(domain, asin)
            html, _ = fetch_page(url, byparr_url=byparr_url, attempts=PRODUCT_ATTEMPTS)
            product = parse_product(html, asin, domain)
            payload = select_product_fields(
                product,
                include_features=args.features,
                include_description=args.description,
                include_images=args.images,
            )
            if args.json:
                print(json.dumps(payload, indent=2, ensure_ascii=False))
            else:
                print(format_product(payload))
            return 0
    except (AmazonError, ValueError) as exc:
        print(f"Error: {exc}", file=sys.stderr)
        return 1
    return 1


if __name__ == "__main__":
    raise SystemExit(main())
