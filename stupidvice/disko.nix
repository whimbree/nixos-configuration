# stupidvice's disk, created by nixos-anywhere (docs/stupidvice.md) through
# disko. The same layout as the other hosts: rpool/local is rebuilt or wiped
# (root rolls back to @blank at every boot), rpool/safe keeps what matters
# and is snapshotted and copied to bastion.
#
# No encryption: this box exists to raise alarms when others are down, so it
# must come back from a reboot without anyone typing a passphrase. Nothing on
# it is worth more than its secrets, which sops keeps encrypted at rest
# except for the host key that decrypts them.
{ ... }:
let
  # Check with lsblk in the provider's rescue system or the kexec installer;
  # most KVM VPSes show the disk as /dev/vda, some as /dev/sda.
  disk = "/dev/vda";

  fs = mountpoint: {
    type = "zfs_fs";
    inherit mountpoint;
    options.mountpoint = "legacy";
  };
in {
  disko.devices = {
    disk.main = {
      type = "disk";
      device = disk;
      content = {
        type = "gpt";
        partitions = {
          # Both firmware kinds: GRUB goes into this partition on BIOS VPSes
          # and onto the ESP on UEFI ones (boot.nix).
          bios = {
            size = "1M";
            type = "EF02";
          };
          esp = {
            size = "512M";
            type = "EF00";
            content = {
              type = "filesystem";
              format = "vfat";
              mountpoint = "/boot";
              mountOptions = [ "umask=0077" ];
            };
          };
          # 1 GB of RAM: swap behind zswap (memory.nix), keyed afresh at
          # every boot, so nothing swapped survives a power-off.
          swap = {
            size = "2G";
            content = {
              type = "swap";
              randomEncryption = true;
            };
          };
          zfs = {
            size = "100%";
            content = {
              type = "zfs";
              pool = "rpool";
            };
          };
        };
      };
    };

    zpool.rpool = {
      type = "zpool";
      options = {
        ashift = "12";
        autotrim = "on";
      };
      rootFsOptions = {
        compression = "zstd";
        acltype = "posixacl";
        xattr = "sa";
        atime = "off";
        mountpoint = "none";
        canmount = "off";
      };
      datasets = {
        "local" = { type = "zfs_fs"; options.mountpoint = "none"; };
        "local/root" = (fs "/") // {
          # The empty root every boot rolls back to (boot.nix).
          postCreateHook = ''
            zfs list -H -t snapshot -o name rpool/local/root@blank \
              || zfs snapshot rpool/local/root@blank
          '';
        };
        "local/nix" = fs "/nix";
        "local/log" = fs "/var/log";

        "safe" = { type = "zfs_fs"; options.mountpoint = "none"; };
        "safe/home" = fs "/home";
        "safe/persist" = fs "/persist";
        "safe/services" = fs "/services";

        # Room to delete things in when the pool fills up:
        #   zfs set refreservation=none rpool/reserved
        "reserved" = {
          type = "zfs_fs";
          options = {
            mountpoint = "none";
            refreservation = "1G";
          };
        };
      };
    };
  };

  # Bind mounts out of these (persist.nix) and the secrets' key must be there
  # before stage 2.
  fileSystems = {
    "/persist".neededForBoot = true;
    "/services".neededForBoot = true;
    "/home".neededForBoot = true;
    "/var/log".neededForBoot = true;
  };
}
