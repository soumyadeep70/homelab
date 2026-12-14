# AdGuard Home: DNS + ad blocking for the tailnet.
# DNS on :53 (opened on tailscale0 only), web UI on loopback behind Traefik.
{
  config,
  lib,
  ...
}:
{
  options.homelab.adguard = {
    enable = lib.mkEnableOption "AdGuard Home on the tailnet";
    subdomain = lib.mkOption {
      type = lib.types.str;
      default = "dns";
    };
    upstreamDns = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ "https://dns10.quad9.net/dns-query" ];
      description = "Upstream resolvers (DoH/DoT/plain). Changes made in the UI persist (`mutableSettings`), but these values win on every restart.";
    };
    bootstrapDns = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [
        "9.9.9.10"
        "149.112.112.10"
      ];
      description = "Plain-IP resolvers used once to resolve the upstream hostnames.";
    };
  };

  config = lib.mkIf (config.homelab.enable && config.homelab.adguard.enable) {
    services.adguardhome = {
      enable = true;
      host = "127.0.0.1";
      port = config.homelab.ports.adguardUi;
      openFirewall = false;
      mutableSettings = true;
      settings.dns = {
        bind_hosts = [ "0.0.0.0" ]; # reachable only via tailscale0, see firewall.nix
        port = config.homelab.ports.dns;
        upstream_dns = config.homelab.adguard.upstreamDns;
        bootstrap_dns = config.homelab.adguard.bootstrapDns;
      };
    };

    homelab.services.adguard = {
      units = [ "adguardhome" ];
      route = {
        inherit (config.homelab.adguard) subdomain;
        port = config.homelab.ports.adguardUi;
      };
      # DynamicUser + StateDirectory: the real directory is under /var/lib/private.
      backup.paths = [ "/var/lib/private/AdGuardHome" ];
    };

    # AdGuard cannot bind :53 while the systemd-resolved stub listens on 127.0.0.53:53.
    warnings = lib.optional config.services.resolved.enable ''
      homelab: services.resolved is enabled; its stub listener conflicts with AdGuard on port 53.
      Disable the stub (services.resolved.settings.Resolve.DNSStubListener = "no") or disable resolved.
    '';
  };
}
