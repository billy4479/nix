{
  pkgs,
  domain,
  ruleFiles,
  scrapeConfigs,
  blackboxConfig,
  alertmanagerConfig,
}:
let
  scrapes = pkgs.writeText "monitoring-scrapes.json" (builtins.toJSON scrapeConfigs);
  alertmanagerConfigFile = pkgs.writeText "alertmanager.yml" alertmanagerConfig;
  tests = (pkgs.formats.yaml { }).generate "monitoring-rule-tests.yml" {
    rule_files = map toString ruleFiles;
    evaluation_interval = "1m";
    tests = [
      {
        interval = "1m";
        input_series = [
          {
            series = ''up{job="zfs"}'';
            values = "1x6 0x6";
          }
          {
            series = ''zfs_pool_health{pool="zroot"}'';
            values = "0x6";
          }
          {
            series = ''zfs_pool_health{pool="ssd_pool"}'';
            values = "1x6";
          }
        ];
        alert_rule_test = [
          {
            eval_time = "6m";
            alertname = "ZfsPoolMissing";
            exp_alerts = [
              {
                exp_labels = {
                  pool = "hdd_pool";
                  severity = "critical";
                };
                exp_annotations.summary = "Expected ZFS pool hdd_pool is not reported";
              }
            ];
          }
          {
            eval_time = "13m";
            alertname = "ZfsPoolMissing";
            exp_alerts = [ ];
          }
        ];
      }
      {
        interval = "1m";
        input_series = [
          {
            series = ''probe_success{job="blackbox-edge",service="public-edge",instance="https://87.106.25.93/health"}'';
            values = "0x5";
          }
        ];
        alert_rule_test = [
          {
            eval_time = "4m";
            alertname = "PublicEndpointDown";
            exp_alerts = [
              {
                exp_labels = {
                  job = "blackbox-edge";
                  service = "public-edge";
                  instance = "https://87.106.25.93/health";
                  severity = "critical";
                };
                exp_annotations = {
                  summary = "Public endpoint public-edge is unreachable";
                  description = "The edge probe for public-edge (https://87.106.25.93/health) has been failing for more than 3 minutes.";
                };
              }
            ];
          }
        ];
      }
      {
        interval = "1m";
        input_series = [
          {
            series = ''probe_success{job="blackbox-edge",service="public-derp",instance="https://87.106.25.93/derp/probe"}'';
            values = "0x5";
          }
        ];
        alert_rule_test = [
          {
            eval_time = "4m";
            alertname = "PublicEndpointDown";
            exp_alerts = [
              {
                exp_labels = {
                  job = "blackbox-edge";
                  service = "public-derp";
                  instance = "https://87.106.25.93/derp/probe";
                  severity = "critical";
                };
                exp_annotations = {
                  summary = "Public endpoint public-derp is unreachable";
                  description = "The edge probe for public-derp (https://87.106.25.93/derp/probe) has been failing for more than 3 minutes.";
                };
              }
            ];
          }
        ];
      }
      {
        interval = "1m";
        input_series = [
          {
            series = ''probe_success{job="blackbox-edge",service="public-derp"}'';
            values = "1x5";
          }
        ];
        alert_rule_test = [
          {
            eval_time = "4m";
            alertname = "PublicEndpointDown";
            exp_alerts = [ ];
          }
        ];
      }
      {
        interval = "1m";
        input_series = [
          {
            series = "certbot_renew_last_success_seconds";
            values = "0x2400";
          }
        ];
        alert_rule_test = [
          {
            eval_time = "38h";
            alertname = "CertificateRenewalOverdue";
            exp_alerts = [
              {
                exp_labels.severity = "warning";
                exp_annotations = {
                  summary = "Certificate renewal and DERP certificate upload have not completed recently";
                  description = "No successful certificate renewal has been recorded in the last 36 hours.";
                };
              }
            ];
          }
        ];
      }
      {
        interval = "1m";
        input_series = [
          {
            series = "certbot_renew_last_success_seconds";
            values = "0+60x2400";
          }
        ];
        alert_rule_test = [
          {
            eval_time = "38h";
            alertname = "CertificateRenewalOverdue";
            exp_alerts = [ ];
          }
        ];
      }
      {
        interval = "1m";
        input_series = [ ];
        alert_rule_test = [
          {
            eval_time = "61m";
            alertname = "CertificateRenewalOverdue";
            exp_alerts = [
              {
                exp_labels.severity = "warning";
                exp_annotations = {
                  summary = "Certificate renewal and DERP certificate upload have not completed recently";
                  description = "No successful certificate renewal has been recorded in the last 36 hours.";
                };
              }
            ];
          }
        ];
      }
      {
        interval = "1m";
        input_series = [
          {
            series = "postgresql_backup_last_success_seconds";
            values = "0x2400";
          }
        ];
        alert_rule_test = [
          {
            eval_time = "38h";
            alertname = "PostgresqlBackupOverdue";
            exp_alerts = [
              {
                exp_labels.severity = "warning";
                exp_annotations = {
                  summary = "PostgreSQL logical backup has not completed recently";
                  description = "No successful PostgreSQL backup has been recorded in the last 36 hours.";
                };
              }
            ];
          }
        ];
      }
      {
        interval = "1m";
        input_series = [
          {
            series = "postgresql_backup_last_success_seconds";
            values = "0+60x2400";
          }
        ];
        alert_rule_test = [
          {
            eval_time = "38h";
            alertname = "PostgresqlBackupOverdue";
            exp_alerts = [ ];
          }
        ];
      }
      {
        interval = "1m";
        input_series = [ ];
        alert_rule_test = [
          {
            eval_time = "61m";
            alertname = "PostgresqlBackupOverdue";
            exp_alerts = [
              {
                exp_labels.severity = "warning";
                exp_annotations = {
                  summary = "PostgreSQL logical backup has not completed recently";
                  description = "No successful PostgreSQL backup has been recorded in the last 36 hours.";
                };
              }
            ];
          }
        ];
      }
      {
        interval = "1m";
        input_series = [
          {
            series = ''probe_success{job="blackbox-http",service="jackett",instance="http://10.0.1.8:9112/health"}'';
            values = "0x12";
          }
        ];
        alert_rule_test = [
          {
            eval_time = "6m";
            alertname = "ContainerDown";
            exp_alerts = [
              {
                exp_labels = {
                  job = "blackbox-http";
                  service = "jackett";
                  instance = "http://10.0.1.8:9112/health";
                  severity = "critical";
                };
                exp_annotations.summary = "jackett is unreachable";
                exp_annotations.description = "The blackbox probe against http://10.0.1.8:9112/health has been failing for more than 5 minutes.";
              }
            ];
          }
        ];
      }
      {
        # The slow job scrapes every 6m, past the 5m lookback default, so a
        # probe_success sample goes stale between scrapes and the == 0
        # selector would keep resetting the pending timer. last_over_time
        # in the alert must bridge the gap.
        interval = "6m";
        input_series = [
          {
            series = ''probe_success{job="blackbox-http-slow",service="byparr",instance="http://10.0.1.134:8191/health"}'';
            values = "1 0 0";
          }
        ];
        alert_rule_test = [
          {
            eval_time = "13m";
            alertname = "ContainerDown";
            exp_alerts = [
              {
                exp_labels = {
                  job = "blackbox-http-slow";
                  service = "byparr";
                  instance = "http://10.0.1.134:8191/health";
                  severity = "critical";
                };
                exp_annotations.summary = "byparr is unreachable";
                exp_annotations.description = "The blackbox probe against http://10.0.1.134:8191/health has been failing for more than 5 minutes.";
              }
            ];
          }
        ];
      }
      {
        interval = "1m";
        input_series = [
          {
            series = ''node_filesystem_size_bytes{mountpoint="/boot",fstype="vfat",instance="127.0.0.1:9100",host="serverone"}'';
            values = "100x15";
          }
          {
            series = ''node_filesystem_avail_bytes{mountpoint="/boot",fstype="vfat",instance="127.0.0.1:9100",host="serverone"}'';
            values = "15x15";
          }
        ];
        alert_rule_test = [
          {
            eval_time = "11m";
            alertname = "BootPartitionUsageWarning";
            exp_alerts = [
              {
                exp_labels = {
                  mountpoint = "/boot";
                  fstype = "vfat";
                  instance = "127.0.0.1:9100";
                  host = "serverone";
                  severity = "warning";
                };
                exp_annotations = {
                  summary = "/boot on serverone is above 80% usage";
                  description = "/boot on serverone is using 85% of its capacity.";
                };
              }
            ];
          }
          {
            eval_time = "11m";
            alertname = "BootPartitionUsageCritical";
            exp_alerts = [ ];
          }
        ];
      }
      {
        interval = "1m";
        input_series = [
          {
            series = ''node_filesystem_size_bytes{mountpoint="/boot",fstype="vfat",instance="127.0.0.1:9100",host="serverone"}'';
            values = "100x15";
          }
          {
            series = ''node_filesystem_avail_bytes{mountpoint="/boot",fstype="vfat",instance="127.0.0.1:9100",host="serverone"}'';
            values = "5x15";
          }
        ];
        alert_rule_test = [
          {
            eval_time = "11m";
            alertname = "BootPartitionUsageCritical";
            exp_alerts = [
              {
                exp_labels = {
                  mountpoint = "/boot";
                  fstype = "vfat";
                  instance = "127.0.0.1:9100";
                  host = "serverone";
                  severity = "critical";
                };
                exp_annotations = {
                  summary = "/boot on serverone is above 90% usage";
                  description = "/boot on serverone is using 95% of its capacity.";
                };
              }
            ];
          }
        ];
      }
      {
        interval = "1m";
        input_series = [
          {
            series = ''node_vmstat_oom_kill{instance="127.0.0.1:9100",host="serverone"}'';
            values = "0 0 1 1 1";
          }
        ];
        alert_rule_test = [
          {
            eval_time = "3m";
            alertname = "HostOomKill";
            exp_alerts = [
              {
                exp_labels = {
                  instance = "127.0.0.1:9100";
                  host = "serverone";
                  severity = "warning";
                };
                exp_annotations = {
                  summary = "OOM killer terminated a process on serverone";
                  description = "The kernel OOM killer ran on serverone within the last 5 minutes.";
                };
              }
            ];
          }
        ];
      }
      {
        # derper appends an unverified short-lived derpkey* meta-certificate to
        # PeerCertificates; only the verified chain expiry should trigger alerts.
        interval = "1m";
        input_series = [
          {
            series = ''probe_ssl_earliest_cert_expiry{job="blackbox-edge",service="public-derp",instance="https://87.106.25.93/derp/probe"}'';
            values = "864000x70";
          }
          {
            series = ''probe_ssl_last_chain_expiry_timestamp_seconds{job="blackbox-edge",service="public-derp",instance="https://87.106.25.93/derp/probe"}'';
            values = "4752000x70";
          }
        ];
        alert_rule_test = [
          {
            eval_time = "65m";
            alertname = "CertificateExpiringSoon";
            exp_alerts = [ ];
          }
        ];
      }
      {
        interval = "1m";
        input_series = [
          {
            series = ''probe_ssl_last_chain_expiry_timestamp_seconds{job="blackbox-edge",service="public-derp",instance="https://87.106.25.93/derp/probe"}'';
            values = "864000x70";
          }
        ];
        alert_rule_test = [
          {
            eval_time = "65m";
            alertname = "CertificateExpiringSoon";
            exp_alerts = [
              {
                exp_labels = {
                  job = "blackbox-edge";
                  service = "public-derp";
                  instance = "https://87.106.25.93/derp/probe";
                  severity = "warning";
                };
                exp_annotations = {
                  summary = "Certificate for public-derp expires in less than 14 days";
                  description = "The certificate served by https://87.106.25.93/derp/probe expires in 9d 22h 55m 0s.";
                };
              }
            ];
          }
        ];
      }
    ];
  };
in
pkgs.runCommand "monitoring-alert-regression-test"
  {
    nativeBuildInputs = [
      pkgs.prometheus.cli
      pkgs.prometheus-alertmanager
      (pkgs.python3.withPackages (ps: [ ps.pyyaml ]))
    ];
    TZDIR = "${pkgs.tzdata}/share/zoneinfo";
  }
  # sh
  ''
    promtool check rules ${pkgs.lib.escapeShellArgs (map toString ruleFiles)}
    promtool test rules ${tests}
    python ${./edge-probes.py} ${scrapes} ${blackboxConfig} ${domain}
    python ${./alertmanager-telegram.py} ${alertmanagerConfigFile} ${domain}
    touch "$out"
  ''
