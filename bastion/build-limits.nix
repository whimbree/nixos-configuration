{ config, lib, pkgs, ... }:
# Rebuilding must never take bastion down. On 2026-11-29 it did, twice: a
# `nixos-rebuild switch` while the MicroVMs were starting froze the host
# (RCU stalls, then the watchdog reset it). Evaluating bastion's
# configuration alone peaks at about 4.2 GB, and with the VMs up bastion has
# about 6 GB to spare, less while they start; ZFS's cache gives memory back
# only slowly. So everything a rebuild runs is confined, at low priority:
#
# - nix-daemon (the builds) and nixos-upgrade (the nightly upgrade, which
#   also evaluates) get hard memory caps: past them the kernel kills inside
#   that cgroup instead of starving the host;
# - `nixos-rebuild` itself, run by hand, goes through a wrapper that puts it
#   (and so the evaluation) in build.slice with the same kind of caps;
# - systemd-oomd kills a build first when memory pressure rises.
#
# A build that needs more than this fails with "Killed"; run it from megakill
# instead and push the result:
#   nixos-rebuild switch --flake /etc/nixos#bastion --target-host bree@bastion --sudo --ask-sudo-password
let
  low = {
    CPUWeight = 20; # default 100
    # No effect on bastion's disks (no I/O scheduler, and ZFS writes from its
    # own threads; protect-essentials.nix), kept for any that would honour it.
    IOWeight = 20;
    ManagedOOMMemoryPressure = "kill";
    ManagedOOMMemoryPressureLimit = "40%";
  };
  real = config.system.build.nixos-rebuild;
  wrapper = pkgs.writeShellScriptBin "nixos-rebuild" ''
    # bastion/build-limits.nix: evaluate and build inside build.slice, capped.
    if [ "$(id -u)" -eq 0 ] && [ -z "''${NIXOS_REBUILD_CONFINED:-}" ]; then
      exec ${pkgs.systemd}/bin/systemd-run --quiet --scope --collect --slice=build.slice \
        -p MemoryHigh=5G -p MemoryMax=6G -p CPUWeight=20 -p IOWeight=20 \
        ${pkgs.coreutils}/bin/env NIXOS_REBUILD_CONFINED=1 ${real}/bin/nixos-rebuild "$@"
    fi
    exec ${real}/bin/nixos-rebuild "$@"
  '';
in
{
  systemd.services.nix-daemon.serviceConfig = low // {
    MemoryHigh = "4G";
    MemoryMax = "6G";
  };
  systemd.services.nixos-upgrade.serviceConfig = low // {
    MemoryHigh = "5G";
    MemoryMax = "6G";
  };
  systemd.slices.build.sliceConfig = {
    ManagedOOMMemoryPressure = "kill";
    ManagedOOMMemoryPressureLimit = "40%";
  };

  # Ahead of the real nixos-rebuild on PATH, for root and for sudo.
  environment.systemPackages = [ (lib.hiPrio wrapper) ];
}
