# VM test of stupidvice's disk and boot (stupidvice/disko.nix, boot.nix,
# persist.nix): disko partitions an empty disk as nixos-anywhere would, the
# system is installed with GRUB as configured (BIOS and UEFI at once), then
# it boots from that disk, under BIOS or UEFI firmware. Checks the pool, the
# root rollback, what persists, swap and the ARC limit. Run with
#   nix build -L --impure --expr 'let f = builtins.getFlake "git+file:///etc/nixos"; in import /etc/nixos/tests/stupidvice-boot.nix { inherit (f.inputs) nixpkgs disko; efi = false; }'
# and efi = true.
{ nixpkgs, disko, efi }:
let
  pkgs = nixpkgs.legacyPackages.x86_64-linux;
  lib = pkgs.lib;
in
disko.lib.testLib.makeDiskoTest {
  inherit pkgs efi;
  name = "stupidvice-${if efi then "uefi" else "bios"}";
  disko-config = ../stupidvice/disko.nix;

  # The installer VM (standing in for nixos-anywhere's kexec image) needs ZFS.
  extraInstallerConfig = {
    networking.hostId = "f217b9d6";
    boot.supportedFilesystems = [ "zfs" ];
  };

  extraSystemConfig = {
    imports = [ ../stupidvice/boot.nix ../stupidvice/persist.nix ];
    # The real GRUB settings (boot.nix), whatever the firmware: the
    # test helper sets its own per firmware.
    boot.loader.grub.efiSupport = lib.mkForce true;
    boot.loader.grub.efiInstallAsRemovable = lib.mkForce true;
    boot.loader.systemd-boot.enable = lib.mkForce false;
  };

  # What nixos-anywhere's --extra-files puts in place, after the last format
  # (scripts/stupidvice-prepare).
  postDisko = ''
    machine.succeed(
        "mkdir -p /mnt/persist/etc/ssh /mnt/persist/var/lib/nixos /mnt/persist/var/lib/tailscale"
        + " /mnt/persist/var/lib/acme /mnt/persist/var/lib/systemd/timers /mnt/persist/var/db/sudo"
        + " /mnt/persist/root /mnt/services/ntfy /mnt/services/gatus",
        "echo 0123456789abcdef0123456789abcdef > /mnt/persist/etc/machine-id",
    )
  '';

  extraTestScript = ''
    machine.succeed("findmnt -n -o SOURCE / | grep -qx rpool/local/root")
    for mp, ds in [("/nix", "rpool/local/nix"), ("/persist", "rpool/safe/persist"),
                   ("/services", "rpool/safe/services"), ("/home", "rpool/safe/home"),
                   ("/var/log", "rpool/local/log")]:
        if mp == "/nix":
            continue  # the test bind-mounts the host's store over it
        machine.succeed(f"findmnt -n -o SOURCE {mp} | grep -qx {ds}")
    machine.succeed("zfs list -H -t snapshot -o name | grep -qx rpool/local/root@blank")
    machine.succeed("zfs get -H -o value refreservation rpool/reserved | grep -qx 1G")
    machine.succeed("test $(cat /sys/module/zfs/parameters/zfs_arc_max) -eq 134217728")
    machine.succeed("swapon --show=NAME --noheadings | grep -q .")
    machine.succeed("findmnt /var/lib/nixos && findmnt /etc/ssh && findmnt /var/lib/ntfy-sh")
    machine.succeed("test \"$(cat /etc/machine-id)\" = 0123456789abcdef0123456789abcdef")
    ${lib.optionalString efi ''machine.succeed("test -e /boot/EFI/BOOT/BOOTX64.EFI")''}

    # The root is wiped at boot; /persist and /services are kept.
    machine.succeed("touch /root-was-here /persist/kept /services/kept /etc/ssh/kept")
    machine.shutdown()
    machine.start()
    machine.wait_for_unit("multi-user.target")
    machine.fail("test -e /root-was-here")
    machine.succeed("test -e /persist/kept && test -e /services/kept && test -e /etc/ssh/kept")
  '';
}
