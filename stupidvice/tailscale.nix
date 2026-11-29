{ config, lib, pkgs, ... }:
let
  meta = import ./meta.nix;
in {
  services.tailscale = {
    enable = true;
    # One-time headscale pre-auth key, put there at install (docs/stupidvice.md).
    # Used only while the node isn't logged in; afterwards the login lives
    # in /var/lib/tailscale (persisted) and the key may be deleted.
    authKeyFile = "/persist/etc/tailscale-authkey";
    extraUpFlags = [ "--login-server=https://headscale.whimsical.cloud" ];
    # An exit node in Miami, like wheatley's. `tailscale set` runs at every
    # start, so this holds even after the first login. headscale must
    # approve the route once (docs/stupidvice.md).
    extraSetFlags = [ "--advertise-exit-node" ];
    # IP forwarding and loose reverse-path filtering for an exit node.
    useRoutingFeatures = "server";
  };

  networking.firewall = {
    allowedUDPPorts = [ config.services.tailscale.port ];
    checkReversePath = "loose";
    trustedInterfaces = [ "tailscale0" ];
  };

  # SSH only over the tailnet; the provider's console is the way in if
  # Tailscale ever fails (bree's password is in profiles/users.nix).
  services.openssh.openFirewall = false;

  environment.systemPackages = [ pkgs.tailscale ];

  # As an exit node it forwards: BBR and UDP GRO forwarding on the uplink, as
  # on wheatley (modules/tailscale-performance.nix). The uplink's name is
  # known once installed (meta.nix); until then, BBR alone.
  homelab.tailscalePerformance = lib.mkIf (meta.uplink != null) {
    enable = true;
    inherit (meta) uplink;
  };
  boot.kernelModules = [ "tcp_bbr" ];
  boot.kernel.sysctl = {
    "net.ipv4.tcp_congestion_control" = "bbr";
    "net.core.default_qdisc" = "fq";
  };
}
