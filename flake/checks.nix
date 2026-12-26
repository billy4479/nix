{
  pkgs,
  hosts,
  inputs,
  system,
  overlays,
  domain,
}:
{
  agent-vm = (pkgs.callPackage ../packages/agent-vm { }).tests.broker;
  agent-preview = pkgs.callPackage ../packages/agent-preview { };
  searxng-cli = (pkgs.callPackage ../packages/searxng-cli { }).tests.unit;
  aliexpress-cli = (pkgs.callPackage ../packages/aliexpress-cli { }).tests.unit;
  amazon-cli = (pkgs.callPackage ../packages/amazon-cli { }).tests.unit;
  radicale =
    let
      server = hosts.nixosConfigurations.serverone.config;
      service = server.polpetta.services.radicale;
      runtime = import ../services/services/radicale/runtime.nix { inherit pkgs; };
    in
    assert service.web.access == "tailnet-only";
    pkgs.runCommand "radicale-test" { } # sh
      ''
        ${runtime}/bin/python ${../services/services/radicale}/test_landing.py ${service.container.environment.RADICALE_CONFIG}
        touch "$out"
      '';
  shell-syntax = import ../tests/shell-syntax.nix {
    inherit pkgs;
    hosts = {
      serverone = hosts.nixosConfigurations.serverone.config;
      vps-proxy = hosts.nixosConfigurations.vps-proxy.config;
    };
  };
  server-policy = import ../tests/server-policy.nix {
    inherit pkgs domain;
    serverone = hosts.nixosConfigurations.serverone.config;
    vps = hosts.nixosConfigurations.vps-proxy.config;
  };
  monitoring = import ../tests/monitoring.nix {
    inherit pkgs domain;
    ruleFiles = hosts.nixosConfigurations.serverone.config.services.prometheus.ruleFiles;
    scrapeConfigs = hosts.nixosConfigurations.serverone.config.services.prometheus.scrapeConfigs;
    blackboxConfig =
      hosts.nixosConfigurations.serverone.config.services.prometheus.exporters.blackbox.configFile;
    alertmanagerConfig =
      hosts.nixosConfigurations.serverone.config.services.prometheus.alertmanager.configText;
  };
  derp-certificates = pkgs.callPackage ../services/derp-certificates/test.nix { };
  containers-runtime = import ../tests/containers-runtime.nix { inherit pkgs; };
  agent-containers = import ../services/pi/test.nix { inherit pkgs; };
  t3-skills =
    pkgs.runCommand "t3-skill-views-test" { } # sh
      ''
        ${pkgs.python3}/bin/python3 ${../services/agent-runtime/t3-skills-test.py} ${../services/agent-runtime/t3-skills.py}
        touch "$out"
      '';
  public-health-monitor = import ../tests/public-health-monitor.nix {
    inherit pkgs domain;
    vps = hosts.nixosConfigurations.vps-proxy.config;
  };
  repo-hygiene = import ../tests/repo-hygiene.nix { inherit pkgs; };
}
