# Shared host configuration. Everything homelab-specific is `homelab.*`; the rest is ordinary NixOS.
# Where it runs is chosen in flake.nix: bare metal/VM adds ./hardware-configuration.nix,
# an Incus/LXC container adds ./incus.nix.
{ pkgs, ... }:
{
  networking.hostName = "homelab";
  time.timeZone = "UTC";
  system.stateVersion = "26.05"; # the release you FIRST installed; never bump it to "upgrade"

  # ---------------------------------------------------------------- the stack
  homelab = {
    enable = true;
    secrets.file = ../../secrets/homelab.yaml;

    domain = {
      admin = "lab.example.com";
      cloudflareZone = "example.com";
    };
    acme = {
      email = "you@example.com";
      useStaging = false; # set true for the first deploy, then flip it back
    };

    adguard.enable = true;
    uptimeKuma.enable = true;

    jellyfin = {
      enable = true;
      mediaDir = "/srv/media";
      # hardwareAcceleration = true;   # + hardware.graphics.enable and the right driver package
    };

    # Values come from `nix run .#neon-bootstrap`. Hostnames are identifiers; passwords are in sops.
    forgejo = {
      enable = true;
      database.host = "ep-REPLACE-ME.ap-southeast-1.aws.neon.tech";
      storage = {
        endpoint = "REPLACE-ME.storage.ap-southeast-1.aws.neon.tech";
        region = "ap-southeast-1";
      };
      admin = {
        username = "admin";
        email = "you@example.com";
      };
    };
    paperless = {
      enable = true;
      database.host = "ep-REPLACE-ME-2.ap-southeast-1.aws.neon.tech";
      # ocrLanguage = "eng+deu";
    };

    observability = {
      enable = true;
      grafanaCloud = {
        promUrl = "https://prometheus-prod-REPLACE-ME.grafana.net/api/prom/push";
        promUser = "123456";
        lokiUrl = "https://logs-prod-REPLACE-ME.grafana.net/loki/api/v1/push";
        lokiUser = "123456";
      };
    };

    backup = {
      enable = true;
      repository = "/var/backup/restic"; # point at an external disk, NAS mount or remote!
      databaseDumps.enable = true;
    };

    # public.enable = true;            # optional Cloudflare Tunnel; read docs/DESIGN.md first
  };

  # ---------------------------------------------------------------- the host itself
  # Not part of the compose repo's scope ("keep SSH key-only"), but a NixOS box without a way in is a brick.
  services.openssh = {
    enable = true;
    openFirewall = true; # LAN; set false and open it on tailscale0 instead for tailnet-only SSH
    settings = {
      PasswordAuthentication = false;
      KbdInteractiveAuthentication = false;
      PermitRootLogin = "no";
    };
  };

  users.users.admin = {
    isNormalUser = true;
    extraGroups = [ "wheel" ];
    openssh.authorizedKeys.keys = [
      # REPLACE with your real public key(s). This placeholder can never match a real key; it only
      # exists because NixOS refuses to evaluate a system nobody could log in to.
      "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIREPLACEMEREPLACEMEREPLACEMEREPLACEMEXX replace-me"
    ];
  };
  security.sudo.wheelNeedsPassword = false; # key-only login; tighten if you prefer

  nix.settings = {
    experimental-features = [
      "nix-command"
      "flakes"
    ];
    trusted-users = [ "@wheel" ];
  };
  nix.gc = {
    automatic = true;
    dates = "weekly";
    options = "--delete-older-than 30d";
  };

  environment.systemPackages = [ pkgs.git ];
}
