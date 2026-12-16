# Jellyfin (media server). Private on purpose: Cloudflare restricts streaming video through its proxy.
#
# Compose version: container with `${MEDIA_DIR}:/media:ro`; GPU access via an untracked compose.override.yml.
# Native version : services.jellyfin; the library path is just a directory; GPU access is two group
#                  memberships behind one option.
{
  config,
  lib,
  ...
}:
{
  options.homelab.jellyfin = {
    enable = lib.mkEnableOption "Jellyfin";
    subdomain = lib.mkOption {
      type = lib.types.str;
      default = "media";
    };
    mediaDir = lib.mkOption {
      type = lib.types.path;
      default = "/srv/media";
      description = "Where your library lives. Add it as a library in Jellyfin's UI; it is only ever read.";
    };
    hardwareAcceleration = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        Put the jellyfin user in `video` and `render` so VAAPI/QSV transcoding can use /dev/dri.
        Driver packages (hardware.graphics.*) are host-specific and belong in the host's configuration.
      '';
    };
  };

  config = lib.mkIf (config.homelab.enable && config.homelab.jellyfin.enable) {
    services.jellyfin = {
      enable = true;
      openFirewall = false; # Jellyfin binds all interfaces; the default-deny firewall is what hides it
    };

    users.users.jellyfin.extraGroups = lib.mkIf config.homelab.jellyfin.hardwareAcceleration [
      "video"
      "render"
    ];

    systemd.services.jellyfin.environment.JELLYFIN_PublishedServerUrl =
      "https://${config.homelab.jellyfin.subdomain}.${config.homelab.domain.admin}";

    # Create the library directory if it is missing; never touch an existing one.
    systemd.tmpfiles.rules = [ "d ${config.homelab.jellyfin.mediaDir} - - - - -" ];

    homelab.services.jellyfin = {
      units = [ "jellyfin" ];
      route = {
        inherit (config.homelab.jellyfin) subdomain;
        port = config.homelab.ports.jellyfin;
      };
      backup.paths = [ config.services.jellyfin.dataDir ]; # the transcode/image cache is in /var/cache and is not backed up
      # Jellyfin's databases (jellyfin.db, library.db, plugin databases) live in <dataDir>/data. The glob is
      # filtered at runtime: only files that really are SQLite databases are snapshotted.
      backup.sqlite = [ "${config.services.jellyfin.dataDir}/data/*.db" ];
    };
  };
}
