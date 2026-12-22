# Independent hooks run before the host firewall, after port-publishing DNAT.
# Same-bridge traffic does not have to traverse the inet forward chain.
{
  lib,
  services,
  containers ? { },
  nginxAddress ? null,
  adminIngress ? null,
  preview ? {
    enable = false;
  },
}:
let
  addressOf = svc: "10.0.1.${toString svc.container.id}";
  containerAddressOf = container: "10.0.1.${toString container.id}";
  containerList = lib.attrValues containers;
  internetEgressAddresses = map containerAddressOf (lib.filter (c: c.egress.internet) containerList);
  tailnetEgressAddresses = map containerAddressOf (lib.filter (c: c.egress.tailnet) containerList);
  nonPublicCidrs = [
    "10.0.0.0/8"
    "100.64.0.0/10"
    "169.254.0.0/16"
    "172.16.0.0/12"
    "192.168.0.0/16"
  ];
  entries = lib.concatMap (
    svc:
    map (raw: {
      address = addressOf svc;
      inherit raw;
      isWebPort = svc.web != null && raw.proto == "tcp" && raw.port == svc.web.port;
    }) svc.raw
  ) (lib.attrValues services);
  sourcesOf =
    raw:
    if raw.allowedSources != null then
      raw.allowedSources
    else
      [
        "10.0.0.0/8"
        "192.168.0.0/16"
      ]
      ++ lib.optional (raw.access != "local") "100.64.0.0/10";
  matchPort = entry: "ip daddr ${entry.address} ${entry.raw.proto} dport ${toString entry.raw.port}";
  set = values: "{ ${lib.concatStringsSep ", " values} }";
  hasAdminListener = adminIngress != null && nginxAddress != null;
  adminEnabled = hasAdminListener && adminIngress.enable;
  adminListener = "ip daddr ${nginxAddress} tcp dport ${toString adminIngress.port}";
  previewWeb = "ip daddr ${preview.address} tcp dport ${toString preview.webPort}";
  previewRaw = proto: "ip daddr ${preview.address} ${proto} dport ${preview.rawRange}";
  fromAdminRoute = ''iifname "tailscale0" ip saddr 100.64.0.0/10'';
  ingressRules =
    routed:
    lib.concatStringsSep "\n" (
      lib.optionals hasAdminListener (
        lib.optional (routed && adminEnabled)
          ''iifname "tailscale0" ip saddr 100.64.0.0/10 ${adminListener} ct status dnat ct original ip daddr ${adminIngress.address} ct original proto-dst 443 return''
        # Routed traffic passed the check above. On a plain bridge frame,
        # never trust a source IP to authorize direct use of this listener.
        ++ lib.optional routed "${adminListener} drop"
      )
      ++ lib.optionals (preview.enable && hasAdminListener) (
        lib.optionals (!routed) [ "ip saddr ${nginxAddress} ${previewWeb} return" ]
        ++ [ "${previewWeb} drop" ]
        ++ lib.concatMap (
          proto:
          lib.optional (routed && adminEnabled)
            "${fromAdminRoute} ${previewRaw proto} ct status dnat ct original ip daddr ${adminIngress.address} ct original proto-dst ${preview.rawRange} return"
          ++ [ "${previewRaw proto} drop" ]
        ) preview.protocols
      )
      ++ [ "ct state established,related return" ]
      ++ lib.concatMap (
        entry:
        lib.optional (routed && entry.raw.access == "public") ''iifname "wg0" ${matchPort entry} return''
        ++ lib.optional (sourcesOf entry.raw != [ ]) (
          if lib.elem "0.0.0.0/0" (sourcesOf entry.raw) then
            "${matchPort entry} return"
          else
            "${matchPort entry} ip saddr ${set (sourcesOf entry.raw)} return"
        )
      ) (lib.filter (entry: !entry.isWebPort) entries)
      ++ lib.concatMap (
        svc:
        let
          web = svc.web;
          proxy = lib.optional (
            nginxAddress != null && (!routed || (web.access or null) != "admin-only")
          ) nginxAddress;
          clients = map (name: addressOf services.${name}) (web.integrationClients or [ ]);
          sources = proxy ++ lib.optionals (!routed) clients;
        in
        lib.optional (
          web != null && sources != [ ]
        ) "ip saddr ${set sources} ip daddr ${addressOf svc} tcp dport ${toString web.port} return"
      ) (lib.attrValues services)
      ++ lib.optional (services != { }) "ip daddr ${set (map addressOf (lib.attrValues services))} drop"
    );
  egressRules = lib.concatStringsSep "\n" (
    [
      ''iifname != "containers0" return''
      ''oifname "containers0" return''
      "ct state established,related return"
    ]
    ++ lib.optional (
      tailnetEgressAddresses != [ ]
    ) ''oifname "tailscale0" ip saddr ${set tailnetEgressAddresses} return''
    ++
      lib.optional (internetEgressAddresses != [ ])
        ''oifname { "enp2s0", "wg0" } ip daddr != ${set nonPublicCidrs} ip saddr ${set internetEgressAddresses} return''
    ++ [
      ''limit rate 5/minute log prefix "polpetta-egress-drop: "''
      "counter drop"
    ]
  );
in
{
  ruleset = # nftables
    ''
      destroy table inet polpetta_raw
      destroy table bridge polpetta_raw
      table inet polpetta_raw {
        ${lib.optionalString hasAdminListener ''
          chain admin_prerouting {
            type nat hook prerouting priority dstnat - 5; policy accept;
            ${lib.optionalString adminEnabled ''
              ${fromAdminRoute} ip daddr ${adminIngress.address} tcp dport 443 dnat ip to ${nginxAddress}:${toString adminIngress.port}
              ${lib.optionalString preview.enable (
                lib.concatMapStringsSep "\n" (
                  proto:
                  "${fromAdminRoute} ip daddr ${adminIngress.address} ${proto} dport ${preview.rawRange} dnat ip to ${preview.address}"
                ) preview.protocols
              )}
            ''}
          }
          chain admin_no_fallback {
            type filter hook prerouting priority dstnat + 5; policy accept;
            ip daddr ${adminIngress.address} drop
          }
        ''}
        chain raw_ports {
          ${ingressRules true}
        }
        ${lib.optionalString (containers != { }) ''
          chain container_egress {
            ${egressRules}
          }
        ''}
        chain forward {
          type filter hook forward priority -10; policy accept;
          jump raw_ports
          ${lib.optionalString (containers != { }) "jump container_egress"}
        }
      }
      table bridge polpetta_raw {
        chain forward {
          type filter hook forward priority -10; policy accept;
          ${lib.optionalString hasAdminListener "${adminListener} drop"}
          ${ingressRules false}
        }
      }
    '';
}
