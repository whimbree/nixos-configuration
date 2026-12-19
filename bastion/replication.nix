# Copies kept on ocean: this box's SSD, so a dead SSD can be rebuilt from here,
# wheatley, which keeps no copy of its own, and megakill's SSD.
#
# Only snapshots taken by sanoid are sent; nothing on a target is ever rolled
# back or deleted by syncoid, and sanoid prunes the copies under the "replica"
# policy.
#
# The parents must exist first, with mountpoint=none and readonly=on so every
# received dataset inherits both:
#   zfs create -o mountpoint=none -o readonly=on ocean/backup/<host>
#   zfs create -p ocean/backup/<host>/rpool/safe
#
# To get a file back, mount a snapshot of the copy. Mounting the copy itself
# with mount(8) is writable despite readonly=on, and breaks later receives.
{ config, lib, pkgs, ... }:
let
  ssd = {
    source = "rpool/safe";
    target = "ocean/backup/bastion/rpool/safe";
    # Not copied; see snapshots.nix for why.
    skipped = [ "rpool/safe/microvm-runtime" "rpool/safe/observability-clickhouse" ];
  };

  wheatley = {
    # By Tailscale IPv4 address: wheatley only accepts the key from bastion's
    # IPv4 address, and the name also resolves to IPv6.
    source = "syncoid-send@100.64.0.3:rpool/safe";
    target = "ocean/backup/wheatley/rpool/safe";
    datasets = [ "home" "persist" "services" ];
  };

  # megakill's SSD. megakill keeps a copy on its own lake pool; this one
  # survives losing megakill altogether. Pulled from megakill itself (its
  # key, megakill/replication.nix, can only list and send), not from lake.
  # Raw sends: the copy stays encrypted with megakill's key, which bastion
  # never has, so bastion can't read megakill's home or persist (SSH and sops
  # keys among them). A restore needs megakill's key, kept offline.
  megakill = {
    address = "100.64.0.10";
    source = "syncoid-send@100.64.0.10:rpool/safe";
    target = "ocean/backup/megakill/rpool/safe";
    datasets = [ "home" "persist" "services" ];
  };

  # Kept in /persist so it survives the root rollback. Created once by hand:
  #   sudo -u syncoid ssh-keygen -t ed25519 -N "" -C syncoid@bastion \
  #     -f /persist/var/lib/syncoid/wheatley_ed25519
  # and its .pub goes in wheatley/backup.nix and megakill/replication.nix.
  home = "/persist/var/lib/syncoid";

  commonArgs = [
    "--skip-parent"
    "--no-sync-snap"
    "--no-rollback"
    # A saved partial receive whose snapshot is gone can only be cleared with
    # destroy permission, and would block every dataset after it.
    "--no-resume"
    "--include-snaps=^autosnap_"
  ];
in {
  services.syncoid = {
    enable = true;
    # Clear of sanoid's run at :00, which takes about a minute.
    interval = "*-*-* *:15:00";

    # Sending only. No snapshot or destroy: we never create sync snapshots.
    localSourceAllow = [ "hold" "send" ];
    localTargetAllow = [ "create" "mount" "receive" ];

    # One job per tree. The module revokes its permission on the target's
    # parent when a job ends, so parallel first runs would cut each other off.
    commands."ssd-to-ocean" = {
      inherit (ssd) source target;
      recursive = true;
      sendOptions = "L c"; # keep block sizes and compression as stored
      recvOptions = "u"; # don't mount
      extraArgs = commonArgs
        ++ map (dataset: "--exclude-datasets=^${dataset}(/|$)") ssd.skipped;
      service.unitConfig.OnFailure = [ "ntfy-unit-result@%n.service" ];
      # zfs allow/unallow can wait minutes for a busy pool (megakill/replication.nix).
      service.serviceConfig.TimeoutStopSec = "15min";
    };

    # Pulled: wheatley's key (wheatley/backup.nix) can only list and send.
    commands."wheatley-to-ocean" = {
      inherit (wheatley) source target;
      recursive = true;
      sshKey = "${home}/wheatley_ed25519";
      sendOptions = "L c";
      recvOptions = "u";
      # Its filter allows no compressor or buffer in the remote command.
      extraArgs = commonArgs ++ [ "--compress=none" ];
      service.unitConfig.OnFailure = [ "ntfy-unit-result@%n.service" ];
      # zfs allow/unallow can wait minutes for a busy pool (megakill/replication.nix).
      service.serviceConfig.TimeoutStopSec = "15min";
    };

    # Pulled the same way, with the same key (megakill/replication.nix).
    commands."megakill-to-ocean" = {
      inherit (megakill) source target;
      recursive = true;
      sshKey = "${home}/wheatley_ed25519";
      sendOptions = "w";
      recvOptions = "u";
      extraArgs = commonArgs ++ [ "--compress=none" ];
      service.unitConfig.OnFailure = [ "ntfy-unit-result@%n.service" ];
      service.serviceConfig = {
        TimeoutStopSec = "15min";
        # megakill is a workstation: while it's off, skip the run quietly
        # (gatus reports it down; copy-freshness reports a stale copy).
        # "+": outside the module's sandbox (its chroot, RootDirectory=), which the
        # check couldn't start in ("Failed at step CHDIR"), so the job never ran.
        ExecCondition = "+${pkgs.coreutils}/bin/timeout 10 ${pkgs.bash}/bin/bash -c '</dev/tcp/${megakill.address}/22'";
      };
    };
  };
  # Not at the same time as the SSD copy.
  systemd.timers.syncoid-wheatley-to-ocean.timerConfig.OnCalendar =
    lib.mkForce "*-*-* *:30:00";
  # After megakill's sanoid at :00, apart from the other two.
  systemd.timers.syncoid-megakill-to-ocean.timerConfig.OnCalendar =
    lib.mkForce "*-*-* *:45:00";

  users.users.syncoid.home = lib.mkForce home;
  systemd.tmpfiles.rules = [ "d ${home} 0700 syncoid syncoid -" ];

  # megakill pulls second copies of these to its lake pool
  # (megakill/replication.nix), with a key that can only list and send them.
  # Keep in step with the datasets listed there.
  homelab.syncoidSend = {
    enable = true;
    datasets = [
      ssd.source
      "ocean/services"
      "ocean/nas"
      "ocean/files"
      "ocean/public"
      "ocean/backup/duplicati"
    ];
    # Private half: megakill:/persist/var/lib/syncoid/bastion_ed25519.
    clients.megakill = {
      key = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIFtRtdjFIaLRRTQRlWFDpEvvdgbVh+xLjJnHELVcGMM5 syncoid@megakill";
      address = "100.64.0.10";
    };
  };

  programs.ssh.knownHosts.wheatley = {
    hostNames = [ "wheatley" "wheatley.whimsy.ts" "100.64.0.3" ];
    publicKey =
      "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAILcBpXcDj/UqVxef17/RKMDyuRygiLQmvtxzqHTWY1Uo";
  };
  programs.ssh.knownHosts.megakill = {
    hostNames = [ "megakill" "megakill.whimsy.ts" megakill.address ];
    publicKey =
      "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIFDXt0ZtDZKy4R9hLbiVIqyMVxnFMDtL7iJQu5PMqK3O";
  };

  services.sanoid.datasets = lib.genAttrs [ ssd.target wheatley.target megakill.target ] (_: {
    useTemplate = [ "replica" ];
    recursive = true;
    processChildrenOnly = true;
  });

  # sanoid and syncoid can both exit 0 without a new snapshot or copy, so check
  # the copies themselves. Every dataset under the SSD's tree needs a recent
  # copy, which also catches a new dataset nobody snapshots.
  systemd.services.copy-freshness = {
    description = "Check that the copies on ocean are recent";
    startAt = "*-*-* 09:45:00";
    path = [ config.boot.zfs.package pkgs.gawk ];
    unitConfig.OnFailure = [ "ntfy-unit-result@%n.service" ];
    serviceConfig = {
      Type = "oneshot";
      DynamicUser = true;
      # /ocean/services/nextcloud (the dumps) is fileshare's, mode 0770.
      SupplementaryGroups = [ "fileshare" ];
    };
    script = ''
      set -euo pipefail
      max_age=$((3 * 3600))
      now=$(date +%s)
      stale=0
      checked=0

      check() {
        local copy=$1 snapshots newest
        checked=$((checked + 1))
        if ! snapshots=$(zfs list -Hp -t snapshot -d 1 -o creation,name "$copy"); then
          echo "MISSING: $copy"
          stale=1
          return
        fi
        newest=$(awk '$2 ~ /@autosnap_/ && $1 > t { t = $1 } END { print t + 0 }' <<< "$snapshots")
        if [ "$newest" -eq 0 ]; then
          echo "NO SNAPSHOTS: $copy"
          stale=1
        elif [ $((now - newest)) -gt "$max_age" ]; then
          echo "STALE: $copy, newest is $(((now - newest) / 60)) minutes old"
          stale=1
        fi
      }

      ssd=$(zfs list -H -t filesystem,volume -o name -r ${ssd.source})
      [ -n "$ssd" ] || { echo "no datasets found under ${ssd.source}"; exit 1; }
      for dataset in $ssd; do
        case "$dataset" in
          ${ssd.source} | ${
            lib.concatMapStringsSep " | " (d: "${d} | ${d}/*") ssd.skipped
          }) continue ;;
        esac
        check "${ssd.target}''${dataset#${ssd.source}}"
      done

      for dataset in ${lib.concatStringsSep " " wheatley.datasets}; do
        check "${wheatley.target}/$dataset"
      done

      # megakill may be off for a while; a day's grace.
      max_age=$((26 * 3600))
      for dataset in ${lib.concatStringsSep " " megakill.datasets}; do
        check "${megakill.target}/$dataset"
      done

      # Nextcloud's nightly database dump (bastion/hosts/t3/nextcloud.nix),
      # which the snapshots above carry.
      newest=$(find /ocean/services/nextcloud/db-dumps -maxdepth 1 -name 'nextcloud-*.sql.zst' \
        -printf '%T@\n' 2>/dev/null | sort -n | tail -n 1 | cut -d. -f1)
      if [ -z "$newest" ]; then
        echo "NO DUMP: /ocean/services/nextcloud/db-dumps"
        stale=1
      elif [ $((now - newest)) -gt $((26 * 3600)) ]; then
        echo "STALE: Nextcloud database dump, newest is $(((now - newest) / 3600)) hours old"
        stale=1
      fi

      [ "$stale" -eq 0 ] || exit 1
      echo "all $checked copies are recent, and the Nextcloud dump"
    '';
  };
}
