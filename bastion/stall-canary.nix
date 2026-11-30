{ pkgs, ... }:
# A canary for stalls: how long can bastion stop scheduling an ordinary
# process? The hardware watchdog (crash-recovery.nix) resets the machine when
# PID 1 misses it for 60s; before shortening that, we want the real worst
# case, measured over weeks of normal life (nightly backups, the weekly VM
# update, rebuilds).
#
# It wakes every second at the same priority as PID 1 and, with bash
# builtins only (no process started per wakeup, so it measures rather than
# adds load), logs every wakeup more than 0.5s late, and each hour the worst
# gap and the highest memory and I/O pressure. Read with:
#   journalctl -u stall-canary -g 'LATE|hour'
let
  script = pkgs.writeShellScript "stall-canary" ''
    set -u
    exec 3<> <(:)                       # a pipe nobody writes: read -t sleeps on it

    # Results go into variables, never $(...), which would fork a subshell.
    cs() { local a b; read -r a b < /proc/uptime; a=''${a/./}; T=$((10#$a)); }  # centiseconds, monotonic
    full10() {                          # "full avg10" of a pressure file, in hundredths of a percent
      local line; { read -r _; read -r line; } < "$1"
      line=''${line#*avg10=}; line=''${line%% *}; P=$((10#''${line/./}))
    }

    cs; prev=$T; hour_start=$prev; worst=0; mem_peak=0; io_peak=0
    while :; do
      read -r -t 1 -u 3 _ || true
      cs; now=$T; gap=$((now - prev)); prev=$now
      (( gap > worst )) && worst=$gap
      (( gap > 150 )) && echo "LATE: woke after $((gap / 100)).$(printf %02d $((gap % 100)))s (expected 1s)"
      full10 /proc/pressure/memory; (( P > mem_peak )) && mem_peak=$P
      full10 /proc/pressure/io; (( P > io_peak )) && io_peak=$P
      if (( now - hour_start >= 360000 )); then
        echo "hour: worst gap $((worst / 100)).$(printf %02d $((worst % 100)))s, peak full pressure (avg10) memory $((mem_peak / 100)).$(printf %02d $((mem_peak % 100)))% io $((io_peak / 100)).$(printf %02d $((io_peak % 100)))%"
        hour_start=$now; worst=0; mem_peak=0; io_peak=0
      fi
    done
  '';
in {
  systemd.services.stall-canary = {
    description = "Log any second in which bastion stopped scheduling a normal process";
    wantedBy = [ "multi-user.target" ];
    serviceConfig = {
      ExecStart = script;
      Restart = "always";
      DynamicUser = true;
      ProtectSystem = "strict";
      ProtectHome = true;
      PrivateTmp = true;
      NoNewPrivileges = true;
      MemoryMax = "32M";
    };
  };
}
