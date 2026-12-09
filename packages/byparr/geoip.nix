{ fetchurl }:

# GeoLite2 City database that invisible-core uses to resolve session locale,
# timezone and coordinates from the egress IP. Point
# invisible-core at it with STEALTHFOX_GEOIP_MMDB, otherwise it downloads the
# latest build at runtime.
fetchurl {
  name = "geoip-aio-all.mmdb";
  url = "https://github.com/FyraLabs/geolite2/releases/download/1796789252/GeoLite2-City.mmdb";
  hash = "sha256-T36rWBQIQ1qDMU6yZWAvcAym+igWYMu+Boyi4VJir+s=";
}
