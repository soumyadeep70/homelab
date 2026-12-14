# restic: nightly backup of application state, weekly prune + integrity check.
#
# Compose version: one container running three crons (backup, prune, check) over ${DATA_DIR}.
# Native version : two restic units from services.restic.backups: `homelab` (nightly backup only) and
#                  `homelab-maintenance` (no paths, so it only runs `forget --prune` and `check`).
#                  The path list is not hand-written: it is the union of every service's registry entry.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.homelab;
  b = cfg.backup;
  systemctl = "${config.systemd.package}/bin/systemctl";

  paths = lib.unique (
    lib.concatMap (s: s.backup.paths) (lib.attrValues cfg.services) ++ b.extraPaths
  );
  excludes = lib.unique (
    lib.concatMap (s: s.backup.exclude) (lib.attrValues cfg.services) ++ b.extraExclude
  );
  dbs = lib.filterAttrs (_: s: s.database != null) cfg.services;

  common = {
    repository = b.repository;
    passwordFile = config.sops.secrets."restic/password".path;
    environmentFile = lib.mkIf b.remoteCredentials config.sops.secrets."restic/environment".path;
  };

  stop = lib.concatMapStringsSep " " (s: "${s}.service") b.quiesceServices;

  dumpScript = pkgs.writeShellApplication {
    name = "homelab-db-dump";
    runtimeInputs = [ b.databaseDumps.package ];
    text = ''
      out="$STATE_DIRECTORY/pg"
      mkdir -p "$out"
      ${lib.concatStringsSep "\n" (
        lib.mapAttrsToList (n: s: ''
          echo "dumping ${n} (${s.database.name})"
          PGSSLMODE=require PGPASSWORD="$(cat "$CREDENTIALS_DIRECTORY/${n}")" \
            pg_dump -h ${lib.escapeShellArg s.database.host} -p ${toString s.database.port} \
              -U ${lib.escapeShellArg s.database.user} -d ${lib.escapeShellArg s.database.name} \
              -Fc -f "$out/${n}.dump.tmp"
          mv "$out/${n}.dump.tmp" "$out/${n}.dump"
        '') dbs
      )}
    '';
  };
in
{
  options.homelab.backup = {
    enable = lib.mkEnableOption "restic backups";
    repository = lib.mkOption {
      type = lib.types.str;
      default = "/var/backup/restic";
      example = "s3:s3.amazonaws.com/my-bucket";
      description = ''
        restic repository. The default is a local directory on the same disk, which protects against
        mistakes, not against losing the machine: point it at an external disk, a NAS mount, or a remote.
      '';
    };
    remoteCredentials = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Load the sops secret `restic/environment` (AWS_*/B2_* lines) as the unit's environment file.";
    };
    onCalendar = lib.mkOption {
      type = lib.types.str;
      default = "03:00";
    };
    maintenanceOnCalendar = lib.mkOption {
      type = lib.types.str;
      default = "Sun 04:00";
      description = "When to prune old snapshots and verify the repository.";
    };
    keep = {
      daily = lib.mkOption {
        type = lib.types.int;
        default = 7;
      };
      weekly = lib.mkOption {
        type = lib.types.int;
        default = 4;
      };
      monthly = lib.mkOption {
        type = lib.types.int;
        default = 6;
      };
    };
    extraPaths = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
    };
    extraExclude = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
    };
    quiesceServices = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      example = [
        "uptime-kuma"
        "jellyfin"
      ];
      description = ''
        Units to stop while the backup runs, for a guaranteed-consistent copy of their SQLite files
        (the compose version's "make down, then backup"). Restarted afterwards, even if the backup fails.
        The default copies them live, as the compose version did.
      '';
    };
    databaseDumps = {
      enable = lib.mkEnableOption ''
        a logical `pg_dump` of every registered Neon database before each backup, so restic also holds an
        independent copy of the data that otherwise lives only at Neon'';
      package = lib.mkOption {
        type = lib.types.package;
        default = pkgs.postgresql_17;
        defaultText = lib.literalExpression "pkgs.postgresql_17";
        description = "Must be at least as new as the Neon server (pg_dump refuses newer servers).";
      };
    };
  };

  config = lib.mkIf (cfg.enable && b.enable) {
    sops.secrets = {
      "restic/password" = { };
    }
    // lib.optionalAttrs b.remoteCredentials { "restic/environment" = { }; };

    services.restic.backups = {
      homelab = common // {
        initialize = true;
        inherit paths;
        exclude = excludes ++ [ "*.dump.tmp" ];
        extraBackupArgs = [ "--tag homelab" ];
        timerConfig = {
          OnCalendar = b.onCalendar;
          Persistent = true; # a missed night (machine off) runs at next boot
        };
        backupPrepareCommand = ''
          ${lib.optionalString b.databaseDumps.enable ''
            # A failed dump must not cost you the file backup.
            ${systemctl} start homelab-db-dump.service || echo "WARNING: database dump failed" >&2
          ''}
          ${lib.optionalString (b.quiesceServices != [ ]) "${systemctl} stop ${stop}"}
        '';
        backupCleanupCommand = lib.optionalString (b.quiesceServices != [ ]) "${systemctl} start ${stop}";
      };

      # No `paths`: restic's module then skips `backup` and runs only the prune and check steps.
      homelab-maintenance = common // {
        paths = [ ];
        pruneOpts = [
          "--keep-daily ${toString b.keep.daily}"
          "--keep-weekly ${toString b.keep.weekly}"
          "--keep-monthly ${toString b.keep.monthly}"
        ];
        runCheck = true;
        timerConfig = {
          OnCalendar = b.maintenanceOnCalendar;
          Persistent = true;
        };
      };
    };

    systemd.services.homelab-db-dump = lib.mkIf b.databaseDumps.enable {
      description = "Logical dumps of the Neon databases (picked up by restic)";
      wants = [ "network-online.target" ];
      after = [ "network-online.target" ];
      serviceConfig = {
        Type = "oneshot";
        ExecStart = lib.getExe dumpScript;
        DynamicUser = true;
        StateDirectory = "homelab-backups";
        StateDirectoryMode = "0700";
        LoadCredential = lib.mapAttrsToList (n: s: "${n}:${s.database.passwordFile}") dbs;
        NoNewPrivileges = true;
        ProtectSystem = "strict";
        ProtectHome = true;
        PrivateTmp = true;
        PrivateDevices = true;
        RestrictAddressFamilies = [
          "AF_UNIX"
          "AF_INET"
          "AF_INET6"
        ];
        CapabilityBoundingSet = "";
        LockPersonality = true;
        SystemCallArchitectures = "native";
      };
    };

    homelab.services.backup = {
      units = [ ]; # restic units are matched by pattern in observability.nix
      backup.paths = lib.optional b.databaseDumps.enable "/var/lib/private/homelab-backups";
    };
  };
}
