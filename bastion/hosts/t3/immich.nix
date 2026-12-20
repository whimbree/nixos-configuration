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
  immichServerVersion = "release@sha256:17eee2e51be12fe7c2d0bc0b5a851c5ffbdf62fca97b975373df7c5d62a13b4b";
  immichMlVersion = "release@sha256:72db2089878746176c1a5083272cd2d73e4270f839596b42bdf6b12887bbbb89";
  valkeyVersion =
    "9@sha256:fb8d272e529ea567b9bf1302245796f21a2672b8368ca3fcb938ac334e613c8f";
  postgresVersion =
    "14-vectorchord0.4.3-pgvectors0.2.0@sha256:bcf63357191b76a916ae5eb93464d65c07511da41e3bf7a8416db519b40b1c23";

  # Set to true to enable auto-updates
  enableAutoUpdate = false;
in {
  microvm = {
    # On Firecracker since 2026-11-29 (bastion/modules/microvm-defaults.nix).
    hypervisor = "firecracker";
    # Rightsized 2026-12-05: p95 x 1.25 + 0.25 GiB (zram covers p99, p99.9).
    mem = 3840;
    vcpu = 4;

    # /services/immich (its database, config, caches) on a disk image
    # (scripts/vm-to-images), built from the old directory, which stays next
    # to it; the data, /ocean/services/immich, over NFS (bastion/vm-nfs.nix), below.
    shares = [ ];

    volumes = [{
      image = "/services/immich.img";
      mountPoint = "/services/immich";
      label = "immich-state";
      fsType = "ext4";
      size = 32768;
      autoCreate = false;
    } {
      image = "containers-cache.img";
      mountPoint = "/var/lib/containers";
      size = 1024 * 40; # 40GB cache
      fsType = "ext4";
      autoCreate = true;
    }];
  };

  homelab.nfsMounts.mounts."/ocean/services/immich".export = "/ocean/services/immich";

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

  systemd.services.podman-network-immich = {
    description = "Create Immich Podman network";
    wantedBy = [ "multi-user.target" ];
    before = [
      "podman-immich-server.service"
      "podman-immich-machine-learning.service"
      "podman-immich-redis.service"
      "podman-immich-postgres.service"
    ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
    };
    script = ''
      ${pkgs.podman}/bin/podman network exists immich || \
      ${pkgs.podman}/bin/podman network create immich
    '';
  };

  homelab.containerAutoUpdate.enable = enableAutoUpdate;

  # Shared links for visitors outside the tailnet: the gateway sends them
  # here instead of to Immich, so login and API stay tailnet only.
  services.immich-public-proxy = {
    enable = true;
    immichUrl = "http://localhost:2283";
    publicBaseUrl = "https://immich.bspwr.com";
    port = 3000;
    openFirewall = true; # bastion lets only the gateway reach it
  };

  virtualisation.oci-containers = {
    backend = "podman";
    containers = {
      immich-server = {
        autoStart = true;
        image = "ghcr.io/immich-app/immich-server:${immichServerVersion}";
        volumes = [ "/ocean/services/immich:/usr/src/app/upload" ];
        environmentFiles = [ "/services/immich/.env" ];
        dependsOn = [ "immich-redis" "immich-postgres" ];
        ports = [ "0.0.0.0:2283:2283" ];
        extraOptions = [ "--network=immich" ] ++ lib.optionals enableAutoUpdate
          [ "--label=io.containers.autoupdate=registry" ];
      };

      immich-machine-learning = {
        autoStart = true;
        image = "ghcr.io/immich-app/immich-machine-learning:${immichMlVersion}";
        volumes = [ "/services/immich/model-cache:/cache" ];
        environmentFiles = [ "/services/immich/.env" ];
        extraOptions = [ "--network=immich" ] ++ lib.optionals enableAutoUpdate
          [ "--label=io.containers.autoupdate=registry" ];
      };

      immich-redis = {
        autoStart = true;
        image = "docker.io/valkey/valkey:${valkeyVersion}";
        extraOptions = [
          "--network=immich"
          "--health-cmd=redis-cli ping || exit 1"
          "--health-interval=30s"
          "--health-timeout=3s"
          "--health-retries=3"
        ];
      };

      immich-postgres = {
        autoStart = true;
        image = "ghcr.io/immich-app/postgres:${postgresVersion}";
        environmentFiles = [ "/services/immich/.env" ];
        environment = {
          POSTGRES_PASSWORD = "postgres";
          POSTGRES_USER = "postgres";
          POSTGRES_DB = "immich";
          POSTGRES_INITDB_ARGS = "--data-checksums";
        };
        volumes = [ "/services/immich/postgres-data:/var/lib/postgresql/data" ];
        extraOptions = [ "--network=immich" "--shm-size=128m" ];
        # Don't auto-update postgres - too risky
      };
    };
  };
}
