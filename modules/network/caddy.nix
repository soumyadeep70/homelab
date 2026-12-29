# Caddy: the single entry point of the admin plane.
#
# The wildcard certificate comes from `security.acme` (lego, Cloudflare DNS-01) rather than from Caddy
# itself, so the stock `pkgs.caddy` is enough: no plugin build and no vendor hash to maintain.
# Virtual hosts are generated from the service registry (`homelab.services.*.route`).
{
  config,
  lib,
  ...
}:
let
  inherit (config.homelab.domain) admin;
  routed = lib.filterAttrs (_: s: s.route != null) config.homelab.services;

  # Defence in depth behind the firewall: anything outside the tailnet gets a 403.
  tsOnly = ''
    @outside not remote_ip ${toString config.homelab.tailnetCidrs}
    respond @outside 403
  '';

  mkHost = handler: {
    useACMEHost = admin;
    extraConfig = tsOnly + handler;
  };
in
{
  config = lib.mkIf config.homelab.enable {
    sops.secrets."cloudflare/dns-api-token" = { };

    security.acme = {
      acceptTerms = true;
      certs.${admin} = {
        domain = admin;
        extraDomainNames = [ "*.${admin}" ];
        inherit (config.homelab.acme) email;
        dnsProvider = "cloudflare";
        dnsResolver = "1.1.1.1:53"; # propagation checks must not go through this host's own DNS
        credentialFiles.CF_DNS_API_TOKEN_FILE = config.sops.secrets."cloudflare/dns-api-token".path;
        inherit (config.services.caddy) group;
        server = lib.mkIf config.homelab.acme.useStaging "https://acme-staging-v02.api.letsencrypt.org/directory";
      };
    };

    services.caddy = {
      enable = true;
      # HTTP/3 is left off: the firewall opens only TCP for the HTTPS port.
      globalConfig = ''
        admin 127.0.0.1:${toString config.homelab.ports.caddyAdmin}
        http_port ${toString config.homelab.ports.http}
        https_port ${toString config.homelab.ports.https}
        servers {
          protocols h1 h2
        }
        metrics
      '';
      virtualHosts =
        lib.mapAttrs' (
          _: s:
          lib.nameValuePair "${s.route.subdomain}.${admin}" (
            mkHost "reverse_proxy 127.0.0.1:${toString s.route.port}\n"
          )
        ) routed
        // {
          # Any other name under the admin domain.
          "*.${admin}" = mkHost "respond 404\n";
        };
    };

    homelab.services.caddy = {
      units = [ "caddy" ];
      backup.paths = [ "/var/lib/acme" ]; # account key and certificate: avoids re-issuing after a restore
    };
  };
}
