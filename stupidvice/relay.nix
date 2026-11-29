# The standby relay (edge.nix, `standby`): a second tunnel from bastion and
# the same relaying as wheatley, so public DNS can switch here when wheatley
# is down. Inert until edge.standby.enable (stupidvice installed, uplink
# known).
{ lib, edge, ... }: {
  imports = [ ../modules/edge-relay.nix ];

  config = lib.mkIf (edge.enable && edge.standby.enable) {
    # Plain HTTP to any relayed name gets a redirect to HTTPS, as on wheatley.
    services.nginx.virtualHosts."_" = {
      onlySSL = lib.mkForce false;
      forceSSL = true;
    };
    networking.firewall.allowedTCPPorts = [ 80 ];
  };
}
