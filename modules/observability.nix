# Grafana Alloy -> Grafana Cloud: host metrics, per-service cgroup metrics, Traefik metrics, journald logs.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  # Units to keep in the systemd collector: everything in the registry plus the plumbing.
  units = lib.unique (
    lib.concatMap (s: s.units) (lib.attrValues config.homelab.services)
    ++ [
      "alloy"
      "restic-backups-.*"
      "homelab-.*"
    ]
  );
in
{
  options.homelab.observability = {
    enable = lib.mkEnableOption "Grafana Alloy shipping to Grafana Cloud";
    grafanaCloud = {
      promUrl = lib.mkOption {
        type = lib.types.str;
        example = "https://prometheus-prod-01-eu-west-0.grafana.net/api/prom/push";
      };
      promUser = lib.mkOption { type = lib.types.str; };
      lokiUrl = lib.mkOption {
        type = lib.types.str;
        example = "https://logs-prod-eu-west-0.grafana.net/loki/api/v1/push";
      };
      lokiUser = lib.mkOption { type = lib.types.str; };
    };
  };

  config = lib.mkIf (config.homelab.enable && config.homelab.observability.enable) {
    sops.secrets."grafana-cloud/api-token" = { };
    sops.templates."alloy.env" = {
      content = ''
        GCLOUD_API_TOKEN=${config.sops.placeholder."grafana-cloud/api-token"}
      '';
      restartUnits = [ "alloy.service" ];
    };

    # Triple backslash-free: Alloy string escaping turns `\\.` into the regex `\.`.
    environment.etc."alloy/config.alloy".source = pkgs.replaceVars ../config/alloy/config.alloy {
      UNIT_INCLUDE = "(${lib.concatStringsSep "|" units})\\\\.service";
      TRAEFIK_METRICS_ADDR = "127.0.0.1:${toString config.homelab.ports.traefikInternal}";
    };

    services.alloy = {
      enable = true;
      environmentFile = config.sops.templates."alloy.env".path;
      extraFlags = [
        "--server.http.listen-addr=127.0.0.1:${toString config.homelab.ports.alloy}"
        "--disable-reporting"
      ];
    };

    # URLs and user IDs are identifiers, not credentials: plain environment, token via the env file.
    systemd.services.alloy.environment = {
      GCLOUD_PROM_URL = config.homelab.observability.grafanaCloud.promUrl;
      GCLOUD_PROM_USER = config.homelab.observability.grafanaCloud.promUser;
      GCLOUD_LOKI_URL = config.homelab.observability.grafanaCloud.lokiUrl;
      GCLOUD_LOKI_USER = config.homelab.observability.grafanaCloud.lokiUser;
    };

    # Alloy's state is a WAL that can be rebuilt; deliberately not part of the registry's backup paths.
  };
}
