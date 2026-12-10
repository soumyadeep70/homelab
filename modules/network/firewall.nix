# The firewall is what makes the admin plane tailnet-only.
#
# Compose version: "Tailscale is mandatory by construction": Traefik and AdGuard had no network at all
#                  outside the Tailscale container's namespace.
# Native version : the NixOS firewall is default-deny; admin ports are opened on `tailscale0` and nowhere
#                  else. Because "by construction" can no longer come from namespaces, it is enforced at
#                  *evaluation* time instead: opening an admin port globally fails the build.
{ config, lib, ... }:
let
  cfg = config.homelab;
  p = cfg.ports;
  ts = config.services.tailscale.interfaceName;

  forgejoOn = cfg.forgejo.enable;
  adguardOn = cfg.adguard.enable;

  adminTcp = [
    p.http
    p.https
  ]
  ++ lib.optional forgejoOn p.forgejoSsh
  ++ lib.optional adguardOn p.dns;
  adminUdp = lib.optional adguardOn p.dns;

  openEverywhere = lib.intersectLists (adminTcp ++ adminUdp) (
    config.networking.firewall.allowedTCPPorts ++ config.networking.firewall.allowedUDPPorts
  );
in
{
  config = lib.mkIf cfg.enable {
    networking.firewall = {
      enable = lib.mkDefault true; # a plain `false` then reaches the assertion below instead of a bare conflict
      interfaces.${ts} = {
        allowedTCPPorts = adminTcp;
        allowedUDPPorts = adminUdp;
      };
    };

    assertions = [
      {
        assertion = config.networking.firewall.enable;
        message = "homelab: the firewall must stay enabled; it is the only thing keeping the admin plane on the tailnet.";
      }
      {
        assertion = openEverywhere == [ ];
        message = ''
          homelab: admin-plane port(s) ${toString openEverywhere} are open on ALL interfaces
          (networking.firewall.allowedTCPPorts/allowedUDPPorts). They must only be reachable via ${ts}.
          Remove them from the global lists; homelab opens them on ${ts} by itself.
        '';
      }
    ];
  };
}
