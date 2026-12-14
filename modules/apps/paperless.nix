# Paperless-ngx (document management): Postgres on Neon, documents on local disk, Redis as a broker.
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
    database = {
      host = lib.mkOption {
        type = lib.types.str;
        example = "ep-other-name-654321.ap-southeast-1.aws.neon.tech";
        description = "Neon *direct* (non-pooled) endpoint.";
      };
      name = lib.mkOption {
        type = lib.types.str;
        default = "neondb";
      };
      user = lib.mkOption {
        type = lib.types.str;
        default = "neondb_owner";
      };
    };
  };

  config = lib.mkIf (config.homelab.enable && config.homelab.paperless.enable) {
    sops.secrets."paperless/admin-password".restartUnits = [ "paperless-scheduler.service" ];
    sops.secrets."paperless/db-password" = { }; # consumed through the template below, which restarts the units

    # PAPERLESS_DBPASS must reach the app as an environment variable; the template keeps it out of the store.
    sops.templates."paperless.env" = {
      content = ''
        PAPERLESS_DBPASS=${config.sops.placeholder."paperless/db-password"}
      '';
      restartUnits = [
        "paperless-web.service"
        "paperless-scheduler.service"
        "paperless-consumer.service"
        "paperless-task-queue.service"
      ];
    };

    services.paperless = {
      enable = true;
      address = "127.0.0.1";
      port = config.homelab.ports.paperless;
      passwordFile = config.sops.secrets."paperless/admin-password".path;
      environmentFile = config.sops.templates."paperless.env".path;

      settings = {
        PAPERLESS_ADMIN_USER = config.homelab.paperless.adminUser;
        PAPERLESS_URL = "https://${config.homelab.paperless.subdomain}.${config.homelab.domain.admin}";
        PAPERLESS_OCR_LANGUAGE = config.homelab.paperless.ocrLanguage;
        PAPERLESS_CONSUMER_RECURSIVE = true;
        # Neon Postgres, direct endpoint, TLS required. Documents/media have no S3 backend: local + restic.
        PAPERLESS_DBENGINE = "postgresql";
        PAPERLESS_DBHOST = config.homelab.paperless.database.host;
        PAPERLESS_DBPORT = 5432;
        PAPERLESS_DBSSLMODE = "require";
        PAPERLESS_DBNAME = config.homelab.paperless.database.name;
        PAPERLESS_DBUSER = config.homelab.paperless.database.user;
        # PAPERLESS_TIME_ZONE follows time.timeZone; PAPERLESS_SECRET_KEY is generated into dataDir by the module.
      };
    };

    # The broker only carries a task queue: nothing worth persisting (== `--save "" --appendonly no`).
    services.redis.servers.paperless.save = [ ];

    systemd.services =
      lib.genAttrs [ "paperless-web" "paperless-scheduler" "paperless-consumer" "paperless-task-queue" ]
        (_: {
          wants = [ "network-online.target" ];
          after = [ "network-online.target" ];
        });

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
      database = {
        inherit (config.homelab.paperless.database) host name user;
        passwordFile = config.sops.secrets."paperless/db-password".path;
      };
    };
  };
}
