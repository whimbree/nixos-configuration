{ ... }:
# bastion's guarantees for the shared modules/protect-essentials.nix, larger
# than the default: it has a hardware watchdog to feed and 64 GiB to protect
# them from. On 2026-11-30 a stress test (24 GB at once, all cores, disk
# writes) froze it within seconds: PID 1's and journald's idle pages were
# swapped out, getting them back meant reading from a disk saturated with
# writes, and the watchdog (crash-recovery.nix) reset the machine after 60s.
# With these, the same test ran its 5 minutes and bastion stayed up. I/O
# priorities can't do this here: the NVMe has no I/O scheduler, and ZFS writes
# from its own threads, outside any cgroup.
#
# Measured that day: PID 1 29M, journald 13M, sshd 5M, networkd 4M, logind 1M,
# D-Bus 5M, tailscaled 42M.
{
  homelab.protectEssentials = {
    init = "128M";
    services = {
      systemd-journald = "64M";
      sshd = "32M";
      systemd-networkd = "32M";
      systemd-logind = "16M";
      dbus-broker = "32M"; # D-Bus; logind, and so every SSH login, needs it
      tailscaled = "128M"; # remote access, and the relay's control plane
      stall-canary = "8M"; # so the measurement isn't swapped out either
    };
  };
}
