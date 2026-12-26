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
DOMAIN_ENV = "ALIEXPRESS_DOMAIN"
DEFAULT_DOMAIN = "aliexpress.com"
BYPARR_MAX_TIMEOUT_SECONDS = 120
BYPARR_REQUEST_TIMEOUT_SECONDS = 130
SEARCH_ATTEMPTS = 10
PRODUCT_ATTEMPTS = 5
RETRY_DELAY_SECONDS = 1.0
DEFAULT_LIMIT = 10
MAX_LIMIT = 50
ITEM_ID_RE = re.compile(r"^\d{8,16}$")
DOMAIN_RE = re.compile(r"^(?:[a-z]{2,3}\.)?aliexpress\.(?:com|us)$")
ITEM_URL_PATTERNS = (
    re.compile(r"/item/(\d{8,16})\.html(?:[/?#]|$)"),
    re.compile(r"/i/(\d{8,16})\.html(?:[/?#]|$)"),
    re.compile(r"/item/(\d{8,16})(?:[/?#]|$)"),
    re.compile(r"[?&]productIds=(\d{8,16})(?::|&|$)"),
    re.compile(r"x_object_id%3A(\d{8,16})", re.IGNORECASE),
)
BLOCK_MARKERS = (
    "_____tmd_____",
    "x5secdata",
    "/punish",
    "punish?",
    "captcha",
    "unusual traffic",
    "security verification",
    "slide to verify",
)
RATING_RE = re.compile(r"(\d+(?:[.,]\d+)?)")
SELLER_RE = re.compile(
    r"(?:venduto da|sold by|verkauft von|vendu par|vendido por|"
    r"verkocht door|sprzedawca|продавец)\s*:?\s+(.+?)(?:\.\s|\.$|$)",
    re.IGNORECASE,
)
BRAND_KEYS = {
    "brand",
    "brand name",
    "marca",
    "marque",
    "marke",
    "merk",
    "märke",
    "бренд",
    "品牌",
    "ブランド",
    "브랜드",
}


class AliexpressError(Exception):
    """Raised when AliExpress or Byparr fails in a way the user should see."""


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
    for char in ("\ufeff", "\u200b", "\u200e", "\u200f"):
        value = value.replace(char, "")
    return " ".join(value.split())


def normalize_domain(domain: str) -> str:
    value = domain.strip().lower()
    value = re.sub(r"^https?://", "", value).rstrip("/")
    value = value.removeprefix("www.")
    if not DOMAIN_RE.fullmatch(value):
        raise ValueError(
            f"invalid AliExpress domain {domain!r}; "
            "expected something like aliexpress.com or it.aliexpress.com"
        )
    return value


def site_host(domain: str) -> str:
    normalized = normalize_domain(domain)
    if re.match(r"^[a-z]{2,3}\.", normalized):
        return normalized
    return f"www.{normalized}"


def resolve_domain(value: str | None = None, inferred: str | None = None) -> str:
    domain = value or inferred or os.environ.get(DOMAIN_ENV) or DEFAULT_DOMAIN
    return normalize_domain(domain)


def resolve_byparr_url() -> str:
    value = (os.environ.get(BYPARR_URL_ENV) or "").strip().rstrip("/")
    if not value:
        raise ValueError(f"{BYPARR_URL_ENV} is not set")
    return value


def build_search_url(domain: str, query: str, page: int = 1) -> str:
    slug = " ".join(query.split()).replace(" ", "-")
    slug = urllib.parse.quote(slug, safe="")
    url = f"https://{site_host(domain)}/w/wholesale-{slug}.html"
    if page > 1:
        url += f"?page={page}"
    return url


def build_product_url(domain: str, item_id: str) -> str:
    return f"https://{site_host(domain)}/item/{item_id}.html"


def parse_product_target(target: str) -> tuple[str, str | None]:
    value = target.strip()
    if ITEM_ID_RE.fullmatch(value):
        return value, None

    item_id = None
    for pattern in ITEM_URL_PATTERNS:
        match = pattern.search(value)
        if match:
            item_id = match.group(1)
            break
    if item_id is None:
        raise ValueError(f"could not find an item ID in {target!r}")

    inferred_domain = None
    parsed = urllib.parse.urlsplit(value)
    host = (parsed.hostname or "").lower()
    if host:
        try:
            inferred_domain = normalize_domain(host)
        except ValueError:
            inferred_domain = None
    return item_id, inferred_domain


def is_blocked_page(html: str) -> bool:
    if len(html) >= 30_000:
        return False
    lowered = html.lower()
    return any(marker in lowered for marker in BLOCK_MARKERS)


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
        raise AliexpressError(message) from exc
    except (urllib.error.URLError, TimeoutError, OSError) as exc:
        raise RetryableFetchError(f"could not reach Byparr: {exc}") from exc
    except json.JSONDecodeError as exc:
        raise AliexpressError(f"Byparr returned invalid JSON: {exc}") from exc

    if not isinstance(data, dict) or data.get("status") != "ok":
        message = data.get("message") if isinstance(data, dict) else None
        raise AliexpressError(f"Byparr error: {message or 'unknown error'}")

    solution = data.get("solution")
    if not isinstance(solution, dict):
        raise AliexpressError("Byparr returned no solution")
    status = solution.get("status")
    response = solution.get("response")
    if not isinstance(status, int) or not isinstance(response, str):
        raise AliexpressError("Byparr returned an incomplete solution")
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
                raise AliexpressError(last_reason) from exc
        else:
            consecutive_fetch_errors = 0
            status = solution["status"]
            html = solution["response"]
            if is_blocked_page(html):
                last_reason = "AliExpress returned an anti-bot block page"
            elif status == 429 or status >= 500:
                last_reason = f"AliExpress returned HTTP {status}"
            elif status >= 400:
                raise AliexpressError(f"AliExpress returned HTTP {status} for {url}")
            else:
                final_url = solution.get("url") or url
                return html, str(final_url)

        if attempt < attempts:
            time.sleep(retry_delay)

    raise AliexpressError(f"failed after {attempts} attempts: {last_reason}")


def normalize_url(value: str | None) -> str | None:
    if not isinstance(value, str):
        return None
    url = value.strip()
    if not url:
        return None
    if url.startswith("//"):
        return f"https:{url}"
    return url


def extract_rating(value: object) -> str | None:
    if value is None:
        return None
    match = RATING_RE.search(str(value))
    if not match:
        return None
    return match.group(1).replace(",", ".")


def clean_review_count(value: str | None) -> str | None:
    if not value:
        return None
    text = clean_text(value).strip()
    if text.startswith("(") and text.endswith(")"):
        text = text[1:-1].strip()
    text = re.sub(r"^\+\s*", "", text)
    return clean_text(text) or None


def first_text(node, selectors: tuple[str, ...]) -> str | None:
    for selector in selectors:
        element = node.select_one(selector)
        if element:
            text = clean_text(element.get_text(" ", strip=True))
            if text:
                return text
    return None


def unique_texts(node) -> list[str]:
    values: list[str] = []
    for value in node.stripped_strings:
        text = clean_text(value)
        if text and text not in values:
            values.append(text)
    return values


def card_price(card) -> str | None:
    element = card.select_one('[class*="new--price-sale--"]') or card.select_one(
        '[class*="price-sale--"]'
    )
    if not element:
        return None
    values = unique_texts(element)
    if not values:
        return None
    return " - ".join(values)


def extract_item_id(href: str) -> str | None:
    for pattern in ITEM_URL_PATTERNS:
        match = pattern.search(href)
        if match:
            return match.group(1)
    return None


def parse_search_results(html: str, domain: str) -> list[dict]:
    soup = BeautifulSoup(html, "html.parser")
    results: list[dict] = []
    seen_ids: set[str] = set()

    for card in soup.select('[class*="search-item-card-wrapper"]'):
        anchor = card.select_one(
            'a[href*="/item/"], a[href*="productIds="], a[href*="x_object_id"]'
        )
        if not anchor:
            continue
        item_id = extract_item_id(str(anchor.get("href") or ""))
        if not item_id or item_id in seen_ids:
            continue

        title = first_text(card, ("h3", '[class*="new--titleText--"]'))
        if not title:
            image_alt = card.select_one("img[alt]")
            if image_alt:
                title = clean_text(str(image_alt.get("alt") or ""))
        if not title:
            continue
        seen_ids.add(item_id)

        price = card_price(card)
        rating_text = first_text(
            card,
            (
                '[class*="starRating--"]',
                '[class*="new--starRating--"]',
                '[class*="starScore--"]',
            ),
        )
        rating = extract_rating(rating_text)

        reviews_text = first_text(
            card,
            (
                '[class*="evalNumber--"]',
                '[class*="new--evalNumber--"]',
            ),
        )
        reviews = clean_review_count(reviews_text)
        sold = first_text(card, ('[class*="new--trade--"]', '[class*="trade--"]'))

        image_el = card.select_one("img")
        image = None
        if image_el:
            image = normalize_url(
                str(
                    image_el.get("src")
                    or image_el.get("data-src")
                    or image_el.get("data-lazy-src")
                    or ""
                )
            )

        results.append(
            {
                "position": len(results) + 1,
                "item_id": item_id,
                "title": title,
                "url": build_product_url(domain, item_id),
                "price": price,
                "rating": rating,
                "reviews": reviews,
                "sold": sold,
                "image": image,
            }
        )

    return results


def extract_dc_data(html: str) -> dict:
    marker = "window._d_c_.DCData ="
    index = html.find(marker)
    if index < 0:
        return {}
    start = html.find("{", index + len(marker))
    if start < 0:
        return {}
    try:
        data, _ = json.JSONDecoder().raw_decode(html[start:])
    except json.JSONDecodeError:
        return {}
    return data if isinstance(data, dict) else {}


def parse_structured_data(soup: BeautifulSoup) -> dict:
    for script in soup.find_all("script", attrs={"type": "application/ld+json"}):
        raw = script.string or script.get_text() or ""
        try:
            data = json.loads(raw)
        except json.JSONDecodeError:
            continue
        items = data if isinstance(data, list) else [data]
        expanded: list[object] = []
        for item in items:
            if isinstance(item, dict) and isinstance(item.get("@graph"), list):
                expanded.extend(item["@graph"])
            else:
                expanded.append(item)
        for item in expanded:
            if isinstance(item, dict) and item.get("@type") == "Product":
                return item
    return {}


def structured_offer(product: dict) -> dict:
    offers = product.get("offers")
    if isinstance(offers, list):
        for offer in offers:
            if isinstance(offer, dict):
                return offer
        return {}
    if isinstance(offers, dict):
        return offers
    return {}


def strip_aliexpress_suffix(title: str) -> str:
    cleaned = re.sub(r"\s+-\s+AliExpress(?:\s+\d+)?\s*$", "", title)
    return clean_text(cleaned)


def parse_details(soup: BeautifulSoup) -> dict[str, str]:
    details: dict[str, str] = {}
    section = soup.select_one("#nav-specification") or soup.select_one(
        '[data-pl="product-specs"]'
    )
    if not section:
        return details

    for prop in section.select('[class*="specification--prop--"]'):
        title_el = prop.select_one('[class*="specification--title--"]')
        desc_el = prop.select_one('[class*="specification--desc--"]')
        if not title_el or not desc_el:
            continue
        key = clean_text(title_el.get_text(" ", strip=True)).rstrip(":")
        value = clean_text(desc_el.get_text(" ", strip=True))
        if key and value:
            details.setdefault(key, value)

    return details


def extract_brand(details: dict[str, str]) -> str | None:
    for key, value in details.items():
        if key.strip().lower() in BRAND_KEYS:
            return value
    return None


def extract_seller(soup: BeautifulSoup) -> str | None:
    for node in soup.select('[class*="remind--msg--"]'):
        text = clean_text(node.get_text(" ", strip=True))
        match = SELLER_RE.search(text)
        if match:
            seller = clean_text(match.group(1)).rstrip(".")
            if seller:
                return seller

    link = soup.select_one('a[href*="shoprenderview"]')
    if link:
        seller = clean_text(link.get_text(" ", strip=True))
        if seller:
            return seller
    return None


def extract_images(soup: BeautifulSoup, product: dict, html: str) -> list[str]:
    images: list[str] = []

    def add(value: object) -> None:
        url = normalize_url(value if isinstance(value, str) else None)
        if url and url not in images:
            images.append(url)

    dc_data = extract_dc_data(html)
    for value in dc_data.get("imagePathList") or []:
        add(value)

    if not images:
        structured_images = product.get("image")
        if isinstance(structured_images, list):
            for value in structured_images:
                add(value)
        else:
            add(structured_images)

    if not images:
        for img in soup.select(
            '[class*="images--multiImage--"] img, [class*="images--item--"]'
        ):
            add(img.get("src") or img.get("data-src"))

    return images


def parse_product(html: str, item_id: str, domain: str) -> dict:
    soup = BeautifulSoup(html, "html.parser")
    structured = parse_structured_data(soup)

    h1 = soup.find("h1")
    title = clean_text(h1.get_text(" ", strip=True)) if h1 else None
    if not title:
        structured_name = structured.get("name")
        if isinstance(structured_name, str):
            title = strip_aliexpress_suffix(structured_name) or None
    if not title:
        meta_title = soup.select_one('meta[property="og:title"]')
        if meta_title and meta_title.get("content"):
            title = strip_aliexpress_suffix(str(meta_title["content"])) or None
    if not title:
        if is_blocked_page(html):
            raise AliexpressError("AliExpress returned an anti-bot block page")
        raise AliexpressError(f"could not find product details for {item_id}")

    details = parse_details(soup)
    brand = extract_brand(details)

    price = first_text(soup, ('[class*="price-default--current--"]',))
    offer = structured_offer(structured)
    if not price:
        offer_price = offer.get("price")
        currency = offer.get("priceCurrency")
        if offer_price is not None:
            price = " ".join(
                str(part) for part in (offer_price, currency) if part is not None
            )

    rating_data = structured.get("aggregateRating")
    rating = None
    reviews = None
    if isinstance(rating_data, dict):
        rating = extract_rating(rating_data.get("ratingValue"))
        review_count = rating_data.get("reviewCount")
        if review_count is not None:
            reviews = clean_review_count(str(review_count))

    if rating is None:
        rating_node = soup.select_one(
            '#nav-review [class*="rating--"], #nav-review strong'
        )
        if rating_node:
            rating = extract_rating(rating_node.get_text(" ", strip=True))
    if reviews is None:
        review_heading = soup.select_one("#nav-review")
        if review_heading:
            match = re.search(
                r"\((\d[\d.,]*)\)", review_heading.get_text(" ", strip=True)
            )
            if match:
                reviews = match.group(1)

    availability = None
    availability_raw = offer.get("availability")
    if isinstance(availability_raw, str) and availability_raw:
        availability = availability_raw.rstrip("/").rsplit("/", 1)[-1]

    description = structured.get("description")
    if not isinstance(description, str) or not description.strip():
        meta_description = soup.select_one('meta[name="description"]')
        if meta_description:
            description = meta_description.get("content")
    if isinstance(description, str):
        description = clean_text(description) or None
    else:
        description = None

    images = extract_images(soup, structured, html)

    return {
        "item_id": item_id,
        "domain": normalize_domain(domain),
        "url": build_product_url(domain, item_id),
        "title": title,
        "brand": brand,
        "price": price,
        "availability": availability,
        "rating": rating,
        "reviews": reviews,
        "seller": extract_seller(soup),
        "details": details,
        "description": description,
        "image": images[0] if images else None,
        "images": images,
    }


def select_product_fields(
    product: dict,
    *,
    include_description: bool = False,
    include_images: bool = False,
) -> dict:
    keys = (
        "item_id",
        "domain",
        "url",
        "title",
        "brand",
        "price",
        "availability",
        "rating",
        "reviews",
        "seller",
        "details",
    )
    selected = {key: product.get(key) for key in keys}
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
        meta = [f"Item {result['item_id']}"]
        if result.get("price"):
            meta.append(str(result["price"]))
        if result.get("rating"):
            rating = f"{result['rating']}/5"
            if result.get("reviews"):
                rating += f" ({result['reviews']} reviews)"
            meta.append(rating)
        elif result.get("reviews"):
            meta.append(f"({result['reviews']} reviews)")
        if result.get("sold"):
            meta.append(str(result["sold"]))
        lines.append("   " + " | ".join(meta))
        lines.append(f"   {result['url']}")
        lines.append("")
    return "\n".join(lines).rstrip("\n")


def format_product(product: dict) -> str:
    lines = [
        f"Title: {product['title']}",
        f"Item ID: {product['item_id']}",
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
        prog="aliexpress-cli",
        description="Search AliExpress and read product pages through Byparr.",
    )
    subcommands = parser.add_subparsers(dest="command", required=True)

    search = subcommands.add_parser("search", help="Search AliExpress for products")
    search.add_argument("query", nargs="+", help="Search query")
    search.add_argument(
        "-d",
        "--domain",
        help=f"AliExpress domain (default: ${DOMAIN_ENV} or {DEFAULT_DOMAIN})",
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
        "product", help="Show details for an AliExpress product"
    )
    product.add_argument("target", help="Item ID or AliExpress product URL")
    product.add_argument(
        "-d",
        "--domain",
        help=f"AliExpress domain (default: from URL, ${DOMAIN_ENV} or {DEFAULT_DOMAIN})",
    )
    product.add_argument(
        "--description",
        action="store_true",
        help="Include product description",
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
            item_id, inferred_domain = parse_product_target(args.target)
            domain = (
                normalize_domain(args.domain)
                if args.domain
                else resolve_domain(inferred=inferred_domain)
            )
            url = build_product_url(domain, item_id)
            html, _ = fetch_page(url, byparr_url=byparr_url, attempts=PRODUCT_ATTEMPTS)
            product = parse_product(html, item_id, domain)
            payload = select_product_fields(
                product,
                include_description=args.description,
                include_images=args.images,
            )
            if args.json:
                print(json.dumps(payload, indent=2, ensure_ascii=False))
            else:
                print(format_product(payload))
            return 0
    except (AliexpressError, ValueError) as exc:
        print(f"Error: {exc}", file=sys.stderr)
        return 1
    return 1


if __name__ == "__main__":
    raise SystemExit(main())
