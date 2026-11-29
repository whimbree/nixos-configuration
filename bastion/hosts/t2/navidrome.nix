{ lib, vmName, mkVMNetworking, ... }:
let
  vmLib = import ../../lib/vm-lib.nix { inherit lib; };
  vmConfig = vmLib.getAllVMs.${vmName};

  networking = mkVMNetworking {
    vmTier = vmConfig.tier;
    vmIndex = vmConfig.index;
  };
in {
  microvm = {
    # On Firecracker since 2026-11-29 (bastion/modules/microvm-defaults.nix).
    hypervisor = "firecracker";
    mem = 1024;
    vcpu = 2;

    # Its library on a disk image (scripts/vm-to-images), built from the old
    # directory, which stays next to it; the music over NFS, read-only
    # (nas.nix), below.
    shares = [ ];
    volumes = [{
      image = "/microvms/navidrome/navidrome.img";
      mountPoint = "/var/lib/navidrome";
      label = "navidrome-data";
      fsType = "ext4";
      size = 16384;
      autoCreate = false;
    }];
  };

  homelab.nfsMounts = {
    mounts."/media/music" = { export = "/export/media/music"; readOnly = true; };
    requiredBy = [ "navidrome" ];
  };

  networking.hostName = vmConfig.hostname;
  microvm.interfaces = networking.interfaces;
  systemd.network.networks."10-eth" = networking.networkConfig;

  services.navidrome = {
    enable = true;
    settings = {
      Address = "0.0.0.0";
      Port = 4533;
      MusicFolder = "/media/music";
      DataFolder = "/var/lib/navidrome";
      LogLevel = "info";
      ScanSchedule = "@every 15m";
      TranscodingCacheSize = "1GB";
      ImageCacheSize = "500MB";
    };
  };

  networking.firewall.allowedTCPPorts = [ 4533 ];
}
