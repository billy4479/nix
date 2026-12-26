import io
import json
import unittest
from contextlib import redirect_stderr, redirect_stdout
from unittest import mock

import aliexpress

SEARCH_HTML = """
<html><body>
<div class="list--gallery--x search-item-card-wrapper-gallery">
  <a class="new--container--x cards--card--x search-card-item"
     href="//it.aliexpress.com/item/1005007010227365.html?algo_pvid=x">
    <div class="new--image--x">
      <img alt="USB C Cable" src="//ae-pic-a1.aliexpress-media.com/a.jpg_480x480q75.jpg_.avif">
    </div>
    <div class="new--title--x">
      <h3 class="new--titleText--x">USB C Cable</h3>
    </div>
    <div class="new--price--x">
      <div class="new--price-sale--x">
        <span style="position:absolute">2,32€</span>
        <span aria-hidden="true">2,32€</span>
      </div>
    </div>
    <span class="new--starScore--x">
      <span class="new--starRating--x">4.9</span>
    </span>
    <span class="new--evalNumber--x">( +4 mila )</span>
    <span class="new--trade--x">+30 mila venduto(i)</span>
  </a>
</div>
<div class="list--gallery--x search-item-card-wrapper-gallery">
  <a class="new--container--x cards--card--x search-card-item"
     href="//it.aliexpress.com/item/1005012651268171.html?algo_pvid=x">
    <div class="new--image--x">
      <img alt="Fast Cable" src="//ae-pic-a1.aliexpress-media.com/b.jpg">
    </div>
    <h3 class="new--titleText--x">Fast Cable</h3>
    <div class="new--price-sale--x"><span>3,99€</span></div>
    <span class="new--starRating--x">4,5</span>
    <span class="new--evalNumber--x">( 594 )</span>
    <span class="new--trade--x">48 venduto(i)</span>
  </a>
</div>
<div class="list--gallery--x search-item-card-wrapper-gallery">
  <a href="https://www.aliexpress.com/ssr/300000512/BundleDealsDutyCovered?businessCode=guide&amp;productIds=1005007539883736:12000041212928564&amp;x_object_id%3A1005007539883736">
    <img alt="Bundle Cable" src="//ae-pic-a1.aliexpress-media.com/c.jpg">
    <h3 class="new--titleText--x">Bundle Cable</h3>
    <div class="new--price-sale--x"><span>2,05€</span></div>
    <span class="new--starRating--x">4.9</span>
    <span class="new--evalNumber--x">( +10 mila )</span>
    <span class="new--trade--x">Oltre 100mila venduto(i)</span>
  </a>
</div>
<div class="list--gallery--x search-item-card-wrapper-gallery">
  <a href="//it.aliexpress.com/item/1005007010227365.html">
    <img alt="Duplicate Item" src="//example.test/dup.jpg">
    <h3 class="new--titleText--x">Duplicate Item</h3>
  </a>
</div>
<div class="list--gallery--x search-item-card-wrapper-gallery">
  <a href="https://www.aliexpress.com/ssr/non-product?foo=bar">
    <img alt="Not a product" src="//example.test/ad.jpg">
    <h3 class="new--titleText--x">Not a product</h3>
  </a>
</div>
<div class="list--gallery--x search-item-card-wrapper-gallery">
  <a href="//it.aliexpress.com/item/1005010000000000.html">
    <img src="//example.test/no-title.jpg">
    <h3 class="new--titleText--x">  </h3>
  </a>
</div>
</body></html>
"""

PRODUCT_HTML = """
<html><head>
<script type="application/ld+json">
[{"@context":"https://schema.org/","@type":"Product",
  "name":"Test Cable - AliExpress 123",
  "image":["https://example.test/ld-main.jpg","https://example.test/ld-second.jpg"],
  "description":"A compact test cable.",
  "offers":{"@type":"Offer","availability":"https://schema.org/InStock",
            "priceCurrency":"EUR","price":"9.99"},
  "aggregateRating":{"@type":"AggregateRating",
                     "ratingValue":"4.6","reviewCount":"184"}}]
</script>
<script>
window._d_c_.DCData = {"imagePathList":["https://example.test/main.jpg","https://example.test/second.jpg"],"name":"ItemDetailResp"};
</script>
</head><body>
<h1>Test USB-C Cable</h1>
<span class="price-default--current--x">9,99€</span>
<div class="split-line--wrap--x"></div>
<div class="remind--msg--x">Venduto da Test Store. Logistica di AliExpress.</div>
<div id="nav-specification" data-pl="product-specs">
  <ul class="specification--list--x">
    <li class="specification--line--x">
      <div class="specification--prop--x">
        <div class="specification--title--x"><span>Brand</span></div>
        <div class="specification--desc--x" title="Anker"><span>Anker</span></div>
      </div>
      <div class="specification--prop--x">
        <div class="specification--title--x"><span>Material</span></div>
        <div class="specification--desc--x" title="PVC"><span>PVC</span></div>
      </div>
    </li>
  </ul>
  <button type="button"><span>View more</span></button>
</div>
</body></html>
"""


class AliexpressCliTest(unittest.TestCase):
    def test_resolve_byparr_url(self) -> None:
        with mock.patch.dict(
            aliexpress.os.environ, {"BYPARR_URL": "https://byparr.example/"}, clear=True
        ):
            self.assertEqual(aliexpress.resolve_byparr_url(), "https://byparr.example")
        with (
            mock.patch.dict(aliexpress.os.environ, {}, clear=True),
            self.assertRaises(ValueError),
        ):
            aliexpress.resolve_byparr_url()

    def test_normalize_domain(self) -> None:
        self.assertEqual(aliexpress.normalize_domain("WWW.AliExpress.com"), "aliexpress.com")
        self.assertEqual(
            aliexpress.normalize_domain("https://it.aliexpress.com/"),
            "it.aliexpress.com",
        )
        self.assertEqual(aliexpress.normalize_domain("www.aliexpress.us"), "aliexpress.us")
        for bad in ("", "aliexpress", "example.com", "aliexpress.com/foo", "toolong.aliexpress.com"):
            with self.assertRaises(ValueError):
                aliexpress.normalize_domain(bad)

    def test_build_urls(self) -> None:
        self.assertEqual(
            aliexpress.build_search_url("aliexpress.com", "usb c cable"),
            "https://www.aliexpress.com/w/wholesale-usb-c-cable.html",
        )
        self.assertEqual(
            aliexpress.build_search_url("it.aliexpress.com", "usb c cable", page=2),
            "https://it.aliexpress.com/w/wholesale-usb-c-cable.html?page=2",
        )
        self.assertEqual(
            aliexpress.build_product_url("aliexpress.com", "1005007010227365"),
            "https://www.aliexpress.com/item/1005007010227365.html",
        )
        self.assertEqual(
            aliexpress.build_product_url("it.aliexpress.com", "1005007010227365"),
            "https://it.aliexpress.com/item/1005007010227365.html",
        )

    def test_parse_product_target(self) -> None:
        self.assertEqual(
            aliexpress.parse_product_target("1005007010227365"),
            ("1005007010227365", None),
        )
        self.assertEqual(
            aliexpress.parse_product_target(
                "https://it.aliexpress.com/item/1005007010227365.html?gatewayAdapt=glo2ita"
            ),
            ("1005007010227365", "it.aliexpress.com"),
        )
        self.assertEqual(
            aliexpress.parse_product_target(
                "https://www.aliexpress.com/i/1005007010227365.html"
            ),
            ("1005007010227365", "aliexpress.com"),
        )
        with self.assertRaises(ValueError):
            aliexpress.parse_product_target("https://example.com/no-item-here")

    def test_is_blocked_page(self) -> None:
        self.assertTrue(
            aliexpress.is_blocked_page(
                '<html><body><div id="_____tmd_____">punish</div></body></html>'
            )
        )
        self.assertTrue(
            aliexpress.is_blocked_page(
                "<html><title>Security Verification</title>captcha</html>"
            )
        )
        self.assertFalse(
            aliexpress.is_blocked_page(
                "<html><title>Product</title><body>"
                + "x" * 40_000
                + "_____tmd_____ punish captcha</body></html>"
            )
        )

    def test_fetch_page_retries_blocked_page(self) -> None:
        blocked = {
            "status": 200,
            "url": "https://www.aliexpress.com/w/wholesale-usb.html",
            "response": "<html>_____tmd_____</html>",
        }
        good = {
            "status": 200,
            "url": "https://www.aliexpress.com/w/wholesale-usb.html",
            "response": "<html>ok</html>",
        }
        with (
            mock.patch.object(
                aliexpress, "fetch_via_byparr", side_effect=[blocked, good]
            ) as fetch,
            mock.patch.object(aliexpress.time, "sleep") as sleep,
        ):
            html, final_url = aliexpress.fetch_page(
                "https://www.aliexpress.com/w/wholesale-usb.html",
                byparr_url="https://byparr.example",
                attempts=3,
                retry_delay=0.01,
            )
        self.assertEqual(html, "<html>ok</html>")
        self.assertEqual(final_url, good["url"])
        self.assertEqual(fetch.call_count, 2)
        sleep.assert_called_once_with(0.01)

    def test_fetch_page_gives_up_after_attempts(self) -> None:
        blocked = {
            "status": 200,
            "url": "https://www.aliexpress.com/w/wholesale-usb.html",
            "response": "<html>_____tmd_____</html>",
        }
        with (
            mock.patch.object(aliexpress, "fetch_via_byparr", return_value=blocked),
            mock.patch.object(aliexpress.time, "sleep"),
            self.assertRaises(aliexpress.AliexpressError),
        ):
            aliexpress.fetch_page(
                "https://www.aliexpress.com/w/wholesale-usb.html",
                byparr_url="https://byparr.example",
                attempts=3,
                retry_delay=0,
            )

    def test_fetch_via_byparr_request_and_validation(self) -> None:
        response = mock.MagicMock()
        response.__enter__.return_value.read.return_value = json.dumps(
            {
                "status": "ok",
                "solution": {
                    "status": 200,
                    "url": "https://www.aliexpress.com/",
                    "response": "<html>ok</html>",
                },
            }
        ).encode()
        with mock.patch.object(
            aliexpress.urllib.request, "urlopen", return_value=response
        ) as urlopen:
            solution = aliexpress.fetch_via_byparr(
                "https://www.aliexpress.com/w/wholesale-usb.html",
                "https://byparr.example/",
            )
        self.assertEqual(solution["response"], "<html>ok</html>")
        request = urlopen.call_args.args[0]
        self.assertEqual(request.full_url, "https://byparr.example/v1")
        payload = json.loads(request.data.decode())
        self.assertEqual(payload["cmd"], "request.get")
        self.assertEqual(
            payload["url"], "https://www.aliexpress.com/w/wholesale-usb.html"
        )
        self.assertEqual(payload["max_timeout"], aliexpress.BYPARR_MAX_TIMEOUT_SECONDS)

    def test_parse_search_results(self) -> None:
        results = aliexpress.parse_search_results(SEARCH_HTML, "aliexpress.com")
        self.assertEqual(len(results), 3)
        first = results[0]
        self.assertEqual(first["position"], 1)
        self.assertEqual(first["item_id"], "1005007010227365")
        self.assertEqual(first["title"], "USB C Cable")
        self.assertEqual(
            first["url"],
            "https://www.aliexpress.com/item/1005007010227365.html",
        )
        self.assertEqual(first["price"], "2,32€")
        self.assertEqual(first["rating"], "4.9")
        self.assertEqual(first["reviews"], "4 mila")
        self.assertEqual(first["sold"], "+30 mila venduto(i)")
        self.assertEqual(
            first["image"],
            "https://ae-pic-a1.aliexpress-media.com/a.jpg_480x480q75.jpg_.avif",
        )
        second = results[1]
        self.assertEqual(second["rating"], "4.5")
        self.assertEqual(second["reviews"], "594")
        self.assertEqual(second["sold"], "48 venduto(i)")
        bundle = results[2]
        self.assertEqual(bundle["item_id"], "1005007539883736")
        self.assertEqual(bundle["title"], "Bundle Cable")
        self.assertEqual(bundle["price"], "2,05€")
        self.assertEqual(bundle["reviews"], "10 mila")
        self.assertEqual(results[0]["position"], 1)
        self.assertEqual(results[1]["position"], 2)
        self.assertEqual(results[2]["position"], 3)

    def test_parse_product(self) -> None:
        product = aliexpress.parse_product(
            PRODUCT_HTML, "1005007010227365", "aliexpress.com"
        )
        self.assertEqual(product["item_id"], "1005007010227365")
        self.assertEqual(product["domain"], "aliexpress.com")
        self.assertEqual(
            product["url"],
            "https://www.aliexpress.com/item/1005007010227365.html",
        )
        self.assertEqual(product["title"], "Test USB-C Cable")
        self.assertEqual(product["brand"], "Anker")
        self.assertEqual(product["price"], "9,99€")
        self.assertEqual(product["availability"], "InStock")
        self.assertEqual(product["rating"], "4.6")
        self.assertEqual(product["reviews"], "184")
        self.assertEqual(product["seller"], "Test Store")
        self.assertEqual(product["details"], {"Brand": "Anker", "Material": "PVC"})
        self.assertEqual(product["description"], "A compact test cable.")
        self.assertEqual(product["image"], "https://example.test/main.jpg")
        self.assertEqual(
            product["images"],
            ["https://example.test/main.jpg", "https://example.test/second.jpg"],
        )

    def test_parse_product_falls_back_to_structured_data(self) -> None:
        html = """
        <html><head>
        <script type="application/ld+json">
        {"@type":"Product","name":"Fallback Cable - AliExpress 123",
         "image":["//example.test/one.jpg","https://example.test/two.jpg"],
         "offers":{"availability":"https://schema.org/OutOfStock",
                   "priceCurrency":"USD","price":"3.50"},
         "aggregateRating":{"ratingValue":"4.5","reviewCount":"12"}}
        </script>
        </head><body></body></html>
        """
        product = aliexpress.parse_product(html, "1005010000000000", "aliexpress.com")
        self.assertEqual(product["title"], "Fallback Cable")
        self.assertEqual(product["price"], "3.50 USD")
        self.assertEqual(product["availability"], "OutOfStock")
        self.assertEqual(product["rating"], "4.5")
        self.assertEqual(product["reviews"], "12")
        self.assertEqual(
            product["images"],
            ["https://example.test/one.jpg", "https://example.test/two.jpg"],
        )
        self.assertIsNone(product["seller"])
        self.assertEqual(product["details"], {})

    def test_parse_product_errors(self) -> None:
        with self.assertRaises(aliexpress.AliexpressError) as blocked:
            aliexpress.parse_product(
                "<html>_____tmd_____</html>", "1005007010227365", "aliexpress.com"
            )
        self.assertIn("anti-bot", str(blocked.exception))
        with self.assertRaises(aliexpress.AliexpressError):
            aliexpress.parse_product(
                "<html><body>not a product</body></html>",
                "1005007010227365",
                "aliexpress.com",
            )

    def test_main_search_json(self) -> None:
        stdout = io.StringIO()
        with (
            mock.patch.dict(
                aliexpress.os.environ,
                {"BYPARR_URL": "https://byparr.example"},
                clear=True,
            ),
            mock.patch.object(
                aliexpress,
                "fetch_page",
                return_value=(
                    SEARCH_HTML,
                    "https://www.aliexpress.com/w/wholesale-usb-c-cable.html",
                ),
            ) as fetch,
            redirect_stdout(stdout),
        ):
            code = aliexpress.main(["search", "-n", "1", "--json", "usb", "c", "cable"])
        self.assertEqual(code, 0)
        payload = json.loads(stdout.getvalue())
        self.assertEqual(payload["query"], "usb c cable")
        self.assertEqual(payload["domain"], "aliexpress.com")
        self.assertEqual(payload["count"], 1)
        self.assertEqual(payload["results"][0]["item_id"], "1005007010227365")
        self.assertEqual(
            fetch.call_args.args[0],
            "https://www.aliexpress.com/w/wholesale-usb-c-cable.html",
        )
        self.assertEqual(fetch.call_args.kwargs["byparr_url"], "https://byparr.example")

    def test_main_product_text_uses_url_domain(self) -> None:
        stdout = io.StringIO()
        with (
            mock.patch.dict(
                aliexpress.os.environ,
                {"BYPARR_URL": "https://byparr.example"},
                clear=True,
            ),
            mock.patch.object(
                aliexpress,
                "fetch_page",
                return_value=(
                    PRODUCT_HTML,
                    "https://it.aliexpress.com/item/1005007010227365.html",
                ),
            ),
            redirect_stdout(stdout),
        ):
            code = aliexpress.main(
                [
                    "product",
                    "https://it.aliexpress.com/item/1005007010227365.html?gatewayAdapt=x",
                ]
            )
        self.assertEqual(code, 0)
        output = stdout.getvalue()
        self.assertIn("Title: Test USB-C Cable", output)
        self.assertIn(
            "URL: https://it.aliexpress.com/item/1005007010227365.html", output
        )
        self.assertIn("Item ID: 1005007010227365", output)
        self.assertIn("Price: 9,99€", output)
        self.assertIn("Rating: 4.6/5", output)
        self.assertIn("  Brand: Anker", output)
        self.assertIn("Image: https://example.test/main.jpg", output)
        self.assertNotIn("Description:", output)
        self.assertNotIn("Images:", output)

    def test_main_product_hides_long_fields_and_shows_images_with_flags(
        self,
    ) -> None:
        stdout = io.StringIO()
        with (
            mock.patch.dict(
                aliexpress.os.environ,
                {"BYPARR_URL": "https://byparr.example"},
                clear=True,
            ),
            mock.patch.object(
                aliexpress,
                "fetch_page",
                return_value=(
                    PRODUCT_HTML,
                    "https://www.aliexpress.com/item/1005007010227365.html",
                ),
            ),
            redirect_stdout(stdout),
        ):
            code = aliexpress.main(["product", "1005007010227365", "--json"])
        self.assertEqual(code, 0)
        default_payload = json.loads(stdout.getvalue())
        self.assertNotIn("description", default_payload)
        self.assertNotIn("images", default_payload)
        self.assertEqual(default_payload["image"], "https://example.test/main.jpg")

        stdout = io.StringIO()
        with (
            mock.patch.dict(
                aliexpress.os.environ,
                {"BYPARR_URL": "https://byparr.example"},
                clear=True,
            ),
            mock.patch.object(
                aliexpress,
                "fetch_page",
                return_value=(
                    PRODUCT_HTML,
                    "https://www.aliexpress.com/item/1005007010227365.html",
                ),
            ),
            redirect_stdout(stdout),
        ):
            code = aliexpress.main(
                ["product", "1005007010227365", "--description", "--images"]
            )
        self.assertEqual(code, 0)
        output = stdout.getvalue()
        self.assertIn("Description: A compact test cable.", output)
        self.assertIn(
            "Images:\n  https://example.test/main.jpg\n"
            "  https://example.test/second.jpg",
            output,
        )

        stdout = io.StringIO()
        with (
            mock.patch.dict(
                aliexpress.os.environ,
                {"BYPARR_URL": "https://byparr.example"},
                clear=True,
            ),
            mock.patch.object(
                aliexpress,
                "fetch_page",
                return_value=(
                    PRODUCT_HTML,
                    "https://www.aliexpress.com/item/1005007010227365.html",
                ),
            ),
            redirect_stdout(stdout),
        ):
            code = aliexpress.main(
                [
                    "product",
                    "1005007010227365",
                    "--description",
                    "--images",
                    "--json",
                ]
            )
        self.assertEqual(code, 0)
        payload = json.loads(stdout.getvalue())
        self.assertEqual(payload["description"], "A compact test cable.")
        self.assertEqual(
            payload["images"],
            ["https://example.test/main.jpg", "https://example.test/second.jpg"],
        )

    def test_main_error_output(self) -> None:
        stderr = io.StringIO()
        with (
            mock.patch.dict(
                aliexpress.os.environ,
                {"BYPARR_URL": "https://byparr.example"},
                clear=True,
            ),
            mock.patch.object(
                aliexpress, "fetch_page", side_effect=aliexpress.AliexpressError("blocked")
            ),
            redirect_stderr(stderr),
        ):
            code = aliexpress.main(["search", "usb"])
        self.assertEqual(code, 1)
        self.assertIn("Error: blocked", stderr.getvalue())


if __name__ == "__main__":
    unittest.main()
