# Global options and the *service registry*.
#
# Every app module declares what it is once, in `homelab.services.<name>`:
# which systemd units make it up, where its web UI listens, which paths hold state, which
# database it uses. The generic modules (Traefik, restic, Alloy, doctor) only read the registry,
# so adding a service never means editing four other files.
{ config, lib, ... }:
let
  inherit (lib) mkOption mkEnableOption types;

  serviceModule =
    { name, ... }:
    {
      options = {
        units = mkOption {
          type = types.listOf types.str;
          default = [ name ];
          description = "systemd units (without `.service`) that make up the service. Monitored by Alloy and checked by the doctor.";
        };

        route = mkOption {
          default = null;
          description = "Web UI route on the admin plane: `https://<subdomain>.<homelab.domain.admin>`. `null` means no route.";
          type = types.nullOr (
            types.submodule {
              options = {
                subdomain = mkOption {
                  type = types.str;
                  example = "git";
                };
                port = mkOption {
                  type = types.port;
                  description = "Loopback port the service listens on.";
                };
              };
            }
          );
        };

        backup = {
          paths = mkOption {
            type = types.listOf types.str;
            default = [ ];
            description = "Absolute paths holding state that restic must back up. Services using `DynamicUser` keep state under /var/lib/private/.";
          };
          exclude = mkOption {
            type = types.listOf types.str;
            default = [ ];
            description = "restic exclude patterns.";
          };
        };

        database = mkOption {
          default = null;
          description = "Remote (Neon) Postgres database used by the service. Drives the doctor's connectivity check and the optional logical dumps.";
          type = types.nullOr (
            types.submodule {
              options = {
                host = mkOption { type = types.str; };
                port = mkOption {
                  type = types.port;
                  default = 5432;
                };
                name = mkOption { type = types.str; };
                user = mkOption { type = types.str; };
                passwordFile = mkOption {
                  type = types.path;
                  description = "Runtime path of the file holding the password (a sops-nix secret path, never a store path).";
                };
              };
            }
          );
        };

        storage = mkOption {
          default = null;
          description = "Remote S3-compatible bucket used by the service (Neon object storage). Drives the doctor's reachability check.";
          type = types.nullOr (
            types.submodule {
              options = {
                endpoint = mkOption { type = types.str; };
                region = mkOption { type = types.str; };
                bucket = mkOption { type = types.str; };
                accessKeyIdFile = mkOption { type = types.path; };
                secretAccessKeyFile = mkOption { type = types.path; };
              };
            }
          );
        };
      };
    };
in
{
  options.homelab = {
    enable = mkEnableOption "the homelab stack (admin plane, apps, observability, backups)";

    domain = {
      admin = mkOption {
        type = types.str;
        example = "lab.example.com";
        description = ''
          Domain of the admin plane. `*.<admin>` resolves to this host's tailnet IP (DNS only) and is
          covered by one wildcard certificate. Use a dedicated subdomain so the wildcard record never
          overlaps names you publish.
        '';
      };
      cloudflareZone = mkOption {
        type = types.str;
        example = "example.com";
        description = "Name of the Cloudflare zone that contains `domain.admin`.";
      };
    };

    acme = {
      email = mkOption {
        type = types.str;
        example = "you@example.com";
        description = "Contact address for Let's Encrypt.";
      };
      useStaging = mkOption {
        type = types.bool;
        default = false;
        description = "Use the Let's Encrypt staging CA. Turn on while testing to stay clear of rate limits.";
      };
    };

    tailnetCidrs = mkOption {
      type = types.listOf types.str;
      default = [
        "100.64.0.0/10"
        "fd7a:115c:a1e0::/48"
      ];
      description = "Source ranges the `ts-only` middleware accepts: Tailscale's CGNAT and ULA ranges.";
    };

    ports = mkOption {
      description = ''
        Every port this stack uses, in one place. All of them except http/https/dns/forgejoSsh are
        loopback-only. Evaluation fails if two entries collide, which is the price of dropping
        per-container network namespaces. Override single entries freely (the others keep their defaults)
        and add your own services' ports to the same table so collisions are caught.
      '';
      default = { };
      type = types.submodule {
        freeformType = types.attrsOf types.port; # your own services can register theirs: homelab.ports.myapp = 9000
        options = lib.mapAttrs (_: default: mkOption { type = types.port; inherit default; }) {
          http = 80;
          https = 443;
          dns = 53;
          forgejoSsh = 2222;
          forgejo = 3000;
          uptimeKuma = 3001;
          adguardUi = 3002;
          traefikInternal = 8080;
          jellyfin = 8096; # fixed by Jellyfin's own network.xml; listed so collisions are caught
          alloy = 12345;
          cloudflared = 2000;
          paperless = 28981;
        };
      };
    };

    services = mkOption {
      type = types.attrsOf (types.submodule serviceModule);
      default = { };
      description = "Service registry. Filled by the app modules; read by ingress, backup, observability and the doctor.";
    };
  };

  config.assertions = lib.mkIf config.homelab.enable [
    {
      assertion =
        let
          v = lib.attrValues config.homelab.ports;
        in
        lib.length v == lib.length (lib.unique v);
      message = "homelab.ports contains a duplicate port number; every service needs its own, because they now share one network namespace.";
    }
  ];
}
