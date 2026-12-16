# Paperless-ngx (document management): embedded SQLite, documents on local disk, Redis as a broker.
{
  config,
  lib,
  ...
}:
{
  options.homelab.paperless = {
    enable = lib.mkEnableOption "Paperless-ngx";
    subdomain = lib.mkOption {
      type = lib.types.str;
      default = "docs";
    };
    adminUser = lib.mkOption {
      type = lib.types.str;
      default = "admin";
    };
    ocrLanguage = lib.mkOption {
      type = lib.types.str;
      default = "eng";
      example = "eng+deu";
      description = "Tesseract language(s) for OCR.";
    };
  };

  config = lib.mkIf (config.homelab.enable && config.homelab.paperless.enable) {
    sops.secrets."paperless/admin-password".restartUnits = [ "paperless-scheduler.service" ];

    services.paperless = {
      enable = true;
      address = "127.0.0.1";
      port = config.homelab.ports.paperless;
      passwordFile = config.sops.secrets."paperless/admin-password".path;

      settings = {
        PAPERLESS_ADMIN_USER = config.homelab.paperless.adminUser;
        PAPERLESS_URL = "https://${config.homelab.paperless.subdomain}.${config.homelab.domain.admin}";
        PAPERLESS_OCR_LANGUAGE = config.homelab.paperless.ocrLanguage;
        PAPERLESS_CONSUMER_RECURSIVE = true;
        # No PAPERLESS_DBHOST => Paperless uses SQLite: <dataDir>/db.sqlite3, in WAL mode. Never set DBHOST here:
        # the invariants test fails the build if a network database sneaks back in.
        # PAPERLESS_TIME_ZONE follows time.timeZone; PAPERLESS_SECRET_KEY is generated into dataDir by the module.
      };
    };

    # The broker only carries a task queue: nothing worth persisting (== `--save "" --appendonly no`).
    services.redis.servers.paperless.save = [ ];

    homelab.services.paperless = {
      units = [
        "paperless-web"
        "paperless-scheduler"
        "paperless-consumer"
        "paperless-task-queue"
        "redis-paperless"
      ];
      route = {
        inherit (config.homelab.paperless) subdomain;
        port = config.homelab.ports.paperless;
      };
      backup.paths = lib.unique (
        [ config.services.paperless.dataDir ]
        ++
          lib.filter
            (
              d:
              !(lib.hasPrefix "${config.services.paperless.dataDir}/" d || d == config.services.paperless.dataDir)
            )
            [
              config.services.paperless.mediaDir
              config.services.paperless.consumptionDir
            ]
      );
      # Live WAL-mode database: snapshotted, never copied raw (see backup.nix).
      backup.sqlite = [ "${config.services.paperless.dataDir}/db.sqlite3" ];
    };
  };
}
