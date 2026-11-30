{ lib, pkgs, ... }:
# What must keep running for bastion to be reachable and for its watchdog to
# be fed is never reclaimed or swapped out. On 2026-11-30 a stress test (24 GB
# at once, all cores, disk writes) froze it within seconds: the kernel swapped
# out PID 1's and journald's idle pages, getting them back meant reading from
# a disk saturated with writes, nothing could run, and the hardware watchdog
# (crash-recovery.nix) reset the machine after 60s. I/O priorities can't help
# here: the NVMe has no I/O scheduler and ZFS issues its writes from its own
# threads, outside any cgroup. Guaranteed memory (memory.min) can: whatever is
# within it stays in RAM, so these never wait on the disk to run.
#
# Each guarantee is a few times what the unit uses (measured 2026-11-30:
# PID 1 29M, journald 13M, sshd 5M, networkd 4M, logind 1M, D-Bus 5M,
# tailscaled 42M). A child's guarantee only holds within its parent's, so
# system.slice gets the sum.
let
  guarantees = {
    systemd-journald = "64M";
    sshd = "32M";
    systemd-networkd = "32M";
    systemd-logind = "16M";
    dbus-broker = "32M"; # D-Bus; logind, and so every SSH login, needs it
    tailscaled = "128M"; # remote access, and the relay's control plane
    stall-canary = "8M"; # so the measurement isn't swapped out either
  };
in {
  systemd.services = lib.mapAttrs (_: min: { serviceConfig.MemoryMin = min; }) guarantees;
  systemd.slices.system.sliceConfig.MemoryMin = "384M";

  # PID 1 itself: init.scope can't be declared like a service, but takes a
  # drop-in, which NixOS picks up from a package.
  systemd.packages = [
    (pkgs.writeTextDir "etc/systemd/system/init.scope.d/50-memory-min.conf" ''
      [Scope]
      MemoryMin=128M
    '')
  ];
}
