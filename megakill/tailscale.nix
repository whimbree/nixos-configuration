{ config, pkgs, ... }: {
  # enable tailscale
  services.tailscale = { enable = true; };

  networking.firewall = {
    # allow the Tailscale UDP port through the firewall
    allowedUDPPorts = [ 41641 ];
    # allow Tailscale exit nodes to work
    checkReversePath = "loose";
    # always allow traffic from your Tailscale network
    trustedInterfaces = [ "tailscale0" ];
  };

  # disable SSH access through the firewall, only way in will be through tailscale
  services.openssh.openFirewall = false;

  # make the tailscale binary available to all users
  # headplane is served on the tailnet only, by a name headscale's DNS gives
  # out (wheatley/services/nginx.nix). megakill asks public DNS servers too, and
  # takes whichever answers first, which is never tailscale's, so pin it.
  # Remove once tailscale is megakill's only DNS route.
  networking.hosts."100.64.0.3" = [ "headplane.whimsical.cloud" ];

  environment.systemPackages = [
    pkgs.tailscale
    # deploy .#wheatley --ssh-user bree --interactive-sudo true (flake.nix)
    pkgs.deploy-rs
  ];

  # needed for tailscale exit node
  boot.kernel.sysctl."net.ipv4.ip_forward" = 1;
  boot.kernel.sysctl."net.ipv6.conf.all.forwarding" = 1;

  # BBR + UDP GRO forwarding on the uplink (modules/tailscale-performance.nix).
  homelab.tailscalePerformance = {
    enable = true;
    uplink = "enp5s0";
  };

  # Remote unlock of bastion: its initrd, reached through wheatley over the
  # relay tunnel (edge.nix, tunnel.initrd). Its own name, since the initrd
  # has its own host key.
  programs.ssh.knownHosts.wheatley-initrd.publicKey =
    "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIKi3k0NB7Olzh5cbyUopFv95KouUz024hGs0vJAriLDn";
  programs.ssh.knownHosts.atlas-initrd.publicKey =
    "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAID5F0SUqcnd7Nv858waIGhPHplpiczJ+6uflHC2nz17a";
  programs.ssh.extraConfig = ''
    Host bastion-unlock
      HostName 10.100.0.6
      User root
      ProxyJump wheatley

    # atlas at boot: its initrd waits for the disk passphrase on the public
    # address (atlas/boot.nix), with its own host key (atlas-initrd above).
    Host atlas-unlock
      HostName atlas.whimsical.cloud
      User root
      HostKeyAlias atlas-initrd

    # wheatley at boot, the same way: its initrd on its public address.
    Host wheatley-unlock
      HostName relay.whimsical.cloud
      User root
      HostKeyAlias wheatley-initrd
  '';
}
