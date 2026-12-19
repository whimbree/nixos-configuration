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
  webdavVersion = "latest@sha256:3e585dd5a84613bd71fd882c48bb69b7d0c92056f5db27b2675b59cb10616cfc";

  # Set to true to enable auto-updates
  enableAutoUpdate = false;
in {
  microvm = {
    # On Firecracker since 2026-11-29 (bastion/modules/microvm-defaults.nix).
    hypervisor = "firecracker";
    # Rightsized 2026-12-05: p95 x 1.25 + 0.25 GiB (zram covers p99, p99.9).
    mem = 1024;
    vcpu = 2;

    # /services/webdav on a disk image (scripts/vm-to-images), built from the old
    # directory, which stays next to it; /ocean/backup/duplicati over NFS
    # (bastion/vm-nfs.nix), below.
    shares = [ ];

    volumes = [{
      image = "/services/webdav.img";
      mountPoint = "/services/webdav";
      label = "webdav-state";
      fsType = "ext4";
      size = 8192;
      autoCreate = false;
    } {
      image = "containers-cache.img";
      mountPoint = "/var/lib/containers";
      size = 1024 * 5; # 5GB cache
      fsType = "ext4";
      autoCreate = true;
    }];
  };

  homelab.nfsMounts.mounts."/ocean/backup/duplicati".export = "/ocean/backup/duplicati";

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
      webdav-alex-duplicati = {
        autoStart = true;
        image = "docker.io/dgraziotin/nginx-webdav-nononsense:${webdavVersion}";
        volumes = [
          "/ocean/backup/duplicati/alex:/data"
          "/services/webdav/alex-duplicati-config:/config"
        ];
        environment = {
          PUID = "1420";
          PGID = "1420";
          TZ = "America/New_York";
          SERVER_NAMES = "localhost";
          TIMEOUTS_S = "3600"; # 1 hour timeout for large backups
          CLIENT_MAX_BODY_SIZE = "10G";
        };
        ports = [ "0.0.0.0:8080:80" ];
        extraOptions = [
          "--health-cmd=curl localhost:80 || exit 1"
          "--health-interval=10s"
          "--health-retries=30"
          "--health-timeout=10s"
          "--health-start-period=10s"
        ] ++ lib.optionals enableAutoUpdate
          [ "--label=io.containers.autoupdate=registry" ];
      };
    };
  };
}
