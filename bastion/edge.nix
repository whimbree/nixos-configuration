# Home end of the public edge tunnel (see ../edge.nix). Bastion dials out, so no
# inbound port is needed at the house, and lets the relay reach only the gateway
# VM's PROXY protocol listener.
{ config, lib, edge, ... }:
let
  inherit (edge) gateway relay tunnel;
in
{
  config = lib.mkIf edge.enable {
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
      wireguardConfig.PrivateKeyFile =
        config.sops.secrets."wg-edge-private-key".path;
      wireguardPeers = [{
        PublicKey = tunnel.relay.publicKey;
        Endpoint = "${relay.publicIp}:${toString tunnel.port}";
        # Only the relay itself: HTTPS arrives proxied, not routed.
        AllowedIPs = [ "${tunnel.relay.ip}/32" ];
        PersistentKeepalive = 25;
      }];
    };

    systemd.network.networks."20-${tunnel.interface}" = {
      matchConfig.Name = tunnel.interface;
      address = [ "${tunnel.home.ip}/${toString tunnel.prefixLength}" ];
      networkConfig.IPv4Forwarding = true;
    };

    # mkAfter: networking.nix flushes FORWARD and builds it with -I, so the last
    # insert is evaluated first. This must precede its broader ACCEPTs and the
    # interface-agnostic ones added by the forward-* services.
    networking.firewall.extraCommands = lib.mkAfter ''
      iptables -N edge-forward 2>/dev/null || iptables -F edge-forward
      iptables -A edge-forward -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT
      iptables -A edge-forward -s ${tunnel.relay.ip} -d ${gateway.ip} -o ${gateway.interface} -p tcp --dport ${toString gateway.proxyPort} -j ACCEPT
      iptables -A edge-forward -j DROP
      iptables -I FORWARD -i ${tunnel.interface} -j edge-forward

      # The relay gets no access to bastion itself beyond ping.
      iptables -N edge-input 2>/dev/null || iptables -F edge-input
      iptables -A edge-input -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT
      iptables -A edge-input -p icmp --icmp-type echo-request -j ACCEPT
      iptables -A edge-input -j DROP
      iptables -D INPUT -i ${tunnel.interface} -j edge-input 2>/dev/null || true
      iptables -I INPUT -i ${tunnel.interface} -j edge-input
    '';
  };
}
