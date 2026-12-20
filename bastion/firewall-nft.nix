{ config, lib, observability, edge, self, ... }:
# bastion's firewall: one nftables table, built from the VM registry,
# edge.nix and observability.nix. Only with homelab.nftables
# (modules/nftables.nix); without it, networking.nix and edge.nix keep their
# iptables rules.
#
# Forwarded traffic is sorted by where it comes from (chain forward), and
# each source has its own short chain. Replies are accepted first, so the
# rest is only about new connections. The NixOS firewall (table nixos-fw)
# handles what reaches bastion itself; an accept here doesn't end it there,
# hence NFS for the VMs in both.
#
# Behaviour: that of the iptables rules (iptables-save, 2026-12-04), checked
# with scripts/firewall-acceptance.sh. Not carried over: dropping IPv6
# forwarded from the VM links (bastion has IPv6 off).
let
  vmLib = import ./lib/vm-lib.nix { inherit lib; };
  vm = name: (vmLib.getVM name).ip;
  autostart = name: (vmLib.getVM name).autostart;
  inherit (edge) gateway tunnel routing standby;
  uplink = routing.uplink; # bastion's link to the house
  houseNet = "192.168.69.0/24";
  vms = edge.vmSubnet;
  tier0 = "10.0.0.0/24"; # the gateway's tier

  # Tightening (step 5b): false = rules that would block only log
  # ("fw-tighten:" in journalctl -k) and let through; true = they block.
  enforce = true;
  # What a tightened rule does with a new connection it doesn't allow.
  tighten = what: ''
    ct state new limit rate 10/minute log prefix "fw-tighten: ${what}: "
    ${if enforce then "drop" else "accept"} comment "${what}: not allowed${lib.optionalString (!enforce) " (observing: logged, let through)"}"
  '';

  # The gateway's backends, from its own configuration: every proxyPass and
  # Anubis target that is a VM (http://10.0.T.N:PORT).
  gatewayCfg = self.nixosConfigurations.gateway.config;
  backendUrls = lib.concatMap (v: map (l: l.proxyPass) (lib.attrValues v.locations))
      (lib.attrValues gatewayCfg.services.nginx.virtualHosts)
    ++ lib.mapAttrsToList (_: i: i.settings.TARGET or null) gatewayCfg.services.anubis.instances;
  gatewayBackends = lib.unique (lib.concatMap (u:
    let m = if u == null then null else builtins.match "https?://(10\\.0\\.[0-9]+\\.[0-9]+):([0-9]+).*" u;
    in lib.optional (m != null) "${builtins.elemAt m 0} . ${builtins.elemAt m 1}") backendUrls);

  tunnels = [ tunnel.interface ] ++ lib.optional standby.enable standby.tunnel.interface;
  relays = [ tunnel.relay.ip ] ++ lib.optional standby.enable standby.tunnel.relay.ip;
  nfsClients = map (v: v.ip) (lib.attrValues (lib.filterAttrs (_: v: v.nfsClient) vmLib.getAllVMs));

  # nftables syntax helpers.
  set = l: "{ ${lib.concatStringsSep ", " l} }";
  names = l: set (map (i: ''"${i}"'') l);
  lines = lib.concatStringsSep "\n";

  # Port forwards: protocol, port on bastion, target VM, port there (null:
  # the same), and what it's for.
  fwd = proto: port: name: to: what: { inherit proto port name to what; ip = vm name; };
  # To any of bastion's own addresses (home network, tailnet).
  localForwards = [
    (fwd "tcp" "4949" "airvpn-usa" "1080" "SOCKS through AirVPN USA")
    (fwd "tcp" "5151" "airvpn-sweden" "1080" "SOCKS through AirVPN Sweden")
    (fwd "tcp" "5252" "airvpn-switzerland" "1080" "SOCKS through AirVPN Switzerland")
    (fwd "tcp" "18089" "airvpn-switzerland" "46279" "Monero RPC")
  ] ++ lib.optional (autostart "forgejo")
    (fwd "tcp" "2222" "forgejo" "2222" "git over SSH");
  # From the home network to bastion: the sites and calls, as from outside.
  houseForwards = [
    (fwd "tcp" "80" "gateway" "80" "sites (http)")
    (fwd "tcp" "443" "gateway" "443" "sites (https)")
  ] ++ lib.optionals (autostart "webrtc") [
    (fwd "udp" "3478" "webrtc" "3478" "TURN")
    (fwd "tcp" "3478" "webrtc" "3478" "TURN")
    (fwd "tcp" "5349" "webrtc" "5349" "TURN over TLS")
    (fwd "udp" "5349" "webrtc" "5349" "TURN over DTLS")
    (fwd "udp" "50000-51999" "webrtc" null "TURN relay ports")
    (fwd "tcp" "7881" "webrtc" "7881" "LiveKit ICE over TCP")
    (fwd "udp" "52000-53999" "webrtc" null "LiveKit media")
  ];
  # Tailscale to the VPN exit nodes, from home (bastion/modules/vpn-exit.nix):
  # their own port, read from their configuration.
  vpnExitForwards = lib.concatMap (n:
    let c = self.nixosConfigurations.${n}.config.homelab;
    in lib.optional (c.vpnExit.enable or false)
      (fwd "udp" (toString c.vpnExit.port) n null "Tailscale to ${n}'s exit node"))
    (lib.attrNames (lib.filterAttrs (_: v: lib.elem v.ip edge.egressExcept) vmLib.getAllVMs));
  target = f: "${f.ip}${lib.optionalString (f.to != null) ":${f.to}"}";
  portThere = f: if f.to != null then f.to else f.port;
  dnatRule = match: f: ''${match} ${f.proto} dport ${f.port} dnat to ${target f} comment "${f.what}"'';
  allowRule = f: ''ip daddr ${f.ip} ${f.proto} dport ${portThere f} accept comment "${f.what}"'';
  # edge.forwards, which the relays send through the tunnel (ranges a:b).
  edgePort = f: builtins.replaceStrings [ ":" ] [ "-" ] (if f.to != null then f.to else f.port);

  # Edge marks: which way a connection came in, so replies leave that way.
  setMark = m: "ct mark set ct mark and 0xffffff00 or ${m}";
in {
  config = lib.mkIf config.networking.nftables.enable {
    # NFS from the VMs that use it: also in the NixOS firewall, see above.
    networking.firewall.extraInputRules = ''
      ip saddr ${set nfsClients} tcp dport 2049 accept comment "NFS for the VMs that use it"
    '';

    networking.nftables.tables.bastion = {
      family = "ip";
      content = ''
        # Each VM link carries only its own VM's address.
        set vm_links {
          type ifname . ipv4_addr
          elements = { ${lib.concatStringsSep ", " (lib.mapAttrsToList (_: v: ''"${v.interfaceID}" . ${v.ip}'') vmLib.getAllVMs)} }
        }
        set nfs_clients { type ipv4_addr; elements = ${set nfsClients} }
        set otlp_producers { type ipv4_addr; elements = ${set observability.producers.directMicrovmIps} }
        set vpn_vms { type ipv4_addr; elements = ${set edge.egressExcept} }
        # What the gateway's nginx and Anubis proxy to (from its configuration).
        set gateway_backends { type ipv4_addr . inet_service; elements = ${set gatewayBackends} }

        # ---- Before routing ----

        chain raw-prerouting {
          type filter hook prerouting priority raw; policy accept;
          iifname "vm*" iifname . ip saddr @vm_links accept
          iifname "vm*" limit rate 6/minute log prefix "vm-spoof: "
          iifname "vm*" drop comment "a VM sending from an address not its own"
        }

        chain mangle-prerouting {
          type filter hook prerouting priority mangle; policy accept;
          iifname "${tunnel.interface}" ct state new ${setMark routing.mark} comment "came in through the relay"
          iifname "${uplink}" ct state new ${setMark routing.homeMark} comment "came in through the house"
          ${lib.optionalString standby.enable ''
            iifname "${standby.tunnel.interface}" ct state new ${setMark standby.routing.mark} comment "came in through the standby relay"
            iifname "${standby.tunnel.interface}" return
          ''}
          iifname != "${tunnel.interface}" meta mark set ct mark and 0xff comment "replies follow their connection's mark"
        }

        chain nat-prerouting {
          type nat hook prerouting priority dstnat; policy accept;
          iifname "tailscale0" ip daddr ${tunnel.home.tailnetIp} tcp dport { 80, 443 } dnat to ${gateway.ip} comment "the sites, from the tailnet"
          iifname "tailscale0" ip daddr ${tunnel.home.tailnetIp} udp dport 443 dnat to ${gateway.ip} comment "the sites over HTTP/3, from the tailnet"
          ${lines (map (dnatRule "fib daddr type local") localForwards)}
          ${lines (map (dnatRule ''iifname "${uplink}" ip saddr ${houseNet}'') (houseForwards ++ vpnExitForwards))}
        }

        chain nat-postrouting {
          type nat hook postrouting priority srcnat; policy accept;
          ip saddr ${vms} oifname "${uplink}" masquerade comment "VMs out through the house"
        }

        # ---- To bastion itself (ahead of the NixOS firewall) ----

        chain input {
          type filter hook input priority filter - 1; policy accept;
          iifname ${names tunnels} jump input-from-relay
          ip saddr ${vms} jump input-from-vms
        }

        chain input-from-relay {
          ct state established,related accept
          icmp type echo-request accept
          drop comment "the relays get nothing on bastion but ping"
        }

        chain input-from-vms {
          ct state established,related accept
          ip saddr @nfs_clients tcp dport 2049 accept comment "NFS"
          ip saddr ${gateway.ip} tcp dport ${toString config.services.gatus.settings.web.port} accept comment "status.bspwr.com (internal gatus)"
          drop comment "nothing else on bastion"
        }

        # ---- Through bastion ----

        chain forward {
          type filter hook forward priority filter; policy drop;
          ct state established,related accept comment "replies"
          iifname "tailscale0" jump from-tailnet
          iifname ${names tunnels} jump from-relay
          # After the relays (which get nothing beyond their own chain).
          # VMs would reach the tailnet as bastion (tag:bastion in the ACLs).
          ip saddr ${vms} oifname "tailscale0" jump vm-to-tailnet
          oifname "tailscale0" accept comment "to the tailnet (masqueraded as bastion)"
          iifname "${uplink}" jump from-house
          ip saddr ${vms} jump from-vms
        }

        chain from-tailnet {
          ct status dnat accept comment "the sites and the forwards (rewritten in nat-prerouting)"
          oifname "${uplink}" ip daddr != { 10.0.0.0/8, 172.16.0.0/12, 192.168.0.0/16, 100.64.0.0/10, 169.254.0.0/16 } accept comment "bastion as exit node: the internet, never the home network or the VMs"
          ip daddr ${vm "webrtc"} udp dport 52000-53999 accept comment "LiveKit media from the tailnet (subnet route, bastion/tailscale.nix)"
          ip daddr ${vm "webrtc"} tcp dport 7881 accept comment "LiveKit ICE over TCP from the tailnet"
          ${tighten "from-tailnet"}
        }

        chain from-relay {
          ip saddr ${vms} drop comment "the relays cannot speak for the VMs"
          ip saddr ${set relays} ip daddr ${gateway.ip} oifname "${gateway.interface}" tcp dport ${toString gateway.proxyPort} accept comment "the sites"
          ${lines (lib.unique (map (f: "ip daddr ${f.ip} ${f.proto} dport ${edgePort f} accept") edge.forwards))}
          drop comment "nothing else from the relays"
        }

        chain from-house {
          ${lines (map allowRule (localForwards ++ houseForwards ++ vpnExitForwards))}
        }

        chain from-vms {
          ${lib.optionalString edge.live ''
            oifname "${uplink}" ct state new jump no-leak
            ip saddr @vpn_vms oifname ${names tunnels} drop comment "the AirVPN VMs never use the relay"
            oifname ${names tunnels} accept comment "out to the internet through the relay"
          ''}
          ip saddr @otlp_producers ip daddr ${observability.vm.ip} tcp dport ${toString observability.ports.otlpGrpc} accept comment "telemetry"
          ip daddr ${observability.vm.ip} tcp dport ${toString observability.ports.otlpGrpc} drop comment "telemetry: only the registry's producers"
          ip saddr ${vm "webrtc"} ip daddr ${vm "fluxer"} tcp dport 8080 accept comment "LiveKit webhooks"
          ${lib.optionalString (vmLib.getAllVMs ? forgejo-runner) ''
            ip saddr ${vm "forgejo-runner"} ip daddr ${vm "forgejo"} tcp dport 3000 accept comment "forgejo actions"
          ''}
          ip saddr ${vm "nextcloud"} ip daddr ${gateway.ip} tcp dport 443 accept comment "nextcloud and collabora by their names, straight to the gateway"
          ip saddr ${vm "observability"} ip daddr ${gateway.ip} tcp dport ${toString gateway.viaNodePort} accept comment "observability.bspwr.com from the tailnet, passed through"
          ip daddr ${tier0} jump vm-to-gateway
          ip saddr ${tier0} ip daddr . tcp dport @gateway_backends accept comment "the gateway to the backends it proxies"
          ip saddr ${tier0} ip daddr ${vms} jump gateway-to-vm
          ip daddr 192.168.0.0/16 drop comment "never the home network"
          oifname "${uplink}" accept comment "out through the house (only the AirVPN VMs, see no-leak)"
          drop comment "VM to VM: only through the gateway"
        }

        chain vm-to-gateway {
          ${tighten "vm-to-gateway"}
        }

        chain gateway-to-vm {
          ${tighten "gateway-to-vm"}
        }

        chain vm-to-tailnet {
          ${tighten "vm-to-tailnet"}
        }

        chain no-leak {
          ip saddr @vpn_vms return
          ip daddr { 10.0.0.0/8, 172.16.0.0/12, 192.168.0.0/16, 100.64.0.0/10 } return
          reject with icmp type net-unreachable comment "no VM reaches the internet with the house's address"
        }
      '';
    };
  };
}
