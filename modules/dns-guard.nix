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
# "enforce" refuses it as well. Hosts start in "log" until their log is clean.
# It covers the host's own traffic (OUTPUT) and what it forwards (FORWARD:
# containers, VMs, relayed traffic).
let
  cfg = config.homelab.dnsGuard;
  v4 = lib.filter (a: !lib.hasInfix ":" a);
  v6 = lib.filter (a: lib.hasInfix ":" a);
  allowRules = t: addrs: chain:
    lib.concatMapStrings (a: "${t} -w -A ${chain} -d ${a} -j RETURN\n") addrs;
  final = if cfg.mode == "enforce" then "-j REJECT" else "-j RETURN";
in {
  options.homelab.dnsGuard = {
    mode = lib.mkOption {
      type = lib.types.enum [ "off" "log" "enforce" ];
      default = "log";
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
  };

  config = lib.mkIf (cfg.mode != "off" && config.networking.firewall.enable) {
    # lego's DNS-01 check for certificates: its authoritative check asks the
    # zone's nameservers in plain DNS; the recursive one, through resolved, is
    # encrypted and still waits for the record to be visible.
    security.acme.defaults = {
      dnsAuthoritativePropagationCheck = false;
      dnsResolver = "127.0.0.53:53";
    };

    assertions = [{
      assertion = !config.networking.nftables.enable;
      message = "modules/dns-guard.nix writes iptables rules; this host uses nftables.";
    }];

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
  };
}
