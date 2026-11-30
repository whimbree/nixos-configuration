{ config, lib, pkgs, ... }:
# What a host needs to stay reachable (and, where there is one, to feed its
# watchdog) is never reclaimed or swapped out: within its guarantee
# (memory.min) a unit's memory stays in RAM, so under memory pressure it
# doesn't wait on the disk to run. On 2026-11-30 bastion froze for good
# without this: PID 1 and journald were swapped out, the disk was saturated,
# and its hardware watchdog reset it (bastion/protect-essentials.nix).
#
# A guarantee only protects what the unit actually uses; it reserves nothing.
# Sizes are a few times the use measured on 2026-11-30 (the VPSes: PID 1 16-31M,
# journald 54-61M, tailscaled 26-28M, the rest under 10M). A child's
# guarantee only holds within its parent's, so system.slice gets the sum.
#
# Containers aren't covered: podman runs them in their own cgroup (libpod-*),
# not their service's (e.g. headscale on wheatley).
let
  cfg = config.homelab.protectEssentials;
  available = {
    systemd-journald = true;
    systemd-logind = true;
    sshd = config.services.openssh.enable;
    systemd-networkd = config.systemd.network.enable;
    NetworkManager = config.networking.networkmanager.enable;
    dbus-broker = config.services.dbus.implementation == "broker";
    dbus = config.services.dbus.implementation == "dbus";
    tailscaled = config.services.tailscale.enable;
    ntfy-sh = config.services.ntfy-sh.enable;
  };
  guarantees = lib.filterAttrs (name: _: available.${name} or true) cfg.services;
  toMiB = s: lib.toInt (lib.removeSuffix "M" s);
in {
  options.homelab.protectEssentials = {
    enable = lib.mkEnableOption "guaranteed memory for what keeps a host reachable" // {
      default = true;
    };
    init = lib.mkOption {
      type = lib.types.str;
      default = "64M";
      description = "Guarantee for PID 1 (init.scope).";
    };
    services = lib.mkOption {
      type = lib.types.attrsOf lib.types.str;
      description = "Guarantees per service, in MiB (\"32M\"); absent services are skipped.";
      default = {
        systemd-journald = "48M";
        sshd = "16M";
        systemd-networkd = "16M";
        NetworkManager = "32M";
        systemd-logind = "8M";
        dbus-broker = "16M";
        dbus = "16M";
        tailscaled = "64M"; # remote access
        ntfy-sh = "32M"; # alerts
      };
    };
  };

  config = lib.mkIf cfg.enable {
    systemd.services = lib.mapAttrs (_: min: { serviceConfig.MemoryMin = min; }) guarantees;
    systemd.slices.system.sliceConfig.MemoryMin =
      "${toString (lib.foldl' (sum: m: sum + toMiB m) 0 (lib.attrValues guarantees))}M";

    # PID 1: init.scope can't be declared like a service, but takes a drop-in,
    # which NixOS picks up from a package.
    systemd.packages = [
      (pkgs.writeTextDir "etc/systemd/system/init.scope.d/50-memory-min.conf" ''
        [Scope]
        MemoryMin=${cfg.init}
      '')
    ];
  };
}
