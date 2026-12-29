# What changes when the host is an Incus (or LXD / Proxmox) *system container* instead of a machine.
# Use it INSTEAD of hardware-configuration.nix (see flake.nix: `homelab-incus`).
#
# Half of the work is on the Incus side (device, nesting, mounts); those commands are in
# docs/OPERATIONS.md, "Running in an Incus container". Without them this config evaluates fine
# but services fail at runtime, so read both.
{
  lib,
  modulesPath,
  ...
}:
{
  # Sets boot.isContainer (no kernel, bootloader or initrd) AND the hook that repoints /sbin/init at the
  # new generation on every switch. Without that hook the container would reboot into the generation the
  # image shipped with, silently discarding your configuration.
  imports = [ "${modulesPath}/virtualisation/lxc-container.nix" ];

  nixpkgs.hostPlatform = lib.mkDefault "x86_64-linux"; # aarch64-linux on an ARM Incus host

  # sops-nix keeps decrypted secrets on a ramfs by default; an unprivileged container is not allowed to
  # mount one. tmpfs lives under /run, which the container already has. (Secrets could reach swap on a
  # HOST kernel older than 6.4, which sops-nix documents; use a current host kernel.)
  sops.useTmpfs = true;

  # The default "loose" reverse-path filter makes the firewall load an xt_rpfilter / fib rule, i.e. a
  # kernel module the *host* must provide. A container cannot load modules. The filter is redundant here:
  # admin ports are only opened on tailscale0 and every virtual host rejects non-tailnet sources, so a spoofed source
  # on eth0 gets nowhere. Remove this line if your Incus host has the module and you want the filter.
  networking.firewall.checkReversePath = lib.mkForce false;

  # NOTE: lxc-container.nix lets root log in on the container console with an empty password (it is
  # a convenience for `incus console`). SSH is unaffected: root login and passwords are disabled in
  # default.nix. Set a root password hash here if you do not want an empty one.

  # Where state lives matters more in a container: /var/lib, the restic repository and the media library
  # are all inside the container's root filesystem unless you mount something. Mount host paths with
  # Incus `disk` devices and point the options at them, e.g.:
  #   homelab.backup.repository = "/mnt/backup/restic";   # incus device add homelab backup disk ...
  #   homelab.jellyfin.mediaDir = "/srv/media";           # incus device add homelab media  disk ... readonly=true
}
