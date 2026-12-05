# Common configuration for all MicroVMs

{ config, lib, pkgs, vmName, observability, ... }:
let
  vmLib = import ../lib/vm-lib.nix { inherit lib; };
  vmConfig = vmLib.getAllVMs.${vmName};
  observabilityEnabled = vmConfig.observability;
  firecracker = config.microvm.hypervisor == "firecracker";
  crosvm = config.microvm.hypervisor == "crosvm";
in {
  boot = {
    # Don't need GRUB in VMs
    loader.grub.enable = false;

    # Required kernel modules for networking
    initrd.kernelModules = [
      "nf_conntrack" # For connection tracking
    ];

    kernel.sysctl = {
      # Aggressively reclaim NFS/virtiofs caches into free pages. Default: 100.
      "vm.vfs_cache_pressure" = 200;

      # kswapd targets ~10% of RAM free (5% distance × 2 for high watermark).
      # These free pages feed free_page_reporting back to the host. Default: 10.
      "vm.watermark_scale_factor" = 500;

      # Swap is zram (below), compressed RAM: as cheap to use as dropping
      # cache, and no readahead of neighbouring pages on swap-in.
      "vm.swappiness" = 100;
      "vm.page-cluster" = 0;
    } // lib.optionalAttrs (config.microvm.mem <= 2 * 1024) {
      # Prevents "nf_conntrack: table full, dropping packet" in nginx
      "net.netfilter.nf_conntrack_max" = lib.mkDefault "65536";
    };

    # CPU vulnerability mitigations stay on in the guests (2026-12-01; until
    # then retbleed was off): they protect each guest's kernel from its own
    # processes, e.g. a compromised service reading the VM's secrets. The
    # host has its own. Costs a few percent on system-call-heavy loads (Zen 2).
  };

  # Default to tmpfs root for stateless VMs
  fileSystems = lib.mkMerge [
    {
      "/" = lib.mkForce {
        device = "tmpfs";
        fsType = "tmpfs";
        options = [ "size=1G" "mode=755" ];
      };
    }
    # sops age-key volume: harden the mount read-only. device/fsType come from
    # the microvm.volumes entry below; we only add options here.
    (lib.mkIf (vmConfig.sops or false) {
      "/etc/sops".options = [ "ro" "nosuid" "nodev" ];
    })
    (lib.mkIf observabilityEnabled {
      "/var/log" = {
        options = [ "noatime" ];
        neededForBoot = true;
      };
    })
  ];

  # MicroVM optimizations
  microvm = {
    # Keep the compact LZ4HC images, but do not accept mkfs.erofs' implicit
    # 32-worker default. Guest images are updated one at a time with
    # `microvm -u`; four workers keep that reasonably fast without
    # overwhelming the live ZFS host.
    storeDiskErofsFlags = lib.mkDefault [ "-zlz4hc,level=5" "--workers=4" ];

    # The store disk image lives on ZFS (rpool/local/nix, recordsize 128K).
    # With O_DIRECT, cloud-hypervisor reports that alignment as the disk's
    # block size, which the guest's virtio_blk rejects ("probe ... failed with
    # error -22"), so the store disk never appears and boot stalls in initrd.
    storeDiskDirect = false;

    # Default hypervisor. VMs without virtiofs move to Firecracker (smallest
    # device model; returns freed guest memory to the host almost exactly,
    # airvpn-usa pilot 2026-11-29) with hypervisor = "firecracker".
    hypervisor = lib.mkDefault "cloud-hypervisor";

    # Default resource allocation (can be overridden per VM)
    mem = lib.mkDefault 512;
    # Firecracker and crosvm have no memory hotplug: plain memory there
    # (crosvm starts smaller with initialBalloonMem instead).
    hotplugMem = lib.mkDefault (if firecracker || crosvm then 0 else 1024);
    vcpu = lib.mkDefault 2;
    # microvm.nix refuses its balloon option for Firecracker, so there the
    # balloon goes straight into Firecracker's config (below).
    balloon = lib.mkDefault (!firecracker);
    # Pages the guest frees go back to the host (free page reporting); the
    # host can inflate it under pressure, and it gives way when the guest
    # runs short.
    firecracker.extraConfig = lib.mkIf firecracker {
      balloon = {
        amount_mib = 0;
        deflate_on_oom = true;
        free_page_reporting = true;
        stats_polling_interval_s = 0;
      };
    };

    # NOTE: Disabled for now since it slows down microvm restart time
    # # vsock for systemd-notify (cloud-hypervisor). CIDs 0-2 are reserved,
    # # so offset by 1 tier to keep all CIDs >= 100.
    # vsock.cid = lib.mkDefault ((vmConfig.tier + 1) * 100 + vmConfig.index);

    virtiofsd = {
      threadPoolSize = 6;
      extraArgs = [
        "--cache=never" # Let ZFS ARC handle caching
        "--allow-mmap" # Required for executables and DB
      ];
    };

    # Share host's nix store for efficiency
    shares = lib.mkDefault [{
      source = "/nix/store";
      mountPoint = "/nix/.ro-store";
      tag = "ro-store";
      proto = "virtiofs";
    }];

    volumes = lib.mkBefore ([{
      image = "ssh-host-keys.img";
      mountPoint = "/etc/ssh/host-keys";
      size = 64; # Small volume for just keys
      fsType = "ext4";
      autoCreate = true;
    }] ++ lib.optionals (vmConfig.sops or false) [{
      # Derived sops age key, built on the host by derive-vm-key-<vm>.service
      # (see bastion/modules/sops-vm-keys.nix). Mounted read-only by label so it
      # never depends on /dev/vdX ordering. autoCreate=false: the host derives
      # and builds it deterministically from the microvm key seed, microvm does not.
      image = "/persist/etc/sops/vm-keys/${vmName}.img";
      mountPoint = "/etc/sops";
      # Truncated identically to the host-side key-image builder: ext4
      # labels cap at 16 bytes.
      label = lib.substring 0 16 "sops-${vmName}";
      fsType = "ext4";
      size = 16;
      autoCreate = false;
      readOnly = true; # cloud-hypervisor opens it O_RDONLY
    }] ++ lib.optionals observabilityEnabled [{
      # Each telemetry-enabled stateless guest needs durable journal cursors
      # and an exporter queue across microvm -uR. Relative images are isolated
      # in each VM's state directory even though the filename is shared.
      image = "observability-state.img";
      mountPoint = "/var/log";
      # Short label: ext4 caps labels at 16 bytes and the guest mounts
      # by label.
      label = "obs-log";
      size = 1024 * 8;
      fsType = "ext4";
      autoCreate = true;
    }]);
  };

  homelab.observabilityAgent = lib.mkIf observabilityEnabled {
    enable = true;
    endpoint = observability.endpoints.directOtlp;
    nodeKind = "microvm";
    tier = vmConfig.tier;
    hypervisor = vmConfig.hypervisor;
    ipAddress = (vmLib.getVM vmName).ip;
    journalMaxUse = "4G";
    # 4G journal + two per-signal 1G queues fit the 8G observability-state
    # volume with slack for bbolt overhead and compaction copies.
    queueMaxMiB = 1024;
    # The Collector memory_limiter controls heap backpressure at 128 MiB, but
    # systemd's cgroup also charges its EROFS executable pages, journal/filelog
    # reads, and persistent-queue page cache.
    # Fleet measurements showed a healthy total working set of 335-380 MiB.
    # MemoryMax=512 MiB leaves measured burst headroom while still containing a
    # runaway agent. MemoryHigh is deliberately not set: it forces reclaim and
    # would be unsafe near the normal working set; the exported counters/PSI
    # provide warning without changing kernel behavior. Guests currently have
    # no swap, but an explicit zero swap allowance keeps this invariant safe if
    # swap is added later. These are ceilings, not preallocated RAM, so small
    # idle VMs retain their memory for applications.
    memoryLimitMiB = 128;
    memoryMaxMiB = 512;
    memorySwapMaxMiB = 0;
  };

  # NixOS Podman containers should emit into the persistent journal collected
  # above. This is inert on guests without containers enabled.
  virtualisation.containers.containersConf.settings.containers.log_driver =
    lib.mkIf observabilityEnabled (lib.mkDefault "journald");

  # sops-nix wiring for VMs flagged `sops = true` in vm-registry.nix. The age
  # key arrives on the /etc/sops volume above; useSystemdActivation orders secret
  # installation after the key mount and user creation. Each VM still declares
  # its own sops.secrets/sops.templates in its host file.
  sops = lib.mkIf (vmConfig.sops or false) {
    defaultSopsFile = ../../secrets/bastion/${vmName}.yaml;
    useSystemdActivation = true;
    age = {
      keyFile = "/etc/sops/key.txt";
      sshKeyPaths = [ ]; # do not derive an age key from the VM's ssh host key
    };
    gnupg.sshKeyPaths = [ ];
  };

  # The firewall as one nftables ruleset (modules/nftables.nix; dns-guard
  # and any rules below in their nftables form).
  homelab.nftables.enable = true;

  # Default networking configuration
  systemd.network.enable = true; # VMs use systemd-networkd
  networking = {
    enableIPv6 = false; # Disable IPv6 globally
    useNetworkd = lib.mkDefault true; # VMs use systemd-networkd
    hosts = let vmLib = import ../lib/vm-lib.nix { inherit lib; };
            in vmLib.mkHostsEntries vmLib.getAllVMs;
  };
  # WARNING: this resolved config is load-bearing for VMs with custom DNS
  # namespace setups (airvpn-*). Those VMs disable nscd to prevent cross-
  # namespace leaks and rely on resolved in the ROOT namespace to resolve the
  # WireGuard endpoint hostname before the VPN tunnel is established. Do not
  # disable resolved here without providing an alternative for that initial
  # resolution step.
  networking.nameservers =
    [ "1.1.1.1#one.one.one.one" "1.0.0.1#one.one.one.one" ];
  services.resolved = {
    enable = true;
    settings.Resolve = {
      DNSSEC = true;
      Domains = [ "~." ];
      FallbackDNS = [ "1.1.1.1#one.one.one.one" "1.0.0.1#one.one.one.one" ];
      DNSOverTLS = true;
    };
  };

  # User management optimized for tmpfs
  users = {
    mutableUsers = false; # Users defined declaratively only
    users = {
      # Default admin user (can be extended per VM)
      admin = lib.mkDefault {
        isNormalUser = true;
        extraGroups = [ "wheel" ];
        openssh.authorizedKeys.keys = [
          "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAINfnYIsi2Obl8sSRYvyoUHPRanfUqwMhtp9c79tQofkZ whimbree@pm.me"
          "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIBrGLqe44/P8mmy9AwOSDoYwZ5AfppwGW1WLptSbqO9M bree@bastion"
          "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIH+baB6WxRgTBFQLoNNcw706A5Egd3gS5hCWl0nMDE+q bree@megakill"
        ];
      };

      # Make root home persistent for bash history, etc.
      root = {
        createHome = true;
        home = lib.mkForce "/home/root";
      };
    };
  };

  # Create persistent directories
  systemd.tmpfiles.rules = [
    "d /home/root 0700 root root -" # Root home directory
  ];

  # SSH configuration with persistent host keys
  services.openssh = {
    enable = lib.mkDefault true;
    settings = {
      PasswordAuthentication = false;
      PermitRootLogin = "no";
    };

    # Use persistent host keys
    hostKeys = [
      {
        path = "/etc/ssh/host-keys/ssh_host_ed25519_key";
        type = "ed25519";
      }
      {
        path = "/etc/ssh/host-keys/ssh_host_rsa_key";
        type = "rsa";
        bits = 4096;
      }
    ];
  };

  # Create host keys directory and generate keys if they don't exist
  systemd.services.generate-ssh-host-keys = {
    description = "Generate SSH host keys if they don't exist";
    before = [ "sshd.service" ];
    wantedBy = [ "multi-user.target" ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
    };
    script = ''
      mkdir -p /etc/ssh/host-keys

      # Generate ED25519 key if it doesn't exist
      if [ ! -f /etc/ssh/host-keys/ssh_host_ed25519_key ]; then
        echo "Generating SSH ED25519 host key..."
        ${pkgs.openssh}/bin/ssh-keygen -t ed25519 -f /etc/ssh/host-keys/ssh_host_ed25519_key -N ""
      fi

      # Generate RSA key if it doesn't exist
      if [ ! -f /etc/ssh/host-keys/ssh_host_rsa_key ]; then
        echo "Generating SSH RSA host key..."
        ${pkgs.openssh}/bin/ssh-keygen -t rsa -b 4096 -f /etc/ssh/host-keys/ssh_host_rsa_key -N ""
      fi

      # Set proper permissions
      chmod 600 /etc/ssh/host-keys/ssh_host_*_key
      chmod 644 /etc/ssh/host-keys/ssh_host_*_key.pub
      chown root:root /etc/ssh/host-keys/ssh_host_*
    '';
  };

  # Make SSH service depend on key generation
  systemd.services.sshd = {
    after = [ "generate-ssh-host-keys.service" ];
    wants = [ "generate-ssh-host-keys.service" ];
  };

  # Sudo configuration
  security.sudo.wheelNeedsPassword = false;

  # Basic firewall (SSH only by default)
  networking.firewall = {
    enable = lib.mkDefault true;
    allowedTCPPorts = lib.mkDefault [ 22 ];
  };

  # Nix configuration for read-only store
  nix = {
    enable = lib.mkDefault false; # Don't need nix daemon in VMs
    gc.automatic = false; # Can't garbage collect read-only store
    optimise.automatic = false; # Can't optimize read-only store
  };

  # Disable services that don't make sense in VMs
  services.fstrim.enable = false; # No point with tmpfs
  hardware.enableRedistributableFirmware = false; # Not needed in VMs

  # Dummy bootloader install (VMs don't need real bootloader)
  system.build.installBootLoader = lib.getExe' pkgs.coreutils "true";

  # Default timezone
  time.timeZone = lib.mkDefault "UTC";

  # Helper to access VM library
  _module.args.vmLib = import ../lib/vm-lib.nix { inherit lib; };

  # All-in-one helper for VM networking setup
  _module.args.mkVMNetworking = { vmTier, vmIndex, extraRoutes ? [ ] }:
    let
      vmLib = import ../lib/vm-lib.nix { inherit lib; };
      vmMAC = vmLib.mkMAC {
        tier = vmTier;
        index = vmIndex;
      };
      vmIP = vmLib.mkIP {
        tier = vmTier;
        index = vmIndex;
      };
    in {
      # Interface configuration
      interfaces = [{
        id = vmLib.mkInterfaceID {
          tier = vmTier;
          index = vmIndex;
        };
        type = "tap";
        mac = vmMAC;
      }];

      # Network configuration
      networkConfig = {
        matchConfig.MACAddress = vmMAC;
        address = [ "${vmIP}/32" ];

        routes = [{
          Destination = "0.0.0.0/0";
          Gateway = "10.0.0.0";
          GatewayOnLink = true;
        }] ++ extraRoutes;

        # Add explicit routing policy rules to ensure source selection
        routingPolicyRules = [{
          From = vmIP;
          Table = "main";
          Priority = 100;
        }];
        # No per-interface DNS override. The system-level resolved config
        # (Cloudflare with DoT + DNSSEC, see services.resolved above) uses the
        # "1.1.1.1#one.one.one.one" notation required for TLS cert verification.
        # Per-interface DNS entries lack that hostname, degrading TLS to
        # unverified, and would introduce Quad9 inconsistently alongside
        # Cloudflare. Let Domains="~." in resolved act as the unambiguous
        # catch-all instead.
      };
    };

  # Essential packages available in all VMs
  environment.systemPackages = with pkgs; [
    htop
    curl
    git
    nano
    iperf3
    jq
    nettools
    iproute2
    iputils
    bind
    tcpdump
    ripgrep
    parallel
    sysstat
    # Add any other packages you want in every VM
  ];

  # Telemetry-enabled guests get the same baseline plus a size bound from the
  # agent module. Retain the historical journal policy for other guests.
  services.journald.settings.Journal = lib.mkIf (!observabilityEnabled) {
    Storage = "persistent";
    MaxRetentionSec = "1month";
  };

  # Compressed swap in every guest (2026-11-30): a VM sized close to its
  # working set swaps its own coldest memory in a spike instead of running
  # out, and the pages zram frees go back to bastion through the balloon.
  # The guest knows better than bastion what is cold; bastion's own zswap
  # (bastion/memory.nix) is the emergency layer above it.
  zramSwap = {
    enable = true;
    algorithm = "zstd";
    memoryPercent = 50;
  };

  # NFS from bastion is only reachable for VMs marked nfsClient in the
  # registry (bastion/networking.nix): catch a VM that mounts it unmarked.
  assertions = [{
    assertion = vmConfig.nfsClient
      || !(lib.any (fs: fs.fsType == "nfs" || fs.fsType == "nfs4") (lib.attrValues config.fileSystems));
    message = "${vmName} mounts NFS from bastion: set nfsClient = true in bastion/vm-registry.nix";
  }];

  # Hand cold page cache back to the host: every 10 minutes, reclaim the
  # inactive file cache beyond 256 MiB (memory.reclaim takes the least
  # recently used pages, and never swaps with swappiness=0). Pages the guest
  # frees go back to bastion through the balloon's free page reporting
  # (bastion/memory.nix); otherwise a guest keeps all of its RAM as cache.
  systemd.services.reclaim-cold-cache = {
    description = "Return cold page cache to the host";
    path = [ pkgs.gawk ];
    serviceConfig.Type = "oneshot";
    script = ''
      inactive=$(awk '/^Inactive\(file\):/ { print $2 * 1024 }' /proc/meminfo)
      keep=$((256 * 1024 * 1024))
      if [ "$inactive" -gt "$keep" ]; then
        echo "$((inactive - keep)) swappiness=0" > /sys/fs/cgroup/memory.reclaim || true
      fi
    '';
  };
  systemd.timers.reclaim-cold-cache = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnBootSec = "15min";
      OnUnitActiveSec = "10min";
    };
  };

  # Default state version
  system.stateVersion = lib.mkDefault "25.05";
}
