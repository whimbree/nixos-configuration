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
    # Rightsized 2026-12-05: p95 x 1.25 + 0.25 GiB (zram covers p99, p99.9).
    mem = 1792;
    vcpu = 2;

    # Its data on a disk image instead of a virtiofs share (scripts/vm-to-images),
    # built from the old directory, which stays next to it; in
    # /microvms/forgejo (rpool/safe, so snapshotted and backed up).
    shares = [ ];
    volumes = [{
      image = "/microvms/forgejo/forgejo.img";
      mountPoint = "/var/lib/forgejo";
      label = "forgejo-data";
      fsType = "ext4";
      size = 51200;
      autoCreate = false;
    }];
  };

  networking.hostName = vmConfig.hostname;
  microvm.interfaces = networking.interfaces;
  systemd.network.networks."10-eth" = networking.networkConfig;

  services.forgejo = {
    enable = true;
    database.type = "sqlite3";
    lfs.enable = true;

    settings = {
      server = {
        DOMAIN = "git.bspwr.com";
        ROOT_URL = "https://git.bspwr.com/";
        HTTP_ADDR = "0.0.0.0";
        HTTP_PORT = 3000;

        # Built-in SSH server on 2222; port 22 stays with the VM's admin sshd.
        # Exposed externally via DNAT on bastion (forward-forgejo-ssh in
        # bastion/networking.nix): git.bspwr.com:2222 → this VM's 2222.
        START_SSH_SERVER = true;
        SSH_DOMAIN = "git.bspwr.com";
        SSH_LISTEN_HOST = "0.0.0.0";
        SSH_LISTEN_PORT = 2222;
        SSH_PORT = 2222;
        # Post-quantum hybrid only (modules/ssh-crypto.nix for OpenSSH; Go's
        # SSH has no sntrup761).
        SSH_SERVER_KEY_EXCHANGES = "mlkem768x25519-sha256";
      };

      service.DISABLE_REGISTRATION = true;
      session.COOKIE_SECURE = true;
      ui.DEFAULT_THEME = "forgejo-dark";

      actions = {
        ENABLED = true;
        DEFAULT_ACTIONS_URL = "https://code.forgejo.org";
      };
    };
  };

  # HTTP UI/API + built-in git SSH
  networking.firewall.allowedTCPPorts = [ 3000 2222 ];
}
