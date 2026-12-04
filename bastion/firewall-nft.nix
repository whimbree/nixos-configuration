{ config, lib, observability, edge, ... }:
# bastion's firewall as one nftables table, translated 1:1 from the iptables
# rules in networking.nix and edge.nix (checked against an iptables-save of
# 2026-12-04), built from the same data: the VM registry, edge.nix,
# observability.nix. Only with homelab.nftables (modules/nftables.nix); the
# iptables rules stay for bastion without it.
#
# In nftables an accept only ends this table's chain: another table can still
# drop the packet. So where iptables accepted for good (NFS from the VMs
# before the NixOS firewall saw it), the NixOS firewall must accept too.
#
# Not carried over: iptables also dropped IPv6 forwarded from the VM links;
# bastion has IPv6 off (networking.enableIPv6), so none is forwarded.
let
  vmLib = import ./lib/vm-lib.nix { inherit lib; };
  vm = name: (vmLib.getVM name).ip;
  vmSubnet = edge.vmSubnet;
  inherit (edge) gateway tunnel routing;
  standby = edge.standby;
  uplink = routing.uplink;
  lanNet = "192.168.69.0/24";

  # The edge tunnels (the standby's when on).
  tunnels = [ tunnel.interface ] ++ lib.optional standby.enable standby.tunnel.interface;
  ifset = l: "{ ${lib.concatMapStringsSep ", " (i: ''"${i}"'') l} }";
  ipset = l: "{ ${lib.concatStringsSep ", " l} }";

  # Every VM link (vmTNN) and the one source address that belongs on it.
  maxTiers = 4;
  maxVMsPerTier = 20;
  vmLinks = lib.flatten (map (tier: map (n:
    ''"vm${toString (tier * 100 + n)}" . 10.0.${toString tier}.${toString n}''
  ) (lib.genList (i: i) maxVMsPerTier)) (lib.genList (i: i) maxTiers));

  nfsClients = map (v: v.ip) (lib.attrValues (lib.filterAttrs (_: v: v.nfsClient) vmLib.getAllVMs));
  otlp = toString observability.ports.otlpGrpc;

  # Port forwards (the forward-* services): from the home network to an
  # address of bastion's, or to any address of bastion's.
  autostart = name: (vmLib.getVM name).autostart;
  fwd = proto: port: ip: to: { inherit proto port ip to; };
  lanForwards = [
    (fwd "tcp" "80" gateway.ip "80")
    (fwd "tcp" "443" gateway.ip "443")
  ] ++ lib.optionals (autostart "webrtc") [
    (fwd "udp" "3478" (vm "webrtc") "3478")
    (fwd "tcp" "3478" (vm "webrtc") "3478")
    (fwd "tcp" "5349" (vm "webrtc") "5349")
    (fwd "udp" "5349" (vm "webrtc") "5349")
    (fwd "udp" "50000-51999" (vm "webrtc") null)
    (fwd "tcp" "7881" (vm "webrtc") "7881")
    (fwd "udp" "52000-53999" (vm "webrtc") null)
  ];
  localForwards = [
    (fwd "tcp" "18089" (vm "airvpn-switzerland") "46279") # Monero RPC
    (fwd "tcp" "5151" (vm "airvpn-sweden") "1080") # SOCKS
    (fwd "tcp" "5252" (vm "airvpn-switzerland") "1080")
    (fwd "tcp" "4949" (vm "airvpn-usa") "1080")
  ] ++ lib.optional (autostart "forgejo") (fwd "tcp" "2222" (vm "forgejo") "2222");
  dnat = f: "${f.proto} dport ${f.port} dnat to ${f.ip}${lib.optionalString (f.to != null) ":${f.to}"}";
  # Both directions of a forwarded connection (the forward-* services' rules).
  fwdAccept = f: let p = if f.to != null then f.to else f.port; in ''
    ip daddr ${f.ip} ${f.proto} dport ${p} accept
    ip saddr ${f.ip} ${f.proto} sport ${p} accept
  '';

  # edge.forwards writes ranges the iptables way (a:b).
  edgePort = f: builtins.replaceStrings [ ":" ] [ "-" ] (if f.to != null then f.to else f.port);
  setMark = m: "ct mark set ct mark and 0xffffff00 or ${m}";
in {
  config = lib.mkIf config.networking.nftables.enable {
    # NFS from the VMs that use it (the iptables vm-input accepted it ahead of
    # the NixOS firewall; here both must).
    networking.firewall.extraInputRules = ''
      ip saddr ${ipset nfsClients} tcp dport 2049 accept
    '';

    networking.nftables.tables.bastion = {
      family = "ip";
      content = ''
        set vm_links {
          type ifname . ipv4_addr
          elements = { ${lib.concatStringsSep ", " vmLinks} }
        }

        # Anti-spoofing, before NAT and routing: each VM link carries only
        # its VM's address. Logged as "vm-spoof:".
        chain raw-prerouting {
          type filter hook prerouting priority raw; policy accept;
          iifname "vm*" iifname . ip saddr @vm_links accept
          iifname "vm*" limit rate 6/minute log prefix "vm-spoof: "
          iifname "vm*" drop
        }

        # Edge: mark each new connection by where it came in, and give its
        # other packets that mark, so replies leave the way they came. Not on
        # packets from the tunnel (they go on to the VMs by the main table).
        chain mangle-prerouting {
          type filter hook prerouting priority mangle; policy accept;
          iifname "${tunnel.interface}" ct state new ${setMark routing.mark}
          iifname "${uplink}" ct state new ${setMark routing.homeMark}
          ${lib.optionalString standby.enable ''
            iifname "${standby.tunnel.interface}" ct state new ${setMark standby.routing.mark}
            iifname "${standby.tunnel.interface}" return
          ''}
          iifname != "${tunnel.interface}" meta mark set ct mark and 0xff
        }

        chain nat-prerouting {
          type nat hook prerouting priority dstnat; policy accept;
          # Tailnet devices reach the sites at bastion's tailnet address.
          iifname "tailscale0" ip daddr ${tunnel.home.tailnetIp} tcp dport { 80, 443 } dnat to ${gateway.ip}
          ${lib.concatMapStrings (f: "fib daddr type local ${dnat f}\n") localForwards}
          ${lib.concatMapStrings (f: "iifname \"${uplink}\" ip saddr ${lanNet} ${dnat f}\n") lanForwards}
        }

        chain nat-postrouting {
          type nat hook postrouting priority srcnat; policy accept;
          ip saddr ${vmSubnet} oifname "${uplink}" masquerade
        }

        # What the relay may reach: nothing on bastion itself beyond ping;
        # what the VMs may open on bastion: replies, and NFS for its clients.
        chain input {
          type filter hook input priority filter - 1; policy accept;
          iifname ${ifset tunnels} ct state established,related accept
          iifname ${ifset tunnels} icmp type echo-request accept
          iifname ${ifset tunnels} drop
          ip saddr ${vmSubnet} ct state established,related accept
          ip saddr ${ipset nfsClients} tcp dport 2049 accept
          ip saddr ${vmSubnet} drop
        }

        chain edge-forward {
          ct state established,related accept
          ip saddr ${tunnel.relay.ip} ip daddr ${gateway.ip} oifname "${gateway.interface}" tcp dport ${toString gateway.proxyPort} accept
          ${lib.optionalString standby.enable ''
            ip saddr ${standby.tunnel.relay.ip} ip daddr ${gateway.ip} oifname "${gateway.interface}" tcp dport ${toString gateway.proxyPort} accept
          ''}
          ${lib.concatMapStrings (f: "ip daddr ${f.ip} ${f.proto} dport ${edgePort f} accept\n") edge.forwards}
          drop
        }

        chain edge-no-leak {
          ip saddr ${ipset edge.egressExcept} return
          ip daddr { 10.0.0.0/8, 172.16.0.0/12, 192.168.0.0/16, 100.64.0.0/10 } return
          reject with icmp type net-unreachable
        }

        # In the order the iptables FORWARD chain had.
        chain forward {
          type filter hook forward priority filter; policy drop;
          iifname "tailscale0" ip daddr ${gateway.ip} oifname "${gateway.interface}" tcp dport { 80, 443 } accept
          ${lib.optionalString edge.live ''
            ip saddr ${vmSubnet} oifname "${uplink}" ct state new jump edge-no-leak
            ip saddr ${ipset edge.egressExcept} oifname ${ifset tunnels} drop
            ip saddr ${vmSubnet} oifname ${ifset tunnels} accept
          ''}
          iifname ${ifset tunnels} jump edge-forward
          # Tailscale (its ts-forward chain).
          iifname "tailscale0" accept
          ip saddr 100.64.0.0/10 oifname "tailscale0" drop
          oifname "tailscale0" accept
          # OTLP to observability: only the registry's producers.
          ip saddr ${ipset observability.producers.directMicrovmIps} ip daddr ${observability.vm.ip} tcp dport ${otlp} accept
          ip saddr ${vmSubnet} ip daddr ${observability.vm.ip} tcp dport ${otlp} drop
          # webrtc to fluxer (LiveKit webhooks).
          ip saddr ${vm "webrtc"} ip daddr ${vm "fluxer"} tcp dport 8080 accept
          ${lib.optionalString (vmLib.getAllVMs ? forgejo-runner) ''
            ip saddr ${vm "forgejo-runner"} ip daddr ${vm "forgejo"} tcp dport 3000 accept
          ''}
          # Tier 0 (the gateway) and every VM.
          ip saddr ${vmSubnet} ip daddr 10.0.0.0/24 accept
          ip saddr 10.0.0.0/24 ip daddr ${vmSubnet} accept
          ct state established,related accept
          ip daddr 192.168.0.0/16 drop
          ip saddr ${vmSubnet} oifname "${uplink}" accept
          ip saddr ${vmSubnet} ip daddr ${vmSubnet} drop
          # The port forwards.
          ${lib.concatMapStrings fwdAccept (localForwards ++ lanForwards)}
        }
      '';
    };
  };
}
