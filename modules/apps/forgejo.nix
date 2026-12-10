# Forgejo (git forge): Postgres + object storage on Neon, repositories on local disk.
#
# Compose version: container, ~35 FORGEJO__section__KEY environment variables, git-over-SSH tunnelled
#                  through Traefik's TCP entrypoint on :22.
# Native version : services.forgejo (the nixpkgs module owns app.ini and the hardening), with the same
#                  settings expressed as typed options. Secrets go in via systemd credentials.
#
# Git over SSH: Forgejo's built-in SSH server on its own port, opened on tailscale0 only. Port 22 stays
# with the host's sshd, which is the cleanest way to keep the two worlds apart on one network namespace.
{
  config,
  lib,
  ...
}:
let
  cfg = config.homelab;
  f = cfg.forgejo;
  p = cfg.ports;
  fcfg = config.services.forgejo;
  host = "${f.subdomain}.${cfg.domain.admin}";
  secret = name: config.sops.secrets.${name}.path;
  exe = lib.getExe fcfg.package;
in
{
  options.homelab.forgejo = {
    enable = lib.mkEnableOption "Forgejo";
    subdomain = lib.mkOption {
      type = lib.types.str;
      default = "git";
    };

    database = {
      host = lib.mkOption {
        type = lib.types.str;
        example = "ep-cool-name-123456.ap-southeast-1.aws.neon.tech";
        description = "Neon *direct* (non-pooled) endpoint. Not a credential; the password lives in sops.";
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

    storage = {
      endpoint = lib.mkOption {
        type = lib.types.str;
        example = "xxxx.storage.ap-southeast-1.aws.neon.tech";
        description = "S3 endpoint host of the Neon bucket, without `https://`.";
      };
      region = lib.mkOption {
        type = lib.types.str;
        default = "us-east-1";
      };
      bucket = lib.mkOption {
        type = lib.types.str;
        default = "forgejo";
      };
      checksumAlgorithm = lib.mkOption {
        type = lib.types.str;
        default = "default";
        description = "Set to `md5` if uploads fail with checksum errors.";
      };
    };

    admin = {
      username = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        example = "alice";
        description = ''
          Create this administrator on service start if it does not exist yet (password from the sops
          secret `forgejo/admin-password`, change-at-first-login enforced). Registration is disabled, so
          without an admin nobody can sign in. `null` skips the bootstrap.
        '';
      };
      email = lib.mkOption {
        type = lib.types.str;
        default = "admin@${cfg.domain.admin}";
        defaultText = lib.literalExpression ''"admin@''${config.homelab.domain.admin}"'';
      };
    };
  };

  config = lib.mkIf (cfg.enable && f.enable) {
    # restartUnits: after a deploy that changed one of these, Forgejo is restarted to pick it up.
    sops.secrets =
      lib.genAttrs
        [
          "forgejo/db-password"
          "forgejo/s3-access-key-id"
          "forgejo/s3-secret-access-key"
          "forgejo/secret-key"
        ]
        (_: {
          restartUnits = [ "forgejo.service" ];
        })
      // lib.optionalAttrs (f.admin.username != null) {
        "forgejo/admin-password".restartUnits = [ "forgejo.service" ];
      };

    services.forgejo = {
      enable = true; # package defaults to the LTS line (pkgs.forgejo-lts)
      lfs.enable = true;

      database = {
        type = "postgres";
        createDatabase = false;
        inherit (f.database) host name user;
        port = 5432;
        passwordFile = secret "forgejo/db-password";
      };

      settings = {
        server = {
          DOMAIN = host;
          ROOT_URL = "https://${host}/";
          HTTP_ADDR = "127.0.0.1"; # only Traefik talks to it
          HTTP_PORT = p.forgejo;
          SSH_DOMAIN = host;
          START_SSH_SERVER = true;
          SSH_LISTEN_PORT = p.forgejoSsh;
          SSH_PORT = p.forgejoSsh; # what clone URLs advertise
          BUILTIN_SSH_SERVER_USER = "git";
        };

        # Neon requires TLS; the nixpkgs module hard-codes "disable" for Postgres.
        database = {
          SSL_MODE = lib.mkForce "require";
          MAX_OPEN_CONNS = 10;
          MAX_IDLE_CONNS = 2;
          CONN_MAX_LIFETIME = "5m"; # Neon closes idle connections when compute scales to zero
        };

        # One S3 backend for attachments, LFS, avatars, packages, archives, Actions logs.
        # Git repositories stay on local disk: Forgejo cannot keep bare repos in S3.
        storage = {
          STORAGE_TYPE = "minio";
          MINIO_ENDPOINT = f.storage.endpoint;
          MINIO_BUCKET = f.storage.bucket;
          MINIO_BUCKET_LOOKUP = "path"; # Neon supports path-style addressing only
          MINIO_LOCATION = f.storage.region;
          MINIO_USE_SSL = true;
          MINIO_CHECKSUM_ALGORITHM = f.storage.checksumAlgorithm;
          SERVE_DIRECT = false; # Forgejo streams downloads; browsers never talk to Neon
        };

        service = {
          DISABLE_REGISTRATION = true;
          REQUIRE_SIGNIN_VIEW = true;
        };
        session.COOKIE_SECURE = true;
        repository.DEFAULT_BRANCH = "main";
        other.SHOW_FOOTER_VERSION = false;
      };

      secrets = {
        storage = {
          MINIO_ACCESS_KEY_ID = secret "forgejo/s3-access-key-id";
          MINIO_SECRET_ACCESS_KEY = secret "forgejo/s3-secret-access-key";
        };
        # Keep the key that encrypts 2FA/webhook secrets in the DB outside the host: the DB outlives it.
        security.SECRET_KEY = lib.mkForce (secret "forgejo/secret-key");
      };
    };

    systemd.services.forgejo = {
      wants = [ "network-online.target" ];
      after = [ "network-online.target" ]; # the database is on the internet
    }
    // lib.optionalAttrs (f.admin.username != null) {
      serviceConfig.LoadCredential = [ "admin-password:${secret "forgejo/admin-password"}" ];
      # Runs after the module's own preStart (config render + `migrate`), inside the unit's sandbox,
      # so the database credentials are available. Idempotent: an existing user is left alone.
      preStart = lib.mkAfter ''
        if ! out="$(${exe} admin user create --admin \
              --username ${lib.escapeShellArg f.admin.username} \
              --email ${lib.escapeShellArg f.admin.email} \
              --password "$(< "$CREDENTIALS_DIRECTORY/admin-password")" \
              --must-change-password 2>&1)"; then
          case "$out" in
            *"already exists"*) ;;
            *) echo "$out" >&2; exit 1 ;;
          esac
        fi
      '';
    };

    homelab.services.forgejo = {
      units = [ "forgejo" ];
      route = {
        inherit (f) subdomain;
        port = p.forgejo;
      };
      backup.paths = [ fcfg.stateDir ]; # repositories, ssh host keys, generated secrets, local state
      database = {
        inherit (f.database) host name user;
        passwordFile = secret "forgejo/db-password";
      };
      storage = {
        inherit (f.storage) endpoint region bucket;
        accessKeyIdFile = secret "forgejo/s3-access-key-id";
        secretAccessKeyFile = secret "forgejo/s3-secret-access-key";
      };
    };
  };
}
