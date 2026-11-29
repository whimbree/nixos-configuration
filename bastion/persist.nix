{ config, pkgs, lib, ... }: {
  # Persist these paths across boots
  fileSystems."/etc/nixos" = {
    device = "/home/bree/nixos-configuration";
    fsType = "none";
    options = [ "bind" ];
  };
  fileSystems."/var/lib/samba" = {
    device = "/persist/var/lib/samba";
    fsType = "none";
    options = [ "bind" ];
  };
  fileSystems."/var/lib/tailscale" = {
    device = "/persist/var/lib/tailscale";
    fsType = "none";
    options = [ "bind" ];
  };
  fileSystems."/var/db/sudo" = {
    device = "/persist/var/db/sudo";
    fsType = "none";
    options = [ "bind" ];
  };
  fileSystems."/var/lib/clamav" = {
    device = "/persist/var/lib/clamav";
    fsType = "none";
    options = [ "bind" ];
  };
  fileSystems."/root" = {
    device = "/persist/root";
    fsType = "none";
    options = [ "bind" ];
  };
  # The user and group ID allocations (uid-map, gid-map). Without them every
  # boot hands system users their IDs afresh, alphabetically, so a user added
  # since the last boot shifts the ones after it: on 2026-11-29 clamav-scan
  # took microvm's old ID and no VM could open its own images. In the initrd,
  # because users are set up before ordinary mounts. Seeded once with:
  #   sudo mkdir -p /persist/var/lib/nixos && sudo cp -a /var/lib/nixos/. /persist/var/lib/nixos/
  fileSystems."/var/lib/nixos" = {
    device = "/persist/var/lib/nixos";
    fsType = "none";
    options = [ "bind" ];
    neededForBoot = true;
  };
  # Fixed IDs for every system user and group that got an automatic one, set
  # to exactly what they had before the reboot of 2026-11-29 (rebuilt from
  # the previous boot's journal, which records each process's IDs, and the
  # order NixOS hands them out), so files on disk match again and no ID ever
  # depends on what else exists. clamav-scan, the user whose arrival shifted
  # the rest, gets a number outside the automatic range. A new system user
  # with files worth keeping belongs here too.
  users.users = {
    avahi.uid = 999;
    microvm.uid = 998;
    node-exporter.uid = 997;
    nscd.uid = 996;
    sshd.uid = 995;
    systemd-oom.uid = 994;
    syncoid.uid = 993;
    wheatley-deploy.uid = 992;
    syncoid-send.uid = 991;
    clamav-scan.uid = 980;
  };
  users.groups = {
    avahi.gid = 999;
    node-exporter.gid = 998;
    nscd.gid = 997;
    smartctl-exporter-access.gid = 996;
    sshd.gid = 995;
    systemd-coredump.gid = 994;
    systemd-oom.gid = 993;
    syncoid.gid = 992;
    wheatley-deploy.gid = 991;
    syncoid-send.gid = 990;
    clamav-scan.gid = 980;
  };

  # loginctl-linger -- this enables "lingering" for selected users
  # inspired by the discussion (and linked code) in https://github.com/NixOS/nixpkgs/issues/3702
  # this should just be a NixOS option really
  fileSystems."/var/lib/systemd/linger" = {
    device = "/persist/var/lib/systemd/linger";
    fsType = "none";
    options = [ "bind" ];
  };

  # machine-id is used by systemd for the journal
  # this allows to use journalctl to look at journals for previous boots
  environment.etc."machine-id".source = "/persist/etc/machine-id";

  # persist SSH host keys
  environment.etc."ssh/ssh_host_rsa_key".source =
    "/persist/etc/ssh/ssh_host_rsa_key";
  environment.etc."ssh/ssh_host_rsa_key.pub".source =
    "/persist/etc/ssh/ssh_host_rsa_key.pub";
  environment.etc."ssh/ssh_host_ed25519_key".source =
    "/persist/etc/ssh/ssh_host_ed25519_key";
  environment.etc."ssh/ssh_host_ed25519_key.pub".source =
    "/persist/etc/ssh/ssh_host_ed25519_key.pub";

  # kernel modules are exposed at /lib/modules
  fileSystems."/lib/modules" = {
    device = "/run/booted-system/kernel-modules/lib/modules";
    fsType = "none";
    options = [ "bind" ];
  };
}
