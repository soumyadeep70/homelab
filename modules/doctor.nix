# `homelab-doctor`: the native `make doctor`. Installed on the host; run it as root
# (it reads the SQLite snapshots, which are root-only).
{
  config,
  lib,
  pkgs,
  ...
}:
let
  routed = lib.filterAttrs (_: s: s.route != null) config.homelab.services;
  firstRoute = lib.head (lib.mapAttrsToList (_: s: s.route.subdomain) routed ++ [ "doctor" ]);
  sqliteOn = config.homelab.backup.enable && config.homelab.backup.sqlite.enable;
  allUnits = lib.unique (lib.concatMap (s: s.units) (lib.attrValues config.homelab.services));

  doctor = pkgs.writeShellApplication {
    name = "homelab-doctor";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.curl
      pkgs.findutils
      pkgs.gawk
      pkgs.glibc.bin # getent
      pkgs.iproute2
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
              host='${firstRoute}.${config.homelab.domain.admin}'
              got="$(getent hosts "$host" | awk '{print $1}' | head -n1 || true)"
              if [ "$got" = "$ip" ]; then good "$host resolves to the tailnet IP"
              else warn "$host resolves to '$got', expected $ip (journalctl -u homelab-admin-dns; DNS may take a minute)"; fi

              echo "== TLS on the admin entrypoint"
              # From the host the request does not come from a tailnet address, so a healthy setup answers 403:
              # a valid certificate (curl verifies it) AND the tailnet check doing its job.
              code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 10 --resolve "$host:${toString config.homelab.ports.https}:127.0.0.1" "https://$host/" || true)"
              case "$code" in
                403) good "valid certificate, Caddy rejects non-tailnet sources (403)" ;;
                000) warn "TLS failed: no certificate yet? (journalctl -u acme-order-renew-${config.homelab.domain.admin})" ;;
                *)   warn "unexpected HTTP $code from the admin entrypoint" ;;
              esac
            else
              warn "tailscale has no IPv4 address (bad or expired auth key? journalctl -u tailscaled-autoconnect)"
            fi

            echo "== listeners not on loopback (the firewall must hide these from everything but tailscale0)"
            ss -H -ltnu | awk '$5 !~ /^(127\.|\[::1\]|\[::ffff:127\.)/ {print "      " $1 " " $5}' | sort -u

      ${lib.optionalString sqliteOn ''
        echo "== SQLite snapshots (what restic actually stores for the databases)"
        stage=${lib.escapeShellArg config.homelab.backup.sqlite.stagingDir}
        if systemctl is-failed --quiet homelab-sqlite-backup.service; then
          warn "the last snapshot run FAILED, so backups carry stale snapshots (journalctl -u homelab-sqlite-backup)"
        else
          good "last snapshot run: $(systemctl show -p Result --value homelab-sqlite-backup.service)"
        fi
        now="$(date +%s)"
        count=0
        while IFS= read -r f; do
          count=$((count + 1))
          age=$(( (now - $(stat -c %Y "$f")) / 3600 ))
          if [ "$age" -gt 36 ]; then warn "''${f#"$stage"}: snapshot is $age h old"; else good "''${f#"$stage"} ($age h old, $(stat -c %s "$f") bytes)"; fi
        done < <(find "$stage" -type f ! -name '*.tmp' ! -name '.*' 2>/dev/null | sort)
        [ "$count" -gt 0 ] || warn "no snapshots found in $stage (has a backup run yet?)"

      ''}      echo "== backups"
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
  config = lib.mkIf config.homelab.enable {
    environment.systemPackages = [ doctor ];
  };
}
