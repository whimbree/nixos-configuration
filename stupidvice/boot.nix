{ config, lib, pkgs, modulesPath, ... }: {
  imports = [ (modulesPath + "/profiles/qemu-guest.nix") ];

  # Whatever the provider's KVM presents.
  boot.initrd.availableKernelModules = [
    "ata_piix" "uhci_hcd" "ahci" "sd_mod" "sr_mod" "nvme"
    "virtio_pci" "virtio_scsi" "virtio_blk" "virtio_net"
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
  ];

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
