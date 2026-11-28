# Public edge relay (see ../edge.nix). Import on the VPS that fronts the house.
#
# nginx reads the SNI of each TLS connection without decrypting it. Homelab
# domains go through the tunnel to the gateway VM, which holds the certificates;
# everything else stays with this host's own vhosts. Both hops carry a PROXY
# protocol header so the real client address survives. Port 80 needs no
# forwarding: the default vhost redirects any host to https.
{ config, lib, edge, ... }:
let
  inherit (edge) gateway relay tunnel;
  localTlsPort = 8443;
in
{
  config = lib.mkIf edge.enable {
    assertions = [{
      assertion = config.networking.hostName == relay.host;
      message = "edge-relay.nix is imported on ${config.networking.hostName} but edge.nix names ${relay.host} as the relay.";
    }];

    sops.secrets."wg-edge-private-key" = {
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
        AllowedIPs = [ "${tunnel.home.ip}/32" "${gateway.ip}/32" ];
      }];
    };

    systemd.network.networks."20-${tunnel.interface}" = {
      matchConfig.Name = tunnel.interface;
      address = [ "${tunnel.relay.ip}/${toString tunnel.prefixLength}" ];
      routes = [{
        Destination = "${gateway.ip}/32";
        PreferredSource = tunnel.relay.ip;
        Scope = "link";
      }];
    };

    networking.firewall.allowedUDPPorts = [ tunnel.port ];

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
          default edge_local;
        }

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
  };
}
