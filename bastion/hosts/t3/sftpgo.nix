{ lib, pkgs, vmName, mkVMNetworking, ... }:
let
  vmLib = import ../../lib/vm-lib.nix { inherit lib; };
  vmConfig = vmLib.getAllVMs.${vmName};

  # Generate networking from registry data
  networking = mkVMNetworking {
    vmTier = vmConfig.tier;
    vmIndex = vmConfig.index;
  };

  # Version pinning - change these to update
  sftpgoVersion = "latest@sha256:0696fa76dce518256ab2defbe64be3a2cc8ec3c64e419069ba35a877cc3f236a";

  # Set to true to enable auto-updates
  enableAutoUpdate = false;
in {
  microvm = {
    # On Firecracker since 2026-11-29 (bastion/modules/microvm-defaults.nix).
    hypervisor = "firecracker";
    # Rightsized 2026-12-05: p95 x 1.25 + 0.25 GiB (zram covers p99, p99.9).
    mem = 1024;
    vcpu = 2;

    # /services/sftpgo on a disk image (scripts/vm-to-images), built from the old
    # directory, which stays next to it; /ocean/files/sftpgo over NFS
    # (bastion/vm-nfs.nix), below.
    shares = [ ];

    volumes = [{
      image = "/services/sftpgo.img";
      mountPoint = "/services/sftpgo";
      label = "sftpgo-state";
      fsType = "ext4";
      size = 8192;
      autoCreate = false;
    } {
      image = "containers-cache.img";
      mountPoint = "/var/lib/containers";
      size = 1024 * 10; # 10GB cache
      fsType = "ext4";
      autoCreate = true;
    }];
  };

  homelab.nfsMounts.mounts."/ocean/files/sftpgo".export = "/ocean/files/sftpgo";

  networking.hostName = vmConfig.hostname;
  microvm.interfaces = networking.interfaces;
  systemd.network.networks."10-eth" = networking.networkConfig;

  virtualisation = {
    containers.enable = true;
    podman = {
      enable = true;
      dockerCompat = true;
      defaultNetwork.settings.dns_enabled = true;
    };
  };

  homelab.containerAutoUpdate.enable = enableAutoUpdate;

  virtualisation.oci-containers = {
    backend = "podman";
    containers = {
      sftpgo = {
        autoStart = true;
        image = "docker.io/drakkan/sftpgo:${sftpgoVersion}";
        volumes = [
          "/ocean/files/sftpgo:/srv/sftpgo"
          "/services/sftpgo:/var/lib/sftpgo"
        ];
        environment = { SFTPGO_WEBDAVD__BINDINGS__0__PORT = "8090"; };
        ports = [
          "0.0.0.0:8080:8080" # Web UI
          "0.0.0.0:8090:8090" # WebDAV
          "0.0.0.0:2022:2022" # SFTP
        ];
        extraOptions = [ "--user=1420:1420" ] ++ lib.optionals enableAutoUpdate
          [ "--label=io.containers.autoupdate=registry" ];
      };
    };
  };
}
