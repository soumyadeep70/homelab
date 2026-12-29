# Entry point of the reusable module set. Import it (via `nixosModules.default`) and set `homelab.*`.
{
  flake.nixosModules.default =
    { ... }:
    {
      imports = [
        ./options.nix
        ./secrets.nix
        ./network/tailscale.nix
        ./network/firewall.nix
        ./network/caddy.nix
        ./network/adguard.nix
        ./network/cloudflare-dns.nix
        ./network/cloudflared.nix
        ./apps/paperless.nix
        ./apps/jellyfin.nix
        ./observability.nix
        ./backup.nix
        ./doctor.nix
      ];
    };
}
