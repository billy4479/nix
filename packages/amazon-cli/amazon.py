#!/usr/bin/env python3
import argparse
import gzip
import json
import os
import re
import sys
import tempfile
import time
import urllib.error
import urllib.parse
import urllib.request
import zlib
from collections.abc import Callable
from pathlib import Path

from bs4 import BeautifulSoup

BYPARR_URL_ENV = "BYPARR_URL"
DOMAIN_ENV = "AMAZON_DOMAIN"
CACHE_DIR_ENV = "AMAZON_CLI_CACHE_DIR"
DEFAULT_DOMAIN = "amazon.it"
BYPARR_MAX_TIMEOUT_SECONDS = 120
BYPARR_REQUEST_TIMEOUT_SECONDS = 130
DIRECT_REQUEST_TIMEOUT_SECONDS = 30
SESSION_TTL_SECONDS = 20 * 60
SEARCH_ATTEMPTS = 4
PRODUCT_ATTEMPTS = 4
RETRY_DELAY_SECONDS = 1.0
MAX_RETRY_DELAY_SECONDS = 8.0
DEFAULT_LIMIT = 10
MAX_LIMIT = 50
DEFAULT_USER_AGENT = (
    "Mozilla/5.0 (Windows NT 10.0; Win64; x64; rv:136.0) Gecko/20100101 Firefox/136.0"
)
ACCEPT_LANGUAGES = {
    "amazon.it": "it-IT,it;q=0.9,en-US;q=0.8,en;q=0.7",
    "amazon.de": "de-DE,de;q=0.9,en-US;q=0.8,en;q=0.7",
    "amazon.fr": "fr-FR,fr;q=0.9,en-US;q=0.8,en;q=0.7",
    "amazon.es": "es-ES,es;q=0.9,en-US;q=0.8,en;q=0.7",
    "amazon.co.uk": "en-GB,en;q=0.9",
    "amazon.com": "en-US,en;q=0.9",
    "amazon.co.jp": "ja-JP,ja;q=0.9,en;q=0.8",
}
ASIN_RE = re.compile(r"^[A-Za-z0-9]{10}$")
DOMAIN_RE = re.compile(r"^amazon(?:\.[a-z]{2,3}){1,2}$")
RATING_RE = re.compile(
    r"(\d+(?:[.,]\d+)?)\s*(?:out of|su|von|sur|de(?:\s+un\s+máximo\s+de)?)\s*5",
    re.IGNORECASE,
)
REVIEW_COUNT_RE = re.compile(r"^\d[\d.,]*(?:\s*[KkMm])?\+?$")
PARENTHESIZED_REVIEW_RE = re.compile(r"\((\d[\d.,]*(?:\s*[KkMm])?\+?)\)")
LEADING_REVIEW_RE = re.compile(r"\b(\d[\d.,]*(?:\s*[KkMm])?\+?)\b")
ASIN_URL_PATTERNS = (
    re.compile(r"/dp/([A-Za-z0-9]{10})(?:[/?#]|$)"),
    re.compile(r"/gp/product/([A-Za-z0-9]{10})(?:[/?#]|$)"),
    re.compile(r"/gp/aw/d/([A-Za-z0-9]{10})(?:[/?#]|$)"),
    re.compile(r"[?&]asin=([A-Za-z0-9]{10})(?:&|$)"),
)
UNCONDITIONAL_BLOCK_MARKERS = (
    "/errors/validatecaptcha",
    "/errors_page/validatecaptcha",
    "opfcaptcha",
    "window.gokuprops",
)
SMALL_PAGE_BLOCK_MARKERS = (
    "enter the characters you see below",
    "type the characters you see",
    "digita i caratteri",
    "sorry! something went wrong",
    "ci dispiace",
    "es tut uns leid",
    "nous sommes désolés",
    "lo sentimos",
    "click the button below to continue shopping",
    "continua a fare acquisti",
    "weiter einkaufen",
    "robot check",
    "controllo robot",
    "to discuss automated access to amazon data",
    "awswaf",
)
SMALL_PAGE_LIMIT = 50_000


class AmazonError(Exception):
    """Raised when Amazon or Byparr fails in a way the user should see."""


class RetryableFetchError(Exception):
    """Raised when talking to Byparr fails temporarily."""


class DirectNetworkError(Exception):
    """Raised when direct HTTP cannot reach Amazon."""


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


def resolve_cache_dir() -> Path:
    override = (os.environ.get(CACHE_DIR_ENV) or "").strip()
    if override:
        return Path(override)
    xdg_cache = (os.environ.get("XDG_CACHE_HOME") or "").strip()
    base = Path(xdg_cache) if xdg_cache else Path.home() / ".cache"
    return base / "amazon-cli"


def session_cache_path(domain: str) -> Path:
    return resolve_cache_dir() / f"session-{normalize_domain(domain)}.json"


def load_cached_session(domain: str, *, now: float | None = None) -> dict | None:
    path = session_cache_path(domain)
    try:
        data = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError):
        return None
    if not isinstance(data, dict):
        return None
    fetched_at = data.get("fetched_at")
    user_agent = data.get("user_agent")
    cookies = data.get("cookies")
    if (
        not isinstance(fetched_at, (int, float))
        or not isinstance(user_agent, str)
        or not user_agent.strip()
        or not isinstance(cookies, dict)
        or not cookies
    ):
        return None
    current = time.time() if now is None else now
    if current - float(fetched_at) >= SESSION_TTL_SECONDS:
        return None
    clean_cookies = {
        str(k): str(v)
        for k, v in cookies.items()
        if isinstance(k, str) and v is not None
    }
    if not clean_cookies:
        return None
    return {
        "user_agent": user_agent.strip(),
        "cookies": clean_cookies,
        "fetched_at": float(fetched_at),
    }


def save_cached_session(domain: str, session: dict) -> None:
    path = session_cache_path(domain)
    try:
        path.parent.mkdir(parents=True, exist_ok=True)
        fd, tmp_name = tempfile.mkstemp(
            prefix=".session-", suffix=".tmp", dir=str(path.parent)
        )
        try:
            os.chmod(tmp_name, 0o600)
            with os.fdopen(fd, "w", encoding="utf-8") as handle:
                json.dump(session, handle)
            os.replace(tmp_name, path)
        except Exception:
            try:
                os.unlink(tmp_name)
            except OSError:
                pass
            raise
    except OSError:
        return


def clear_cached_session(domain: str) -> None:
    try:
        session_cache_path(domain).unlink(missing_ok=True)
    except OSError:
        return


def build_search_url(domain: str, query: str, page: int = 1) -> str:
    params: list[tuple[str, str]] = [("k", query)]
    if page > 1:
        params.append(("page", str(page)))
    return f"https://www.{normalize_domain(domain)}/s?{urllib.parse.urlencode(params)}"


def build_product_url(domain: str, asin: str) -> str:
    return f"https://www.{normalize_domain(domain)}/dp/{asin}"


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
    if any(marker in lowered for marker in UNCONDITIONAL_BLOCK_MARKERS):
        return True
    if len(html) < SMALL_PAGE_LIMIT and any(
        marker in lowered for marker in SMALL_PAGE_BLOCK_MARKERS
    ):
        return True
    return False


def validate_search_html(html: str) -> str | None:
    if 'data-component-type="s-search-result"' in html or "s-search-result" in html:
        return None
    if 'id="search"' in html or "s-main-slot" in html:
        return None
    return "Amazon returned an incomplete search page"


def validate_product_html(html: str) -> str | None:
    if 'id="productTitle"' in html or 'id="title"' in html:
        return None
    return "Amazon returned an incomplete product page"


def fetch_via_byparr(
    url: str, byparr_url: str, *, return_only_cookies: bool = False
) -> dict:
    body: dict[str, object] = {
        "cmd": "request.get",
        "url": url,
        "maxTimeout": BYPARR_MAX_TIMEOUT_SECONDS,
        "blockMedia": True,
    }
    if return_only_cookies:
        body["returnOnlyCookies"] = True
    payload = json.dumps(body).encode("utf-8")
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
    if not isinstance(status, int):
        raise AmazonError("Byparr returned an incomplete solution")
    if return_only_cookies:
        if not isinstance(solution.get("cookies"), list):
            raise AmazonError("Byparr returned no cookies")
    else:
        if not isinstance(solution.get("response"), str):
            raise AmazonError("Byparr returned an incomplete solution")
    return solution


def bootstrap_session(domain: str, byparr_url: str) -> dict:
    normalized = normalize_domain(domain)
    solution = fetch_via_byparr(
        f"https://www.{normalized}/", byparr_url, return_only_cookies=True
    )
    status = solution["status"]
    if status >= 400:
        raise RetryableFetchError(
            f"Amazon homepage returned HTTP {status} during session bootstrap"
        )
    cookies: dict[str, str] = {}
    for cookie in solution.get("cookies") or []:
        if isinstance(cookie, dict):
            name = cookie.get("name")
            value = cookie.get("value")
            if isinstance(name, str) and name and isinstance(value, str):
                cookies[name] = value
    if not cookies:
        raise RetryableFetchError("Amazon homepage returned no session cookies")
    user_agent = solution.get("userAgent")
    if not isinstance(user_agent, str) or not user_agent.strip():
        user_agent = DEFAULT_USER_AGENT
    session = {
        "user_agent": user_agent.strip(),
        "cookies": cookies,
        "fetched_at": time.time(),
    }
    save_cached_session(normalized, session)
    return session


def _decode_response_body(raw: bytes, encoding: str | None) -> str:
    enc = (encoding or "").lower().strip()
    if enc == "gzip":
        try:
            raw = gzip.decompress(raw)
        except OSError:
            pass
    elif enc == "deflate":
        try:
            raw = zlib.decompress(raw)
        except zlib.error:
            try:
                raw = zlib.decompress(raw, -zlib.MAX_WBITS)
            except zlib.error:
                pass
    return raw.decode("utf-8", "replace")


def _extract_set_cookies(headers) -> dict[str, str]:
    updated: dict[str, str] = {}
    if not headers or not hasattr(headers, "get_all"):
        return updated
    for header in headers.get_all("Set-Cookie") or []:
        pair = header.split(";", 1)[0].strip()
        if "=" not in pair:
            continue
        name, value = pair.split("=", 1)
        name = name.strip()
        if name and value != "-":
            updated[name] = value.strip()
    return updated


def fetch_direct(
    url: str, session: dict, domain: str
) -> tuple[int, str, str, dict[str, str]]:
    normalized = normalize_domain(domain)
    cookie_header = "; ".join(
        f"{name}={value}" for name, value in session["cookies"].items()
    )
    request = urllib.request.Request(
        url,
        headers={
            "User-Agent": session["user_agent"],
            "Accept": "text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8",
            "Accept-Language": ACCEPT_LANGUAGES.get(normalized, "en-US,en;q=0.9"),
            "Accept-Encoding": "gzip, deflate",
            "Cookie": cookie_header,
            "Upgrade-Insecure-Requests": "1",
        },
        method="GET",
    )
    try:
        with urllib.request.urlopen(
            request, timeout=DIRECT_REQUEST_TIMEOUT_SECONDS
        ) as response:
            html = _decode_response_body(
                response.read(), response.headers.get("Content-Encoding")
            )
            final_url = response.geturl() or url
            updated_cookies = _extract_set_cookies(response.headers)
            return int(response.status), html, str(final_url), updated_cookies
    except urllib.error.HTTPError as exc:
        html = _decode_response_body(
            exc.read(), exc.headers.get("Content-Encoding") if exc.headers else None
        )
        final_url = exc.geturl() or url
        return int(exc.code), html, str(final_url), {}
    except (urllib.error.URLError, TimeoutError, OSError) as exc:
        raise DirectNetworkError(f"could not reach Amazon directly: {exc}") from exc


def _check_response(
    status: int,
    html: str,
    url: str,
    validator: Callable[[str], str | None] | None,
) -> str | None:
    if is_blocked_page(html):
        return "Amazon returned an anti-bot block page"
    if status == 429 or status >= 500:
        return f"Amazon returned HTTP {status}"
    if status >= 400:
        raise AmazonError(f"Amazon returned HTTP {status} for {url}")
    if validator is not None:
        return validator(html)
    return None


def _retry_sleep_seconds(attempt: int, retry_delay: float) -> float:
    if retry_delay <= 0:
        return 0.0
    return min(retry_delay * (2 ** (attempt - 1)), MAX_RETRY_DELAY_SECONDS)


def fetch_page(
    url: str,
    *,
    domain: str,
    byparr_url: str,
    attempts: int,
    retry_delay: float = RETRY_DELAY_SECONDS,
    validator: Callable[[str], str | None] | None = None,
) -> tuple[str, str]:
    normalized = normalize_domain(domain)
    last_reason = "no request was made"
    consecutive_byparr_errors = 0
    direct_available = True
    session = load_cached_session(normalized)

    for attempt in range(1, attempts + 1):
        use_byparr_fallback = not direct_available or (
            attempts > 1 and attempt == attempts and session is None
        )

        if not use_byparr_fallback:
            try:
                if session is None:
                    session = bootstrap_session(normalized, byparr_url)
                    consecutive_byparr_errors = 0
                status, html, final_url, updated_cookies = fetch_direct(
                    url, session, normalized
                )
            except RetryableFetchError as exc:
                consecutive_byparr_errors += 1
                last_reason = str(exc)
                if consecutive_byparr_errors >= 2:
                    raise AmazonError(last_reason) from exc
            except DirectNetworkError as exc:
                direct_available = False
                last_reason = str(exc)
                use_byparr_fallback = True
            else:
                reason = _check_response(status, html, url, validator)
                if reason is None:
                    if updated_cookies:
                        session["cookies"].update(updated_cookies)
                        save_cached_session(normalized, session)
                    return html, final_url
                last_reason = reason
                clear_cached_session(normalized)
                session = None

        if use_byparr_fallback:
            try:
                solution = fetch_via_byparr(url, byparr_url)
            except RetryableFetchError as exc:
                consecutive_byparr_errors += 1
                last_reason = str(exc)
                if consecutive_byparr_errors >= 2:
                    raise AmazonError(last_reason) from exc
            else:
                consecutive_byparr_errors = 0
                status = solution["status"]
                html = solution["response"]
                reason = _check_response(status, html, url, validator)
                if reason is None:
                    final_url = solution.get("url") or url
                    return html, str(final_url)
                last_reason = reason

        if attempt < attempts:
            delay = _retry_sleep_seconds(attempt, retry_delay)
            if delay > 0:
                time.sleep(delay)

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


def extract_review_count(
    text: str | None, *, require_parentheses: bool = False
) -> str | None:
    if not text:
        return None
    cleaned = clean_text(text)
    if not cleaned:
        return None
    match = PARENTHESIZED_REVIEW_RE.search(cleaned)
    if match:
        return clean_text(match.group(1)) or None
    if require_parentheses:
        return None
    stripped = cleaned.strip("()")
    if REVIEW_COUNT_RE.fullmatch(stripped):
        return stripped
    lead = LEADING_REVIEW_RE.search(cleaned)
    if lead:
        return lead.group(1)
    return None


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
            for aria in card.select("[aria-label]"):
                label = str(aria.get("aria-label") or "")
                if RATING_RE.search(label):
                    rating_text = label
                    break
        rating = extract_rating(rating_text)

        reviews = None
        reviews_block = card.select_one('[data-cy="reviews-block"]')
        if reviews_block is not None:
            reviews = extract_review_count(
                reviews_block.get_text(" ", strip=True), require_parentheses=True
            )
            if not reviews:
                for el in reviews_block.select(
                    'a[href*="#customerReviews"], .s-underline-text'
                ):
                    text = clean_text(el.get_text(" ", strip=True)).strip("()")
                    if REVIEW_COUNT_RE.fullmatch(text):
                        reviews = text
                        break
        if not reviews:
            for row in card.select(".a-row.a-size-small, .s-underline-text"):
                text = clean_text(row.get_text(" ", strip=True))
                reviews = extract_review_count(text, require_parentheses=True)
                if not reviews and REVIEW_COUNT_RE.fullmatch(text.strip("()")):
                    reviews = text.strip("()")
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
        text = clean_text(item.get_text(" ", strip=True))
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


def clean_brand(value: str | None) -> str | None:
    if not value:
        return None
    brand = clean_text(value)
    brand = re.sub(
        r"^(?:Visit the|Visita lo Store di|Besuche den|Visiter la boutique|Visita la tienda de)\s+",
        "",
        brand,
        flags=re.IGNORECASE,
    )
    brand = re.sub(
        r"^(?:Brand|Marca|Marke|Marque)\s*:\s*", "", brand, flags=re.IGNORECASE
    )
    brand = re.sub(r"[\s-]+Store$", "", brand, flags=re.IGNORECASE)
    return clean_text(brand) or None


def parse_product(html: str, asin: str, domain: str) -> dict:
    soup = BeautifulSoup(html, "html.parser")
    title = first_text(soup, ("#productTitle", "#title span"))
    if not title:
        if is_blocked_page(html):
            raise AmazonError("Amazon returned an anti-bot block page")
        raise AmazonError(f"could not find product details for {asin}")

    brand = clean_brand(first_text(soup, ("#bylineInfo",)))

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
    reviews = extract_review_count(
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
            html, _ = fetch_page(
                url,
                domain=domain,
                byparr_url=byparr_url,
                attempts=SEARCH_ATTEMPTS,
                validator=validate_search_html,
            )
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
            html, _ = fetch_page(
                url,
                domain=domain,
                byparr_url=byparr_url,
                attempts=PRODUCT_ATTEMPTS,
                validator=validate_product_html,
            )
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
