{
  config,
  lib,
  edge,
  pkgs,
  vmName,
  mkVMNetworking,
  observability,
  ...
}:
let
  vmLib = import ../../lib/vm-lib.nix { inherit lib; };
  vmConfig = vmLib.getAllVMs.${vmName};

  networking = mkVMNetworking {
    vmTier = vmConfig.tier;
    vmIndex = vmConfig.index;
  };
in
{
  imports = [ ./observability-clickstack.nix ];

  microvm = {
    # crosvm with its own jail: every device in its own process with its own
    # namespaces and seccomp filter.
    hypervisor = "crosvm";
    # nixpkgs' crosvm lags upstream by months, so it's pinned to an upstream
    # main commit in ../../pins/crosvm.json; bump it with scripts/bump-crosvm.
    crosvm.package =
      let pin = lib.importJSON ../../pins/crosvm.json;
      in pkgs.crosvm.overrideAttrs (finalAttrs: _: {
        version = "0-unstable-${pin.date}";
        src = pkgs.fetchgit {
          url = "https://chromium.googlesource.com/chromiumos/platform/crosvm";
          inherit (pin) rev;
          hash = pin.srcHash;
          fetchSubmodules = true;
        };
        cargoDeps = pkgs.rustPlatform.fetchCargoVendor {
          inherit (finalAttrs) pname version src;
          hash = pin.cargoHash;
        };
      });
    # p95 x 1.25 + 0.25 GiB (zram covers p99, p99.9); ClickHouse is capped at
    # 3.5 (observability-clickstack.nix). Free page reporting (balloon) gives
    # what the guest doesn't use back to the host.
    mem = 5120;
    vcpu = 4;
    balloon = true;
    # No virtiofs: the Nix store on a disk image, and the backup target over
    # NFS (bastion/vm-nfs.nix), below, so the VM's memory is unshared and
    # freed guest memory goes back to the host.
    shares = [ ];
    volumes = [
      {
        # Created and formatted by the operator; never auto-create a host file
        # when the zvol is absent. With autoCreate = false the size below is
        # documentation only — real capacity is the operator-set zvol volsize.
        image = observability.storage.clickhouseDevice;
        mountPoint = "/var/lib/clickhouse";
        label = "obs-clickhouse";
        size = 1024 * 256;
        fsType = "ext4";
        autoCreate = false;
        direct = true;
      }
      {
        image = "observability-app.img";
        mountPoint = "/var/lib/observability";
        label = "obs-app";
        size = 1024 * 16;
        fsType = "ext4";
        autoCreate = true;
      }
      {
        image = "observability-collector.img";
        mountPoint = "/var/lib/clickstack-collector";
        label = "obs-collector";
        size = 1024 * 32;
        fsType = "ext4";
        autoCreate = true;
      }
      {
        image = "containers-cache.img";
        mountPoint = "/var/lib/containers";
        label = "obs-containers";
        size = 1024 * 32;
        fsType = "ext4";
        autoCreate = true;
      }
      {
        image = "tailscale-state.img";
        mountPoint = "/var/lib/tailscale";
        label = "obs-tailscale";
        size = 512;
        fsType = "ext4";
        autoCreate = true;
      }
    ];
  };

  # Backup target only, never live database files.
  homelab.nfsMounts.mounts."/var/lib/observability-backup".export =
    observability.storage.backupHostPath;

  networking.hostName = vmConfig.hostname;
  microvm.interfaces = networking.interfaces;
  systemd.network.networks."10-eth" = networking.networkConfig;

  fileSystems = {
    "/var/lib/clickhouse" = {
      options = [ "noatime" ];
      neededForBoot = true;
    };
    "/var/lib/observability" = {
      options = [ "noatime" ];
      neededForBoot = true;
    };
    "/var/lib/clickstack-collector" = {
      options = [ "noatime" ];
      neededForBoot = true;
    };
    "/var/lib/containers" = {
      options = [ "noatime" ];
      neededForBoot = true;
    };
    "/var/lib/tailscale" = {
      options = [ "noatime" ];
      neededForBoot = true;
    };
  };

  services.fstrim.enable = lib.mkForce true;

  sops.secrets."headscale-preauth-key" = { };

  # Keep tailnet enrollment independent from stack credential validation. The
  # key is checked without printing its value and only tailscale depends on it.
  systemd.services.headscale-key-ready = {
    description = "Validate observability Headscale pre-auth key";
    after = [ "sops-install-secrets.service" ];
    requires = [ "sops-install-secrets.service" ];
    before = [ "tailscaled-autoconnect.service" ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
    };
    path = [
      pkgs.coreutils
      pkgs.gnugrep
    ];
    script = ''
      set -euo pipefail
      key_file=${lib.escapeShellArg config.sops.secrets."headscale-preauth-key".path}
      # Headscale 0.25.1 pre-auth keys are 24 random bytes encoded as exactly
      # 48 hexadecimal characters. Reject placeholders before a retry loop.
      if [[ $(wc -c <"$key_file") -ne 48 ]] || \
         ! grep -Eq '^[0-9A-Fa-f]{48}$' "$key_file"; then
        echo "Refusing an invalid Headscale pre-auth key file" >&2
        exit 1
      fi
    '';
  };

  # observability.bspwr.com: TLS passes through untouched to the gateway,
  # which holds the certificate and serves the name only to this VM. The
  # PROXY header carries the visitor's tailnet address for the gateway's
  # logs. Who may connect here is the headscale policy's call (admin devices).
  services.nginx = {
    enable = true;
    streamConfig = ''
      server {
        listen 443;
        proxy_protocol on;
        proxy_pass ${edge.gateway.ip}:${toString edge.gateway.viaNodePort};
      }
    '';
  };

  services.tailscale.enable = true;
  services.tailscale.openFirewall = true;
  # No tailnet DNS: nothing in this VM resolves tailnet names, and with it
  # every lookup went through tailscale's resolver, which sent some (TCP)
  # in plain DNS to the tailnet's global servers, past resolved's DNS over
  # TLS (dns-guard rejected ~20/hour, 2026-12-05).
  services.tailscale.extraSetFlags = [ "--accept-dns=false" ];
  networking.firewall = {
    # These ports apply on every interface, including tailscale0 — which is
    # all the tailnet needs (wheatley OTLP push, private HyperDX bootstrap).
    # Deliberately no trustedInterfaces: the tailnet includes lower-trust VPN
    # guests, and they should reach exactly these ports, not everything.
    allowedTCPPorts = [
      22
      443 # observability.bspwr.com, passed to the gateway
      observability.ports.otlpGrpc
      observability.ports.hyperdx
    ];
    checkReversePath = "loose";
  };

  systemd.services.tailscaled-autoconnect = {
    description = "Enroll observability with Headscale without exposing the pre-auth key";
    after = [
      "tailscaled.service"
      "network-online.target"
      "headscale-key-ready.service"
      "var-lib-tailscale.mount"
    ];
    wants = [
      "tailscaled.service"
      "network-online.target"
    ];
    requires = [ "headscale-key-ready.service" ];
    wantedBy = [ "multi-user.target" ];
    serviceConfig.Type = "oneshot";
    path = [
      pkgs.jq
      pkgs.tailscale
    ];
    script = ''
      set -euo pipefail
      for _ in $(seq 1 60); do
        state=$(tailscale status --json --peers=false 2>/dev/null | jq -r '.BackendState // "Unknown"') || state=Unknown
        case "$state" in
          Running)
            exit 0
            ;;
          NeedsLogin|NeedsMachineAuth|Stopped)
            if tailscale up \
              --auth-key=file:${config.sops.secrets."headscale-preauth-key".path} \
              --hostname=${vmConfig.hostname} \
              --login-server=https://headscale.whimsical.cloud \
              --accept-dns=false; then
              exit 0
            fi
            ;;
        esac
        sleep 10
      done
      echo "Headscale enrollment did not reach Running state" >&2
      exit 1
    '';
  };
}
