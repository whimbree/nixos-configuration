# atlas: the Miami VPS (1 vCPU, 1 GB). A lookout: its own ntfy and gatus
# watch wheatley from outside, so a dead wheatley (relay, headscale, ntfy,
# gatus) still raises an alarm. Also the standby relay (relay.nix, edge.nix).
# Installing: docs/atlas.md. Fleet-facing facts: meta.nix.
{ lib, pkgs, ... }: {
  imports = [
    ./disko.nix
    ./boot.nix
    ./memory.nix
    ./persist.nix
    ./sops.nix
    ./tailscale.nix
    ./deploy.nix
    ./backup.nix
    ./dns.nix
    ./nginx.nix
    ./ntfy.nix
    ./gatus.nix
    ./relay.nix
    ../modules/failure-notify.nix
  ];

  networking.hostName = "atlas";
  # Most VPSes hand out their address by DHCP. If this one wants a static
  # address, set it here (from the provider's panel) rather than DHCP.
  networking.useDHCP = lib.mkDefault true;
  networking.firewall.enable = true;
  networking.enableIPv6 = false;
  # One declarative, atomically loaded ruleset (modules: dns-guard, edge-relay,
  # tailscale-host-firewall). flushRuleset: every load starts from an empty
  # ruleset, so nothing that isn't declared here survives (off by default).
  networking.nftables = { enable = true; flushRuleset = true; };

  # Alerts from this box go to its own ntfy: the point of it is to keep
  # working while wheatley's is down.
  homelab.failureNotify.url = "http://127.0.0.1:2586/monitoring";

  services.prometheus.exporters.node = {
    enable = true;
    listenAddress = "127.0.0.1";
    enabledCollectors = [ "systemd" ];
  };
  homelab.observabilityAgent.prometheusScrapes.node = {
    port = 9100;
    scrapeInterval = "120s";
  };

  # Bastion builds and pushes its system (deploy.nix); it never upgrades or
  # builds by itself.
  nix.gc.options = lib.mkForce "--delete-older-than 14d";

  time.timeZone = "America/New_York";

  users.users.bree.extraGroups = [ "wheel" ];

  environment.systemPackages = with pkgs; [ git vim curl htop dnsutils ];

  system.stateVersion = "26.11";
}
