{
  description = "Homelab on NixOS: Forgejo, Paperless-ngx, Jellyfin, Uptime Kuma, AdGuard, Traefik and Tailscale as native systemd services";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    flake-parts = {
      url = "github:hercules-ci/flake-parts";
      inputs.nixpkgs-lib.follows = "nixpkgs";
    };
    git-hooks.url = "github:cachix/git-hooks.nix";
    treefmt-nix = {
      url = "github:numtide/treefmt-nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    sops-nix = {
      url = "github:Mic92/sops-nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };

  outputs =
    { flake-parts, self, ... }@inputs:
    flake-parts.lib.mkFlake { inherit inputs; } {
      imports = [
        ./modules
        inputs.treefmt-nix.flakeModule
        inputs.git-hooks.flakeModule
      ];
      systems = [
        "x86_64-linux"
        "aarch64-linux"
      ];

      flake.nixosConfigurations = {
        # bare metal / full VM
        homelab = inputs.nixpkgs.lib.nixosSystem {
          modules = [
            self.nixosModules.default
            ./hosts/homelab
            ./hosts/homelab/hardware-configuration.nix
          ];
          specialArgs = {
            inherit inputs self;
          };
        };
        # an Incus / LXC system container (see docs/OPERATIONS.md, "Running in an Incus container")
        homelab-incus = inputs.nixpkgs.lib.nixosSystem {
          modules = [
            self.nixosModules.default
            ./hosts/homelab
            ./hosts/homelab/incus.nix
          ];
          specialArgs = {
            inherit inputs self;
          };
        };
      };

      perSystem =
        {
          self',
          config,
          pkgs,
          lib,
          ...
        }:
        {
          packages = {
            dev-tools = pkgs.buildEnv {
              name = "homelab-dev-tools";
              paths =
                (with pkgs; [
                  sops
                  age
                  nvd
                  nixos-anywhere
                  nixd
                  jq
                  gnumake
                ])
                ++ [ config.treefmt.build.wrapper ];
            };
            pre-commit-setup = pkgs.writeShellScriptBin "setup-pre-commit" ''
              set -e
              ${config.pre-commit.installationScript}
            '';
            init = pkgs.callPackage ./scripts/init.nix { };
            neon-bootstrap = pkgs.callPackage ./scripts/neon-bootstrap.nix { };
          };
          apps = {
            init = {
              type = "app";
              program = lib.getExe self'.packages.init;
            };
            neon-bootstrap = {
              type = "app";
              program = lib.getExe self'.packages.neon-bootstrap;
            };
          };
          treefmt = {
            flakeFormatter = true;
            flakeCheck = true;
            projectRootFile = "flake.nix";
            programs = {
              deadnix.enable = true;
              statix.enable = true;
              nixfmt.enable = true;
              mdformat.enable = true;
              shellcheck.enable = true;
              actionlint.enable = true;
            };
            settings = {
              cache = false;
            };
          };
          checks = {
            invariants = import ./tests/invariants.nix {
              inherit pkgs;
              nixos = self.nixosConfigurations.homelab;
            };
            invariants-incus = import ./tests/invariants.nix {
              inherit pkgs;
              nixos = self.nixosConfigurations.homelab-incus;
            };
          };
          pre-commit.settings = {
            excludes = [ "flake.lock" ];
            hooks = {
              treefmt.enable = true;
              treefmt.package = config.treefmt.build.wrapper;
            };
          };
          devShells.default = pkgs.mkShell {
            packages = [ self'.packages.dev-tools ];
            shellHook = ''
              ${config.pre-commit.installationScript}
            '';
          };
        };
    };
}
