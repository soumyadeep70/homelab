# Jellyfin (media server). Private on purpose: Cloudflare restricts streaming video through its proxy.
#
# Compose version: container with `${MEDIA_DIR}:/media:ro`; GPU access via an untracked compose.override.yml.
# Native version : services.jellyfin; the library path is just a directory; GPU access is two group
#                  memberships behind one option.
{ config, lib, ... }:
let
  cfg = config.homelab;
  j = cfg.jellyfin;
  jcfg = config.services.jellyfin;
in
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

  config = lib.mkIf (cfg.enable && j.enable) {
    services.jellyfin = {
      enable = true;
      openFirewall = false; # Jellyfin binds all interfaces; the default-deny firewall is what hides it
    };

    users.users.jellyfin.extraGroups = lib.mkIf j.hardwareAcceleration [
      "video"
      "render"
    ];

    systemd.services.jellyfin.environment.JELLYFIN_PublishedServerUrl = "https://${j.subdomain}.${cfg.domain.admin}";

    # Create the library directory if it is missing; never touch an existing one.
    systemd.tmpfiles.rules = [ "d ${j.mediaDir} - - - - -" ];

    homelab.services.jellyfin = {
      units = [ "jellyfin" ];
      route = {
        inherit (j) subdomain;
        port = cfg.ports.jellyfin;
      };
      backup.paths = [ jcfg.dataDir ]; # the transcode/image cache is in /var/cache and is not backed up
    };
  };
}
