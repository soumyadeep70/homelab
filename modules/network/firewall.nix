# The firewall is what makes the admin plane tailnet-only.
# Admin ports are only opened on `tailscale0` not globally.
{
  config,
  lib,
  ...
}:
let
  forgejoOn = config.homelab.forgejo.enable;
  adguardOn = config.homelab.adguard.enable;

  adminTcp = [
    config.homelab.ports.http
    config.homelab.ports.https
  ]
  ++ lib.optional forgejoOn config.homelab.ports.forgejoSsh
  ++ lib.optional adguardOn config.homelab.ports.dns;
  adminUdp = lib.optional adguardOn config.homelab.ports.dns;

  openEverywhere = lib.intersectLists (adminTcp ++ adminUdp) (
    config.networking.firewall.allowedTCPPorts ++ config.networking.firewall.allowedUDPPorts
  );
in
{
  config = lib.mkIf config.homelab.enable {
    networking.firewall = {
      enable = lib.mkDefault true;
      interfaces.${config.services.tailscale.interfaceName} = {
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
          (networking.firewall.allowedTCPPorts/allowedUDPPorts). They must only be reachable
          via ${config.services.tailscale.interfaceName}. Remove them from the global lists;
          homelab opens them on ${config.services.tailscale.interfaceName} by itself.
        '';
      }
    ];
  };
}
