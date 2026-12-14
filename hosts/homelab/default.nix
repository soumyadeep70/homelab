{
  pkgs,
  ...
}:
{
  networking.hostName = "homelab";
  time.timeZone = "UTC";
  system.stateVersion = "26.11"; # the FIRST installed release; never bump it to "upgrade"

  homelab = {
    enable = true;
    secrets.file = ../../secrets/homelab.yaml;
    # public.enable = true;            # optional Cloudflare Tunnel; read docs/DESIGN.md first

    domain = {
      admin = "lab.soumyadeep.qzz.io";
      cloudflareZone = "soumyadeep.qzz.io";
    };
    acme = {
      email = "soumyadeepdash70@gmail.com";
      useStaging = true; # set true for the first deploy, then flip it back
    };
  };

  homelab.adguard.enable = true;
  homelab.uptimeKuma.enable = true;

  homelab.jellyfin = {
    enable = true;
    mediaDir = "/srv/media";
    hardwareAcceleration = true;
  };

  # hardware specific (GPU: Intel HD 620)
  services.jellyfin = {
    hardwareAcceleration = {
      enable = true;
      type = "qsv";
      device = "/dev/dri/renderD128";
    };
    transcoding = {
      enableHardwareEncoding = true;
      hardwareDecodingCodecs = {
        h264 = true;
        hevc = true;
        hevc10bit = true;
        mpeg2 = true;
        vc1 = true;
        vp8 = true;
        vp9 = true;
      };
      hardwareEncodingCodecs = {
        hevc = true;
      };
    };
  };
  boot.kernelParams = [
    "i915.enable_guc=2"
    "i915.enable_fbc=1"
  ];
  hardware.graphics = {
    enable = true;
    extraPackages = with pkgs; [
      intel-media-driver
      intel-media-sdk
      intel-compute-runtime-legacy1
    ];
  };
  nixpkgs.config.permittedInsecurePackages = [
    "intel-media-sdk-23.2.2"
  ];

  # Values come from `nix run .#neon-bootstrap`. Hostnames are identifiers; passwords are in sops.
  homelab.forgejo = {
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

  homelab.paperless = {
    enable = true;
    database.host = "ep-REPLACE-ME-2.ap-southeast-1.aws.neon.tech";
    # ocrLanguage = "eng+deu";
  };

  homelab.observability = {
    enable = true;
    grafanaCloud = {
      promUrl = "https://prometheus-prod-REPLACE-ME.grafana.net/api/prom/push";
      promUser = "123456";
      lokiUrl = "https://logs-prod-REPLACE-ME.grafana.net/loki/api/v1/push";
      lokiUser = "123456";
    };
  };

  homelab.backup = {
    enable = true;
    repository = "/var/backup/restic"; # point at an external disk, NAS mount or remote!
    databaseDumps.enable = true;
  };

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
      # REPLACE with your real public key(s).
      "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIREPLACEMEREPLACEMEREPLACEMEREPLACEMEXX replace-me"
    ];
  };
  security.sudo.wheelNeedsPassword = false;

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
