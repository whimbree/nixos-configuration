# NFS mounts from bastion inside a MicroVM: data too large or too shared for
# a disk image (bastion/vm-nfs.nix, nas.nix). Every container in the VM, and
# any unit listed in requiredBy, waits for all of them and stops with them,
# so nothing ever writes into the empty directory under a missing mount.
{ config, lib, ... }:
let
  cfg = config.homelab.nfsMounts;
  vmLib = import ../lib/vm-lib.nix { inherit lib; };
  paths = lib.attrNames cfg.mounts;
in {
  options.homelab.nfsMounts = {
    mounts = lib.mkOption {
      type = lib.types.attrsOf (lib.types.submodule {
        options = {
          export = lib.mkOption {
            type = lib.types.str;
            description = "Path exported by bastion.";
          };
          readOnly = lib.mkOption {
            type = lib.types.bool;
            default = false;
          };
        };
      });
      default = { };
      description = "Mount point in the VM to the bastion export it mounts.";
    };
    requiredBy = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      description = "Units besides the containers that need the mounts.";
    };
  };

  config = lib.mkIf (cfg.mounts != { }) {
    fileSystems = lib.mapAttrs (_: m: vmLib.nfsMount m.export { inherit (m) readOnly; }) cfg.mounts;

    systemd.services = lib.genAttrs
      (map (n: "podman-${n}") (lib.attrNames config.virtualisation.oci-containers.containers)
        ++ cfg.requiredBy)
      (_: { unitConfig.RequiresMountsFor = paths; });
  };
}
