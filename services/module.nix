{
  config,
  domain,
  lib,
  options,
  pkgs,
  ...
}:
let
  cfg = config.polpetta;
  services = config.polpetta.services;

  containerSubmodule = import ../containers/container-options.nix { inherit lib; };

  hasContainers = (options.polpetta or { }) ? containers;

  cidrType = lib.types.addCheck (lib.types.strMatching "([0-9]{1,3}\\.){3}[0-9]{1,3}(/[0-9]{1,2})?") (
    value:
    let
      parts = lib.splitString "/" value;
      valid = limit: part: builtins.match "(0|[1-9][0-9]*)" part != null && lib.toInt part <= limit;
    in
    lib.all (valid 255) (lib.splitString "." (builtins.head parts))
    && (builtins.length parts == 1 || valid 32 (lib.last parts))
  );

  # One probe shape for both http (web endpoints) and tcp (raw ports)
  # probes; only `enable`'s default differs. `unauth`, `path`, `headers`
  # and `timeout` apply to http probes and are asserted off elsewhere.
  probeSubmodule =
    enableDefault:
    lib.types.submodule {
      options = {
        enable = lib.mkOption {
          type = lib.types.bool;
          default = enableDefault;
          description = "Whether to probe (http for web endpoints, tcp_connect for raw ports).";
        };

        unauth = lib.mkOption {
          type = lib.types.bool;
          default = false;
          description = "Accept 401/404 as alive (http_unauth module); http probes only.";
        };

        path = lib.mkOption {
          type = lib.types.str;
          default = "";
          description = "Path appended to the probed URL (http probes).";
        };

        headers = lib.mkOption {
          type = lib.types.attrsOf lib.types.str;
          default = { };
          description = ''
            Extra HTTP headers sent by the probe. blackbox_exporter only
            reads headers from the module config, so a probe with headers
            gets a generated http_custom_<name> module; http probes only.
          '';
        };

        timeout = lib.mkOption {
          type = lib.types.nullOr lib.types.str;
          default = null;
          description = ''
            Timeout for this probe, overriding the 30s default probe
            timeout (http probes only). blackbox_exporter only reads
            the timeout from the module config, so a probe with a timeout
            gets a generated http_custom_<name> module and is scraped from
            the slow blackbox job, whose scrape budget allows the longer
            wait. Use for endpoints whose probe is legitimately slower
            than the default budget.
          '';
        };
      };
    };

  servicesWithWeb = lib.filterAttrs (_: svc: svc.web != null) services;
  adminWeb = lib.filterAttrs (_: svc: svc.web.access == "admin-only") servicesWithWeb;
  adminIngress = {
    address = "10.0.2.6";
    port = 8443;
    enable = adminWeb != { } || preview.enable;
  };
  preview = {
    inherit (cfg.agentPreview) enable maxLeases;
    hostname = domainOf "preview" {
      web = {
        domain = null;
        access = "admin-only";
      };
    };
    address = "10.0.1.${toString services.t3code.container.id}";
    webPort = 19999;
    rawRange = "20000-20063";
    protocols = [
      "tcp"
      "udp"
    ];
    certName = "agent-preview.${domain}";
  };

  httpProbeTargets = lib.mapAttrsToList (
    name: svc:
    let
      web = svc.web;
      baseModule = if web.probe.unauth then "http_unauth" else "http_2xx";
      # blackbox_exporter cannot take headers or a timeout per probe, so a
      # probe with either selects a generated http_custom_<name> module
      # (monitoring.nix derives it from baseModule + headers/timeout).
      custom = web.probe.headers != { } || web.probe.timeout != null;
    in
    {
      inherit name;
      # The host probe is not a tailnet client; probe restricted backends directly.
      url =
        if
          lib.elem web.access [
            "admin-only"
            "tailnet-only"
          ]
        then
          "http://10.0.1.${toString svc.container.id}:${toString web.port}${web.probe.path}"
        else
          "https://${domainOf name svc}${web.probe.path}";
      module = if custom then "http_custom_${name}" else baseModule;
    }
    // lib.optionalAttrs custom {
      inherit baseModule;
    }
    // lib.optionalAttrs (web.probe.headers != { }) {
      headers = web.probe.headers;
    }
    // lib.optionalAttrs (web.probe.timeout != null) {
      timeout = web.probe.timeout;
    }
  ) (lib.filterAttrs (_: svc: svc.web != null && svc.web.probe.enable) servicesWithWeb);

  domainOf = name: svc: if svc.web.domain != null then svc.web.domain else "${name}.${domain}";

  # Temporary app-origin overlap. tsidp has exactly one vhost/issuer at a time.
  legacyDomainOf =
    name: svc:
    let
      primary = domainOf name svc;
    in
    if svc.web.access == "public" || name == "tsidp" then
      null
    else
      "${lib.removeSuffix ".${domain}" primary}.internal.${domain}";

  webRoutes = lib.concatLists (
    lib.mapAttrsToList (
      name: svc:
      let
        legacy = legacyDomainOf name svc;
      in
      [
        {
          inherit svc;
          host = domainOf name svc;
          legacyRedirect = false;
        }
      ]
      ++ lib.optional (legacy != null) {
        inherit svc;
        host = legacy;
        # These apps have a single configured browser origin. Retain old
        # bookmarks via an ACL-checked, uncached redirect, not a second origin.
        legacyRedirect = lib.elem name [
          "ff"
          "grafana"
          "headplane"
          "outline"
        ];
        canonical = domainOf name svc;
      }
    ) servicesWithWeb
  );

  rawEntries = lib.concatMap (
    name:
    map (raw: {
      inherit name raw;
      id = services.${name}.container.id;
    }) services.${name}.raw
  ) (lib.attrNames services);

  publicRawEntries = lib.filter (e: e.raw.access == "public") rawEntries;
  recordEntries = lib.filter (e: e.raw.record != null) rawEntries;

  rawFirewall = import ./raw-firewall.nix {
    inherit
      lib
      services
      adminIngress
      preview
      ;
    nginxAddress =
      if hasContainers && config.polpetta.containers ? nginx then
        "10.0.1.${toString config.polpetta.containers.nginx.id}"
      else
        null;
  };

  tcpProbeTargets = map (e: {
    name = e.name;
    address = "10.0.1.${toString e.id}:${toString e.raw.port}";
  }) (lib.filter (e: e.raw.probe.enable) rawEntries);

  remotePortOf = raw: if raw.remotePort == null then raw.port else raw.remotePort;

  # The web edge must not be able to reach restricted tiers; nginx enforces
  # on the proxy_protocol-restored client address, so ordering matters.
  externalIps =
    if cfg.externalTrafficFrom != null then
      cfg.externalTrafficFrom
    else
      throw "polpetta.services: a non-public web endpoint exists but polpetta.externalTrafficFrom is null (it is set by the nginx container definition)";

  aclLines =
    access:
    if access == "public" then
      [ ]
    else
      (map (ip: "  deny ${ip};") externalIps)
      ++ lib.optional (lib.elem access [
        "tailnet"
        "tailnet-only"
      ]) "  allow 100.64.0.0/10;"
      ++ lib.optionals (access != "tailnet-only") [
        "  allow 10.0.0.0/8;"
        "  allow 192.168.0.0/16;"
      ]
      ++ [ "  deny all;" ];

  vhostLines =
    route:
    let
      web = route.svc.web;
      admin = web.access == "admin-only";
      extraLines = lib.filter (l: l != "") (
        lib.optionals (web.nginx.extraConfig != "") (lib.splitString "\n" web.nginx.extraConfig)
      );
    in
    [ "server {" ]
    ++ (
      if admin then
        [ "  listen ${toString adminIngress.port} ssl;" ]
      else
        [
          "  listen 443 ssl;"
          # QUIC for HTTP/3: udp/443 is DNAT'd from the vps edge next to the tcp
          # one. The reuseport socket lives on the default_server block; these
          # plain listeners share it, servers are selected by SNI like on tcp.
          "  listen 443 quic;"
          "  listen 4443 ssl proxy_protocol;"
        ]
    )
    ++ [
      "  http2 on;"
      ""
      "  server_name ${route.host};"
      ""
      "  include /etc/nginx/snippets/tls.conf;"
    ]
    ++ lib.optional (!admin) "  include /etc/nginx/snippets/headers.conf;"
    ++ lib.optional admin "  include /etc/nginx/snippets/security-headers.conf;"
    ++ (
      if admin then
        (map (ip: "  deny ${ip};") externalIps)
        ++ [
          "  allow 100.64.0.0/10;"
          "  deny all;"
        ]
      else if web.allowedSources == null then
        aclLines web.access
      else
        (map (ip: "  deny ${ip};") externalIps)
        ++ (map (cidr: "  allow ${cidr};") web.allowedSources)
        ++ [ "  deny all;" ]
    )
    ++ (
      if route.legacyRedirect then
        [
          # try_files runs after the access phase; a direct return here would
          # bypass allow/deny. Do not expose or cache a redirect on denied requests.
          "  root /var/empty;"
          "  location / { try_files \"\" @canonical; }"
          "  location @canonical {"
          "    add_header Cache-Control no-store always;"
          "    return 307 https://${route.canonical}$request_uri;"
          "  }"
        ]
      else
        [
          "  location / {"
          "    include /etc/nginx/snippets/proxy.conf;"
        ]
        ++ map (l: "      ${l}") extraLines
        ++ [ "  }" ]
    )
    ++ [ "}" ];

  # proxy.conf resolves its upstream through $backend, which the vhost include
  # defines; per-service vhosts are generated, nginx.conf only carries
  # infrastructure blocks.
  backendMapLines = map (
    { host, svc, ... }: "  ${host}  10.0.1.${toString svc.container.id}:${toString svc.web.port};"
  ) webRoutes;

  previewVhost = # nginx
    ''
      server {
        listen ${toString adminIngress.port} ssl;
        http2 on;
        server_name *.${preview.hostname};
        ssl_certificate /certs/live/${preview.certName}/fullchain.pem;
        ssl_certificate_key /certs/live/${preview.certName}/privkey.pem;
        include /etc/nginx/snippets/security-headers.conf;
        ${lib.concatMapStringsSep "\n" (ip: "deny ${ip};") externalIps}
        allow 100.64.0.0/10;
        deny all;
        if ($ssl_server_name != $host) { return 421; }
        add_header Cache-Control "no-store" always;
        location / {
          set $backend ${preview.address}:${toString preview.webPort};
          include /etc/nginx/snippets/proxy.conf;
          proxy_hide_header Cache-Control;
          proxy_buffering off;
          proxy_request_buffering off;
          proxy_read_timeout 30m;
          proxy_send_timeout 30m;
        }
      }
    '';

  nginxVhostsText = lib.concatStringsSep "\n" (
    [
      "# Generated from polpetta.services. Do not edit."
      ""
    ]
    ++ lib.optionals (servicesWithWeb != { } || preview.enable) (
      [
        # Use the selected vhost, not the untrusted Host header, to pick the
        # backend. In particular regular listeners must never proxy admin UIs.
        "map $server_name $backend {"
      ]
      ++ backendMapLines
      ++ [
        "  default \"\";"
        "}"
        ""
      ]
      ++ lib.optionals (adminWeb != { } || preview.enable) [
        "server {"
        "  listen ${toString adminIngress.port} ssl default_server;"
        "  ssl_reject_handshake on;"
        "  return 444;"
        "}"
        ""
      ]
      ++ lib.concatMap (route: vhostLines route ++ [ "" ]) webRoutes
      ++ lib.optional preview.enable previewVhost
    )
  );

  # Public raw ports projected as DNAT forwards for the vps edge:
  # <vps public IP>:<remotePort> -> 10.0.1.<id>:<port>, carried over the
  # wireguard tunnel with the source address preserved (no SNAT), so
  # services see real client IPs and the vps conntrack reverses the
  # translation on replies.
  dnatForwards = map (e: {
    proto = e.raw.proto;
    port = remotePortOf e.raw;
    target = "10.0.1.${toString e.id}";
    targetPort = e.raw.port;
  }) publicRawEntries;

  bind9Records =
    # bind zone
    ''
      ; Generated from polpetta.services raw entries with a `record`.
      ; Included from wg-public.zone; change services, not this file.

      ${lib.concatStringsSep "\n" (map (e: "${e.raw.record} IN A 10.0.1.${toString e.id}") recordEntries)}
    '';

  duplicates =
    list: lib.attrNames (lib.filterAttrs (_: v: lib.length v > 1) (lib.groupBy (x: x) list));

  webDomains = map (route: route.host) webRoutes;
  # Owners reserved by the hand-written nginx and split-DNS configuration.
  reservedHosts = map lib.toLower (
    [ domain ]
    ++ map (label: "${label}.${domain}") [
      "www"
      "qr"
      "internal"
      "ns"
      "quote-book"
      "external"
      "derp"
    ]
  );
  allHosts = map lib.toLower (webDomains ++ map (e: "${e.raw.record}.${domain}") recordEntries);

  assertionEntries =
    let
      nameRe = "[a-zA-Z0-9][a-zA-Z0-9-]*";
      parsePublishedPort =
        spec:
        let
          m = builtins.match "([^:]+:)?([0-9]+)(/(tcp|udp))?" spec;
        in
        if m == null then
          null
        else
          {
            port = lib.toInt (builtins.elemAt m 1);
            proto = if builtins.elemAt m 3 == null then "tcp" else builtins.elemAt m 3;
          };
      publishedPorts = lib.concatLists (
        lib.mapAttrsToList (
          name: svc:
          map (spec: {
            inherit name spec svc;
            parsed = parsePublishedPort spec;
          }) svc.container.ports
        ) services
      );
      unmatchedPublishedPorts = lib.filter (
        p:
        p.parsed == null || !(lib.any (r: r.port == p.parsed.port && r.proto == p.parsed.proto) p.svc.raw)
      ) publishedPorts;
      publishedWebPorts = lib.filter (
        p:
        p.parsed != null && p.svc.web != null && p.parsed.proto == "tcp" && p.parsed.port == p.svc.web.port
      ) publishedPorts;
    in
    [
      {
        assertion = publishedWebPorts == [ ];
        message = "polpetta.services: do not publish web backend ports in container.ports: ${
          lib.concatStringsSep ", " (map (p: "${p.name} (${p.spec})") publishedWebPorts)
        }";
      }
      {
        assertion = unmatchedPublishedPorts == [ ];
        message = "polpetta.services: every port in container.ports must have a matching raw entry: ${
          lib.concatStringsSep ", " (map (p: "${p.name} (${p.spec})") unmatchedPublishedPorts)
        }";
      }
      {
        assertion = lib.all (name: builtins.match nameRe name != null) (lib.attrNames services);
        message = "polpetta.services: service names must match ${nameRe}";
      }
      {
        assertion = lib.all (svc: svc.web.allowedSources == null) (lib.attrValues adminWeb);
        message = "polpetta.services: admin-only web endpoints cannot override allowedSources";
      }
      {
        assertion = lib.all (svc: lib.all (name: services ? ${name}) svc.web.integrationClients) (
          lib.attrValues servicesWithWeb
        );
        message = "polpetta.services: web integrationClients must name declared services";
      }
      {
        assertion = duplicates (reservedHosts ++ allHosts) == [ ];
        message = "polpetta.services: duplicate web, static or raw DNS names: ${
          lib.concatStringsSep ", " (duplicates (reservedHosts ++ allHosts))
        }";
      }
      {
        # Only public raw entries are forwarded from the edge, so only their
        # remote ports can collide on the vps; local/tailnet ports never
        # leave the bridge and may repeat across containers.
        assertion =
          duplicates (map (e: "${e.raw.proto}-${toString (remotePortOf e.raw)}") publicRawEntries) == [ ];
        message = "polpetta.services: duplicate remote ports on public raw entries: ${
          lib.concatStringsSep ", " (
            duplicates (map (e: "${e.raw.proto}-${toString (remotePortOf e.raw)}") publicRawEntries)
          )
        }";
      }
      {
        assertion = lib.all (
          e:
          e.raw.proto == "tcp"
          && e.raw.probe.unauth == false
          && e.raw.probe.path == ""
          && e.raw.probe.headers == { }
          && e.raw.probe.timeout == null
        ) (lib.filter (e: e.raw.probe.enable) rawEntries);
        message = "polpetta.services: raw probes must be tcp with the http-only probe options (unauth, path, headers, timeout) unset";
      }
      {
        assertion = lib.all (
          d: lib.hasSuffix ".${domain}" d && builtins.match nameRe (lib.removeSuffix ".${domain}" d) != null
        ) (lib.mapAttrsToList domainOf servicesWithWeb);
        message = "polpetta.services: canonical app web domains must be single-label hosts under ${domain}";
      }
    ];
in
{
  options.polpetta = {
    services = lib.mkOption {
      description = "Service definitions: one container plus its exposure.";
      default = { };
      type = lib.types.attrsOf (
        lib.types.submodule (
          { name, ... }:
          {
            options = {
              container = lib.mkOption {
                type = containerSubmodule;
                description = "The service's single container (mirrored into polpetta.containers).";
              };

              web = lib.mkOption {
                description = "Proxied HTTP endpoint; its presence generates the nginx vhost.";
                default = null;
                type = lib.types.nullOr (
                  lib.types.submodule {
                    options = {
                      port = lib.mkOption {
                        type = lib.types.port;
                        description = "Port the application listens on inside the container.";
                      };

                      access = lib.mkOption {
                        type = lib.types.enum [
                          "public"
                          "tailnet"
                          "local"
                          "tailnet-only"
                          "admin-only"
                        ];
                        description = "Who can reach this endpoint.";
                      };

                      allowedSources = lib.mkOption {
                        type = lib.types.nullOr (lib.types.listOf cidrType);
                        default = null;
                        description = "Explicit IPv4 sources for a private web route, replacing the access tier ACL.";
                      };

                      integrationClients = lib.mkOption {
                        type = lib.types.listOf lib.types.str;
                        default = [ ];
                        description = "Trusted service names allowed to connect directly to this web backend on the container bridge.";
                      };

                      domain = lib.mkOption {
                        type = lib.types.nullOr lib.types.str;
                        default = null;
                        description = "Override the default web hostname (<name>.${domain}).";
                      };

                      probe = lib.mkOption {
                        description = "Blackbox http probe of this endpoint, generated into polpetta.generated.probeHttpTargets.";
                        default = { };
                        type = probeSubmodule true;
                      };

                      nginx.extraConfig = lib.mkOption {
                        type = lib.types.lines;
                        default = "";
                        description = "Raw nginx directives injected into the generated location / block.";
                      };
                    };
                  }
                );
              };

              raw = lib.mkOption {
                description = "Raw TCP/UDP port forwards, independent of the web endpoint.";
                default = [ ];
                type = lib.types.listOf (
                  lib.types.submodule {
                    options = {
                      port = lib.mkOption {
                        type = lib.types.port;
                        description = "Port the application listens on inside the container.";
                      };

                      proto = lib.mkOption {
                        type = lib.types.enum [
                          "tcp"
                          "udp"
                        ];
                        default = "tcp";
                        description = "Protocol to forward.";
                      };

                      access = lib.mkOption {
                        type = lib.types.enum [
                          "public"
                          "tailnet"
                          "local"
                        ];
                        description = "Who can reach this port.";
                      };

                      remotePort = lib.mkOption {
                        type = lib.types.nullOr lib.types.port;
                        default = null;
                        description = "Port opened on the vps; defaults to port.";
                      };

                      allowedSources = lib.mkOption {
                        type = lib.types.nullOr (lib.types.listOf cidrType);
                        default = null;
                        description = ''
                          Optional IPv4/CIDR allowlist replacing the tier's default
                          source ranges. Host-originated traffic is exempt; public
                          forwards arriving on wg0 are allowed independently.
                        '';
                      };

                      record = lib.mkOption {
                        type = lib.types.nullOr (lib.types.strMatching "[a-zA-Z0-9]([a-zA-Z0-9-]*[a-zA-Z0-9])?");
                        default = null;
                        description = "bind9 record name pointing at the container IP.";
                      };

                      probe = lib.mkOption {
                        type = probeSubmodule false;
                        default = { };
                        description = "Blackbox tcp_connect probe of this port, generated into polpetta.generated.probeTcpTargets.";
                      };
                    };
                  }
                );
              };
            };
          }
        )
      );
    };

    webDomains = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      readOnly = true;
      default = lib.mapAttrsToList domainOf servicesWithWeb;
      description = "Generated nginx vhost names for local HTTP probes.";
    };

    agentPreview = {
      enable = lib.mkEnableOption "admin-only agent preview forwarding (provision its TLS certificate first)";
      maxLeases = lib.mkOption {
        type = lib.types.ints.between 1 64;
        default = 16;
        description = "Global limit for active agent preview leases.";
      };
    };

    externalTrafficFrom = lib.mkOption {
      description = "The addresses public web traffic arrives from (including retiring edges during migration); trusted for real_ip and denied for non-public tiers.";
      type = lib.types.nullOr (lib.types.listOf lib.types.str);
      default = null;
    };

    generated = {
      adminIngress = lib.mkOption {
        type = lib.types.attrs;
        readOnly = true;
        default = adminIngress;
        description = "Dedicated subnet-routed admin web ingress settings.";
      };

      agentPreview = lib.mkOption {
        type = lib.types.attrs;
        readOnly = true;
        default = preview;
        description = "Resolved preview ingress settings shared by the relay, firewall, DNS and Headscale.";
      };

      adminDnsRecords = lib.mkOption {
        type = lib.types.lines;
        readOnly = true;
        default = lib.concatMapStrings (
          name: "${domainOf name adminWeb.${name}}. IN A ${adminIngress.address}\n"
        ) (lib.attrNames adminWeb);
        description = "Admin web DNS overrides for the tailnet apex zone.";
      };

      legacyAdminDnsRecords = lib.mkOption {
        type = lib.types.lines;
        readOnly = true;
        default = lib.concatMapStrings (
          name: "${legacyDomainOf name adminWeb.${name}}. IN A ${adminIngress.address}\n"
        ) (lib.attrNames adminWeb);
        description = "Temporary admin web DNS overrides for the tailnet internal zone.";
      };

      rawFirewallFile = lib.mkOption {
        description = "nftables rules enforcing raw endpoint tiers and source allowlists.";
        type = lib.types.package;
        readOnly = true;
      };

      nginxVhostsFile = lib.mkOption {
        description = "nginx vhosts generated from all web endpoints.";
        type = lib.types.package;
        readOnly = true;
      };

      dnatForwards = lib.mkOption {
        description = "DNAT forwards for public raw ports, applied on the vps edge over the wireguard tunnel.";
        type = lib.types.listOf (
          lib.types.submodule {
            options = {
              proto = lib.mkOption {
                type = lib.types.enum [
                  "tcp"
                  "udp"
                ];
              };
              port = lib.mkOption {
                type = lib.types.port;
                description = "Port opened on the vps.";
              };
              target = lib.mkOption {
                type = lib.types.str;
                description = "Container IP the port is forwarded to.";
              };
              targetPort = lib.mkOption {
                type = lib.types.port;
                description = "Port the application listens on inside the container.";
              };
            };
          }
        );
        readOnly = true;
      };

      rebindNames = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        readOnly = true;
        description = "Split-DNS names generated from configured web and raw endpoints.";
      };

      bind9Records = lib.mkOption {
        description = "bind9 zone records fragment for raw entries with a record.";
        type = lib.types.str;
        readOnly = true;
      };

      probeHttpTargets = lib.mkOption {
        description = "Blackbox http probe targets ({ name, url, module } plus baseModule, headers and timeout when the probe sets them) for all web endpoints.";
        type = lib.types.listOf lib.types.attrs;
        readOnly = true;
      };

      probeTcpTargets = lib.mkOption {
        description = "Blackbox tcp probe targets ({ name, address }) for raw entries flagged probe.";
        type = lib.types.listOf lib.types.attrs;
        readOnly = true;
      };
    };
  };

  config = lib.mkMerge [
    {
      assertions =
        assertionEntries
        ++ lib.optionals preview.enable [
          {
            assertion = services ? t3code;
            message = "polpetta.agentPreview requires T3 Code";
          }
          {
            assertion = lib.all (d: d != preview.hostname && !lib.hasSuffix ".${preview.hostname}" d) (
              map lib.toLower (webDomains ++ map (e: "${e.raw.record}.${domain}") recordEntries)
            );
            message = "polpetta.agentPreview reserves the preview hostname and its subdomains";
          }
        ];

      polpetta.generated = {
        dnatForwards = dnatForwards;

        probeHttpTargets = httpProbeTargets;
        probeTcpTargets = tcpProbeTargets;

        # Pure data: defined on every host importing this module (the vps
        # consumes the edge DNAT projection), even where nothing deploys it.
        nginxVhostsFile = pkgs.writeText "polpetta-services-vhosts.conf" nginxVhostsText;
        rebindNames =
          webDomains
          ++ map (e: "${e.raw.record}.${domain}") recordEntries
          ++ lib.optional preview.enable preview.hostname;
        bind9Records = bind9Records;
        rawFirewallFile = pkgs.writeText "polpetta-raw-firewall.nft" rawFirewall.ruleset;
      };
    }
    # Mirroring is the only container-dependent part: service files keep
    # evaluating on hosts without the containers module, where this turns into
    # a no-op.
    (lib.optionalAttrs hasContainers {
      # web implies the nginx vhost; a container-level `useNginx = false` cannot
      # win here (the vhost would point at a container nginx never waits for).
      polpetta.containers = lib.mapAttrs (
        name: svc: svc.container // lib.optionalAttrs (svc.web != null) { useNginx = true; }
      ) services;
    })
  ];
}
