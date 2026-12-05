{ config, lib, pkgs, edge, ... }:
# A Tailscale exit node whose exit traffic leaves through the VM's VPN
# namespace (wg-ns, with the WireGuard tunnel wg0), while Tailscale's own
# peer traffic doesn't: tailscaled runs in the VM's normal network.
#
# Before, tailscaled ran inside wg-ns, so a phone reached it through the VPN
# server too: phone -> VPN server -> tunnel -> this VM (the house) -> tunnel ->
# VPN server -> internet. For a VPN server across the Atlantic that is three
# crossings each way (~35 Mbit/s, 200 ms). Now: phone -> this VM -> tunnel ->
# VPN server -> internet.
#
#   tailscale0 --(policy route, table 200)--> veth-wg 10.200.0.1
#        ... veth-ns 10.200.0.2 in wg-ns --(masquerade)--> wg0 -> VPN server
#
# Kill switch, in both namespaces: what comes in from the tailnet may only be
# forwarded into wg-ns, and in wg-ns only into wg0. Without the tunnel, exit
# traffic goes nowhere: never out through the house. Tailscale's own DNS goes
# through the tunnel as well (dnsmasq in wg-ns, also on 10.200.0.2).
let
  cfg = config.homelab.vpnExit;
  host = "10.200.0.1";
  ns = "10.200.0.2";
  tailnet = "100.64.0.0/10";
  table = "200";

  # wg-ns: masquerade into the tunnel, and nothing from the veth but into it.
  nsRules = pkgs.writeText "vpn-exit-wg-ns.nft" ''
    table ip vpn-exit
    delete table ip vpn-exit
    table ip vpn-exit {
      chain forward {
        type filter hook forward priority filter; policy accept;
        iifname "veth-ns" oifname != "wg0" drop comment "exit traffic: only into the tunnel"
      }
      chain postrouting {
        type nat hook postrouting priority srcnat; policy accept;
        ip saddr ${tailnet} oifname "wg0" masquerade
      }
    }
  '';

  resolv = pkgs.writeText "vpn-exit-resolv.conf" ''
    nameserver ${ns}
  '';
in {
  options.homelab.vpnExit = {
    enable = lib.mkEnableOption "a Tailscale exit node through the VPN namespace";
    port = lib.mkOption {
      type = lib.types.port;
      description = ''
        tailscaled's UDP port. Its own per VM: they all leave through the
        house address, and the router drops a second host's packets to a
        peer another already reaches from the same port (megakill/tailscale.nix).
      '';
    };
  };

  config = lib.mkIf cfg.enable {
    # The link into wg-ns, its routing and the namespace's rules. Comes and
    # goes with the tunnel.
    systemd.services.vpn-exit-link = {
      description = "Link from the tailnet into the VPN namespace";
      after = [ "wg.service" ];
      bindsTo = [ "wg.service" ];
      partOf = [ "wg.service" ];
      wantedBy = [ "wg.service" "multi-user.target" ];
      before = [ "dnsmasq-wg.service" "tailscaled-exit.service" ];
      path = [ pkgs.iproute2 pkgs.nftables pkgs.procps ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
      };
      script = ''
        ip link del veth-wg 2>/dev/null || true
        ip link add veth-wg type veth peer name veth-ns netns wg-ns
        ip addr add ${host}/30 dev veth-wg
        ip link set veth-wg up
        ip -n wg-ns addr add ${ns}/30 dev veth-ns
        ip -n wg-ns link set veth-ns up
        ip -n wg-ns route replace ${tailnet} via ${host} dev veth-ns
        ip netns exec wg-ns sysctl -qw net.ipv4.ip_forward=1
        ip netns exec wg-ns nft -f ${nsRules}

        # From the tailnet: into wg-ns. Tailnet addresses go on to
        # tailscale's own table; without the link, unreachable.
        ip rule del priority 90 2>/dev/null || true
        ip rule add priority 90 iif tailscale0 lookup ${table}
        ip route replace throw ${tailnet} table ${table}
        ip route replace default via ${ns} dev veth-wg table ${table}
        ip route replace unreachable default metric 4000 table ${table}
      '';
      preStop = ''
        ip rule del priority 90 2>/dev/null || true
        ip route flush table ${table} 2>/dev/null || true
        ip netns exec wg-ns nft delete table ip vpn-exit 2>/dev/null || true
        ip link del veth-wg 2>/dev/null || true
      '';
    };

    # dnsmasq in wg-ns also answers on the veth, for tailscaled; rebinding
    # when the link comes back.
    systemd.services.dnsmasq-wg = {
      after = [ "vpn-exit-link.service" ];
      wants = [ "vpn-exit-link.service" ];
    };

    services.tailscale.enable = false;
    systemd.services.tailscaled-exit = {
      description = "Tailscale exit node, exit traffic through the VPN namespace";
      after = [ "network-online.target" "vpn-exit-link.service" "dnsmasq-wg.service" ];
      wants = [ "network-online.target" "vpn-exit-link.service" ];
      wantedBy = [ "multi-user.target" ];
      path = [ pkgs.iproute2 pkgs.procps ];
      environment = {
        TS_NO_LOGS_NO_SUPPORT = "true";
        # Devices at home can't reach this VM's own addresses, nor the house's
        # public one from inside (the router doesn't hairpin): bastion forwards
        # this port from the home network (bastion/firewall-nft.nix), and this
        # advertises bastion's address for it.
        TS_DEBUG_PRETENDPOINT = "${edge.routing.uplinkAddress}:${toString cfg.port}";
      };
      serviceConfig = {
        Type = "simple";
        # Its DNS through the tunnel (dnsmasq in wg-ns), not resolved.
        BindReadOnlyPaths = [
          "${resolv}:/etc/resolv.conf"
          "${resolv}:/etc/static/resolv.conf"
          "${resolv}:/run/systemd/resolve/stub-resolv.conf"
        ];
        InaccessiblePaths = [
          "/run/dbus/system_bus_socket"
          "-/run/systemd/resolve/io.systemd.Resolve"
        ];
        ExecStart = "${pkgs.tailscale}/bin/tailscaled --state=/var/lib/tailscale/tailscaled.state --socket=/run/tailscale/tailscaled.sock --port=${toString cfg.port}";
        # Its firewall is ours (below), and the VM's DNS stays its own.
        ExecStartPost = pkgs.writeShellScript "tailscaled-exit-prefs" ''
          for i in $(seq 30); do
            ${pkgs.tailscale}/bin/tailscale set --netfilter-mode=off --accept-dns=false 2>/dev/null && exit 0
            sleep 1
          done
          echo "could not set tailscale preferences" >&2
          exit 1
        '';
        Restart = "always";
        RestartSec = "10s";
      };
    };

    networking.firewall.allowedUDPPorts = [ cfg.port ];
    # Replies from the internet come back on veth-wg, not on the uplink.
    networking.firewall.extraReversePathFilterRules = ''
      iifname "veth-wg" ip daddr ${tailnet} accept comment "exit replies from the VPN namespace"
    '';
    # The kill switch: this VM forwards nothing but tailnet -> wg-ns.
    networking.nftables.tables.vpn-exit = {
      family = "inet";
      content = ''
        chain forward {
          type filter hook forward priority filter; policy drop;
          ct state established,related accept comment "replies"
          iifname "tailscale0" oifname "veth-wg" accept comment "exit traffic: only into the VPN namespace"
        }
      '';
    };

    homelab.dnsGuard = {
      # tailscaled's DNS: dnsmasq in wg-ns, through the tunnel.
      allowPlain = [ "127.0.0.0/8" "::1" ns ];
      # The phones' own traffic, on its way into the tunnel.
      forwardExempt = [ "tailscale0" ];
    };
  };
}
