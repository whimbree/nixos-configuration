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
  # The standby relay (edge.standby), when on.
  standby = edge.standby;
  st = standby.tunnel;
  activeRelay = import ./lib/edge-active-relay.nix { inherit pkgs edge; };
  # Standby-only commands, prefixed to the line that follows, so that with
  # the standby off the firewall script is the same as before it existed.
  sb = lib.optionalString standby.enable;
in
{
  config = lib.mkIf edge.enable {
    sops.secrets."wg-edge-private-key" = {
      owner = "systemd-network";
      restartUnits = [ "systemd-networkd.service" ];
    };
    # Preshared keys, one per relay tunnel (the same value in the relay's
    # sops file): mixed into WireGuard's handshake, so a recording of the
    # tunnel stays sealed even if Curve25519 falls.
    sops.secrets."wg-edge-psk" = {
      owner = "systemd-network";
      restartUnits = [ "systemd-networkd.service" ];
    };
    sops.secrets."wg-edge-psk-standby" = lib.mkIf standby.enable {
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
        PresharedKeyFile = config.sops.secrets."wg-edge-psk".path;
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
        # Anything addressed to a VM goes out its own link (main table), even
        # with an edge mark. Besides being right, this is what lets the VM
        # links filter reverse paths strictly (bastion/networking.nix): with
        # src_valid_mark on (tailscale sets it), the reverse check for a
        # marked reply from the gateway otherwise found wg-edge, not vm1, and
        # dropped every relayed connection (2026-11-30).
        { To = edge.vmSubnet; Table = "main"; Priority = 97; }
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
          { From = edge.vmSubnet; Table = if standby.enable then edge.failover.egressTable else routing.table; Priority = 104; }
        ]);
    };

    # mkAfter: networking.nix flushes FORWARD and the nat chains and builds
    # FORWARD with -I, so the last insert is evaluated first. These must
    # precede its broader rules and the forward-* services' DNATs.
    # With nftables: bastion/firewall-nft.nix.
    networking.firewall.extraCommands = lib.mkIf (!config.networking.nftables.enable) (lib.mkAfter ''
      # Mark each new connection by where it came in, and restore the mark on
      # its other packets so the policy rules route replies back the same
      # way. Not on packets arriving from the tunnel: those go forward to the
      # VMs by the main table, and the tunnel table would send them back.
      ${ipt} -t mangle -N edge-mark 2>/dev/null || ${ipt} -t mangle -F edge-mark
      ${ipt} -t mangle -A edge-mark -i ${tunnel.interface} -m conntrack --ctstate NEW -j CONNMARK --set-xmark ${routing.mark}/${markMask}
      ${ipt} -t mangle -A edge-mark -i ${routing.uplink} -m conntrack --ctstate NEW -j CONNMARK --set-xmark ${routing.homeMark}/${markMask}
      ${sb ''
        ${ipt} -t mangle -A edge-mark -i ${st.interface} -m conntrack --ctstate NEW -j CONNMARK --set-xmark ${standby.routing.mark}/${markMask}
        ${ipt} -t mangle -A edge-mark -i ${st.interface} -j RETURN
      ''}${ipt} -t mangle -A edge-mark ! -i ${tunnel.interface} -j CONNMARK --restore-mark --nfmask ${markMask} --ctmask ${markMask}
      ${ipt} -t mangle -D PREROUTING -j edge-mark 2>/dev/null || true
      ${ipt} -t mangle -I PREROUTING -j edge-mark

      # What the relay may reach.
      ${ipt} -N edge-forward 2>/dev/null || ${ipt} -F edge-forward
      ${ipt} -A edge-forward -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT
      ${ipt} -A edge-forward -s ${tunnel.relay.ip} -d ${gateway.ip} -o ${gateway.interface} -p tcp --dport ${toString gateway.proxyPort} -j ACCEPT
      ${sb ''
        ${ipt} -A edge-forward -s ${st.relay.ip} -d ${gateway.ip} -o ${gateway.interface} -p tcp --dport ${toString gateway.proxyPort} -j ACCEPT
      ''}${lib.concatMapStrings (f: ''
        ${ipt} -A edge-forward -d ${f.ip} -p ${f.proto} --dport ${if f.to != null then f.to else f.port} -j ACCEPT
      '') edge.forwards}
      ${ipt} -A edge-forward -j DROP
      ${sb ''
        ${ipt} -I FORWARD -i ${st.interface} -j edge-forward
      ''}${ipt} -I FORWARD -i ${tunnel.interface} -j edge-forward

      ${lib.optionalString edge.live ''
        # VMs out through the tunnel (replies come back ESTABLISHED). The
        # exceptions never route there; refuse them anyway.
        ${sb ''
          ${ipt} -I FORWARD -s ${edge.vmSubnet} -o ${st.interface} -j ACCEPT
        ''}${ipt} -I FORWARD -s ${edge.vmSubnet} -o ${tunnel.interface} -j ACCEPT
        ${lib.concatMapStrings (ip: ''
          ${sb ''
            ${ipt} -I FORWARD -s ${ip} -o ${st.interface} -j DROP
          ''}${ipt} -I FORWARD -s ${ip} -o ${tunnel.interface} -j DROP
        '') edge.egressExcept}

        # And never out of the house: if the policy rules miss (a tunnel down,
        # networkd dropping the rules with its link), a VM's new connection to
        # the internet is refused rather than sent with the house's address.
        # Not the AirVPN VMs, nor private or tailnet destinations (LAN, VMs).
        ${ipt} -N edge-no-leak 2>/dev/null || ${ipt} -F edge-no-leak
        ${lib.concatMapStrings (ip: ''
          ${ipt} -A edge-no-leak -s ${ip} -j RETURN
        '') edge.egressExcept}
        ${lib.concatMapStrings (net: ''
          ${ipt} -A edge-no-leak -d ${net} -j RETURN
        '') [ "10.0.0.0/8" "172.16.0.0/12" "192.168.0.0/16" "100.64.0.0/10" ]}
        ${ipt} -A edge-no-leak -j REJECT --reject-with icmp-net-unreachable
        ${ipt} -I FORWARD -s ${edge.vmSubnet} -o ${routing.uplink} -m conntrack --ctstate NEW -j edge-no-leak
      ''}

      # The relay gets no access to bastion itself beyond ping.
      ${ipt} -N edge-input 2>/dev/null || ${ipt} -F edge-input
      ${ipt} -A edge-input -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT
      ${ipt} -A edge-input -p icmp --icmp-type echo-request -j ACCEPT
      ${ipt} -A edge-input -j DROP
      ${ipt} -D INPUT -i ${tunnel.interface} -j edge-input 2>/dev/null || true
      ${sb ''
        ${ipt} -D INPUT -i ${st.interface} -j edge-input 2>/dev/null || true
        ${ipt} -I INPUT -i ${st.interface} -j edge-input
      ''}${ipt} -I INPUT -i ${tunnel.interface} -j edge-input

      # Tailnet devices reach the sites directly: headscale's extra_records
      # (wheatley) point the served names at bastion's tailnet address, and
      # this hands 80/443 arriving there to the gateway's plain listeners.
      # Only to that address: without -d, every tailnet connection to 80/443
      # (bastion as exit node: any website) went to the gateway instead.
      # Every earlier copy out first (this ran on each start without removing
      # them, and the old rule had no -d).
      while ${ipt} -t nat -D PREROUTING -i tailscale0 -p tcp -m multiport --dports 80,443 -j DNAT --to-destination ${gateway.ip} 2>/dev/null; do :; done
      while ${ipt} -t nat -D PREROUTING -i tailscale0 -d ${tunnel.home.tailnetIp} -p tcp -m multiport --dports 80,443 -j DNAT --to-destination ${gateway.ip} 2>/dev/null; do :; done
      while ${ipt} -D FORWARD -i tailscale0 -d ${gateway.ip} -o ${gateway.interface} -p tcp -m multiport --dports 80,443 -j ACCEPT 2>/dev/null; do :; done
      ${ipt} -t nat -A PREROUTING -i tailscale0 -d ${tunnel.home.tailnetIp} -p tcp -m multiport --dports 80,443 -j DNAT --to-destination ${gateway.ip}
      ${ipt} -I FORWARD -i tailscale0 -d ${gateway.ip} -o ${gateway.interface} -p tcp -m multiport --dports 80,443 -j ACCEPT
    '');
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
        }] ++ lib.optional standby.enable {
          # The standby relay too: ssh -J atlas root@<ip> when wheatley is
          # down. The standby accepts this key for the same address.
          PublicKey = st.relay.publicKey;
          Endpoint = "${standby.hostname}:${toString st.port}";
          AllowedIPs = [ "${st.relay.ip}/32" ];
          PersistentKeepalive = 25;
        };
      };
      systemd.network.networks."20-${tunnel.initrd.interface}" = {
        matchConfig.Name = tunnel.initrd.interface;
        address = [ "${tunnel.initrd.ip}/32" ];
        routes = [{ Destination = "${tunnel.relay.ip}/32"; }]
          ++ lib.optional standby.enable { Destination = "${st.relay.ip}/32"; };
      };
      # initrd secrets arrive root-only; networkd runs as systemd-network.
      systemd.extraBin.chown = "${pkgs.coreutils}/bin/chown";
      systemd.services."${tunnel.initrd.interface}-key" = {
        description = "Hand the unlock tunnel's key to networkd";
        wantedBy = [ "systemd-networkd.service" ];
        before = [ "systemd-networkd.service" ];
        # The key is one of the initrd secrets, copied into place by this
        # unit; without the ordering it raced it, and lost on bastion.
        after = [ "initrd-nixos-copy-secrets.service" ];
        requires = [ "initrd-nixos-copy-secrets.service" ];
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

    # The standby relay's tunnel (edge.standby): the same as wg-edge, with its
    # own table and connection mark, so replies to connections that came in
    # through it go back the same way.
    systemd.network.netdevs."20-${st.interface}" = lib.mkIf standby.enable {
      netdevConfig = {
        Name = st.interface;
        Kind = "wireguard";
        MTUBytes = toString tunnel.mtu;
      };
      wireguardConfig.PrivateKeyFile =
        config.sops.secrets."wg-edge-private-key".path;
      wireguardPeers = [{
        PublicKey = st.relay.publicKey;
        Endpoint = "${standby.hostname}:${toString st.port}";
        AllowedIPs = [ "0.0.0.0/0" ];
        PersistentKeepalive = 25;
        PresharedKeyFile = config.sops.secrets."wg-edge-psk-standby".path;
      }];
    };
    systemd.network.networks."20-${st.interface}" = lib.mkIf standby.enable {
      matchConfig.Name = st.interface;
      address = [ "${st.home.ip}/${toString tunnel.prefixLength}" ];
      networkConfig.IPv4Forwarding = true;
      routes = [{
        Destination = "0.0.0.0/0";
        Table = standby.routing.table;
        Scope = "link";
      }];
      routingPolicyRules = [
        { FirewallMark = "${standby.routing.mark}/${markMask}"; Table = standby.routing.table; Priority = 98; }
      ];
    };

    # The VMs' outbound traffic goes through whichever relay is up
    # (edge.failover.egressTable, rule 104 above). The route is this
    # service's, not networkd's, so it reruns whenever networkd restarts
    # (which drops routes it didn't make) as well as on its timer.
    systemd.services.edge-failover = lib.mkIf (standby.enable && edge.live) {
      description = "Send the VMs' outbound traffic through the relay that is up";
      after = [ "systemd-networkd.service" ];
      wantedBy = [ "systemd-networkd.service" "multi-user.target" ];
      path = [ pkgs.iproute2 pkgs.gawk ];
      serviceConfig.Type = "oneshot";
      script = ''
        active=$(${activeRelay} /run/edge-failover)
        if [ "$active" = standby ]; then dev=${st.interface}; else dev=${tunnel.interface}; fi
        current=$(ip route show default table ${toString edge.failover.egressTable} | awk '{ print $3 }')
        if [ "$current" != "$dev" ]; then
          echo "VM egress: ''${current:-none} -> $dev"
          ip route replace default dev "$dev" table ${toString edge.failover.egressTable}
        fi
      '';
    };
    systemd.timers.edge-failover = lib.mkIf (standby.enable && edge.live) {
      wantedBy = [ "timers.target" ];
      timerConfig = { OnBootSec = "15s"; OnUnitActiveSec = "15s"; AccuracySec = "1s"; };
    };

    # WireGuard keeps the address it resolved at setup; if the relay moves
    # (new VPS, new IP), point the tunnel at the new address.
    systemd.services.edge-endpoint-refresh = {
      description = "Point the relay tunnels at the relays' current addresses";
      after = [ "network-online.target" ];
      wants = [ "network-online.target" ];
      path = [ pkgs.wireguard-tools pkgs.getent pkgs.gawk ];
      serviceConfig.Type = "oneshot";
      script = ''
        # interface, name, peer key, port
        refresh() {
          want=$(getent ahostsv4 "$2" | awk 'NR == 1 { print $1 }')
          [ -n "$want" ] || { echo "cannot resolve $2"; return 0; }
          have=$(wg show "$1" endpoints | awk '{ sub(/:[0-9]+$/, "", $2); print $2 }')
          if [ "$want" != "$have" ]; then
            echo "$2 moved: $have -> $want"
            wg set "$1" peer "$3" endpoint "$want:$4"
          fi
        }
        refresh ${tunnel.interface} ${relay.hostname} ${tunnel.relay.publicKey} ${toString tunnel.port}
        ${lib.optionalString standby.enable
          "refresh ${st.interface} ${standby.hostname} ${st.relay.publicKey} ${toString st.port}"}
      '';
    };
    systemd.timers.edge-endpoint-refresh = {
      wantedBy = [ "timers.target" ];
      timerConfig = { OnBootSec = "2min"; OnUnitActiveSec = "5min"; };
    };

    networking.firewall.extraStopCommands = lib.mkIf (!config.networking.nftables.enable) ''
      ${ipt} -t mangle -D PREROUTING -j edge-mark 2>/dev/null || true
      ${sb ''
        ${ipt} -D INPUT -i ${st.interface} -j edge-input 2>/dev/null || true
      ''}${ipt} -D INPUT -i ${tunnel.interface} -j edge-input 2>/dev/null || true
    '';
  };
}
