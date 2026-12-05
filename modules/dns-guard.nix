{ config, lib, ... }:
# No DNS leaves a host in plain text. Every host and MicroVM resolves through
# systemd-resolved with strict DNS over TLS to Cloudflare
# (profiles/networking-base.nix); this catches what goes around it: a program
# with its own resolver, a container's DNS helper, lego checking a
# certificate's DNS record. Port 53 may only go to local resolvers (and
# tailscale's, where it runs); DNS over TLS (853) only to Cloudflare. DNS over
# HTTPS is ordinary HTTPS, encrypted anyway.
#
# mode "log" lets it through and logs it ("dns-guard:" in journalctl -k);
# "enforce" (the default since 2026-12-05, once every log was clean) refuses
# it as well; "log" is for a host whose log isn't clean yet.
# It covers the host's own traffic (OUTPUT) and what it forwards (FORWARD:
# containers, VMs, relayed traffic).
let
  cfg = config.homelab.dnsGuard;
  v4 = lib.filter (a: !lib.hasInfix ":" a);
  v6 = lib.filter (a: lib.hasInfix ":" a);
  allowRules = t: addrs: chain:
    lib.concatMapStrings (a: "${t} -w -A ${chain} -d ${a} -j RETURN\n") addrs;
  final = if cfg.mode == "enforce" then "-j REJECT" else "-j RETURN";
  nft = config.networking.nftables.enable;
  # nftables: a set per address family, left out when it would be empty.
  set = name: type: addrs: lib.optionalString (addrs != [ ]) ''
    set ${name} { type ${type}; flags interval; elements = { ${lib.concatStringsSep ", " addrs} } }
  '';
  allowSet = family: name: addrs: dport:
    lib.optionalString (addrs != [ ]) "meta l4proto { tcp, udp } th dport ${dport} ${family} daddr @${name} return\n";
in {
  options.homelab.dnsGuard = {
    mode = lib.mkOption {
      type = lib.types.enum [ "off" "log" "enforce" ];
      default = "enforce";
      description = "off, log plain DNS, or refuse and log it.";
    };
    allowPlain = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ "127.0.0.0/8" "::1" ]
        ++ lib.optionals config.services.tailscale.enable [ "100.100.100.100" "fd7a:115c:a1e0::53" ];
      description = "Addresses port 53 may go to: local resolvers.";
    };
    allowTls = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ "1.1.1.1" "1.0.0.1" "2606:4700:4700::1111" "2606:4700:4700::1001" ];
      description = "Addresses DNS over TLS (853) may go to.";
    };
    forwardExempt = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      description = "Interfaces whose forwarded traffic isn't checked: other devices' own traffic passing through, e.g. an exit node's into a VPN tunnel (nftables only).";
    };
  };

  config = lib.mkIf (cfg.mode != "off" && config.networking.firewall.enable) (lib.mkMerge [{
    # lego's DNS-01 check for certificates: its authoritative check asks the
    # zone's nameservers in plain DNS; the recursive one, through resolved, is
    # encrypted and still waits for the record to be visible.
    security.acme.defaults = {
      dnsAuthoritativePropagationCheck = false;
      dnsResolver = "127.0.0.53:53";
    };

  } (lib.mkIf nft {
    # Its own table: what it lets through still meets the host firewall.
    networking.nftables.tables.dns-guard = {
      family = "inet";
      content = ''
        ${set "plain4" "ipv4_addr" (v4 cfg.allowPlain)}
        ${set "plain6" "ipv6_addr" (v6 cfg.allowPlain)}
        ${set "tls4" "ipv4_addr" (v4 cfg.allowTls)}
        ${set "tls6" "ipv6_addr" (v6 cfg.allowTls)}
        chain refuse {
          limit rate 6/minute log prefix "dns-guard: "
          ${if cfg.mode == "enforce" then "reject" else "return"}
        }
        chain check {
          # Only new connections: replies (e.g. bastion's NFS replies to a
          # client port that happens to be 853 or 53) are not DNS.
          ct state established,related return
          ${allowSet "ip" "plain4" (v4 cfg.allowPlain) "53"}
          ${allowSet "ip6" "plain6" (v6 cfg.allowPlain) "53"}
          meta l4proto { tcp, udp } th dport 53 jump refuse
          ${allowSet "ip" "tls4" (v4 cfg.allowTls) "853"}
          ${allowSet "ip6" "tls6" (v6 cfg.allowTls) "853"}
          meta l4proto { tcp, udp } th dport 853 jump refuse
        }
        chain output { type filter hook output priority filter; policy accept; jump check; }
        chain forward {
          type filter hook forward priority filter; policy accept;
          ${lib.optionalString (cfg.forwardExempt != [ ]) "iifname { ${lib.concatMapStringsSep ", " (i: "\"${i}\"") cfg.forwardExempt} } return"}
          jump check
        }
      '';
    };
  }) (lib.mkIf (!nft) {
    networking.firewall.extraCommands = ''
      for t in iptables ip6tables; do
        for chain in OUTPUT FORWARD; do
          for p in udp tcp; do
            $t -w -D $chain -p $p --dport 53 -j dns-guard-53 2>/dev/null || true
            $t -w -D $chain -p $p --dport 853 -j dns-guard-853 2>/dev/null || true
          done
        done
        for c in dns-guard dns-guard-53 dns-guard-853; do
          $t -w -N $c 2>/dev/null || $t -w -F $c
        done
        $t -w -A dns-guard -m limit --limit 6/min -j LOG --log-prefix "dns-guard: "
        $t -w -A dns-guard ${final}
      done
      ${allowRules "iptables" (v4 cfg.allowPlain) "dns-guard-53"}
      ${allowRules "ip6tables" (v6 cfg.allowPlain) "dns-guard-53"}
      ${allowRules "iptables" (v4 cfg.allowTls) "dns-guard-853"}
      ${allowRules "ip6tables" (v6 cfg.allowTls) "dns-guard-853"}
      for t in iptables ip6tables; do
        $t -w -A dns-guard-53 -j dns-guard
        $t -w -A dns-guard-853 -j dns-guard
        for chain in OUTPUT FORWARD; do
          for p in udp tcp; do
            $t -w -I $chain -p $p --dport 53 -j dns-guard-53
            $t -w -I $chain -p $p --dport 853 -j dns-guard-853
          done
        done
      done
    '';
    networking.firewall.extraStopCommands = ''
      for t in iptables ip6tables; do
        for chain in OUTPUT FORWARD; do
          for p in udp tcp; do
            $t -w -D $chain -p $p --dport 53 -j dns-guard-53 2>/dev/null || true
            $t -w -D $chain -p $p --dport 853 -j dns-guard-853 2>/dev/null || true
          done
        done
        for c in dns-guard-53 dns-guard-853 dns-guard; do
          $t -w -F $c 2>/dev/null || true; $t -w -X $c 2>/dev/null || true
        done
      done
    '';
  })]);
}
