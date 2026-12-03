{ fetchurl, runCommand }:
let
  encoder = fetchurl {
    url = "https://registry.npmjs.org/qrcode-generator/-/qrcode-generator-2.0.4.tgz";
    hash = "sha256-AuLhipmpCwLa2UCFH1m3w8X9GrecvezoWVywYyiHgVk=";
  };
in
runCommand "qr-site" { } # sh
  ''
    mkdir -p "$out"
    install -m644 ${./index.html} "$out/index.html"
    install -m644 ${./qr.js} "$out/qr.js"
    tar -xOf ${encoder} package/dist/qrcode.js > "$out/qrcode.js"
  ''
