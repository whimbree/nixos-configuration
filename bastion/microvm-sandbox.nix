{ lib, pkgs, self, observability, ... }:
# Each VMM confined to its own VM (phases 2 and 3 of the VMM
# confinement; phase 1, microvm-confine.nix, keeps root from running what a
# VMM can change). For every VM with vmmSandbox = true in the registry:
#
# - its own user and group, vm-<name>, with a fixed ID (3000 + 100 * tier +
#   index); kvm (for /dev/kvm) only within its VM unit. Until then every VMM
#   ran as "microvm" and could open every VM's disks and sops key image.
# - its files are that user's alone: the VM directory's contents, its disk
#   images (0600), its sops key image (root:vm-<name> 0440,
#   modules/sops-vm-keys.nix).
# - its tap is created here, owned by that user, instead of by the runner's
#   tap-up script (which hard-codes "microvm", and which root ran from the
#   VM's directory).
# - microvm@<name> runs as that user in a sandbox that sees an empty root:
#   /nix/store read-only, its own directory and images, its key image
#   read-only, /dev/kvm and /dev/net/tun; no capabilities, no IP sockets, its
#   own IPC and /tmp namespaces, other processes hidden in /proc (but the
#   host's PID namespace: see PrivatePIDs below), no access to kernel
#   tunables, modules, logs or the clock. The VMM's own confinement comes on
#   top: Firecracker's seccomp filter; crosvm's jail (each device in its
#   own process with its own user, mount, PID, network and IPC namespaces
#   and a seccomp filter), for which this unit allows exactly those
#   namespaces (RestrictNamespaces) and binds its pivot root, /var/empty.
#   Cloud Hypervisor with PCI passthrough (Jellyfin) also gets the iommufd
#   and VFIO device nodes; Firecracker's seccomp filter, crosvm's jail or CH's
#   seccomp and Landlock come on top. scripts/vmm-acceptance.sh tests this.
#
let
  stateDir = "/var/lib/microvms";
  keyDir = "/persist/etc/sops/vm-keys";
  vmLib = import ./lib/vm-lib.nix { inherit lib; };
  sandboxed = lib.filterAttrs (_: vm: vm.vmmSandbox) vmLib.getAllVMs;

  user = name: "vm-${name}";
  id = vm: 3000 + vm.tier * 100 + vm.index;
  tap = vm: "vm${toString (vm.tier * 100 + vm.index)}";

  # Disk images outside the VM's own directories (/microvms/<name>,
  # /services/<name>.img), by VM.
  extraImages = {
    jellyfin = [ "/services/jellyfin-config.img" ];
    airvpn-switzerland = [ "/blockchain/monerod.img" ];
  };
  images = name:
    [ "/services/${name}.img" ] ++ (extraImages.${name} or [ ]);

  # Host block devices a VM uses directly (the ClickHouse zvol).
  extraDevices = {
    ${observability.vm.hostname} = [ observability.storage.clickhouseDevice ];
  };
  devices = name: extraDevices.${name} or [ ];
  vmCfg = name: self.nixosConfigurations.${name}.config.microvm;
  # crosvm: its jail needs namespaces.
  crosvm = name: (vmCfg name).hypervisor == "crosvm";
  # PCI passthrough: the iommufd and VFIO nodes.
  pci = name: lib.any (d: d.bus == "pci") (vmCfg name).devices;
  # Cloud Hypervisor with more than one vCPU opens its tap multi-queue (as
  # microvm.nix's own tap-up does).
  multiQueue = name: (vmCfg name).hypervisor == "cloud-hypervisor" && (vmCfg name).vcpu > 1;

  ip = "${pkgs.iproute2}/bin/ip";
  # The user and group running a VM's VMM: its own where sandboxed.
  owner = name: vm: if vm.vmmSandbox then user name else "microvm";
in {
  # /dev/kvm, and KVM's in-kernel virtio backends (vhost-net, vhost-vsock),
  # for the VMMs alone. systemd makes them 0666 (any local process could reach
  # that kernel interface); here only group kvm may open them, and no account
  # is in kvm: the VM units get it as a supplementary group (below and the
  # per-VM drop-ins), so not even `sudo -u vm-<name>` opens /dev/kvm outside
  # its VM. kvm grants nothing else: the VMs' shared files (directories, key
  # images, the ClickHouse zvol) are group microvm; the GPU's VFIO and iommufd
  # nodes are its VMM's group (bastion/vfio.nix).
  # static_node: the same for the nodes created at boot before udev runs.
  services.udev.extraRules = ''
    KERNEL=="kvm", GROUP="kvm", MODE="0660", OPTIONS+="static_node=kvm"
    KERNEL=="vhost-net", GROUP="kvm", MODE="0660", OPTIONS+="static_node=vhost-net"
    KERNEL=="vhost-vsock", GROUP="kvm", MODE="0660", OPTIONS+="static_node=vhost-vsock"
  '';

  users.users = lib.mkMerge [
    {
      # microvm.nix makes kvm its primary group.
      microvm.group = lib.mkForce "microvm";
    }
    (lib.mapAttrs' (name: vm: lib.nameValuePair (user name) {
      isSystemUser = true;
      uid = id vm;
      group = user name;
      description = "VMM of ${name} (bastion/microvm-sandbox.nix)";
    }) sandboxed)
  ];
  users.groups = { microvm = { }; } // lib.mapAttrs' (name: vm:
    lib.nameValuePair (user name) { gid = id vm; }) sandboxed;

  # Disk image owners, set by tmpfiles at boot and switch, for every VM: its
  # own VMM's user where sandboxed, the shared microvm user otherwise (one
  # rule per image, so nothing competes). The VM directory's contents
  # (sockets, auto-created images) are handed over below.
  systemd.tmpfiles.settings."12-microvm-images" = lib.mkMerge (lib.mapAttrsToList (name: vm:
    lib.genAttrs ([ "/microvms/${name}/*.img" ] ++ images name)
      (_: { z = if vm.vmmSandbox
        then { user = user name; group = user name; mode = "0600"; }
        else { user = "microvm"; group = "microvm"; mode = "0600"; }; })
  ) vmLib.getAllVMs);

  systemd.services = lib.mkMerge ([
    {
      # microvm.nix sets Group=kvm on the template itself, apart from the
      # user's primary group: the legacy VMMs would lose their files.
      "microvm@".serviceConfig = {
        Group = lib.mkForce "microvm";
        SupplementaryGroups = [ "kvm" ];
      };
    }
  ] ++ lib.mapAttrsToList (name: vm: let o = owner name vm; in {
    # Every VM, sandboxed or not: hand the VM directory (its group; a VM just
    # made by microvm -c has the shared one), what's already in it and its
    # key image to whichever user runs its VMM, except the pointers root must
    # keep (microvm-confine.nix). So vmmSandbox can be turned off again as
    # well as on: the files follow at the next start.
    "microvm-sandbox-own@${name}" = {
      description = "Hand ${name}'s MicroVM files to its VMM's user";
      # Required at each start (fails closed), after the pointer check; not
      # lasting, so a switch that changes it restarts no VM.
      requiredBy = [ "microvm@${name}.service" ];
      before = [ "microvm@${name}.service" ];
      requires = [ "microvm-verify@${name}.service" ];
      # After its key unit too: it may (re)build the key image.
      after = [ "microvm-verify@${name}.service" "derive-vm-key-${name}.service" ];
      serviceConfig.Type = "oneshot";
      path = [ pkgs.coreutils pkgs.findutils ];
      script = ''
        d=${stateDir}/${name}
        if [ -L "$d" ]; then echo "<2>$d is a symlink" >&2; exit 1; fi
        chown root:${o} "$d"; chmod 1770 "$d"
        find "$d" -mindepth 1 -maxdepth 1 \
          ! -name current ! -name booted ! -name flake ! -name toplevel \
          ! -name '*.untrusted' \
          -exec chown -h ${o}:${o} {} +
        # Its key image, readable by its VMM alone, whatever its key unit last
        # did (2026-12-03: one still active from before kept group microvm,
        # and the sandboxed VMM could not open it).
        k=${keyDir}/${name}.img
        if [ -f "$k" ] && [ ! -L "$k" ]; then
          chown root:${o} "$k"; chmod 0440 "$k"
        fi
      '';
    };
  }) vmLib.getAllVMs ++ lib.mapAttrsToList (name: vm: {
    # The tap, created for this VM's user.
    # Drop-ins on microvm.nix's templates ("asDropin"): a plain definition of
    # an instance replaces its template outright, losing its ExecStart. In a
    # drop-in, Exec lines add to the template's, so the first, empty one
    # resets them.
    "microvm-tap-interfaces@${name}" = {
     overrideStrategy = "asDropin";
     serviceConfig = {
      ExecStart = lib.mkForce [ "" (pkgs.writeShellScript "tap-up-${name}" ''
        set -euo pipefail
        if [ -e /sys/class/net/${tap vm} ]; then ${ip} link delete ${tap vm}; fi
        ${ip} tuntap add name ${tap vm} mode tap user ${user name} vnet_hdr${lib.optionalString (multiQueue name) " multi_queue"}
        ${ip} link set ${tap vm} up
      '') ];
      ExecStop = lib.mkForce [ "" "-${ip} link delete ${tap vm}" ];
    };
    };
  } // lib.optionalAttrs (pci name) {
    # microvm.nix's pci-setup hands the devices' IOMMU group nodes to
    # microvm:kvm; they are this VM's VMM's alone.
    "microvm-pci-devices@${name}" = {
      overrideStrategy = "asDropin";
      serviceConfig.ExecStartPost = [ (pkgs.writeShellScript "vfio-own-${name}" ''
        set -euo pipefail
        ${lib.concatMapStrings (d: ''
          g=$(${pkgs.coreutils}/bin/basename "$(${pkgs.coreutils}/bin/readlink -f /sys/bus/pci/devices/${d.path}/iommu_group)")
          ${pkgs.coreutils}/bin/chown root:${user name} "/dev/vfio/$g"
          ${pkgs.coreutils}/bin/chmod 0660 "/dev/vfio/$g"
        '') (lib.filter (d: d.bus == "pci") (vmCfg name).devices)}
      '') ];
    };
  } // {
    "microvm@${name}" = {
      overrideStrategy = "asDropin";
      serviceConfig = {
        # No machined registration (microvm.nix runs it as a root post-start
        # and post-stop step): our runners have no register script, so it did
        # nothing, and in this sandbox the step itself fails (226/NAMESPACE on
        # the cgroup's io.pressure, 2026-12-03), failing the start.
        ExecStartPost = [ "" ];
        ExecStopPost = [ "" ];
        User = lib.mkForce (user name);
        Group = lib.mkForce (user name);
        SupplementaryGroups = [ "kvm" ];
        UMask = "0077";

        # Only what this VM needs, on an otherwise empty root.
        TemporaryFileSystem = [ "/" ];
        MountAPIVFS = true;
        BindReadOnlyPaths = [ "/nix/store" "-/persist/etc/sops/vm-keys/${name}.img" ]
          # crosvm's jail pivots into it.
          ++ lib.optional (crosvm name) "/var/empty";
        BindPaths = [ "${stateDir}/${name}" "-/microvms/${name}" "/dev/kvm" "/dev/net/tun" ]
          ++ map (p: "-${p}") (images name) ++ devices name
          ++ lib.optionals (pci name) [ "/dev/vfio" "/dev/iommu" ];

        PrivateDevices = true;
        # PrivateDevices mounts the host's /dev/pts: other sessions'
        # terminals (theirs, mode 0620). Firecracker uses none.
        InaccessiblePaths = [ "-/dev/pts" ];
        DevicePolicy = "closed";
        DeviceAllow = [ "/dev/kvm rw" "/dev/net/tun rw" ]
          ++ map (d: "${d} rw") (devices name)
          ++ lib.optionals (pci name) [ "/dev/iommu rw" "char-vfio-dev rw" ];
        PrivateTmp = true;
        PrivateIPC = true;
        # No PrivatePIDs: Firecracker would be PID 1 of its namespace, where
        # the kernel drops SIGTERM: every stop waited out TimeoutStopSec and
        # ended in SIGKILL (2026-12-03). ProtectProc hides other processes.
        ProtectHostname = true;
        ProtectClock = true;
        ProtectKernelTunables = true;
        ProtectKernelModules = true;
        ProtectKernelLogs = true;
        ProtectControlGroups = true;
        ProtectProc = "invisible";

        NoNewPrivileges = true;
        CapabilityBoundingSet = "";
        AmbientCapabilities = "";
        RestrictSUIDSGID = true;
        # crosvm's jail: a user, mount, PID, network and IPC namespace per
        # device process; nothing else (no cgroup, UTS, time).
        RestrictNamespaces = if crosvm name then "user mnt pid net ipc" else true;
        RestrictRealtime = true;
        LockPersonality = true;
        SystemCallArchitectures = "native";

        # A VMM talks to its tap and its Unix sockets, never to the network.
        # crosvm also opens an IP socket, only to ask the tap's MTU (ioctl;
        # 2026-12-05: "failed to get tap interface MTU", os error 97);
        # IPAddressDeny below still lets nothing through it.
        RestrictAddressFamilies = [ "AF_UNIX" ] ++ lib.optional (crosvm name) "AF_INET";
        IPAddressDeny = "any";
      };
    };
  }) sandboxed);
}
