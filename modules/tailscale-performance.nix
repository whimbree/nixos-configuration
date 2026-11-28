{ config, lib, pkgs, utils, ... }:
# Network tuning for hosts that move a lot of data over Tailscale.
#
# Tailscale runs WireGuard in userspace (tailscaled), so how fast it goes
# depends on the CPU and on the NIC handing it packets in large batches.
# Measured 2026-11-28: house -> wheatley over Tailscale carried 179 Mbit/s
# with one TCP stream, although the path takes ~580 Mbit/s of UDP. wheatley's
# single core decrypts too slowly during bursts, its tailscaled socket
# dropped packets, and TCP (CUBIC) took each drop as congestion and halved.
#
# - BBR paces by measured bandwidth and RTT, not by loss, so occasional
#   drops cost little. It needs the fq qdisc for pacing.
# - UDP GRO forwarding lets the kernel batch UDP packets that are forwarded
#   (exit-node and subnet-router traffic) the way it batches TCP; Tailscale
#   recommends it on the uplink with rx-gro-list off.
#   https://tailscale.com/kb/1320/performance-best-practices
let
  cfg = config.homelab.tailscalePerformance;
in {
  options.homelab.tailscalePerformance = {
    enable = lib.mkEnableOption "TCP and NIC tuning for Tailscale throughput";
    uplink = lib.mkOption {
      type = lib.types.str;
      example = "enp1s0";
      description = "The interface carrying the default route, where Tailscale's UDP arrives.";
    };
  };

  config = lib.mkIf cfg.enable {
    boot.kernelModules = [ "tcp_bbr" ];
    boot.kernel.sysctl = {
      "net.ipv4.tcp_congestion_control" = "bbr";
      "net.core.default_qdisc" = "fq";
    };

    # The setting is lost when the link resets, so bind it to the device.
    systemd.services.tailscale-udp-gro = let
      device = "sys-subsystem-net-devices-${utils.escapeSystemdPath cfg.uplink}.device";
    in {
      description = "Enable UDP GRO forwarding on ${cfg.uplink} for Tailscale";
      wantedBy = [ device "multi-user.target" ];
      bindsTo = [ device ];
      after = [ device ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        ExecStart = "${pkgs.ethtool}/bin/ethtool -K ${cfg.uplink} rx-udp-gro-forwarding on rx-gro-list off";
      };
    };
  };
}
