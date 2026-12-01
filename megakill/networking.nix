{ lib, ... }: {
  networking.networkmanager.enable = true;
  networking.firewall.enable = true;

  # DNS: tailscale's resolver (100.100.100.100) is the only route while
  # tailscale is up, Cloudflare over TLS (FallbackDNS, profiles/networking-base.nix)
  # when it's down. Until 2026-12-01 megakill had three routes for every name:
  # the global Cloudflare servers, the wired link's DHCP servers (8.8.8.8 and
  # the router, in plain text, handed over by NetworkManager) and tailscale.
  # resolved took whichever answered first, never tailscale, so the tailnet's
  # own records (headplane, the sites straight to bastion; wheatley's headscale)
  # never applied here.
  #
  # Tailscale forwards to headscale's nameservers (Cloudflare) over DNS over
  # HTTPS, as it does for the public resolvers it knows; keep headscale's
  # dns.nameservers.global on such a provider, or queries leave in plain text.
  # The resolved module sets "systemd-resolved", which hands the DHCP servers over.
  networking.networkmanager.dns = lib.mkForce "none";
  networking.nameservers = lib.mkForce [ ];
  services.resolved.settings.Resolve.Domains = lib.mkForce [ ];

  # Enforced, not assumed: no DNS leaves megakill in plain text. Port 53 may
  # only go to resolved (127.0.0.53) and tailscale's resolver; DNS over TLS
  # (853) only to Cloudflare, the fallback. Anything else is refused and logged
  # ("dns-guard:" in journalctl -k), from megakill itself (OUTPUT) and from
  # its containers and VMs (FORWARD): a program with its own resolver, or
  # tailscale falling back to plain UDP, would show there. DNS over HTTPS is
  # ordinary HTTPS and encrypted anyway.
  networking.firewall.extraCommands = ''
    for t in iptables ip6tables; do
      $t -w -N dns-guard 2>/dev/null || $t -w -F dns-guard
      $t -w -A dns-guard -m limit --limit 6/min -j LOG --log-prefix "dns-guard: "
      $t -w -A dns-guard -j REJECT
      for chain in OUTPUT FORWARD; do
        for p in udp tcp; do
          $t -w -D $chain -p $p --dport 53 -j dns-guard-53 2>/dev/null || true
          $t -w -D $chain -p $p --dport 853 -j dns-guard-853 2>/dev/null || true
        done
      done
    done

    for t in iptables ip6tables; do
      $t -w -N dns-guard-53 2>/dev/null || $t -w -F dns-guard-53
      $t -w -N dns-guard-853 2>/dev/null || $t -w -F dns-guard-853
    done
    iptables -w -A dns-guard-53 -d 127.0.0.0/8 -j RETURN
    iptables -w -A dns-guard-53 -d 100.100.100.100 -j RETURN
    ip6tables -w -A dns-guard-53 -d ::1 -j RETURN
    ip6tables -w -A dns-guard-53 -d fd7a:115c:a1e0::53 -j RETURN
    iptables -w -A dns-guard-853 -d 1.1.1.1 -j RETURN
    iptables -w -A dns-guard-853 -d 1.0.0.1 -j RETURN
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
}
