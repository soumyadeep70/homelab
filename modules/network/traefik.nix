# Traefik: the single entry point of the admin plane (wildcard TLS via Cloudflare DNS-01).
#
# Compose version: Docker provider reading container labels + a file provider for AdGuard/Traefik UI.
# Native version : one file provider, generated from the service registry (`homelab.services.*.route`).
#                  No Docker socket, no socket-proxy, no labels.
{
  config,
  lib,
  ...
}:
let
  cfg = config.homelab;
  tcfg = config.services.traefik;
  p = cfg.ports;

  fqdn = sub: "${sub}.${cfg.domain.admin}";
  routed = lib.filterAttrs (_: s: s.route != null) cfg.services;

  mkRouter = name: s: {
    rule = "Host(`${fqdn s.route.subdomain}`)";
    entryPoints = [ "websecure" ];
    middlewares = [ "ts-only" ];
    service = name;
  };
  mkService = _: s: {
    loadBalancer.servers = [ { url = "http://127.0.0.1:${toString s.route.port}"; } ];
  };
in
{
  config = lib.mkIf cfg.enable {
    sops.secrets."cloudflare/dns-api-token" = { };

    # Rendered at activation into /run/secrets/rendered; read by systemd (root) as an EnvironmentFile.
    sops.templates."traefik.env" = {
      content = ''
        CF_DNS_API_TOKEN=${config.sops.placeholder."cloudflare/dns-api-token"}
      '';
      restartUnits = [ "traefik.service" ]; # a rotated token takes effect on the next deploy
    };

    services.traefik = {
      enable = true;
      environmentFiles = [ config.sops.templates."traefik.env".path ];

      # NOTE: with environmentFiles set, the nixpkgs module runs `envsubst` over this file.
      # Never put a literal `$` in the static configuration.
      staticConfigOptions = {
        global = {
          checkNewVersion = false;
          sendAnonymousUsage = false;
        };
        log.level = "INFO";
        api.dashboard = true;
        ping = { };
        metrics.prometheus = { };

        entryPoints = {
          web = {
            address = ":${toString p.http}";
            http.redirections.entryPoint = {
              to = "websecure";
              scheme = "https";
            };
          };
          websecure = {
            address = ":${toString p.https}";
            http.tls = {
              certResolver = "le";
              domains = [
                {
                  main = cfg.domain.admin;
                  sans = [ "*.${cfg.domain.admin}" ];
                }
              ];
            };
          };
          # API, ping and metrics live here, on loopback. Alloy scrapes it; nothing else needs it.
          traefik.address = "127.0.0.1:${toString p.traefikInternal}";
        };

        certificatesResolvers.le.acme = {
          email = cfg.acme.email;
          storage = "${tcfg.dataDir}/acme.json";
          dnsChallenge.provider = "cloudflare";
        }
        // lib.optionalAttrs cfg.acme.useStaging {
          caServer = "https://acme-staging-v02.api.letsencrypt.org/directory";
        };

        providers.file.watch = true; # `filename` is injected by the nixpkgs module
      };

      dynamicConfigOptions.http = {
        middlewares.ts-only.ipAllowList.sourceRange = cfg.tailnetCidrs; # defence in depth behind the firewall
        routers = lib.mapAttrs mkRouter routed // {
          traefik-ui = {
            rule = "Host(`${fqdn "traefik"}`)";
            entryPoints = [ "websecure" ];
            middlewares = [ "ts-only" ];
            service = "api@internal";
          };
        };
        services = lib.mapAttrs mkService routed;
      };
    };

    homelab.services.traefik = {
      units = [ "traefik" ];
      backup.paths = [ tcfg.dataDir ]; # acme.json: avoids re-issuing the wildcard after a restore
    };
  };
}
