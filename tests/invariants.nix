# Pure-evaluation tests of the security and consistency properties the design promises.
# They run at `nix flake check` time. Any violation aborts evaluation with a message naming the property.
{ pkgs, nixos }:
let
  inherit (pkgs) lib;
  cfg = nixos.config;
  traefik = cfg.services.traefik;
  routers = traefik.dynamicConfigOptions.http.routers;
  fw = cfg.networking.firewall;
  ts = cfg.services.tailscale.interfaceName;

  # Everything the admin plane serves, opened on tailscale0 only.
  adminPorts = [
    cfg.homelab.ports.http
    cfg.homelab.ports.https
  ]
  ++ lib.optional cfg.homelab.forgejo.enable cfg.homelab.ports.forgejoSsh
  ++ lib.optional cfg.homelab.adguard.enable cfg.homelab.ports.dns;

  checks = {
    "firewall is enabled" = fw.enable;

    "admin ports are open on ${ts}" = lib.all (
      port: lib.elem port fw.interfaces.${ts}.allowedTCPPorts
    ) (lib.filter (x: x != cfg.homelab.ports.dns) adminPorts);

    "admin ports are NOT open globally" =
      lib.intersectLists adminPorts (fw.allowedTCPPorts ++ fw.allowedUDPPorts) == [ ];

    "every router is behind the ts-only middleware" = lib.all (r: lib.elem "ts-only" r.middlewares) (
      lib.attrValues routers
    );

    "every router is on the TLS entrypoint only" = lib.all (r: r.entryPoints == [ "websecure" ]) (
      lib.attrValues routers
    );

    "ts-only allows exactly the tailnet ranges" =
      traefik.dynamicConfigOptions.http.middlewares.ts-only.ipAllowList.sourceRange
      == cfg.homelab.tailnetCidrs;

    "traefik's API/metrics entrypoint is loopback-only" =
      lib.hasPrefix "127.0.0.1:" traefik.staticConfigOptions.entryPoints.traefik.address;

    "every upstream behind Traefik is on loopback" = lib.all (
      svc: lib.hasPrefix "http://127.0.0.1:" (lib.head svc.loadBalancer.servers).url
    ) (lib.attrValues traefik.dynamicConfigOptions.http.services);

    "no secret is rendered into the Nix store" =
      lib.all (s: lib.hasPrefix "/run/secrets" s.path) (lib.attrValues cfg.sops.secrets)
      && lib.all (t: lib.hasPrefix "/run/secrets" t.path) (lib.attrValues cfg.sops.templates);

    "forgejo database connection requires TLS" =
      cfg.services.forgejo.settings.database.SSL_MODE == "require";

    "paperless database connection requires TLS" =
      cfg.services.paperless.settings.PAPERLESS_DBSSLMODE == "require";

    "forgejo registration is disabled and sign-in is required" =
      cfg.services.forgejo.settings.service.DISABLE_REGISTRATION
      && cfg.services.forgejo.settings.service.REQUIRE_SIGNIN_VIEW;

    "tailscale state is not backed up (a clone must never share an identity)" =
      !(lib.any (path: lib.hasPrefix "/var/lib/tailscale" path) (
        cfg.services.restic.backups.homelab.paths
      ));

    "the weekly maintenance unit prunes and checks but never backs up" =
      cfg.services.restic.backups.homelab-maintenance.paths == [ ]
      && cfg.services.restic.backups.homelab-maintenance.runCheck
      && cfg.services.restic.backups.homelab-maintenance.pruneOpts != [ ];

    "the nightly backup covers every registered service with state" = lib.all (
      s: lib.all (path: lib.elem path cfg.services.restic.backups.homelab.paths) s.backup.paths
    ) (lib.attrValues cfg.homelab.services);
  };

  failed = lib.attrNames (lib.filterAttrs (_: ok: !ok) checks);
in
assert lib.assertMsg (
  failed == [ ]
) "invariants violated:\n  - ${lib.concatStringsSep "\n  - " failed}";
pkgs.runCommand "homelab-invariants" { } ''
  echo "${toString (lib.length (lib.attrNames checks))} invariants hold" > $out
''
