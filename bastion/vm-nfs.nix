# Large data the MicroVMs use, served to them over NFS instead of virtiofs
# shares (the server itself, and the media exports, are in nas.nix). Without
# virtiofs a VM's memory is unshared and it runs on Firecracker, which gives
# the memory its guest frees back to the host (bastion/memory.nix). Each VM's
# own small state went onto disk images instead (scripts/vm-to-images).
#
# Each export goes to its one VM only, read-write, with root not squashed:
# the services run as root inside containers, and the files keep the IDs
# they had under virtiofs. sync: bastion has crashed before, and these hold
# photos, files and backups.
{ lib, ... }:
let
  vmLib = import ./lib/vm-lib.nix { inherit lib; };
  ip = name: (vmLib.getVM name).ip;

  exports = [
    { path = "/ocean/backup/duplicati"; vm = "webdav"; fsid = 40; }
    { path = "/ocean/files/sftpgo"; vm = "sftpgo"; fsid = 41; }
    { path = "/ocean/services/immich"; vm = "immich"; fsid = 42; }
    { path = "/ocean/services/nextcloud"; vm = "nextcloud"; fsid = 43; }
    { path = "/ocean/backup/observability"; vm = "observability"; fsid = 44; }
    { path = "/ocean/downloads/metube"; vm = "airvpn-switzerland"; fsid = 45; }
    { path = "/ocean/downloads/slskd"; vm = "airvpn-switzerland"; fsid = 46; }
  ];
  # Read by both, written by neither: fluxer's config (livekit.yaml, ...).
  readOnly = [
    { path = "/services/fluxer/config"; vms = [ "fluxer" "webrtc" ]; fsid = 47; }
  ];
in {
  services.nfs.server.exports = lib.mkAfter (lib.concatMapStrings (e: ''
    ${e.path} ${ip e.vm}/32(rw,insecure,no_subtree_check,sync,no_root_squash,fsid=${toString e.fsid})
  '') exports + lib.concatMapStrings (e: ''
    ${e.path} ${lib.concatMapStringsSep " " (vm: "${ip vm}/32(ro,insecure,no_subtree_check,root_squash,fsid=${toString e.fsid})") e.vms}
  '') readOnly);

  # NFS client VMs stop before the NFS server (After= reverses on shutdown):
  # 2026-12-04 the host shutdown stopped both at once, the guests' NFS mounts
  # vanished, their services hung on them, and the VMs were killed after
  # 150 s. Drop-ins on the template, not instance units that would replace it.
  systemd.services = lib.mapAttrs' (name: _: lib.nameValuePair "microvm@${name}" {
    overrideStrategy = "asDropin";
    after = [ "nfs-server.service" ];
    wants = [ "nfs-server.service" ];
  }) (lib.filterAttrs (_: vm: vm.nfsClient) vmLib.getAllVMs);
}
