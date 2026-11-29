{ config, pkgs, ... }: {
  services.tailscale = {
    enable = true;
    # One-time headscale pre-auth key, put there at install (docs/stupidvice.md).
    # Used only while the node isn't logged in; afterwards the login lives
    # in /var/lib/tailscale (persisted) and the key may be deleted.
    authKeyFile = "/persist/etc/tailscale-authkey";
    extraUpFlags = [ "--login-server=https://headscale.whimsical.cloud" ];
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

  # BBR for its few TCP connections; no UDP GRO tuning, it forwards nothing.
  boot.kernelModules = [ "tcp_bbr" ];
  boot.kernel.sysctl = {
    "net.ipv4.tcp_congestion_control" = "bbr";
    "net.core.default_qdisc" = "fq";
  };
}
