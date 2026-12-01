{ lib, buildGoModule }:

buildGoModule {
  pname = "url-shortener";
  version = "0.1.0";
  src = lib.cleanSource ./.;
  vendorHash = "sha256-ROmXtu21YHZskPhiRm9iQI64VdPzwuCpw/O7QXRQwYw=";
  env.CGO_ENABLED = 1;

  meta = {
    description = "SQLite URL shortener with tailnet OIDC login";
    license = lib.licenses.mit;
    mainProgram = "url-shortener";
  };
}
