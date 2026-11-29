# atlas's disk, created by nixos-anywhere (docs/atlas.md) through disko.
# The same layout as the other hosts: rpool/local is rebuilt or wiped (root
# rolls back to @blank at every boot), rpool/safe keeps what matters and is
# snapshotted.
#
# Encrypted like wheatley (wheatley/boot.nix, zfs.nix):
#   cryptkey   a small LUKS partition, opened with the passphrase at boot
#              (over SSH in the initrd, boot.nix); it holds a random hex key
#   rpool      ZFS native encryption, keylocation file:///dev/mapper/cryptkey
#   swap       encrypted with a random key at every boot (below)
# so one passphrase unlocks everything, and nothing on the disk is readable
# without it. Unlike wheatley, the initrd's SSH host key is its own
# (boot.nix): the system's host key is atlas's sops identity and must not sit
# unencrypted on /boot.
#
# At install, nixos-anywhere puts the passphrase in /tmp/secret.key
# (--disk-encryption-keys, docs/atlas.md); the VM test does the same.
{ ... }:
let
  # Checked on the VPS with lsblk (BuyVM: /dev/vda).
  disk = "/dev/vda";
  passphrase = "/tmp/secret.key";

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
          cryptkey = {
            size = "20M";
            content = {
              type = "luks";
              name = "cryptkey";
              passwordFile = passphrase;
              # PBKDF2, not the default Argon2id: Argon2id takes up to half
              # the RAM, and the 1 GB box ran out of it while formatting from
              # the live ISO (and would at every unlock). Its memory hardness
              # guards weak passphrases; this one is six random words (~77
              # bits), out of brute-force reach either way.
              extraFormatArgs = [ "--pbkdf" "pbkdf2" ];
              # No filesystem: the opened device starts with the key, 64 hex
              # characters and a newline (ZFS reads a line).
              # Only if there isn't one yet: disko can run this again on an
              # existing device, and a new key would lock rpool out.
              postCreateHook = ''
                if ! head -n 1 /dev/mapper/cryptkey | grep -qxE '[0-9a-f]{64}'; then
                  key=$(head -c 32 /dev/urandom | od -An -v -tx1 | tr -d ' \n')
                  printf '%s\n' "$key" > /dev/mapper/cryptkey
                  unset key
                  sync
                fi
              '';
            };
          };
          # Swap with a fresh random key at every boot. wheatley keys its
          # swap from cryptkey instead, but here that made the initrd wait
          # forever for /dev/mapper/cryptkey to be announced (VM test);
          # swap never needs to outlive a boot anyway.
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
        encryption = "aes-256-gcm";
        keyformat = "hex";
        keylocation = "file:///dev/mapper/cryptkey";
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
