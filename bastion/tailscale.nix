{ config, lib, pkgs, ... }:
let vmLib = import ./lib/vm-lib.nix { inherit lib; };
in {
  # enable tailscale
  # On the default port 41641. Every NixOS host behind the house address needs
  # its own (megakill: 41642): the router drops a second host's packets to a
  # peer the first already reaches from the same port (megakill/tailscale.nix).
  services.tailscale = {
    enable = true;
    # Exit node (set by hand until now, kept), and the webrtc VM as a subnet
    # route: LiveKit offers its own address to tailnet devices next to the
    # relay's (bastion/hosts/t1/webrtc.nix), since a browser that loaded Fluxer
    # over the tailnet only sends from tailscale0. Only the media ports are
    # let through (firewall-nft.nix, from-tailnet). Approved by headscale's
    # autoApprovers (wheatley/services/headscale-policy.nix).
    extraSetFlags = [
      "--advertise-exit-node"
      "--advertise-routes=${(vmLib.getVM "webrtc").ip}/32"
    ];
  };

  networking.firewall = {
    # allow the Tailscale UDP port through the firewall
    allowedUDPPorts = [ 41641 ];
    # allow Tailscale exit nodes to work
    checkReversePath = "loose";
    # From the tailnet only what bastion serves there, not blanket trust: if
    # the headscale ACLs were ever rewritten, other ports stay closed. NFS and
    # SMB: nas.nix. DNAT-forwarded ports (the sites, forward-*) don't reach
    # INPUT.
    interfaces.tailscale0.allowedTCPPorts = [ 22 ]; # SOCKS (1080): services.nix
  };
  # ...which only holds with tailscale's own accept-all chain unhooked.
  homelab.tailscaleHostFirewall.enable = true;
  homelab.nftables.enable = true; # firewall-nft.nix instead of the iptables rules

  # disable SSH access through the firewall, only way in will be through tailscale
  services.openssh.openFirewall = false;

  # make the tailscale binary available to all users
  environment.systemPackages = [ pkgs.tailscale ];

  # needed for tailscale exit node
  boot.kernel.sysctl."net.ipv4.ip_forward" = 1;
  boot.kernel.sysctl."net.ipv6.conf.all.forwarding" = 1;

  # BBR + UDP GRO forwarding on the uplink (modules/tailscale-performance.nix).
  homelab.tailscalePerformance = {
    enable = true;
    uplink = "enp1s0";
  };
}
