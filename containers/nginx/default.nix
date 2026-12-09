{
  pkgs,
  domain,
  config,
  lib,
  ...
}:
let
  name = "nginx";
  certsDir = "/mnt/SSD/apps/certbot/config";

  # The public web edge: the vps SNI demuxer relays to nginx over the
  # wireguard tunnel, so tunnel-terminated connections arrive from the vps's
  # tunnel address with the real client IP in the proxy_protocol header.
  # Trusted for real_ip restoration and denied for non-public tiers (defense
  # in depth: without a valid PP header the source would stay the edge
  # address, which matches `allow 10.0.0.0/8`).
  # Keep the retiring frp address trusted and denied until both hosts have
  # migrated. Reserve 10.0.1.131 while it remains in this list.
  externalTrafficFrom = [
    "10.100.0.1"
    "10.0.1.131"
  ];
  nginxConfig = pkgs.callPackage ./config.nix { inherit externalTrafficFrom domain; };
  homepage = pkgs.callPackage ../../sites/homepage { };
  qrSite = pkgs.callPackage ../../sites/qr { };
in
{
  polpetta.externalTrafficFrom = externalTrafficFrom;

  # Repair existing web keys before nginx starts, including lineages issued
  # before the certbot deploy hook was installed. Do not grant group-wide access.
  systemd.services.nginx.preStart = lib.mkBefore (
    # sh
    ''
      for lineage in ${domain} agent-preview.${domain}; do
        key="${certsDir}/live/$lineage/privkey.pem"
        if [ -e "$key" ]; then
          ${lib.getExe' pkgs.acl "setfacl"} --set u::rw-,u:${toString config.polpetta.containers.nginx.uid}:r--,g::---,m::r--,o::--- "$key"
        fi
      done
    ''
  );

  polpetta.containers.${name} = {
    entrypoint = [ (lib.getExe pkgs.nginx) ];

    id = 6;
    cmd = [
      "-e"
      "stderr"
      "-g"
      "daemon off;"
    ];

    volumes = [
      {
        hostPath = "${nginxConfig}/nginx.conf";
        containerPath = "${pkgs.nginx}/conf/nginx.conf";
        readOnly = true;
      }
      {
        hostPath = "${nginxConfig}/snippets";
        containerPath = "/etc/nginx/snippets";
        readOnly = true;
      }
      {
        hostPath = "${nginxConfig}/retired-internal.html";
        containerPath = "/srv/retired-internal/retired-internal.html";
        readOnly = true;
      }
      {
        hostPath = "${config.polpetta.generated.nginxVhostsFile}";
        containerPath = "/etc/nginx/vhosts.conf";
        readOnly = true;
      }
      {
        hostPath = "${pkgs.nginx}/conf/mime.types";
        containerPath = "/etc/nginx/mime.types";
        readOnly = true;
      }
      {
        hostPath = "${homepage}";
        containerPath = "/srv/homepage";
        readOnly = true;
      }
      {
        hostPath = "${qrSite}";
        containerPath = "/srv/qr";
        readOnly = true;
      }
      {
        hostPath = certsDir;
        sharedDataset = "certificates";
        containerPath = "/certs/";
        readOnly = true;
      }
      {
        hostPath = "/run/systemd/journal/dev-log";
        containerPath = "/dev/log";
        readOnly = true;
      }
    ];

    capabilities = [ "CAP_NET_BIND_SERVICE" ];
    nofileLimit = 65535;

    # nginx spills buffered proxied responses/uploads (proxy_temp_path,
    # client_body_temp_path) to /tmp. The 128m default aborts any transfer
    # >128m mid-stream (ENOSPC on the tmpfs), e.g. downloading big immich
    # originals. 2g covers several concurrent large transfers; tmpfs pages
    # are RAM, so keep an eye on host memory (serverone has ~6g available).
    tmpfs = [ "/tmp:size=2g" ];

    ports = [
      "80:80/tcp"
      "443:443/tcp"
    ];
  };
}
