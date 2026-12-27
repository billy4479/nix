import io
import json
import tempfile
import time
import unittest
from contextlib import redirect_stderr, redirect_stdout
from unittest import mock

import amazon

SEARCH_HTML = """
<html><body>
<div data-component-type="s-search-result" data-asin="b0br3l78xn">
  <a class="s-underline-text">Maggiori informazioni su questo annuncio</a>
  <h2><span>INIU USB C Cable</span></h2>
  <span class="a-price"><span class="a-offscreen">€9.99</span></span>
  <span class="a-icon-alt">4.7 out of 5 stars</span>
  <div data-cy="reviews-block">4.7 4.7 out of 5 stars (15.5K)</div>
  <img class="s-image" src="https://example.test/a.jpg">
</div>
<div data-component-type="s-search-result" data-asin="B09LPXJ3RX">
  <a class="s-underline-text">Weitere Informationen zu dieser Anzeige</a>
  <h2><span>Anker USB C Cable</span></h2>
  <span class="a-price"><span class="a-offscreen">€7.49</span></span>
  <span class="a-icon-alt">4,5 von 5 Sternen</span>
  <div class="a-row a-size-small">4,5 von 5 Sternen (73,8K)</div>
  <img class="s-image" src="https://example.test/b.jpg">
</div>
<div data-component-type="s-search-result" data-asin="B0HJ7W4N7X">
  <a class="s-underline-text">Maggiori informazioni su questo annuncio</a>
  <h2><span>New Cable Without Reviews</span></h2>
  <span class="a-price"><span class="a-offscreen">€4.99</span></span>
  <div data-cy="reviews-block">Nuovo su Amazon nell'ultimo mese</div>
</div>
<div data-component-type="s-search-result" data-asin="B09LPXJ3RX">
  <h2><span>Duplicate ASIN</span></h2>
  <span class="a-price"><span class="a-offscreen">€1.00</span></span>
</div>
<div data-component-type="s-search-result" data-asin="">
  <h2><span>Missing ASIN</span></h2>
</div>
</body></html>
"""

PRODUCT_HTML = """
<html><body>
<span id="productTitle">  Syntech USB-C Adapter  </span>
<a id="bylineInfo">Visit the Syntech Store</a>
<div id="corePrice_feature_div">
  <span class="a-price"><span class="a-offscreen">€9.99</span></span>
  <span class="a-price a-text-price"><span class="a-offscreen">€5.00</span></span>
</div>
<div id="acrPopover" title="4.6 out of 5 stars">4.6 out of 5 stars</div>
<span id="acrCustomerReviewText">(184,294)</span>
<div id="availability"> In stock </div>
<a id="sellerProfileTriggerId">Syntech LLC</a>
<div id="productOverview_feature_div">
  <table>
    <tr><td class="a-span3">Connector Type</td><td class="a-span9">USB 3.2 Gen 2</td></tr>
    <tr><td class="a-span3">Colour</td><td class="a-span9">Space Grey</td></tr>
  </table>
</div>
<div id="detailBulletsWrapper_feature_div">
  <ul>
    <li><span>Item model number</span><span>SYN-123</span></li>
  </ul>
</div>
<div id="feature-bullets">
  <ul>
    <li>Fast data transfer</li>
    <li>Sturdy metal housing</li>
    <li>Show more</li>
  </ul>
</div>
<div id="productDescription"> A compact adapter. </div>
<img id="landingImage" src="https://example.test/small.jpg"
     data-old-hires="https://example.test/large.jpg">
<script>
'colorImages': { 'initial': A.$.parseJSON('[{"hiRes":"https://example.test/large.jpg","large":"https://example.test/thumb.jpg"},{"hiRes":"https://example.test/second.jpg","large":"https://example.test/second-small.jpg"}]')},
</script>
</body></html>
"""


class AmazonCliTest(unittest.TestCase):
    def test_resolve_byparr_url(self) -> None:
        with mock.patch.dict(
            amazon.os.environ, {"BYPARR_URL": "https://byparr.example/"}, clear=True
        ):
            self.assertEqual(amazon.resolve_byparr_url(), "https://byparr.example")
        with (
            mock.patch.dict(amazon.os.environ, {}, clear=True),
            self.assertRaises(ValueError),
        ):
            amazon.resolve_byparr_url()

    def test_normalize_domain(self) -> None:
        self.assertEqual(amazon.normalize_domain("Amazon.IT"), "amazon.it")
        self.assertEqual(
            amazon.normalize_domain("https://www.amazon.co.uk/"), "amazon.co.uk"
        )
        for bad in ("", "amazon", "example.com", "amazon.it/foo", "amazon.toolong"):
            with self.assertRaises(ValueError):
                amazon.normalize_domain(bad)

    def test_build_urls(self) -> None:
        self.assertEqual(
            amazon.build_search_url("amazon.it", "usb c cable"),
            "https://www.amazon.it/s?k=usb+c+cable",
        )
        self.assertEqual(
            amazon.build_search_url("amazon.de", "usb c cable", page=2),
            "https://www.amazon.de/s?k=usb+c+cable&page=2",
        )
        self.assertEqual(
            amazon.build_product_url("amazon.it", "B07CVX3516"),
            "https://www.amazon.it/dp/B07CVX3516",
        )

    def test_parse_product_target(self) -> None:
        self.assertEqual(
            amazon.parse_product_target("b07cvx3516"), ("B07CVX3516", None)
        )
        self.assertEqual(
            amazon.parse_product_target(
                "https://www.amazon.de/Syntech-Adapter/dp/B07CVX3516?ref=foo"
            ),
            ("B07CVX3516", "amazon.de"),
        )
        self.assertEqual(
            amazon.parse_product_target(
                "https://smile.amazon.co.uk/gp/product/B07CVX3516"
            ),
            ("B07CVX3516", None),
        )
        with self.assertRaises(ValueError):
            amazon.parse_product_target("https://example.com/no-asin-here")

    def test_is_blocked_page(self) -> None:
        self.assertTrue(
            amazon.is_blocked_page(
                "<html>Ci dispiace, si e verificato un errore</html>"
            )
        )
        self.assertTrue(
            amazon.is_blocked_page(
                '<form action="/errors/validateCaptcha"><input></form>'
            )
        )
        self.assertTrue(
            amazon.is_blocked_page(
                "<html><title>Sorry! Something went wrong!</title></html>"
            )
        )
        self.assertTrue(
            amazon.is_blocked_page(
                "<html>Click the button below to continue shopping</html>"
            )
        )
        self.assertTrue(
            amazon.is_blocked_page(
                "<html><script>window.gokuProps = {};</script></html>"
            )
        )
        self.assertFalse(
            amazon.is_blocked_page(
                "<html><title>Product</title><body>"
                + "x" * 60_000
                + " discuss automated access? no</body></html>"
            )
        )

    def test_session_cache_roundtrip_and_expiry(self) -> None:
        with (
            tempfile.TemporaryDirectory() as tmp,
            mock.patch.dict(
                amazon.os.environ, {amazon.CACHE_DIR_ENV: tmp}, clear=False
            ),
        ):
            self.assertIsNone(amazon.load_cached_session("amazon.it"))
            session = {
                "user_agent": "Mozilla/5.0 Test",
                "cookies": {"aws-waf-token": "tok", "session-id": "123"},
                "fetched_at": 1000.0,
            }
            amazon.save_cached_session("amazon.it", session)
            loaded = amazon.load_cached_session("amazon.it", now=1100.0)
            self.assertEqual(loaded, session)
            expired = amazon.load_cached_session(
                "amazon.it", now=1000.0 + amazon.SESSION_TTL_SECONDS + 1
            )
            self.assertIsNone(expired)
            amazon.clear_cached_session("amazon.it")
            self.assertIsNone(amazon.load_cached_session("amazon.it", now=1100.0))

    def test_fetch_via_byparr_request_and_validation(self) -> None:
        response = mock.MagicMock()
        response.__enter__.return_value.read.return_value = json.dumps(
            {
                "status": "ok",
                "solution": {
                    "status": 200,
                    "url": "https://www.amazon.it/",
                    "response": "<html>ok</html>",
                },
            }
        ).encode()
        with mock.patch.object(
            amazon.urllib.request, "urlopen", return_value=response
        ) as urlopen:
            solution = amazon.fetch_via_byparr(
                "https://www.amazon.it/s?k=x", "https://byparr.example/"
            )
        self.assertEqual(solution["response"], "<html>ok</html>")
        request = urlopen.call_args.args[0]
        self.assertEqual(request.full_url, "https://byparr.example/v1")
        payload = json.loads(request.data.decode())
        self.assertEqual(payload["cmd"], "request.get")
        self.assertEqual(payload["url"], "https://www.amazon.it/s?k=x")
        self.assertEqual(payload["maxTimeout"], amazon.BYPARR_MAX_TIMEOUT_SECONDS)
        self.assertIs(payload["blockMedia"], True)
        self.assertNotIn("returnOnlyCookies", payload)

    def test_fetch_via_byparr_return_only_cookies(self) -> None:
        response = mock.MagicMock()
        response.__enter__.return_value.read.return_value = json.dumps(
            {
                "status": "ok",
                "solution": {
                    "status": 200,
                    "url": "https://www.amazon.it/",
                    "cookies": [{"name": "aws-waf-token", "value": "abc"}],
                    "userAgent": "Mozilla/5.0",
                },
            }
        ).encode()
        with mock.patch.object(
            amazon.urllib.request, "urlopen", return_value=response
        ) as urlopen:
            solution = amazon.fetch_via_byparr(
                "https://www.amazon.it/",
                "https://byparr.example/",
                return_only_cookies=True,
            )
        self.assertEqual(solution["cookies"][0]["name"], "aws-waf-token")
        payload = json.loads(urlopen.call_args.args[0].data.decode())
        self.assertIs(payload["returnOnlyCookies"], True)

    def test_fetch_page_uses_cached_session_directly(self) -> None:
        cached = {
            "user_agent": "Mozilla/5.0",
            "cookies": {"aws-waf-token": "tok"},
            "fetched_at": time.time(),
        }
        with (
            mock.patch.object(amazon, "load_cached_session", return_value=cached),
            mock.patch.object(amazon, "bootstrap_session") as bootstrap,
            mock.patch.object(
                amazon,
                "fetch_direct",
                return_value=(
                    200,
                    '<html><div id="search">ok</div></html>',
                    "https://www.amazon.it/s?k=x",
                    {"session-id": "new-id"},
                ),
            ) as direct,
            mock.patch.object(amazon, "save_cached_session") as save_cache,
        ):
            html, final_url = amazon.fetch_page(
                "https://www.amazon.it/s?k=x",
                domain="amazon.it",
                byparr_url="https://byparr.example",
                attempts=3,
                retry_delay=0,
                validator=amazon.validate_search_html,
            )
        self.assertIn('id="search"', html)
        self.assertEqual(final_url, "https://www.amazon.it/s?k=x")
        bootstrap.assert_not_called()
        direct.assert_called_once()
        save_cache.assert_called_once()
        self.assertEqual(cached["cookies"]["session-id"], "new-id")

    def test_fetch_page_refreshes_session_after_block(self) -> None:
        stale = {
            "user_agent": "Mozilla/5.0",
            "cookies": {"aws-waf-token": "old"},
            "fetched_at": time.time(),
        }
        fresh = {
            "user_agent": "Mozilla/5.0",
            "cookies": {"aws-waf-token": "new"},
            "fetched_at": time.time(),
        }
        with (
            mock.patch.object(amazon, "load_cached_session", return_value=stale),
            mock.patch.object(amazon, "clear_cached_session") as clear_cache,
            mock.patch.object(
                amazon, "bootstrap_session", return_value=fresh
            ) as bootstrap,
            mock.patch.object(
                amazon,
                "fetch_direct",
                side_effect=[
                    (
                        200,
                        "<html>Ci dispiace</html>",
                        "https://www.amazon.it/s?k=x",
                        {},
                    ),
                    (
                        200,
                        '<html><div id="search">ok</div></html>',
                        "https://www.amazon.it/s?k=x",
                        {},
                    ),
                ],
            ) as direct,
            mock.patch.object(amazon.time, "sleep") as sleep,
        ):
            html, final_url = amazon.fetch_page(
                "https://www.amazon.it/s?k=x",
                domain="amazon.it",
                byparr_url="https://byparr.example",
                attempts=3,
                retry_delay=0.01,
                validator=amazon.validate_search_html,
            )
        self.assertIn('id="search"', html)
        self.assertEqual(final_url, "https://www.amazon.it/s?k=x")
        clear_cache.assert_called_once_with("amazon.it")
        bootstrap.assert_called_once_with("amazon.it", "https://byparr.example")
        self.assertEqual(direct.call_count, 2)
        sleep.assert_called_once_with(0.01)

    def test_fetch_page_falls_back_to_byparr_when_direct_unreachable(self) -> None:
        cached = {
            "user_agent": "Mozilla/5.0",
            "cookies": {"aws-waf-token": "tok"},
            "fetched_at": time.time(),
        }
        good = {
            "status": 200,
            "url": "https://www.amazon.it/dp/B07CVX3516",
            "response": '<html><span id="productTitle">Ok</span></html>',
        }
        with (
            mock.patch.object(amazon, "load_cached_session", return_value=cached),
            mock.patch.object(
                amazon,
                "fetch_direct",
                side_effect=amazon.DirectNetworkError("no route to host"),
            ),
            mock.patch.object(
                amazon, "fetch_via_byparr", return_value=good
            ) as via_byparr,
        ):
            html, final_url = amazon.fetch_page(
                "https://www.amazon.it/dp/B07CVX3516",
                domain="amazon.it",
                byparr_url="https://byparr.example",
                attempts=3,
                retry_delay=0,
                validator=amazon.validate_product_html,
            )
        self.assertIn("productTitle", html)
        self.assertEqual(final_url, good["url"])
        via_byparr.assert_called_once_with(
            "https://www.amazon.it/dp/B07CVX3516", "https://byparr.example"
        )

    def test_fetch_page_gives_up_after_attempts(self) -> None:
        fresh = {
            "user_agent": "Mozilla/5.0",
            "cookies": {"aws-waf-token": "new"},
            "fetched_at": time.time(),
        }
        blocked_byparr = {
            "status": 200,
            "url": "https://www.amazon.it/s?k=x",
            "response": "<html>Ci dispiace</html>",
        }
        with (
            mock.patch.object(amazon, "load_cached_session", return_value=None),
            mock.patch.object(amazon, "clear_cached_session"),
            mock.patch.object(amazon, "bootstrap_session", return_value=fresh),
            mock.patch.object(
                amazon,
                "fetch_direct",
                return_value=(
                    200,
                    "<html>Ci dispiace</html>",
                    "https://www.amazon.it/s?k=x",
                    {},
                ),
            ),
            mock.patch.object(amazon, "fetch_via_byparr", return_value=blocked_byparr),
            mock.patch.object(amazon.time, "sleep"),
            self.assertRaises(amazon.AmazonError),
        ):
            amazon.fetch_page(
                "https://www.amazon.it/s?k=x",
                domain="amazon.it",
                byparr_url="https://byparr.example",
                attempts=3,
                retry_delay=0,
            )

    def test_parse_search_results(self) -> None:
        results = amazon.parse_search_results(SEARCH_HTML, "amazon.it")
        self.assertEqual(len(results), 3)
        first = results[0]
        self.assertEqual(first["position"], 1)
        self.assertEqual(first["asin"], "B0BR3L78XN")
        self.assertEqual(first["title"], "INIU USB C Cable")
        self.assertEqual(first["url"], "https://www.amazon.it/dp/B0BR3L78XN")
        self.assertEqual(first["price"], "€9.99")
        self.assertEqual(first["rating"], "4.7")
        self.assertEqual(first["reviews"], "15.5K")
        self.assertEqual(first["image"], "https://example.test/a.jpg")
        self.assertEqual(results[1]["rating"], "4.5")
        self.assertEqual(results[1]["reviews"], "73,8K")
        self.assertIsNone(results[2]["reviews"])

    def test_clean_brand_localized(self) -> None:
        self.assertEqual(amazon.clean_brand("Visit the Syntech Store"), "Syntech")
        self.assertEqual(amazon.clean_brand("Visita lo Store di Anker"), "Anker")
        self.assertEqual(amazon.clean_brand("Besuche den UGREEN-Store"), "UGREEN")
        self.assertEqual(amazon.clean_brand("Marca: Sony"), "Sony")

    def test_parse_product(self) -> None:
        product = amazon.parse_product(PRODUCT_HTML, "b07cvx3516", "amazon.it")
        self.assertEqual(product["asin"], "B07CVX3516")
        self.assertEqual(product["title"], "Syntech USB-C Adapter")
        self.assertEqual(product["brand"], "Syntech")
        self.assertEqual(product["price"], "€9.99")
        self.assertEqual(product["rating"], "4.6")
        self.assertEqual(product["reviews"], "184,294")
        self.assertEqual(product["availability"], "In stock")
        self.assertEqual(product["seller"], "Syntech LLC")
        self.assertEqual(
            product["details"],
            {"Connector Type": "USB 3.2 Gen 2", "Colour": "Space Grey"},
        )
        self.assertEqual(
            product["features"], ["Fast data transfer", "Sturdy metal housing"]
        )
        self.assertEqual(product["description"], "A compact adapter.")
        self.assertEqual(product["image"], "https://example.test/large.jpg")
        self.assertEqual(
            product["images"],
            [
                "https://example.test/large.jpg",
                "https://example.test/second.jpg",
            ],
        )

    def test_parse_images_falls_back_to_alt_images(self) -> None:
        product = amazon.parse_product(
            """
            <html><body>
            <span id="productTitle">Fallback</span>
            <img id="landingImage" src="https://example.test/main.jpg">
            <div id="altImages">
              <img src="https://example.test/alt1.jpg">
              <img src="https://example.test/play-icon-overlay.png">
            </div>
            </body></html>
            """,
            "B000000001",
            "amazon.it",
        )
        self.assertEqual(
            product["images"],
            [
                "https://example.test/main.jpg",
                "https://example.test/alt1.jpg",
            ],
        )

    def test_main_search_json(self) -> None:
        stdout = io.StringIO()
        with (
            mock.patch.dict(
                amazon.os.environ,
                {"BYPARR_URL": "https://byparr.example"},
                clear=True,
            ),
            mock.patch.object(
                amazon,
                "fetch_page",
                return_value=(
                    SEARCH_HTML,
                    "https://www.amazon.it/s?k=usb+c+cable",
                ),
            ) as fetch,
            redirect_stdout(stdout),
        ):
            code = amazon.main(["search", "-n", "1", "--json", "usb", "c", "cable"])
        self.assertEqual(code, 0)
        payload = json.loads(stdout.getvalue())
        self.assertEqual(payload["query"], "usb c cable")
        self.assertEqual(payload["domain"], "amazon.it")
        self.assertEqual(payload["count"], 1)
        self.assertEqual(payload["results"][0]["asin"], "B0BR3L78XN")
        self.assertEqual(
            fetch.call_args.args[0], "https://www.amazon.it/s?k=usb+c+cable"
        )
        self.assertEqual(fetch.call_args.kwargs["domain"], "amazon.it")
        self.assertEqual(fetch.call_args.kwargs["byparr_url"], "https://byparr.example")

    def test_main_product_text_uses_url_domain(self) -> None:
        stdout = io.StringIO()
        with (
            mock.patch.dict(
                amazon.os.environ,
                {"BYPARR_URL": "https://byparr.example"},
                clear=True,
            ),
            mock.patch.object(
                amazon,
                "fetch_page",
                return_value=(PRODUCT_HTML, "https://www.amazon.de/dp/B07CVX3516"),
            ),
            redirect_stdout(stdout),
        ):
            code = amazon.main(["product", "https://www.amazon.de/dp/B07CVX3516"])
        self.assertEqual(code, 0)
        output = stdout.getvalue()
        self.assertIn("Title: Syntech USB-C Adapter", output)
        self.assertIn("URL: https://www.amazon.de/dp/B07CVX3516", output)
        self.assertIn("Price: €9.99", output)
        self.assertIn("Rating: 4.6/5", output)
        self.assertIn("  Connector Type: USB 3.2 Gen 2", output)
        self.assertIn("Image: https://example.test/large.jpg", output)
        self.assertNotIn("Features:", output)
        self.assertNotIn("Description:", output)
        self.assertNotIn("Images:", output)

    def test_main_product_hides_long_fields_and_shows_images_with_flags(
        self,
    ) -> None:
        stdout = io.StringIO()
        with (
            mock.patch.dict(
                amazon.os.environ,
                {"BYPARR_URL": "https://byparr.example"},
                clear=True,
            ),
            mock.patch.object(
                amazon,
                "fetch_page",
                return_value=(PRODUCT_HTML, "https://www.amazon.it/dp/B07CVX3516"),
            ),
            redirect_stdout(stdout),
        ):
            code = amazon.main(["product", "B07CVX3516", "--json"])
        self.assertEqual(code, 0)
        default_payload = json.loads(stdout.getvalue())
        self.assertNotIn("features", default_payload)
        self.assertNotIn("description", default_payload)
        self.assertNotIn("images", default_payload)
        self.assertEqual(default_payload["image"], "https://example.test/large.jpg")

        stdout = io.StringIO()
        with (
            mock.patch.dict(
                amazon.os.environ,
                {"BYPARR_URL": "https://byparr.example"},
                clear=True,
            ),
            mock.patch.object(
                amazon,
                "fetch_page",
                return_value=(PRODUCT_HTML, "https://www.amazon.it/dp/B07CVX3516"),
            ),
            redirect_stdout(stdout),
        ):
            code = amazon.main(
                [
                    "product",
                    "B07CVX3516",
                    "--features",
                    "--description",
                    "--images",
                ]
            )
        self.assertEqual(code, 0)
        output = stdout.getvalue()
        self.assertIn("Features:\n  - Fast data transfer", output)
        self.assertIn("Description: A compact adapter.", output)
        self.assertIn(
            "Images:\n  https://example.test/large.jpg\n"
            "  https://example.test/second.jpg",
            output,
        )

        stdout = io.StringIO()
        with (
            mock.patch.dict(
                amazon.os.environ,
                {"BYPARR_URL": "https://byparr.example"},
                clear=True,
            ),
            mock.patch.object(
                amazon,
                "fetch_page",
                return_value=(PRODUCT_HTML, "https://www.amazon.it/dp/B07CVX3516"),
            ),
            redirect_stdout(stdout),
        ):
            code = amazon.main(
                [
                    "product",
                    "B07CVX3516",
                    "--features",
                    "--description",
                    "--images",
                    "--json",
                ]
            )
        self.assertEqual(code, 0)
        payload = json.loads(stdout.getvalue())
        self.assertEqual(
            payload["features"], ["Fast data transfer", "Sturdy metal housing"]
        )
        self.assertEqual(payload["description"], "A compact adapter.")
        self.assertEqual(
            payload["images"],
            [
                "https://example.test/large.jpg",
                "https://example.test/second.jpg",
            ],
        )

    def test_main_error_output(self) -> None:
        stderr = io.StringIO()
        with (
            mock.patch.dict(
                amazon.os.environ,
                {"BYPARR_URL": "https://byparr.example"},
                clear=True,
            ),
            mock.patch.object(
                amazon, "fetch_page", side_effect=amazon.AmazonError("blocked")
            ),
            redirect_stderr(stderr),
        ):
            code = amazon.main(["search", "usb"])
        self.assertEqual(code, 1)
        self.assertIn("Error: blocked", stderr.getvalue())


if __name__ == "__main__":
    unittest.main()
