# OPTIONAL public plane: Cloudflare Tunnel. Nothing in this flake needs it; every app is private.
#
# Compose version: a container on a separate `public` docker network with no route to `admin`.
# Native version : a hardened systemd unit. The tunnel only ever dials OUT; no port is opened.
#
# Read docs/DESIGN.md ("The public plane") before publishing anything: with one shared network namespace
# the docker-network isolation between planes no longer exists, and the replacement is different.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.homelab;
in
{
  options.homelab.public.enable = lib.mkEnableOption "the Cloudflare Tunnel (public plane); routes are managed in the Cloudflare dashboard";

  config = lib.mkIf (cfg.enable && cfg.public.enable) {
    sops.secrets."cloudflare/tunnel-token" = { };
    sops.templates."cloudflared.env" = {
      content = ''
        TUNNEL_TOKEN=${config.sops.placeholder."cloudflare/tunnel-token"}
      '';
      restartUnits = [ "cloudflared-homelab.service" ];
    };

    systemd.services.cloudflared-homelab = {
      description = "Cloudflare Tunnel (public plane)";
      wantedBy = [ "multi-user.target" ];
      wants = [ "network-online.target" ];
      after = [ "network-online.target" ];
      serviceConfig = {
        ExecStart = "${lib.getExe pkgs.cloudflared} tunnel --no-autoupdate --metrics 127.0.0.1:${toString cfg.ports.cloudflared} run";
        EnvironmentFile = config.sops.templates."cloudflared.env".path;
        Restart = "on-failure";
        RestartSec = "5s";
        DynamicUser = true;
        NoNewPrivileges = true;
        CapabilityBoundingSet = "";
        ProtectSystem = "strict";
        ProtectHome = true;
        PrivateTmp = true;
        PrivateDevices = true;
        ProtectKernelTunables = true;
        ProtectKernelModules = true;
        ProtectKernelLogs = true;
        ProtectControlGroups = true;
        ProtectClock = true;
        ProtectHostname = true;
        RestrictAddressFamilies = [
          "AF_UNIX"
          "AF_INET"
          "AF_INET6"
        ];
        RestrictNamespaces = true;
        RestrictRealtime = true;
        RestrictSUIDSGID = true;
        LockPersonality = true;
        MemoryDenyWriteExecute = true;
        SystemCallArchitectures = "native";
        SystemCallFilter = [ "@system-service" ];
      };
    };

    homelab.services.cloudflared = {
      units = [ "cloudflared-homelab" ];
      # no backup paths: the token and routes live in Cloudflare / sops
    };
  };
}
