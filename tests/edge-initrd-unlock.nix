# VM test of remote unlock through the relay (bastion/edge.nix, boot.initrd):
# bastion's initrd dials the relay on its own tunnel, finding it by name, and
# the cryptkey passphrase is entered over SSH from the relay. Run with
#   nix build -L --impure --expr 'let pkgs = (builtins.getFlake "git+file:///etc/nixos").inputs.nixpkgs.legacyPackages.x86_64-linux; in import /etc/nixos/tests/edge-initrd-unlock.nix { inherit pkgs; }'
{ pkgs }:
let
  lib = pkgs.lib;
  repo = ../.;
  real = import (repo + "/edge.nix") { inherit lib; };
  pass = "correct horse battery staple";

  # Throwaway keys, made at build time.
  keys = pkgs.runCommand "edge-initrd-test-keys" {
    nativeBuildInputs = [ pkgs.wireguard-tools pkgs.openssh ];
  } ''
    mkdir $out
    for n in relay home initrd standby; do
      wg genkey > $out/$n.key
      wg pubkey < $out/$n.key > $out/$n.pub
    done
    ssh-keygen -q -t ed25519 -N "" -f $out/host_key
    ssh-keygen -q -t ed25519 -N "" -f $out/client_key
  '';
  pub = n: lib.removeSuffix "\n" (builtins.readFile "${keys}/${n}.pub");

  edge = lib.recursiveUpdate real {
    enable = true;
    live = false;
    relay = { host = "relay"; hostname = "relay.test"; uplink = "eth1"; };
    tunnel = {
      relay.publicKey = pub "relay";
      home.publicKey = pub "home";
      initrd.publicKey = pub "initrd";
    };
    routing.uplink = "eth1";
    standby = {
      enable = true;
      host = "standby";
      hostname = "standby.test";
      uplink = "eth1";
      tunnel.relay.publicKey = pub "standby";
    };
  } // { forwards = [ ]; egressExcept = [ ]; };

  sopsStub = key: { lib, ... }: {
    options.sops.secrets = lib.mkOption {
      type = lib.types.attrsOf (lib.types.submodule ({ name, ... }: {
        freeformType = lib.types.attrs;
        options.path = lib.mkOption { default = "/etc/edge-test/${name}"; };
      }));
      default = { };
    };
    config.environment.etc."edge-test/wg-edge-private-key" = {
      source = key;
      mode = "0400";
      user = "systemd-network";
    };
  };
in
pkgs.testers.runNixOSTest ({ nodes, ... }: {
  name = "edge-initrd-unlock";

  nodes.relay = { ... }: {
    imports = [ (repo + "/modules/edge-relay.nix") (sopsStub "${keys}/relay.key") ];
    _module.args.edge = edge;
    virtualisation.vlans = [ 1 ];
    networking.useNetworkd = true;
    networking.useDHCP = false;
    networking.interfaces.eth1.ipv4.addresses = [{ address = "203.0.113.1"; prefixLength = 24; }];
    networking.firewall.allowedUDPPorts = [ 53 ];
    networking.firewall.checkReversePath = "loose";
    services.nginx.enable = true;
    # Stands in for public DNS: the initrd finds the relay by name.
    services.dnsmasq = {
      enable = true;
      resolveLocalQueries = false;
      settings = {
        interface = "eth1";
        bind-interfaces = true;
        no-resolv = true;
        address = [ "/relay.test/203.0.113.1" "/standby.test/203.0.113.3" ];
      };
    };
    environment.systemPackages = [ pkgs.wireguard-tools ];
    environment.etc."unlock/client_key" = { source = "${keys}/client_key"; mode = "0400"; };
  };

  # The standby relay: the initrd dials it too.
  nodes.standby = { ... }: {
    imports = [ (repo + "/modules/edge-relay.nix") (sopsStub "${keys}/standby.key") ];
    _module.args.edge = edge;
    virtualisation.vlans = [ 1 ];
    networking.useNetworkd = true;
    networking.useDHCP = false;
    networking.interfaces.eth1.ipv4.addresses = [{ address = "203.0.113.3"; prefixLength = 24; }];
    networking.firewall.checkReversePath = "loose";
    services.nginx.enable = true;
    environment.systemPackages = [ pkgs.wireguard-tools ];
    environment.etc."unlock/client_key" = { source = "${keys}/client_key"; mode = "0400"; };
  };

  nodes.machine = { config, ... }: {
    imports = [
      (repo + "/bastion/edge.nix")
      (repo + "/modules/initrd-ssh-lockdown.nix") # as on every host
      (sopsStub "${keys}/home.key")
    ];
    _module.args.edge = edge;
    virtualisation.vlans = [ 1 ];
    virtualisation.memorySize = 1536;
    virtualisation.emptyDiskImages = [ 64 ];
    networking.useNetworkd = true;
    networking.useDHCP = false;
    networking.interfaces.eth1.ipv4.addresses = [{ address = "203.0.113.2"; prefixLength = 24; }];
    networking.firewall.checkReversePath = "loose";
    environment.systemPackages = [ pkgs.kexec-tools pkgs.cryptsetup pkgs.wireguard-tools ];
    # bastion's systemd-boot installs initrd secrets; here the test appends
    # them itself (append-initrd-secrets), as the bootloader would.
    boot.loader.supportsInitrdSecrets = lib.mkOverride 5 true; # beats the VM's mkVMOverride
    # The running system finds the relay by name too (bastion: real DNS).
    networking.hosts."203.0.113.1" = [ "relay.test" ];
    networking.hosts."203.0.113.3" = [ "standby.test" ];

    specialisation.luks.configuration = {
      # Like bastion/boot.nix: a passphrase-unlocked LUKS device in the
      # systemd initrd, with SSH unlock on the network.
      boot.initrd.luks.devices = lib.mkVMOverride { cryptkey.device = "/dev/vdb"; };
      boot.initrd.network = {
        enable = true;
        ssh = {
          enable = true;
          port = 22;
          authorizedKeys = [ (builtins.readFile "${keys}/client_key.pub") ];
          hostKeys = [ "/etc/initrd-test/host_key" ];
        };
      };
      boot.initrd.availableKernelModules = [ "virtio_net" ];
      boot.initrd.systemd.network.networks."10-eth1" = {
        matchConfig.Name = "eth1";
        address = [ "203.0.113.2/24" ];
        dns = [ "203.0.113.1" ];
      };
    };
  };

  testScript = let
    luks = "${nodes.machine.system.build.toplevel}/specialisation/luks";
  in ''
    start_all()
    relay.wait_for_unit("dnsmasq.service")
    machine.wait_for_unit("multi-user.target")

    with subtest("prepare the encrypted device and the initrd's secrets"):
        machine.succeed(
            "printf %s '${pass}' | cryptsetup luksFormat -q --iter-time=1 /dev/vdb -",
            "install -D -m 0400 ${keys}/initrd.key /persist/etc/secrets/initrd/wg_initrd.key",
            "install -D -m 0400 ${keys}/host_key /etc/initrd-test/host_key",
            # What the bootloader does when installing: secrets go into a
            # copy of the initrd.
            "cp ${luks}/initrd /tmp/initrd && chmod u+w /tmp/initrd",
            "${luks}/append-initrd-secrets /tmp/initrd",
        )

    with subtest("boot the encrypted system; it stops at the passphrase"):
        machine.succeed('kexec --load ${luks}/kernel --initrd=/tmp/initrd --command-line="init=${luks}/init $(cat ${luks}/kernel-params)"')
        machine.execute("systemctl kexec >/dev/null 2>&1 &", check_return=False)
        machine.connected = False
        machine.wait_for_console_text("Please enter passphrase for disk cryptkey")

    ssh = "ssh -i /etc/unlock/client_key -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=5 root@${edge.tunnel.initrd.ip}"

    with subtest("the initrd dials the relay by name, and SSH reaches it"):
        relay.wait_until_succeeds("ping -c1 -W1 ${edge.tunnel.initrd.ip}", timeout=90)
        relay.succeed("wg show wg-edge latest-handshakes | grep -q '${pub "initrd"}'")


    with subtest("the standby relay reaches the initrd too"):
        standby.wait_until_succeeds("ping -c1 -W1 ${edge.tunnel.initrd.ip}", timeout=90)
        standby.succeed("wg show wg-edge2 latest-handshakes | grep -q '${pub "initrd"}'")


    with subtest("the passphrase entered over SSH unlocks it"):
        # Asking for a shell command gets the passphrase prompt anyway
        # (modules/initrd-ssh-lockdown.nix): the command never runs.
        out = relay.succeed(f"printf '%s\\n' '${pass}' | timeout 60 {ssh} -tt 'echo initrd-shell-marker' 2>&1 || true")
        assert "initrd-shell-marker" not in out, out
        machine.connect()
        machine.wait_for_unit("multi-user.target")
        machine.succeed('test "$(readlink -f /run/current-system)" = "$(readlink -f ${luks})"')
        machine.succeed("test -e /dev/mapper/cryptkey")

    with subtest("the real system has wg-edge, not the initrd's tunnel"):
        machine.fail("ip link show ${edge.tunnel.initrd.interface}")
        machine.wait_until_succeeds("ping -c1 -W1 ${edge.tunnel.relay.ip}", timeout=60)
  '';
})
