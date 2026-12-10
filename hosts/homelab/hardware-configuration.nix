# PLACEHOLDER. On the real machine replace this file with the output of:
#   nixos-generate-config --show-hardware-config > hosts/homelab/hardware-configuration.nix
# (or let nixos-anywhere / disko produce it). It exists so the flake evaluates out of the box.
{ lib, ... }:
{
  boot.loader.systemd-boot.enable = true;
  boot.loader.efi.canTouchEfiVariables = true;

  fileSystems."/" = {
    device = "/dev/disk/by-label/nixos";
    fsType = "ext4";
  };
  fileSystems."/boot" = {
    device = "/dev/disk/by-label/boot";
    fsType = "vfat";
  };

  nixpkgs.hostPlatform = lib.mkDefault "x86_64-linux";
}
