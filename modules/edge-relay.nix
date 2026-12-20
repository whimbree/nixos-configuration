# Public edge relay (see ../edge.nix). Import on the VPS that fronts the house:
# the primary relay (edge.relay) or the standby (edge.standby); which one
# this host is follows from its name.
#
# nginx reads the SNI of each TLS connection without decrypting it. Homelab
# domains go through the tunnel to the gateway VM, which holds the certificates;
# everything else stays with this host's own vhosts. Both hops carry a PROXY
# protocol header so the real client address survives. Port 80 needs no
# forwarding: the default vhost redirects any host to https.
{ config, lib, edge, ... }:
let
  inherit (edge) gateway;
  hostName = config.networking.hostName;
  isPrimary = hostName == edge.relay.host;
  isStandby = hostName == edge.standby.host;

  # This relay's side of things, the same shape for both.
  relay = if isPrimary then edge.relay else { inherit (edge.standby) host uplink; };
  tunnel = if isPrimary then edge.tunnel else {
    inherit (edge.standby.tunnel) interface port relay;
    inherit (edge.tunnel) mtu prefixLength initrd;
    home = {
      inherit (edge.standby.tunnel.home) ip;
      inherit (edge.tunnel.home) publicKey;
    };
  };
  localTlsPort = 8443;
  nft = config.networking.nftables.enable;
  # edge.forwards writes ranges the iptables way (a:b); nftables wants a-b.
  nftPort = p: builtins.replaceStrings [ ":" ] [ "-" ] p;
  local = "127.0.0.0/8, 100.64.0.0/10, 10.0.0.0/8, 172.16.0.0/12, 192.168.0.0/16";
in
{
  config = lib.mkMerge [{
    assertions = [{
      assertion = isPrimary || isStandby;
      message = "edge-relay.nix is imported on ${hostName}, which edge.nix names as neither relay (${edge.relay.host}, ${edge.standby.host}).";
    }];
  } (lib.mkIf (edge.enable && (isPrimary || (isStandby && edge.standby.enable))) {

    sops.secrets."wg-edge-private-key" = {
      owner = "systemd-network";
      restartUnits = [ "systemd-networkd.service" ];
    };
    # This relay's tunnel preshared key (bastion holds the same value).
    sops.secrets."wg-edge-psk" = {
      owner = "systemd-network";
      restartUnits = [ "systemd-networkd.service" ];
    };

    systemd.network.netdevs."20-${tunnel.interface}" = {
      netdevConfig = {
        Name = tunnel.interface;
        Kind = "wireguard";
        MTUBytes = toString tunnel.mtu;
      };
      wireguardConfig = {
        ListenPort = tunnel.port;
        PrivateKeyFile = config.sops.secrets."wg-edge-private-key".path;
      };
      # No Endpoint: home dials out to us, so nothing here reveals its address.
      wireguardPeers = [{
        PublicKey = tunnel.home.publicKey;
        # The home end and every VM behind it: relayed HTTPS to the gateway,
        # forwarded ports, and (once live) the VMs' outbound traffic.
        AllowedIPs = [ "${tunnel.home.ip}/32" edge.vmSubnet ];
        PresharedKeyFile = config.sops.secrets."wg-edge-psk".path;
      }] ++ lib.optional (tunnel.initrd.publicKey != null) {
        # bastion's initrd (remote unlock): its own address only.
        PublicKey = tunnel.initrd.publicKey;
        AllowedIPs = [ "${tunnel.initrd.ip}/32" ];
      };
    };

    systemd.network.networks."20-${tunnel.interface}" = {
      matchConfig.Name = tunnel.interface;
      address = [ "${tunnel.relay.ip}/${toString tunnel.prefixLength}" ];
      routes = [{
        Destination = edge.vmSubnet;
        PreferredSource = tunnel.relay.ip;
        Scope = "link";
      }] ++ lib.optional (tunnel.initrd.publicKey != null) {
        Destination = "${tunnel.initrd.ip}/32";
        PreferredSource = tunnel.relay.ip;
        Scope = "link";
      };
    };

    networking.firewall.allowedUDPPorts = [ tunnel.port ];
    # Forwarded ports and the VMs' outbound traffic cross this host.
    boot.kernel.sysctl."net.ipv4.ip_forward" = lib.mkDefault 1;

    # Public non-HTTPS ports go straight to their VMs (edge.forwards), with
    # the client's address intact; bastion routes the replies back to us.
    # The VMs' own outbound traffic (once live) leaves with our
    # address. Own chains, so a firewall reload replaces them cleanly.
    networking.firewall.extraCommands = lib.mkIf (!nft) ''
      iptables -t nat -N edge-dnat 2>/dev/null || iptables -t nat -F edge-dnat
      ${lib.concatMapStrings (f: ''
        iptables -t nat -A edge-dnat -p ${f.proto} --dport ${f.port} -j DNAT --to-destination ${f.ip}${lib.optionalString (f.to != null) ":${f.to}"}
      '') edge.forwards}
      iptables -t nat -D PREROUTING -i ${relay.uplink} -j edge-dnat 2>/dev/null || true
      iptables -t nat -I PREROUTING -i ${relay.uplink} -j edge-dnat

      # The same for this host's own connections to its public address
      # (gatus checking the forwarded ports). Not for loopback, tailnet,
      # tunnel or container addresses: those stay local.
      iptables -t nat -N edge-dnat-local 2>/dev/null || iptables -t nat -F edge-dnat-local
      iptables -t nat -A edge-dnat-local -d 127.0.0.0/8 -j RETURN
      iptables -t nat -A edge-dnat-local -d 100.64.0.0/10 -j RETURN
      iptables -t nat -A edge-dnat-local -d 10.0.0.0/8 -j RETURN
      iptables -t nat -A edge-dnat-local -d 172.16.0.0/12 -j RETURN
      iptables -t nat -A edge-dnat-local -d 192.168.0.0/16 -j RETURN
      iptables -t nat -A edge-dnat-local -j edge-dnat
      iptables -t nat -D OUTPUT -m addrtype --dst-type LOCAL -j edge-dnat-local 2>/dev/null || true
      iptables -t nat -I OUTPUT -m addrtype --dst-type LOCAL -j edge-dnat-local

      iptables -t nat -N edge-snat 2>/dev/null || iptables -t nat -F edge-snat
      iptables -t nat -A edge-snat -s ${edge.vmSubnet} -o ${relay.uplink} -j MASQUERADE
      iptables -t nat -D POSTROUTING -j edge-snat 2>/dev/null || true
      iptables -t nat -I POSTROUTING -j edge-snat

      # Forwarding: only into the tunnel for DNATed connections, and out of
      # it to the internet; nothing else crosses.
      iptables -N edge-forward 2>/dev/null || iptables -F edge-forward
      iptables -A edge-forward -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT
      iptables -A edge-forward -i ${relay.uplink} -o ${tunnel.interface} -m conntrack --ctstate DNAT -j ACCEPT
      iptables -A edge-forward -i ${tunnel.interface} -o ${relay.uplink} -s ${edge.vmSubnet} -j ACCEPT
      iptables -A edge-forward -i ${tunnel.interface} -j DROP
      iptables -A edge-forward -o ${tunnel.interface} -j DROP
      iptables -D FORWARD -j edge-forward 2>/dev/null || true
      iptables -I FORWARD -j edge-forward
    '';
    networking.firewall.extraStopCommands = lib.mkIf (!nft) ''
      iptables -t nat -D OUTPUT -m addrtype --dst-type LOCAL -j edge-dnat-local 2>/dev/null || true
      iptables -t nat -D PREROUTING -i ${relay.uplink} -j edge-dnat 2>/dev/null || true
      iptables -t nat -D POSTROUTING -j edge-snat 2>/dev/null || true
      iptables -D FORWARD -j edge-forward 2>/dev/null || true
    '';

    # The same as one nftables table (hosts with networking.nftables).
    networking.nftables.tables.edge = lib.mkIf nft {
      family = "ip";
      content = ''
        chain to-vms {
          ${lib.concatMapStrings (f: ''
            ${f.proto} dport ${nftPort f.port} dnat to ${f.ip}${lib.optionalString (f.to != null) ":${f.to}"}
          '') edge.forwards}
        }
        chain prerouting {
          type nat hook prerouting priority dstnat; policy accept;
          iifname "${relay.uplink}" jump to-vms
        }
        chain output {
          # This host's own connections to its public address (gatus).
          type nat hook output priority dstnat; policy accept;
          fib daddr type local ip daddr != { ${local} } jump to-vms
        }
        chain postrouting {
          type nat hook postrouting priority srcnat; policy accept;
          ip saddr ${edge.vmSubnet} oifname "${relay.uplink}" masquerade
        }
        chain forward {
          # Only into the tunnel for DNATed connections, and out of it to
          # the internet; nothing else crosses.
          type filter hook forward priority filter; policy accept;
          ct state established,related accept
          iifname "${relay.uplink}" oifname "${tunnel.interface}" ct status dnat accept
          iifname "${tunnel.interface}" oifname "${relay.uplink}" ip saddr ${edge.vmSubnet} accept
          iifname "${tunnel.interface}" drop
          oifname "${tunnel.interface}" drop
        }
      '';
    };

    services.nginx = {
      # Each relayed connection holds two sockets; nginx's default of 512 is low.
      eventsConfig = "worker_connections 4096;";
      appendConfig = "worker_rlimit_nofile 16384;";

      # 443 belongs to the stream block below; local vhosts sit behind it.
      defaultListen = [
        { addr = "0.0.0.0"; port = 80; ssl = false; }
        { addr = "127.0.0.1"; port = localTlsPort; ssl = true; proxyProtocol = true; }
      ];

      commonHttpConfig = ''
        # Client address from the local stream proxy.
        set_real_ip_from 127.0.0.1;
        real_ip_header proxy_protocol;
        # Never leak the internal TLS port into redirects.
        port_in_redirect off;
      '';

      streamConfig = ''
        map $ssl_preread_server_name $edge_backend {
          hostnames;
          ${lib.concatMapStringsSep "\n  " (d: ".${d} edge_gateway;") edge.domains}
          ${lib.concatMapStringsSep "\n  " (n: "${n} edge_drop;")
            (edge.tailnetOnly.members ++ edge.tailnetOnly.viaNode)}
          default edge_local;
        }

        # Tailnet-only sites: nothing listens here, so the connection closes.
        upstream edge_drop { server 127.0.0.1:9; }

        upstream edge_gateway { server ${gateway.ip}:${toString gateway.proxyPort}; }
        upstream edge_local { server 127.0.0.1:${toString localTlsPort}; }

        server {
          listen 0.0.0.0:443 so_keepalive=on;
          ssl_preread on;
          proxy_protocol on;
          proxy_connect_timeout 5s;
          # Idle limit only; the HTTP layer behind this sets the real timeouts
          # (up to 24h for media-dc).
          proxy_timeout 24h;
          proxy_socket_keepalive on;
          proxy_pass $edge_backend;
        }
      '';
    };
  })];
}
