{ config, lib, pkgs, ... }:
let
  meta = import ./meta.nix;
in {
  services.tailscale = {
    enable = true;
    # One-time headscale pre-auth key, put there at install (docs/atlas.md).
    # Used only while the node isn't logged in; afterwards the login lives
    # in /var/lib/tailscale (persisted) and the key may be deleted.
    authKeyFile = "/persist/etc/tailscale-authkey";
    # --accept-dns=false: gatus and the DNS updater here must see the public
    # answers, not the tailnet's extra records; nothing here uses MagicDNS.
    # Stated for `tailscale up` too, which refuses to drop a non-default setting.
    extraUpFlags = [ "--login-server=https://headscale.whimsical.cloud" "--accept-dns=false" ];
    # An exit node in Miami, like wheatley's. `tailscale set` runs at every
    # start, so this holds even after the first login. headscale must
    # approve the route once (docs/atlas.md).
    extraSetFlags = [ "--advertise-exit-node" "--accept-dns=false" ];
    # IP forwarding and loose reverse-path filtering for an exit node.
    useRoutingFeatures = "server";
  };

  networking.firewall = {
    allowedUDPPorts = [ config.services.tailscale.port ];
    checkReversePath = "loose";
    # From the tailnet only SSH, not blanket trust: if the headscale ACLs were
    # ever rewritten, other ports stay closed.
    interfaces.tailscale0.allowedTCPPorts = [ 22 ];
  };
  # ...which only holds with tailscale's own accept-all chain unhooked.
  homelab.tailscaleHostFirewall.enable = true;

  # SSH only over the tailnet; the provider's console is the way in if
  # Tailscale ever fails (bree's password is in profiles/users.nix).
  services.openssh.openFirewall = false;

  environment.systemPackages = [ pkgs.tailscale ];

  # As an exit node it forwards: BBR and UDP GRO forwarding on the uplink, as
  # on wheatley (modules/tailscale-performance.nix). The uplink's name is
  # known once installed (meta.nix).
  homelab.tailscalePerformance = lib.mkIf (meta.uplink != null) {
    enable = true;
    inherit (meta) uplink;
  };
  # Until then, BBR alone (the module sets the same once enabled).
  boot.kernelModules = lib.mkIf (meta.uplink == null) [ "tcp_bbr" ];
  boot.kernel.sysctl = lib.mkIf (meta.uplink == null) {
    "net.ipv4.tcp_congestion_control" = "bbr";
    "net.core.default_qdisc" = "fq";
  };
}
