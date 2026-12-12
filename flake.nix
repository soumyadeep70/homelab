{
  description = "Homelab on NixOS: Forgejo, Paperless-ngx, Jellyfin, Uptime Kuma, AdGuard, Traefik and Tailscale as native systemd services";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    sops-nix = {
      url = "github:Mic92/sops-nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };

  outputs =
    {
      self,
      nixpkgs,
      sops-nix,
      ...
    }:
    let
      lib = nixpkgs.lib;
      systems = [
        "x86_64-linux"
        "aarch64-linux"
      ];
      forAllSystems = f: lib.genAttrs systems (system: f nixpkgs.legacyPackages.${system});

      # One tool list for `nix develop` and for the dev container (`packages.dev-tools`).
      devTools =
        pkgs: with pkgs; [
          sops
          age
          nixfmt
          statix
          deadnix
          nvd
          nixos-anywhere
          nixd
          shellcheck
          jq
          gnumake
        ];

      mkHost =
        modules:
        lib.nixosSystem {
          modules = [ self.nixosModules.default ] ++ modules;
        };
    in
    {
      # The reusable part: import this in any NixOS configuration and set `homelab.*`.
      nixosModules = {
        default = {
          imports = [
            ./modules
            sops-nix.nixosModules.sops
          ];
        };
      };

      nixosConfigurations = {
        # bare metal / full VM
        homelab = mkHost [
          ./hosts/homelab
          ./hosts/homelab/hardware-configuration.nix
        ];
        # an Incus / LXC system container (see docs/OPERATIONS.md, "Running in an Incus container")
        homelab-incus = mkHost [
          ./hosts/homelab
          ./hosts/homelab/incus.nix
        ];
      };

      packages = forAllSystems (pkgs: {
        # `nix profile install .#dev-tools` puts every tool on PATH (used by .devcontainer).
        dev-tools = pkgs.buildEnv {
          name = "homelab-dev-tools";
          paths = devTools pkgs;
        };
        init = pkgs.callPackage ./scripts/init.nix { };
        neon-bootstrap = pkgs.callPackage ./scripts/neon-bootstrap.nix { };
      });

      apps = forAllSystems (pkgs: {
        init = {
          type = "app";
          program = lib.getExe self.packages.${pkgs.stdenv.hostPlatform.system}.init;
        };
        neon-bootstrap = {
          type = "app";
          program = lib.getExe self.packages.${pkgs.stdenv.hostPlatform.system}.neon-bootstrap;
        };
      });

      devShells = forAllSystems (pkgs: {
        default = pkgs.mkShell { packages = devTools pkgs; };
      });

      formatter = forAllSystems (pkgs: pkgs.nixfmt-tree);

      checks = forAllSystems (pkgs: {
        # Pure-evaluation assertions about the example host; see tests/invariants.nix.
        invariants = import ./tests/invariants.nix {
          inherit pkgs;
          nixos = self.nixosConfigurations.homelab;
        };
        invariants-incus = import ./tests/invariants.nix {
          inherit pkgs;
          nixos = self.nixosConfigurations.homelab-incus;
        };
        # Building the packages runs shellcheck on the scripts (writeShellApplication).
        inherit (self.packages.${pkgs.stdenv.hostPlatform.system}) init neon-bootstrap;
      });
    };
}
