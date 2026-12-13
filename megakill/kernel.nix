{ config, lib, pkgs, ... }:

# The newest mainline kernel that ZFS supports (not LTS).
#
# The kernel is picked by rule, not by version: of nixpkgs' linux_X_Y package sets, the newest whose ZFS module
# is not marked broken. nixpkgs marks the ZFS module broken on a kernel newer than ZFS's META "Linux-Maximum",
# so this follows ZFS releases on its own and never picks a kernel ZFS can't build for.
#
# reims-vgpu (macOS VM graphics) needs Linux >= 7.2; if ZFS ever lags so far that the rule would pick an older
# kernel (e.g. fall back to LTS), the assertion fails the build instead.
let
  zfs = pkgs.zfs_2_4;

  compatible = lib.filterAttrs (name: kp:
    builtins.match "linux_[0-9]+_[0-9]+" name != null
    && (builtins.tryEval kp).success
    && !kp.${zfs.kernelModuleAttribute}.meta.broken
  ) pkgs.linuxKernel.packages;

  newest = lib.last (lib.sort (a: b: lib.versionOlder a.kernel.version b.kernel.version)
    (builtins.attrValues compatible));
in {
  boot.kernelPackages = newest;
  boot.zfs.package = zfs;

  assertions = [{
    assertion = lib.versionAtLeast newest.kernel.version "7.2";
    message = "megakill: newest ZFS-compatible kernel is ${newest.kernel.version}; reims-vgpu needs >= 7.2";
  }];
}
