{ config, lib, pkgs, modulesPath, ... }: {
  imports = [ (modulesPath + "/profiles/qemu-guest.nix") ];

  # Whatever the provider's KVM presents.
  boot.initrd.availableKernelModules = [
    "ata_piix" "uhci_hcd" "ahci" "sd_mod" "sr_mod" "nvme"
    "virtio_pci" "virtio_scsi" "virtio_blk" "virtio_net"
    "aesni_intel" "cryptd" # LUKS
  ];
  nixpkgs.hostPlatform = "x86_64-linux";

  # BIOS and UEFI alike: disko's EF02 partition gives GRUB its device, and
  # the removable-media path on the ESP needs no NVRAM entry (often lost on
  # VPSes).
  boot.loader.grub = {
    enable = true;
    efiSupport = true;
    efiInstallAsRemovable = true;
    zfsSupport = true;
  };

  boot.supportedFilesystems = [ "zfs" ];
  networking.hostId = "f217b9d6";
  # Virtual disks often have no serial, so no /dev/disk/by-id entry.
  boot.zfs.devNodes = lib.mkDefault "/dev/disk/by-partuuid";

  boot.kernelParams = [
    # 1 GB of RAM: keep ZFS's cache small. Nothing here reads much.
    "zfs.zfs_arc_max=134217728" # 128 MiB
    "zfs.zfs_arc_min=33554432" # 32 MiB
    # The initrd's network, for unlocking over SSH (below).
    "ip=dhcp"
  ];

  # Unlocking, as on wheatley (wheatley/boot.nix, zfs.nix): the passphrase
  # opens cryptkey (disko.nix), whose key opens rpool; then
  # cryptkey is closed again. At boot, over SSH:
  #   ssh atlas-unlock        (megakill's ssh config; root@atlas.whimsical.cloud)
  # which goes straight to the passphrase prompt (modules/initrd-ssh-lockdown.nix),
  # or in BuyVM's VNC console.
  boot.initrd.systemd.storePaths = [ pkgs.cryptsetup ];

  # rpool's key comes from /dev/mapper/cryptkey; NixOS doesn't know that.
  boot.initrd.systemd.services.zfs-import-rpool = {
    after = [ "systemd-cryptsetup@cryptkey.service" ];
    requires = [ "systemd-cryptsetup@cryptkey.service" ];
  };

  # Close cryptkey once rpool has read its key. "-": a missing or
  # closed device can't fail the boot.
  boot.initrd.systemd.services.close-cryptkey = {
    description = "Close cryptkey LUKS device";
    wantedBy = [ "cryptsetup.target" ];
    after = [ "zfs-import-rpool.service" ];
    requires = [ "zfs-import-rpool.service" ];
    before = [ "sysroot.mount" ];
    unitConfig.DefaultDependencies = "no";
    serviceConfig = {
      Type = "oneshot";
      ExecStart = "-${pkgs.cryptsetup}/bin/cryptsetup close /dev/mapper/cryptkey";
    };
  };

  # The network in the initrd, for unlocking over SSH. Port 22 on the public
  # address: the system's own SSH is tailnet-only, so nothing else uses it.
  boot.initrd.network = {
    enable = true;
    ssh = {
      enable = true;
      port = 22;
      authorizedKeys = config.users.users.bree.openssh.authorizedKeys.keys;
      # Its own key, not the system's: initrd secrets sit unencrypted on
      # /boot, and the system's host key is atlas's sops identity.
      # Made by scripts/atlas-prepare.
      hostKeys = [ "/persist/etc/secrets/initrd/ssh_host_ed25519_key" ];
    };
  };

  # Roll the root back to the empty snapshot on every boot; what should
  # survive lives on rpool/safe (persist.nix).
  boot.initrd.systemd.services.rollback = {
    description = "Roll back the ZFS root to its blank snapshot";
    wantedBy = [ "initrd.target" ];
    after = [ "zfs-import-rpool.service" ];
    before = [ "sysroot.mount" ];
    path = [ config.boot.zfs.package ];
    unitConfig.DefaultDependencies = "no";
    serviceConfig.Type = "oneshot";
    script = "zfs rollback -r rpool/local/root@blank";
  };

  services.zfs.autoScrub = {
    enable = true;
    pools = [ "rpool" ];
    interval = "Mon, 03:00";
  };
  services.zfs.trim.enable = true;

  # No one is there to answer an emergency shell; boot as far as possible.
  systemd.enableEmergencyMode = false;
}
