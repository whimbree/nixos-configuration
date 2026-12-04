{ config, pkgs, lib, ... }: {
  imports = [
    ./services/nginx.nix
    ../modules/edge-relay.nix
    ./services/headscale.nix
    ./services/headscale-policy.nix
    ./services/ntfy.nix
    ./services/gatus.nix
  ];


  systemd.services.sockd = {
    description = "microsocks SOCKS5 proxy";
    wantedBy = [ "multi-user.target" ];

    serviceConfig = {
      Type = "simple";
      ExecStart = "${pkgs.microsocks}/bin/microsocks -i 0.0.0.0 -p 1080";
    };
  };
  networking.firewall.interfaces.tailscale0.allowedTCPPorts = [ 1080 ];

  # open TCP port 80 443 for nginx
  networking.firewall.allowedTCPPorts = [ 80 443 ];
  # open UDP port 3478 for Headscale DERP
  networking.firewall.allowedUDPPorts = [ 3478 ];

}
