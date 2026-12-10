# Paperless-ngx (document management): Postgres on Neon, documents on local disk, Redis as a broker.
#
# Compose version: container + a Redis container on an internal docker network.
# Native version : services.paperless runs web, scheduler, consumer and task queue as separate units; the
#                  module also provisions Redis on a *unix socket* shared by group, so the broker is not
#                  even on a TCP port, which is stricter than the internal docker network was.
{ config, lib, ... }:
let
  cfg = config.homelab;
  pl = cfg.paperless;
  pcfg = config.services.paperless;
  p = cfg.ports;
  secret = name: config.sops.secrets.${name}.path;
  inside = dir: lib.hasPrefix "${pcfg.dataDir}/" dir || dir == pcfg.dataDir;
in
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

  config = lib.mkIf (cfg.enable && pl.enable) {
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
      port = p.paperless;
      passwordFile = secret "paperless/admin-password";
      environmentFile = config.sops.templates."paperless.env".path;

      settings = {
        PAPERLESS_ADMIN_USER = pl.adminUser;
        PAPERLESS_URL = "https://${pl.subdomain}.${cfg.domain.admin}";
        PAPERLESS_OCR_LANGUAGE = pl.ocrLanguage;
        PAPERLESS_CONSUMER_RECURSIVE = true;
        # Neon Postgres, direct endpoint, TLS required. Documents/media have no S3 backend: local + restic.
        PAPERLESS_DBENGINE = "postgresql";
        PAPERLESS_DBHOST = pl.database.host;
        PAPERLESS_DBPORT = 5432;
        PAPERLESS_DBSSLMODE = "require";
        PAPERLESS_DBNAME = pl.database.name;
        PAPERLESS_DBUSER = pl.database.user;
        # PAPERLESS_TIME_ZONE follows time.timeZone; PAPERLESS_SECRET_KEY is generated into dataDir by the module.
      };
    };

    # The broker only carries a task queue: nothing worth persisting (== `--save "" --appendonly no`).
    services.redis.servers.paperless.save = [ ];

    systemd.services = lib.genAttrs [ "paperless-web" "paperless-scheduler" "paperless-consumer" "paperless-task-queue" ] (_: {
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
        inherit (pl) subdomain;
        port = p.paperless;
      };
      backup.paths = lib.unique (
        [ pcfg.dataDir ] ++ lib.filter (d: !inside d) [ pcfg.mediaDir pcfg.consumptionDir ]
      );
      database = {
        inherit (pl.database) host name user;
        passwordFile = secret "paperless/db-password";
      };
    };
  };
}
