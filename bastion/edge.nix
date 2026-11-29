# Home end of the public edge tunnel (see ../edge.nix). Bastion dials out, so no
# inbound port is needed at the house.
#
# What the relay may reach through the tunnel: the gateway VM's PROXY protocol
# listener (relayed HTTPS), and the VM ports in edge.forwards (DNATed on the
# relay, so the packets still carry the client's address). Replies to those
# connections must go back into the tunnel, not out of the house: connections
# that arrive on the tunnel get a connection mark, and marked packets use a
# routing table whose default route is the tunnel. Connections that arrived
# through the house get their own mark and stay on the main table, so both
# paths work side by side until the router's forwards are removed.
#
# Once edge.live is on, the VMs (all but edge.egressExcept) also send their
# own outbound internet traffic through the tunnel; the relay masquerades it.
{ config, lib, pkgs, edge, ... }:
let
  inherit (edge) gateway relay tunnel routing;
  ipt = "${pkgs.iptables}/bin/iptables";
  markMask = "0xff";
  # The initrd's unlock-tunnel key (see boot.initrd below).
  initrdKey = "/persist/etc/secrets/initrd/wg_initrd.key";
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
        # A name: networkd resolves it when it sets up the tunnel, and
        # edge-endpoint-refresh follows later changes.
        Endpoint = "${relay.hostname}:${toString tunnel.port}";
        # Any source: forwarded connections carry the client's address, and
        # replies to the VMs' outbound traffic come from anywhere. networkd
        # adds no routes for AllowedIPs (no RouteTable=), so this routes
        # nothing by itself; the policy rules below decide what goes in.
        AllowedIPs = [ "0.0.0.0/0" ];
        PersistentKeepalive = 25;
      }];
    };

    systemd.network.networks."20-${tunnel.interface}" = {
      matchConfig.Name = tunnel.interface;
      address = [ "${tunnel.home.ip}/${toString tunnel.prefixLength}" ];
      networkConfig.IPv4Forwarding = true;
      routes = [{
        Destination = "0.0.0.0/0";
        Table = routing.table;
        Scope = "link";
      }];
      routingPolicyRules = [
        # Replies on connections that came in through the house: main table.
        { FirewallMark = "${routing.homeMark}/${markMask}"; Table = "main"; Priority = 99; }
        # Replies on connections that came in through the tunnel.
        { FirewallMark = "${routing.mark}/${markMask}"; Table = routing.table; Priority = 100; }
      ] ++ lib.optionals edge.live (
        # VMs that keep the house connection: the main table, as before.
        map (ip: { From = "${ip}/32"; Table = "main"; Priority = 101; }) edge.egressExcept
        ++ [
          # Every other VM: tailnet routes (tailscale's table 52), then local
          # routes (main without its default route), then the tunnel.
          { From = edge.vmSubnet; Table = 52; Priority = 102; }
          { From = edge.vmSubnet; Table = "main"; SuppressPrefixLength = 0; Priority = 103; }
          { From = edge.vmSubnet; Table = routing.table; Priority = 104; }
        ]);
    };

    # mkAfter: networking.nix flushes FORWARD and the nat chains and builds
    # FORWARD with -I, so the last insert is evaluated first. These must
    # precede its broader rules and the forward-* services' DNATs.
    networking.firewall.extraCommands = lib.mkAfter ''
      # Mark each new connection by where it came in, and restore the mark on
      # its other packets so the policy rules route replies back the same
      # way. Not on packets arriving from the tunnel: those go forward to the
      # VMs by the main table, and the tunnel table would send them back.
      ${ipt} -t mangle -N edge-mark 2>/dev/null || ${ipt} -t mangle -F edge-mark
      ${ipt} -t mangle -A edge-mark -i ${tunnel.interface} -m conntrack --ctstate NEW -j CONNMARK --set-xmark ${routing.mark}/${markMask}
      ${ipt} -t mangle -A edge-mark -i ${routing.uplink} -m conntrack --ctstate NEW -j CONNMARK --set-xmark ${routing.homeMark}/${markMask}
      ${ipt} -t mangle -A edge-mark ! -i ${tunnel.interface} -j CONNMARK --restore-mark --nfmask ${markMask} --ctmask ${markMask}
      ${ipt} -t mangle -D PREROUTING -j edge-mark 2>/dev/null || true
      ${ipt} -t mangle -I PREROUTING -j edge-mark

      # What the relay may reach.
      ${ipt} -N edge-forward 2>/dev/null || ${ipt} -F edge-forward
      ${ipt} -A edge-forward -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT
      ${ipt} -A edge-forward -s ${tunnel.relay.ip} -d ${gateway.ip} -o ${gateway.interface} -p tcp --dport ${toString gateway.proxyPort} -j ACCEPT
      ${lib.concatMapStrings (f: ''
        ${ipt} -A edge-forward -d ${f.ip} -p ${f.proto} --dport ${if f.to != null then f.to else f.port} -j ACCEPT
      '') edge.forwards}
      ${ipt} -A edge-forward -j DROP
      ${ipt} -I FORWARD -i ${tunnel.interface} -j edge-forward

      ${lib.optionalString edge.live ''
        # VMs out through the tunnel (replies come back ESTABLISHED). The
        # exceptions never route there; refuse them anyway.
        ${ipt} -I FORWARD -s ${edge.vmSubnet} -o ${tunnel.interface} -j ACCEPT
        ${lib.concatMapStrings (ip: ''
          ${ipt} -I FORWARD -s ${ip} -o ${tunnel.interface} -j DROP
        '') edge.egressExcept}
      ''}

      # The relay gets no access to bastion itself beyond ping.
      ${ipt} -N edge-input 2>/dev/null || ${ipt} -F edge-input
      ${ipt} -A edge-input -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT
      ${ipt} -A edge-input -p icmp --icmp-type echo-request -j ACCEPT
      ${ipt} -A edge-input -j DROP
      ${ipt} -D INPUT -i ${tunnel.interface} -j edge-input 2>/dev/null || true
      ${ipt} -I INPUT -i ${tunnel.interface} -j edge-input

      # Tailnet devices reach the sites directly: headscale's extra_records
      # (wheatley) point the served names at bastion's tailnet address, and
      # this hands 80/443 arriving there to the gateway's plain listeners.
      ${ipt} -t nat -A PREROUTING -i tailscale0 -p tcp -m multiport --dports 80,443 -j DNAT --to-destination ${gateway.ip}
      ${ipt} -I FORWARD -i tailscale0 -d ${gateway.ip} -o ${gateway.interface} -p tcp -m multiport --dports 80,443 -j ACCEPT
    '';
    # Remote unlock without a port at the house: the initrd dials the relay on
    # its own tunnel (edge.tunnel.initrd), and the passphrase is entered with
    #   ssh -J wheatley root@${tunnel.initrd.ip}
    # The initrd's sshd (boot.nix) listens on every address, this one too.
    # The key is created once on bastion:
    #   sudo nix shell nixpkgs#wireguard-tools -c sh -c \
    #     'umask 077; wg genkey > ${initrdKey}'
    # and its public key goes in edge.tunnel.initrd.publicKey.
    boot.initrd = lib.mkIf (tunnel.initrd.publicKey != null) {
      kernelModules = [ "wireguard" ];
      secrets."/etc/wireguard/${tunnel.initrd.interface}.key" = initrdKey;
      systemd.network.netdevs."20-${tunnel.initrd.interface}" = {
        netdevConfig = {
          Name = tunnel.initrd.interface;
          Kind = "wireguard";
          MTUBytes = toString tunnel.mtu;
        };
        wireguardConfig.PrivateKeyFile = "/etc/wireguard/${tunnel.initrd.interface}.key";
        wireguardPeers = [{
          PublicKey = tunnel.relay.publicKey;
          # Resolved by systemd-resolved in the initrd (DNS in boot.nix).
          Endpoint = "${relay.hostname}:${toString tunnel.port}";
          AllowedIPs = [ "${tunnel.relay.ip}/32" ];
          PersistentKeepalive = 25;
        }];
      };
      systemd.network.networks."20-${tunnel.initrd.interface}" = {
        matchConfig.Name = tunnel.initrd.interface;
        address = [ "${tunnel.initrd.ip}/32" ];
        routes = [{ Destination = "${tunnel.relay.ip}/32"; }];
      };
      # initrd secrets arrive root-only; networkd runs as systemd-network.
      systemd.extraBin.chown = "${pkgs.coreutils}/bin/chown";
      systemd.services."${tunnel.initrd.interface}-key" = {
        description = "Hand the unlock tunnel's key to networkd";
        wantedBy = [ "systemd-networkd.service" ];
        before = [ "systemd-networkd.service" ];
        unitConfig.DefaultDependencies = false;
        serviceConfig = {
          Type = "oneshot";
          ExecStart = "/bin/chown systemd-network /etc/wireguard/${tunnel.initrd.interface}.key";
        };
      };

      # Gone before the real system starts, which brings up wg-edge.
      systemd.extraBin.ip = "${pkgs.iproute2}/bin/ip";
      systemd.services."${tunnel.initrd.interface}-down" = {
        description = "Remove the initrd's unlock tunnel";
        wantedBy = [ "initrd-switch-root.target" ];
        before = [ "initrd-switch-root.target" ];
        unitConfig.DefaultDependencies = false;
        serviceConfig = {
          Type = "oneshot";
          ExecStart = "-/bin/ip link del ${tunnel.initrd.interface}";
        };
      };
    };

    # WireGuard keeps the address it resolved at setup; if the relay moves
    # (new VPS, new IP), point the tunnel at the new address.
    systemd.services.edge-endpoint-refresh = {
      description = "Point wg-edge at the relay's current address";
      after = [ "network-online.target" ];
      wants = [ "network-online.target" ];
      path = [ pkgs.wireguard-tools pkgs.getent pkgs.gawk ];
      serviceConfig.Type = "oneshot";
      script = ''
        want=$(getent ahostsv4 ${relay.hostname} | awk 'NR == 1 { print $1 }')
        [ -n "$want" ] || { echo "cannot resolve ${relay.hostname}"; exit 0; }
        have=$(wg show ${tunnel.interface} endpoints | awk '{ sub(/:[0-9]+$/, "", $2); print $2 }')
        if [ "$want" != "$have" ]; then
          echo "relay moved: $have -> $want"
          wg set ${tunnel.interface} peer ${tunnel.relay.publicKey} endpoint "$want:${toString tunnel.port}"
        fi
      '';
    };
    systemd.timers.edge-endpoint-refresh = {
      wantedBy = [ "timers.target" ];
      timerConfig = { OnBootSec = "2min"; OnUnitActiveSec = "5min"; };
    };

    networking.firewall.extraStopCommands = ''
      ${ipt} -t mangle -D PREROUTING -j edge-mark 2>/dev/null || true
      ${ipt} -D INPUT -i ${tunnel.interface} -j edge-input 2>/dev/null || true
    '';
  };
}
