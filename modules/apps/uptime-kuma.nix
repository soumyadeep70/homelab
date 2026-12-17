# Uptime Kuma (status page / monitors). State is embedded SQLite.
{
  config,
  lib,
  ...
}:
{
  options.homelab.uptimeKuma = {
    enable = lib.mkEnableOption "Uptime Kuma";
    subdomain = lib.mkOption {
      type = lib.types.str;
      default = "status";
    };
  };

  config = lib.mkIf (config.homelab.enable && config.homelab.uptimeKuma.enable) {
    services.uptime-kuma = {
      enable = true;
      settings = {
        HOST = "127.0.0.1";
        PORT = toString config.homelab.ports.uptimeKuma;
      };
    };

    homelab.services.uptime-kuma = {
      units = [ "uptime-kuma" ];
      route = {
        inherit (config.homelab.uptimeKuma) subdomain;
        port = config.homelab.ports.uptimeKuma;
      };
      # DynamicUser + StateDirectory: the real directory is under /var/lib/private.
      backup.paths = [ "/var/lib/private/uptime-kuma" ];
      # kuma.db runs in WAL mode (server/database.js sets journal_mode = WAL): snapshot it, never copy it raw.
      backup.sqlite = [ "/var/lib/private/uptime-kuma/kuma.db" ];
    };
  };
}
