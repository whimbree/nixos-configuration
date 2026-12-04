{ config, lib, pkgs, ... }:
# A host's firewall as one declarative nftables ruleset, loaded atomically.
# The modules that add rules (dns-guard, edge-relay, tailscale-host-firewall)
# switch to their nftables variants with it.
let
  cfg = config.homelab.nftables;
in {
  options.homelab.nftables.enable = lib.mkEnableOption "nftables as the host firewall";

  config = lib.mkIf cfg.enable {
    networking.nftables = {
      enable = true;
      # Every load starts from an empty ruleset: nothing that isn't declared
      # survives, not even leftovers of the iptables days (off by default).
      flushRuleset = true;
    };

    # The flush also takes podman's per-container rules: rebuild them.
    systemd.services.podman-network-reload = lib.mkIf config.virtualisation.podman.enable {
      description = "Rebuild podman's firewall rules after an nftables load";
      after = [ "nftables.service" ];
      partOf = [ "nftables.service" ];
      wantedBy = [ "nftables.service" ];
      serviceConfig.Type = "oneshot";
      script = "${config.virtualisation.podman.package}/bin/podman network reload --all";
    };
  };
}
