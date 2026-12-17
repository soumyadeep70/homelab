# restic: nightly backup of application state, weekly prune + integrity check.
#
# SQLite is the one kind of state that must NOT be backed up as plain files. The apps here keep their databases
# in WAL mode, where recent commits live in `<db>-wal`: copying the main file alone silently loses them, and the
# copy still passes `PRAGMA integrity_check`. So:
#   1. `homelab-sqlite-backup` takes a consistent snapshot of every database in the registry (`backup.sqlite`)
#      with `VACUUM INTO`, while the application keeps running;
#   2. restic excludes the live files (and their -wal/-shm/-journal companions) and stores only the snapshots;
#   3. a failed snapshot never cancels the file backup, but it marks the backup run as failed, loudly.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  systemctl = "${config.systemd.package}/bin/systemctl";

  paths = lib.unique (
    lib.concatMap (s: s.backup.paths) (lib.attrValues config.homelab.services)
    ++ config.homelab.backup.extraPaths
  );
  excludes = lib.unique (
    lib.concatMap (s: s.backup.exclude) (lib.attrValues config.homelab.services)
    ++ config.homelab.backup.extraExclude
  );
  sqlitePaths = lib.unique (
    lib.concatMap (s: s.backup.sqlite) (lib.attrValues config.homelab.services)
  );
  sqliteOn = config.homelab.backup.sqlite.enable && sqlitePaths != [ ];
  # A live database, and the files SQLite keeps next to it while it is open.
  sqliteExcludes = lib.concatMap (p: [
    p
    "${p}-wal"
    "${p}-shm"
    "${p}-journal"
  ]) sqlitePaths;

  sqliteUnits = lib.unique (
    lib.concatMap (s: lib.optionals (s.backup.sqlite != [ ]) s.units) (
      lib.attrValues config.homelab.services
    )
  );

  common = {
    inherit (config.homelab.backup) repository;
    passwordFile = config.sops.secrets."restic/password".path;
    environmentFile =
      lib.mkIf config.homelab.backup.remoteCredentials
        config.sops.secrets."restic/environment".path;
  };

  stop = lib.concatMapStringsSep " " (s: "${s}.service") config.homelab.backup.quiesceServices;

  snapshotScript = pkgs.writeShellApplication {
    name = "homelab-sqlite-backup";
    runtimeInputs = [
      pkgs.sqlite
      pkgs.coreutils
    ];
    text = ''
      umask 077 # everything written here holds application data: private from the first byte
      stage="''${HOMELAB_SQLITE_STAGE:-${config.homelab.backup.sqlite.stagingDir}}"
      mkdir -p "$stage"
      # Temporary files of a large VACUUM go next to the snapshots, not into /tmp (which may be RAM-backed).
      export SQLITE_TMPDIR="$stage"
      patterns=(
        ${lib.concatMapStringsSep "\n        " lib.escapeShellArg sqlitePaths}
      )
      snapshots=0
      failures=0

      snapshot() {
        local src=$1 dest tmp check
        dest="$stage$src"
        tmp="$dest.tmp"
        mkdir -p "$(dirname "$dest")"
        rm -f "$tmp" "$tmp-wal" "$tmp-shm" "$tmp-journal"

        # `VACUUM INTO` writes a consistent snapshot of the database as it was when the statement began (one read
        # transaction), while the application keeps writing. It is used instead of the shell's `.backup` on purpose:
        # `.backup` copies in 100-page steps and restarts whenever another process writes in between, so under
        # sustained writes it can starve (measured: 19 s and only finished once the writer stopped, versus 0.5 s for
        # VACUUM INTO under the same load). The source is opened read-only and is never modified. The result is a plain
        # single-file database (no -wal/-shm), and the application switches itself back to WAL when it opens a restored copy.
        q="'" # the target goes into an SQL string literal: double any single quote in the path
        sql_tmp="''${tmp//$q/$q$q}"
        if ! sqlite3 -readonly "$src" ".timeout 60000" "VACUUM INTO '$sql_tmp'"; then
          echo "ERROR: could not snapshot $src" >&2
          rm -f "$tmp" "$tmp-wal" "$tmp-shm" "$tmp-journal"
          return 1
        fi

        # This catches a corrupt SOURCE. It cannot prove a copy complete (a file-level copy that lost its WAL passes it
        # too): completeness is what taking the snapshot inside one read transaction guarantees.
        check="$(sqlite3 -readonly "$tmp" "PRAGMA quick_check;" 2>&1 || true)"
        if [ "$check" != ok ]; then
          echo "ERROR: snapshot of $src failed PRAGMA quick_check: $check" >&2
          rm -f "$tmp" "$tmp-wal" "$tmp-shm" "$tmp-journal"
          return 1
        fi

        chmod 0600 "$tmp"
        mv -f "$tmp" "$dest" # atomic: a failed run leaves the previous good snapshot in place
        echo "ok: $src -> $dest ($(stat -c %s "$dest") bytes)"
      }

      # A registered file that turns out not to be an SQLite database is still excluded from the file backup (the
      # pattern cannot tell), so it must not be dropped: it is copied as a plain file instead.
      copy_plain() {
        local src=$1 dest="$stage$1"
        mkdir -p "$(dirname "$dest")"
        cp -f -- "$src" "$dest.tmp"
        mv -f "$dest.tmp" "$dest"
      }

      for pattern in "''${patterns[@]}"; do
        found=0
        while IFS= read -r src; do
          found=1
          [ -f "$src" ] || continue
          if [ "$(head -c 15 "$src")" != "SQLite format 3" ]; then
            echo "note: $src is not an SQLite database; copied as a plain file" >&2
            if copy_plain "$src"; then
              snapshots=$((snapshots + 1))
            else
              failures=$((failures + 1))
            fi
            continue
          fi
          if snapshot "$src"; then
            snapshots=$((snapshots + 1))
          else
            failures=$((failures + 1))
          fi
        done < <(compgen -G "$pattern" || true)
        [ "$found" = 1 ] || echo "note: nothing matches $pattern yet (service never started?)" >&2
      done

      echo "$snapshots snapshot(s) written, $failures failure(s)"
      if [ "$failures" -eq 0 ]; then
        touch "$stage/.last-success"
      fi
      [ "$failures" -eq 0 ]
    '';
  };

  restoreScript = pkgs.writeShellApplication {
    name = "homelab-sqlite-restore";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.findutils
      config.systemd.package
    ];
    text = ''
      # Put the snapshots (restored from restic into the staging directory) back where each service keeps its database.
      #   sudo restic-homelab restore latest --target / ; sudo homelab-sqlite-restore
      umask 077
      stage="''${HOMELAB_SQLITE_STAGE:-${config.homelab.backup.sqlite.stagingDir}}"
      force=0
      [ "''${1:-}" = "--force" ] && force=1

      # Overwriting a database underneath a running application corrupts it.
      if [ "$force" -eq 0 ]; then
        for unit in ${lib.escapeShellArgs sqliteUnits}; do
          if systemctl is-active --quiet "$unit.service"; then
            echo "refusing: $unit is running. Stop it first (or pass --force if you really mean it)." >&2
            exit 1
          fi
        done
      fi

      [ -d "$stage" ] || {
        echo "no snapshots in $stage; restore them first: restic-homelab restore latest --target / --include $stage" >&2
        exit 1
      }

      count=0
      while IFS= read -r snap; do
        target="''${snap#"$stage"}"
        dir="$(dirname "$target")"
        if [ ! -d "$dir" ]; then
          echo "SKIP $target: $dir does not exist (deploy the configuration first, so the service creates it)" >&2
          continue
        fi
        # A stale -wal/-shm next to a restored database would be replayed into it: remove them.
        rm -f -- "$target-wal" "$target-shm" "$target-journal"
        cp -f --no-preserve=all -- "$snap" "$target.restoring"
        chown --reference="$dir" -- "$target.restoring"
        chmod 0600 -- "$target.restoring"
        mv -f -- "$target.restoring" "$target"
        echo "restored $target"
        count=$((count + 1))
      done < <(find "$stage" -type f ! -name '.*' ! -name '*.tmp' | sort)
      echo "$count file(s) restored. Start the services again."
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
        Units to stop while the backup runs. SQLite databases do not need this: they are snapshotted while
        running (see `sqlite`). It is for other state that cannot be copied live, such as AdGuard's
        bbolt statistics files (`quiesceServices = [ "adguardhome" ]`). Restarted afterwards, even if the backup fails.
      '';
    };
    sqlite = {
      enable = lib.mkOption {
        type = lib.types.bool;
        default = true;
        description = ''
          Back up the databases registered in `homelab.services.<name>.backup.sqlite` through consistent
          snapshots instead of as plain files. Turning this off makes restic copy live WAL-mode databases as
          they are, which can silently lose committed data; there is no good reason to do it.
        '';
      };
      stagingDir = lib.mkOption {
        type = lib.types.str;
        default = "/var/lib/homelab-backups/sqlite";
        readOnly = true;
        description = "Where the snapshots are written (mirroring each database's absolute path). restic backs this up.";
      };
    };
  };

  config = lib.mkIf (config.homelab.enable && config.homelab.backup.enable) {
    sops.secrets = {
      "restic/password" = { };
    }
    // lib.optionalAttrs config.homelab.backup.remoteCredentials { "restic/environment" = { }; };

    services.restic.backups = {
      homelab = common // {
        initialize = true;
        inherit paths;
        exclude = excludes ++ lib.optionals sqliteOn sqliteExcludes;
        extraBackupArgs = [ "--tag homelab" ];
        timerConfig = {
          OnCalendar = config.homelab.backup.onCalendar;
          Persistent = true; # a missed night (machine off) runs at next boot
        };
        backupPrepareCommand = ''
          ${lib.optionalString sqliteOn ''
            # Snapshot while the services run. The live files are excluded below, so these snapshots are what restic
            # stores. A failure must not cost you the file backup; it is reported by the cleanup step.
            ${systemctl} start homelab-sqlite-backup.service || echo "WARNING: SQLite snapshot failed; this backup will carry the previous snapshot" >&2
          ''}
          ${lib.optionalString (config.homelab.backup.quiesceServices != [ ]) "${systemctl} stop ${stop}"}
        '';
        backupCleanupCommand = ''
          ${lib.optionalString (config.homelab.backup.quiesceServices != [ ]) "${systemctl} start ${stop}"}
          ${lib.optionalString sqliteOn ''
            # The files were backed up, but with a stale database snapshot. Make that impossible to miss: a failing
            # post-stop command marks this backup unit as failed (visible in systemctl, the doctor and Alloy).
            if ${systemctl} is-failed --quiet homelab-sqlite-backup.service; then
              echo "ERROR: the SQLite snapshot failed; this backup holds the previous, possibly stale, database snapshots" >&2
              exit 1
            fi
          ''}
        '';
      };

      # No `paths`: restic's module then skips `backup` and runs only the prune and check steps.
      homelab-maintenance = common // {
        paths = [ ];
        pruneOpts = [
          "--keep-daily ${toString config.homelab.backup.keep.daily}"
          "--keep-weekly ${toString config.homelab.backup.keep.weekly}"
          "--keep-monthly ${toString config.homelab.backup.keep.monthly}"
        ];
        runCheck = true;
        timerConfig = {
          OnCalendar = config.homelab.backup.maintenanceOnCalendar;
          Persistent = true;
        };
      };
    };

    systemd.services.homelab-sqlite-backup = lib.mkIf sqliteOn {
      description = "Consistent snapshots of the registered SQLite databases (picked up by restic)";
      serviceConfig = {
        Type = "oneshot";
        ExecStart = lib.getExe snapshotScript;
        # Runs as root on purpose: it must read databases owned by several service users. When root opens a database
        # SQLite creates -wal/-shm with the OWNER of the database file, so the owning service is never locked out.
        StateDirectory = "homelab-backups";
        StateDirectoryMode = "0700";
        TimeoutStartSec = "1h";
        Nice = 10;
        IOSchedulingClass = "idle";
        NoNewPrivileges = true;
        ProtectSystem = "strict";
        # SQLite may create -wal/-shm beside a database it opens, so each source directory must be writable ("-": may be
        # missing on a fresh install).
        ReadWritePaths = map (p: "-${dirOf p}") sqlitePaths;
        ProtectHome = true;
        PrivateTmp = true;
        PrivateDevices = true;
        ProtectKernelTunables = true;
        ProtectKernelModules = true;
        ProtectKernelLogs = true;
        ProtectControlGroups = true;
        RestrictAddressFamilies = "AF_UNIX";
        RestrictNamespaces = true;
        RestrictRealtime = true;
        LockPersonality = true;
        SystemCallArchitectures = "native";
      };
    };

    environment.systemPackages = lib.optional sqliteOn restoreScript;

    homelab.services.backup = {
      units = [ ]; # restic units are matched by pattern in observability.nix
      backup.paths = lib.optional sqliteOn config.homelab.backup.sqlite.stagingDir;
    };
  };
}
