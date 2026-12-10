# `homelab-doctor`: the native `make doctor` + `make cloud-check`. Installed on the host; run it as root
# (it reads the decrypted secrets to test the Neon credentials).
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.homelab;
  routed = lib.filterAttrs (_: s: s.route != null) cfg.services;
  firstRoute = lib.head (lib.mapAttrsToList (_: s: s.route.subdomain) routed ++ [ "traefik" ]);
  dbs = lib.filterAttrs (_: s: s.database != null) cfg.services;
  buckets = lib.filterAttrs (_: s: s.storage != null) cfg.services;
  allUnits = lib.unique (lib.concatMap (s: s.units) (lib.attrValues cfg.services));

  doctor = pkgs.writeShellApplication {
    name = "homelab-doctor";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.curl
      pkgs.gawk
      pkgs.glibc.bin # getent
      pkgs.iproute2
      pkgs.postgresql
      config.services.tailscale.package
      config.systemd.package
    ];
    text = ''
      rc=0
      good() { echo "  [ok] $*"; }
      warn() { echo "  [!]  $*"; rc=1; }
      [ "$(id -u)" -eq 0 ] || { echo "run as root (needs to read /run/secrets)"; exit 1; }

      echo "== services"
      for u in ${lib.escapeShellArgs allUnits}; do
        if systemctl is-active --quiet "$u.service"; then good "$u"; else warn "$u is $(systemctl is-active "$u.service" || true)"; fi
      done

      echo "== tailnet and admin DNS"
      if ip="$(tailscale ip -4 2>/dev/null | head -n1)" && [ -n "$ip" ]; then
        good "tailnet IP $ip"
        host='${firstRoute}.${cfg.domain.admin}'
        got="$(getent hosts "$host" | awk '{print $1}' | head -n1 || true)"
        if [ "$got" = "$ip" ]; then good "$host resolves to the tailnet IP"
        else warn "$host resolves to '$got', expected $ip (journalctl -u homelab-admin-dns; DNS may take a minute)"; fi

        echo "== TLS on the admin entrypoint"
        # From the host the request does not come from a tailnet address, so a healthy setup answers 403:
        # a valid certificate (curl verifies it) AND ts-only doing its job.
        code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 10 --resolve "$host:${toString cfg.ports.https}:127.0.0.1" "https://$host/" || true)"
        case "$code" in
          403) good "valid certificate, ts-only rejects non-tailnet sources (403)" ;;
          000) warn "TLS failed: no certificate yet? (journalctl -u traefik | grep -i acme)" ;;
          *)   warn "unexpected HTTP $code from the admin entrypoint" ;;
        esac
      else
        warn "tailscale has no IPv4 address (bad or expired auth key? journalctl -u tailscaled-autoconnect)"
      fi

      echo "== listeners not on loopback (the firewall must hide these from everything but tailscale0)"
      ss -H -ltnu | awk '$5 !~ /^(127\.|\[::1\]|\[::ffff:127\.)/ {print "      " $1 " " $5}' | sort -u

      echo "== Neon databases"
      ${lib.concatStringsSep "\n" (
        lib.mapAttrsToList (n: s: ''
          if PGPASSWORD="$(cat ${lib.escapeShellArg s.database.passwordFile})" PGCONNECT_TIMEOUT=30 \
               psql "host=${s.database.host} port=${toString s.database.port} dbname=${s.database.name} user=${s.database.user} sslmode=require" \
               -tAc 'select 1' >/dev/null 2>&1; then good "${n} database"; else warn "${n} database unreachable or credentials rejected"; fi
        '') dbs
      )}

      echo "== Neon object storage"
      ${lib.concatStringsSep "\n" (
        lib.mapAttrsToList (n: s: ''
          code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 20 -I \
            --aws-sigv4 "aws:amz:${s.storage.region}:s3" \
            --user "$(cat ${lib.escapeShellArg s.storage.accessKeyIdFile}):$(cat ${lib.escapeShellArg s.storage.secretAccessKeyFile})" \
            "https://${s.storage.endpoint}/${s.storage.bucket}" || true)"
          if [ "$code" = 200 ]; then good "${n} bucket ${s.storage.bucket}"; else warn "${n} bucket answered HTTP $code"; fi
        '') buckets
      )}

      echo "== backups"
      for t in restic-backups-homelab restic-backups-homelab-maintenance; do
        if systemctl is-enabled --quiet "$t.timer" 2>/dev/null; then
          good "$t.timer: next $(systemctl show -p NextElapseUSecRealtime --value "$t.timer"), last result $(systemctl show -p Result --value "$t.service")"
        else warn "$t.timer is not enabled"; fi
      done
      exit $rc
    '';
  };
in
{
  config = lib.mkIf cfg.enable {
    environment.systemPackages = [ doctor ];
  };
}
