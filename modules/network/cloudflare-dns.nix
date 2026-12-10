# Keeps `*.<admin domain>  A  <tailnet IP>` (DNS only, never proxied) current in Cloudflare.
#
# Compose version: `make dns-admin`, run by hand after every (re)deploy.
# Native version : a oneshot unit ordered after Tailscale, run at every boot and activation, plus a daily
#                  timer. A rebuilt host gets a new tailnet IP and fixes the record without being asked.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.homelab;

  script = pkgs.writeShellApplication {
    name = "homelab-admin-dns";
    runtimeInputs = [
      pkgs.curl
      pkgs.jq
      config.services.tailscale.package
    ];
    text = ''
      name='*.${cfg.domain.admin}'
      zone_name='${cfg.domain.cloudflareZone}'
      api=https://api.cloudflare.com/client/v4
      token="$(cat "$CREDENTIALS_DIRECTORY/cf-token")"

      # The token is handed to curl through a config on stdin, so it never appears in a process list.
      cf() { printf 'header = "Authorization: Bearer %s"\n' "$token" | curl -fsS -K - "$@"; }

      ip="$(tailscale ip -4 | head -n1)"
      [ -n "$ip" ] || { echo "tailscale has no IPv4 address yet" >&2; exit 1; }

      zone="$(cf -G --data-urlencode "name=$zone_name" "$api/zones" | jq -r '.result[0].id // empty')"
      [ -n "$zone" ] || { echo "zone $zone_name not found (token needs Zone:Zone:Read for it)" >&2; exit 1; }

      rec="$(cf -G --data-urlencode type=A --data-urlencode "name=$name" "$api/zones/$zone/dns_records" | jq -r '.result[0].id // empty')"
      body="$(jq -nc --arg n "$name" --arg ip "$ip" \
        '{type:"A",name:$n,content:$ip,ttl:120,proxied:false,comment:"homelab admin plane (tailnet only)"}')"

      if [ -n "$rec" ]; then method=PUT; url="$api/zones/$zone/dns_records/$rec"; else method=POST; url="$api/zones/$zone/dns_records"; fi
      cf -X "$method" -H 'Content-Type: application/json' --data "$body" "$url" \
        | jq -r 'if .success then "OK: \(.result.name) -> \(.result.content) (DNS only)" else "FAILED: \(.errors)" end'
    '';
  };
in
{
  config = lib.mkIf cfg.enable {
    sops.secrets."cloudflare/dns-api-token" = { };

    systemd.services.homelab-admin-dns = {
      description = "Publish *.${cfg.domain.admin} -> tailnet IP in Cloudflare";
      wantedBy = [ "multi-user.target" ];
      wants = [
        "network-online.target"
        "tailscaled-autoconnect.service"
      ];
      after = [
        "network-online.target"
        "tailscaled-autoconnect.service"
      ];
      serviceConfig = {
        Type = "oneshot";
        ExecStart = lib.getExe script;
        LoadCredential = "cf-token:${config.sops.secrets."cloudflare/dns-api-token".path}";
        Restart = "on-failure";
        RestartSec = "30s";
        DynamicUser = true;
        NoNewPrivileges = true;
        ProtectSystem = "strict";
        ProtectHome = true;
        PrivateTmp = true;
        PrivateDevices = true;
        ProtectKernelTunables = true;
        ProtectKernelModules = true;
        ProtectControlGroups = true;
        RestrictAddressFamilies = [
          "AF_UNIX"
          "AF_INET"
          "AF_INET6"
        ];
        RestrictNamespaces = true;
        LockPersonality = true;
        MemoryDenyWriteExecute = true;
        RestrictRealtime = true;
        SystemCallArchitectures = "native";
        CapabilityBoundingSet = "";
      };
    };

    systemd.timers.homelab-admin-dns = {
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnCalendar = "daily";
        Persistent = true;
        RandomizedDelaySec = "1h";
      };
    };
  };
}
