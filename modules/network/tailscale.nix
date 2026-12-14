# Tailscale: the only way into the admin plane.
{
  config,
  lib,
  ...
}:
{
  options.homelab.tailscale = {
    hostname = lib.mkOption {
      type = lib.types.str;
      default = "homelab-${config.networking.hostName}";
      defaultText = lib.literalExpression ''"homelab-''${config.networking.hostName}"'';
      description = "Node name in the tailnet.";
    };
    openFirewall = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        Open Tailscale's UDP port to the internet. Off by default (no inbound ports, ever); peers then
        reach you through NAT traversal or DERP relays. Turn it on for guaranteed direct connections.
      '';
    };
  };

  config = lib.mkIf config.homelab.enable {
    sops.secrets."tailscale/auth-key" = { };

    services.tailscale = {
      enable = true;
      # Reusable key tagged tag:homelab. It is only consumed while the node is logged out;
      # once /var/lib/tailscale holds state it is ignored.
      authKeyFile = config.sops.secrets."tailscale/auth-key".path;
      openFirewall = config.homelab.tailscale.openFirewall;
      useRoutingFeatures = "none";
      extraUpFlags = [
        "--hostname=${config.homelab.tailscale.hostname}"
        "--accept-dns=false" # == TS_ACCEPT_DNS=false: never touch the host's resolver
      ];
    };

    # Recommended by Tailscale on NixOS: the default strict rp_filter drops tailnet traffic that
    # arrives on tailscale0 with a source the routing table would send elsewhere.
    networking.firewall.checkReversePath = "loose";

    homelab.services.tailscale.units = [ "tailscaled" ];
  };
}
