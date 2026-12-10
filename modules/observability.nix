# Grafana Alloy -> Grafana Cloud: host metrics, per-service cgroup metrics, Traefik metrics, journald logs.
#
# Compose version: one container with the Docker socket and /, /proc, /sys, /var/lib/docker mounted in.
# Native version : the nixpkgs Alloy unit (DynamicUser, member of systemd-journal). It reads the host
#                  directly, so every host mount and the Docker socket disappear.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.homelab;
  o = cfg.observability;
  gc = o.grafanaCloud;

  # Units to keep in the systemd collector: everything in the registry plus the plumbing.
  units = lib.unique (
    lib.concatMap (s: s.units) (lib.attrValues cfg.services)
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

  config = lib.mkIf (cfg.enable && o.enable) {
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
      TRAEFIK_METRICS_ADDR = "127.0.0.1:${toString cfg.ports.traefikInternal}";
    };

    services.alloy = {
      enable = true;
      environmentFile = config.sops.templates."alloy.env".path;
      extraFlags = [
        "--server.http.listen-addr=127.0.0.1:${toString cfg.ports.alloy}"
        "--disable-reporting"
      ];
    };

    # URLs and user IDs are identifiers, not credentials: plain environment, token via the env file.
    systemd.services.alloy.environment = {
      GCLOUD_PROM_URL = gc.promUrl;
      GCLOUD_PROM_USER = gc.promUser;
      GCLOUD_LOKI_URL = gc.lokiUrl;
      GCLOUD_LOKI_USER = gc.lokiUser;
    };

    # Alloy's state is a WAL that can be rebuilt; deliberately not part of the registry's backup paths.
  };
}
