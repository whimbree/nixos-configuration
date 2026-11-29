# VM test of the public edge relay (edge.nix, modules/edge-relay.nix,
# bastion/edge.nix) with the real modules and test addresses. Run before
# deploying relay changes:
#   nix build -L --impure --expr 'let pkgs = (builtins.getFlake "git+file:///etc/nixos").inputs.nixpkgs.legacyPackages.x86_64-linux; in import /etc/nixos/tests/edge-relay.nix { inherit pkgs; live = true; }'
# (and live = false). Takes about a minute per run.
{ pkgs, live ? true }:
let
  lib = pkgs.lib;
  repo = ../.;
  real = import (repo + "/edge.nix") { inherit lib; };

  # Throwaway tunnel keys, made at build time.
  keys = pkgs.runCommand "edge-test-keys" { nativeBuildInputs = [ pkgs.wireguard-tools ]; } ''
    mkdir $out
    for n in relay home; do
      wg genkey > $out/$n.key
      wg pubkey < $out/$n.key > $out/$n.pub
    done
  '';

  # The real edge.nix with test addresses: client 203.0.113.10 on the
  # "internet", relay 203.0.113.1, house 198.51.100.2 behind an ISP router.
  edge = lib.recursiveUpdate real {
    enable = true;
    inherit live;
    domains = [ "test.example" ];
    relay = { host = "relay"; hostname = "relay.test"; uplink = "eth1"; };
    tunnel = {
      relay.publicKey = lib.removeSuffix "\n" (builtins.readFile "${keys}/relay.pub");
      home.publicKey = lib.removeSuffix "\n" (builtins.readFile "${keys}/home.pub");
      initrd.publicKey = null; # covered by tests/edge-initrd-unlock.nix
    };
    gateway = { ip = "10.0.0.1"; interface = "eth2"; };
    routing.uplink = "eth1";
  } // {
    forwards = [
      { proto = "tcp"; port = "2222"; ip = "10.0.1.5"; to = null; }
      { proto = "tcp"; port = "18089"; ip = "10.0.1.5"; to = "46279"; }
      { proto = "udp"; port = "3478"; ip = "10.0.1.5"; to = null; }
      { proto = "udp"; port = "50000:50010"; ip = "10.0.1.5"; to = null; }
    ];
    # 10.0.1.4 stands in for the AirVPN VMs.
    egressExcept = [ "10.0.1.4" ];
  };

  # sops-nix stand-in: same option shape, keys from the throwaway set above.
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

  cert = pkgs.runCommand "test-cert" { nativeBuildInputs = [ pkgs.openssl ]; } ''
    mkdir $out
    openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj /CN=test.example \
      -addext subjectAltName=DNS:test.example,DNS:relay.local \
      -keyout $out/key.pem -out $out/cert.pem
  '';

  # Echoes the peer address it sees, over TCP or UDP.
  echoPeer = proto: port: {
    wantedBy = [ "multi-user.target" ];
    serviceConfig.ExecStart = "${pkgs.socat}/bin/socat ${
      if proto == "tcp" then "TCP-LISTEN:${port},fork,reuseaddr" else "UDP-RECVFROM:${port},fork"
    } SYSTEM:'echo $SOCAT_PEERADDR'";
  };

  common = { networking.useNetworkd = true; networking.useDHCP = false; };
in
pkgs.testers.runNixOSTest {
  name = "edge-relay-${if live then "live" else "enabled"}";

  nodes = {
    client = { ... }: {
      imports = [ common ];
      virtualisation.vlans = [ 1 ];
      networking.interfaces.eth1.ipv4.addresses = [{ address = "203.0.113.10"; prefixLength = 24; }];
      networking.interfaces.eth1.ipv4.routes = [{ address = "198.51.100.0"; prefixLength = 24; via = "203.0.113.254"; }];
      networking.firewall.enable = false;
      environment.systemPackages = [ pkgs.socat pkgs.curl ];
      # Shows the address an outbound connection from the house arrives from.
      systemd.services.whoami = echoPeer "tcp" "8000";
    };

    isp = { ... }: {
      imports = [ common ];
      virtualisation.vlans = [ 1 3 ];
      networking.interfaces.eth1.ipv4.addresses = [{ address = "203.0.113.254"; prefixLength = 24; }];
      networking.interfaces.eth2.ipv4.addresses = [{ address = "198.51.100.1"; prefixLength = 24; }];
      networking.firewall.enable = false;
      boot.kernel.sysctl."net.ipv4.ip_forward" = 1;
    };

    relay = { ... }: {
      imports = [ common (repo + "/modules/edge-relay.nix") (sopsStub "${keys}/relay.key") ];
      _module.args.edge = edge;
      virtualisation.vlans = [ 1 ];
      networking.interfaces.eth1.ipv4.addresses = [{ address = "203.0.113.1"; prefixLength = 24; }];
      networking.interfaces.eth1.ipv4.routes = [{ address = "198.51.100.0"; prefixLength = 24; via = "203.0.113.254"; }];
      networking.firewall.allowedTCPPorts = [ 80 443 ];
      networking.firewall.checkReversePath = "loose";
      boot.kernel.sysctl."net.ipv4.ip_forward" = 1;
      environment.systemPackages = [ pkgs.wireguard-tools pkgs.socat pkgs.curl ];
      services.nginx = {
        enable = true;
        virtualHosts."relay.local" = {
          onlySSL = true;
          sslCertificate = "${cert}/cert.pem";
          sslCertificateKey = "${cert}/key.pem";
          locations."/".return = "200 'relay-local'";
        };
      };
    };

    home = { ... }: {
      imports = [ common (repo + "/bastion/edge.nix") (sopsStub "${keys}/home.key") ];
      _module.args.edge = edge;
      virtualisation.vlans = [ 3 2 ];
      networking.interfaces.eth1.ipv4.addresses = [{ address = "198.51.100.2"; prefixLength = 24; }];
      networking.interfaces.eth2.ipv4.addresses = [{ address = "10.0.0.254"; prefixLength = 20; }];
      networking.defaultGateway = { address = "198.51.100.1"; interface = "eth1"; };
      networking.firewall.checkReversePath = "loose";
      # The tunnel endpoint is a name (edge.relay.hostname).
      networking.hosts."203.0.113.1" = [ "relay.test" ];
      boot.kernel.sysctl."net.ipv4.ip_forward" = 1;
      environment.systemPackages = [ pkgs.wireguard-tools pkgs.iproute2 ];
      # The parts of bastion/networking.nix that matter here: VMs masqueraded
      # out of the house, FORWARD default drop, and the house's own DNAT of
      # 2222 (as forward-forgejo-ssh does today).
      networking.firewall.extraCommands = ''
        iptables -t nat -F PREROUTING
        iptables -t nat -F POSTROUTING
        iptables -F FORWARD
        iptables -P FORWARD DROP
        iptables -t nat -A POSTROUTING -s 10.0.0.0/20 -o eth1 -j MASQUERADE
        iptables -I FORWARD -m state --state ESTABLISHED,RELATED -j ACCEPT
        iptables -A FORWARD -s 10.0.0.0/20 -o eth1 -j ACCEPT
        iptables -t nat -A PREROUTING -i eth1 -p tcp --dport 2222 -j DNAT --to-destination 10.0.1.5:2222
        iptables -I FORWARD -p tcp -d 10.0.1.5 --dport 2222 -j ACCEPT
        iptables -A FORWARD -s 10.0.0.0/20 -d 10.0.0.0/20 -j DROP
      '';
    };

    gateway = { ... }: {
      imports = [ common ];
      virtualisation.vlans = [ 2 ];
      networking.interfaces.eth1.ipv4.addresses = [{ address = "10.0.0.1"; prefixLength = 20; }];
      networking.defaultGateway = { address = "10.0.0.254"; interface = "eth1"; };
      networking.firewall.allowedTCPPorts = [ 443 8443 ];
      services.nginx = {
        enable = true;
        # Same listeners and real-IP handling as bastion/hosts/t0/gateway.nix.
        defaultListen = [
          { addr = "0.0.0.0"; port = 443; ssl = true; }
          { addr = "0.0.0.0"; port = 8443; ssl = true; proxyProtocol = true; }
        ];
        commonHttpConfig = ''
          set_real_ip_from ${edge.tunnel.relay.ip};
          real_ip_header proxy_protocol;
        '';
        virtualHosts."test.example" = {
          onlySSL = true;
          sslCertificate = "${cert}/cert.pem";
          sslCertificateKey = "${cert}/key.pem";
          locations."/".return = "200 'client=$remote_addr'";
        };
      };
    };

    webrtc = { ... }: {
      imports = [ common ];
      virtualisation.vlans = [ 2 ];
      # 10.0.1.4: a second address, standing in for an AirVPN VM.
      networking.interfaces.eth1.ipv4.addresses = [
        { address = "10.0.1.5"; prefixLength = 20; }
        { address = "10.0.1.4"; prefixLength = 20; }
      ];
      networking.defaultGateway = { address = "10.0.0.254"; interface = "eth1"; };
      networking.firewall.enable = false;
      environment.systemPackages = [ pkgs.socat pkgs.curl ];
      systemd.services.ssh-like = echoPeer "tcp" "2222";
      systemd.services.monero-like = echoPeer "tcp" "46279";
      systemd.services.turn-like = echoPeer "udp" "3478";
      systemd.services.media-like = echoPeer "udp" "50005";
      systemd.services.not-forwarded = echoPeer "tcp" "9999";
    };
  };

  testScript = ''
    start_all()
    for m in [client, isp, relay, home, gateway, webrtc]:
        m.wait_for_unit("multi-user.target")
    relay.wait_for_unit("nginx.service")
    gateway.wait_for_unit("nginx.service")

    with subtest("tunnel handshake"):
        home.wait_until_succeeds("ping -c1 -W1 ${edge.tunnel.relay.ip}", timeout=60)
        home.succeed("wg show wg-edge latest-handshakes | awk '{exit !($2 > 0)}'")

    with subtest("the endpoint refresh follows the relay's name"):
        home.succeed("wg set wg-edge peer $(wg show wg-edge peers) endpoint 192.0.2.99:41820")
        home.succeed("systemctl start edge-endpoint-refresh.service")
        home.succeed("wg show wg-edge endpoints | grep -q 203.0.113.1:41820")

    with subtest("relayed HTTPS carries the visitor's address to the gateway"):
        out = client.succeed("curl -sk --resolve test.example:443:203.0.113.1 https://test.example/")
        assert out == "client=203.0.113.10", out

    with subtest("other TLS names stay on the relay"):
        out = client.succeed("curl -sk --resolve relay.local:443:203.0.113.1 https://relay.local/")
        assert out == "relay-local", out

    with subtest("forwarded TCP keeps the client address"):
        out = client.succeed("socat -T5 - TCP:203.0.113.1:2222 </dev/null").strip()
        assert out == "203.0.113.10", out

    with subtest("forwarded TCP with port translation (18089 -> 46279)"):
        out = client.succeed("socat -T5 - TCP:203.0.113.1:18089 </dev/null").strip()
        assert out == "203.0.113.10", out

    with subtest("forwarded UDP, single port and range"):
        out = client.succeed("echo x | socat -T5 - UDP:203.0.113.1:3478").split()[0]
        assert out == "203.0.113.10", out
        out = client.succeed("echo x | socat -T5 - UDP:203.0.113.1:50005").split()[0]
        assert out == "203.0.113.10", out

    with subtest("the house path still works alongside"):
        out = client.succeed("socat -T5 - TCP:198.51.100.2:2222 </dev/null").strip()
        assert out == "203.0.113.10", out

    with subtest("the relay's own connections to its public address are forwarded too"):
        out = relay.succeed("socat -T5 - TCP:203.0.113.1:2222,connect-timeout=3 </dev/null").strip()
        assert out == "203.0.113.1", out

    with subtest("the relay reaches nothing else at home"):
        relay.fail("socat -T3 - TCP:10.0.1.5:9999,connect-timeout=3 </dev/null")
        relay.fail("socat -T3 - TCP:10.0.0.1:443,connect-timeout=3 </dev/null")
        relay.fail("socat -T3 - TCP:${edge.tunnel.home.ip}:22,connect-timeout=3 </dev/null")
        relay.succeed("ping -c1 -W2 ${edge.tunnel.home.ip}")
        client.fail("socat -T3 - TCP:203.0.113.1:9999,connect-timeout=3 </dev/null")

    with subtest("a VM's outbound address (on no list: the relay once live)"):
        out = webrtc.succeed("socat -T5 - TCP:203.0.113.10:8000 </dev/null").strip()
        expected = "${if live then "203.0.113.1" else "198.51.100.2"}"
        assert out == expected, f"{out} != {expected}"

    with subtest("an excepted VM keeps the house address"):
        out = webrtc.succeed("socat -T5 - TCP:203.0.113.10:8000,bind=10.0.1.4 </dev/null").strip()
        assert out == "198.51.100.2", out

    with subtest("a VM's local traffic stays local"):
        out = webrtc.succeed("curl -sk --resolve test.example:443:10.0.0.1 https://test.example/")
        assert out == "client=10.0.1.5", out
  '';
}
