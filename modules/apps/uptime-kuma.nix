# Uptime Kuma (status page / monitors). State is embedded SQLite.
{ config, lib, ... }:
let
  cfg = config.homelab;
  k = cfg.uptimeKuma;
in
{
  options.homelab.uptimeKuma = {
    enable = lib.mkEnableOption "Uptime Kuma";
    subdomain = lib.mkOption {
      type = lib.types.str;
      default = "status";
    };
  };

  config = lib.mkIf (cfg.enable && k.enable) {
    services.uptime-kuma = {
      enable = true;
      settings = {
        HOST = "127.0.0.1";
        PORT = toString cfg.ports.uptimeKuma;
      };
    };

    homelab.services.uptime-kuma = {
      units = [ "uptime-kuma" ];
      route = {
        inherit (k) subdomain;
        port = cfg.ports.uptimeKuma;
      };
      # DynamicUser + StateDirectory: the real directory is under /var/lib/private.
      backup.paths = [ "/var/lib/private/uptime-kuma" ];
    };
  };
}
