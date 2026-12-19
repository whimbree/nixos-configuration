{ config, lib, pkgs, vmName, mkVMNetworking, ... }:
let
  vmLib = import ../../lib/vm-lib.nix { inherit lib; };
  vmConfig = vmLib.getAllVMs.${vmName};

  # Generate networking from registry data
  networking = mkVMNetworking {
    vmTier = vmConfig.tier;
    vmIndex = vmConfig.index;
  };

  # Version pinning - change these to update
  jellyfinVersion = "version-12.4ubu2604";

  # Set to true to enable auto-updates
  enableAutoUpdate = false;
in {
  microvm = {
    # QEMU hangs if mem is exactly 2048 (microvm.nix issue #171).
    # Rightsized 2026-12-05: p95 x 1.25 + 0.25 GiB (zram covers p99, p99.9).
    mem = 7686; # 7.5 GiB, off the round number like before (issue #171)
    hotplugMem = 0;
    vcpu = 4;

    # Cloud Hypervisor, set explicitly (not left to microvm-defaults.nix) since
    # it's chosen for VFIO passthrough. Since 2026-12-19. History: on CH v50
    # (2026-05-25, a07814c) every cuCtxCreate failed with Xid 32 /
    # CUDA_ERROR_LAUNCH_FAILED, and we moved to QEMU. That was blamed on CH
    # truncating the 6 GB VRAM BAR to 256 MB, which was wrong: the host shows
    # Region 1 [size=256M] too (the 1660 Ti has no Resizable BAR; BAR1 is a
    # window into VRAM, not all of it). The real cause is unknown; CH v55's
    # mediated NVIDIA BAR0 config mirror (a quirk QEMU has long handled) is
    # the prime suspect. If transcoding fails again, back to "qemu".
    hypervisor = "cloud-hypervisor";

    # No balloon with a passed-through device: the GPU DMAs straight into
    # guest memory, so pages the balloon hands back to the host could still be
    # targets of DMA. QEMU refuses balloon discards while VFIO is attached; CH
    # isn't known to, so it stays off here.
    balloon = false;

    # Pass through the GTX 1660 Ti (IOMMU Group 18, 2c:00.0) for NVENC/NVDEC.
    # The host must have vfio-pci bound to all four functions of the group
    # (see bastion/vfio.nix). Only the GPU function is forwarded here; the
    # audio/USB functions remain vfio-pci-bound on the host and unused.
    # microvm.nix translates this to --device path=/sys/bus/pci/devices/... for CH.
    devices = [{
      bus = "pci";
      path = "0000:2c:00.0";
    }];

    # Share VPN config from host
    # Its config and database (a 1.5 GB SQLite file) on a disk image
    # (scripts/vm-to-images) instead of virtiofs, where every query that
    # missed SQLite's cache went out to bastion and back (2026-11-30).
    shares = [ ];

    volumes = [
      {
        image = "/services/jellyfin-config.img";
        mountPoint = "/services/jellyfin/config";
        label = "jellyfin-config";
        fsType = "ext4";
        size = 1024 * 256;
        autoCreate = false;
      }
      {
        # Meilisearch's index and master key (below); rebuildable.
        image = "meilisearch.img";
        mountPoint = "/var/lib/private/meilisearch";
        size = 1024 * 8;
        fsType = "ext4";
        autoCreate = true;
      }
      {
        image = "jellyfin-cache.img";
        mountPoint = "/var/cache/jellyfin";
        size = 1024 * 100; # 100GB cache
        fsType = "ext4";
        autoCreate = true;
      }
      {
        image = "containers-cache.img";
        mountPoint = "/var/lib/containers";
        size = 1024 * 40; # 10GB cache
        fsType = "ext4";
        autoCreate = true;
      }
    ];
  };

  fileSystems."/merged/media/shows" = {
    device = "10.0.0.0:/export/media/shows";
    fsType = "nfs";
    options = [
      "ro"
      "nfsvers=4.2"
      "rsize=131072"
      "wsize=131072"
      "soft"
      "noatime"
      "nodiratime"
      "_netdev"
      "x-systemd.automount"
    ];
  };

  fileSystems."/merged/media/movies" = {
    device = "10.0.0.0:/export/media/movies";
    fsType = "nfs";
    options = [
      "ro"
      "nfsvers=4.2"
      "rsize=131072"
      "wsize=131072"
      "soft"
      "noatime"
      "nodiratime"
      "_netdev"
      "x-systemd.automount"
    ];
  };

  fileSystems."/merged/media/music" = {
    device = "10.0.0.0:/export/media/music";
    fsType = "nfs";
    options = [
      "ro"
      "nfsvers=4.2"
      "rsize=131072"
      "wsize=131072"
      "soft"
      "noatime"
      "nodiratime"
      "_netdev"
      "x-systemd.automount"
    ];
  };

  fileSystems."/merged/media/books" = {
    device = "10.0.0.0:/export/media/books";
    fsType = "nfs";
    options = [
      "ro"
      "nfsvers=4.2"
      "rsize=131072"
      "wsize=131072"
      "soft"
      "noatime"
      "nodiratime"
      "_netdev"
      "x-systemd.automount"
    ];
  };

  fileSystems."/merged/media/xxx" = {
    device = "10.0.0.0:/export/media/xxx";
    fsType = "nfs";
    options = [
      "ro"
      "nfsvers=4.2"
      "rsize=131072"
      "wsize=131072"
      "hard"
      "noatime"
      "nodiratime"
    ];
  };

  # CPU mitigations on, as in every guest (microvm-defaults.nix): Jellyfin
  # is the most exposed VM, and transcoding runs on the GPU.

  # NVIDIA driver is unfree; mkMicroVM doesn't pull in profiles/common.nix.
  nixpkgs.config.allowUnfree = true;

  # NVIDIA driver — firmware blobs are required; override the microvm-defaults
  # setting that disables redistributable firmware.
  hardware.enableRedistributableFirmware = lib.mkForce true;

  hardware.graphics.enable = true;

  # Declaring the video driver here (even without X11 enabled) triggers NixOS
  # to load the NVIDIA kernel modules and satisfies the nvidia-container-toolkit
  # assertion that requires either this, hardware.nvidia.datacenter.enable, or
  # suppressNvidiaDriverAssertion.
  # https://jellyfin.org/docs/general/post-install/transcoding/hardware-acceleration/nvidia/
  services.xserver.videoDrivers = [ "nvidia" ];

  hardware.nvidia = {
    # Use the proprietary kernel module. The open module requires GSP firmware,
    # and GSP's CUDA context init RPC deadlocks in VFIO passthrough VMs (all
    # ffmpeg threads block on a futex waiting for a GSP response that never
    # arrives). The proprietary module runs the RM on the host CPU instead.
    open = false;

    # Keep the GPU in P0 at all times. Without persistenced, each NVML/CUDA
    # client triggers a P8→P0 power-state transition; in a VFIO VM that
    # transition involves ACPI/PCIe interactions that deadlock nvidia-smi.
    # https://github.com/jellyfin/jellyfin/issues/9177
    nvidiaPersistenced = true;

    package = config.boot.kernelPackages.nvidiaPackages.stable;
  };

  # Ensure the Jellyfin container doesn't start until nvidia-persistenced has
  # set persistence mode on the GPU. Without this the container can win the
  # race at boot and hit the P8→P0 deadlock before persistenced is ready.
  systemd.services."podman-jellyfin" = {
    requires = [ "nvidia-persistenced.service" ];
    after    = [ "nvidia-persistenced.service" ];
  };

  # CDI (Container Device Interface) support — exposes /dev/nvidia* inside
  # Podman containers without needing --privileged.
  hardware.nvidia-container-toolkit.enable = true;

  # The hardware.nvidia-container-toolkit module configures Podman's cdi_spec_dirs
  # to include /var/run/cdi (which resolves to /run/cdi via the standard symlink),
  # so no manual /etc/cdi symlink is needed — the CDI spec is found automatically.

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

  # create fileshare user for services
  users.users.fileshare = {
    createHome = false;
    isSystemUser = true;
    group = "fileshare";
    uid = 1420;
  };
  users.groups.fileshare = {
    gid = 1420;
    members = [ "fileshare" ];
  };

  # Jellyfin's console stream omits a material subset of its main application
  # log. Collect the daily server log, but deliberately exclude per-session
  # FFmpeg logs: they are high-volume diagnostics containing media paths and
  # are not part of the baseline operational signal.
  homelab.observabilityAgent = {
    supplementaryGroups = [ "fileshare" ];
    fileLogs.jellyfin-app = {
      include = [ "/services/jellyfin/config/log/log_*.log" ];
      serviceName = "jellyfin";
    };
  };

  systemd.services.jellyfin-cache-permissions = {
    description = "Set permissions on Jellyfin cache";
    wantedBy = [ "multi-user.target" ];
    before = [ "podman-jellyfin.service" ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
    };
    script = ''
      FOLDER=/var/cache/jellyfin

      # Change ownership recursively
      ${pkgs.coreutils}/bin/chown -R fileshare:fileshare "$FOLDER"

      # Change permissions
      ${pkgs.coreutils}/bin/chmod -R 770 "$FOLDER"
    '';
  };

  virtualisation.oci-containers = {
    backend = "podman";
    containers = {
      jellyfin = {
        autoStart = true;
        image = "lscr.io/linuxserver/jellyfin:${jellyfinVersion}";
        volumes = [
          "/services/jellyfin/config:/config"
          "/var/cache/jellyfin:/config/cache"
          "/merged/media/shows:/data/shows:ro"
          "/merged/media/movies:/data/movies:ro"
          "/merged/media/music:/data/music:ro"
          "/merged/media/books:/data/books:ro"
          "/merged/media/xxx:/data/xxx:ro"
        ];
        environment = {
          PUID = "1420";
          PGID = "1420";
          TZ = "America/New_York";
          # Tell the NVIDIA runtime which GPU to expose and which driver
          # capabilities to enable. The linuxserver s6 init also reads these.
          # https://jellyfin.org/docs/general/post-install/transcoding/hardware-acceleration/nvidia/
          NVIDIA_VISIBLE_DEVICES = "all";
          NVIDIA_DRIVER_CAPABILITIES = "all";
        };
        ports = [ "0.0.0.0:8096:8096" ];
        extraOptions = [
          # NVIDIA GPU access via CDI (set up by hardware.nvidia-container-toolkit)
          "--device=nvidia.com/gpu=all"
          # /dev/nvidia* are root:video 0660; the linuxserver abc user (PUID 1420)
          # runs ffmpeg and needs the video group or NVML returns EPERM.
          # https://github.com/linuxserver/docker-jellyfin/issues/238
          "--group-add=video"
          # healthcheck
          "--health-cmd"
          "curl --fail localhost:8096 || exit 1"
          "--health-interval"
          "10s"
          "--health-retries"
          "30"
          "--health-timeout"
          "10s"
          "--health-start-period"
          "10s"
        ] ++ lib.optionals enableAutoUpdate
          [ "--label=io.containers.autoupdate=registry" ];
      };
    };
  };

  # Override firewall to allow Jellyfin
  networking.firewall.allowedTCPPorts = [ 8096 ];

  # Fast, typo-tolerant search for Jellyfin through the Meilisearch plugin
  # (github:arnesacnussem/jellyfin-plugin-meilisearch, installed in Jellyfin's
  # dashboard; Jellyfin itself still filters every result by the user's
  # library access and parental limits). The index holds metadata for every
  # item, so it is reachable only from the Jellyfin container, over podman's
  # bridge (http://host.containers.internal:7700), with a master key made on
  # first boot:  sudo cat /var/lib/private/meilisearch/master-key
  services.meilisearch = {
    enable = true;
    listenAddress = "0.0.0.0";
    listenPort = 7700;
    masterKeyFile = "/var/lib/private/meilisearch/master-key";
    # Its own directory, as upstream does: the volume's root also holds
    # lost+found and the key, which Meilisearch took for a foreign database.
    settings.db_path = "/var/lib/meilisearch/data.ms";
  };
  # The module makes db_path writable in the sandbox, which fails while it
  # doesn't exist yet (Meilisearch creates it); the state directory around
  # it is the volume, writable anyway.
  systemd.services.meilisearch.serviceConfig.ReadWritePaths =
    lib.mkForce [ "/var/lib/meilisearch" ];
  networking.firewall.interfaces.podman0.allowedTCPPorts = [ 7700 ];
  systemd.services.meilisearch-master-key = {
    description = "Create Meilisearch's master key once";
    wantedBy = [ "meilisearch.service" ];
    before = [ "meilisearch.service" ];
    unitConfig.RequiresMountsFor = [ "/var/lib/private/meilisearch" ];
    serviceConfig.Type = "oneshot";
    path = [ pkgs.openssl ];
    script = ''
      key=/var/lib/private/meilisearch/master-key
      [ -s "$key" ] && exit 0
      umask 077
      openssl rand -hex 32 > "$key.new"
      mv "$key.new" "$key"
    '';
  };

  environment.systemPackages = with pkgs; [
    nvtopPackages.nvidia
    config.hardware.nvidia.package  # nvidia-smi
    pciutils
  ];
}
